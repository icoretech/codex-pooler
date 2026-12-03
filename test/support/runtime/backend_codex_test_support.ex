defmodule CodexPoolerWeb.Runtime.BackendCodexTestSupport do
  @moduledoc false

  alias CodexPooler.Upstreams.Quota.Windows, as: QuotaWindows

  import Ecto.Query
  import ExUnit.Assertions
  import ExUnit.Callbacks
  import Phoenix.ConnTest
  import Plug.Conn
  import CodexPooler.PoolerFixtures

  use Phoenix.VerifiedRoutes,
    endpoint: CodexPoolerWeb.Endpoint,
    router: CodexPoolerWeb.Router,
    statics: CodexPoolerWeb.static_paths()

  alias CodexPooler.Access
  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request, RequestReplayEntitlement}
  alias CodexPooler.Catalog.PricingSnapshot
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Files.FileRecord
  alias CodexPooler.Gateway
  alias CodexPooler.Gateway.Payloads.RequestOptions

  alias CodexPooler.Gateway.Persistence.{
    BridgeAffinity,
    BridgeDemotion,
    CodexTurn,
    RoutingCircuitState
  }

  alias CodexPooler.Gateway.Runtime.Streaming.StreamTiming
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.UpstreamConnectionProbe
  alias CodexPooler.Gateway.Transports.Websocket.ActivityRegistry
  alias CodexPooler.Gateway.Websocket.DeliveryReceipt
  alias CodexPooler.Pools
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Assignments.PoolAssignments
  alias CodexPooler.Upstreams.Lifecycle.IdentityLifecycle
  alias CodexPooler.Upstreams.Schemas.{PoolUpstreamAssignment, UpstreamIdentity}
  alias CodexPoolerWeb.CodexResponsesSocket
  alias CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport
  alias CodexPoolerWeb.Runtime.WebsocketCleanupFence
  alias Ecto.Adapters.SQL.Sandbox

  @detection_timeout_ms 15_000
  def stream_retry_setup(first_mode, second_mode \\ stream_success_sse()) do
    first_upstream = start_upstream(first_mode)
    second_upstream = start_upstream(second_mode)
    setup = gateway_setup(first_upstream)

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-stream-retry", compact?: false)

    prime_routing_quota!(second.identity)
    use_deterministic_rotation!(setup.pool, 2)

    setup =
      setup
      |> Map.put(:fallback_assignment, second.assignment)
      |> Map.put(:fallback_identity, second.identity)
      |> Map.put(
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
      )

    {setup, first_upstream, second_upstream}
  end

  def execute_backend_stream!(setup, _request_id) do
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             Gateway.execute(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("stream retry fixture"),
                 "stream" => true
               },
               RequestOptions.build(
                 %{
                   request_id: deterministic_rotation_seed(2, 0),
                   upstream_endpoint: "/backend-api/codex/responses"
                 },
                 "/backend-api/codex/responses",
                 %{
                   "model" => setup.model.exposed_model_id,
                   "input" => native_text_input("stream retry fixture"),
                   "stream" => true
                 }
               )
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, _stream_conn} = stream.(stream_conn)
  end

  def assert_stream_retry_success!(setup, code) do
    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == code
    assert first_attempt.response_metadata["stream_failure_stage"] == "first_event"
    assert first_attempt.response_metadata["stream_error_code"] == code
    assert second_attempt.status == "succeeded"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_sse"

    if health_neutral_retry_code?(code) do
      refute get_in(request.request_metadata || %{}, ["routing", "demotion_reason"])

      assert Repo.all(from(d in BridgeDemotion)) == []
      assert Repo.all(from(c in RoutingCircuitState)) == []
    end

    assert_safe_stream_metadata!(request, [first_attempt, second_attempt])
  end

  defp health_neutral_retry_code?(code) do
    code in ["server_error", "overloaded_error", "server_is_overloaded"]
  end

  def assert_stream_terminal_failure!(setup, code) do
    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == code

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == code
    assert_safe_stream_metadata!(request, [attempt])
  end

  def assert_pre_first_stream_idle_timeout!(setup) do
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.retry_count == 0
    assert request.last_error_code == "stream_idle_timeout"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_idle_timeout"
    assert attempt.error_message == "upstream stream idle timeout"
    assert attempt.response_metadata["error_kind"] == "stream_interrupted"

    refute Map.has_key?(attempt.response_metadata, "stream_failure_stage")
    refute Map.has_key?(attempt.response_metadata, "stream_terminal_type")
    refute Map.has_key?(attempt.response_metadata, "stream_error_code")

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})
    refute metadata_text =~ "response.created"
    refute metadata_text =~ "response.failed"
    refute metadata_text =~ "[DONE]"
    refute metadata_text =~ "data:"
    refute metadata_text =~ "Bearer "
    refute metadata_text =~ "authorization"
    refute metadata_text =~ "cookie"
    refute metadata_text =~ "upstream-token"
    refute metadata_text =~ "auth.json"
  end

  def assert_upstream_transport_warning!(logs, setup, transport, reason, sentinels \\ []) do
    warnings =
      logs
      |> String.split("\n", trim: true)
      |> Enum.filter(&String.contains?(&1, "gateway upstream transport failed"))

    assert [warning] = warnings
    assert warning =~ "transport=#{transport}"
    assert warning =~ "endpoint=/backend-api/codex/responses"
    assert warning =~ "exception=Req.TransportError"
    assert warning =~ "reason=#{reason}"
    assert warning =~ "upstream_identity_id=#{setup.identity.id}"
    assert warning =~ "pool_upstream_assignment_id=#{setup.assignment.id}"

    Enum.each([setup.authorization, setup.raw_key, "upstream-token" | sentinels], fn sentinel ->
      refute logs =~ sentinel
    end)
  end

  def assert_safe_stream_metadata!(request, attempts) do
    response_metadata = Enum.map(attempts, &(&1.response_metadata || %{}))
    Enum.each(response_metadata, &assert_bounded_downstream_delivery!/1)
    Enum.each(response_metadata, &assert_bounded_stream_timing!/1)

    metadata_text =
      inspect({
        request.request_metadata,
        Enum.map(response_metadata, &Map.drop(&1, [DeliveryReceipt.metadata_key(), StreamTiming.metadata_key()]))
      })

    refute metadata_text =~ "data:"
    refute metadata_text =~ "visible"
    refute metadata_text =~ "call_fixture"
  end

  # The downstream delivery receipt is a fixed vocabulary whose key names
  # contain the delta sentinel ("frames_after_visible"), so it is checked on
  # its own bounded shape instead of being scanned for stream bytes. A pushed
  # `response.completed` also names the provider's `end_turn` class.
  defp assert_bounded_downstream_delivery!(metadata) do
    case Map.fetch(metadata, DeliveryReceipt.metadata_key()) do
      {:ok, receipt} ->
        expected = ~w(frames_after_visible outcome pushed_at terminal_class transport)
        expected = if Map.has_key?(receipt, "end_turn"), do: ["end_turn" | expected], else: expected
        assert Enum.sort(Map.keys(receipt)) == Enum.sort(expected)

        if Map.has_key?(receipt, "end_turn") do
          assert receipt["terminal_class"] == "response.completed"
          assert receipt["end_turn"] in DeliveryReceipt.end_turn_class_values()
        end

        assert receipt["outcome"] in (DeliveryReceipt.outcomes() ++ ["unknown"])

        assert receipt["terminal_class"] in ~w(response.completed response.failed response.incomplete error none unknown)

        assert is_integer(receipt["frames_after_visible"]) and
                 receipt["frames_after_visible"] >= 0

        assert receipt["transport"] in ~w(websocket http_sse)

        assert is_nil(receipt["pushed_at"]) or
                 match?({:ok, _pushed_at, 0}, DateTime.from_iso8601(receipt["pushed_at"]))

      :error ->
        :ok
    end
  end

  # The stream timing is a fixed vocabulary too, and its `first_visible_ms`
  # key carries the same sentinel, so it is checked on its own bounded shape.
  defp assert_bounded_stream_timing!(metadata) do
    case Map.fetch(metadata, StreamTiming.metadata_key()) do
      {:ok, timing} ->
        assert Map.keys(timing) -- ~w(connection first_event_ms first_visible_ms headers_ms) == []
        Enum.each(timing, &assert_bounded_stream_timing_field!/1)

      :error ->
        :ok
    end
  end

  defp assert_bounded_stream_timing_field!({"connection", value}), do: assert(value in UpstreamConnectionProbe.connections())
  defp assert_bounded_stream_timing_field!({_mark, value}), do: assert(is_integer(value) and value >= 0)

  def stream_success_sse do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_stream_retry_success",
           "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
         }
       }}
    ])
  end

  def first_event_terminal_sse(event_type, code, error_param \\ nil) do
    FakeUpstream.sse_stream([first_event_terminal_payload(event_type, code, error_param)],
      done: false
    )
  end

  def first_event_terminal_payload(event_type, code, error_param \\ nil) do
    {event_type,
     %{
       "type" => event_type,
       "response" => %{
         "id" => "resp_first_event_failure",
         "error" =>
           %{"code" => code, "message" => "raw-message-sentinel"}
           |> maybe_put_error_param(error_param),
         "incomplete_details" => %{"reason" => code},
         "usage" => %{"input_tokens" => 4, "output_tokens" => 0, "total_tokens" => 4}
       }
     }}
  end

  def assignment_model_terminal_sse(family, opts \\ []) do
    message = Keyword.get(opts, :message, "raw-assignment-model-miss-sentinel")

    error =
      case family do
        :structured ->
          %{
            "code" => "model_not_found",
            "type" => "invalid_request_error",
            "param" => "model",
            "message" => message
          }

        :provenance_backed ->
          %{"type" => "invalid_request_error", "param" => "model", "message" => message}
      end

    FakeUpstream.sse_stream(
      [
        {"response.failed",
         %{
           "type" => "response.failed",
           "response" => %{
             "id" => "resp_assignment_model_miss",
             "status" => "failed",
             "error" => error,
             "usage" => %{"input_tokens" => 4, "output_tokens" => 0, "total_tokens" => 4}
           }
         }}
      ],
      done: false
    )
  end

  defp maybe_put_error_param(error, nil), do: error
  defp maybe_put_error_param(error, param), do: Map.put(error, "param", param)

  def use_deterministic_rotation!(pool, ring_size) do
    use_routing_strategy!(pool, "deterministic_rotation", ring_size)
  end

  def use_routing_strategy!(pool, strategy, ring_size) do
    pool
    |> Pools.ensure_routing_settings()
    |> Ecto.Changeset.change(%{
      routing_strategy: strategy,
      bridge_ring_size: ring_size,
      updated_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    })
    |> Repo.update!()
  end

  def half_open_circuit!(setup, assignment) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %RoutingCircuitState{
      pool_id: setup.pool.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: assignment.upstream_identity_id,
      model_identifier: setup.model.exposed_model_id,
      route_class: "proxy_http",
      status: "half_open",
      reason_code: "test_probe",
      failure_count: 1,
      success_count: 0,
      opened_at: DateTime.add(now, -60, :second),
      half_opened_at: now,
      metadata: %{"probe_in_flight_count" => 0},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  def lock_circuit_probe!(%RoutingCircuitState{} = state) do
    parent = self()
    state_id = state.id

    task = Task.async(fn -> lock_circuit_probe_task(parent, state_id) end)

    assert_receive {:circuit_probe_locked, locked_id} when locked_id == state_id, 5_000
    task
  end

  def release_circuit_probe!(%Task{} = task, %RoutingCircuitState{} = state) do
    send(task.pid, {:release_circuit_probe, state.id})
    assert {:ok, :ok} = Task.await(task, 5_000)
  end

  def assert_request_reserved! do
    assert_receive {CodexPooler.Events, %{reason: "request_reserved", payload: %{"request_id" => request_id}}},
                   5_000

    request_id
  end

  def ledger_entry_kinds(request) do
    Repo.all(
      from(entry in LedgerEntry,
        where: entry.request_id == ^request.id,
        order_by: [asc: entry.entry_kind],
        select: entry.entry_kind
      )
    )
  end

  def register_unboxed_pool_cleanup!(%{pool: pool, pricing: _} = fixture) do
    on_exit(fn ->
      # A session cleanup deferred past its socket's terminate can still write
      # this Pool's rows (a ledger entry of a committed attempt); deleting them
      # first failed on a foreign key and left the whole graph committed
      # (findings#206 row 206-405).
      # If the barrier fails, deliberately leave the graph intact and fail
      # teardown. An unconditional after-delete would race those live writers.
      :ok = WebsocketCleanupFence.await_session_cleanups!()

      unboxed_run(fn ->
        cleanup_unboxed_pool!(fixture)
      end)
    end)

    # Registered after the deletion so it runs first: the Pool's owners stop while
    # their committed sessions still exist, since the stop that `gateway_setup/2`
    # registered runs after the rows are gone and would find no session.
    BackendCodexWebsocketOwnerForwardingSupport.stop_pool_owners_on_exit(pool)
  end

  def unboxed_run(fun) when is_function(fun, 0) do
    Sandbox.unboxed_run(Repo, fun)
  end

  def lock_circuit_probe_task(parent, state_id) do
    unboxed_run(fn ->
      Repo.transaction(fn ->
        lock_and_hold_circuit_probe!(parent, state_id)
      end)
    end)
  end

  def lock_and_hold_circuit_probe!(parent, state_id) do
    locked_state =
      Repo.one!(
        from(circuit in RoutingCircuitState,
          where: circuit.id == ^state_id,
          lock: "FOR UPDATE"
        )
      )

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    locked_state
    |> RoutingCircuitState.changeset(%{
      metadata: %{"probe_in_flight_count" => 1},
      updated_at: now
    })
    |> Repo.update!()

    send(parent, {:circuit_probe_locked, state_id})

    receive do
      {:release_circuit_probe, ^state_id} -> :ok
    after
      5_000 -> Repo.rollback(:circuit_probe_lock_timeout)
    end
  end

  def cleanup_unboxed_pool!(%{pool: %{id: pool_id}, pricing: %{id: pricing_id}}) do
    request_ids =
      Repo.all(from(request in Request, where: request.pool_id == ^pool_id, select: request.id))

    identity_ids =
      Repo.all(
        from(assignment in CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment,
          where: assignment.pool_id == ^pool_id,
          select: assignment.upstream_identity_id
        )
      )

    api_key_ids =
      Repo.all(
        from(api_key in CodexPooler.Access.APIKey,
          where: api_key.pool_id == ^pool_id,
          select: api_key.id
        )
      )

    # Remove jobs while assignment rows still make ownership discoverable. Identity-only jobs
    # are removed only for identities not assigned to another pool.
    Repo.delete_all(
      from job in Oban.Job,
        where:
          fragment("?->>'pool_id'", job.args) == ^pool_id or
            fragment("?->>'pool_upstream_assignment_id'", job.args) in ^Repo.all(
              from a in CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment,
                where: a.pool_id == ^pool_id,
                select: a.id
            ) or
            (fragment("?->>'upstream_identity_id'", job.args) in ^identity_ids and
               fragment("?->>'upstream_identity_id'", job.args) not in subquery(
                 from a in CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment,
                   where: a.pool_id != ^pool_id,
                   select: fragment("?::text", a.upstream_identity_id)
               ))
    )

    # Read before the keys go: the fixture owner is only recorded as their creator.
    owner_ids = CodexPooler.PoolerFixtures.api_key_creator_ids([pool_id])

    Repo.delete_all(
      from(entry in LedgerEntry,
        where: entry.pool_id == ^pool_id or entry.request_id in ^request_ids
      )
    )

    Repo.delete_all(from(rollup in CodexPooler.Accounting.DailyRollup, where: rollup.pool_id == ^pool_id))

    Repo.delete_all(from(entitlement in RequestReplayEntitlement, where: entitlement.request_id in ^request_ids))

    Repo.delete_all(from(turn in CodexTurn, where: turn.request_id in ^request_ids))

    # Keyed by attempt without a foreign key (findings#290).
    Repo.delete_all(
      from(ending in CodexPooler.Platform.ForwardedGenerationEnd,
        join: attempt in Attempt,
        on: attempt.id == ending.attempt_id,
        where: attempt.request_id in ^request_ids
      )
    )

    Repo.delete_all(from(attempt in Attempt, where: attempt.request_id in ^request_ids))
    Repo.delete_all(from(request in Request, where: request.pool_id == ^pool_id))
    Repo.delete_all(from(circuit in RoutingCircuitState, where: circuit.pool_id == ^pool_id))
    Repo.delete_all(from(demotion in BridgeDemotion, where: demotion.pool_id == ^pool_id))
    Repo.delete_all(from(affinity in BridgeAffinity, where: affinity.pool_id == ^pool_id))

    Repo.delete_all(
      from(window in CodexPooler.Upstreams.Quota.AccountQuotaWindow,
        where: window.upstream_identity_id in ^identity_ids
      )
    )

    Repo.delete_all(
      from(secret in CodexPooler.Upstreams.Schemas.EncryptedSecret,
        where: secret.upstream_identity_id in ^identity_ids
      )
    )

    Repo.delete_all(
      from(assignment in CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment,
        where: assignment.pool_id == ^pool_id
      )
    )

    Repo.delete_all(
      from(identity in CodexPooler.Upstreams.Schemas.UpstreamIdentity,
        where:
          identity.id in ^identity_ids and
            identity.id not in subquery(
              from assignment in CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment,
                where: assignment.pool_id != ^pool_id,
                select: assignment.upstream_identity_id
            )
      )
    )

    Repo.delete_all(
      from(snapshot in PricingSnapshot,
        where: snapshot.id == ^pricing_id
      )
    )

    Repo.delete_all(from(model in CodexPooler.Catalog.Model, where: model.pool_id == ^pool_id))

    Repo.delete_all(
      from(binding in CodexPooler.Access.APIKeyPolicyBinding,
        where: binding.api_key_id in ^api_key_ids
      )
    )

    Repo.delete_all(from(api_key in CodexPooler.Access.APIKey, where: api_key.pool_id == ^pool_id))

    Repo.delete_all(from(settings in CodexPooler.Pools.RoutingSettings, where: settings.pool_id == ^pool_id))

    CodexPooler.PoolerFixtures.delete_committed_pools!([pool_id], owner_ids)
  end

  def gateway_setup(upstream, opts \\ []) do
    key = if slug = Keyword.get(opts, :pool_slug), do: active_api_key_fixture(pool_fixture(%{slug: slug})), else: active_api_key_fixture()
    pool = key.pool
    # Registered before the fence so it runs after it: the owners this Pool's
    # sockets start are stopped once those sockets and their cleanup are done,
    # and before the sandbox owner stops (findings#206 rows 206-377/206-387).
    :ok = register_pool_owner_stop(pool)
    # Socket callback tests terminate sockets from the test process; their
    # deferred cleanup must finish before the sandbox owner stops.
    :ok = WebsocketCleanupFence.install!()
    compact? = Keyword.get(opts, :compact?, false)

    upstream =
      gateway_upstream(pool, upstream, "upstream-token",
        compact?: compact?,
        credential_provenance: Keyword.get(opts, :credential_provenance, :codex_chatgpt)
      )

    if Keyword.get(opts, :quota?, true) do
      prime_routing_quota!(upstream.identity)
    end

    exposed_model_id = Keyword.get(opts, :exposed_model_id, "gpt-test-model")
    upstream_model_id = Keyword.get(opts, :upstream_model_id, "provider-gpt-test-model")
    display_name = Keyword.get(opts, :display_name, "GPT 6 Luna")

    requested_metadata = Keyword.get(opts, :model_metadata, %{})

    model_metadata =
      %{
        "source_assignment_ids" => [upstream.assignment.id],
        "source_assignment_models" => %{
          upstream.assignment.id => default_codex_source(exposed_model_id, upstream_model_id, display_name)
        }
      }
      |> Map.merge(requested_metadata)
      |> enrich_test_source_models(
        exposed_model_id,
        upstream_model_id,
        display_name,
        requested_metadata
      )

    model =
      model_fixture(pool, %{
        exposed_model_id: exposed_model_id,
        upstream_model_id: upstream_model_id,
        display_name: display_name,
        pricing_ref: Keyword.get(opts, :pricing_ref, upstream_model_id),
        metadata: model_metadata,
        supports_responses: true,
        supports_streaming: true
      })

    pricing = pricing_snapshot!(model)

    Map.merge(key, %{
      identity: upstream.identity,
      assignment: upstream.assignment,
      model: model,
      pricing: pricing
    })
  end

  # A fixture built inside a helper task (not the test process) cannot register an
  # `on_exit` callback; like `WebsocketCleanupFence.install!/1`, that call registers
  # nothing and the test's own Pool cleanup, if any, covers it.
  defp register_pool_owner_stop(pool) do
    BackendCodexWebsocketOwnerForwardingSupport.stop_pool_owners_on_exit(pool)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # A catalog entry the released Codex client decodes (findings#206 row
  # 206-444): `priority`, `support_verbosity` and `experimental_supported_tools`
  # are required by every client in `CodexModelDecodeContract`'s verified window,
  # so an in-window client is served this model instead of having it left out.
  defp default_codex_source(exposed_model_id, upstream_model_id, display_name) do
    %{
      "slug" => exposed_model_id,
      "priority" => 1,
      "support_verbosity" => false,
      "experimental_supported_tools" => [],
      "display_name" => display_name,
      "description" => display_name,
      "supported_reasoning_levels" => [
        %{"effort" => "low", "description" => "low"},
        %{"effort" => "medium", "description" => "medium"},
        %{"effort" => "high", "description" => "high"},
        %{"effort" => "xhigh", "description" => "xhigh"}
      ],
      "default_reasoning_level" => "medium",
      "shell_type" => "shell_command",
      "visibility" => "list",
      "base_instructions" => "",
      "truncation_policy" => %{"mode" => "bytes", "limit" => 10_000},
      "include_skills_usage_instructions" => false,
      "supports_parallel_tool_calls" => true,
      "input_modalities" => ["text"],
      "upstream_model_id" => upstream_model_id,
      "supported_in_api" => true,
      "use_responses_lite" => false
    }
  end

  defp enrich_test_source_models(
         metadata,
         exposed_model_id,
         upstream_model_id,
         display_name,
         requested_metadata
       ) do
    if Map.has_key?(requested_metadata, "source_assignment_models") do
      metadata
    else
      requested_source_fields =
        requested_metadata
        |> Map.get("upstream_model", %{})
        |> Map.merge(
          Map.drop(requested_metadata, [
            "source_assignment_ids",
            "source_assignment_missing_sync_run_ids",
            "upstream_model"
          ])
        )

      put_in(
        metadata["source_assignment_models"],
        %{
          hd(metadata["source_assignment_ids"]) =>
            exposed_model_id
            |> default_codex_source(upstream_model_id, display_name)
            |> Map.merge(requested_source_fields)
        }
      )
    end
  end

  def strict_text_format_payload(schema, strict \\ true) do
    %{
      "model" => "gpt-test-model",
      "input" => native_text_input("answer in json"),
      "text" => %{
        "format" => %{
          "type" => "json_schema",
          "name" => "structured_answer",
          "strict" => strict,
          "schema" => schema
        }
      }
    }
  end

  def native_text_input(text) do
    [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => text}]
      }
    ]
  end

  def prime_routing_quota!(identity, overrides \\ %{}) do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(Map.merge(%{reset_at: reset_at}, overrides))
             ])
  end

  def prime_weekly_probe_quota!(identity) do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "secondary",
                 window_minutes: 10_080,
                 used_percent: Decimal.new("12"),
                 reset_at: reset_at,
                 source: "codex_usage_api",
                 source_precision: "inferred",
                 quota_scope: "account",
                 quota_family: "account",
                 freshness_state: "fresh"
               }
             ])
  end

  def prime_exhausted_routing_quota!(identity, overrides \\ %{}) do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(Map.merge(%{reset_at: reset_at, used_percent: Decimal.new("100")}, overrides))
             ])
  end

  def prime_weekly_exhausted_quota!(identity) do
    reset_at = DateTime.add(DateTime.utc_now(), 2, :hour) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               weekly_quota_window_attrs(%{
                 reset_at: reset_at,
                 used_percent: Decimal.new("100"),
                 source: "codex_usage_api"
               })
             ])

    # Automatic redemption requires two corroborating provider receipts on
    # the exhausted window; identities without the policy or bank get none.
    CodexPooler.SavedResetConfirmationFixtures.confirm_automatic_pressure!(identity)
  end

  def prime_stale_routing_quota!(identity) do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(%{reset_at: reset_at, freshness_state: "stale"})
             ])
  end

  def prime_expired_stale_routing_quota!(identity) do
    reset_at = DateTime.add(DateTime.utc_now(), -30, :second) |> DateTime.truncate(:second)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(%{reset_at: reset_at, freshness_state: "stale"})
             ])
  end

  def prime_expired_stale_known_quota_windows!(identity, model) do
    reset_at = DateTime.add(DateTime.utc_now(), -30, :second) |> DateTime.truncate(:second)

    assert {:ok, windows} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(%{reset_at: reset_at, freshness_state: "stale"}),
               weekly_quota_window_attrs(%{reset_at: reset_at, freshness_state: "stale"}),
               model_quota_window_attrs(model, "primary", %{
                 reset_at: reset_at,
                 freshness_state: "stale"
               }),
               model_quota_window_attrs(model, "secondary", %{
                 reset_at: reset_at,
                 freshness_state: "stale"
               })
             ])

    assert length(windows) == 4
  end

  def prime_resetless_routing_quota!(identity) do
    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               primary_quota_window_attrs(%{reset_at: nil})
             ])
  end

  def primary_quota_window_attrs(overrides) do
    Map.merge(
      %{
        window_kind: "primary",
        window_minutes: 300,
        used_percent: Decimal.new("1"),
        reset_at: DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second),
        source: "codex_response_headers",
        source_precision: "observed",
        freshness_state: "fresh"
      },
      overrides
    )
  end

  def weekly_quota_window_attrs(overrides) do
    Map.merge(
      %{
        quota_key: "account",
        window_kind: "secondary",
        window_minutes: 10_080,
        used_percent: Decimal.new("1"),
        reset_at: DateTime.add(DateTime.utc_now(), 7, :day) |> DateTime.truncate(:second),
        source: "codex_response_headers",
        source_precision: "observed",
        quota_scope: "account",
        quota_family: "account",
        freshness_state: "fresh"
      },
      overrides
    )
  end

  def monthly_only_account_primary_quota_window_attrs(overrides \\ %{}) do
    Map.merge(
      %{
        quota_key: "account",
        window_kind: "primary",
        window_minutes: 43_200,
        used_percent: Decimal.new("42.5"),
        reset_at: DateTime.add(DateTime.utc_now(), 30, :day) |> DateTime.truncate(:second),
        source: "codex_usage_api",
        source_precision: "observed",
        quota_scope: "account",
        quota_family: "account",
        freshness_state: "fresh"
      },
      overrides
    )
  end

  def monthly_only_account_primary_quota_payload(overrides \\ %{}) do
    Map.merge(
      %{
        "rate_limit" => %{
          "primary_window" => %{
            "used_percent" => 42.5,
            "limit_window_seconds" => 2_592_000
          }
        }
      },
      overrides
    )
  end

  def saved_reset_metadata(upstream, available_count) do
    observed_at = DateTime.utc_now() |> DateTime.truncate(:microsecond) |> DateTime.to_iso8601()

    %{
      "usage_base_url" => FakeUpstream.url(upstream),
      "saved_resets" => %{
        "status" => "reported",
        "available_count" => available_count,
        "source" => "codex_usage_api",
        "path_style" => "codex_api",
        "observed_at" => observed_at,
        "usage_path" => "/api/codex/usage",
        "reason" => nil
      }
    }
  end

  def saved_reset_usage_payload(available_count) do
    %{
      "plan_type" => "pro",
      "rate_limit_reset_credits" => %{"available_count" => available_count},
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => 10,
          "limit_window_seconds" => 18_000,
          "reset_after_seconds" => 900
        }
      }
    }
  end

  def model_quota_window_attrs(model, window_kind, overrides)
      when window_kind in ["primary", "secondary"] do
    window_minutes = if window_kind == "primary", do: 300, else: 10_080
    reset_at_seconds = if window_kind == "primary", do: 900, else: 7 * 24 * 60 * 60

    Map.merge(
      %{
        quota_key: "gpt_test_model",
        window_kind: window_kind,
        window_minutes: window_minutes,
        used_percent: Decimal.new("1"),
        reset_at:
          DateTime.add(DateTime.utc_now(), reset_at_seconds, :second)
          |> DateTime.truncate(:second),
        source: "codex_response_headers",
        source_precision: "observed",
        quota_scope: "model",
        quota_family: "codex_model",
        model: model.exposed_model_id,
        upstream_model: model.upstream_model_id,
        freshness_state: "fresh"
      },
      overrides
    )
  end

  def put_model_source_assignments!(model, assignments) do
    assignment_ids = Enum.map(assignments, & &1.id)
    source_models = Map.get(model.metadata || %{}, "source_assignment_models", %{})

    source_template =
      assignment_ids
      |> Enum.find_value(&Map.get(source_models, &1))
      |> Kernel.||(%{"slug" => model.exposed_model_id})

    source_models =
      Map.new(assignment_ids, fn assignment_id ->
        {assignment_id, Map.get(source_models, assignment_id, source_template)}
      end)

    model
    |> Ecto.Changeset.change(%{
      source_assignment_count: length(assignment_ids),
      metadata:
        model.metadata
        |> Kernel.||(%{})
        |> Map.put("source_assignment_ids", assignment_ids)
        |> Map.put("source_assignment_models", source_models)
    })
    |> Repo.update!()
  end

  def deterministic_rotation_seed(modulus, target) do
    Enum.find_value(1..500, fn index ->
      seed = "deterministic-rotation-seed-#{index}"

      if :erlang.phash2(seed, modulus) == target do
        seed
      end
    end) || raise "missing deterministic rotation seed for #{modulus}/#{target}"
  end

  def seed_preferring_assignment(assignment_ids, desired_assignment_id) do
    Enum.find_value(1..500, fn index ->
      seed = "bridge-ring-seed-#{index}"

      preferred =
        assignment_ids
        |> Enum.max_by(&rendezvous_score(seed, &1))

      if preferred == desired_assignment_id, do: seed
    end) || raise "missing bridge ring seed for #{desired_assignment_id}"
  end

  def rendezvous_score(seed, assignment_id) do
    :crypto.hash(:sha256, [seed, ?:, assignment_id])
    |> :binary.decode_unsigned()
  end

  def gateway_upstream(pool, upstream, token, opts) do
    compact? = Keyword.get(opts, :compact?, false)
    metadata = %{"base_url" => FakeUpstream.url(upstream)}
    now = DateTime.utc_now()

    metadata =
      if compact?, do: Map.put(metadata, "supports_compact_responses", true), else: metadata

    assert {:ok, identity} =
             IdentityLifecycle.create_upstream_identity(%{
               chatgpt_account_id: "acct_#{System.unique_integer([:positive])}",
               account_label: "Gateway upstream",
               onboarding_method: "import",
               status: UpstreamIdentity.active_status(),
               auth_verified_at: now,
               auth_fresh_at: now,
               created_at: now,
               updated_at: now,
               metadata: metadata
             })

    identity =
      identity
      |> Ecto.Changeset.change()
      |> UpstreamIdentity.put_credential_provenance(Keyword.get(opts, :credential_provenance, :codex_chatgpt))
      |> Repo.update!()

    assert {:ok, _secret} =
             Upstreams.store_encrypted_secret(identity, %{
               secret_kind: "access_token",
               plaintext: token
             })

    assert {:ok, assignment} =
             PoolAssignments.create_pool_assignment(pool, identity, %{
               assignment_label: "Gateway assignment",
               status: PoolUpstreamAssignment.active_status(),
               health_status: PoolUpstreamAssignment.active_health_status(),
               eligibility_status: PoolUpstreamAssignment.eligible_status(),
               metadata: metadata
             })

    %{identity: identity, assignment: assignment}
  end

  def pricing_snapshot!(model, attrs \\ %{}) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %PricingSnapshot{
      model_identifier: model.upstream_model_id,
      price_version: Map.get(attrs, :price_version, "backend-codex-test-#{unique_suffix()}"),
      currency_code: "USD",
      billing_unit: "token",
      input_token_micros: Map.get(attrs, :input_token_micros, Decimal.new(10)),
      cached_input_token_micros: Map.get(attrs, :cached_input_token_micros, Decimal.new(1)),
      output_token_micros: Map.get(attrs, :output_token_micros, Decimal.new(20)),
      reasoning_token_micros: Map.get(attrs, :reasoning_token_micros, Decimal.new(30)),
      request_base_micros: Decimal.new(0),
      effective_at: DateTime.add(now, -60, :second),
      captured_at: now,
      config: Map.get(attrs, :config, pricing_config(%{}))
    }
    |> Repo.insert!()
  end

  def pricing_config(overrides) do
    Map.merge(
      %{
        "service_tier" => "standard",
        "price_bucket" => "default",
        "pricing_type" => "per_1m_tokens"
      },
      overrides
    )
  end

  def unique_suffix do
    "#{System.system_time(:nanosecond)}-#{System.unique_integer([:positive])}"
  end

  def start_upstream(mode) do
    {:ok, upstream} = FakeUpstream.start_link(mode)
    on_exit(fn -> FakeUpstream.stop(upstream) end)
    upstream
  end

  def auth(conn, setup), do: put_req_header(conn, "authorization", setup.authorization)

  def start_public_endpoint! do
    {_server, port} = start_public_endpoint_with_server!()
    port
  end

  @spec curl_json_request!(pos_integer(), String.t(), map(), String.t()) ::
          {String.t(), String.t()}
  def curl_json_request!(
        port,
        authorization,
        request_body,
        path \\ "/backend-api/codex/responses"
      ) do
    temp_root =
      Path.join(System.tmp_dir!(), "backend-codex-curl-#{System.unique_integer([:positive])}")

    File.mkdir_p!(temp_root)
    File.chmod!(temp_root, 0o700)
    on_exit(fn -> File.rm_rf!(temp_root) end)

    request_path = Path.join(temp_root, "request.json")
    curl_config_path = Path.join(temp_root, "curl.conf")

    File.write!(request_path, CodexPooler.JSON.encode!(request_body))

    File.write!(
      curl_config_path,
      "url = \"http://127.0.0.1:#{port}#{path}\"\n" <>
        "request = \"POST\"\n" <>
        "header = \"content-type: application/json\"\n" <>
        "header = \"authorization: #{authorization}\"\n" <>
        "data-binary = \"@#{request_path}\"\n"
    )

    File.chmod!(request_path, 0o600)
    File.chmod!(curl_config_path, 0o600)

    {curl_output, exit_code} =
      System.cmd(
        "curl",
        ["-i", "--silent", "--show-error", "--max-time", "10", "--config", curl_config_path],
        stderr_to_stdout: true
      )

    assert exit_code == 0
    assert [headers, response_body] = String.split(curl_output, "\r\n\r\n", parts: 2)
    {headers, response_body}
  end

  def start_public_endpoint_with_server! do
    # The fence's on_exit is registered before the listener's own, so the
    # listener stops first and the fence then waits for its sockets' cleanup
    # while the sandbox owner is still alive (findings#206, row 206-28).
    :ok = WebsocketCleanupFence.install!()

    {:ok, server} =
      Bandit.start_link(
        plug: CodexPoolerWeb.Endpoint,
        port: 0,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    on_exit(fn ->
      try do
        ThousandIsland.stop(server)
      catch
        :exit, _reason -> :ok
      end
    end)

    :ok = WebsocketCleanupFence.install!(server: server)
    {:ok, {_ip, port}} = ThousandIsland.listener_info(server)
    {server, port}
  end

  def capture_public_endpoint_ownership!(server) do
    %{processes: processes, sockets: sockets} = capture_public_endpoint_identity!(server)

    %{
      processes: Enum.map(processes, &{&1, Process.monitor(&1)}),
      sockets: Enum.map(sockets, &{&1, Port.monitor(&1)})
    }
  end

  # Identities, unlike monitor references, can be checked from ExUnit's separate
  # on_exit process. A replacement listener may already own the numeric TCP port.
  def capture_public_endpoint_identity!(server) do
    listener = ThousandIsland.Server.listener_pid(server)
    assert is_pid(listener)
    %{listener_sockets: sockets} = :sys.get_state(listener)
    assert sockets != []
    assert Enum.all?(sockets, fn {_id, socket} -> is_port(socket) end)
    processes = [server | endpoint_child_pids(server)]
    assert listener in processes

    %{
      processes: processes,
      sockets: Enum.map(sockets, fn {_id, socket} -> socket end)
    }
  end

  def assert_public_endpoint_identity_released!(%{processes: processes, sockets: sockets}) do
    Enum.each(processes, fn pid -> refute Process.alive?(pid) end)
    Enum.each(sockets, fn socket -> assert Port.info(socket) == nil end)
    :ok
  end

  def assert_public_endpoint_released!(%{processes: processes, sockets: sockets}) do
    for {pid, ref} <- processes do
      refute Process.alive?(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}, 15_000
    end

    for {socket, ref} <- sockets do
      assert Port.info(socket) == nil
      assert_receive {:DOWN, ^ref, :port, ^socket, _reason}, 15_000
    end

    :ok
  end

  defp endpoint_child_pids(server) do
    Enum.flat_map(Supervisor.which_children(server), fn
      {_id, child, :supervisor, _modules} when is_pid(child) -> [child | endpoint_child_pids(child)]
      {_id, child, _type, _modules} when is_pid(child) -> [child]
      _other -> []
    end)
  end

  def public_websocket_connect!(port, setup, turn_state, path \\ "/backend-api/codex/responses") do
    {conn, websocket, ref, _response_headers} =
      public_websocket_connect_with_headers!(port, setup, turn_state, path)

    {conn, websocket, ref}
  end

  def public_websocket_connect_with_headers!(
        port,
        setup,
        turn_state,
        path \\ "/backend-api/codex/responses"
      ) do
    public_websocket_connect_with_request_headers!(port, setup, turn_state, path, [])
  end

  def public_websocket_connect_with_request_headers!(
        port,
        setup,
        turn_state,
        path,
        request_headers
      ) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1])

    headers =
      [
        {"authorization", setup.authorization},
        {"x-codex-turn-state", turn_state}
      ] ++ request_headers

    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, path, headers)

    {:ok, conn, status, response_headers} = await_public_websocket_upgrade(conn, ref)
    {conn, websocket} = mint_websocket_new!(conn, ref, status, response_headers)
    {conn, websocket, ref, response_headers}
  end

  def mint_websocket_new!(conn, ref, status, response_headers) do
    new_websocket = &Mint.WebSocket.new/4

    case new_websocket.(conn, ref, status, response_headers) do
      {:ok, conn, websocket} ->
        {conn, websocket}

      {:error, conn, reason} ->
        Mint.HTTP.close(conn)
        flunk("websocket upgrade failed: #{inspect(reason)}")
    end
  end

  def await_public_websocket_upgrade(conn, ref) do
    await_public_websocket_upgrade(conn, ref, nil, nil)
  end

  def await_public_websocket_upgrade(conn, ref, status, response_headers) do
    message = receive_mint_socket_message!(conn, @detection_timeout_ms, "timed out waiting for websocket upgrade")

    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        status = websocket_status_part(responses, ref) || status
        response_headers = websocket_headers_part(responses, ref) || response_headers

        if Enum.any?(responses, &match?({:done, ^ref}, &1)) do
          complete_public_websocket_upgrade(conn, status, response_headers)
        else
          await_public_websocket_upgrade(conn, ref, status, response_headers)
        end

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        flunk("websocket upgrade failed: #{inspect(reason)}")

      :unknown ->
        await_public_websocket_upgrade(conn, ref, status, response_headers)
    end
  end

  @doc """
  Receives the next message Mint delivers for `conn`'s own socket, and only
  that: `{:tcp | :ssl, socket, data}`, `{:tcp_closed | :ssl_closed, socket}` or
  `{:tcp_error | :ssl_error, socket, reason}`. Every other message stays in the
  test mailbox, in order: a fake upstream's barrier or control notice, a pool
  event, a telemetry message or another connection's socket data.
  """
  def receive_mint_socket_message!(conn, timeout_ms, timeout_message) do
    socket = Mint.HTTP.get_socket(conn)

    receive do
      {tag, ^socket, _data_or_reason} = message when tag in [:tcp, :ssl, :tcp_error, :ssl_error] -> message
      {tag, ^socket} = message when tag in [:tcp_closed, :ssl_closed] -> message
    after
      timeout_ms -> flunk(timeout_message)
    end
  end

  def complete_public_websocket_upgrade(conn, 101, response_headers)
      when is_list(response_headers) do
    {:ok, conn, 101, response_headers}
  end

  def complete_public_websocket_upgrade(_conn, status, _response_headers)
      when is_integer(status) do
    flunk("websocket upgrade returned status #{status}")
  end

  def complete_public_websocket_upgrade(_conn, _status, _response_headers) do
    flunk("websocket upgrade did not include a status")
  end

  def websocket_status_part(responses, ref) do
    Enum.find_value(responses, fn
      {:status, ^ref, status} when is_integer(status) -> status
      _part -> nil
    end)
  end

  def websocket_headers_part(responses, ref) do
    Enum.find_value(responses, fn
      {:headers, ^ref, headers} when is_list(headers) -> headers
      _part -> nil
    end)
  end

  def public_websocket_send_text!(conn, websocket, ref, text) do
    {:ok, websocket, data} = Mint.WebSocket.encode(websocket, {:text, text})
    {:ok, conn} = Mint.WebSocket.stream_request_body(conn, ref, data)
    {conn, websocket}
  end

  @doc "Keeps bytes Mint already read when it cannot rearm a closing websocket for another packet."
  @spec stream_closing_websocket(Mint.HTTP.t(), term()) :: {:ok, Mint.HTTP.t(), [Mint.Types.response()]} | {:error, Mint.HTTP.t(), Mint.Types.error(), [Mint.Types.response()]} | :unknown
  def stream_closing_websocket(conn, message) do
    case Mint.WebSocket.stream(conn, message) do
      {:error, conn, %Mint.TransportError{reason: reason}, [{:data, _ref, _data}] = received} when reason in [:einval, :closed] -> {:ok, conn, received}
      result -> result
    end
  end

  @doc """
  Answers server Pings and preserves the other decoded frames in order.
  A reader awaiting a Close can race the peer closing TCP before its Pong
  write. It must still receive and check the actual websocket Close frame.
  """
  @spec answer_server_pings!(Mint.HTTP.t(), Mint.WebSocket.t(), reference(), list()) :: {Mint.HTTP.t(), Mint.WebSocket.t(), list()}
  @spec answer_server_pings!(Mint.HTTP.t(), Mint.WebSocket.t(), reference(), list(), :open | :awaiting_close) :: {Mint.HTTP.t(), Mint.WebSocket.t(), list()}
  def answer_server_pings!(conn, websocket, ref, frames, phase \\ :open) do
    {conn, websocket, kept, _closed?} =
      Enum.reduce(frames, {conn, websocket, [], false}, fn
        {:ping, payload}, {_conn, _websocket, _kept, true} when is_binary(payload) ->
          flunk("server Ping followed its Close frame")

        {:ping, payload}, {conn, websocket, kept, false} when is_binary(payload) ->
          assert {:ok, websocket, data} = Mint.WebSocket.encode(websocket, {:pong, payload})

          conn =
            case Mint.WebSocket.stream_request_body(conn, ref, data) do
              {:ok, conn} -> conn
              {:error, conn, %Mint.TransportError{reason: :closed}} when phase == :awaiting_close -> conn
              {:error, _conn, reason} -> flunk("websocket Pong write failed: #{Exception.message(reason)}")
            end

          {conn, websocket, kept, false}

        frame, {conn, websocket, kept, closed?} ->
          {conn, websocket, [frame | kept], closed? or match?({:close, _, _}, frame)}
      end)

    {conn, websocket, Enum.reverse(kept)}
  end

  defp decode_control_aware_responses!(conn, websocket, ref, responses) do
    {websocket, frames} =
      Enum.reduce(responses, {websocket, []}, fn
        {:data, ^ref, data}, {websocket, frames} ->
          assert {:ok, websocket, decoded} = Mint.WebSocket.decode(websocket, data)
          {websocket, Enum.reverse(decoded, frames)}

        _response, acc ->
          acc
      end)

    answer_server_pings!(conn, websocket, ref, Enum.reverse(frames))
  end

  def public_websocket_send_fragmented_text!(conn, websocket, ref, first_fragment, final_fragment) do
    first_data = client_websocket_frame(false, :text, first_fragment)
    {:ok, conn} = Mint.WebSocket.stream_request_body(conn, ref, first_data)
    final_data = client_websocket_frame(true, :continuation, final_fragment)
    {:ok, conn} = Mint.WebSocket.stream_request_body(conn, ref, final_data)
    {conn, websocket}
  end

  def public_websocket_receive_close!(
        conn,
        websocket,
        ref,
        timeout_ms \\ @detection_timeout_ms
      ) do
    message = receive_mint_socket_message!(conn, timeout_ms, "timed out waiting for websocket close")

    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        {conn, websocket, frames} = decode_control_aware_responses!(conn, websocket, ref, responses)

        case Enum.find(frames, &match?({:close, _, _}, &1)) do
          {:close, code, reason} ->
            {conn, websocket, code, reason}

          nil ->
            public_websocket_receive_close!(conn, websocket, ref, timeout_ms)
        end

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        flunk("websocket close receive failed: #{inspect(reason)}")

      :unknown ->
        public_websocket_receive_close!(conn, websocket, ref, timeout_ms)
    end
  end

  def public_websocket_receive_text!(conn, websocket, ref) do
    case dequeue_public_websocket_text(ref) do
      {:ok, text} when is_binary(text) ->
        continue_public_websocket_receive(conn, websocket, ref, text)

      :empty ->
        receive_public_websocket_text!(conn, websocket, ref)
    end
  end

  defp continue_public_websocket_receive(conn, websocket, ref, text) do
    if internal_control_frame?(text) do
      public_websocket_receive_text!(conn, websocket, ref)
    else
      {conn, websocket, text}
    end
  end

  defp receive_public_websocket_text!(conn, websocket, ref) do
    message = receive_mint_socket_message!(conn, @detection_timeout_ms, "timed out waiting for websocket frame")

    case Mint.WebSocket.stream(conn, message) do
      {:ok, conn, responses} ->
        case decode_public_websocket_text_with_control!(conn, websocket, ref, responses) do
          {:ok, conn, websocket, text} ->
            continue_public_websocket_receive(conn, websocket, ref, text)

          {:cont, conn, websocket} ->
            public_websocket_receive_text!(conn, websocket, ref)
        end

      {:error, conn, reason, _responses} ->
        Mint.HTTP.close(conn)
        flunk("websocket receive failed: #{inspect(reason)}")

      :unknown ->
        public_websocket_receive_text!(conn, websocket, ref)
    end
  end

  @doc "Decodes the whole Mint batch, answers Pings and queues additional text frames."
  @spec decode_public_websocket_text_with_control!(Mint.HTTP.t(), Mint.WebSocket.t(), reference(), list()) :: {:ok, Mint.HTTP.t(), Mint.WebSocket.t(), binary()} | {:cont, Mint.HTTP.t(), Mint.WebSocket.t()}
  def decode_public_websocket_text_with_control!(conn, websocket, ref, responses) do
    {conn, websocket, frames} = decode_control_aware_responses!(conn, websocket, ref, responses)

    case decoded_public_websocket_text(websocket, frames) do
      {:ok, websocket, [text | queued_texts]} ->
        enqueue_public_websocket_texts(ref, queued_texts)
        {:ok, conn, websocket, text}

      {:cont, websocket} ->
        if {:done, ref} in responses, do: flunk("websocket closed before a response frame")
        {:cont, conn, websocket}
    end
  end

  def decode_public_websocket_text(websocket, ref, responses) do
    Enum.reduce_while(responses, {:cont, websocket}, fn
      {:data, ^ref, data}, {:cont, websocket} ->
        case decode_public_websocket_data!(websocket, data) do
          {:ok, websocket, [text | queued_texts]} ->
            enqueue_public_websocket_texts(ref, queued_texts)
            {:halt, {:ok, websocket, text}}

          {:cont, websocket} ->
            {:cont, {:cont, websocket}}
        end

      {:done, ^ref}, _acc ->
        flunk("websocket closed before a response frame")

      _part, acc ->
        {:cont, acc}
    end)
  end

  def decode_public_websocket_data!(websocket, data) do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        decoded_public_websocket_text(websocket, frames)

      {:error, _websocket, reason} ->
        flunk("websocket decode failed: #{inspect(reason)}")
    end
  end

  def decoded_public_websocket_text(websocket, frames) do
    texts =
      Enum.reduce(frames, [], fn
        {:text, text}, texts -> [text | texts]
        {:close, code, reason}, _texts -> flunk("websocket closed: #{inspect({code, reason})}")
        _frame, texts -> texts
      end)

    case Enum.reverse(texts) do
      [] -> {:cont, websocket}
      texts -> {:ok, websocket, texts}
    end
  end

  defp dequeue_public_websocket_text(ref) do
    case Process.get(public_websocket_text_queue_key(ref), []) do
      [] ->
        :empty

      [text] ->
        Process.delete(public_websocket_text_queue_key(ref))
        {:ok, text}

      [text | queued_texts] ->
        Process.put(public_websocket_text_queue_key(ref), queued_texts)
        {:ok, text}
    end
  end

  defp enqueue_public_websocket_texts(_ref, []), do: :ok

  defp enqueue_public_websocket_texts(ref, texts) do
    key = public_websocket_text_queue_key(ref)
    Process.put(key, Process.get(key, []) ++ texts)
  end

  defp public_websocket_text_queue_key(ref), do: {__MODULE__, :public_websocket_text_queue, ref}

  def decode_public_websocket_close(websocket, ref, responses) do
    Enum.reduce_while(responses, {:cont, websocket}, fn
      {:data, ^ref, data}, {:cont, websocket} ->
        decode_public_websocket_close_data(websocket, data)

      _part, acc ->
        {:cont, acc}
    end)
  end

  defp decode_public_websocket_close_data(websocket, data) do
    case Mint.WebSocket.decode(websocket, data) do
      {:ok, websocket, frames} ->
        continue_decoded_public_websocket_close(websocket, frames)

      {:error, _websocket, reason} ->
        flunk("websocket close decode failed: #{inspect(reason)}")
    end
  end

  defp continue_decoded_public_websocket_close(websocket, frames) do
    case decoded_public_websocket_close(websocket, frames) do
      {:ok, websocket, code, reason} -> {:halt, {:ok, websocket, code, reason}}
      {:cont, websocket} -> {:cont, {:cont, websocket}}
    end
  end

  def decoded_public_websocket_close(websocket, frames) do
    Enum.reduce_while(frames, {:cont, websocket}, fn
      {:close, code, reason}, _acc -> {:halt, {:ok, websocket, code, reason}}
      _frame, acc -> {:cont, acc}
    end)
  end

  defp client_websocket_frame(fin?, opcode, payload) do
    mask = :crypto.strong_rand_bytes(4)
    first_byte = Bitwise.bor(if(fin?, do: 0x80, else: 0x00), websocket_opcode(opcode))
    payload_size = byte_size(payload)

    header =
      cond do
        payload_size <= 125 ->
          <<first_byte, Bitwise.bor(0x80, payload_size)>>

        payload_size <= 65_535 ->
          <<first_byte, Bitwise.bor(0x80, 126), payload_size::16>>

        true ->
          <<first_byte, Bitwise.bor(0x80, 127), payload_size::64>>
      end

    [header, mask, mask_websocket_payload(payload, mask)]
  end

  defp websocket_opcode(:continuation), do: 0x0
  defp websocket_opcode(:text), do: 0x1

  defp mask_websocket_payload(payload, mask) do
    payload
    |> :binary.bin_to_list()
    |> Enum.with_index()
    |> Enum.map(fn {byte, index} ->
      Bitwise.bxor(byte, :binary.at(mask, rem(index, 4)))
    end)
    |> :binary.list_to_bin()
  end

  def receive_websocket_frames_by_type(required_types, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    collect_websocket_frames_by_type(
      required_types,
      MapSet.new(required_types),
      %{},
      [],
      deadline
    )
  end

  def collect_websocket_frames_by_type(
        required_types,
        required_type_set,
        frames,
        collected_types,
        deadline
      ) do
    if MapSet.subset?(required_type_set, MapSet.new(Map.keys(frames))) do
      frames
    else
      remaining_ms = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {:websocket_frame, frame} ->
          decoded_frame = CodexPooler.JSON.decode!(frame)
          decoded_type = decoded_frame["type"]
          collected_types = [decoded_type | collected_types]

          frames =
            if MapSet.member?(required_type_set, decoded_type) do
              Map.put(frames, decoded_type, decoded_frame)
            else
              frames
            end

          collect_websocket_frames_by_type(
            required_types,
            required_type_set,
            frames,
            collected_types,
            deadline
          )
      after
        remaining_ms ->
          missing_types = Enum.reject(required_types, &Map.has_key?(frames, &1))

          flunk("""
          missing websocket event types: #{inspect(missing_types)}
          collected websocket event types: #{inspect(Enum.reverse(collected_types))}
          """)
      end
    end
  end

  @spec receive_socket_push(map()) :: tuple()
  def receive_socket_push(state) do
    await_socket_push(state, System.monotonic_time(:millisecond) + @detection_timeout_ms)
  end

  defp await_socket_push(state, deadline) do
    receive do
      {:native_response_steering_prepare, _caller, _ref, _context, _callbacks} = message ->
        assert {:ok, state} = CodexResponsesSocket.handle_info(message, state)
        await_socket_push(state, deadline)

      {:codex_response_chunk, _task_pid, frame} = message ->
        case CodexResponsesSocket.handle_info(message, state) do
          {:push, _push, state} = result ->
            if internal_control_frame?(frame), do: await_socket_push(state, deadline), else: result

          {:ok, state} ->
            await_socket_push(state, deadline)

          result ->
            result
        end
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("expected websocket response chunk")
    end
  end

  defp internal_control_frame?(frame) when is_binary(frame) do
    StreamProtocol.internal_control_event?(frame)
  end

  # Takes only the task's result. The activity token the task reported ahead of
  # it stays unprocessed, so the socket settles the task as untracked and the
  # task stays parked on its delivery acknowledgement until the socket process
  # exits. Use receive_socket_turn_done/2 to model the WebSock loop.
  def receive_socket_done(state, timeout_ms \\ @detection_timeout_ms) do
    receive do
      {:codex_response_done, pid, result} ->
        CodexResponsesSocket.handle_info({:codex_response_done, pid, result}, state)
    after
      timeout_ms -> flunk("expected websocket response completion")
    end
  end

  # Drives a turn's completion the way the WebSock loop does: the activity
  # token the task reports ahead of its result is taken in mailbox order, and
  # the delivery completion the socket schedules for itself while handling the
  # result is processed, so the task receives its delivery acknowledgement and
  # exits. The turn must have pushed its terminal first, as on a real socket.
  @spec receive_socket_turn_done(map(), non_neg_integer()) :: tuple()
  def receive_socket_turn_done(state, timeout_ms \\ @detection_timeout_ms) do
    await_socket_turn_done(state, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp await_socket_turn_done(state, deadline) do
    receive do
      {:native_response_steering_prepare, _caller, _ref, _context, _callbacks} = message ->
        assert {:ok, state} = CodexResponsesSocket.handle_info(message, state)
        await_socket_turn_done(state, deadline)

      {:websocket_response_activity, _pid, _token} = message ->
        assert {:ok, state} = CodexResponsesSocket.handle_info(message, state)
        await_socket_turn_done(state, deadline)

      {:direct_request_cleanup, _pid, _ref, _receipt} = message ->
        assert {:ok, state} = CodexResponsesSocket.handle_info(message, state)
        await_socket_turn_done(state, deadline)

      {:codex_response_done, pid, result} ->
        {:codex_response_done, pid, result}
        |> CodexResponsesSocket.handle_info(state)
        |> complete_scheduled_socket_delivery(pid)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> flunk("expected websocket response completion")
    end
  end

  defp complete_scheduled_socket_delivery({:ok, state}, pid),
    do: {:ok, process_scheduled_socket_delivery(state, pid)}

  defp complete_scheduled_socket_delivery({:push, frame, state}, pid),
    do: {:push, frame, process_scheduled_socket_delivery(state, pid)}

  defp complete_scheduled_socket_delivery(result, _pid), do: result

  # The socket schedules delivery completion with a message to itself, so it
  # is already in the mailbox when the result callback returns.
  defp process_scheduled_socket_delivery(state, pid) do
    receive do
      {:websocket_response_delivery_complete, ^pid, token} ->
        message = {:websocket_response_delivery_complete, pid, token}

        case CodexResponsesSocket.handle_info(message, state) do
          {:ok, state} -> state
          other -> flunk("delivery completion did not keep the socket open: #{elem(other, 0)}")
        end
    after
      0 -> state
    end
  end

  # Failure-detection budget for response tasks a finished socket must release;
  # never a scenario timer.
  @response_task_release_detection_ms 15_000

  @doc """
  Asserts that no response task registered with `socket` as its parent is
  still parked on a delivery acknowledgement: each exits within the detection
  budget and leaves no activity registry entry. A task still parked when the
  budget runs out is killed so it cannot leak into later tests.
  """
  def assert_socket_response_tasks_released!(socket \\ self()) do
    registered = socket_response_activities(socket)
    monitors = Map.new(registered, &{Process.monitor(&1.pid), &1.pid})
    deadline = System.monotonic_time(:millisecond) + @response_task_release_detection_ms
    parked = await_response_tasks_down(monitors, deadline)

    if map_size(parked) > 0 do
      Enum.each(parked, fn {ref, pid} ->
        Process.demonitor(ref, [:flush])
        Process.exit(pid, :kill)
      end)

      flunk(
        "#{map_size(parked)} of #{length(registered)} response tasks still parked " <>
          "on a delivery acknowledgement after the socket finished"
      )
    end

    assert socket_response_activities(socket) == []
    :ok
  end

  defp socket_response_activities(socket),
    do: Enum.filter(ActivityRegistry.activities(), &(Map.get(&1, :direct_parent) == socket))

  defp await_response_tasks_down(monitors, _deadline) when map_size(monitors) == 0,
    do: monitors

  defp await_response_tasks_down(monitors, deadline) do
    receive do
      {:DOWN, ref, :process, _pid, _reason} when is_map_key(monitors, ref) ->
        await_response_tasks_down(Map.delete(monitors, ref), deadline)
    after
      max(deadline - System.monotonic_time(:millisecond), 0) -> monitors
    end
  end

  def assignment_for_response("resp_ws_first", first_assignment, _second_assignment),
    do: first_assignment

  def assignment_for_response("resp_ws_second", _first_assignment, second_assignment),
    do: second_assignment

  def create_backend_file!(setup, file_name, file_size) do
    conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("content-type", "application/json")
      |> Phoenix.ConnTest.dispatch(CodexPoolerWeb.Endpoint, :post, ~p"/backend-api/files", %{
        "file_name" => file_name,
        "file_size" => file_size,
        "use_case" => "codex"
      })

    assert %{"file_id" => file_id} = json_response(conn, 200)
    file_id
  end

  def create_and_finalize_backend_file!(setup, file_name, file_size) do
    file_id = create_backend_file!(setup, file_name, file_size)

    conn =
      build_conn()
      |> auth(setup)
      |> Phoenix.ConnTest.dispatch(
        CodexPoolerWeb.Endpoint,
        :post,
        ~p"/backend-api/files/#{file_id}/uploaded",
        %{}
      )

    assert %{"status" => "success"} = json_response(conn, 200)
    file_id
  end

  def swap_upstream_base_url!(setup, upstream) do
    base_url = FakeUpstream.url(upstream)

    identity =
      setup.identity
      |> Ecto.Changeset.change(%{metadata: %{"base_url" => base_url}})
      |> Repo.update!()

    assignment =
      setup.assignment
      |> Ecto.Changeset.change(%{metadata: %{"base_url" => base_url}})
      |> Repo.update!()

    %{setup | identity: identity, assignment: assignment}
  end

  def response_affinity_file_fixture(setup, assignment, identity, attrs) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    expires_at = Keyword.get(attrs, :expires_at, DateTime.add(now, 3600, :second))

    %FileRecord{}
    |> FileRecord.changeset(%{
      pool_id: setup.pool.id,
      api_key_id: setup.api_key.id,
      file_id: Keyword.fetch!(attrs, :file_id),
      purpose: "user_data",
      filename: Keyword.get(attrs, :filename, "sample.txt"),
      byte_size: Keyword.get(attrs, :byte_size, 12),
      status: Keyword.get(attrs, :status, "pending_upload"),
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      finalize_status: Keyword.get(attrs, :finalize_status, "pending"),
      expires_at: expires_at,
      metadata: %{},
      created_at: now,
      updated_at: now
    })
    |> Repo.insert!()
  end
end
