defmodule CodexPoolerWeb.Runtime.BackendCodexControllerTest do
  use CodexPoolerWeb.ConnCase, async: false

  @detection_timeout_ms 15_000

  defmodule KeepaliveNotifyingAdapter do
    @moduledoc false

    def chunk(%{adapter: adapter, payload: payload} = state, chunk) do
      result = adapter.chunk(payload, chunk)

      case result do
        :ok ->
          notify_after_keepalive(state, chunk)
          :ok

        {:ok, body, next_payload} ->
          notify_after_keepalive(state, chunk)
          {:ok, body, %{state | payload: next_payload}}

        {:error, _reason} = error ->
          error
      end
    end

    defp notify_after_keepalive(%{notify: notify, release_ref: release_ref}, chunk) do
      if IO.iodata_to_binary(chunk) == ": keepalive\n\n" do
        send(notify, {:stream_keepalive_written, release_ref})
      end
    end
  end

  alias CodexPooler.Upstreams.Quota.Windows, as: QuotaWindows
  alias CodexPooler.Upstreams.Quota.Windows.EvidenceStore
  alias CodexPooler.Upstreams.Quota.Windows.UsageCoherence
  alias Ecto.Adapters.SQL.Sandbox, as: Sandbox
  alias Finch.Pool.Manager, as: FinchPoolManager

  import Ecto.Query
  import ExUnit.CaptureLog
  import CodexPooler.PoolerFixtures
  import CodexPoolerWeb.Runtime.BackendCodexTestSupport

  alias CodexPooler.Access
  alias CodexPooler.Accounting.{Attempt, Request, RequestLogFact, RequestLogs}
  alias CodexPooler.Accounting.LedgerEntry
  alias CodexPooler.Accounting.RequestLifecycle.WindowUsage
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Events.OutboxDispatcher
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Files
  alias CodexPooler.Files.FileRecord
  alias CodexPooler.Gateway.Metadata
  alias CodexPooler.Gateway.Metadata.CodexCatalog
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Payloads.TransportEnvelope
  alias CodexPooler.Gateway.Routing.CandidateEligibility
  alias CodexPooler.Gateway.Transports.BoundedResponseBody
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol.SSEParser
  alias CodexPooler.Gateway.Usage

  alias CodexPooler.Gateway.Persistence.{
    BridgeDemotion,
    BridgeSessionAlias,
    CodexSession,
    CodexTurn,
    RoutingCircuitState
  }

  alias CodexPooler.Gateway, as: RuntimeGateway
  alias CodexPooler.Gateway.Websocket, as: Gateway
  alias CodexPooler.Pools
  alias CodexPooler.Pools.ModelServingOverride
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Assignments.PoolAssignments
  alias CodexPooler.Upstreams.CodexClientIdentity
  alias CodexPooler.Upstreams.Lifecycle.CredentialFencing
  alias CodexPooler.Upstreams.Lifecycle.IdentityLifecycle
  alias CodexPooler.Upstreams.Quota.AccountAvailabilityStore
  alias CodexPooler.Upstreams.Reconciliation.PoolReconciliation
  alias CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport

  @preservation_model "gpt-4o"
  @reasoning_denial_message "reasoning effort is not available for this API key"
  @native_response_control_headers [
    "openai-model",
    "x-reasoning-included",
    "x-codex-safety-buffering-enabled",
    "x-codex-safety-buffering-faster-model"
  ]
  @canonical_full_failure_body %{
    "error" => %{
      "code" => "server_error",
      "message" => "upstream request failed",
      "type" => "server_error"
    }
  }

  setup context do
    if context[:committed_event_dispatcher] do
      CodexPooler.DataCase.stop_sandbox(context.sandbox_owner, context.sandbox_settings_cache)
      owner = Sandbox.start_owner!(Repo, sandbox: false, shared: true)
      on_exit(fn -> Sandbox.stop_owner(owner) end)
      start_supervised!({OutboxDispatcher, enabled: true, name: nil})
    end

    :ok
  end

  @tag :native_sse_epoch_stale
  test "native SSE epoch-stale refusal after authentication returns 401 without upstream work" do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_run"}))
    setup = gateway_setup(upstream)
    ref = make_ref()
    parent = self()

    task =
      Task.async(fn ->
        Sandbox.allow(Repo, parent, self())
        reservation = CodexPooler.Accounting.Lifecycle.RequestLifecycle.Reservation
        service = CodexPooler.Gateway.Runtime.Service

        Process.put(
          {reservation, :runtime_authorization_barrier},
          {parent, ref, {:reserve, :before}}
        )

        Process.put({service, :runtime_authorization_barrier}, {parent, ref, {:reserve, :before}})

        Phoenix.ConnTest.build_conn()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("epoch stale controller race"),
          "stream" => true
        })
      end)

    assert_receive {:runtime_authorization_barrier, ^ref, :reserve, :before, _pid}

    setup.api_key
    |> Ecto.Changeset.change(runtime_revocation_epoch: setup.api_key.runtime_revocation_epoch + 1)
    |> Repo.update!()

    send(task.pid, {:runtime_authorization_release, ref})
    conn = Task.await(task, 15_000)

    assert %{"error" => %{"code" => "api_key_runtime_epoch_stale"}} = json_response(conn, 401)
    assert FakeUpstream.count(upstream) == 0

    assert [
             %Request{status: "rejected", last_error_code: "api_key_runtime_epoch_stale"} =
               request
           ] =
             Repo.all(Request)

    assert request.response_status_code == 401
    assert request.api_key_id == setup.api_key.id
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  defp assert_sse_race(setup, upstream, code, mutation) do
    ref = make_ref()
    parent = self()

    task =
      Task.async(fn ->
        Sandbox.allow(Repo, parent, self())
        reservation = CodexPooler.Accounting.Lifecycle.RequestLifecycle.Reservation
        service = CodexPooler.Gateway.Runtime.Service

        Process.put(
          {reservation, :runtime_authorization_barrier},
          {parent, ref, {:reserve, :before}}
        )

        Process.put(
          {service, :runtime_authorization_barrier},
          {parent, ref, {:reserve, :before}}
        )

        Phoenix.ConnTest.build_conn()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("lifecycle race"),
          "stream" => true
        })
      end)

    assert_receive {:runtime_authorization_barrier, ^ref, :reserve, :before, _pid}
    mutation.(setup)
    send(task.pid, {:runtime_authorization_release, ref})
    conn = Task.await(task, 15_000)

    assert %{"error" => %{"code" => ^code}} = json_response(conn, 401)
    assert [%Request{status: "rejected", last_error_code: ^code} = request] = Repo.all(Request)
    assert request.response_status_code == 401
    assert request.api_key_id == setup.api_key.id
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
    assert FakeUpstream.count(upstream) == 0
  end

  for {status, code} <- [{"paused", "api_key_paused"}, {"revoked", "api_key_revoked"}] do
    @tag :native_sse_disabled
    test "native SSE #{status} refusal after authentication" do
      upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_run"}))
      setup = gateway_setup(upstream)

      assert_sse_race(setup, upstream, unquote(code), fn setup ->
        setup.api_key
        |> Ecto.Changeset.change(status: unquote(status))
        |> Repo.update!()
      end)
    end
  end

  @tag :native_sse_expired
  test "native SSE expired refusal after authentication" do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_run"}))
    setup = gateway_setup(upstream)

    assert_sse_race(setup, upstream, "api_key_expired", fn setup ->
      setup.api_key
      |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -60, :second))
      |> Repo.update!()
    end)
  end

  @tag :native_sse_pool_inactive
  test "native SSE pool inactive refusal after authentication" do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_run"}))
    setup = gateway_setup(upstream)

    assert_sse_race(setup, upstream, "pool_inactive", fn setup ->
      Repo.update!(Ecto.Changeset.change(setup.pool, status: "disabled"))
    end)
  end

  @tag :native_sse_deleted
  test "native SSE physical key deletion after authentication retains a rejected request without reservation" do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_run"}))
    supervisor = start_supervised!(Task.Supervisor)
    parent = self()
    ref = make_ref()

    # Keep fixture creation transactional until its exact cleanup is registered.
    fixture_task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        unboxed_run(fn ->
          Repo.transaction(fn ->
            setup = gateway_setup(upstream)
            send(parent, {:fixture_prepared, ref, setup, self()})

            receive do
              {:commit_fixture, ^ref} -> setup
            after
              15_000 -> Repo.rollback(:fixture_commit_timeout)
            end
          end)
        end)
      end)

    assert_receive {:fixture_prepared, ^ref, setup, fixture_pid}, 15_000
    creator_id = setup.api_key.created_by_user_id

    on_exit(fn ->
      CodexPooler.UnboxedFixture.run_unboxed(fn ->
        cleanup_unboxed_pool!(setup)
        CodexPooler.AccountsFixtures.delete_unreferenced_fixture_owners!([creator_id])
      end)
    end)

    send(fixture_pid, {:commit_fixture, ref})
    assert {:ok, ^setup} = Task.await(fixture_task, 15_000)

    request_task =
      Task.Supervisor.async_nolink(supervisor, fn ->
        unboxed_run(fn ->
          Repo.checkout(fn ->
            [[backend_pid]] = Repo.query!("SELECT pg_backend_pid()").rows
            send(parent, {:request_backend, ref, backend_pid})

            Process.put(
              {CodexPooler.Gateway.Runtime.Service, :runtime_authorization_barrier},
              {parent, ref, {:reserve, :before}}
            )

            Phoenix.ConnTest.build_conn()
            |> auth(setup)
            |> post("/backend-api/codex/responses", %{
              "model" => setup.model.exposed_model_id,
              "input" => native_text_input("physical deletion controller race"),
              "stream" => true
            })
          end)
        end)
      end)

    request_monitor = Process.monitor(request_task.pid)
    assert_receive {:request_backend, ^ref, request_backend}, 15_000

    assert_receive {:runtime_authorization_barrier, ^ref, :reserve, :before, request_pid},
                   15_000

    deletion_backend =
      CodexPooler.UnboxedFixture.run_unboxed(fn ->
        Repo.checkout(fn ->
          [[backend_pid]] = Repo.query!("SELECT pg_backend_pid()").rows
          Repo.delete!(setup.api_key)
          assert Repo.get(Access.APIKey, setup.api_key.id) == nil
          backend_pid
        end)
      end)

    assert deletion_backend != request_backend
    send(request_pid, {:runtime_authorization_release, ref})
    conn = Task.await(request_task, 15_000)
    assert_receive {:DOWN, ^request_monitor, :process, _, :normal}, 15_000

    assert %{
             "error" => %{
               "code" => "api_key_missing",
               "type" => "invalid_request_error",
               "message" => "api key is required"
             }
           } = json_response(conn, 401)

    assert [%Request{} = request] =
             Repo.all(from r in Request, where: r.pool_id == ^setup.pool.id)

    assert request.status == "rejected"
    assert request.last_error_code == "api_key_missing"
    assert request.response_status_code == 401
    assert request.api_key_id == nil
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
    assert Repo.aggregate(from(l in LedgerEntry, where: l.pool_id == ^setup.pool.id), :count) == 0
    assert FakeUpstream.count(upstream) == 0
  end

  @code_mode_turn_metadata_projection_routes [
    %{
      local_path: "/backend-api/codex/responses",
      canonical_upstream_path: "/backend-api/codex/responses",
      compact?: false,
      fake_response:
        FakeUpstream.json_response(%{
          "id" => "resp_code_mode_turn_metadata_responses",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
    },
    %{
      local_path: "/backend-api/codex/v1/responses",
      canonical_upstream_path: "/backend-api/codex/responses",
      compact?: false,
      fake_response:
        FakeUpstream.json_response(%{
          "id" => "resp_code_mode_turn_metadata_v1_responses",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
    },
    %{
      local_path: "/backend-api/codex/responses/compact",
      canonical_upstream_path: "/backend-api/codex/responses/compact",
      compact?: true,
      fake_response:
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
    },
    %{
      local_path: "/backend-api/codex/v1/responses/compact",
      canonical_upstream_path: "/backend-api/codex/responses/compact",
      compact?: true,
      fake_response:
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
    }
  ]

  test "backend Responses HTTP and SSE enforce native reasoning aliases before dispatch", %{
    conn: conn
  } do
    cases = [
      {false, %{"reasoning_effort" => "high"}, "reasoning.effort", "high"},
      {true, %{"reasoningEffort" => "custom-above-policy"}, "reasoning.effort", "unknown"}
    ]

    for {stream?, effort_payload, param, persisted_effort} <- cases do
      upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
      setup = gateway_setup(upstream)
      set_reasoning_policy!(setup, maximum_reasoning_effort: "medium")

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/backend-api/codex/responses",
          Map.merge(
            %{
              "model" => setup.model.exposed_model_id,
              "input" => native_text_input("synthetic"),
              "stream" => stream?
            },
            effort_payload
          )
        )

      assert %{
               "error" => %{
                 "code" => "reasoning_effort_not_allowed",
                 "message" => @reasoning_denial_message,
                 "param" => ^param
               }
             } = json_response(response, 400)

      assert FakeUpstream.count(upstream) == 0
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "rejected"
      assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
      assert ledger_entry_kinds(request) == []

      assert get_in(request.request_metadata, ["gateway_denial", "reasoning_policy"]) == %{
               "policy_mode" => "allow_up_to",
               "configured_effort" => "medium",
               "requested_effort" => persisted_effort,
               "applied_effort" => nil
             }
    end
  end

  test "backend Responses HTTP applies allowed, omitted, exact, and unrestricted aliases", %{
    conn: conn
  } do
    cases = [
      {[maximum_reasoning_effort: "medium"], %{}, "medium", "allow_up_to"},
      {[maximum_reasoning_effort: "high"], %{"reasoning_effort" => "low"}, "low", "allow_up_to"},
      {[enforced_reasoning_effort: "high"], %{"reasoningEffort" => "low"}, "high", "always_use"},
      {[], %{}, nil, "unrestricted"},
      {[], %{"reasoning" => %{"effort" => "focused"}}, "focused", "unrestricted"}
    ]

    for {policy, effort_payload, expected_effort, expected_mode} <- cases do
      upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_backend_policy"}))
      setup = gateway_setup(upstream)
      set_reasoning_policy!(setup, policy)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/backend-api/codex/responses",
          Map.merge(
            %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic")},
            effort_payload
          )
        )

      assert %{"id" => "resp_backend_policy"} = json_response(response, 200)
      assert [captured] = FakeUpstream.requests(upstream)
      assert get_in(captured.json, ["reasoning", "effort"]) == expected_effort
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert get_in(attempt.response_metadata, ["reasoning", "policy_mode"]) == expected_mode
      assert get_in(attempt.response_metadata, ["reasoning", "applied_effort"]) == expected_effort
    end
  end

  test "backend Chat enforces reasoning availability before dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
    setup = gateway_setup(upstream)
    set_reasoning_policy!(setup, maximum_reasoning_effort: "medium")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [%{"role" => "user", "content" => "Synthetic user"}],
        "reasoning_effort" => "high"
      })

    assert %{
             "error" => %{
               "code" => "reasoning_effort_not_allowed",
               "message" => @reasoning_denial_message,
               "param" => "reasoning_effort"
             }
           } = json_response(response, 400)

    assert FakeUpstream.count(upstream) == 0
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
    assert ledger_entry_kinds(request) == []

    assert get_in(request.request_metadata, ["gateway_denial", "reasoning_policy"]) == %{
             "policy_mode" => "allow_up_to",
             "configured_effort" => "medium",
             "requested_effort" => "high",
             "applied_effort" => nil
           }
  end

  test "backend Chat applies maximum and enforced reasoning policies", %{conn: conn} do
    cases = [
      {[maximum_reasoning_effort: "medium"], %{}, "medium", "allow_up_to"},
      {[enforced_reasoning_effort: "high"], %{"reasoning_effort" => "low"}, "high", "always_use"}
    ]

    for {policy, extra_payload, expected_effort, expected_mode} <- cases do
      upstream = start_upstream(backend_chat_completed_upstream())
      setup = gateway_setup(upstream)
      set_reasoning_policy!(setup, policy)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/backend-api/codex/v1/chat/completions",
          Map.merge(
            %{
              "model" => setup.model.exposed_model_id,
              "messages" => [%{"role" => "user", "content" => "Synthetic user"}]
            },
            extra_payload
          )
        )

      assert %{"id" => "resp_backend_chat_reasoning_policy"} = json_response(response, 200)
      assert [captured] = FakeUpstream.requests(upstream)
      assert get_in(captured.json, ["reasoning", "effort"]) == expected_effort
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert get_in(attempt.response_metadata, ["reasoning", "policy_mode"]) == expected_mode
      assert get_in(attempt.response_metadata, ["reasoning", "applied_effort"]) == expected_effort
    end
  end

  defmodule ClosedChunkAdapter do
    def chunk(_payload, _chunk), do: {:error, :closed}
  end

  test "GET /backend-api/codex/models returns Codex-specific shape", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-request-id", Ecto.UUID.generate())
      |> auth(setup)
      |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["slug"] == setup.model.exposed_model_id
    assert model["description"] == setup.model.display_name

    assert model["supported_reasoning_levels"] == [
             %{"description" => "low", "effort" => "low"},
             %{"description" => "medium", "effort" => "medium"},
             %{"description" => "high", "effort" => "high"},
             %{"description" => "xhigh", "effort" => "xhigh"}
           ]

    assert model["shell_type"] == "shell_command"
    assert model["visibility"] == "list"
    assert model["base_instructions"] == ""
    assert model["truncation_policy"] == %{"mode" => "bytes", "limit" => 10_000}
    assert model["include_skills_usage_instructions"] == false
    assert model["supports_parallel_tool_calls"] == setup.model.supports_tools
    assert model["input_modalities"] == ["text"]
    assert model["upstream_model_id"] == setup.model.upstream_model_id
    assert model["supported_in_api"] == true
    assert [etag] = get_resp_header(conn, "etag")
    assert etag == CodexCatalog.etag(%{"models" => [model]})
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/models"
    assert request.transport == "http_json"
    assert request.status == "succeeded"
    assert request.upstream_account_label == setup.identity.account_label
    assert is_nil(request.upstream_account_email)
    assert request.request_metadata["operation"] == "models"
    assert request.request_metadata["model_source"]["upstream_identity_id"] == setup.identity.id
  end

  test "both backend model aliases return the exact policy-visible body ETag", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    %{assignment: denied_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Policy denied catalog upstream"
      })

    denied_model =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-backend-policy-denied-etag",
        upstream_model_id: "provider-gpt-backend-policy-denied-etag",
        display_name: "Backend Policy Denied ETag",
        metadata: %{
          "source_assignment_ids" => [denied_assignment.id],
          "source_assignment_models" => %{
            denied_assignment.id => pristine_catalog_source("gpt-backend-policy-denied-etag", "policy-denied")
          }
        }
      })

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [setup.model.exposed_model_id])
    |> Repo.update!()

    responses =
      for endpoint <- ["/backend-api/codex/models", "/backend-api/codex/v1/models"] do
        response = conn |> recycle() |> auth(setup) |> get(endpoint)
        body = json_response(response, 200)

        assert Enum.map(body["models"], & &1["slug"]) == [setup.model.exposed_model_id]
        refute Enum.any?(body["models"], &(&1["slug"] == denied_model.exposed_model_id))
        assert get_resp_header(response, "etag") == [CodexCatalog.etag(body)]

        {response.resp_body, get_resp_header(response, "etag")}
      end

    assert [{body_bytes, [etag_bytes]}, {body_bytes, [etag_bytes]}] = responses
    assert "W/\"cp-models-v1-" <> _digest = etag_bytes
    assert String.ends_with?(etag_bytes, "\"")

    setup.api_key
    |> Ecto.Changeset.change(
      allowed_model_identifiers: [
        setup.model.exposed_model_id,
        denied_model.exposed_model_id
      ]
    )
    |> Repo.update!()

    changed_response = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
    changed_body = json_response(changed_response, 200)

    assert Enum.map(changed_body["models"], & &1["slug"]) ==
             Enum.sort([setup.model.exposed_model_id, denied_model.exposed_model_id])

    refute changed_response.resp_body == body_bytes
    refute get_resp_header(changed_response, "etag") == [etag_bytes]

    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id), :count) == 3
    assert FakeUpstream.count(upstream) == 0
  end

  test "backend catalog serves the oldest pristine partition and ignores non-selected divergence",
       %{
         conn: conn
       } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    %{assignment: matching_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Synthetic matching catalog source"
      })

    %{assignment: divergent_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Synthetic divergent catalog source"
      })

    source = pristine_catalog_source(setup.model.exposed_model_id, "selected")
    divergent = pristine_catalog_source(setup.model.exposed_model_id, "divergent-one")

    model =
      setup.model
      |> Ecto.Changeset.change(
        source_assignment_count: 3,
        metadata: %{
          "upstream_model" => %{"description" => "lossy aggregate must not emit"},
          "source_assignment_ids" => Enum.sort([setup.assignment.id, matching_assignment.id, divergent_assignment.id]),
          "source_assignment_models" => %{
            setup.assignment.id => source,
            matching_assignment.id => source,
            divergent_assignment.id => divergent
          }
        }
      )
      |> Repo.update!()

    first = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
    first_body = json_response(first, 200)
    [first_etag] = get_resp_header(first, "etag")

    assert hd(first_body["models"])["future_schema_field"] == source["future_schema_field"]

    assert first_etag == CodexCatalog.etag(first_body)

    model
    |> Ecto.Changeset.change(
      metadata:
        put_in(
          model.metadata,
          ["source_assignment_models", divergent_assignment.id],
          pristine_catalog_source(setup.model.exposed_model_id, "divergent-two")
        )
    )
    |> Repo.update!()

    second = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/v1/models")
    second_body = json_response(second, 200)

    assert second_body == first_body
    assert second.resp_body == first.resp_body
    assert get_resp_header(second, "etag") == [first_etag]
    assert FakeUpstream.count(upstream) == 0
  end

  test "backend catalog omits a model with no valid routable pristine source", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    setup.model
    |> Ecto.Changeset.change(
      metadata: %{
        "source_assignment_ids" => [setup.assignment.id],
        "source_assignment_models" => %{
          setup.assignment.id => "not-a-map"
        },
        "upstream_model" => pristine_catalog_source(setup.model.exposed_model_id, "aggregate")
      }
    )
    |> Repo.update!()

    response = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
    body = json_response(response, 200)

    assert body == %{"models" => []}
    assert get_resp_header(response, "etag") == [CodexCatalog.etag(body)]
    refute response.resp_body =~ "aggregate"
    assert FakeUpstream.count(upstream) == 0
  end

  test "backend model aliases expose fresh effective Pool modes without leaking hidden modes", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "source_assignment_models" => %{
            "placeholder" => pristine_catalog_source("gpt-test-model", "placeholder-serving-mode")
          },
          "use_responses_lite" => true
        }
      )

    setup.model
    |> Ecto.Changeset.change(
      metadata: %{
        "source_assignment_ids" => [setup.assignment.id],
        "source_assignment_models" => %{
          setup.assignment.id =>
            setup.model.exposed_model_id
            |> pristine_catalog_source("visible-serving-mode")
            |> Map.put("use_responses_lite", true)
        },
        "use_responses_lite" => false
      }
    )
    |> Repo.update!()

    %{assignment: hidden_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Policy hidden serving-mode upstream"
      })

    hidden_model =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-hidden-serving-mode",
        upstream_model_id: "provider-gpt-hidden-serving-mode",
        display_name: "Hidden Serving Mode",
        metadata: %{
          "source_assignment_ids" => [hidden_assignment.id],
          "source_assignment_models" => %{
            hidden_assignment.id => pristine_catalog_source("gpt-hidden-serving-mode", "hidden-serving-mode")
          }
        }
      })

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [setup.model.exposed_model_id])
    |> Repo.update!()

    insert_model_serving_override!(setup.pool.id, hidden_model.exposed_model_id, "lite")
    insert_model_serving_override!(setup.pool.id, "gpt-stale-serving-mode", "lite")

    auto_response = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
    assert %{"models" => [%{"use_responses_lite" => true}]} = json_response(auto_response, 200)

    visible_override =
      insert_model_serving_override!(setup.pool.id, setup.model.exposed_model_id, "full")

    full_aliases =
      for endpoint <- ["/backend-api/codex/models", "/backend-api/codex/v1/models"] do
        response = conn |> recycle() |> auth(setup) |> get(endpoint)
        assert %{"models" => [model]} = json_response(response, 200)
        assert model["slug"] == setup.model.exposed_model_id
        assert model["use_responses_lite"] == false
        {response.resp_body, get_resp_header(response, "etag")}
      end

    assert [{full_body, [full_etag]}, {full_body, [full_etag]}] = full_aliases
    refute full_etag in get_resp_header(auto_response, "etag")

    visible_override
    |> Ecto.Changeset.change(mode: "lite", updated_at: DateTime.utc_now())
    |> Repo.update!()

    lite_response = conn |> recycle() |> auth(setup) |> get("/backend-api/codex/models")
    assert %{"models" => [lite_model]} = json_response(lite_response, 200)
    assert lite_model["use_responses_lite"] == true
    refute lite_response.resp_body == full_body
    refute get_resp_header(lite_response, "etag") == [full_etag]

    public_response = conn |> recycle() |> auth(setup) |> get("/v1/models")
    assert %{"object" => "list", "data" => [public_model]} = json_response(public_response, 200)
    assert public_model["id"] == setup.model.exposed_model_id
    refute Map.has_key?(public_model, "use_responses_lite")

    unauthorized = conn |> recycle() |> get("/backend-api/codex/models")
    assert %{"error" => %{"code" => "api_key_missing"}} = json_response(unauthorized, 401)
    refute unauthorized.resp_body =~ "use_responses_lite"
    refute unauthorized.resp_body =~ hidden_model.exposed_model_id
    refute unauthorized.resp_body =~ "gpt-stale-serving-mode"

    requests = Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))
    assert length(requests) == 5
    assert Enum.all?(requests, &(&1.upstream_account_label == setup.identity.account_label))
    assert FakeUpstream.count(upstream) == 0
  end

  for {path, kind} <- [
        {"/backend-api/codex/responses", :responses},
        {"/backend-api/codex/v1/responses", :responses},
        {"/backend-api/codex/v1/chat/completions", :chat}
      ],
      stream? <- [false, true] do
    @tag :model_serving_modes
    @tag mode_path: path, mode_kind: kind, mode_stream: stream?
    test "backend response alias #{path} keeps the selected Pool model mode with stream=#{stream?}", %{conn: conn, mode_path: path, mode_kind: kind, mode_stream: stream?} do
      upstream = start_upstream(backend_mode_matrix_upstream(kind, stream?))
      setup = gateway_setup(upstream)
      payload = backend_mode_matrix_payload(setup, kind, stream?)

      put_model_serving_mode!(setup, "full")

      full_response =
        conn
        |> recycle()
        |> put_req_header("x-openai-internal-codex-responses-lite", "client-spoofed-lite")
        |> auth(setup)
        |> post(path, payload)

      assert_backend_mode_matrix_response!(full_response, kind, stream?)

      put_model_serving_mode!(setup, "lite")

      lite_response =
        conn
        |> recycle()
        |> put_req_header("x-openai-internal-codex-responses-lite", "client-spoofed-lite")
        |> auth(setup)
        |> post(path, payload)

      assert_backend_mode_matrix_response!(lite_response, kind, stream?)

      assert [full_capture, lite_capture] = FakeUpstream.requests(upstream)
      assert full_capture.path == "/backend-api/codex/responses"
      assert lite_capture.path == "/backend-api/codex/responses"
      assert full_capture.json["model"] == setup.model.upstream_model_id
      assert lite_capture.json["model"] == setup.model.upstream_model_id
      assert_backend_mode_matrix_bodies!(full_capture, lite_capture, kind)

      assert_backend_mode_matrix_headers!(full_capture, lite_capture)

      assert_backend_mode_matrix_metadata!(setup, ["full", "lite"])
    end
  end

  # A Full request that omits `instructions` is sent upstream with an empty `instructions` string, and Lite removes the key again, so
  # a Lite request that omits it carries no top-level `instructions` and no instructions message. The upstream double records both.
  for stream? <- [false, true] do
    @tag :model_serving_modes
    @tag mode_stream: stream?
    test "native Responses without instructions sends an empty string in Full and none in Lite with stream=#{stream?}", %{conn: conn, mode_stream: stream?} do
      upstream = start_upstream(backend_mode_matrix_upstream(:responses, stream?))
      setup = gateway_setup(upstream)
      payload = backend_mode_matrix_payload(setup, :responses, stream?)
      refute Map.has_key?(payload, "instructions")

      for mode <- ["full", "lite"] do
        put_model_serving_mode!(setup, mode)
        response = conn |> recycle() |> auth(setup) |> post("/backend-api/codex/responses", payload)
        assert_backend_mode_matrix_response!(response, :responses, stream?)
      end

      assert [full_capture, lite_capture] = FakeUpstream.requests(upstream)
      assert full_capture.path == "/backend-api/codex/responses"
      assert lite_capture.path == "/backend-api/codex/responses"
      assert full_capture.json["instructions"] == ""
      refute Map.has_key?(lite_capture.json, "instructions")

      assert Enum.map(lite_capture.json["input"], &Map.take(&1, ["type", "role"])) == [
               %{"type" => "additional_tools", "role" => "developer"},
               %{"type" => "message", "role" => "user"}
             ]

      assert_backend_mode_matrix_metadata!(setup, ["full", "lite"])
    end
  end

  # The compact route adds no `instructions` default: a compact request that omits the key reaches the upstream double without it, in Full and in
  # Lite alike, where an ordinary Responses request is sent with an empty string in Full.
  @tag :model_serving_modes
  test "native compact without instructions sends no instructions key in Full or Lite", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"output" => []}))
    setup = gateway_setup(upstream, compact?: true)

    for mode <- ["full", "lite"] do
      put_model_serving_mode!(setup, mode)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses/compact", %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic compact request")})

      assert response.status == 200
    end

    assert [full_capture, lite_capture] = FakeUpstream.requests(upstream)
    assert full_capture.path == "/backend-api/codex/responses/compact"
    assert lite_capture.path == "/backend-api/codex/responses/compact"
    refute Map.has_key?(full_capture.json, "instructions")
    refute Map.has_key?(lite_capture.json, "instructions")

    assert [full_request, lite_request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id, order_by: [asc: r.admitted_at]))
    assert Enum.map([full_request, lite_request], & &1.endpoint) == ["/backend-api/codex/responses/compact", "/backend-api/codex/responses/compact"]
    assert Enum.map([full_request, lite_request], &get_in(&1.request_metadata, ["routing", "model_serving_mode"])) == ["full", "lite"]
  end

  @tag :model_serving_modes
  test "Responses Lite rejects typed tool choice before upstream dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    put_model_serving_mode!(setup, "lite")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [],
        "tools" => [%{"type" => "custom", "name" => "typed_choice_fixture"}],
        "tool_choice" => %{"type" => "custom", "name" => "typed_choice_fixture"}
      })

    assert %{
             "error" => %{
               "code" => "unsupported_parameter",
               "param" => "tool_choice",
               "type" => "invalid_request_error"
             }
           } = json_response(response, 400)

    assert FakeUpstream.count(upstream) == 0
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "unsupported_parameter"
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0

    assert Repo.aggregate(
             from(entry in LedgerEntry, where: entry.request_id == ^request.id),
             :count
           ) == 0
  end

  @tag :model_serving_modes
  test "native Responses rejects scalar input and non-list tools before upstream dispatch in Full and Lite",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    for mode <- ["full", "lite"],
        {payload, param} <- [
          {%{"input" => "synthetic scalar input"}, "input"},
          {%{"input" => [], "tools" => "synthetic non-list tools"}, "tools"}
        ] do
      put_model_serving_mode!(setup, mode)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/backend-api/codex/responses",
          Map.put(payload, "model", setup.model.exposed_model_id)
        )

      assert %{
               "error" => %{
                 "code" => "invalid_request",
                 "param" => ^param,
                 "type" => "invalid_request_error"
               }
             } = json_response(response, 400)
    end

    assert FakeUpstream.count(upstream) == 0

    assert requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert length(requests) == 4
    assert Enum.all?(requests, &(&1.status == "rejected"))
    assert Enum.all?(requests, &(&1.last_error_code == "invalid_request"))

    assert requests
           |> Enum.map(&get_in(&1.request_metadata, ["gateway_denial", "param"]))
           |> Enum.sort() ==
             ["input", "input", "tools", "tools"]

    assert Repo.aggregate(
             from(a in Attempt, where: a.request_id in ^Enum.map(requests, & &1.id)),
             :count
           ) == 0

    assert Repo.aggregate(
             from(entry in LedgerEntry, where: entry.request_id in ^Enum.map(requests, & &1.id)),
             :count
           ) == 0
  end

  @tag :model_serving_modes
  test "backend pre-visible failover does not cross a divergent Lite schema partition", %{
    conn: conn
  } do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{
            "error" => %{
              "code" => "model_not_found",
              "type" => "invalid_request_error",
              "param" => "model"
            }
          },
          500
        )
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_mode_failover",
          "object" => "response",
          "status" => "completed",
          "output" => []
        })
      )

    setup = gateway_setup(first_upstream, exposed_model_id: "gpt-mode-failover")

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-mode-fallback", compact?: false)

    prime_routing_quota!(second.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        source_assignment_count: 2,
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id, second.assignment.id],
          "source_assignment_models" => %{
            setup.assignment.id => %{
              "slug" => setup.model.exposed_model_id,
              "use_responses_lite" => false
            },
            second.assignment.id => %{
              "slug" => setup.model.exposed_model_id,
              "use_responses_lite" => true
            }
          }
        }
      })
      |> Repo.update!()

    setup = %{setup | model: model}
    put_model_serving_mode!(setup, "lite")

    request_id =
      seed_preferring_assignment([setup.assignment.id, second.assignment.id], setup.assignment.id)

    response =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "synthetic mode failover input"}]
          }
        ]
      })

    assert %{"error" => %{"code" => "model_not_found"}} = json_response(response, 500)

    assert [%{json: first_payload}] = FakeUpstream.requests(first_upstream)
    assert FakeUpstream.requests(second_upstream) == []
    assert first_payload["model"] == setup.model.upstream_model_id

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0

    expected_mode_metadata = %{
      "model_serving_mode_configured" => "lite",
      "model_serving_mode" => "lite",
      "model_serving_mode_source" => "override"
    }

    assert Map.take(request.request_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.pool_upstream_assignment_id == setup.assignment.id

    assert Map.take(attempt.response_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata
  end

  @tag :sensitive_metadata_sanitization
  test "Full upstream 5xx failures expose one server-owned error and safe diagnostics", %{
    conn: conn
  } do
    sentinels = full_failure_sentinels()

    upstream =
      start_upstream(FakeUpstream.http_500_json_error(full_failure_payload(sentinels)))

    setup = gateway_setup(upstream)
    put_model_serving_mode!(setup, "full")

    {response, logs} =
      with_log(fn ->
        conn
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic Full failure request")
        })
      end)

    assert [captured] = FakeUpstream.requests(upstream)

    refute Map.has_key?(
             Map.new(captured.headers),
             "x-openai-internal-codex-responses-lite"
           )

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.response_status_code == 500
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    expected_mode_metadata = %{
      "model_serving_mode_configured" => "full",
      "model_serving_mode" => "full",
      "model_serving_mode_source" => "override"
    }

    assert Map.take(request.request_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 500
    assert attempt.network_error_code == "upstream_status"
    assert attempt.error_message == "upstream returned 500"
    assert attempt.response_metadata["error_kind"] == "upstream_status"

    assert Map.take(attempt.response_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata

    assert [%{denial_reason: "upstream_status", response_status_code: 500} = request_log] =
             RequestLogs.list(setup.pool.id, limit: 10).items

    audit_events = Repo.all(from(e in AuditEvent))

    sentinels_absent? =
      full_failure_sentinels_absent?(
        [response.resp_body, logs, request, attempt, request_log, audit_events],
        sentinels
      )

    canonical_response? = canonical_full_failure_response?(response, 500)

    assert sentinels_absent?
    assert canonical_response?
  end

  @tag :sensitive_metadata_sanitization
  test "Full malformed upstream failures return a stable public server error", %{conn: conn} do
    sentinels = full_failure_sentinels()
    upstream = start_upstream(FakeUpstream.malformed_json(sentinels.body, 500))
    setup = gateway_setup(upstream)
    put_model_serving_mode!(setup, "full")

    {response, logs} =
      with_log(fn ->
        conn
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic malformed Full failure request")
        })
      end)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert [request_log] = RequestLogs.list(setup.pool.id, limit: 10).items
    audit_events = Repo.all(from(e in AuditEvent))

    sentinels_absent? =
      full_failure_sentinels_absent?(
        [response.resp_body, logs, request, attempt, request_log, audit_events],
        sentinels
      )

    canonical_response? = canonical_full_failure_response?(response, 500)

    assert sentinels_absent?
    assert canonical_response?
  end

  @tag :sensitive_metadata_sanitization
  test "Full upstream 4xx failures are final without fallback or mode downgrade", %{conn: conn} do
    sentinels = full_failure_sentinels()

    rejecting_upstream =
      start_upstream(FakeUpstream.json_response(full_failure_payload(sentinels), 400))

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_full_rejection_fallback_should_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(rejecting_upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-full-rejection-fallback", compact?: false)

    prime_routing_quota!(fallback.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup = %{
      setup
      | model: put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
    }

    put_model_serving_mode!(setup, "full")
    request_id = seed_with_assignment_order([setup.assignment.id, fallback.assignment.id])

    {response, logs} =
      with_log(fn ->
        conn
        |> put_req_header("x-request-id", request_id)
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic Full rejection request")
        })
      end)

    assert response.status == 400
    assert FakeUpstream.count(rejecting_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [captured] = FakeUpstream.requests(rejecting_upstream)

    refute Map.has_key?(
             Map.new(captured.headers),
             "x-openai-internal-codex-responses-lite"
           )

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.response_status_code == 400
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 400
    assert attempt.network_error_code == "upstream_status"

    expected_mode_metadata = %{
      "model_serving_mode_configured" => "full",
      "model_serving_mode" => "full",
      "model_serving_mode_source" => "override"
    }

    assert Map.take(request.request_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata

    assert Map.take(attempt.response_metadata["routing"], Map.keys(expected_mode_metadata)) ==
             expected_mode_metadata

    assert [%{denial_reason: "upstream_status", response_status_code: 400} = request_log] =
             RequestLogs.list(setup.pool.id, limit: 10).items

    audit_events = Repo.all(from(e in AuditEvent))

    sentinels_absent? =
      full_failure_sentinels_absent?(
        [response.resp_body, logs, request, attempt, request_log, audit_events],
        Map.take(sentinels, [:message, :body])
      )

    relayed_response? =
      response.status == 400 and
        CodexPooler.JSON.decode(response.resp_body) ==
          {:ok, relayed_full_failure_body(sentinels)}

    assert sentinels_absent?
    assert relayed_response?
  end

  @tag :sensitive_metadata_sanitization
  test "Full upstream 429 failures retain the rate-limit classification", %{conn: conn} do
    sentinels = full_failure_sentinels()
    upstream = start_upstream(FakeUpstream.json_response(full_failure_payload(sentinels), 429))
    setup = gateway_setup(upstream)
    put_model_serving_mode!(setup, "full")

    {response, logs} =
      with_log(fn ->
        conn
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic Full rate-limit request")
        })
      end)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    assert request.last_error_code == "upstream_rate_limited"
    assert attempt.network_error_code == "upstream_rate_limited"

    assert [%{denial_reason: "upstream_rate_limited", response_status_code: 429} = request_log] =
             RequestLogs.list(setup.pool.id, limit: 10).items

    assert full_failure_sentinels_absent?(
             [response.resp_body, logs, request, attempt, request_log],
             sentinels
           )

    # A Full 429 keeps the tokens the client classifies it by instead of the
    # canonical server_error body (findings#206 row 206-589).
    assert response.status == 429

    assert CodexPooler.JSON.decode(response.resp_body) ==
             {:ok, %{"error" => %{"code" => "upstream_rate_limited", "message" => "upstream rate limited the request", "type" => "rate_limit_error"}}}
  end

  test "streaming 400 without content type persists bounded rejection facts only as metadata", %{
    conn: conn
  } do
    raw_message = "synthetic private rejection message"

    upstream =
      start_upstream(
        FakeUpstream.raw_response(
          CodexPooler.JSON.encode!(%{
            "error" => %{
              "code" => nil,
              "message" => raw_message,
              "param" => "input[0].content",
              "type" => "invalid_request_error"
            }
          }),
          status: 400
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic rejection request"),
        "stream" => true
      })

    # The codeless refusal answers the Pooler-authored error built from the
    # sanitized type and param, never the provider message; it used to be an
    # empty body (findings#254 row 254-70).
    assert CodexPooler.JSON.decode!(response(conn, 400)) == %{
             "error" => %{
               "type" => "invalid_request_error",
               "code" => "invalid_request",
               "param" => "input[0].content",
               "message" => "upstream rejected parameter input[0].content (invalid_request)"
             }
           }

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    assert request.last_error_code == "upstream_status"
    assert request.retry_count == 0
    refute Map.has_key?(attempt.response_metadata, "content_type")
    refute Map.has_key?(attempt.response_metadata, "upstream_request_id")
    refute Map.has_key?(attempt.response_metadata, "rejection_error_code")
    assert attempt.response_metadata["rejection_error_type"] == "invalid_request_error"
    assert attempt.response_metadata["rejection_error_param"] == "input[0].content"
    assert attempt.response_metadata["rejection_message_present"] == true
    assert attempt.response_metadata["rejection_message_bytes"] == byte_size(raw_message)
    refute inspect({request, attempt, conn.resp_body}) =~ raw_message
    assert Repo.aggregate(BridgeDemotion, :count) == 0
    assert Repo.aggregate(RoutingCircuitState, :count) == 0
  end

  @tag :sensitive_metadata_sanitization
  test "stream retry relays a fallback Full failure body instead of dropping it" do
    sentinels = full_failure_sentinels()
    first_mode = first_event_terminal_sse("response.failed", "upstream_request_timeout")

    {setup, failing_upstream, rejecting_upstream} =
      stream_retry_setup(
        first_mode,
        FakeUpstream.json_response(full_failure_payload(sentinels), 400)
      )

    put_model_serving_mode!(setup, "full")
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    payload = %{
      "model" => setup.model.exposed_model_id,
      "input" => native_text_input("synthetic streaming Full rejection request"),
      "stream" => true
    }

    assert {:ok, %{stream: stream}} =
             execute_gateway(auth, "/backend-api/codex/responses", payload, %{
               request_id: deterministic_rotation_seed(2, 0),
               upstream_endpoint: "/backend-api/codex/responses"
             })

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)

    # The Full projection relays only the sanitized rejection tokens the attempt
    # already records; the provider message and body sentinels stay out.
    assert CodexPooler.JSON.decode!(stream_conn.resp_body) ==
             relayed_full_failure_body(sentinels)

    assert full_failure_sentinels_absent?(
             [stream_conn.resp_body],
             Map.take(sentinels, [:message, :body])
           )

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(rejecting_upstream) == 1
  end

  @tag :sensitive_metadata_sanitization
  # A native final 4xx refusal answers the Pooler-authored 400 naming the
  # provider status whatever the serving mode, never the provider body
  # (findings#254 row 254-80); the compact route below keeps its passthrough.
  test "Auto answers an ordinary upstream 422 refusal with the Pooler-authored 400", %{conn: conn} do
    upstream_body = legacy_compatibility_failure_body()
    upstream = start_upstream(FakeUpstream.json_response(upstream_body, 422))
    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic Auto compatibility request")
      })

    assert response.status == 400
    assert json_response(response, 400) == %{"error" => legacy_compatibility_refusal_error()}

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.last_error_code == "upstream_status"
    assert request.response_status_code == 422

    assert %{
             "model_serving_mode_configured" => "auto",
             "model_serving_mode" => "full",
             "model_serving_mode_source" => "catalog"
           } =
             Map.take(request.request_metadata["routing"], [
               "model_serving_mode_configured",
               "model_serving_mode",
               "model_serving_mode_source"
             ])
  end

  @tag :sensitive_metadata_sanitization
  test "Auto preserves the final canonical model-miss response body byte for byte", %{conn: conn} do
    upstream_body = %{
      "error" => %{
        "code" => "model_not_found",
        "message" => "sanitized model unavailable",
        "param" => "model",
        "type" => "invalid_request_error"
      }
    }

    upstream = start_upstream(FakeUpstream.json_response(upstream_body, 404))
    setup = gateway_setup(upstream, exposed_model_id: "gpt-example-luna")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic Auto model-miss request")
      })

    assert response.status == 404
    unchanged_body? = unchanged_upstream_body?(response, upstream_body)
    assert unchanged_body?

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    assert %{
             "model_serving_mode_configured" => "auto",
             "model_serving_mode" => "full",
             "model_serving_mode_source" => "catalog"
           } =
             Map.take(request.request_metadata["routing"], [
               "model_serving_mode_configured",
               "model_serving_mode",
               "model_serving_mode_source"
             ])
  end

  @tag :sensitive_metadata_sanitization
  test "explicit Full preserves the established final model-miss response body", %{conn: conn} do
    upstream_body = %{
      "error" => %{
        "code" => "model_not_found",
        "message" => "sanitized model unavailable",
        "param" => "model",
        "type" => "invalid_request_error"
      }
    }

    upstream = start_upstream(FakeUpstream.json_response(upstream_body, 404))
    setup = gateway_setup(upstream, exposed_model_id: "gpt-example-luna")
    put_model_serving_mode!(setup, "full")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic Full model-miss compatibility request")
      })

    assert response.status == 404
    unchanged_body? = unchanged_upstream_body?(response, upstream_body)
    assert unchanged_body?

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.network_error_code == "upstream_status"
  end

  @tag :sensitive_metadata_sanitization
  # A native final 4xx refusal answers the Pooler-authored 400 naming the
  # provider status whatever the serving mode, never the provider body
  # (findings#254 row 254-80); the compact route below keeps its passthrough.
  test "Lite answers an ordinary upstream 422 refusal with the Pooler-authored 400", %{conn: conn} do
    upstream_body = legacy_compatibility_failure_body()
    upstream = start_upstream(FakeUpstream.json_response(upstream_body, 422))
    setup = gateway_setup(upstream)
    put_model_serving_mode!(setup, "lite")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic Lite compatibility request")
      })

    assert response.status == 400
    assert json_response(response, 400) == %{"error" => legacy_compatibility_refusal_error()}

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    assert %{
             "model_serving_mode_configured" => "lite",
             "model_serving_mode" => "lite",
             "model_serving_mode_source" => "override"
           } =
             Map.take(request.request_metadata["routing"], [
               "model_serving_mode_configured",
               "model_serving_mode",
               "model_serving_mode_source"
             ])
  end

  @tag :sensitive_metadata_sanitization
  test "explicit Full leaves compact failure status and body byte for byte", %{conn: conn} do
    upstream_body = legacy_compatibility_failure_body()
    upstream = start_upstream(FakeUpstream.json_response(upstream_body, 422))
    setup = gateway_setup(upstream, compact?: true)
    put_model_serving_mode!(setup, "full")

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic compact compatibility request")
      })

    assert response.status == 422
    unchanged_body? = unchanged_upstream_body?(response, upstream_body)
    assert unchanged_body?

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.network_error_code == "upstream_status"
  end

  test "GET /backend-api/codex/models preserves pristine reasoning metadata across API key policy",
       %{
         conn: conn
       } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_reasoning_levels" => [
            %{"effort" => "low", "description" => "Quick"},
            %{"effort" => "medium", "description" => "Balanced"},
            %{"effort" => "high", "description" => "Deep"}
          ],
          "default_reasoning_level" => "high"
        }
      )

    setup.api_key
    |> Ecto.Changeset.change(maximum_reasoning_effort: "medium")
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)

    assert model["supported_reasoning_levels"] == [
             %{"effort" => "low", "description" => "Quick"},
             %{"effort" => "medium", "description" => "Balanced"},
             %{"effort" => "high", "description" => "Deep"}
           ]

    assert model["default_reasoning_level"] == "high"
  end

  test "GET /backend-api/codex/models preserves pristine reasoning level values and order", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_reasoning_levels" => [
            %{"effort" => "medium", "description" => "Balanced"},
            %{"effort" => " HIGH ", "description" => "Deep", "extra" => "preserved"},
            %{"effort" => "low", "description" => "Quick"}
          ],
          "default_reasoning_level" => " HIGH "
        }
      )

    setup.api_key
    |> Ecto.Changeset.change(maximum_reasoning_effort: "high")
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)

    assert model["supported_reasoning_levels"] == [
             %{"effort" => "medium", "description" => "Balanced"},
             %{"effort" => " HIGH ", "description" => "Deep", "extra" => "preserved"},
             %{"effort" => "low", "description" => "Quick"}
           ]

    assert model["default_reasoning_level"] == " HIGH "
  end

  test "GET /backend-api/codex/models keeps models visible when enforced reasoning is unavailable",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_reasoning_levels" => ~w(low medium),
          "default_reasoning_level" => "medium"
        }
      )

    setup.api_key
    |> Ecto.Changeset.change(enforced_reasoning_effort: "high")
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["slug"] == setup.model.exposed_model_id
    assert model["supported_reasoning_levels"] == ~w(low medium)
    assert model["default_reasoning_level"] == "medium"
  end

  test "GET /backend-api/codex/models keeps pristine reasoning metadata with enforced effort", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_reasoning_levels" => ~w(low medium high),
          "default_reasoning_level" => "high"
        }
      )

    setup.api_key
    |> Ecto.Changeset.change(enforced_reasoning_effort: "medium")
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)

    assert model["supported_reasoning_levels"] == ~w(low medium high)

    assert model["default_reasoning_level"] == "high"
  end

  test "GET /backend-api/codex/models records unique server correlation ids for repeated client request ids",
       %{conn: conn} do
    client_request_id = "duplicate-client-models-request-id"
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    first_conn =
      conn
      |> put_req_header("x-request-id", client_request_id)
      |> auth(setup)
      |> get("/backend-api/codex/models")

    second_conn =
      build_conn()
      |> put_req_header("x-request-id", client_request_id)
      |> auth(setup)
      |> get("/backend-api/codex/models")

    assert %{"models" => [_model]} = json_response(first_conn, 200)
    assert %{"models" => [_model]} = json_response(second_conn, 200)

    requests =
      Repo.all(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/models",
          order_by: [asc: request.admitted_at]
        )
      )

    assert length(requests) == 2
    assert Enum.map(requests, & &1.correlation_id) |> Enum.uniq() |> length() == 2
    refute Enum.any?(requests, &(&1.correlation_id == client_request_id))
    assert Enum.all?(requests, &(&1.request_metadata["client_request_id"] == client_request_id))
  end

  test "POST /backend-api/codex/responses records unique server correlation ids for repeated client request ids",
       %{conn: conn} do
    client_request_id = "duplicate-client-responses-request-id"

    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_duplicate_request_id",
          "object" => "response",
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
        })
      )

    setup = gateway_setup(upstream)

    first_conn =
      conn
      |> put_req_header("x-request-id", client_request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("first duplicate request id fixture")
      })

    second_conn =
      build_conn()
      |> put_req_header("x-request-id", client_request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("second duplicate request id fixture")
      })

    assert %{"id" => "resp_duplicate_request_id"} = json_response(first_conn, 200)
    assert %{"id" => "resp_duplicate_request_id"} = json_response(second_conn, 200)

    requests =
      Repo.all(
        from(request in Request,
          where:
            request.pool_id == ^setup.pool.id and
              request.endpoint == "/backend-api/codex/responses",
          order_by: [asc: request.admitted_at]
        )
      )

    assert length(requests) == 2
    assert Enum.map(requests, & &1.correlation_id) |> Enum.uniq() |> length() == 2
    refute Enum.any?(requests, &(&1.correlation_id == client_request_id))
    assert Enum.all?(requests, &(&1.request_metadata["client_request_id"] == client_request_id))
  end

  test "GET /backend-api/codex/v1/models routes through the alias path and keeps backend auth semantics",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-request-id", Ecto.UUID.generate())
      |> auth(setup)
      |> get("/backend-api/codex/v1/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["slug"] == setup.model.exposed_model_id
    assert model["supported_in_api"] == true
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/models"
    assert request.transport == "http_json"
    assert request.status == "succeeded"
    assert request.request_metadata["operation"] == "models"
    assert request.request_metadata["model_source"]["upstream_identity_id"] == setup.identity.id
  end

  test "backend Codex model metadata accepts typed endpoint options" do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    request_options = RequestOptions.build(%{}, "/backend-api/codex/models", %{})

    assert {:ok, %{body: %{"models" => [_model]}}} =
             Metadata.serve_codex_models(auth, request_options)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/models"
    assert request.status == "succeeded"
  end

  test "metadata and usage accounting distinguish request claims within one logical turn" do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    semantic_turn_key = :crypto.strong_rand_bytes(32)
    turn_claim_key = "codex-turn:" <> Base.url_encode64(semantic_turn_key, padding: false)

    request_claims =
      for label <- ["metadata", "usage"] do
        "codex-request:" <>
          (:crypto.hash(:sha256, label <> turn_claim_key)
           |> Base.url_encode64(padding: false))
      end

    [metadata_claim, usage_claim] = request_claims

    request_options = fn request_claim_key ->
      RequestOptions.build(
        %{
          transport: "websocket",
          semantic_turn_key: semantic_turn_key,
          turn_claim_key: turn_claim_key,
          request_claim_key: request_claim_key
        },
        "/backend-api/codex/responses",
        %{}
      )
    end

    assert {:ok, %{status: 200}} =
             Metadata.serve_codex_models(auth, request_options.(metadata_claim))

    assert {:ok, %{status: 200}} =
             Usage.codex_usage(auth, "/api/codex/usage", request_options.(usage_claim))

    assert request_claims ==
             Repo.all(
               from request in Request,
                 where: request.pool_id == ^setup.pool.id,
                 order_by: [asc: request.admitted_at],
                 select: request.correlation_id
             )

    refute metadata_claim == usage_claim
    refute metadata_claim == turn_claim_key
    refute usage_claim == turn_claim_key
  end

  test "GET /backend-api/codex/models keeps generic backend API-key auth semantics", %{
    conn: conn
  } do
    setup = paused_api_key_fixture()

    conn =
      conn
      |> auth(setup)
      |> get("/backend-api/codex/models")

    assert %{
             "error" => %{
               "code" => "api_key_paused",
               "message" => "api key is paused",
               "type" => "invalid_request_error"
             }
           } = json_response(conn, 401)

    assert Repo.aggregate(Request, :count, :id) == 0
    assert Repo.aggregate(Attempt, :count, :id) == 0
  end

  test "GET /backend-api/codex/models only exposes policy-authorized visible models", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    %{assignment: allowed_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Allowed visible upstream"
      })

    allowed_visible =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-backend-visible-allowed",
        upstream_model_id: "provider-gpt-backend-visible-allowed",
        display_name: "Backend Visible Allowed",
        metadata: %{
          "source_assignment_ids" => [allowed_assignment.id],
          "source_assignment_models" => %{
            allowed_assignment.id => pristine_catalog_source("gpt-backend-visible-allowed", "policy-allowed")
          }
        }
      })

    %{assignment: hidden_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Backend policy hidden upstream"
      })

    hidden_by_policy =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-backend-policy-hidden",
        upstream_model_id: "provider-gpt-backend-policy-hidden",
        display_name: "Backend Policy Hidden",
        metadata: %{
          "source_assignment_ids" => [hidden_assignment.id],
          "source_assignment_models" => %{
            hidden_assignment.id => pristine_catalog_source("gpt-backend-policy-hidden", "policy-hidden")
          }
        }
      })

    setup.api_key
    |> Ecto.Changeset.change(%{
      allowed_model_identifiers: [setup.model.exposed_model_id, allowed_visible.exposed_model_id]
    })
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => models} = json_response(conn, 200)

    assert Enum.map(models, & &1["slug"]) |> Enum.sort() ==
             [setup.model.exposed_model_id, allowed_visible.exposed_model_id] |> Enum.sort()

    refute Enum.any?(models, &(&1["slug"] == hidden_by_policy.exposed_model_id))
    assert FakeUpstream.count(upstream) == 0
  end

  test "metadata catalog scopes routability to policy-visible models" do
    setup = gateway_setup(start_upstream(FakeUpstream.json_response(%{"data" => []})))

    %{assignment: hidden_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Policy-hidden multi-partition upstream"
      })

    source =
      get_in(setup.model.metadata, ["source_assignment_models", setup.assignment.id])
      |> Map.put("slug", "gpt-policy-hidden-multi-partition")

    _hidden_model =
      model_fixture(setup.pool, %{
        exposed_model_id: "gpt-policy-hidden-multi-partition",
        upstream_model_id: "provider-gpt-policy-hidden-multi-partition",
        display_name: "Policy Hidden Multi Partition",
        source_assignment_count: 2,
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id, hidden_assignment.id],
          "source_assignment_models" => %{
            setup.assignment.id => source,
            hidden_assignment.id => Map.put(source, "context_window", 111_111)
          }
        }
      })

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [setup.model.exposed_model_id])
    |> Repo.update!()

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    request_options = RequestOptions.build(%{}, "/backend-api/codex/models", %{})

    {result, query_sources} =
      count_repo_sources(fn ->
        Metadata.codex_catalog_snapshot(auth, "/backend-api/codex/models", request_options)
      end)

    assert {:ok, snapshot} = result
    assert Enum.map(snapshot.body["models"], & &1["slug"]) == [setup.model.exposed_model_id]
    assert Map.get(query_sources, "account_quota_windows", 0) == 0
  end

  test "GET /backend-api/codex/models logs the highest-plan model source account", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))
    setup = gateway_setup(upstream)

    assert {:ok, free_identity} =
             IdentityLifecycle.activate_upstream_identity_with_plan(
               setup.identity,
               %{
                 plan_family: "free",
                 plan_label: "free"
               }
             )

    %{identity: pro_identity, assignment: pro_assignment} =
      upstream_assignment_fixture(setup.pool, %{
        account_label: "Pro model source",
        plan_family: "pro",
        plan_label: "pro"
      })

    setup.model
    |> Ecto.Changeset.change(%{
      source_assignment_count: 2,
      metadata: %{
        "source_assignment_ids" => [setup.assignment.id, pro_assignment.id],
        "source_assignment_models" =>
          setup.model.metadata["source_assignment_models"]
          |> Map.put(
            pro_assignment.id,
            pristine_catalog_source(setup.model.exposed_model_id, "pro-source")
          )
      }
    })
    |> Repo.update!()

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [_model]} = json_response(conn, 200)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/models"
    assert request.upstream_account_label == pro_identity.account_label
    assert is_nil(request.upstream_account_email)
    assert request.upstream_account_plan_family == "pro"
    assert request.upstream_account_plan_label == "pro"
    assert request.request_metadata["model_source"]["upstream_identity_id"] == pro_identity.id
    refute request.upstream_account_label == free_identity.account_label
  end

  test "GET /backend-api/codex/models preserves upstream image input metadata", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "input_modalities" => ["text", "image"],
            "supports_image_detail_original" => true
          }
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["input_modalities"] == ["text", "image"]
    assert model["supports_image_detail_original"] == true
    assert FakeUpstream.count(upstream) == 0
  end

  @tag :native_backend_image_routing
  test "native image controller actions mark gateway execution for permission enforcement", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)
    {:ok, auth_context} = Access.authenticate_authorization_header(setup.authorization)

    setup.pool
    |> Pools.ensure_routing_settings()
    |> Ecto.Changeset.change(allow_image_generation: false)
    |> Repo.update!()

    for {action, path} <- [
          {:image_generations, "/backend-api/codex/images/generations"},
          {:image_edits, "/backend-api/codex/images/edits"}
        ] do
      response =
        conn
        |> recycle()
        |> Map.put(:method, "POST")
        |> Map.put(:request_path, path)
        |> Map.put(:body_params, %{})
        |> Plug.Conn.put_private(:runtime_api_auth, auth_context)
        |> then(&apply(CodexPoolerWeb.Runtime.BackendCodexController, action, [&1, %{}]))

      assert %{"error" => %{"code" => "image_generation_disabled"}} =
               json_response(response, 403)
    end

    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  test "ordinary Responses image tools are not governed by native image permission", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_image_tool_allowed"}))
    setup = gateway_setup(upstream)

    setup.pool
    |> Pools.ensure_routing_settings()
    |> Ecto.Changeset.change(allow_image_generation: false)
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic ordinary image tool request"),
        "tools" => [%{"type" => "image_generation"}]
      })

    assert %{"id" => "resp_image_tool_allowed"} = json_response(response, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["tools"] == [%{"type" => "image_generation"}]

    assert Map.new(captured.headers)["x-codex-routing-hint"] ==
             "model=#{setup.model.upstream_model_id}"
  end

  test "ordinary native Responses omit routing hints for unclassified selected credentials", %{
    conn: conn
  } do
    upstream =
      start_upstream(FakeUpstream.json_response(%{"id" => "resp_unclassified_credential"}))

    setup = gateway_setup(upstream, credential_provenance: :unclassified)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic unclassified native credential request")
      })

    assert %{"id" => "resp_unclassified_credential"} = json_response(response, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    refute Map.has_key?(Map.new(captured.headers), "x-codex-routing-hint")
  end

  @tag :native_backend_image_routing
  test "POST /backend-api/codex/images/generations preserves the native Codex image contract",
       %{conn: conn} do
    upstream_response = %{
      "created" => 1_717_171_717,
      "background" => "opaque",
      "data" => [%{"b64_json" => "backend-image-generation-b64-sentinel"}],
      "output_format" => "png",
      "quality" => "medium",
      "size" => "1024x1536",
      "usage" => %{
        "input_tokens" => 17,
        "output_tokens" => 23,
        "total_tokens" => 40
      }
    }

    upstream = start_upstream(FakeUpstream.json_response(upstream_response))
    setup = gateway_setup(upstream)
    prompt_sentinel = "backend-image-generation-prompt-sentinel-do-not-log"
    image_model = "gpt-image-2"

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [image_model])
    |> Repo.update!()

    payload = %{
      "model" => image_model,
      "prompt" => prompt_sentinel,
      "background" => "auto",
      "quality" => "auto",
      "size" => "auto"
    }

    conn =
      conn
      |> auth(setup)
      |> put_req_header("content-type", "application/json")
      |> post("/backend-api/codex/images/generations", payload)

    assert json_response(conn, 200) == upstream_response

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.method == "POST"
    assert captured.path == "/backend-api/codex/images/generations"
    assert captured.json == payload

    assert_native_image_accounting!(
      setup,
      "/backend-api/codex/images/generations",
      image_model,
      [prompt_sentinel, "backend-image-generation-b64-sentinel"]
    )
  end

  @tag :native_backend_image_routing
  test "POST /backend-api/codex/images/edits preserves the native Codex image contract",
       %{conn: conn} do
    upstream_response = %{
      "created" => 1_818_181_818,
      "background" => "opaque",
      "data" => [%{"b64_json" => "backend-image-edit-b64-sentinel"}],
      "output_format" => "png",
      "quality" => "medium",
      "size" => "1024x1536"
    }

    upstream = start_upstream(FakeUpstream.json_response(upstream_response))
    setup = gateway_setup(upstream)
    prompt_sentinel = "backend-image-edit-prompt-sentinel-do-not-log"
    image_model = "gpt-image-2"
    image_sentinel = "backend-image-edit-source-base64-sentinel"
    image_data_url = "data:image/png;base64,#{image_sentinel}"

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [image_model])
    |> Repo.update!()

    payload = %{
      "model" => image_model,
      "prompt" => prompt_sentinel,
      "background" => "auto",
      "quality" => "auto",
      "size" => "auto",
      "images" => [%{"image_url" => image_data_url}]
    }

    conn =
      conn
      |> auth(setup)
      |> put_req_header("content-type", "application/json")
      |> post("/backend-api/codex/images/edits", payload)

    assert json_response(conn, 200) == upstream_response

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.method == "POST"
    assert captured.path == "/backend-api/codex/images/edits"
    assert captured.json == payload

    assert_native_image_accounting!(
      setup,
      "/backend-api/codex/images/edits",
      image_model,
      [
        prompt_sentinel,
        image_data_url,
        image_sentinel,
        "backend-image-edit-b64-sentinel"
      ]
    )
  end

  @tag :native_backend_image_routing
  test "POST /backend-api/codex/images/generations requires a bearer token before upstream dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> post("/backend-api/codex/images/generations", %{
        "model" => "gpt-image-fixture",
        "prompt" => "unauthenticated backend image request",
        "size" => "1024x1024"
      })

    assert %{"error" => %{"code" => "api_key_missing"}} = json_response(conn, 401)
    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  @tag :native_backend_image_routing
  test "native generation dispatches a future absent catalog image model unchanged",
       %{conn: conn} do
    upstream_response = %{
      "created" => 1_919_191_919,
      "data" => [%{"b64_json" => "future-image-returned-base64-sentinel"}]
    }

    upstream = start_upstream(FakeUpstream.json_response(upstream_response))
    setup = gateway_setup(upstream)
    image_model = "future-image-model-fixture"
    prompt_sentinel = "future-image-generation-prompt-sentinel"

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: [image_model])
    |> Repo.update!()

    payload = %{
      "model" => image_model,
      "prompt" => prompt_sentinel,
      "background" => "auto",
      "quality" => "auto",
      "size" => "auto"
    }

    response =
      conn
      |> auth(setup)
      |> put_req_header("content-type", "application/json")
      |> post("/backend-api/codex/images/generations", payload)

    assert json_response(response, 200) == upstream_response

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.method == "POST"
    assert captured.path == "/backend-api/codex/images/generations"
    assert captured.json == payload

    assert_native_image_accounting!(
      setup,
      "/backend-api/codex/images/generations",
      image_model,
      [prompt_sentinel, "future-image-returned-base64-sentinel"]
    )
  end

  @tag :native_backend_image_routing
  test "native absent image model is authorized instead of its visible host", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    setup.api_key
    |> Ecto.Changeset.change(allowed_model_identifiers: ["unrelated-image-model"])
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/images/generations", %{
        "model" => "future-image-model-fixture",
        "prompt" => "synthetic policy denial"
      })

    assert %{"error" => %{"code" => "model_not_allowed"}} = json_response(response, 400)
    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  @tag :native_backend_image_routing
  test "native enforced-model mismatch wins before catalog and host lookup", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    setup.model
    |> Ecto.Changeset.change(
      supports_responses: false,
      supports_streaming: false,
      supports_tools: false
    )
    |> Repo.update!()

    setup.api_key
    |> Ecto.Changeset.change(
      allowed_model_identifiers: ["gpt-image-2"],
      enforced_model_identifier: "gpt-image-2"
    )
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/images/generations", %{
        "model" => "future-image-model-fixture",
        "prompt" => "synthetic enforced mismatch"
      })

    assert %{"error" => %{"code" => "model_not_allowed"}} = json_response(response, 400)
    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  @tag :native_backend_image_routing
  test "native enforced-model comparison accepts trim and case equivalents", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    setup.api_key
    |> Ecto.Changeset.change(
      allowed_model_identifiers: ["gpt-image-2"],
      enforced_model_identifier: "gpt-image-2"
    )
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/images/generations", %{
        "model" => " GPT-IMAGE-2 ",
        "prompt" => "synthetic canonical model"
      })

    assert %{"created" => 1, "data" => []} = json_response(response, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.method == "POST"
    assert captured.path == "/backend-api/codex/images/generations"
    assert captured.json["model"] == "gpt-image-2"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.requested_model == " GPT-IMAGE-2 "
    assert request.request_metadata["effective_model"] == "gpt-image-2"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
    assert attempt.upstream_identity_id == setup.identity.id
    assert attempt.status == "succeeded"
  end

  @tag :native_backend_image_routing
  test "ordinary Responses keeps enforced-model override semantics", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_enforced_override"}))
    setup = gateway_setup(upstream)

    setup.api_key
    |> Ecto.Changeset.change(
      allowed_model_identifiers: [setup.model.exposed_model_id],
      enforced_model_identifier: setup.model.exposed_model_id
    )
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => "client-requested-model-fixture",
        "input" => native_text_input("synthetic enforced override")
      })

    assert %{"id" => "resp_enforced_override"} = json_response(response, 200)
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.requested_model == "client-requested-model-fixture"
    assert request.request_metadata["effective_model"] == setup.model.exposed_model_id
  end

  @tag :native_backend_image_routing
  test "native host fallback requires both the marker and an exact image route" do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)
    {:ok, auth_context} = Access.authenticate_authorization_header(setup.authorization)

    payload = %{
      "model" => "future-image-model-fixture",
      "input" => native_text_input("synthetic")
    }

    assert {:error, %{status: 400, code: "invalid_model"}} =
             execute_gateway(
               auth_context,
               "/backend-api/codex/responses",
               payload,
               %{native_image_request?: true}
             )

    assert {:error, %{status: 400, code: "invalid_model"}} =
             execute_gateway(
               auth_context,
               "/backend-api/codex/images/generations",
               payload,
               %{}
             )

    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  @tag :native_backend_image_routing
  test "catalog-present invisible native image models cannot borrow a visible host", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    _suppressed_model =
      model_fixture(setup.pool, %{
        exposed_model_id: "future-image-model-fixture",
        status: "suppressed",
        metadata: %{"source_assignment_ids" => [setup.assignment.id]}
      })

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/images/generations", %{
        "model" => "future-image-model-fixture",
        "prompt" => "synthetic suppressed model"
      })

    assert %{"error" => %{"code" => "invalid_model"}} = json_response(response, 400)
    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  @tag :native_backend_image_routing
  test "native absent image model requires a Responses streaming tools host", %{conn: conn} do
    capability_cases = [
      {:supports_responses, false},
      {:supports_streaming, false},
      {:supports_tools, false}
    ]

    for {capability, supported?} <- capability_cases do
      upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
      setup = gateway_setup(upstream)

      setup.model
      |> Ecto.Changeset.change(%{capability => supported?})
      |> Repo.update!()

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/images/generations", %{
          "model" => "future-image-model-fixture",
          "prompt" => "synthetic host capability"
        })

      assert %{"error" => %{"code" => "invalid_model"}} = json_response(response, 400)
      assert_no_native_dispatch!(upstream, setup.pool.id)
    end
  end

  @tag :native_backend_image_routing
  test "qualifying native image host without a routable candidate returns 503", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"created" => 1, "data" => []}))
    setup = gateway_setup(upstream)

    setup.assignment
    |> Ecto.Changeset.change(health_status: "degraded")
    |> Repo.update!()

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/images/generations", %{
        "model" => "future-image-model-fixture",
        "prompt" => "synthetic no candidate"
      })

    assert %{"error" => %{"code" => "no_eligible_backend"}} = json_response(response, 503)
    assert_no_native_dispatch!(upstream, setup.pool.id)
  end

  test "GET /backend-api/codex/models preserves pristine upstream fields and strips provenance",
       %{
         conn: conn
       } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "available_in_plans" => ["pro", "team"],
            "default_service_tier" => "auto",
            "minimal_client_version" => %{
              "ios" => "1.2.3",
              "web" => ["1.2.0", "1.2.1"]
            },
            "model_messages" => %{
              "instructions_template" => "Use {{PERSONALITY}}.\nReturn concise answers.",
              "instructions_variables" => %{
                "personality_default" => "default voice",
                "personality_friendly" => "friendly voice",
                "personality_pragmatic" => "pragmatic voice"
              }
            },
            "include_skills_usage_instructions" => true,
            "prefer_websockets" => true,
            "reasoning_summary_format" => "json",
            "supported_reasoning_levels" => ["max", "low", "focused"],
            "default_reasoning_level" => "focused",
            "comp_hash" => " comp-fixture-hash ",
            "tool_mode" => "code_mode_only",
            "use_responses_lite" => true,
            "source_assignment_ids" => ["upstream-source-id"],
            "source_assignment_models" => nil,
            "raw_model_listing" => %{"id" => "provider"}
          },
          "default_service_tier" => "priority"
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["available_in_plans"] == ["pro", "team"]
    assert model["default_service_tier"] == "priority"

    assert model["minimal_client_version"] == %{
             "ios" => "1.2.3",
             "web" => ["1.2.0", "1.2.1"]
           }

    assert model["model_messages"] == %{
             "instructions_template" => "Use {{PERSONALITY}}.\nReturn concise answers.",
             "instructions_variables" => %{
               "personality_default" => "default voice",
               "personality_friendly" => "friendly voice",
               "personality_pragmatic" => "pragmatic voice"
             }
           }

    assert model["prefer_websockets"] == true
    assert model["reasoning_summary_format"] == "json"

    assert model["supported_reasoning_levels"] == ["max", "low", "focused"]

    assert model["default_reasoning_level"] == "focused"
    assert model["comp_hash"] == " comp-fixture-hash "
    assert model["tool_mode"] == "code_mode_only"
    assert model["use_responses_lite"] == true
    assert model["include_skills_usage_instructions"] == true
    refute Map.has_key?(model, "upstream_model")
    refute Map.has_key?(model, "source_assignment_ids")
    refute Map.has_key?(model, "source_assignment_models")
    assert model["raw_model_listing"] == %{"id" => "provider"}
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    metadata_text = inspect(request.request_metadata)
    refute metadata_text =~ "upstream-source-id"
    refute metadata_text =~ "source_assignment_models"
    refute metadata_text =~ setup.raw_key
  end

  test "GET /backend-api/codex/models preserves pristine source lifecycle metadata", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup = gateway_setup(upstream)

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id],
          "source_assignment_models" => %{
            setup.assignment.id => %{
              "slug" => setup.model.exposed_model_id,
              "visibility" => "hide",
              "upgrade" => %{
                "model" => "gpt-source-replacement",
                "migration_markdown" => "Use the replacement model."
              }
            }
          },
          "upstream_model" => %{
            "visibility" => "hide",
            "upgrade" => %{
              "model" => "gpt-source-replacement",
              "migration_markdown" => "Use the replacement model."
            }
          }
        }
      })
      |> Repo.update!()

    setup = %{setup | model: model}

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["visibility"] == "hide"

    assert model["upgrade"] == %{
             "model" => "gpt-source-replacement",
             "migration_markdown" => "Use the replacement model."
           }

    refute Map.has_key?(model, "source_assignment_ids")
    refute Map.has_key?(model, "source_assignment_models")
    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /backend-api/codex/models keeps a model routable through its remaining active source",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_remaining_catalog_source",
          "object" => "response",
          "status" => "completed",
          "output" => []
        })
      )

    setup = gateway_setup(upstream)

    %{assignment: unavailable_assignment} =
      active_upstream_assignment_fixture(setup.pool, %{
        account_label: "Unavailable catalog source"
      })

    unavailable_assignment
    |> Ecto.Changeset.change(%{
      status: "disabled",
      health_status: "disabled",
      eligibility_status: "ineligible"
    })
    |> Repo.update!()

    setup.model
    |> Ecto.Changeset.change(%{
      source_assignment_count: 2,
      metadata: %{
        "source_assignment_ids" => [setup.assignment.id, unavailable_assignment.id],
        "source_assignment_models" =>
          setup.model.metadata["source_assignment_models"]
          |> Map.put(
            unavailable_assignment.id,
            pristine_catalog_source(setup.model.exposed_model_id, "unavailable-source")
          )
      }
    })
    |> Repo.update!()

    catalog = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(catalog, 200)
    assert model["slug"] == setup.model.exposed_model_id

    response =
      conn
      |> recycle()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic remaining source routing")
      })

    assert %{"id" => "resp_remaining_catalog_source"} = json_response(response, 200)
    assert FakeUpstream.count(upstream) == 1
  end

  test "GET /backend-api/codex/models preserves JSON-safe pristine metadata verbatim", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "available_in_plans" => "pro",
            "default_service_tier" => 123,
            "minimal_client_version" => nil,
            "model_messages" => ["unexpected"],
            "prefer_websockets" => "true",
            "include_skills_usage_instructions" => "true",
            "reasoning_summary_format" => %{"format" => "json"},
            "comp_hash" => ["unexpected"],
            "tool_mode" => "future_mode"
          }
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["available_in_plans"] == "pro"
    assert model["default_service_tier"] == 123
    assert is_nil(model["minimal_client_version"])
    assert model["model_messages"] == ["unexpected"]
    assert model["prefer_websockets"] == "true"
    assert model["include_skills_usage_instructions"] == "true"
    assert model["reasoning_summary_format"] == %{"format" => "json"}
    assert model["comp_hash"] == ["unexpected"]
    assert model["tool_mode"] == "future_mode"
    assert FakeUpstream.count(upstream) == 0
  end

  test "GET /backend-api/codex/models applies context window overrides", %{conn: conn} do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings,
      settings: %OperationalSettings{
        model_context_window_overrides: %{"gpt-test-model" => 128_000}
      }
    )

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 272_000,
            "auto_compact_token_limit" => nil
          }
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["context_window"] == 128_000
    assert model["max_context_window"] == 128_000
    assert model["auto_compact_token_limit"] == 115_200
    assert model["effective_context_window_percent"] == 95
  end

  test "GET /backend-api/codex/models preserves context metadata when short-context pricing exists", %{conn: conn} do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{model_context_window_overrides: %{}})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 272_000,
            "auto_compact_token_limit" => nil
          }
        }
      )

    pricing_snapshot!(setup.model, %{config: pricing_config(%{"price_bucket" => "short_context"})})

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["context_window"] == 272_000
    assert model["max_context_window"] == 272_000
    assert model["auto_compact_token_limit"] == nil
    assert model["effective_context_window_percent"] == 95
  end

  test "GET /backend-api/codex/models preserves the opt-in maximum without promoting the default", %{conn: conn} do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{model_context_window_overrides: %{}})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "context_window" => 272_000,
            "max_context_window" => 1_000_000,
            "auto_compact_token_limit" => nil
          }
        }
      )

    pricing_snapshot!(setup.model, %{config: pricing_config(%{"price_bucket" => "long_context"})})

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["context_window"] == 272_000
    assert model["max_context_window"] == 1_000_000
    assert model["auto_compact_token_limit"] == nil
    assert model["effective_context_window_percent"] == 95
  end

  test "GET /backend-api/codex/models exposes service tiers for fast mode", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "additional_speed_tiers" => ["fast"],
            "service_tiers" => [
              %{
                "id" => "priority",
                "name" => "Fast",
                "description" => "1.5x speed, increased usage"
              },
              %{
                "id" => "latency_preview",
                "name" => "Latency preview",
                "description" => "Preview routing tier advertised by the upstream catalog."
              }
            ]
          }
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["additional_speed_tiers"] == ["fast"]

    assert model["service_tiers"] == [
             %{
               "id" => "priority",
               "name" => "Fast",
               "description" => "1.5x speed, increased usage"
             },
             %{
               "id" => "latency_preview",
               "name" => "Latency preview",
               "description" => "Preview routing tier advertised by the upstream catalog."
             }
           ]

    assert FakeUpstream.count(upstream) == 0
  end

  test "POST /backend-api/codex/responses forwards a supported service tier within the selected partition",
       %{conn: conn} do
    free_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_free_tier",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    pro_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_latency_preview_tier",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
        })
      )

    setup = gateway_setup(free_upstream)

    pro =
      active_upstream_assignment_fixture(setup.pool, %{
        chatgpt_account_id: "acct_latency_preview_tier",
        metadata: %{"base_url" => FakeUpstream.url(pro_upstream)},
        access_token: "latency-preview-tier-token"
      })

    prime_routing_quota!(pro.identity)

    tier_model = %{
      "slug" => setup.model.exposed_model_id,
      "id" => setup.model.upstream_model_id,
      "service_tiers" => [
        %{
          "id" => "latency_preview",
          "name" => "Latency preview",
          "description" => "Preview routing tier advertised by the upstream catalog."
        }
      ],
      "capabilities" => %{"responses" => true, "streaming" => true}
    }

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        source_assignment_count: 2,
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id, pro.assignment.id],
          "source_assignment_models" => %{
            setup.assignment.id => tier_model,
            pro.assignment.id => tier_model
          },
          "upstream_model" => tier_model
        }
      })
      |> Repo.update!()

    setup = Map.put(setup, :model, model)

    default_conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("use default mode")
      })

    assert %{"id" => default_response_id} = json_response(default_conn, 200)
    assert default_response_id in ["resp_free_tier", "resp_latency_preview_tier"]

    free_count_before_latency_preview = FakeUpstream.count(free_upstream)
    pro_count_before_latency_preview = FakeUpstream.count(pro_upstream)
    assert free_count_before_latency_preview + pro_count_before_latency_preview == 1

    conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("use latency preview mode"),
        "service_tier" => "latency_preview"
      })

    assert %{"id" => tier_response_id} = json_response(conn, 200)
    assert tier_response_id in ["resp_free_tier", "resp_latency_preview_tier"]

    assert FakeUpstream.count(free_upstream) + FakeUpstream.count(pro_upstream) == 2

    assert [captured] =
             [free_upstream, pro_upstream]
             |> Enum.flat_map(&FakeUpstream.requests/1)
             |> Enum.filter(&(&1.json["service_tier"] == "latency_preview"))

    assert captured.json["service_tier"] == "latency_preview"
  end

  @tag :prompt_cache_adaptation
  test "POST /backend-api/codex/v1/responses adapts prompt cache controls at the canonical upstream endpoint",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_v1_alias",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/responses", %{
        "model" => setup.model.exposed_model_id,
        "prompt_cache_key" => "native-alias-cache-key",
        "prompt_cache_options" => %{"mode" => "explicit", "ttl" => "30m"},
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{
                "type" => "input_text",
                "text" => "synthetic alias response request",
                "prompt_cache_breakpoint" => %{"mode" => "explicit"}
              }
            ]
          }
        ]
      })

    assert %{"id" => "resp_backend_v1_alias"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["prompt_cache_key"] == "native-alias-cache-key"
    refute Map.has_key?(captured.json, "prompt_cache_options")
    refute inspect(captured.json) =~ "prompt_cache_breakpoint"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "succeeded"
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.response_metadata["prompt_cache_controls_downgraded"] == true
    refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")
  end

  test "POST /backend-api/codex/responses preserves namespace tools and lowers ordinary functions",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_namespace_tools",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    namespace_tool = backend_namespace_tool()

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic namespace request"),
        "tools" => [namespace_tool, backend_ordinary_function_tool()]
      })

    assert %{"id" => "resp_backend_namespace_tools"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert Enum.at(captured.json["tools"], 0) == namespace_tool

    assert captured.json["tools"] |> Enum.at(1) |> Map.fetch!("parameters") ==
             lowered_backend_function_schema()

    assert Enum.at(captured.json["tools"], 1)["encrypted"] == true

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
  end

  test "POST /backend-api/codex/responses applies the selected non-compact reasoning envelope",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_reasoning_envelope",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    source_metadata = %{
      "id" => setup.model.upstream_model_id,
      "capabilities" => %{"responses" => true, "streaming" => true},
      "supported_reasoning_levels" => [%{"effort" => "high"}],
      "supports_reasoning_summary_parameter" => false
    }

    setup = put_setup_model_source_metadata!(setup, source_metadata)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic reasoning envelope"),
        "include" => [
          "reasoning.encrypted_content",
          "reasoning.encrypted_content"
        ],
        "reasoning" => %{
          "effort" => "high",
          "summary" => "auto"
        }
      })

    assert %{"id" => "resp_backend_reasoning_envelope"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)

    assert captured.json["include"] == ["reasoning.encrypted_content"]

    assert captured.json["reasoning"] == %{"effort" => "high"}
  end

  test "POST /backend-api/codex/v1/responses preserves request-shaped additional_tools input items",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_v1_additional_tools",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream)
    additional_tools_item = additional_tools_item()

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{"role" => "user", "content" => "synthetic alias response input"},
          additional_tools_item
        ]
      })

    assert %{"id" => "resp_backend_v1_additional_tools"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    refute Map.has_key?(captured.json, "tools")
    refute Map.has_key?(captured.json, "tool_choice")

    assert captured.json["input"] == [
             %{"role" => "user", "content" => "synthetic alias response input"},
             additional_tools_item
           ]

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "succeeded"

    metadata_text = inspect(request.request_metadata)
    refute metadata_text =~ "synthetic alias response input"
    refute metadata_text =~ "lookup_additional_fixture"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
  end

  @tag :command_read_protection
  test "POST /backend-api/codex/responses forwards id-keyed native file-read JSON byte-exact",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_command_read_protection",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, preservation_model_opts())
    native_id = "shell_backend_private_json_read"
    private_path = "src/private-example.json"

    original_output =
      %{
        "private_marker" => "backend private json output sentinel",
        "rows" => Enum.map(1..64, &%{"id" => &1, "state" => "synthetic"})
      }
      |> CodexPooler.JSON.encode!(pretty: true)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "local_shell_call",
            "id" => native_id,
            "action" => %{"type" => "exec", "command" => ["cat", private_path]}
          },
          %{
            "type" => "local_shell_call_output",
            "id" => native_id,
            "output" => original_output
          }
        ]
      })

    assert %{"id" => "resp_backend_command_read_protection"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    forwarded_output =
      captured.json["input"]
      |> Enum.find(&(&1["type"] == "local_shell_call_output"))
      |> Map.fetch!("output")

    assert forwarded_output == original_output

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  test "POST /backend-api/codex/responses preserves ordinary tool output",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_preservation",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    original_output = preservation_log_fixture("disabled backend sentinel")

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "function_call_output",
            "call_id" => "call_backend_preservation",
            "output" => original_output
          }
        ]
      })

    assert %{"id" => "resp_backend_preservation"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["input"] |> List.first() |> Map.fetch!("output") == original_output

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  test "POST /backend-api/codex/responses preserves streaming local shell tool output",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_backend_stream_compressed",
               "status" => "completed",
               "usage" => %{"input_tokens" => 5, "output_tokens" => 3, "total_tokens" => 8}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream, preservation_model_opts())
    omitted_sentinel = "backend streaming omitted sentinel"
    original_output = preservation_log_fixture(omitted_sentinel)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "stream" => true,
        "input" => [
          %{
            "type" => "local_shell_call_output",
            "call_id" => "call_backend_stream_compressed",
            "output" => original_output
          }
        ]
      })

    assert conn.resp_body =~ "resp_backend_stream_compressed"
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    forwarded_output = captured.json["input"] |> List.first() |> Map.fetch!("output")
    assert forwarded_output == original_output

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  test "POST /backend-api/codex/v1/responses preserves alias tool output bytes",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_alias_compressed",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, preservation_model_opts())
    schema_bound_rows = preservation_rows_fixture()
    schema_bound_output = CodexPooler.JSON.encode!(schema_bound_rows, pretty: true)
    unbound_rows = Enum.reverse(schema_bound_rows)
    unbound_output = CodexPooler.JSON.encode!(unbound_rows, pretty: true)

    assert byte_size(schema_bound_output) > 512
    assert byte_size(unbound_output) > 512

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/responses", %{
        "model" => setup.model.exposed_model_id,
        "tools" => [
          %{
            "type" => "function",
            "name" => "schema_bound_backend_fixture",
            "output_schema" => %{"type" => "object"}
          },
          %{"type" => "function", "name" => "unbound_backend_fixture"}
        ],
        "input" => [
          %{
            "type" => "function_call",
            "call_id" => "call_backend_schema_bound",
            "name" => "schema_bound_backend_fixture",
            "arguments" => "{}"
          },
          %{
            "type" => "function_call",
            "call_id" => "call_backend_unbound",
            "name" => "unbound_backend_fixture",
            "arguments" => "{}"
          },
          %{
            "type" => "function_call_output",
            "call_id" => "call_backend_schema_bound",
            "output" => schema_bound_output
          },
          %{
            "type" => "function_call_output",
            "call_id" => "call_backend_unbound",
            "output" => unbound_output
          }
        ]
      })

    assert %{"id" => "resp_backend_alias_compressed"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    schema_bound_item =
      Enum.find(captured.json["input"], fn item ->
        item["type"] == "function_call_output" and
          item["call_id"] == "call_backend_schema_bound"
      end)

    unbound_item =
      Enum.find(captured.json["input"], fn item ->
        item["type"] == "function_call_output" and item["call_id"] == "call_backend_unbound"
      end)

    assert schema_bound_item["output"] == schema_bound_output
    assert CodexPooler.JSON.decode!(schema_bound_item["output"]) == schema_bound_rows
    assert unbound_item["output"] == unbound_output
    assert CodexPooler.JSON.decode!(unbound_item["output"]) == unbound_rows

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_json"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  test "curl -i reaches the isolated native HTTP preservation boundary through FakeUpstream" do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_curl_schema_bound_preservation",
          "object" => "response",
          "status" => "completed",
          "output" => []
        })
      )

    setup = gateway_setup(upstream, preservation_model_opts())
    {_server, port} = start_public_endpoint_with_server!()

    schema_bound_output =
      CodexPooler.JSON.encode!(%{"rows" => Enum.to_list(1..160)}, pretty: true)

    unbound_output = CodexPooler.JSON.encode!(%{"rows" => Enum.to_list(161..320)}, pretty: true)

    {headers, _response_body} =
      curl_json_request!(
        port,
        setup.authorization,
        %{
          "model" => setup.model.exposed_model_id,
          "tools" => [
            %{
              "type" => "function",
              "name" => "schema_bound_curl_fixture",
              "output_schema" => %{"type" => "object"}
            },
            %{"type" => "function", "name" => "unbound_curl_fixture"}
          ],
          "input" => [
            %{
              "type" => "function_call",
              "call_id" => "call_curl_schema_bound",
              "name" => "schema_bound_curl_fixture",
              "arguments" => "{}"
            },
            %{
              "type" => "function_call",
              "call_id" => "call_curl_unbound",
              "name" => "unbound_curl_fixture",
              "arguments" => "{}"
            },
            %{
              "type" => "function_call_output",
              "call_id" => "call_curl_schema_bound",
              "output" => schema_bound_output
            },
            %{
              "type" => "function_call_output",
              "call_id" => "call_curl_unbound",
              "output" => unbound_output
            }
          ]
        }
      )

    assert String.starts_with?(headers, "HTTP/1.1 200")
    assert [captured] = FakeUpstream.requests(upstream)
    assert FakeUpstream.http_request_count(upstream) == 1

    schema_bound_item =
      Enum.find(captured.json["input"], fn item ->
        item["type"] == "function_call_output" and item["call_id"] == "call_curl_schema_bound"
      end)

    unbound_item =
      Enum.find(captured.json["input"], fn item ->
        item["type"] == "function_call_output" and item["call_id"] == "call_curl_unbound"
      end)

    assert schema_bound_item["output"] == schema_bound_output
    assert is_map(CodexPooler.JSON.decode!(schema_bound_item["output"]))
    assert unbound_item["output"] == unbound_output

    assert CodexPooler.JSON.decode!(unbound_item["output"]) ==
             CodexPooler.JSON.decode!(unbound_output)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  test "POST /backend-api/codex/responses preserves embedded JSON in function output",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_embedded_json_preserved",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, preservation_model_opts())
    prefix = "synthetic report begins\n"
    suffix = "\nsynthetic report ends"

    original_json =
      CodexPooler.JSON.encode!(%{"rows" => preservation_rows_fixture()}, pretty: true)

    original_output = prefix <> original_json <> suffix
    call_id = "call_backend_embedded_json_preserved"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "function_call",
            "call_id" => call_id,
            "name" => "run_command",
            "arguments" => "{}"
          },
          %{
            "type" => "function_call_output",
            "call_id" => call_id,
            "output" => original_output
          }
        ]
      })

    assert %{"id" => "resp_backend_embedded_json_preserved"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    forwarded_output =
      captured.json["input"]
      |> Enum.find(&(&1["type"] == "function_call_output"))
      |> Map.fetch!("output")

    assert String.starts_with?(forwarded_output, prefix)
    assert String.ends_with?(forwarded_output, suffix)

    forwarded_json =
      binary_part(
        forwarded_output,
        byte_size(prefix),
        byte_size(forwarded_output) - byte_size(prefix) - byte_size(suffix)
      )

    assert CodexPooler.JSON.decode!(forwarded_json) == CodexPooler.JSON.decode!(original_json)
    assert forwarded_output == original_output
    assert forwarded_json == original_json

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_json"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  @tag :lineage_metadata_forwarding
  test "POST /backend-api/codex/responses forwards only approved lineage metadata headers",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_lineage_headers",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    metadata = lineage_metadata_fixture("forked-thread-lineage-canonical")

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic lineage forwarding request")
        },
        lineage_request_headers(metadata)
      )

    assert %{"id" => "resp_backend_lineage_headers"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert_approved_lineage_headers_forwarded!(captured, metadata)
    assert_disallowed_client_headers_not_forwarded!(captured, setup)
    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  @tag :lineage_metadata_forwarding
  test "POST /backend-api/codex/responses drops out-of-vocabulary guardian, overlong inference call id and non-true memgen values",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_bounded_flag_headers",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    overlong_call_id = String.duplicate("c", 129)

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic bounded flag header request")
        },
        [
          {"x-openai-subagent", "bounded-flags-control-subagent"},
          {"x-openai-memgen-request", "false"},
          {"x-codex-guardian", "auditor"},
          {"x-codex-inference-call-id", overlong_call_id},
          {"x-codex-installation-id", "bounded-flags-installation"}
        ]
      )

    assert %{"id" => "resp_backend_bounded_flag_headers"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    captured_headers = Map.new(captured.headers)

    assert captured_headers["x-openai-subagent"] == "bounded-flags-control-subagent"
    refute Map.has_key?(captured_headers, "x-openai-memgen-request")
    refute Map.has_key?(captured_headers, "x-codex-guardian")
    refute Map.has_key?(captured_headers, "x-codex-inference-call-id")
    refute Map.has_key?(captured_headers, "x-codex-installation-id")
    refute inspect(captured.headers) =~ "auditor"
    refute inspect(captured.headers) =~ overlong_call_id
    refute inspect(captured.headers) =~ "bounded-flags-installation"
  end

  @tag :client_metadata
  test "POST /backend-api/codex/responses preserves canonical turn metadata in client_metadata",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_client_metadata",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    metadata = client_metadata_fixture("http")

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic client metadata request"),
        "client_metadata" => metadata.client_metadata
      })

    assert %{"id" => "resp_backend_client_metadata"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["client_metadata"] == metadata.client_metadata
    assert captured.json["client_metadata"]["x-codex-turn-metadata"] == metadata.turn_metadata

    assert_client_metadata_not_persisted!(setup, metadata)
  end

  for %{
        local_path: local_path,
        canonical_upstream_path: canonical_upstream_path,
        compact?: compact?,
        fake_response: fake_response
      } <- @code_mode_turn_metadata_projection_routes do
    @tag :code_mode_turn_metadata_projection
    test "POST #{local_path} projects code mode turn metadata only from the direct header", %{
      conn: conn
    } do
      upstream = start_upstream(unquote(Macro.escape(fake_response)))
      setup = gateway_setup(upstream, compact?: unquote(compact?))
      metadata = code_mode_turn_metadata_projection_fixture()
      headers = lineage_request_headers(metadata)

      assert {"x-codex-turn-metadata", metadata.turn_metadata} in headers
      assert metadata.client_metadata["x-codex-turn-metadata"] == metadata.turn_metadata

      conn =
        conn
        |> auth(setup)
        |> post_json_runtime_with_headers(
          unquote(local_path),
          %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("synthetic code mode turn metadata projection request"),
            "client_metadata" => metadata.client_metadata
          },
          headers
        )

      response = json_response(conn, 200)

      if unquote(compact?) do
        assert %{"object" => "response.compaction"} = response
      else
        assert %{"id" => "resp_code_mode_turn_metadata" <> _route} = response
      end

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.path == unquote(canonical_upstream_path)
      assert_code_mode_turn_metadata_header_projected!(captured, metadata)

      if unquote(compact?) do
        refute Map.has_key?(captured.json, "client_metadata")
      else
        assert_code_mode_client_metadata_preserved!(captured, metadata)
      end

      assert_approved_lineage_headers_except_turn_metadata_forwarded!(captured, metadata)
      assert_disallowed_client_headers_not_forwarded!(captured, setup)

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.endpoint == unquote(canonical_upstream_path)

      assert request.transport ==
               if(unquote(compact?), do: "http_compact_json", else: "http_json")

      assert_code_mode_turn_metadata_not_persisted!(setup, metadata)
    end
  end

  @tag :client_metadata
  test "POST /backend-api/codex/responses forwards and relays x-codex-turn-state for backend continuity",
       %{conn: conn} do
    request_turn_state = "backend-http-turn-state-#{System.unique_integer([:positive])}"
    response_turn_state = "upstream-http-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "id" => "resp_backend_turn_state",
            "object" => "response",
            "status" => "completed",
            "output" => [],
            "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
          },
          [{"x-codex-turn-state", response_turn_state}]
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic turn-state forwarding request")
      })

    assert %{"id" => "resp_backend_turn_state"} = json_response(conn, 200)
    assert get_resp_header(conn, "x-codex-turn-state") == [response_turn_state]

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert Map.new(captured.headers)["x-codex-turn-state"] == request_turn_state

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  @tag :client_metadata
  test "POST /backend-api/codex/responses relays x-codex-turn-state on upstream status failures",
       %{conn: conn} do
    request_turn_state = "backend-http-failure-turn-state-#{System.unique_integer([:positive])}"

    response_turn_state =
      "upstream-http-failure-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "error" => %{
              "code" => "rate_limit_exceeded",
              "message" => "synthetic upstream demand failure"
            }
          },
          [{"x-codex-turn-state", response_turn_state}],
          429
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic turn-state failure relay request")
      })

    assert %{"error" => %{"code" => "rate_limit_exceeded"}} = json_response(conn, 429)
    assert get_resp_header(conn, "x-codex-turn-state") == [response_turn_state]

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert Map.new(captured.headers)["x-codex-turn-state"] == request_turn_state

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == "upstream_rate_limited"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 429
    assert attempt.network_error_code == "upstream_rate_limited"

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  test "POST /backend-api/codex/responses rejects oversized upstream response bodies metadata-only",
       %{conn: conn} do
    sentinel = "raw-oversized-upstream-response-sentinel"

    oversized_body =
      ~s({"sentinel":"#{sentinel}","padding":") <>
        String.duplicate("x", BoundedResponseBody.default_max_bytes()) <> ~s("})

    upstream =
      start_upstream(
        FakeUpstream.raw_response(oversized_body,
          headers: [
            {"content-type", "application/json"},
            {"content-length", to_string(byte_size(oversized_body))}
          ]
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic oversized upstream response request")
      })

    assert %{
             "error" => %{
               "code" => "upstream_response_too_large",
               "message" => "upstream response body exceeded maximum allowed size"
             }
           } = response = json_response(conn, 502)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "failed"
    assert request.response_status_code == 502
    assert request.last_error_code == "upstream_response_too_large"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 502
    assert attempt.network_error_code == "upstream_response_too_large"
    assert attempt.error_message == "upstream response body exceeded maximum allowed size"
    assert attempt.response_metadata["error_kind"] == "upstream_response_too_large"
    assert attempt.response_metadata["status_code"] == 200
    assert attempt.response_metadata["response_body_limit_exceeded"] == true

    assert attempt.response_metadata["response_body_limit_bytes"] ==
             BoundedResponseBody.default_max_bytes()

    assert attempt.response_metadata["response_body_content_length"] == byte_size(oversized_body)
    assert is_integer(attempt.response_metadata["response_body_seen_bytes"])

    assert [demotion] = Repo.all(from(d in BridgeDemotion))
    assert demotion.reason_code == "upstream_response_too_large"

    refute inspect(response) =~ sentinel
    refute inspect(request.request_metadata) =~ sentinel
    refute inspect(attempt.response_metadata) =~ sentinel
    refute inspect(RequestLogs.list(setup.pool.id, limit: 10).items) =~ sentinel
  end

  @tag :client_metadata
  test "POST /v1/responses does not forward or relay backend x-codex-turn-state",
       %{conn: conn} do
    request_turn_state = "public-v1-request-turn-state-#{System.unique_integer([:positive])}"
    response_turn_state = "public-v1-response-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "id" => "resp_public_turn_state_boundary",
            "object" => "response",
            "status" => "completed",
            "output" => [],
            "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
          },
          [{"x-codex-turn-state", response_turn_state}]
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/v1/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic public turn-state boundary request")
      })

    assert %{"id" => "resp_public_turn_state_boundary"} = json_response(conn, 200)
    assert get_resp_header(conn, "x-codex-turn-state") == []

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    refute Map.has_key?(Map.new(captured.headers), "x-codex-turn-state")

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  test "POST /v1/responses terminal-missing SSE close does not poison route health",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.created",
             %{
               "type" => "response.created",
               "response" => %{"id" => "resp_public_terminal_missing"}
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic public terminal-missing stream request"),
        "stream" => true
      })

    assert conn.status == 200

    assert [error_block] =
             conn.resp_body
             |> String.split("\n\n", trim: true)
             |> Enum.filter(&String.starts_with?(&1, "event: error\n"))

    assert ["event: error", "data: " <> data] = String.split(error_block, "\n")

    decoded = CodexPooler.JSON.decode!(data)

    assert Map.keys(decoded) |> Enum.sort() ==
             ~w(code error message param sequence_number type)

    assert Map.keys(decoded["error"]) |> Enum.sort() == ~w(code message param type)

    assert %{
             "code" => "server_error",
             "error" => %{
               "code" => "server_error",
               "message" => message,
               "param" => nil,
               "type" => "server_error"
             },
             "message" => message,
             "param" => nil,
             "sequence_number" => sequence_number,
             "type" => "error"
           } = decoded

    assert is_integer(sequence_number)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.last_error_code == "upstream_stream_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 200
    assert attempt.network_error_code == "upstream_stream_error"
    assert attempt.response_metadata["error_kind"] == "stream_interrupted"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "POST /backend-api/codex/responses sends trusted Responses Lite marker from selected model metadata",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_responses_lite_marker",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup =
      upstream
      |> gateway_setup()
      |> put_setup_model_source_metadata!(%{"use_responses_lite" => true})

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic Responses Lite marker request")
        },
        [{"x-openai-internal-unapproved", "client-internal-spoof"}]
      )

    assert %{"id" => "resp_backend_responses_lite_marker"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    captured_headers = Map.new(captured.headers)

    assert captured_headers["x-openai-internal-codex-responses-lite"] == "true"
    refute Map.has_key?(captured_headers, "x-openai-internal-unapproved")
  end

  test "POST /backend-api/codex/responses ignores client-spoofed Responses Lite marker for non-Lite models",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_responses_lite_spoof_ignored",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic Responses Lite spoof request")
        },
        [
          {"x-openai-internal-codex-responses-lite", "true"},
          {"x-openai-internal-unapproved", "client-internal-spoof"}
        ]
      )

    assert %{"id" => "resp_backend_responses_lite_spoof_ignored"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    captured_headers = Map.new(captured.headers)

    refute Map.has_key?(captured_headers, "x-openai-internal-codex-responses-lite")
    refute Map.has_key?(captured_headers, "x-openai-internal-unapproved")
  end

  @tag :lineage_metadata_forwarding
  test "POST /backend-api/codex/v1/responses forwards approved lineage metadata with trusted Codex identity",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_v1_lineage_headers",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    metadata = lineage_metadata_fixture("forked-thread-lineage-alias")

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/v1/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic alias lineage forwarding request")
        },
        lineage_request_headers(metadata)
      )

    assert %{"id" => "resp_backend_v1_lineage_headers"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert_approved_lineage_headers_forwarded!(captured, metadata)
    assert_disallowed_client_headers_not_forwarded!(captured, setup)
    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  test "POST /backend-api/codex/v1/chat/completions does not forward lineage metadata headers",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_backend_v1_chat_lineage_boundary",
               "status" => "completed",
               "model" => "provider-gpt-test-model",
               "output" => [
                 %{
                   "type" => "message",
                   "content" => [%{"type" => "output_text", "text" => "alias chat answer"}]
                 }
               ],
               "usage" => %{"input_tokens" => 4, "output_tokens" => 6, "total_tokens" => 10}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)
    metadata = lineage_metadata_fixture("forked-thread-lineage-chat")

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/v1/chat/completions",
        %{
          "model" => setup.model.exposed_model_id,
          "messages" => [%{"role" => "user", "content" => "Synthetic user"}]
        },
        lineage_request_headers(metadata)
      )

    assert %{"id" => "resp_backend_v1_chat_lineage_boundary"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    captured_headers = Map.new(captured.headers)

    Enum.each(approved_lineage_header_names(), fn header_name ->
      refute Map.has_key?(captured_headers, header_name)
    end)

    assert_disallowed_client_headers_not_forwarded!(captured, setup)
    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  test "POST /backend-api/codex/responses keeps lineage metadata out of upstream error surfaces",
       %{conn: conn} do
    metadata = lineage_metadata_fixture("forked-thread-lineage-error")

    upstream =
      start_upstream(
        FakeUpstream.http_500_json_error(%{
          "error" => %{
            "code" => "server_error",
            "message" => "synthetic upstream failure"
          }
        })
      )

    setup = gateway_setup(upstream)

    logs =
      capture_log(fn ->
        conn =
          conn
          |> auth(setup)
          |> post_json_runtime_with_headers(
            "/backend-api/codex/responses",
            %{
              "model" => setup.model.exposed_model_id,
              "input" => native_text_input("synthetic lineage upstream error request")
            },
            lineage_request_headers(metadata)
          )

        response = json_response(conn, 500)
        assert %{"error" => %{"code" => "server_error"}} = response
        refute_lineage_text!(inspect(response), metadata)
      end)

    refute_lineage_text!(logs, metadata)

    assert [captured] = FakeUpstream.requests(upstream)
    assert_approved_lineage_headers_forwarded!(captured, metadata)
    assert_disallowed_client_headers_not_forwarded!(captured, setup)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"

    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  test "POST /backend-api/codex/v1/chat/completions returns OpenAI chat shape through the canonical backend responses path",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_backend_v1_chat_alias",
               "status" => "completed",
               "model" => "provider-gpt-test-model",
               "output" => [
                 %{
                   "type" => "message",
                   "content" => [%{"type" => "output_text", "text" => "alias chat answer"}]
                 }
               ],
               "usage" => %{"input_tokens" => 4, "output_tokens" => 6, "total_tokens" => 10}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{"role" => "system", "content" => "Synthetic system"},
          %{"role" => "user", "content" => "Synthetic user"}
        ]
      })

    assert %{
             "id" => "resp_backend_v1_chat_alias",
             "object" => "chat.completion",
             "choices" => [
               %{
                 "index" => 0,
                 "message" => %{"role" => "assistant", "content" => "alias chat answer"},
                 "finish_reason" => "stop"
               }
             ]
           } = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "succeeded"
  end

  @tag :unsupported_video_url
  test "POST /backend-api/codex/v1/chat/completions rejects video_url before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)
    durable_counts = pre_dispatch_durable_counts()

    assert durable_counts == %{requests: 0, attempts: 0, file_records: 0}

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "video_url",
                "video_url" => %{"url" => "https://example.com/video.mp4"}
              }
            ]
          }
        ]
      })

    assert json_response(response, 400) == %{
             "error" => %{
               "type" => "invalid_request_error",
               "code" => "invalid_request",
               "message" => "messages must contain role/content objects",
               "param" => "messages"
             }
           }

    assert FakeUpstream.count(upstream) == 0
    assert pre_dispatch_durable_counts() == durable_counts
  end

  @tag :issue_78
  test "POST /backend-api/codex/v1/chat/completions rejects strict non-object roots before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
    setup = gateway_setup(upstream)

    invalid_cases = [
      {"invalid_json_schema", "text.format.schema",
       %{
         "response_format" => %{
           "type" => "json_schema",
           "json_schema" => %{
             "name" => "array_root_fixture",
             "strict" => true,
             "schema" => %{"type" => "array", "items" => %{"type" => "string"}}
           }
         }
       }},
      {"invalid_function_parameters", "tools.0.parameters",
       %{
         "tools" => [
           %{
             "type" => "function",
             "function" => %{
               "name" => "root_ref_fixture",
               "strict" => true,
               "parameters" => %{
                 "$ref" => "#/$defs/arguments",
                 "$defs" => %{
                   "arguments" => %{
                     "type" => "object",
                     "additionalProperties" => false,
                     "properties" => %{"value" => %{"type" => "string"}},
                     "required" => ["value"]
                   }
                 }
               }
             }
           }
         ]
       }}
    ]

    counts = issue_78_durable_accounting_counts()

    Enum.each(invalid_cases, fn {expected_code, expected_param, fields} ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/backend-api/codex/v1/chat/completions",
          Map.merge(
            %{
              "model" => setup.model.exposed_model_id,
              "messages" => [%{"role" => "user", "content" => "Synthetic user"}]
            },
            fields
          )
        )

      assert %{
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => ^expected_code,
                 "param" => ^expected_param
               }
             } = json_response(response, 400)

      assert FakeUpstream.requests(upstream) == []
      assert issue_78_durable_accounting_counts() == counts
    end)
  end

  test "POST /backend-api/codex/v1/chat/completions emits a terminal error after visible upstream interruption",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.abrupt_close_mid_stream([
          {"response.output_text.delta",
           %{
             "type" => "response.output_text.delta",
             "delta" => "visible backend alias answer"
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [%{"role" => "user", "content" => "Synthetic user"}],
        "stream" => true
      })

    assert conn.status == 200
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    refute conn.resp_body =~ "data: [DONE]\n\n"

    chunks =
      conn.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
      |> Enum.map(&CodexPooler.JSON.decode!/1)

    assert [
             %{"choices" => [%{"delta" => %{"role" => "assistant"}}]},
             %{"choices" => [%{"delta" => %{"content" => "visible backend alias answer"}}]},
             terminal
           ] = chunks

    assert terminal == %{
             "error" => %{
               "message" => "upstream request failed: stream interrupted before terminal response event",
               "type" => "server_error",
               "code" => "server_error",
               "param" => nil
             }
           }

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "failed"
    assert request.last_error_code == "upstream_stream_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_stream_error"
    assert FakeUpstream.count(upstream) == 1
  end

  test "POST /backend-api/codex/v1/chat/completions treats whitespace event labels as absent",
       %{conn: conn} do
    failed =
      %{
        "type" => "response.failed",
        "prompt" => "private-backend-chat-blank-label-sentinel",
        "response" => %{
          "id" => "resp_backend_chat_blank_label",
          "status" => "failed",
          "error" => %{
            "code" => "context_length_exceeded",
            "message" => "private backend provider detail"
          }
        }
      }

    raw_failed = "event: \t \ndata: " <> CodexPooler.JSON.encode!(failed) <> "\n\n"

    late_completed =
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{"id" => "resp_backend_chat_late", "status" => "completed"}
       }}

    upstream =
      start_upstream(FakeUpstream.sse_stream([raw_failed, late_completed], done: false))

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [%{"role" => "user", "content" => "Synthetic user"}],
        "stream" => true
      })

    assert conn.status == 200
    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"

    assert [%{"error" => error}] =
             conn.resp_body
             |> String.split("\n\n", trim: true)
             |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
             |> Enum.map(&CodexPooler.JSON.decode!/1)

    assert error["code"] == "context_length_exceeded"
    assert error["message"] == "upstream request failed"
    refute conn.resp_body =~ "private-backend-chat-blank-label-sentinel"
    refute conn.resp_body =~ "private backend provider detail"
    refute conn.resp_body =~ "resp_backend_chat_late"
    refute conn.resp_body =~ "data: [DONE]"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == "context_length_exceeded"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "context_length_exceeded"
  end

  test "POST /backend-api/codex/responses keeps instruction-role input messages backend-native",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_native_instruction_roles",
          "object" => "response",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "instructions" => "synthetic backend top-level instruction",
        "input" => [
          %{"role" => "developer", "content" => "synthetic backend developer input"},
          %{
            "role" => "system",
            "content" => [
              %{"type" => "input_text", "text" => "synthetic backend system input"}
            ]
          },
          %{"role" => "user", "content" => "synthetic backend user input"}
        ]
      })

    assert %{"id" => "resp_backend_native_instruction_roles"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["instructions"] == "synthetic backend top-level instruction"

    assert captured.json["input"] == [
             %{"role" => "developer", "content" => "synthetic backend developer input"},
             %{
               "role" => "system",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic backend system input"}
               ]
             },
             %{"role" => "user", "content" => "synthetic backend user input"}
           ]

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "succeeded"

    metadata_text = inspect({request.request_metadata, RequestLogs.list(setup.pool)})
    refute metadata_text =~ "synthetic backend top-level instruction"
    refute metadata_text =~ "synthetic backend developer input"
    refute metadata_text =~ "synthetic backend system input"
    refute metadata_text =~ "synthetic backend user input"
  end

  test "POST /backend-api/codex/v1/chat/completions falls back to input without executable tool merging",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_v1_chat_fallback",
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "fallback alias answer"}]
            }
          ],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream)
    additional_tools_item = additional_tools_item()

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [],
        "input" => [
          %{"role" => "user", "content" => "synthetic alias chat fallback input"},
          additional_tools_item
        ]
      })

    assert %{
             "id" => "resp_backend_v1_chat_fallback",
             "object" => "chat.completion",
             "choices" => [
               %{
                 "message" => %{"role" => "assistant", "content" => "fallback alias answer"},
                 "finish_reason" => "stop"
               }
             ]
           } = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    refute Map.has_key?(captured.json, "tools")
    refute Map.has_key?(captured.json, "tool_choice")

    assert captured.json["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic alias chat fallback input"}
               ]
             },
             additional_tools_item
           ]

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.status == "succeeded"

    metadata_text = inspect(request.request_metadata)
    refute metadata_text =~ "synthetic alias chat fallback input"
    refute metadata_text =~ "lookup_additional_fixture"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
  end

  test "POST /backend-api/codex/responses omits neutral service tiers at the upstream boundary",
       %{conn: _conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_neutral_tier",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    prompt_marker = "neutral-tier-prompt-do-not-log"

    payloads = [
      %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("#{prompt_marker}-omitted")
      },
      %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("#{prompt_marker}-default"),
        "service_tier" => "default"
      },
      %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("#{prompt_marker}-auto"),
        "service_tier" => "auto"
      }
    ]

    for payload <- payloads do
      conn = build_conn() |> auth(setup) |> post("/backend-api/codex/responses", payload)
      assert %{"id" => "resp_neutral_tier"} = json_response(conn, 200)
    end

    requests = FakeUpstream.requests(upstream)
    assert length(requests) == 3
    assert Enum.all?(requests, &(not Map.has_key?(&1.json, "service_tier")))

    request_rows =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert Enum.map(
             request_rows,
             &get_in(&1.request_metadata, ["pricing", "requested_service_tier"])
           ) == [
             nil,
             "default",
             "auto"
           ]

    metadata_text = inspect(Enum.map(request_rows, & &1.request_metadata))
    refute metadata_text =~ prompt_marker
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "upstream-token"
  end

  test "POST /backend-api/codex/responses preserves concrete tiers and applies API-key policy",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_policy_tier",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
        })
      )

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "service_tiers" => [
              %{
                "id" => "priority",
                "name" => "Priority",
                "description" => "Priority processing for synthetic tests."
              }
            ]
          }
        }
      )

    setup.model
    |> Ecto.Changeset.change(%{
      metadata:
        Map.put(setup.model.metadata, "source_assignment_models", %{
          setup.assignment.id =>
            Map.put(
              setup.model.metadata["upstream_model"],
              "slug",
              setup.model.exposed_model_id
            )
        })
    })
    |> Repo.update!()

    priority_payload = %{
      "model" => setup.model.exposed_model_id,
      "input" => native_text_input("concrete tier prompt should not log"),
      "service_tier" => "priority"
    }

    conn = conn |> auth(setup) |> post("/backend-api/codex/responses", priority_payload)
    assert %{"id" => "resp_policy_tier"} = json_response(conn, 200)
    assert [priority_request] = FakeUpstream.requests(upstream)
    assert priority_request.json["service_tier"] == "priority"

    setup.api_key
    |> Ecto.Changeset.change(%{enforced_service_tier: "default"})
    |> Repo.update!()

    default_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", priority_payload)

    assert %{"id" => "resp_policy_tier"} = json_response(default_conn, 200)
    default_request = upstream |> FakeUpstream.requests() |> List.last()
    refute Map.has_key?(default_request.json, "service_tier")

    setup.api_key
    |> Ecto.Changeset.change(%{enforced_service_tier: "priority"})
    |> Repo.update!()

    enforced_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("enforced tier prompt should not log"),
        "service_tier" => "default"
      })

    assert %{"id" => "resp_policy_tier"} = json_response(enforced_conn, 200)
    enforced_request = upstream |> FakeUpstream.requests() |> List.last()
    assert enforced_request.json["service_tier"] == "priority"

    request_rows =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert Enum.map(
             request_rows,
             &get_in(&1.request_metadata, ["pricing", "requested_service_tier"])
           ) == [
             "priority",
             "default",
             "priority"
           ]

    metadata_text = inspect(Enum.map(request_rows, & &1.request_metadata))
    refute metadata_text =~ "concrete tier prompt should not log"
    refute metadata_text =~ "enforced tier prompt should not log"
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "upstream-token"
  end

  test "POST /backend-api/codex/responses canonicalizes fast and preserves provider response bytes" do
    provider_payload = %{
      "id" => "resp_backend_fast_tier",
      "object" => "response",
      "service_tier" => "fast",
      "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
    }

    upstream = start_upstream(FakeUpstream.json_response(provider_payload))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{
            "service_tiers" => [%{"id" => "priority", "name" => "Priority"}]
          }
        }
      )

    conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic fast tier request"),
        "service_tier" => "fast"
      })

    assert conn.status == 200
    assert conn.resp_body == CodexPooler.JSON.encode!(provider_payload)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["service_tier"] == "priority"
  end

  test "POST /backend-api/codex/responses denies unadvertised fast aliases before work" do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
    setup = gateway_setup(upstream)

    conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic denied fast tier request"),
        "service_tier" => "fast"
      })

    assert %{"error" => %{"code" => "no_compatible_backend"}} = json_response(conn, 503)
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "no_compatible_backend"
    refute inspect(request.request_metadata) =~ "synthetic denied fast tier request"
    refute inspect(request.request_metadata) =~ setup.raw_key
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0

    assert Repo.aggregate(
             from(entry in LedgerEntry, where: entry.request_id == ^request.id),
             :count
           ) == 0
  end

  test "POST /backend-api/codex/responses does not cross a divergent capability partition",
       %{conn: conn} do
    incompatible_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_incompatible",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    compatible_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_compatible",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
        })
      )

    setup = gateway_setup(incompatible_upstream)

    compatible =
      active_upstream_assignment_fixture(setup.pool, %{
        chatgpt_account_id: "acct_response_capable",
        metadata: %{"base_url" => FakeUpstream.url(compatible_upstream)},
        access_token: "response-capable-token"
      })

    prime_routing_quota!(compatible.identity)

    incompatible_model = %{
      "slug" => setup.model.exposed_model_id,
      "id" => setup.model.upstream_model_id,
      "capabilities" => %{"responses" => false, "streaming" => true}
    }

    compatible_model = %{
      "slug" => setup.model.exposed_model_id,
      "id" => setup.model.upstream_model_id,
      "capabilities" => %{"responses" => true, "streaming" => true}
    }

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        source_assignment_count: 2,
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id, compatible.assignment.id],
          "source_assignment_models" => %{
            setup.assignment.id => incompatible_model,
            compatible.assignment.id => compatible_model
          },
          "upstream_model" => compatible_model
        }
      })
      |> Repo.update!()

    setup = Map.put(setup, :model, model)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("use responses")
      })

    assert %{"error" => %{"code" => "no_eligible_backend"}} = json_response(conn, 503)
    assert FakeUpstream.requests(incompatible_upstream) == []
    assert FakeUpstream.requests(compatible_upstream) == []
    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id), :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  test "POST /backend-api/codex/responses rejects a malformed canonical hard pin without accounting work",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
    setup = gateway_setup(upstream)

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        metadata: %{
          setup.model.metadata
          | "source_assignment_models" => %{setup.assignment.id => "malformed"}
        }
      })
      |> Repo.update!()

    setup = Map.put(setup, :model, model)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_malformed_canonical_pin_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, setup.assignment, previous_response_id)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => model.exposed_model_id,
        "input" => native_text_input("synthetic malformed canonical pin"),
        "previous_response_id" => previous_response_id
      })

    assert %{"error" => %{"code" => "pinned_continuation_unavailable"}} =
             json_response(response, 503)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id), :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  test "POST /backend-api/codex/responses accepts sparse real Codex model metadata", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_sparse_metadata",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
        })
      )

    setup = gateway_setup(upstream)

    sparse_model = %{
      "slug" => setup.model.exposed_model_id,
      "id" => setup.model.upstream_model_id,
      "capabilities" => %{},
      "input_modalities" => ["text", "image"],
      "prefer_websockets" => true,
      "supports_parallel_tool_calls" => true,
      "supported_reasoning_levels" => ["low", "medium", "high", "xhigh"]
    }

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        metadata: %{
          "source_assignment_ids" => [setup.assignment.id],
          "source_assignment_models" => %{setup.assignment.id => sparse_model},
          "upstream_model" => sparse_model
        }
      })
      |> Repo.update!()

    conn =
      conn
      |> auth(%{setup | model: model})
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("use sparse real metadata"),
        "reasoning" => %{},
        "service_tier" => "default",
        "stream" => true,
        "tools" => []
      })

    assert %{"id" => "resp_sparse_metadata"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    refute Map.has_key?(captured.json, "service_tier")
  end

  test "GET /backend-api/codex/models keeps explicit top-level image metadata over nested upstream overrides",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"data" => []}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "input_modalities" => ["text", "image"],
          "supports_image_detail_original" => true,
          "upstream_model" => %{
            "input_modalities" => ["text"],
            "supports_image_detail_original" => false
          }
        }
      )

    conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => [model]} = json_response(conn, 200)
    assert model["input_modalities"] == ["text", "image"]
    assert model["supports_image_detail_original"] == true
    assert FakeUpstream.count(upstream) == 0
  end

  test "POST /backend-api/codex/responses accounts local endpoint and forwards upstream backend responses",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hello"),
        "max_output_tokens" => 128,
        "prompt_cache_retention" => "24h",
        "safety_identifier" => "safe_fixture",
        "temperature" => 0.2,
        "top_p" => 0.9
      })

    assert %{"id" => "resp_backend"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    assert captured.json["max_output_tokens"] == 128
    refute Map.has_key?(captured.json, "prompt_cache_retention")
    refute Map.has_key?(captured.json, "safety_identifier")
    refute Map.has_key?(captured.json, "temperature")
    refute Map.has_key?(captured.json, "top_p")
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_json"
    assert request.status == "succeeded"
  end

  test "backend Responses JSON and SSE derive current credential residency without persisting it",
       %{conn: conn} do
    previous_observation =
      Application.get_env(:codex_pooler, :permanent_full_mode_egress_observation_enabled, false)

    handler_id = {__MODULE__, :residency, System.unique_integer([:positive])}
    parent = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :gateway, :upstream, :permanent_full_mode_egress_observation],
        fn _event, _measurements, metadata, _config ->
          send(parent, {handler_id, metadata})
        end,
        nil
      )

    Application.put_env(:codex_pooler, :permanent_full_mode_egress_observation_enabled, true)

    on_exit(fn ->
      Application.put_env(
        :codex_pooler,
        :permanent_full_mode_egress_observation_enabled,
        previous_observation
      )

      :telemetry.detach(handler_id)
    end)

    cases = [
      {:json, "synthetic-json-residency", false},
      {:sse, "synthetic-sse-residency", true},
      {:json, "no_constraint", false}
    ]

    for {response_kind, residency, stream?} <- cases do
      upstream = start_upstream(residency_upstream(response_kind))
      setup = gateway_setup(upstream)
      token = synthetic_access_jwt(residency)

      assert {:ok, _secret} =
               Upstreams.store_encrypted_secret(setup.identity, %{
                 secret_kind: "access_token",
                 plaintext: token
               })

      {response, log} =
        with_log(fn ->
          conn
          |> recycle()
          |> put_req_header(
            "x-openai-internal-codex-residency",
            "caller-residency-must-not-win"
          )
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("synthetic residency boundary input"),
            "stream" => stream?
          })
        end)

      assert response.status == 200
      assert [captured] = FakeUpstream.requests(upstream)

      assert [{"chatgpt-account-id", account_id}] =
               header_entries(captured.headers, "chatgpt-account-id")

      assert account_id == setup.identity.chatgpt_account_id

      residency_headers =
        header_entries(captured.headers, "x-openai-internal-codex-residency")

      if residency == "no_constraint" do
        assert residency_headers == []
      else
        assert [{"x-openai-internal-codex-residency", ^residency}] = residency_headers
      end

      assert_receive {^handler_id, telemetry_metadata}
      assert telemetry_metadata.transport == :http

      assert "x-openai-internal-codex-residency" in telemetry_metadata.header_names ==
               (residency != "no_constraint")

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "succeeded"
      assert request.transport == if(stream?, do: "http_sse", else: "http_json")
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert attempt.status == "succeeded"

      persistence_text =
        inspect({
          request.request_metadata,
          attempt.response_metadata,
          Repo.all(from(e in AuditEvent, where: e.pool_id == ^setup.pool.id)),
          RequestLogs.list(setup.pool.id, limit: 10).items,
          telemetry_metadata
        })

      refute persistence_text =~ token
      refute persistence_text =~ residency
      refute persistence_text =~ "caller-residency-must-not-win"
      refute log =~ token
      refute log =~ residency
      refute log =~ "caller-residency-must-not-win"
    end
  end

  test "POST /backend-api/codex/responses uses session-id for local continuity without forwarding it",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_session_id_continuity",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    session_header = "session-id-continuity-fixture"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("x-codex-session-id", " ")
      |> put_req_header("session-id", session_header)
      |> put_req_header("x-session-id", "lower-priority-session-id-continuity-fixture")
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("session id continuity fixture")
      })

    second_conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("session id continuity reuse fixture")
      })

    assert %{"id" => "resp_session_id_continuity"} = json_response(first_conn, 200)
    assert %{"id" => "resp_session_id_continuity"} = json_response(second_conn, 200)

    assert %CodexSession{} = session = Repo.get_by(CodexSession, session_key: session_header)

    requests =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert length(requests) == 2
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_id"] == session.id))
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_key"] == session_header))

    assert [first_upstream_request, second_upstream_request] = FakeUpstream.requests(upstream)

    for captured <- [first_upstream_request, second_upstream_request] do
      captured_headers = Map.new(captured.headers)

      # The client's own session-id is the provider's sticky-routing key and is
      # forwarded verbatim; the Pooler-local continuity headers stay local.
      assert captured_headers["session-id"] == session_header
      refute Map.has_key?(captured_headers, "x-session-id")
      refute Map.has_key?(captured_headers, "x-session-affinity")
    end
  end

  test "POST /backend-api/codex/responses uses x-session-id for local continuity without forwarding it",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_x_session_id_continuity",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    session_header = "x-session-id-continuity-fixture"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", " ")
      |> put_req_header("x-session-id", session_header)
      |> put_req_header("x-session-affinity", "lower-priority-affinity-fixture")
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("x-session-id continuity fixture")
      })

    second_conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("x-session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("x-session-id continuity reuse fixture")
      })

    assert %{"id" => "resp_x_session_id_continuity"} = json_response(first_conn, 200)
    assert %{"id" => "resp_x_session_id_continuity"} = json_response(second_conn, 200)

    assert %CodexSession{} = session = Repo.get_by(CodexSession, session_key: session_header)
    refute Repo.get_by(CodexSession, session_key: "lower-priority-affinity-fixture")

    requests =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert length(requests) == 2
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_id"] == session.id))
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_key"] == session_header))

    assert [first_upstream_request, second_upstream_request] = FakeUpstream.requests(upstream)

    for captured <- [first_upstream_request, second_upstream_request] do
      captured_headers = Map.new(captured.headers)

      # The alias stays local; the provider gets only its Pool- and
      # key-scoped digest, since the body has no prompt_cache_key
      # (findings#206 row 206-606).
      assert captured_headers["session-id"] == continuity_alias_session_id(setup, session_header)
      refute captured_headers["session-id"] == session_header
      refute Map.has_key?(captured_headers, "x-session-id")
      refute Map.has_key?(captured_headers, "x-session-affinity")
    end
  end

  test "POST /backend-api/codex/responses uses x-session-affinity for local continuity without forwarding it",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_session_affinity_continuity",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    session_header = "session-affinity-continuity-fixture"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", " ")
      |> put_req_header("x-session-affinity", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("session affinity continuity fixture")
      })

    second_conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("x-session-affinity", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("session affinity continuity reuse fixture")
      })

    assert %{"id" => "resp_session_affinity_continuity"} = json_response(first_conn, 200)
    assert %{"id" => "resp_session_affinity_continuity"} = json_response(second_conn, 200)

    assert %CodexSession{} = session = Repo.get_by(CodexSession, session_key: session_header)

    requests =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert length(requests) == 2
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_id"] == session.id))
    assert Enum.all?(requests, &(&1.request_metadata["codex_session_key"] == session_header))

    assert [first_upstream_request, second_upstream_request] = FakeUpstream.requests(upstream)

    for captured <- [first_upstream_request, second_upstream_request] do
      captured_headers = Map.new(captured.headers)

      # The alias stays local; the provider gets only its Pool- and
      # key-scoped digest, since the body has no prompt_cache_key
      # (findings#206 row 206-606).
      assert captured_headers["session-id"] == continuity_alias_session_id(setup, session_header)
      refute captured_headers["session-id"] == session_header
      refute Map.has_key?(captured_headers, "x-session-id")
      refute Map.has_key?(captured_headers, "x-session-affinity")
    end
  end

  test "POST /backend-api/codex/responses prefers x-codex-window-id over broader continuity headers",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_header_precedence",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    raw_window_id = "window-session-wins-fixture"
    expected_session_key = hashed_window_session_key(raw_window_id)

    conn =
      conn
      |> auth(setup)
      |> put_req_header("x-codex-window-id", raw_window_id)
      |> put_req_header("x-codex-session-id", "codex-session-lower-priority-fixture")
      |> put_req_header("session-id", "session-id-lower-priority-fixture")
      |> put_req_header("x-session-id", "x-session-id-lower-priority-fixture")
      |> put_req_header("x-session-affinity", "session-affinity-lower-priority-fixture")
      |> put_req_header("session_id", "session-underscore-lower-priority-fixture")
      |> put_req_header("x-codex-conversation-id", "conversation-lower-priority-fixture")
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("header precedence continuity fixture")
      })

    assert %{"id" => "resp_header_precedence"} = json_response(conn, 200)

    assert %CodexSession{} =
             session =
             Repo.get_by(CodexSession, session_key: expected_session_key)

    refute Repo.get_by(CodexSession, session_key: "codex-session-lower-priority-fixture")
    refute Repo.get_by(CodexSession, session_key: "session-id-lower-priority-fixture")
    refute Repo.get_by(CodexSession, session_key: "x-session-id-lower-priority-fixture")
    refute Repo.get_by(CodexSession, session_key: "session-affinity-lower-priority-fixture")
    refute Repo.get_by(CodexSession, session_key: "session-underscore-lower-priority-fixture")
    refute Repo.get_by(CodexSession, session_key: "conversation-lower-priority-fixture")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.request_metadata["codex_session_key"] == expected_session_key

    assert [captured] = FakeUpstream.requests(upstream)
    captured_headers = Map.new(captured.headers)

    assert captured_headers["session-id"] == "session-id-lower-priority-fixture"
    refute Map.has_key?(captured_headers, "x-session-id")
    refute Map.has_key?(captured_headers, "x-session-affinity")
  end

  for mode <- ["full", "lite"], window_header? <- [true, false] do
    @tag :ephemeral_fork_cache
    test "ephemeral fork HTTP cache identity in #{mode}, window header #{window_header?}" do
      # Synthetic wire contract from openai/codex#44862, not a released-client probe.
      upstream =
        start_upstream(
          FakeUpstream.json_response(%{
            "object" => "response",
            "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
          })
        )

      setup = gateway_setup(upstream)
      scope = BackendCodexWebsocketSupport.model_serving_scope()

      BackendCodexWebsocketSupport.set_model_serving_mode!(
        scope,
        setup,
        unquote(mode)
      )

      for thread <- ["synthetic-parent", "synthetic-fork", "synthetic-parent"] do
        conn =
          build_conn()
          |> auth(setup)
          |> put_req_header("session-id", "synthetic-parent")
          |> put_req_header("thread-id", thread)

        conn =
          if unquote(window_header?),
            do: put_req_header(conn, "x-codex-window-id", thread <> ":0"),
            else: conn

        conn =
          post(conn, "/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "prompt_cache_key" => "synthetic-parent",
            "input" => native_text_input("synthetic fork contract"),
            "client_metadata" => %{
              "x-codex-turn-metadata" =>
                CodexPooler.JSON.encode!(%{
                  "session_id" => thread,
                  "turn_id" => Ecto.UUID.generate(),
                  "request_kind" => "turn"
                })
            }
          })

        assert json_response(conn, 200)["object"] == "response"
      end

      assert [parent, fork, resumed] =
               Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id, order_by: r.admitted_at))

      parent_session = parent.request_metadata["codex_session_id"]
      fork_session = fork.request_metadata["codex_session_id"]
      assert is_binary(parent_session)
      assert is_binary(fork_session)
      assert resumed.request_metadata["codex_session_id"] == parent_session

      if unquote(window_header?) do
        refute fork_session == parent_session

        assert Repo.aggregate(from(s in CodexSession, where: s.pool_id == ^setup.pool.id), :count) ==
                 2
      else
        # Existing fallback uses session-id, not thread-id or body session metadata.
        assert fork_session == parent_session

        assert Repo.aggregate(from(s in CodexSession, where: s.pool_id == ^setup.pool.id), :count) ==
                 1
      end

      captured = FakeUpstream.requests(upstream)
      assert length(captured) == 3

      for {request, thread} <-
            Enum.zip(captured, ["synthetic-parent", "synthetic-fork", "synthetic-parent"]) do
        assert Map.new(request.headers)["session-id"] == "synthetic-parent"
        assert Map.new(request.headers)["thread-id"] == thread
        assert request.json["prompt_cache_key"] == "synthetic-parent"

        assert Map.new(request.headers)["x-openai-internal-codex-responses-lite"] ==
                 if(unquote(mode) == "lite", do: "true", else: nil)
      end
    end
  end

  test "backend control-plane proxy routes are absent before auth, parsing, or upstream dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)

    for {method, path, content_type} <- pruned_control_plane_requests() do
      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> dispatch_pruned_control_plane_request(method, path, content_type)

      assert html_response(conn, 404) =~ "Not Found"
    end

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id), :count) == 0

    assert Repo.aggregate(Attempt, :count, :id) == 0
  end

  test "POST /backend-api/codex/responses rejects malformed JSON after auth before upstream dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post_raw_runtime("/backend-api/codex/responses", ~s({"model":), "application/json")

    assert %{
             "error" => %{
               "code" => "invalid_request",
               "message" => "request body must be valid JSON"
             }
           } = json_response(conn, 400)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(from(r in Request, where: r.pool_id == ^setup.pool.id), :count) == 0
  end

  test "POST /backend-api/codex/responses records HTTP latency after upstream response", %{
    conn: conn
  } do
    release_ref = make_ref()

    upstream =
      start_upstream(FakeUpstream.timeout_before_headers(notify: self(), release_ref: release_ref))

    setup = gateway_setup(upstream)

    parent = self()

    task =
      Task.async(fn ->
        Sandbox.allow(CodexPooler.Repo, parent, self())

        conn
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("hello")
        })
      end)

    assert_receive {:fake_upstream_timeout_barrier, :before_headers, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    conn = Task.await(task, @detection_timeout_ms)

    assert %{"late" => true} = json_response(conn, 200)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
    assert is_integer(attempt.latency_ms)
    assert attempt.latency_ms >= 0
  end

  test "POST /backend-api/codex/responses normalizes assignment base URLs ending in backend-api",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_normalized_base_url",
          "object" => "response"
        })
      )

    setup = gateway_setup(upstream)
    base_url = FakeUpstream.url(upstream) <> "/backend-api"

    assignment =
      setup.assignment
      |> Ecto.Changeset.change(%{metadata: %{"base_url" => base_url}})
      |> Repo.update!()

    setup = %{setup | assignment: assignment}

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hello")
      })

    assert %{"id" => "resp_normalized_base_url"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
  end

  test "POST /backend-api/codex/responses finalizes reservation on upstream transport error",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_transport_error_should_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(upstream)
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_socket)
    :ok = :gen_tcp.close(listen_socket)
    closed_base_url = "http://127.0.0.1:#{port}"

    assert {:ok, _identity} =
             IdentityLifecycle.update_upstream_identity(setup.identity, %{
               metadata: %{"base_url" => closed_base_url}
             })

    assert {:ok, _assignment} =
             PoolAssignments.update_pool_assignment(setup.assignment, %{
               metadata: %{"base_url" => closed_base_url}
             })

    logs =
      capture_log(fn ->
        conn =
          conn
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("sensitive transport body")
          })

        public_payload = json_response(conn, 502)

        assert %{"error" => %{"code" => "upstream_request_failed", "message" => message}} =
                 public_payload

        assert message == "upstream request failed"
        refute inspect(public_payload) =~ "transport_failure"
        refute inspect(public_payload) =~ "Req.TransportError"
      end)

    assert logs =~ "gateway upstream transport failed"
    assert logs =~ "endpoint=/backend-api/codex/responses"
    assert logs =~ "upstream_identity_id=#{setup.identity.id}"
    assert logs =~ "pool_upstream_assignment_id=#{setup.assignment.id}"
    assert logs =~ "exception="
    assert logs =~ "reason="
    refute logs =~ "sensitive transport body"
    refute logs =~ "upstream-token"
    refute logs =~ "authorization"
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_json"
    assert request.status == "failed"
    assert request.response_status_code == 502
    assert request.last_error_code == "upstream_network_error"
    refute inspect(request.request_metadata) =~ "sensitive transport body"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_network_error"
    assert attempt.usage_status == "usage_unknown"
    assert attempt.response_metadata["error_code"] == "upstream_network_error"

    assert_safe_transport_failure_metadata!(attempt, [
      "sensitive transport body",
      "upstream-token",
      "authorization"
    ])

    refute inspect(attempt.response_metadata) =~ "sensitive transport body"

    assert [%BridgeDemotion{reason_code: "upstream_network_error", status: "active"}] =
             Repo.all(
               from(d in BridgeDemotion,
                 where:
                   d.pool_id == ^setup.pool.id and
                     d.pool_upstream_assignment_id == ^setup.assignment.id
               )
             )

    assert [
             %RoutingCircuitState{
               reason_code: "upstream_network_error",
               status: "closed",
               failure_count: 1
             }
           ] =
             Repo.all(
               from(c in RoutingCircuitState,
                 where:
                   c.pool_id == ^setup.pool.id and
                     c.pool_upstream_assignment_id == ^setup.assignment.id and
                     c.route_class == "proxy_http"
               )
             )
  end

  @tag :prompt_cache_adaptation
  test "POST /backend-api/codex/responses records adapted controls after serialization fails at transport",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_protocol_error_should_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(upstream)
    %{base_url: invalid_base_url, served_ref: served_ref} = start_invalid_content_length_server!()

    assert {:ok, _identity} =
             IdentityLifecycle.update_upstream_identity(setup.identity, %{
               metadata: %{"base_url" => invalid_base_url}
             })

    assert {:ok, _assignment} =
             PoolAssignments.update_pool_assignment(setup.assignment, %{
               metadata: %{"base_url" => invalid_base_url}
             })

    logs =
      capture_log(fn ->
        conn =
          conn
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "prompt_cache_key" => "transport-failure-cache-key",
            "prompt_cache_options" => %{"mode" => "explicit", "ttl" => "30m"},
            "input" => [
              %{
                "type" => "message",
                "role" => "user",
                "content" => [
                  %{
                    "type" => "input_text",
                    "text" => "sensitive protocol body",
                    "prompt_cache_breakpoint" => %{"mode" => "explicit"}
                  }
                ]
              }
            ]
          })

        public_payload = json_response(conn, 502)

        assert %{"error" => %{"code" => "upstream_request_failed", "message" => message}} =
                 public_payload

        assert message == "upstream request failed"
        refute inspect(public_payload) =~ "transport_failure"
        refute inspect(public_payload) =~ "Req.HTTPError"
        refute inspect(public_payload) =~ "invalid_content_length_header"
      end)

    assert_receive {^served_ref, :served}, @detection_timeout_ms

    assert logs =~ "gateway upstream transport failed"
    assert logs =~ "endpoint=/backend-api/codex/responses"
    assert logs =~ "upstream_identity_id=#{setup.identity.id}"
    assert logs =~ "pool_upstream_assignment_id=#{setup.assignment.id}"
    assert logs =~ "exception=Req.HTTPError"
    assert logs =~ "reason=invalid_content_length_header"
    refute logs =~ "sensitive protocol body"
    refute logs =~ "upstream-token"
    refute logs =~ "authorization"
    assert FakeUpstream.count(upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_json"
    assert request.status == "failed"
    assert request.response_status_code == 502
    assert request.last_error_code == "upstream_network_error"
    refute inspect(request.request_metadata) =~ "sensitive protocol body"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_network_error"
    assert attempt.usage_status == "usage_unknown"
    assert attempt.response_metadata["error_code"] == "upstream_network_error"
    assert attempt.response_metadata["prompt_cache_controls_downgraded"] == true
    refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")

    assert_transport_failure_metadata!(attempt, %{
      "exception" => "Req.HTTPError",
      "phase" => "request",
      "reason" => "invalid_content_length_header",
      "reason_class" => "Req.HTTPError"
    })

    assert_safe_transport_failure_metadata!(attempt, [
      "sensitive protocol body",
      "upstream-token",
      "authorization"
    ])

    refute inspect(attempt.response_metadata) =~ "sensitive protocol body"
  end

  @tag :prompt_cache_adaptation
  @tag :capture_log
  test "POST /backend-api/codex/responses recomputes adapted controls for each retry attempt",
       %{conn: conn} do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_transport_retry_should_not_run",
          "object" => "response"
        })
      )

    success_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_transport_retry_success",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(first_upstream)
    {:ok, listen_socket} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen_socket)
    :ok = :gen_tcp.close(listen_socket)
    closed_base_url = "http://127.0.0.1:#{port}"

    assert {:ok, _identity} =
             IdentityLifecycle.update_upstream_identity(setup.identity, %{
               metadata: %{"base_url" => closed_base_url}
             })

    assert {:ok, _assignment} =
             PoolAssignments.update_pool_assignment(setup.assignment, %{
               metadata: %{"base_url" => closed_base_url}
             })

    success =
      gateway_upstream(setup.pool, success_upstream, "upstream-token-transport-fallback", compact?: false)

    prime_routing_quota!(success.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, success.assignment])
      )

    request_id = seed_with_assignment_order([setup.assignment.id, success.assignment.id])

    prompt_cache_key =
      prompt_cache_key_with_assignment_order(setup, [setup.assignment.id, success.assignment.id])

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> put_req_header("x-sensitive-header", "secret-header-value")
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "prompt_cache_key" => prompt_cache_key,
        "prompt_cache_options" => %{"mode" => "explicit", "ttl" => "30m"},
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{
                "type" => "input_text",
                "text" => "retryable transport body token",
                "prompt_cache_breakpoint" => %{"mode" => "explicit"}
              }
            ]
          }
        ]
      })

    assert %{"id" => "resp_transport_retry_success"} = json_response(conn, 200)
    assert FakeUpstream.count(first_upstream) == 0
    assert FakeUpstream.count(success_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == "upstream_network_error"
    assert first_attempt.response_metadata["error_code"] == "upstream_network_error"
    assert first_attempt.response_metadata["prompt_cache_controls_downgraded"] == true

    assert_safe_transport_failure_metadata!(first_attempt, [
      "retryable transport body token",
      "secret-header-value",
      "upstream-token-transport-fallback",
      "authorization"
    ])

    assert second_attempt.pool_upstream_assignment_id == success.assignment.id
    assert second_attempt.status == "succeeded"
    assert second_attempt.response_metadata["prompt_cache_controls_downgraded"] == true
    refute Map.has_key?(second_attempt.response_metadata, "transport_failure")

    assert [captured] = FakeUpstream.requests(success_upstream)
    assert captured.json["prompt_cache_key"] == prompt_cache_key
    refute Map.has_key?(captured.json, "prompt_cache_options")
    refute inspect(captured.json) =~ "prompt_cache_breakpoint"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_json"
    assert request.retry_count == 1
    assert request.last_error_code == nil
    refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")
    refute inspect(request.request_metadata) =~ "retryable transport body token"
    refute inspect(request.request_metadata) =~ "secret-header-value"
  end

  for {transport, stream?, route_class} <- [{"http_json", false, "proxy_http"}, {"http_sse", true, "proxy_stream"}] do
    test "a cold upstream pool timeout settles the #{transport} request and releases its half-open probe", %{conn: conn} do
      upstream = start_upstream(FakeUpstream.json_response(%{}))
      setup = gateway_setup(upstream)
      circuit = half_open_circuit!(setup, setup.assignment) |> Ecto.Changeset.change(route_class: unquote(route_class)) |> Repo.update!()
      finch = start_gateway_finch!(upstream)
      manager = FinchPoolManager.manager_name(finch)
      payload = %{"model" => setup.model.exposed_model_id, "input" => native_text_input("cold pool fixture"), "stream" => unquote(stream?)}

      :ok = :sys.suspend(manager)

      try do
        {conn, logs} = with_log(fn -> conn |> auth(setup) |> post("/backend-api/codex/responses", payload) end)
        assert_local_pool_failure!(conn, logs, setup, unquote(transport), "pool_not_available", "cold pool fixture")
      after
        :ok = :sys.resume(manager)
      end

      assert FakeUpstream.count(upstream) == 0

      # Admission creates the generation. A neutral completion keeps it and relinquishes just this request's slot.
      assert %{status: "half_open", failure_count: 1, success_count: 0, probe_admission_ids: [], probe_generation: generation, metadata: %{"probe_in_flight_count" => 0}} = Repo.reload!(circuit)
      assert is_binary(generation)
    end
  end

  for {transport, stream?} <- [{"http_json", false}, {"http_sse", true}] do
    test "an exhausted HTTP/1 pool settles the #{transport} request without sending it upstream", %{conn: conn} do
      release_ref = make_ref()
      held = FakeUpstream.timeout_after_sse_headers(notify: self(), release_ref: release_ref)
      upstream = start_upstream(FakeUpstream.strict_sequence([held, {:raw_body, 204, "", []}]))
      setup = gateway_setup(upstream)
      fallback_upstream = start_upstream(FakeUpstream.json_response(%{}))
      fallback = gateway_upstream(setup.pool, fallback_upstream, "upstream-token-pool-fallback", compact?: false)
      prime_routing_quota!(fallback.identity)
      use_routing_strategy!(setup.pool, "bridge_ring", 2)
      put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      request_id = seed_with_assignment_order([setup.assignment.id, fallback.assignment.id])
      finch = start_gateway_finch!(upstream, size: 1, count: 1)
      url = FakeUpstream.url(upstream)
      options = [finch: [name: finch], retry: false, receive_timeout: @detection_timeout_ms]

      # Hold the only connection through response headers and keep it checked out through the gateway's deadline.
      {:ok, occupant} = Req.get(url, [into: :self] ++ options)
      assert_receive {:fake_upstream_timeout_barrier, :after_sse_headers, handler, ^release_ref}, @detection_timeout_ms
      on_exit(fn -> send(handler, {:fake_upstream_release_timeout, release_ref}) end)

      try do
        payload = %{"model" => setup.model.exposed_model_id, "input" => native_text_input("pool checkout fixture"), "stream" => unquote(stream?)}
        {conn, logs} = with_log(fn -> conn |> put_req_header("x-request-id", request_id) |> auth(setup) |> post("/backend-api/codex/responses", payload) end)
        assert_local_pool_failure!(conn, logs, setup, unquote(transport), "pool_checkout_timeout", "pool checkout fixture")
        assert FakeUpstream.count(upstream) == 1
        assert FakeUpstream.count(fallback_upstream) == 0
        refute Repo.exists?(from(c in RoutingCircuitState, where: c.pool_id == ^setup.pool.id))
      after
        send(handler, {:fake_upstream_release_timeout, release_ref})
      end

      assert Enum.to_list(occupant.body) == []
      assert {:ok, %Req.Response{status: 204}} = Req.get(url, options)
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  test "a pool timeout after an earlier candidate received the request keeps its usage unknown", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.strict_sequence([{:raw_body, 204, "", []}, FakeUpstream.generic_5xx(500)]))
    fallback_upstream = start_upstream(FakeUpstream.json_response(%{}))
    setup = gateway_setup(upstream)
    fallback = gateway_upstream(setup.pool, fallback_upstream, "upstream-token-pool-fallback", compact?: false)
    prime_routing_quota!(fallback.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)
    put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
    request_id = seed_with_assignment_order([setup.assignment.id, fallback.assignment.id])
    finch = start_gateway_finch!(fallback_upstream)
    manager = FinchPoolManager.manager_name(finch)

    # Open the first origin's pool so that only the fallback needs the suspended manager.
    assert {:ok, %Req.Response{status: 204}} = Req.get(FakeUpstream.url(upstream), finch: [name: finch], retry: false)
    :ok = :sys.suspend(manager)

    try do
      payload = %{"model" => setup.model.exposed_model_id, "input" => native_text_input("pool failover fixture")}
      {conn, _logs} = with_log(fn -> conn |> put_req_header("x-request-id", request_id) |> auth(setup) |> post("/backend-api/codex/responses", payload) end)
      assert json_response(conn, 502)
    after
      :ok = :sys.resume(manager)
    end

    assert :ok = FakeUpstream.verify!(upstream)
    assert FakeUpstream.count(fallback_upstream) == 0
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    attempts = Repo.all(from(a in Attempt, where: a.request_id == ^request.id, order_by: a.attempt_number))
    assert Enum.map(attempts, & &1.pool_upstream_assignment_id) == [setup.assignment.id, fallback.assignment.id]
    assert_transport_failure_metadata!(List.last(attempts), %{"phase" => "request", "reason" => "pool_not_available"})
    assert request.usage_status == "usage_unknown"
    assert day_usage(setup).provisional_total_tokens > 0
  end

  test "POST /backend-api/codex/responses keeps pre-header receive timeout as network error" do
    release_ref = make_ref()

    upstream =
      start_upstream(FakeUpstream.timeout_before_headers(notify: self(), release_ref: release_ref))

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    capture_log(fn ->
      assert {:error, %{code: "upstream_request_failed"}} =
               execute_gateway(
                 auth,
                 "/backend-api/codex/responses",
                 %{
                   "model" => setup.model.exposed_model_id,
                   "input" => native_text_input("pre-header timeout fixture")
                 },
                 %{
                   request_id: "pre-header-receive-timeout",
                   upstream_endpoint: "/backend-api/codex/responses",
                   receive_timeout: 100
                 }
               )
    end)

    assert_receive {:fake_upstream_timeout_barrier, :before_headers, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_json"
    assert request.last_error_code == "upstream_network_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_network_error"
    assert attempt.response_metadata["error_code"] == "upstream_network_error"
    assert_safe_transport_failure_metadata!(attempt, ["pre-header timeout fixture"])

    assert [%BridgeDemotion{reason_code: "upstream_network_error", status: "active"}] =
             Repo.all(
               from(d in BridgeDemotion,
                 where:
                   d.pool_id == ^setup.pool.id and
                     d.pool_upstream_assignment_id == ^setup.assignment.id
               )
             )

    assert [
             %RoutingCircuitState{
               reason_code: "upstream_network_error",
               status: "closed",
               failure_count: 1
             }
           ] =
             Repo.all(
               from(c in RoutingCircuitState,
                 where:
                   c.pool_id == ^setup.pool.id and
                     c.pool_upstream_assignment_id == ^setup.assignment.id and
                     c.route_class == "proxy_http"
               )
             )
  end

  test "POST /backend-api/codex/responses keeps silent pre-first-event SSE stalls metadata-only" do
    release_ref = make_ref()

    upstream =
      start_upstream(FakeUpstream.timeout_after_sse_headers(notify: self(), release_ref: release_ref))

    fallback_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_silent_fallback_should_not_run",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-silent-fallback", compact?: false)

    setup =
      setup
      |> Map.put(:fallback_assignment, fallback.assignment)
      |> Map.put(:fallback_identity, fallback.identity)
      |> Map.put(
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("silent after headers stall fixture"),
                 "stream" => true
               },
               %{
                 request_id: "silent-after-headers-stall",
                 upstream_endpoint: "/backend-api/codex/responses",
                 receive_timeout: 100
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert stream_conn.status == 200
    assert get_resp_header(stream_conn, "content-type") == ["text/event-stream; charset=utf-8"]

    assert {:ok, stream_conn} = stream.(stream_conn)

    refute stream_conn.resp_body =~ "response.created"
    refute stream_conn.resp_body =~ "response.failed"
    refute stream_conn.resp_body =~ "[DONE]"
    refute stream_conn.resp_body =~ "resp_silent_fallback_should_not_run"

    assert_receive {:fake_upstream_timeout_barrier, :after_sse_headers, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert FakeUpstream.count(upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_pre_first_stream_idle_timeout!(setup)
  end

  test "POST /backend-api/codex/responses keeps partial pre-first-event SSE stalls metadata-only" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.timeout_mid_stream(
          ~s(event: response.created\ndata: {"type":"response.created","response":{"id":"resp_raw_partial_stall"}),
          notify: self(),
          release_ref: release_ref
        )
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_partial_fallback_should_not_run",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-partial-fallback", compact?: false)

    setup =
      setup
      |> Map.put(:fallback_assignment, fallback.assignment)
      |> Map.put(:fallback_identity, fallback.identity)
      |> Map.put(
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("partial frame stall fixture"),
                 "stream" => true
               },
               %{
                 request_id: "partial-frame-stall",
                 upstream_endpoint: "/backend-api/codex/responses",
                 receive_timeout: 100
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert stream_conn.status == 200
    assert get_resp_header(stream_conn, "content-type") == ["text/event-stream; charset=utf-8"]

    assert {:ok, stream_conn} = stream.(stream_conn)

    refute stream_conn.resp_body =~ "response.created"
    refute stream_conn.resp_body =~ "response.failed"
    refute stream_conn.resp_body =~ "[DONE]"
    refute stream_conn.resp_body =~ "resp_raw_partial_stall"
    refute stream_conn.resp_body =~ "resp_partial_fallback_should_not_run"

    assert_receive {:fake_upstream_timeout_barrier, :mid_stream, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert FakeUpstream.count(upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_pre_first_stream_idle_timeout!(setup)
  end

  test "direct compact projection applies even when the transport is retargeted" do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_openai_compat",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{raw_body: body}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses/compact",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("hello"),
                 "max_output_tokens" => 128,
                 "temperature" => 0.2,
                 "top_p" => 0.9
               },
               %{
                 request_id: "non-target-field-preservation",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    assert %{"id" => "resp_openai_compat"} = CodexPooler.JSON.decode!(body)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    refute Map.has_key?(captured.json, "max_output_tokens")
    refute Map.has_key?(captured.json, "temperature")
    refute Map.has_key?(captured.json, "top_p")
  end

  test "gateway service receives typed request options from the boundary" do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_request_options_boundary",
          "object" => "response",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    payload = %{
      "model" => setup.model.exposed_model_id,
      "input" => native_text_input("hello"),
      "stream" => false
    }

    boundary_opts = %{
      request_id: Ecto.UUID.generate(),
      upstream_endpoint: "/backend-api/codex/responses"
    }

    typed_opts =
      boundary_opts
      |> Map.put(:request_id, Ecto.UUID.generate())
      |> RequestOptions.build("/backend-api/codex/responses/compact", payload)

    boundary_request_options =
      RequestOptions.from_conn_metadata(
        boundary_opts,
        "/backend-api/codex/responses/compact",
        payload
      )

    assert {:ok, %{raw_body: typed_body}} =
             RuntimeGateway.execute(
               auth,
               "/backend-api/codex/responses/compact",
               payload,
               typed_opts
             )

    assert {:ok, %{raw_body: boundary_body}} =
             RuntimeGateway.execute(
               auth,
               "/backend-api/codex/responses/compact",
               payload,
               boundary_request_options
             )

    assert %{"id" => "resp_request_options_boundary"} = CodexPooler.JSON.decode!(typed_body)
    assert %{"id" => "resp_request_options_boundary"} = CodexPooler.JSON.decode!(boundary_body)

    assert Enum.map(FakeUpstream.requests(upstream), & &1.path) == [
             "/backend-api/codex/responses",
             "/backend-api/codex/responses"
           ]

    request_rows =
      Request
      |> where([request], request.pool_id == ^setup.pool.id)
      |> order_by([request], asc: request.admitted_at)
      |> Repo.all()

    assert Enum.map(request_rows, & &1.transport) == ["http_compact_json", "http_compact_json"]

    assert Enum.map(request_rows, & &1.endpoint) == [
             "/backend-api/codex/responses/compact",
             "/backend-api/codex/responses/compact"
           ]
  end

  test "POST /backend-api/codex/responses preserves input_image payloads on the HTTP path", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_http_image",
          "object" => "response",
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_input_modalities" => ["text", "image"],
          "supports_image_detail_original" => true
        }
      )

    input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [
          %{"type" => "input_text", "text" => "describe this image"},
          %{
            "type" => "input_image",
            "image_url" => "https://example.com/test-image.png",
            "detail" => "high"
          }
        ]
      }
    ]

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => input
      })

    assert %{"id" => "resp_http_image"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["input"] == input
  end

  test "POST /backend-api/codex/responses preserves input_image.file_id", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_file_id"}))
    setup = gateway_setup(upstream, model_metadata: %{"input_modalities" => ["text", "image"]})
    file_id = "file_backend_upload_reference"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "describe this image"},
              %{"type" => "input_image", "file_id" => file_id}
            ]
          }
        ]
      })

    assert %{"id" => "resp_file_id"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"

    assert [
             %{
               "content" => [
                 %{"type" => "input_text"},
                 %{"type" => "input_image", "file_id" => ^file_id}
               ]
             }
           ] = captured.json["input"]
  end

  test "POST /backend-api/codex/responses rejects sediment input_image URLs before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    sentinel_url = "sediment://image-reference-do-not-log"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "describe this image"},
              %{"type" => "input_image", "image_url" => sentinel_url}
            ]
          }
        ]
      })

    assert %{
             "error" => %{
               "code" => "unsupported_input_image_format",
               "type" => "invalid_request_error",
               "param" => "input",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~
             "Responses input_image values must use https image URLs or supported image data URLs"

    refute conn.resp_body =~ sentinel_url
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "unsupported_input_image_format"
    assert request.request_metadata["gateway_denial"]["param"] == "input"
    refute inspect(request.request_metadata) =~ sentinel_url
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects plain HTTP input_image URLs before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    sentinel_url = "http://example.com/image-reference-do-not-log.png"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "describe this image"},
              %{"type" => "input_image", "image_url" => sentinel_url}
            ]
          }
        ]
      })

    assert %{
             "error" => %{
               "code" => "unsupported_input_image_format",
               "type" => "invalid_request_error",
               "param" => "input",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~
             "Responses input_image values must use https image URLs or supported image data URLs"

    refute conn.resp_body =~ sentinel_url
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "unsupported_input_image_format"
    assert request.request_metadata["gateway_denial"]["param"] == "input"
    refute inspect(request.request_metadata) =~ sentinel_url
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses preserves inline data URL input_image payloads for image-capable models",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_http_image_data_url",
          "object" => "response",
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_input_modalities" => ["text", "image"],
          "supports_image_detail_original" => true
        }
      )

    inline_image_bytes = "inline image fixture"
    inline_image_url = "data:image/png;base64," <> Base.encode64(inline_image_bytes)

    input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [
          %{"type" => "input_text", "text" => "describe this image"},
          %{
            "type" => "input_image",
            "image_url" => inline_image_url,
            "detail" => "high"
          }
        ]
      }
    ]

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => input
      })

    assert %{"id" => "resp_http_image_data_url"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["input"] == input

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    metadata = inspect(request.request_metadata)
    refute metadata =~ inline_image_url
    refute metadata =~ inline_image_bytes
    refute metadata =~ Base.encode64(inline_image_bytes)
  end

  test "POST /backend-api/codex/responses rejects input_image for text-only models before dispatch",
       %{
         conn: conn
       } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "supported_input_modalities" => ["text"],
          "supports_image_detail_original" => false
        }
      )

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "describe this image"},
              %{"type" => "input_image", "image_url" => "data:image/png;base64,AA=="}
            ]
          }
        ]
      })

    assert %{"error" => %{"code" => "unsupported_model_capability"}} = json_response(conn, 400)
    assert FakeUpstream.requests(upstream) == []
  end

  test "POST /backend-api/codex/responses rejects strict schemas missing additionalProperties before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    sentinel = "STRICT_SCHEMA_SENTINEL_DO_NOT_LOG"

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "description" => sentinel,
          "properties" => %{
            "answer" => %{"type" => "string", "description" => sentinel}
          },
          "required" => ["answer"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "type" => "invalid_request_error",
               "param" => "text.format.schema",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "additionalProperties"
    refute conn.resp_body =~ sentinel
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "invalid_json_schema"
    assert request.request_metadata["gateway_denial"]["param"] == "text.format.schema"
    refute inspect(request.request_metadata) =~ sentinel
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects top-level strict schemas without type before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    sentinel = "STRICT_SCHEMA_TYPE_SENTINEL_DO_NOT_LOG"

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "description" => sentinel,
          "additionalProperties" => false,
          "properties" => %{
            "answer" => %{"type" => "string", "description" => sentinel}
          },
          "required" => ["answer"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "type" => "invalid_request_error",
               "param" => "text.format.schema.type",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "type must be a string or a non-empty array of strings"
    refute conn.resp_body =~ sentinel
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "invalid_json_schema"
    assert request.request_metadata["gateway_denial"]["param"] == "text.format.schema.type"
    refute inspect(request.request_metadata) =~ sentinel
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects nested strict property schemas without type",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "answer" => %{"description" => "nested type missing"}
          },
          "required" => ["answer"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "type" => "invalid_request_error",
               "param" => "text.format.schema.properties.answer.type",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "type must be a string or a non-empty array of strings"
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "invalid_json_schema"

    assert request.request_metadata["gateway_denial"]["param"] ==
             "text.format.schema.properties.answer.type"

    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects strict schemas when required omits a property",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "answer" => %{"type" => "string"},
            "confidence" => %{"type" => "number"}
          },
          "required" => ["answer"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "param" => "text.format.schema.required",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "missing confidence"
    assert FakeUpstream.requests(upstream) == []
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.last_error_code == "invalid_json_schema"
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects strict schemas when required includes an unknown property",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "answer" => %{"type" => "string"}
          },
          "required" => ["answer", "confidence"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "param" => "text.format.schema.required",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "extra confidence"
    assert FakeUpstream.requests(upstream) == []
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "invalid_json_schema"
    assert request.request_metadata["gateway_denial"]["param"] == "text.format.schema.required"
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects strict schemas with invalid nested $defs",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "step" => %{"$ref" => "#/$defs/step"}
          },
          "required" => ["step"],
          "$defs" => %{
            "step" => %{
              "type" => "object",
              "properties" => %{
                "summary" => %{"type" => "string"}
              },
              "required" => ["summary"]
            }
          }
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "param" => "text.format.schema.properties.step",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "additionalProperties"
    assert FakeUpstream.requests(upstream) == []
  end

  test "POST /backend-api/codex/responses rejects strict schemas with invalid nested items",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(%{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{
            "steps" => %{
              "type" => "array",
              "items" => %{
                "type" => "object",
                "additionalProperties" => false,
                "properties" => %{
                  "title" => %{"type" => "string"},
                  "notes" => %{"type" => "string"}
                },
                "required" => ["title"]
              }
            }
          },
          "required" => ["steps"]
        })
      )

    assert %{
             "error" => %{
               "code" => "invalid_json_schema",
               "param" => "text.format.schema.properties.steps.items.required",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "missing notes"
    assert FakeUpstream.requests(upstream) == []
  end

  test "POST /backend-api/codex/responses rejects invalid strict nested function tools before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_unexpected"}))
    setup = gateway_setup(upstream)
    sentinel = "STRICT_FUNCTION_SENTINEL_DO_NOT_LOG"

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic input"),
          "tools" => [
            %{
              "type" => "function",
              "function" => %{
                "name" => "lookup_fixture",
                "description" => sentinel,
                "strict" => true,
                "parameters" => %{
                  "type" => "object",
                  "additionalProperties" => false,
                  "description" => sentinel,
                  "properties" => %{
                    "ok" => %{"type" => "boolean", "description" => sentinel}
                  },
                  "required" => []
                }
              }
            }
          ]
        }
      )

    assert %{
             "error" => %{
               "code" => "invalid_function_parameters",
               "type" => "invalid_request_error",
               "param" => "tools.0.function.parameters.required",
               "message" => message
             }
           } = json_response(conn, 400)

    assert message =~ "missing ok"
    refute conn.resp_body =~ sentinel
    assert FakeUpstream.requests(upstream) == []

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "invalid_function_parameters"

    assert request.request_metadata["gateway_denial"]["param"] ==
             "tools.0.function.parameters.required"

    refute inspect(request.request_metadata) =~ sentinel
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0
  end

  test "POST /backend-api/codex/responses lets non-strict json_schema payloads pass through",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_non_strict"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/backend-api/codex/responses",
        strict_text_format_payload(
          %{
            "type" => "object",
            "properties" => %{
              "answer" => %{"type" => "string"}
            }
          },
          false
        )
      )

    assert %{"id" => "resp_non_strict"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["text"]["format"]["strict"] == false
  end

  test "POST /backend-api/codex/responses lets valid strict json_schema payloads pass through",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_strict_valid"}))
    setup = gateway_setup(upstream)

    schema = %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "answer" => %{"type" => "string"},
        "steps" => %{
          "type" => "array",
          "items" => %{
            "type" => "object",
            "additionalProperties" => false,
            "properties" => %{
              "title" => %{"type" => "string"}
            },
            "required" => ["title"]
          }
        }
      },
      "required" => ["answer", "steps"]
    }

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", strict_text_format_payload(schema))

    assert %{"id" => "resp_strict_valid"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["text"]["format"]["schema"] == schema
  end

  @tag :issue_78
  test "native backend Responses aliases preserve strict array roots unchanged", %{conn: conn} do
    schema = %{
      "type" => "array",
      "items" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{"value" => %{"type" => "string"}},
        "required" => ["value"]
      }
    }

    Enum.each(
      ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"],
      fn path ->
        upstream =
          start_upstream(
            FakeUpstream.json_response(%{
              "id" => "resp_native_array_root",
              "status" => "completed",
              "output" => []
            })
          )

        setup = gateway_setup(upstream)

        response =
          conn
          |> recycle()
          |> auth(setup)
          |> post(path, strict_text_format_payload(schema))

        assert %{"id" => "resp_native_array_root", "status" => "completed"} =
                 json_response(response, 200)

        assert [captured] = FakeUpstream.requests(upstream)
        assert captured.path == "/backend-api/codex/responses"

        assert captured.json["text"]["format"]["schema"] == schema
      end
    )
  end

  @tag :issue_78
  test "native backend Responses aliases preserve strict local root refs unchanged", %{conn: conn} do
    schema = %{
      "$ref" => "#/$defs/root",
      "$defs" => %{
        "root" => %{
          "type" => "object",
          "additionalProperties" => false,
          "properties" => %{"value" => %{"type" => "string"}},
          "required" => ["value"]
        }
      }
    }

    Enum.each(
      ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"],
      fn path ->
        upstream =
          start_upstream(
            FakeUpstream.json_response(%{
              "id" => "resp_native_local_root_ref",
              "status" => "completed",
              "output" => []
            })
          )

        setup = gateway_setup(upstream)

        response =
          conn
          |> recycle()
          |> auth(setup)
          |> post(path, strict_text_format_payload(schema))

        assert %{"id" => "resp_native_local_root_ref", "status" => "completed"} =
                 json_response(response, 200)

        assert [captured] = FakeUpstream.requests(upstream)
        assert captured.path == "/backend-api/codex/responses"

        assert captured.json["text"]["format"]["schema"] == schema

        assert FakeUpstream.count(upstream) == 1
      end
    )
  end

  @tag :routes_input_file_to_owner_assignment
  test "POST /backend-api/codex/responses routes input_file requests to the finalized owner assignment",
       %{
         conn: conn
       } do
    unique = System.unique_integer([:positive])

    owner_file_upstream =
      start_upstream(
        FakeUpstream.file_protocol_success(
          file_id: "file_owner_route_#{unique}",
          file_name: "owner-route.txt",
          mime_type: "text/plain"
        )
      )

    setup = gateway_setup(owner_file_upstream)
    owner_file_id = create_and_finalize_backend_file!(setup, "owner-route.txt", 14)

    owner_response_upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_owner_route",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    other_response_upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_other_route",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    setup = swap_upstream_base_url!(setup, owner_response_upstream)

    other =
      active_upstream_assignment_fixture(setup.pool, %{
        chatgpt_account_id: "acct_other_route",
        metadata: %{"base_url" => FakeUpstream.url(other_response_upstream)},
        access_token: "other-route-token"
      })

    prime_routing_quota!(other.identity)

    model =
      put_model_source_assignments!(setup.model, [setup.assignment, other.assignment])

    setup = Map.merge(setup, %{model: model})
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    {:ok, session} = Gateway.start_codex_session(auth, %{session_header: "file-owner-session"})

    session
    |> Ecto.Changeset.change(%{pool_upstream_assignment_id: setup.assignment.id})
    |> Repo.update!()

    assert :ok =
             Gateway.register_codex_session_continuity(
               session,
               %{},
               %{"id" => "resp_owner_previous"}
             )

    assert {:error, :invalid_session_continuity} =
             Gateway.register_codex_session_continuity(nil, %{}, %{"id" => "resp_ignored"})

    owner_response_before = FakeUpstream.count(owner_response_upstream)
    other_response_before = FakeUpstream.count(other_response_upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "instructions" => "read the referenced file",
        "previous_response_id" => "resp_owner_previous",
        "store" => false,
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [
              %{"type" => "input_text", "text" => "hello"},
              %{"type" => "input_file", "file_id" => owner_file_id}
            ]
          }
        ]
      })

    assert %{"id" => "resp_owner_route"} = json_response(conn, 200)

    assert owner_response_before + 1 == FakeUpstream.count(owner_response_upstream)
    assert other_response_before == FakeUpstream.count(other_response_upstream)

    assert [captured] = FakeUpstream.requests(owner_response_upstream)
    assert captured.json["instructions"] == "read the referenced file"
    assert captured.json["store"] == false

    assert captured.json["input"]
           |> Enum.at(0)
           |> Map.fetch!("content")
           |> Enum.at(1)
           |> Map.fetch!("file_id") == owner_file_id

    refute inspect(captured.json) =~ "upload.invalid"
    refute inspect(captured.json) =~ "download.invalid"
  end

  @tag :rejects_conflicting_input_file_assignments
  test "POST /backend-api/codex/responses rejects conflicting or unavailable input_file assignment affinity",
       %{
         conn: conn
       } do
    unique = System.unique_integer([:positive])

    owner_file_upstream =
      start_upstream(
        FakeUpstream.file_protocol_success(
          file_id: "file_conflict_owner_#{unique}",
          file_name: "conflict-owner.txt",
          mime_type: "text/plain"
        )
      )

    setup = gateway_setup(owner_file_upstream)
    owner_file_id = create_and_finalize_backend_file!(setup, "conflict-owner.txt", 13)

    other_file_upstream =
      start_upstream(
        FakeUpstream.file_protocol_success(
          file_id: "file_conflict_other_#{unique}",
          file_name: "conflict-other.txt",
          mime_type: "text/plain"
        )
      )

    other =
      active_upstream_assignment_fixture(setup.pool, %{
        chatgpt_account_id: "acct_conflict_other",
        metadata: %{"base_url" => FakeUpstream.url(other_file_upstream)},
        access_token: "conflict-other-token"
      })

    prime_routing_quota!(other.identity)

    setup.assignment
    |> Ecto.Changeset.change(%{eligibility_status: "ineligible"})
    |> Repo.update!()

    other_file_id = create_and_finalize_backend_file!(setup, "conflict-other.txt", 12)

    setup.assignment
    |> Ecto.Changeset.change(%{eligibility_status: "eligible"})
    |> Repo.update!()

    model =
      setup.model
      |> Ecto.Changeset.change(%{
        source_assignment_count: 2,
        metadata: %{"source_assignment_ids" => [setup.assignment.id, other.assignment.id]}
      })
      |> Repo.update!()

    setup = Map.merge(setup, %{model: model})
    owner_dispatch_count = FakeUpstream.count(owner_file_upstream)
    other_dispatch_count = FakeUpstream.count(other_file_upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{"type" => "input_file", "file_id" => owner_file_id},
          %{"type" => "input_file", "file_id" => other_file_id}
        ]
      })

    assert_file_assignment_conflict_without_recovery!(conn)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    {:ok, conflict_session} =
      Gateway.start_codex_session(auth, %{session_header: "file-conflict-session"})

    conflict_session
    |> Ecto.Changeset.change(%{pool_upstream_assignment_id: other.assignment.id})
    |> Repo.update!()

    assert :ok =
             Gateway.register_codex_session_continuity(
               conflict_session,
               %{},
               %{"id" => "resp_other_previous"}
             )

    conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "previous_response_id" => "resp_other_previous",
        "input" => [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_file", "file_id" => owner_file_id}]
          }
        ]
      })

    assert_file_assignment_conflict_without_recovery!(conn)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    pending_file_id =
      response_affinity_file_fixture(setup, setup.assignment, setup.identity,
        file_id: "file_pending_route_#{unique}",
        filename: "pending-route.txt",
        byte_size: 11,
        status: "pending_upload",
        finalize_status: "pending"
      ).file_id

    pending_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => pending_file_id}]
      })

    assert %{"error" => %{"code" => "file_not_ready"}} = json_response(pending_conn, 409)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    failed_file_id =
      response_affinity_file_fixture(setup, setup.assignment, setup.identity,
        file_id: "file_failed_route_#{unique}",
        filename: "failed-route.txt",
        byte_size: 10,
        status: "abandoned",
        finalize_status: "failed"
      ).file_id

    failed_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => failed_file_id}]
      })

    assert %{"error" => %{"code" => "file_not_ready"}} = json_response(failed_conn, 409)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    expired_file_id =
      response_affinity_file_fixture(setup, setup.assignment, setup.identity,
        file_id: "file_expired_route_#{unique}",
        filename: "expired-route.txt",
        byte_size: 9,
        status: "expired",
        finalize_status: "succeeded",
        expires_at: DateTime.add(DateTime.utc_now() |> DateTime.truncate(:microsecond), -60, :second)
      ).file_id

    expired_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => expired_file_id}]
      })

    assert %{"error" => %{"code" => "file_not_found"}} = json_response(expired_conn, 404)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    retry_timeout_file_id =
      response_affinity_file_fixture(setup, setup.assignment, setup.identity,
        file_id: "file_retry_timeout_route_#{unique}",
        filename: "retry-timeout-route.txt",
        byte_size: 8,
        status: "pending_upload",
        finalize_status: "pending"
      ).file_id

    retry_timeout_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => retry_timeout_file_id}]
      })

    assert %{"error" => %{"code" => "file_not_ready"}} = json_response(retry_timeout_conn, 409)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    missing_conn =
      build_conn()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => "file_missing_route"}]
      })

    assert %{"error" => %{"code" => "file_not_found"}} = json_response(missing_conn, 404)
    assert FakeUpstream.count(owner_file_upstream) == owner_dispatch_count
    assert FakeUpstream.count(other_file_upstream) == other_dispatch_count

    assert {:ok, %{^owner_file_id => owner_assignment_id}} =
             Files.assignment_affinities(setup, [owner_file_id])

    assert owner_assignment_id == setup.assignment.id

    refute inspect(Repo.all(Request)) =~ "upload.invalid"
    refute inspect(Repo.all(Request)) =~ "download.invalid"
    refute inspect(Repo.all(Request)) =~ "conflict-other-token"
  end

  test "POST /backend-api/codex/responses fails closed for pinned reauth continuation anchors",
       %{conn: _conn} do
    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_pinned_reauth_should_not_dispatch",
          "object" => "response"
        })
      )

    fresh_start_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_pinned_reauth_fresh_start",
          "object" => "response",
          "usage" => %{
            "input_tokens" => 5,
            "output_tokens" => 2,
            "total_tokens" => 7
          }
        })
      )

    setup = gateway_setup(pinned_upstream)

    fresh_start =
      gateway_upstream(
        setup.pool,
        fresh_start_upstream,
        "upstream-token-pinned-reauth-fresh-start",
        compact?: false
      )

    prime_routing_quota!(fresh_start.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fresh_start.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    visible_input = [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [
          %{
            "type" => "input_text",
            "text" => "visible pinned reauth context must not persist"
          }
        ]
      },
      %{
        "type" => "future_tool_call_output",
        "call_id" => "call_pinned_reauth",
        "output" => "visible tool result must not persist"
      }
    ]

    mark_pinned_assignment_reauth_required!(setup)

    previous_response_id = "resp_pinned_reauth_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, setup.assignment, previous_response_id)

    anchored_cases = [
      {"body previous_response_id", [],
       %{
         "previous_response_id" => previous_response_id,
         "input" => visible_input
       }},
      {"header previous response", [{"x-codex-previous-response-id", previous_response_id}], %{"input" => visible_input}},
      {"tool result continuation", [],
       %{
         "previous_response_id" => previous_response_id,
         "input" => [
           %{
             "type" => "future_tool_call_output",
             "call_id" => "future_call_pinned_reauth",
             "result" => %{
               "type" => "text",
               "text" => "visible future tool result must not persist"
             }
           }
         ]
       }}
    ]

    for {{label, headers, payload}, index} <- Enum.with_index(anchored_cases) do
      conn = post_backend_response(setup, headers, payload)

      assert_pinned_reauth_recovery_response!(conn)

      error_text = inspect(json_response(conn, 503))
      refute error_text =~ previous_response_id, label
      refute error_text =~ "visible pinned reauth context must not persist", label
      refute error_text =~ "call_pinned_reauth", label
      refute error_text =~ "visible tool result must not persist", label
      refute error_text =~ setup.authorization, label
      refute error_text =~ setup.raw_key, label
      refute error_text =~ "Bearer ", label

      assert FakeUpstream.count(pinned_upstream) == 0, label
      assert FakeUpstream.count(fresh_start_upstream) == 0, label
      assert Repo.aggregate(Attempt, :count) == 0, label

      denied_requests =
        Repo.all(
          from(r in Request,
            where: r.pool_id == ^setup.pool.id,
            order_by: [asc: r.admitted_at, asc: r.id]
          )
        )

      assert length(denied_requests) == index + 1, label
      denied_request = List.last(denied_requests)
      assert denied_request.status == "rejected", label
      assert denied_request.last_error_code == "pinned_continuation_reauth_required", label

      assert denied_request.request_metadata["continuity_denial"]["denial_family"] ==
               "pinned_continuation_reauth"

      denied_metadata_text =
        inspect({
          Enum.map(denied_requests, & &1.request_metadata),
          RequestLogs.list(setup.pool)
        })

      refute denied_metadata_text =~ previous_response_id, label
      refute denied_metadata_text =~ "visible pinned reauth context must not persist", label
      refute denied_metadata_text =~ "call_pinned_reauth", label
      refute denied_metadata_text =~ "visible tool result must not persist", label
      refute denied_metadata_text =~ "future_call_pinned_reauth", label
      refute denied_metadata_text =~ "visible future tool result must not persist", label
      refute denied_metadata_text =~ setup.authorization, label
      refute denied_metadata_text =~ setup.raw_key, label
      refute denied_metadata_text =~ "upstream-token", label
    end

    fresh_conn =
      post_backend_response(setup, [], %{
        "input" => visible_input
      })

    assert %{"id" => "resp_pinned_reauth_fresh_start"} = json_response(fresh_conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 0
    assert FakeUpstream.count(fresh_start_upstream) == 1

    fresh_request =
      Repo.one!(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id and r.status == "succeeded",
          order_by: [desc: r.admitted_at],
          limit: 1
        )
      )

    assert [fresh_attempt] =
             Repo.all(from(a in Attempt, where: a.request_id == ^fresh_request.id))

    assert fresh_request.status == "succeeded"
    assert fresh_attempt.status == "succeeded"
    assert fresh_attempt.pool_upstream_assignment_id == fresh_start.assignment.id

    assert [captured] = FakeUpstream.requests(fresh_start_upstream)
    assert captured.json["input"] == visible_input
    refute Map.has_key?(captured.json, "previous_response_id")

    metadata_text =
      inspect({fresh_request.request_metadata, fresh_attempt.response_metadata, RequestLogs.list(setup.pool)})

    refute metadata_text =~ previous_response_id
    refute metadata_text =~ "visible pinned reauth context must not persist"
    refute metadata_text =~ "visible tool result must not persist"
    refute metadata_text =~ "call_pinned_reauth"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "upstream-token"
  end

  test "POST /backend-api/codex/responses settles auto pricing from upstream response tier", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.reject_json_field(
          "service_tier",
          %{
            "id" => "resp_backend_flex",
            "object" => "response",
            "service_tier" => "flex",
            "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
          },
          %{"error" => %{"code" => "unsupported_service_tier"}}
        )
      )

    setup = gateway_setup(upstream)

    flex_pricing =
      pricing_snapshot!(setup.model, %{
        config: pricing_config(%{"service_tier" => "flex"}),
        input_token_micros: Decimal.new(25),
        output_token_micros: Decimal.new(50)
      })

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hello"),
        "service_tier" => "auto"
      })

    assert %{"id" => "resp_backend_flex"} = json_response(conn, 200)
    assert [%{json: upstream_payload}] = FakeUpstream.requests(upstream)
    refute Map.has_key?(upstream_payload, "service_tier")

    assert %Request{} =
             request =
             Repo.one!(
               from(request in Request,
                 where:
                   request.pool_id == ^setup.pool.id and
                     request.endpoint == "/backend-api/codex/responses",
                 order_by: [desc: request.admitted_at],
                 limit: 1
               )
             )

    assert request.request_metadata["pricing"]["status"] == "priced"
    assert request.request_metadata["pricing"]["requested_service_tier"] == "auto"
    assert request.request_metadata["pricing"]["actual_service_tier"] == "flex"
    assert request.request_metadata["pricing"]["service_tier"] == "flex"

    metadata_text = inspect(request.request_metadata)
    refute metadata_text =~ "hello"
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "upstream-token"

    settlement =
      Repo.get_by!(LedgerEntry,
        request_id: request.id,
        entry_kind: "settlement",
        amount_status: "recorded"
      )

    assert settlement.pricing_snapshot_id == flex_pricing.id
    assert Decimal.equal?(settlement.settled_cost_micros, Decimal.new(100))
  end

  test "POST /backend-api/codex/responses records per-request RouteState snapshot inputs" do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_route_state_snapshot_first",
          "object" => "response",
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
        })
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_route_state_snapshot_second",
          "object" => "response",
          "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
        })
      )

    setup = gateway_setup(first_upstream)

    alternate =
      gateway_upstream(
        setup.pool,
        second_upstream,
        "upstream-token-route-state-snapshot",
        compact?: false
      )

    prime_routing_quota!(alternate.identity)

    setup = %{
      setup
      | model: put_model_source_assignments!(setup.model, [setup.assignment, alternate.assignment])
    }

    use_routing_strategy!(setup.pool, "bridge_ring", 1)

    first_conn =
      post_backend_response(setup, [], %{
        "input" => native_text_input("route state snapshot first request")
      })

    assert %{"id" => first_id} = json_response(first_conn, 200)
    assert first_id in ["resp_route_state_snapshot_first", "resp_route_state_snapshot_second"]

    [first_request] =
      Repo.all(
        from(request in Request,
          where: request.pool_id == ^setup.pool.id,
          order_by: [asc: request.admitted_at, asc: request.id]
        )
      )

    assert first_request.request_metadata["routing"]["strategy"] == "bridge_ring"
    assert first_request.request_metadata["routing"]["bridge_ring_size"] == 1

    assert %{
             "pool_id" => pool_id,
             "api_key_id" => api_key_id,
             "effective_model" => effective_model,
             "route_class" => "proxy_http",
             "request_class" => "http_json",
             "estimated_input_tokens" => input_tokens,
             "estimated_output_tokens" => output_tokens,
             "estimated_total_tokens" => total_tokens,
             "quota_window_dimension_keys" => quota_window_dimension_keys
           } = first_request.request_metadata["reservation_snapshot_inputs"]

    assert pool_id == setup.pool.id
    assert api_key_id == setup.api_key.id
    assert effective_model == setup.model.exposed_model_id
    assert total_tokens == input_tokens + output_tokens

    assert Enum.map(quota_window_dimension_keys, & &1["policy_field"]) == [
             "max_requests_per_minute",
             "max_tokens_per_day",
             "max_tokens_per_week"
           ]

    use_routing_strategy!(setup.pool, "deterministic_rotation", 2)

    second_conn =
      post_backend_response(setup, [], %{
        "input" => native_text_input("route state snapshot second request")
      })

    assert %{"id" => second_id} = json_response(second_conn, 200)
    assert second_id in ["resp_route_state_snapshot_first", "resp_route_state_snapshot_second"]

    [first_request, second_request] =
      Repo.all(
        from(request in Request,
          where: request.pool_id == ^setup.pool.id,
          order_by: [asc: request.admitted_at, asc: request.id]
        )
      )

    assert first_request.request_metadata["routing"]["strategy"] == "bridge_ring"
    assert first_request.request_metadata["routing"]["bridge_ring_size"] == 1
    assert second_request.request_metadata["routing"]["strategy"] == "deterministic_rotation"
    assert second_request.request_metadata["routing"]["bridge_ring_size"] == 2
  end

  test "POST /backend-api/codex/responses bridge_ring retries only within the default shortlist",
       %{
         conn: conn
       } do
    retryable_upstream = start_upstream(FakeUpstream.http_500_json_error())

    shortlisted_success_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_bridge_ring_shortlist_success",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    excluded_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_bridge_ring_excluded_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(retryable_upstream)

    shortlisted_success =
      gateway_upstream(setup.pool, shortlisted_success_upstream, "upstream-token-shortlisted", compact?: false)

    excluded =
      gateway_upstream(setup.pool, excluded_upstream, "upstream-token-excluded", compact?: false)

    prime_routing_quota!(shortlisted_success.identity)
    prime_routing_quota!(excluded.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          shortlisted_success.assignment,
          excluded.assignment
        ])
      )

    request_id =
      seed_with_assignment_order([
        setup.assignment.id,
        shortlisted_success.assignment.id,
        excluded.assignment.id
      ])

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("bridge ring retry metadata sentinel")
      })

    assert %{"id" => "resp_bridge_ring_shortlist_success"} = json_response(conn, 200)
    assert FakeUpstream.count(retryable_upstream) == 1
    assert FakeUpstream.count(shortlisted_success_upstream) == 1
    assert FakeUpstream.count(excluded_upstream) == 0

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert second_attempt.pool_upstream_assignment_id == shortlisted_success.assignment.id
    assert second_attempt.status == "succeeded"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_json"
    assert request.retry_count == 1

    assert_http_json_routing_metadata!(request, "bridge_ring", shortlisted_success.assignment, 2)

    assert_attempt_routing_metadata!(first_attempt, setup.assignment, setup.identity, 1)

    assert_attempt_routing_metadata!(
      second_attempt,
      shortlisted_success.assignment,
      shortlisted_success.identity,
      2
    )

    assert_safe_runtime_routing_metadata!(request, [first_attempt, second_attempt], setup)
  end

  for {family, miss_payload} <- [
        {:structured,
         %{
           "error" => %{
             "code" => "model_not_found",
             "type" => "invalid_request_error",
             "param" => "model",
             "message" => "raw-structured-model-miss-sentinel"
           }
         }},
        {:provenance_backed,
         %{
           "error" => %{
             "type" => "invalid_request_error",
             "param" => "model",
             "message" => "raw-provenance-model-miss-sentinel"
           }
         }}
      ] do
    @tag assignment_model_miss_family: family
    @tag assignment_model_http: true
    test "POST /backend-api/codex/responses fails over a #{family} assignment model miss",
         %{conn: conn} do
      miss_payload = unquote(Macro.escape(miss_payload))
      first_upstream = start_upstream(FakeUpstream.json_response(miss_payload, 404))

      second_upstream =
        start_upstream(
          FakeUpstream.json_response(%{
            "id" => "resp_assignment_model_failover_success",
            "object" => "response",
            "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
          })
        )

      setup = gateway_setup(first_upstream, exposed_model_id: "gpt-example-luna")

      second =
        gateway_upstream(setup.pool, second_upstream, "upstream-token-model-fallback", compact?: false)

      prime_routing_quota!(second.identity)
      use_routing_strategy!(setup.pool, "bridge_ring", 2)

      setup =
        Map.put(
          setup,
          :model,
          put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
        )

      request_id = seed_with_assignment_order([setup.assignment.id, second.assignment.id])

      conn =
        conn
        |> put_req_header("x-request-id", request_id)
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic assignment model failover input")
        })

      assert %{"id" => "resp_assignment_model_failover_success"} = json_response(conn, 200)
      assert FakeUpstream.count(first_upstream) == 1
      assert FakeUpstream.count(second_upstream) == 1

      assert [first_attempt, second_attempt] =
               Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

      assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
      assert first_attempt.status == "retryable_failed"
      assert first_attempt.upstream_status_code == 404
      assert first_attempt.network_error_code == "upstream_model_unavailable"
      assert first_attempt.usage_status == "usage_unknown"
      assert first_attempt.response_metadata["error_kind"] == "upstream_model_unavailable"

      assert second_attempt.pool_upstream_assignment_id == second.assignment.id
      assert second_attempt.status == "succeeded"
      assert second_attempt.usage_status == "usage_known"

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "succeeded"
      assert request.retry_count == 1

      assert %RoutingCircuitState{
               pool_upstream_assignment_id: first_assignment_id,
               model_identifier: "gpt-example-luna",
               route_class: "proxy_http",
               reason_code: "upstream_model_unavailable"
             } = Repo.one!(from(c in RoutingCircuitState))

      assert first_assignment_id == setup.assignment.id

      assert %BridgeDemotion{
               pool_upstream_assignment_id: demoted_assignment_id,
               reason_code: "upstream_model_unavailable",
               attempt_count: 1
             } = Repo.one!(from(d in BridgeDemotion))

      assert demoted_assignment_id == setup.assignment.id

      assert [%LedgerEntry{} = settlement] =
               Repo.all(
                 from(entry in LedgerEntry,
                   where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
                 )
               )

      assert settlement.attempt_id == second_attempt.id
      assert settlement.pool_upstream_assignment_id == second.assignment.id
      assert settlement.upstream_identity_id == second.identity.id
      assert settlement.usage_status == "usage_known"
      assert settlement.amount_status == "recorded"
      assert settlement.total_tokens == 7

      persisted = inspect({request, first_attempt, second_attempt, settlement})
      refute persisted =~ "raw-structured-model-miss-sentinel"
      refute persisted =~ "raw-provenance-model-miss-sentinel"
      refute persisted =~ "synthetic assignment model failover input"
      refute persisted =~ setup.authorization
      refute persisted =~ "upstream-token-model-fallback"
    end
  end

  for status <- [429, 500] do
    @tag assignment_model_http: true
    test "POST /backend-api/codex/responses fails over structured model_not_found at #{status}",
         %{conn: conn} do
      status = unquote(status)

      first_upstream =
        start_upstream(
          FakeUpstream.json_response(
            %{
              "error" => %{
                "code" => "model_not_found",
                "type" => "invalid_request_error",
                "param" => "model"
              }
            },
            status
          )
        )

      second_upstream =
        start_upstream(
          FakeUpstream.json_response(%{
            "id" => "resp_assignment_model_status_failover_success",
            "object" => "response"
          })
        )

      setup = gateway_setup(first_upstream, exposed_model_id: "gpt-example-luna")

      second =
        gateway_upstream(setup.pool, second_upstream, "upstream-token-model-status-fallback", compact?: false)

      prime_routing_quota!(second.identity)
      use_routing_strategy!(setup.pool, "bridge_ring", 2)

      setup =
        Map.put(
          setup,
          :model,
          put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
        )

      request_id = seed_with_assignment_order([setup.assignment.id, second.assignment.id])

      conn =
        conn
        |> put_req_header("x-request-id", request_id)
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic assignment status failover input")
        })

      assert %{"id" => "resp_assignment_model_status_failover_success"} =
               json_response(conn, 200)

      assert [%{json: first_payload}] = FakeUpstream.requests(first_upstream)
      assert [%{json: second_payload}] = FakeUpstream.requests(second_upstream)
      assert first_payload["model"] == second_payload["model"]

      assert [first_attempt, second_attempt] =
               Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

      assert first_attempt.status == "retryable_failed"
      assert first_attempt.upstream_status_code == status
      assert first_attempt.network_error_code == "upstream_model_unavailable"
      assert first_attempt.response_metadata["error_kind"] == "upstream_model_unavailable"
      assert second_attempt.status == "succeeded"

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "succeeded"
      assert request.retry_count == 1
      refute request.last_error_code == "no_eligible_backend"

      assert %RoutingCircuitState{reason_code: "upstream_model_unavailable"} =
               Repo.one!(from(c in RoutingCircuitState))

      assert %BridgeDemotion{reason_code: "upstream_model_unavailable"} =
               Repo.one!(from(d in BridgeDemotion))
    end
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses preserves a final canonical model miss", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{
            "error" => %{
              "code" => "model_not_found",
              "type" => "invalid_request_error",
              "param" => "model",
              "message" => "sanitized model unavailable"
            }
          },
          404
        )
      )

    setup = gateway_setup(upstream, exposed_model_id: "gpt-example-luna")

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic final model miss input")
      })

    assert %{"error" => %{"code" => "model_not_found"}} = json_response(conn, 404)
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 404

    assert %RoutingCircuitState{reason_code: "upstream_model_unavailable"} =
             Repo.one!(from(c in RoutingCircuitState))

    assert %BridgeDemotion{reason_code: "upstream_model_unavailable"} =
             Repo.one!(from(d in BridgeDemotion))
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses preserves a final provenance-backed model miss",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"type" => "invalid_request_error", "param" => "model"}},
          404
        )
      )

    setup = gateway_setup(upstream, exposed_model_id: "gpt-example-luna")

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic final provenance model miss input")
      })

    assert %{"error" => %{"type" => "invalid_request_error", "param" => "model"}} =
             json_response(conn, 404)

    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    refute request.last_error_code == "no_eligible_backend"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 404

    assert %RoutingCircuitState{reason_code: "upstream_model_unavailable"} =
             Repo.one!(from(c in RoutingCircuitState))

    assert %BridgeDemotion{reason_code: "upstream_model_unavailable"} =
             Repo.one!(from(d in BridgeDemotion))
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses keeps previous-response pin final despite prompt locality",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_hard_pinned_model_fallback_should_not_run",
          "object" => "response"
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{
            "error" => %{
              "code" => "model_not_found",
              "type" => "invalid_request_error",
              "param" => "model"
            }
          },
          404
        )
      )

    setup = gateway_setup(fallback_upstream, exposed_model_id: "gpt-example-luna")

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-model-hard-pin", compact?: false)

    prime_routing_quota!(pinned.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_model_hard_pin_#{System.unique_integer([:positive])}"
    raw_prompt_cache_key = "synthetic-conflicting-prompt-locality"
    register_previous_response_anchor!(auth, pinned.assignment, previous_response_id)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic hard pinned model miss input"),
        "previous_response_id" => previous_response_id,
        "prompt_cache_key" => raw_prompt_cache_key
      })

    assert %{"error" => %{"code" => "model_not_found"}} = json_response(conn, 404)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == pinned.assignment.id
    assert attempt.status == "failed"

    assert %RoutingCircuitState{
             pool_upstream_assignment_id: pinned_assignment_id,
             reason_code: "upstream_model_unavailable"
           } = Repo.one!(from(c in RoutingCircuitState))

    assert pinned_assignment_id == pinned.assignment.id
    refute inspect({request, attempt}) =~ raw_prompt_cache_key
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses keeps a hard-pinned provenance-backed model miss final",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_hard_pinned_provenance_fallback_should_not_run",
          "object" => "response"
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"type" => "invalid_request_error", "param" => "model"}},
          404
        )
      )

    setup = gateway_setup(fallback_upstream, exposed_model_id: "gpt-example-luna")

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-model-provenance-pin", compact?: false)

    prime_routing_quota!(pinned.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_provenance_pin_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, pinned.assignment, previous_response_id)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic hard pinned provenance model miss input"),
        "previous_response_id" => previous_response_id
      })

    assert %{"error" => %{"type" => "invalid_request_error", "param" => "model"}} =
             json_response(conn, 404)

    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    refute request.last_error_code == "no_eligible_backend"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == pinned.assignment.id
    assert attempt.status == "failed"

    assert %RoutingCircuitState{
             pool_upstream_assignment_id: pinned_assignment_id,
             reason_code: "upstream_model_unavailable"
           } = Repo.one!(from(c in RoutingCircuitState))

    assert pinned_assignment_id == pinned.assignment.id
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses keeps a file-affinity canonical model miss final",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_file_model_fallback_should_not_run",
          "object" => "response"
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"code" => "model_not_found", "param" => "model"}},
          404
        )
      )

    setup = gateway_setup(fallback_upstream, exposed_model_id: "gpt-example-luna")

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-file-model-pin", compact?: false)

    prime_routing_quota!(pinned.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    file_id =
      response_affinity_file_fixture(setup, pinned.assignment, pinned.identity,
        file_id: "file_model_pin_#{System.unique_integer([:positive])}",
        filename: "synthetic-model-pin.txt",
        byte_size: 12,
        status: "uploaded",
        finalize_status: "succeeded"
      ).file_id

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => file_id}]
      })

    assert %{"error" => %{"code" => "model_not_found"}} = json_response(conn, 404)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == pinned.assignment.id
    assert attempt.status == "failed"
    assert attempt.usage_status == "usage_unknown"
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses does not fail over a generic 404", %{conn: conn} do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"code" => "request_not_found", "type" => "invalid_request_error"}},
          404
        )
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_generic_404_fallback_should_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(first_upstream, exposed_model_id: "gpt-example-luna")

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-generic-404", compact?: false)

    prime_routing_quota!(second.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
      )

    request_id = seed_with_assignment_order([setup.assignment.id, second.assignment.id])

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic generic 404 input")
      })

    # The final 404 answers the Pooler-authored 400 naming it, the one status
    # the Codex client does not retry (findings#254 row 254-80).
    assert %{"error" => %{"code" => "request_not_found", "message" => "upstream rejected the request (request_not_found); upstream status 404"}} = json_response(conn, 400)
    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(second_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.retry_count == 0

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert Repo.all(from(c in RoutingCircuitState)) == []
    assert Repo.all(from(d in BridgeDemotion)) == []
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses/compact does not classify a canonical model miss",
       %{conn: conn} do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{
            "error" => %{
              "code" => "model_not_found",
              "type" => "invalid_request_error",
              "param" => "model"
            }
          },
          404
        )
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 1, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(first_upstream, compact?: true, exposed_model_id: "gpt-example-luna")

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-compact-model-fallback", compact?: true)

    prime_routing_quota!(second.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
      )

    request_id = seed_with_assignment_order([setup.assignment.id, second.assignment.id])

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic compact model miss input")
      })

    assert %{"error" => %{"code" => "model_not_found"}} = json_response(conn, 404)
    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(second_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.transport == "http_compact_json"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert Repo.all(from(c in RoutingCircuitState)) == []
    assert Repo.all(from(d in BridgeDemotion)) == []
  end

  test "POST /backend-api/codex/responses records prompt-cache routing-locality metadata safely",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_prompt_cache_locality_primary",
          "object" => "response",
          "usage" => %{
            "input_tokens" => 9,
            "input_tokens_details" => %{"cached_tokens" => 3},
            "output_tokens" => 2,
            "total_tokens" => 11
          }
        })
      )

    alternate_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_prompt_cache_locality_alternate",
          "object" => "response",
          "usage" => %{
            "input_tokens" => 9,
            "input_tokens_details" => %{"cached_tokens" => 3},
            "output_tokens" => 2,
            "total_tokens" => 11
          }
        })
      )

    setup = gateway_setup(upstream)

    alternate =
      gateway_upstream(setup.pool, alternate_upstream, "upstream-token-prompt-cache-alternate", compact?: false)

    prime_routing_quota!(alternate.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, alternate.assignment])
      )

    raw_prompt_cache_key = "raw-prompt-cache-routing-key-do-not-log"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("prompt-cache locality metadata prompt must not persist"),
        "prompt_cache_key" => raw_prompt_cache_key
      })

    assert %{"id" => response_id} = json_response(conn, 200)

    assert response_id in [
             "resp_prompt_cache_locality_primary",
             "resp_prompt_cache_locality_alternate"
           ]

    assert [attempt] = Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"

    selected_assignment_id = request.request_metadata["routing"]["selected_bridge_candidate_id"]

    selected_assignment =
      if selected_assignment_id == setup.assignment.id,
        do: setup.assignment,
        else: alternate.assignment

    selected_identity =
      if selected_assignment_id == setup.assignment.id,
        do: setup.identity,
        else: alternate.identity

    assert_http_json_routing_metadata!(request, "bridge_ring", selected_assignment, 2)
    assert_attempt_routing_metadata!(attempt, selected_assignment, selected_identity, 1)

    assert_prompt_cache_locality_metadata_safe!(
      request.request_metadata["routing"],
      raw_prompt_cache_key,
      selected_assignment.id,
      2
    )

    assert_prompt_cache_locality_metadata_safe!(
      attempt.response_metadata["routing"],
      raw_prompt_cache_key,
      selected_assignment.id,
      2
    )

    settlement =
      Repo.get_by!(LedgerEntry,
        request_id: request.id,
        entry_kind: "settlement",
        amount_status: "recorded"
      )

    assert settlement.cached_input_tokens == 3

    assert %{items: [log], total: 1} = RequestLogs.list(setup.pool)

    assert_prompt_cache_locality_metadata_safe!(
      log.metadata["routing"],
      raw_prompt_cache_key,
      selected_assignment.id,
      2
    )

    metadata_text = inspect({request, attempt, log})
    refute metadata_text =~ raw_prompt_cache_key
    refute metadata_text =~ "prompt-cache locality metadata prompt must not persist"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "Bearer "
    refute metadata_text =~ "upstream-token"
    refute metadata_text =~ "cache_hit"
    refute metadata_text =~ "cache hit"
    refute metadata_text =~ "provider_cache"
    refute metadata_text =~ "provider cache"
    refute metadata_text =~ "prompt cache hit"
  end

  @tag :encrypted_reasoning_continuity
  test "current encrypted reasoning is retained without creating hard-affinity alias state", %{
    conn: conn
  } do
    reasoning = %{
      "type" => "reasoning",
      "content" => nil,
      "encrypted_content" => "synthetic-current-reasoning"
    }

    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_current_reasoning_stateless",
          "object" => "response",
          "status" => "completed",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
        })
      )

    sibling_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_current_reasoning_sibling_must_not_run",
          "object" => "response",
          "status" => "completed"
        })
      )

    setup = gateway_setup(upstream)

    sibling =
      gateway_upstream(setup.pool, sibling_upstream, "synthetic-current-reasoning-sibling-token", compact?: false)

    prime_routing_quota!(sibling.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, sibling.assignment])
      )

    raw_prompt_cache_key =
      prompt_cache_key_with_assignment_order(setup, [setup.assignment.id, sibling.assignment.id])

    alias_count = Repo.aggregate(BridgeSessionAlias, :count)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "prompt_cache_key" => raw_prompt_cache_key,
        "input" => [reasoning]
      })

    assert %{"id" => "resp_current_reasoning_stateless"} = json_response(response, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["input"] == [reasoning]
    assert FakeUpstream.count(sibling_upstream) == 0
    assert Repo.aggregate(BridgeSessionAlias, :count) == alias_count

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == setup.assignment.id

    metadata_text = inspect({request, attempt, Repo.all(BridgeSessionAlias)})
    refute metadata_text =~ raw_prompt_cache_key
    refute metadata_text =~ reasoning["encrypted_content"]
  end

  test "POST /backend-api/codex/responses deterministic_rotation retries only within the bridge ring shortlist",
       %{
         conn: conn
       } do
    retryable_upstream = start_upstream(FakeUpstream.http_500_json_error())

    shortlisted_success_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_shortlist_success",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    excluded_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_excluded_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(retryable_upstream)

    shortlisted_success =
      gateway_upstream(setup.pool, shortlisted_success_upstream, "upstream-token-shortlisted", compact?: false)

    excluded =
      gateway_upstream(setup.pool, excluded_upstream, "upstream-token-excluded", compact?: false)

    prime_routing_quota!(shortlisted_success.identity)
    prime_routing_quota!(excluded.identity)
    use_routing_strategy!(setup.pool, "deterministic_rotation", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          shortlisted_success.assignment,
          excluded.assignment
        ])
      )

    rotation_seed = deterministic_rotation_seed(3, 0)

    conn =
      conn
      |> put_req_header("x-request-id", rotation_seed)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("retry within shortlist")
      })

    assert %{"id" => "resp_shortlist_success"} = json_response(conn, 200)
    assert FakeUpstream.count(retryable_upstream) == 1
    assert FakeUpstream.count(shortlisted_success_upstream) == 1
    assert FakeUpstream.count(excluded_upstream) == 0

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert second_attempt.pool_upstream_assignment_id == shortlisted_success.assignment.id
    assert second_attempt.status == "succeeded"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.retry_count == 1

    assert_http_json_routing_metadata!(
      request,
      "deterministic_rotation",
      shortlisted_success.assignment,
      2
    )

    assert_attempt_routing_metadata!(first_attempt, setup.assignment, setup.identity, 1)

    assert_attempt_routing_metadata!(
      second_attempt,
      shortlisted_success.assignment,
      shortlisted_success.identity,
      2
    )

    assert_safe_runtime_routing_metadata!(request, [first_attempt, second_attempt], setup)
  end

  test "POST /backend-api/codex/responses least_recent_success selects oldest successful assignment",
       %{conn: conn} do
    older_success_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_oldest_success_assignment",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    newer_success_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_newer_success_assignment",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(older_success_upstream)

    newer_success =
      gateway_upstream(setup.pool, newer_success_upstream, "upstream-token-newer", compact?: false)

    prime_routing_quota!(newer_success.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, newer_success.assignment])
      )

    use_routing_strategy!(setup.pool, "least_recent_success", 2)

    base_time = ~U[2026-05-12 10:00:00.000000Z]

    older_request =
      request_fixture(setup, %{model_id: setup.model.id, correlation_id: "least-recent-older"})

    newer_request =
      request_fixture(setup, %{model_id: setup.model.id, correlation_id: "least-recent-newer"})

    attempt_fixture(older_request, setup.assignment, %{
      attempt_number: 1,
      completed_at: base_time
    })

    attempt_fixture(newer_request, newer_success.assignment, %{
      attempt_number: 1,
      completed_at: DateTime.add(base_time, 60, :second)
    })

    request_id =
      seed_preferring_assignment(
        [setup.assignment.id, newer_success.assignment.id],
        newer_success.assignment.id
      )

    first_conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("least recent success route")
      })

    assert %{"id" => "resp_oldest_success_assignment"} = json_response(first_conn, 200)
    assert FakeUpstream.count(older_success_upstream) == 1
    assert FakeUpstream.count(newer_success_upstream) == 0

    second_request_id =
      seed_preferring_assignment(
        [setup.assignment.id, newer_success.assignment.id],
        setup.assignment.id
      )

    second_conn =
      build_conn()
      |> put_req_header("x-request-id", second_request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("least recent success moves after runtime success")
      })

    assert %{"id" => "resp_newer_success_assignment"} = json_response(second_conn, 200)
    assert FakeUpstream.count(older_success_upstream) == 1
    assert FakeUpstream.count(newer_success_upstream) == 1

    [runtime_first_request, runtime_second_request] =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [desc: r.admitted_at],
          limit: 2
        )
      )
      |> Enum.reverse()

    assert runtime_first_request.status == "succeeded"
    assert runtime_second_request.status == "succeeded"

    runtime_request_ids = [runtime_first_request.id, runtime_second_request.id]

    [runtime_first_attempt, runtime_second_attempt] =
      Repo.all(
        from(a in Attempt,
          where: a.request_id in ^runtime_request_ids,
          order_by: [asc: a.started_at, asc: a.attempt_number, asc: a.id]
        )
      )

    assert runtime_first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert runtime_second_attempt.pool_upstream_assignment_id == newer_success.assignment.id

    assert_http_json_routing_metadata!(
      runtime_first_request,
      "least_recent_success",
      setup.assignment,
      2
    )

    assert_http_json_routing_metadata!(
      runtime_second_request,
      "least_recent_success",
      newer_success.assignment,
      2
    )

    assert_attempt_routing_metadata!(runtime_first_attempt, setup.assignment, setup.identity, 1)

    assert_attempt_routing_metadata!(
      runtime_second_attempt,
      newer_success.assignment,
      newer_success.identity,
      1
    )

    assert_safe_runtime_routing_metadata!(runtime_second_request, [runtime_second_attempt], setup)
  end

  test "POST /backend-api/codex/responses quota_first selects the lower quota usage assignment",
       %{conn: conn} do
    high_usage_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_high_usage_assignment",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    lower_usage_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_lower_usage_assignment",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    exhausted_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_quota_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    resetless_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_resetless_quota_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(high_usage_upstream, quota?: false)

    lower_usage =
      gateway_upstream(setup.pool, lower_usage_upstream, "upstream-token-lower-usage", compact?: false)

    exhausted =
      gateway_upstream(setup.pool, exhausted_upstream, "upstream-token-exhausted-quota", compact?: false)

    resetless =
      gateway_upstream(setup.pool, resetless_upstream, "upstream-token-resetless-quota", compact?: false)

    prime_routing_quota!(setup.identity, %{used_percent: Decimal.new("90")})
    prime_routing_quota!(lower_usage.identity, %{used_percent: Decimal.new("10")})
    prime_exhausted_routing_quota!(exhausted.identity)
    prime_resetless_routing_quota!(resetless.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          lower_usage.assignment,
          exhausted.assignment,
          resetless.assignment
        ])
      )

    use_routing_strategy!(setup.pool, "quota_first", 4)

    request_id =
      seed_preferring_assignment(
        [setup.assignment.id, lower_usage.assignment.id],
        setup.assignment.id
      )

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("quota first route metadata sentinel")
      })

    assert %{"id" => "resp_lower_usage_assignment"} = json_response(conn, 200)
    assert FakeUpstream.count(high_usage_upstream) == 0
    assert FakeUpstream.count(lower_usage_upstream) == 1
    assert FakeUpstream.count(exhausted_upstream) == 0
    assert FakeUpstream.count(resetless_upstream) == 0

    assert [attempt] = Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))
    assert attempt.pool_upstream_assignment_id == lower_usage.assignment.id
    assert attempt.status == "succeeded"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "eligible_candidate_count"]) == 2

    assert get_in(request.request_metadata, ["quota_decision", "precise_candidate_count"]) == 2

    assert_http_json_routing_metadata!(request, "quota_first", lower_usage.assignment, 4)

    assert_attempt_routing_metadata!(attempt, lower_usage.assignment, lower_usage.identity, 1)
    assert_safe_runtime_routing_metadata!(request, [attempt], setup)
  end

  @tag :sse_strategy_reliability
  test "SSE bridge_ring first-event retry stays within the strategy shortlist" do
    retryable_upstream =
      start_upstream(first_event_terminal_sse("response.failed", "upstream_request_timeout"))

    shortlisted_success_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_sse_bridge_ring_shortlist_success",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    excluded_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_sse_excluded_should_not_run",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(retryable_upstream)

    shortlisted_success =
      gateway_upstream(setup.pool, shortlisted_success_upstream, "upstream-token-sse-shortlisted", compact?: false)

    excluded =
      gateway_upstream(setup.pool, excluded_upstream, "upstream-token-sse-excluded", compact?: false)

    prime_routing_quota!(shortlisted_success.identity)
    prime_routing_quota!(excluded.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          shortlisted_success.assignment,
          excluded.assignment
        ])
      )

    request_id =
      seed_with_assignment_order([
        setup.assignment.id,
        shortlisted_success.assignment.id,
        excluded.assignment.id
      ])

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("sse bridge ring retry fixture"),
                 "stream" => true
               },
               %{
                 request_id: request_id,
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "resp_sse_bridge_ring_shortlist_success"
    assert stream_conn.resp_body =~ "data: [DONE]\n\n"

    assert FakeUpstream.count(retryable_upstream) == 1
    assert FakeUpstream.count(shortlisted_success_upstream) == 1
    assert FakeUpstream.count(excluded_upstream) == 0

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == "upstream_request_timeout"
    assert first_attempt.response_metadata["stream_failure_stage"] == "first_event"
    assert first_attempt.response_metadata["stream_error_code"] == "upstream_request_timeout"

    assert second_attempt.pool_upstream_assignment_id == shortlisted_success.assignment.id
    assert second_attempt.status == "succeeded"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_sse"
    assert request.retry_count == 1

    assert_http_sse_routing_metadata!(request, "bridge_ring", shortlisted_success.assignment, 2)
    assert_attempt_routing_metadata!(first_attempt, setup.assignment, setup.identity, 1)

    assert_attempt_routing_metadata!(
      second_attempt,
      shortlisted_success.assignment,
      shortlisted_success.identity,
      2
    )

    assert_safe_runtime_routing_metadata!(request, [first_attempt, second_attempt], setup)
  end

  @tag :sse_strategy_reliability
  test "SSE deterministic_rotation visible interruption demotes without hidden fallback" do
    release_ref = make_ref()

    failing_upstream =
      start_upstream(
        FakeUpstream.timeout_mid_stream(
          ~s(event: response.output_text.delta\ndata: {"delta":"partial"}\n\n),
          notify: self(),
          release_ref: release_ref
        )
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_stream_fallback_should_not_run",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    excluded_upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_stream_excluded_should_not_run",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(failing_upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-fallback", compact?: false)

    excluded =
      gateway_upstream(setup.pool, excluded_upstream, "upstream-token-excluded", compact?: false)

    prime_routing_quota!(fallback.identity)
    prime_routing_quota!(excluded.identity)
    use_routing_strategy!(setup.pool, "deterministic_rotation", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          fallback.assignment,
          excluded.assignment
        ])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("stream failure after visible output"),
                 "stream" => true
               },
               %{
                 request_id: deterministic_rotation_seed(3, 0),
                 upstream_endpoint: "/backend-api/codex/responses",
                 receive_timeout: 100
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.output_text.delta\n"
    assert stream_conn.resp_body =~ ~s("delta":"partial")

    assert_receive {:fake_upstream_timeout_barrier, :mid_stream, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert FakeUpstream.count(excluded_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_idle_timeout"
    assert_http_sse_routing_metadata!(request, "deterministic_rotation", setup.assignment, 2)

    assert get_in(request.request_metadata, ["routing", "demotion_reason"]) ==
             "stream_idle_timeout"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
    assert attempt.network_error_code == "stream_idle_timeout"
    assert_attempt_routing_metadata!(attempt, setup.assignment, setup.identity, 1)

    assert [demotion] = Repo.all(from(d in BridgeDemotion))
    assert demotion.pool_upstream_assignment_id == setup.assignment.id
    assert demotion.reason_code == "stream_idle_timeout"
    assert demotion.status == "active"
    assert demotion.metadata == %{"source" => "gateway_failure"}

    assert [circuit] =
             Repo.all(from(c in RoutingCircuitState, where: c.route_class == "proxy_stream"))

    assert circuit.pool_upstream_assignment_id == setup.assignment.id
    assert circuit.reason_code == "stream_idle_timeout"
    assert circuit.failure_count == 1

    assert_safe_runtime_routing_metadata!(request, [attempt], setup)
  end

  test "SSE upstream read timeout after downstream keepalives remains upstream idle", %{
    conn: _conn
  } do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{sse_keepalive_interval_ms: 50})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.timeout_mid_stream(
          ~s(event: response.output_text.delta\ndata: {"delta":"partial"}\n\n),
          notify: self(),
          release_ref: release_ref
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("stream idle timeout after keepalive"),
                 "stream" => true
               },
               %{
                 request_id: "sse-idle-timeout-after-keepalive",
                 upstream_endpoint: "/backend-api/codex/responses",
                 receive_timeout: 150
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.output_text.delta\n"
    assert stream_conn.resp_body =~ ~s("delta":"partial")
    assert stream_conn.resp_body =~ ": keepalive\n\n"

    assert_receive {:fake_upstream_timeout_barrier, :mid_stream, upstream_pid, ^release_ref},
                   @detection_timeout_ms

    send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_idle_timeout"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_idle_timeout"
    assert attempt.error_message == "upstream stream idle timeout"
  end

  @tag :first_event_stream_retry
  test "SSE first-event upstream_request_timeout retries and second attempt succeeds" do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(
        first_event_terminal_sse(
          "response.failed",
          "upstream_request_timeout",
          "reasoning.summary"
        )
      )

    execute_backend_stream!(setup, "first-event-timeout-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "upstream_request_timeout")

    assert [failed_attempt, successful_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert failed_attempt.response_metadata["upstream_error_param"] == "reasoning.summary"
    refute Map.has_key?(successful_attempt.response_metadata, "upstream_error_param")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    refute CodexPooler.JSON.encode!(request.request_metadata || %{}) =~ "raw-message-sentinel"
    refute CodexPooler.JSON.encode!(failed_attempt.response_metadata) =~ "raw-message-sentinel"
  end

  @tag :invalid_upstream_error_param
  test "SSE first-event invalid error parameters are omitted without fallback" do
    for invalid_param <- ["https://example.com/private", String.duplicate("a", 257)] do
      {setup, _failing_upstream, _success_upstream} =
        stream_retry_setup(
          first_event_terminal_sse(
            "response.failed",
            "upstream_request_timeout",
            invalid_param
          )
        )

      execute_backend_stream!(setup, "invalid-error-param")

      assert [failed_attempt, successful_attempt] =
               Repo.all(
                 from(a in Attempt,
                   where: a.request_id in subquery(from(r in Request, where: r.pool_id == ^setup.pool.id, select: r.id)),
                   order_by: [asc: a.attempt_number]
                 )
               )

      refute Map.has_key?(failed_attempt.response_metadata, "upstream_error_param")
      refute Map.has_key?(successful_attempt.response_metadata, "upstream_error_param")
    end
  end

  @tag :first_event_stream_retry
  test "SSE first-event stream_incomplete retries and second attempt succeeds" do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(first_event_terminal_sse("response.incomplete", "stream_incomplete"))

    execute_backend_stream!(setup, "first-event-incomplete-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "stream_incomplete")
  end

  @tag :first_event_stream_retry
  test "SSE first-event server_error retries and second attempt succeeds" do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(first_event_terminal_sse("response.failed", "server_error"))

    execute_backend_stream!(setup, "first-event-server-error-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "server_error")
  end

  @tag :first_event_stream_retry
  test "SSE retry publishes only the successful candidate preamble identity and metadata", %{
    conn: conn
  } do
    first_id = "resp_retry_first_candidate"
    second_id = "resp_retry_second_candidate"
    first_model = "fixture-first-model"
    second_model = "fixture-second-model"

    first_mode =
      FakeUpstream.sse_stream(
        [
          retry_preamble_event("response.created", first_id, first_model),
          retry_preamble_event("response.in_progress", first_id),
          first_event_terminal_payload("response.failed", "server_error")
        ],
        done: false
      )

    second_mode =
      FakeUpstream.sse_stream([
        retry_preamble_event("response.created", second_id, second_model),
        retry_preamble_event("response.in_progress", second_id),
        retry_completed_event(second_id)
      ])

    {setup, failing_upstream, success_upstream} = stream_retry_setup(first_mode, second_mode)

    stream_conn =
      conn
      |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("retry identity coherence fixture"),
        "stream" => true
      })

    assert stream_conn.status == 200

    assert [
             %{"type" => "response.created", "response" => created_response},
             %{"type" => "response.in_progress", "response" => %{"id" => ^second_id}},
             %{"type" => "response.completed", "response" => %{"id" => ^second_id}}
           ] = streamed_response_events(stream_conn.resp_body)

    assert created_response["id"] == second_id
    assert get_in(created_response, ["headers", "OpenAI-Model"]) == second_model
    refute stream_conn.resp_body =~ first_id
    refute stream_conn.resp_body =~ first_model
    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "server_error")
  end

  @tag :first_event_stream_retry
  test "SSE retry publishes only the successful candidate response metadata", %{conn: conn} do
    first = retry_metadata_fixture("first")
    second = retry_metadata_fixture("second")

    first_mode =
      FakeUpstream.sse_stream(
        [
          retry_preamble_event("response.created", first.response_id, first.model),
          retry_preamble_event("response.in_progress", first.response_id),
          retry_response_metadata_event(first),
          first_event_terminal_payload("response.failed", "server_error")
        ],
        done: false
      )

    second_mode =
      FakeUpstream.sse_stream([
        retry_preamble_event("response.created", second.response_id, second.model),
        retry_preamble_event("response.in_progress", second.response_id),
        retry_response_metadata_event(second),
        retry_completed_event(second.response_id)
      ])

    {setup, failing_upstream, success_upstream} = stream_retry_setup(first_mode, second_mode)

    stream_conn =
      conn
      |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("retry response metadata coherence fixture"),
        "stream" => true
      })

    assert stream_conn.status == 200
    second_id = second.response_id

    assert [
             %{"type" => "response.created", "response" => %{"id" => ^second_id}},
             %{"type" => "response.in_progress", "response" => %{"id" => ^second_id}},
             %{"type" => "response.metadata"} = metadata,
             %{"type" => "response.completed", "response" => %{"id" => ^second_id}}
           ] = streamed_response_events(stream_conn.resp_body)

    assert metadata == retry_response_metadata_payload(second)

    for candidate_one_value <- Map.values(first) do
      refute stream_conn.resp_body =~ candidate_one_value
    end

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "server_error")
  end

  for header_name <- ["openai-model", "x-codex-turn-state"] do
    @tag :first_event_stream_retry
    test "SSE #{header_name} closes the retry window", %{conn: conn} do
      header_name = unquote(header_name)
      first = retry_metadata_fixture("header-first")
      second = retry_metadata_fixture("header-second")

      first_mode =
        FakeUpstream.sse_stream(
          [
            retry_preamble_event("response.created", first.response_id, first.model),
            retry_preamble_event("response.in_progress", first.response_id),
            retry_response_metadata_event(first),
            first_event_terminal_payload("response.failed", "server_error")
          ],
          done: false,
          headers: [retry_candidate_http_header(header_name, first)]
        )

      second_mode =
        FakeUpstream.sse_stream(
          [
            retry_preamble_event("response.created", second.response_id, second.model),
            retry_response_metadata_event(second),
            retry_completed_event(second.response_id)
          ],
          headers: [retry_candidate_http_header(header_name, second)]
        )

      {setup, first_upstream, second_upstream} = stream_retry_setup(first_mode, second_mode)

      stream_conn =
        conn
        |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("retry HTTP header coherence fixture"),
          "stream" => true
        })

      assert get_resp_header(stream_conn, header_name) == [retry_header_value(header_name, first)]

      first_id = first.response_id

      assert [
               %{"type" => "response.created", "response" => %{"id" => ^first_id}},
               %{"type" => "response.in_progress", "response" => %{"id" => ^first_id}},
               %{"type" => "response.metadata"} = metadata,
               %{"type" => "response.failed"}
             ] = streamed_response_events(stream_conn.resp_body)

      assert metadata == retry_response_metadata_payload(first)

      for candidate_two_value <- Map.values(second) do
        refute stream_conn.resp_body =~ candidate_two_value
      end

      assert FakeUpstream.count(first_upstream) == 1
      assert FakeUpstream.count(second_upstream) == 0
      assert_stream_terminal_failure!(setup, "server_error")

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.retry_count == 0
    end
  end

  @tag :first_event_stream_retry
  test "SSE EOF flush filters replayed preamble before relaying an unterminated completed terminal",
       %{conn: conn} do
    first_mode =
      FakeUpstream.sse_stream(
        [
          retry_preamble_event("response.created", "resp_retry_eof_first"),
          retry_preamble_event("response.in_progress", "resp_retry_eof_first"),
          first_event_terminal_payload("response.failed", "server_error")
        ],
        done: false
      )

    second_id = "resp_retry_eof_second"

    second_mode =
      FakeUpstream.sse_stream(
        [
          retry_preamble_event("response.created", second_id),
          "event: response.completed\ndata: #{CodexPooler.JSON.encode!(retry_completed_payload(second_id))}\n"
        ],
        done: false
      )

    {setup, failing_upstream, success_upstream} = stream_retry_setup(first_mode, second_mode)

    stream_conn =
      conn
      |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("retry EOF replay fixture"),
        "stream" => true
      })

    assert stream_conn.status == 200

    assert [
             %{"type" => "response.created", "response" => %{"id" => ^second_id}},
             %{"type" => "response.completed", "response" => %{"id" => ^second_id}}
           ] = streamed_response_events(stream_conn.resp_body)

    refute stream_conn.resp_body =~ "resp_retry_eof_first"
    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "server_error")
  end

  @tag :first_event_stream_retry
  test "SSE retry cancels the failed candidate before the successful candidate completes", %{
    conn: _conn
  } do
    first_release_ref = make_ref()
    second_release_ref = make_ref()
    first_id = "resp_retry_cancel_first"
    second_id = "resp_retry_cancel_second"

    first_mode =
      FakeUpstream.barrier_sse_stream(
        [
          retry_preamble_event("response.created", first_id),
          retry_preamble_event("response.in_progress", first_id),
          first_event_terminal_payload("response.failed", "server_error"),
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "late-first"}}
        ],
        barrier_after: 3,
        done: false,
        notify: self(),
        release_ref: first_release_ref,
        on_client_close: :expected,
        owner: "stream-retry-cancel-first"
      )

    second_mode =
      FakeUpstream.barrier_sse_stream(
        [
          retry_preamble_event("response.created", second_id),
          retry_completed_event(second_id)
        ],
        barrier_after: 1,
        notify: self(),
        release_ref: second_release_ref,
        owner: "stream-retry-cancel-second"
      )

    {setup, first_upstream, second_upstream} = stream_retry_setup(first_mode, second_mode)
    parent = self()

    task =
      Task.async(fn ->
        receive do
          :sandbox_allowed -> :ok
        after
          @detection_timeout_ms -> raise "timed out waiting for cancellation stream sandbox allowance"
        end

        stream_conn =
          Phoenix.ConnTest.build_conn()
          |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("retry cancellation fixture"),
            "stream" => true
          })

        send(parent, {:retry_cancellation_stream_done, stream_conn})
        :ok
      end)

    Sandbox.allow(Repo, self(), task.pid)
    send(task.pid, :sandbox_allowed)

    assert_receive {:fake_upstream_chunk_barrier, 3, first_handler, ^first_release_ref}, 15_000
    assert_receive {:fake_upstream_client_gone, 3, ^first_handler, ^first_release_ref}, 15_000
    assert_receive {:fake_upstream_chunk_barrier, 1, second_handler, ^second_release_ref}, 15_000

    send(first_handler, {:fake_upstream_release_chunk, first_release_ref})

    assert_receive {:fake_upstream_client_closed, 4, ^first_handler, ^first_release_ref}, 15_000

    send(second_handler, {:fake_upstream_release_chunk, second_release_ref})

    assert_receive {:retry_cancellation_stream_done, stream_conn}, 15_000
    assert stream_conn.status == 200

    assert [
             %{"type" => "response.created", "response" => %{"id" => ^second_id}},
             %{"type" => "response.completed", "response" => %{"id" => ^second_id}}
           ] = streamed_response_events(stream_conn.resp_body)

    refute stream_conn.resp_body =~ first_id
    refute stream_conn.resp_body =~ "late-first"

    assert [%{outcome: :client_closed_expected, chunk_index: 4, chunk_count: 4}] =
             FakeUpstream.sse_outcomes(first_upstream)

    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(second_upstream) == 1
    assert_stream_retry_success!(setup, "server_error")

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where:
                 entry.entry_kind == "settlement" and
                   entry.request_id in subquery(from(r in Request, where: r.pool_id == ^setup.pool.id, select: r.id))
             ),
             :count
           ) == 1

    assert Task.await(task, 15_000) == :ok
  end

  @tag :first_event_stream_retry
  test "SSE first-event retry clears failed-candidate usage before usage-free success" do
    success_without_usage =
      FakeUpstream.sse_stream([
        {"response.completed",
         %{
           "type" => "response.completed",
           "response" => %{
             "id" => "resp_stream_retry_without_usage",
             "status" => "completed"
           }
         }}
      ])

    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(
        first_event_terminal_sse("response.failed", "server_error"),
        success_without_usage
      )

    execute_backend_stream!(setup, "first-event-usage-reset")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.status == "retryable_failed"
    assert first_attempt.usage_status == "usage_known"
    assert second_attempt.status == "succeeded"
    assert second_attempt.usage_status == "usage_unknown"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.retry_count == 1
    assert request.usage_status == "usage_unknown"

    refute inspect({request.request_metadata, first_attempt.response_metadata, second_attempt.response_metadata}) =~
             "usage_observer"

    settlement =
      Repo.get_by!(LedgerEntry,
        request_id: request.id,
        entry_kind: "settlement",
        amount_status: "recorded"
      )

    assert settlement.attempt_id == second_attempt.id
    assert settlement.usage_status == "usage_unknown"

    refute {settlement.input_tokens, settlement.output_tokens, settlement.total_tokens} ==
             {4, 0, 4}
  end

  @tag :first_event_stream_retry
  test "SSE first-event overloaded_error retries and second attempt succeeds" do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(first_event_terminal_sse("response.failed", "overloaded_error"))

    execute_backend_stream!(setup, "first-event-overloaded-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "overloaded_error")
  end

  @tag :first_event_stream_retry
  test "SSE first-event server_is_overloaded retries and second attempt succeeds" do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(first_event_terminal_sse("response.failed", "server_is_overloaded"))

    execute_backend_stream!(setup, "first-event-server-is-overloaded-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "server_is_overloaded")
  end

  for family <- [:structured, :provenance_backed] do
    @tag :assignment_model_sse
    @tag assignment_model_miss_family: family
    test "SSE first-event #{family} assignment model miss retries without relaying the failure",
         %{conn: conn} do
      family = unquote(family)
      raw_sentinel = "raw-#{family}-sse-model-miss-sentinel"

      {setup, failing_upstream, success_upstream} =
        stream_retry_setup(assignment_model_terminal_sse(family, message: raw_sentinel))

      stream_conn =
        conn
        |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic assignment model SSE failover input"),
          "stream" => true
        })

      assert stream_conn.status == 200
      assert stream_conn.resp_body =~ "resp_stream_retry_success"
      assert stream_conn.resp_body =~ "data: [DONE]\n\n"
      refute stream_conn.resp_body =~ "resp_assignment_model_miss"
      refute stream_conn.resp_body =~ raw_sentinel
      refute stream_conn.resp_body =~ "model_not_found"

      assert FakeUpstream.count(failing_upstream) == 1
      assert FakeUpstream.count(success_upstream) == 1

      assert [first_attempt, second_attempt] =
               Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

      assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
      assert first_attempt.status == "retryable_failed"
      assert first_attempt.network_error_code == "upstream_model_unavailable"
      assert first_attempt.usage_status == "usage_known"
      assert first_attempt.response_metadata["stream_failure_stage"] == "first_event"
      assert second_attempt.pool_upstream_assignment_id == setup.fallback_assignment.id
      assert second_attempt.status == "succeeded"
      assert second_attempt.usage_status == "usage_known"

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "succeeded"
      assert request.transport == "http_sse"
      assert request.retry_count == 1

      assert %RoutingCircuitState{
               pool_upstream_assignment_id: first_assignment_id,
               route_class: "proxy_stream",
               reason_code: "upstream_model_unavailable"
             } = Repo.one!(from(c in RoutingCircuitState))

      assert first_assignment_id == setup.assignment.id

      assert %BridgeDemotion{
               pool_upstream_assignment_id: first_assignment_id,
               reason_code: "upstream_model_unavailable"
             } = Repo.one!(from(d in BridgeDemotion))

      assert first_assignment_id == setup.assignment.id

      assert [%LedgerEntry{} = settlement] =
               Repo.all(
                 from(entry in LedgerEntry,
                   where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
                 )
               )

      assert settlement.attempt_id == second_attempt.id
      assert settlement.pool_upstream_assignment_id == setup.fallback_assignment.id
      assert settlement.total_tokens == 7

      persisted = inspect({request, first_attempt, second_attempt, settlement})
      refute persisted =~ raw_sentinel
      refute persisted =~ "synthetic assignment model SSE failover input"
      refute persisted =~ setup.authorization
      refute persisted =~ "upstream-token-stream-retry"
    end
  end

  @tag :assignment_model_sse
  test "SSE keepalive before assignment model miss preserves the failover window" do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{sse_keepalive_interval_ms: 50})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    release_ref = make_ref()

    first_mode =
      FakeUpstream.barrier_sse_stream(
        [
          {"response.failed",
           %{
             "type" => "response.failed",
             "response" => %{
               "id" => "resp_assignment_model_keepalive_miss",
               "status" => "failed",
               "error" => %{
                 "code" => "model_not_found",
                 "type" => "invalid_request_error",
                 "param" => "model"
               }
             }
           }}
        ],
        barrier_after: 0,
        done: false,
        notify: self(),
        release_ref: release_ref
      )

    {setup, failing_upstream, success_upstream} = stream_retry_setup(first_mode)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, stream_conn} =
             execute_stream_after_releasing_barrier(
               auth,
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("keepalive before assignment model miss fixture"),
                 "stream" => true
               },
               %{
                 request_id: deterministic_rotation_seed(2, 0),
                 upstream_endpoint: "/backend-api/codex/responses"
               },
               release_ref
             )

    assert stream_conn.resp_body =~ ": keepalive\n\n"
    assert stream_conn.resp_body =~ "resp_stream_retry_success"
    assert stream_conn.resp_body =~ "data: [DONE]\n\n"
    refute stream_conn.resp_body =~ "resp_assignment_model_keepalive_miss"
    refute stream_conn.resp_body =~ "model_not_found"
    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "upstream_model_unavailable")
  end

  @tag :assignment_model_sse
  test "SSE visible delta closes provenance-backed assignment model retry window" do
    first_mode =
      FakeUpstream.sse_stream(
        [
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "visible-once"}},
          {"response.failed",
           %{
             "type" => "response.failed",
             "response" => %{
               "status" => "failed",
               "error" => %{"type" => "invalid_request_error", "param" => "model"}
             }
           }}
        ],
        done: false
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_mode)

    execute_backend_stream!(setup, "visible-assignment-model-no-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_stream_terminal_failure!(setup, "invalid_request_error")
  end

  @tag :assignment_model_sse
  test "SSE assignment model misses exhaust planned candidates without retrying the final attempt" do
    {setup, first_upstream, second_upstream} =
      stream_retry_setup(
        assignment_model_terminal_sse(:structured),
        assignment_model_terminal_sse(:provenance_backed)
      )

    execute_backend_stream!(setup, "assignment-model-sse-exhaustion")

    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(second_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == "upstream_model_unavailable"
    assert second_attempt.status == "failed"
    assert second_attempt.network_error_code == "upstream_model_unavailable"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 1
    assert request.last_error_code == "upstream_model_unavailable"
  end

  @tag :assignment_model_sse
  test "SSE hard-pinned assignment model miss preserves the terminal event without fallback", %{
    conn: conn
  } do
    fallback_upstream = start_upstream(stream_success_sse())
    pinned_upstream = start_upstream(assignment_model_terminal_sse(:structured))
    setup = gateway_setup(fallback_upstream, exposed_model_id: "gpt-example-luna")

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-sse-hard-pin", compact?: false)

    prime_routing_quota!(pinned.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_sse_model_pin_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, pinned.assignment, previous_response_id)

    stream_conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic hard-pinned SSE model miss input"),
        "previous_response_id" => previous_response_id,
        "stream" => true
      })

    assert stream_conn.status == 200
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"model_not_found")
    refute stream_conn.resp_body =~ "resp_stream_retry_success"
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_model_unavailable"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == pinned.assignment.id
    assert attempt.status == "failed"
    refute attempt.retryable
  end

  @tag :first_event_stream_retry
  test "SSE visible output followed by transient failure does not retry" do
    first_upstream =
      FakeUpstream.sse_stream(
        [
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "visible"}},
          first_event_terminal_payload("response.failed", "upstream_request_timeout")
        ],
        done: false
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_upstream)

    execute_backend_stream!(setup, "visible-output-no-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_stream_terminal_failure!(setup, "upstream_request_timeout")
  end

  @tag :first_event_stream_retry
  test "SSE first-and-only usage-limit terminal failure stays failed without retry" do
    first_upstream =
      FakeUpstream.sse_stream(
        [
          {"response.failed",
           %{
             "type" => "response.failed",
             "response" => %{
               "id" => "resp_usage_limit_terminal",
               "status" => "failed",
               "error" => %{"code" => "usage_limit_exceeded"},
               "usage" => %{
                 "input_tokens" => 10,
                 "cached_input_tokens" => 4,
                 "output_tokens" => 2,
                 "reasoning_tokens" => 1,
                 "total_tokens" => 12
               }
             }
           }}
        ],
        done: false,
        headers: [{"x-codex-rate-limit-reached-type", "workspace_owner_usage_limit_reached"}]
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_upstream)

    execute_backend_stream!(setup, "first-and-only-usage-limit-terminal")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "usage_limit_exceeded"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "usage_limit_exceeded"

    assert attempt.response_metadata["rate_limit_reached_type"] ==
             "workspace_owner_usage_limit_reached"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})
    assert metadata_text =~ "workspace_owner_usage_limit_reached"
    refute metadata_text =~ "resp_usage_limit_terminal"
    refute metadata_text =~ "x-codex-rate-limit-reached-type"
    refute metadata_text =~ "Bearer "
    refute metadata_text =~ "cookie"
    refute metadata_text =~ "upstream-token"
    refute metadata_text =~ "auth.json"
  end

  test "SSE usage-limit-reached terminal failure stays health-neutral without retry" do
    first_upstream =
      FakeUpstream.sse_stream(
        [
          {"response.failed",
           %{
             "type" => "response.failed",
             "response" => %{
               "id" => "resp_usage_limit_reached_terminal",
               "status" => "failed",
               "error" => %{"code" => "usage_limit_reached"},
               "usage" => %{"input_tokens" => 3, "output_tokens" => 1, "total_tokens" => 4}
             }
           }}
        ],
        done: false
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_upstream)

    execute_backend_stream!(setup, "usage-limit-reached-terminal")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.retry_count == 0
    assert request.last_error_code == "usage_limit_reached"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "usage_limit_reached"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE downstream closed chunk is logged as client disconnect" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "visible"}}
        ])
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("stream client disconnect fixture"),
                 "stream" => true
               },
               %{upstream_endpoint: "/backend-api/codex/responses"}
             )

    %Plug.Conn{} = conn = Phoenix.ConnTest.build_conn()
    closed_conn = %{conn | adapter: {ClosedChunkAdapter, nil}, state: :chunked}

    assert {:ok, _conn} = stream.(closed_conn)

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "client_disconnected"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "client_disconnected"
    assert attempt.error_message == "client disconnected while writing downstream stream"
    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE noncanonical upstream context error stays health-neutral" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.failed",
             %{
               "type" => "response.failed",
               "sequence_number" => 1,
               "response" => %{"status" => "failed"},
               "error" => %{
                 "code" => "context_length_exceeded",
                 "message" => "Input exceeds this model context window."
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("large context fixture"),
                 "stream" => true
               },
               %{
                 request_id: "top-level-context-error",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("type":"response.failed")
    assert stream_conn.resp_body =~ ~s("code":"context_length_exceeded")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "context_length_exceeded"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "context_length_exceeded"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE provider cyber_policy terminal stays health-neutral" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.failed",
             %{
               "type" => "response.failed",
               "response" => %{
                 "status" => "failed",
                 "error" => %{"code" => "cyber_policy"}
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("synthetic provider policy terminal fixture"),
                 "stream" => true
               },
               %{
                 request_id: "provider-cyber-policy-terminal",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"cyber_policy")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "cyber_policy"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "cyber_policy"

    assert {
             Repo.aggregate(from(d in BridgeDemotion), :count, :id),
             Repo.aggregate(from(c in RoutingCircuitState), :count, :id)
           } == {0, 0}
  end

  test "HTTP cyber_policy 400 is terminal and does not retry another assignment", %{conn: conn} do
    rejecting_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{
            "error" => %{
              "code" => "cyber_policy",
              "message" => "synthetic provider policy rejection"
            }
          },
          400
        )
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_cyber_policy_fallback_must_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(rejecting_upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-cyber-policy-fallback", compact?: false)

    prime_routing_quota!(fallback.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup = %{
      setup
      | model: put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
    }

    request_id = seed_with_assignment_order([setup.assignment.id, fallback.assignment.id])

    response =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic provider policy rejection request")
      })

    assert response.status == 400
    assert response.resp_body =~ ~s("code":"cyber_policy")
    assert FakeUpstream.count(rejecting_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.response_status_code == 400
    assert request.retry_count == 0
    assert request.last_error_code == "upstream_status"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 400
    assert attempt.network_error_code == "upstream_status"
    assert attempt.retryable == false
    assert Repo.aggregate(BridgeDemotion, :count) == 0
    assert Repo.aggregate(RoutingCircuitState, :count) == 0
  end

  test "SSE previous response miss is masked while preserving upstream metadata" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"error",
             %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "previous_response_not_found",
                 "message" => "Previous response with id 'resp_missing' not found."
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue"),
                 "stream" => true,
                 "previous_response_id" => "resp_missing"
               },
               %{
                 request_id: "sse-previous-response-not-found",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")
    refute stream_conn.resp_body =~ "previous_response_not_found"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_incomplete"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "previous_response_not_found"
    assert attempt.response_metadata["masked_error_code"] == "stream_incomplete"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE wrapped status_code previous response miss is masked while preserving metadata" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"error",
             %{
               "type" => "error",
               "status_code" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "previous_response_not_found",
                 "message" => "Previous response with id 'resp_status_code_missing' not found."
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue"),
                 "stream" => true,
                 "previous_response_id" => "resp_status_code_missing"
               },
               %{
                 request_id: "sse-status-code-previous-response-not-found",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")
    refute stream_conn.resp_body =~ "previous_response_not_found"
    refute stream_conn.resp_body =~ "resp_status_code_missing"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_incomplete"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "previous_response_not_found"
    assert attempt.response_metadata["masked_error_code"] == "stream_incomplete"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE wrapped status_code rate limit preserves nested code without broadening retry" do
    first_mode =
      FakeUpstream.sse_stream(
        [
          {"error",
           %{
             "type" => "error",
             "status_code" => 429,
             "error" => %{
               "type" => "requests",
               "code" => "rate_limit_exceeded",
               "message" => "rate limited"
             }
           }}
        ],
        done: false,
        headers: [{"x-codex-rate-limit-reached-type", "workspace_member_usage_limit_reached"}]
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_mode)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("rate limit wrapped error fixture"),
                 "stream" => true
               },
               %{
                 request_id: deterministic_rotation_seed(2, 0),
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"rate_limit_exceeded")
    refute stream_conn.resp_body =~ ~s("code":"error")
    refute stream_conn.resp_body =~ "stream_incomplete"

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_stream_terminal_failure!(setup, "rate_limit_exceeded")

    assert [attempt] = Repo.all(from(a in Attempt))

    assert attempt.response_metadata["rate_limit_reached_type"] ==
             "workspace_member_usage_limit_reached"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE previous response miss after partial output is masked without retrying" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "partial"}},
            {"response.failed",
             %{
               "type" => "response.failed",
               "response" => %{"status" => "failed"},
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "previous_response_not_found",
                 "message" => "Previous response with id 'resp_partial_missing' not found."
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue after partial output"),
                 "stream" => true,
                 "previous_response_id" => "resp_partial_missing"
               },
               %{
                 request_id: "sse-partial-previous-response-not-found",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ ~s("delta":"partial")
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")
    refute stream_conn.resp_body =~ "previous_response_not_found"
    refute stream_conn.resp_body =~ "resp_partial_missing"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_incomplete"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "previous_response_not_found"
    assert attempt.response_metadata["masked_error_code"] == "stream_incomplete"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE invalid previous response id after partial output is masked without retrying" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "partial"}},
            {"response.failed",
             %{
               "type" => "response.failed",
               "response" => %{"status" => "failed"},
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_previous_response_id",
                 "message" => "invalid previous_response_id"
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue after invalid partial output"),
                 "stream" => true,
                 "previous_response_id" => "resp_invalid_partial"
               },
               %{
                 request_id: "sse-partial-invalid-previous-response-id",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ ~s("delta":"partial")
    assert stream_conn.resp_body =~ "event: response.failed\n"
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")
    refute stream_conn.resp_body =~ "invalid_previous_response_id"
    refute stream_conn.resp_body =~ "resp_invalid_partial"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "stream_incomplete"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "invalid_previous_response_id"
    assert attempt.response_metadata["masked_error_code"] == "stream_incomplete"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE invalid previous response id stays health-neutral after masking" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.failed",
             %{
               "type" => "response.failed",
               "response" => %{"status" => "failed"},
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_previous_response_id",
                 "message" => "invalid previous_response_id"
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue"),
                 "stream" => true,
                 "previous_response_id" => "resp_invalid"
               },
               %{
                 request_id: "sse-invalid-previous-response-id",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")
    refute stream_conn.resp_body =~ "invalid_previous_response_id"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.last_error_code == "stream_incomplete"

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "invalid_previous_response_id"
    assert attempt.response_metadata["masked_error_code"] == "stream_incomplete"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE previous response param errors are semantically masked" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.failed",
             %{
               "type" => "response.failed",
               "response" => %{"status" => "failed"},
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request_error",
                 "param" => "previous_response_id",
                 "message" => "Previous response with id 'resp_missing' not found."
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("continue"),
                 "stream" => true,
                 "previous_response_id" => "resp_missing"
               },
               %{
                 request_id: "sse-semantic-previous-response-not-found",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    assert stream_conn.resp_body =~ ~s("code":"stream_incomplete")

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.network_error_code == "stream_incomplete"
    assert attempt.response_metadata["upstream_error_code"] == "previous_response_not_found"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  @tag :first_event_stream_retry
  test "SSE tool output followed by transient failure does not retry" do
    first_upstream =
      FakeUpstream.sse_stream(
        [
          {"response.output_item.added",
           %{
             "type" => "response.output_item.added",
             "item" => %{"type" => "function_call", "call_id" => "call_fixture"}
           }},
          first_event_terminal_payload("response.failed", "server_error")
        ],
        done: false
      )

    {setup, failing_upstream, fallback_upstream} = stream_retry_setup(first_upstream)

    execute_backend_stream!(setup, "tool-output-no-retry")

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0
    assert_stream_terminal_failure!(setup, "server_error")

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "SSE streams inject keepalive comments during upstream idle gaps" do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{sse_keepalive_interval_ms: 50})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.barrier_sse_stream(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "first"}},
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_keepalive",
                 "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
               }
             }}
          ],
          barrier_after: 1,
          notify: self(),
          release_ref: release_ref
        )
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, stream_conn} =
             execute_stream_after_releasing_barrier(
               auth,
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("keepalive fixture"),
                 "stream" => true
               },
               %{
                 request_id: "sse-keepalive",
                 upstream_endpoint: "/backend-api/codex/responses"
               },
               release_ref
             )

    assert stream_conn.resp_body =~ "event: response.output_text.delta\n"
    assert stream_conn.resp_body =~ "\"type\":\"response.output_text.delta\""
    assert stream_conn.resp_body =~ ": keepalive\n\n"
    assert stream_conn.resp_body =~ "data: [DONE]\n\n"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_sse"
  end

  test "SSE streams can disable keepalive comments" do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{sse_keepalive_interval_ms: 0})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_keepalive_disabled",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("keepalive disabled fixture"),
                 "stream" => true
               },
               %{
                 request_id: "sse-keepalive-disabled",
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    assert {:ok, stream_conn} = stream.(stream_conn)
    refute stream_conn.resp_body =~ ": keepalive\n\n"
    assert stream_conn.resp_body =~ "resp_keepalive_disabled"
    assert stream_conn.resp_body =~ "data: [DONE]\n\n"
  end

  @tag :first_event_stream_retry
  test "SSE keepalive before retryable first event preserves current stream state" do
    previous_env = Application.get_env(:codex_pooler, OperationalSettings)

    Application.put_env(:codex_pooler, OperationalSettings, settings: %OperationalSettings{sse_keepalive_interval_ms: 50})

    on_exit(fn ->
      if previous_env,
        do: Application.put_env(:codex_pooler, OperationalSettings, previous_env),
        else: Application.delete_env(:codex_pooler, OperationalSettings)
    end)

    release_ref = make_ref()

    first_mode =
      FakeUpstream.barrier_sse_stream(
        [first_event_terminal_payload("response.failed", "upstream_request_timeout")],
        barrier_after: 0,
        done: false,
        notify: self(),
        release_ref: release_ref
      )

    {setup, failing_upstream, success_upstream} = stream_retry_setup(first_mode)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, stream_conn} =
             execute_stream_after_releasing_barrier(
               auth,
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("keepalive before first event retry fixture"),
                 "stream" => true
               },
               %{
                 request_id: deterministic_rotation_seed(2, 0),
                 upstream_endpoint: "/backend-api/codex/responses"
               },
               release_ref
             )

    assert stream_conn.resp_body =~ ": keepalive\n\n"
    assert stream_conn.resp_body =~ "resp_stream_retry_success"
    assert stream_conn.resp_body =~ "data: [DONE]\n\n"

    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert_stream_retry_success!(setup, "upstream_request_timeout")
  end

  @tag :first_event_stream_retry
  test "SSE first-event transient failures exhaust planned retries with safe metadata" do
    first_mode = first_event_terminal_sse("response.failed", "upstream_request_timeout")
    second_mode = first_event_terminal_sse("response.failed", "server_error")
    {setup, first_upstream, second_upstream} = stream_retry_setup(first_mode, second_mode)

    execute_backend_stream!(setup, "first-event-retry-exhausted")

    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(second_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == "upstream_request_timeout"
    assert second_attempt.status == "failed"
    assert second_attempt.network_error_code == "server_error"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == "server_error"
    assert_safe_stream_metadata!(request, [first_attempt, second_attempt])
  end

  @tag :first_event_stream_retry
  test "SSE first-event retry propagates fallback dispatch errors" do
    first_mode = first_event_terminal_sse("response.failed", "upstream_request_timeout")
    {setup, first_upstream, fallback_upstream} = stream_retry_setup(first_mode)

    {:ok, _assignment} =
      PoolAssignments.update_pool_assignment(setup.fallback_assignment, %{
        metadata: Map.put(setup.fallback_assignment.metadata, "base_url", "http://127.0.0.1:1")
      })

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    assert {:ok, %{stream: stream}} =
             execute_gateway(
               auth,
               "/backend-api/codex/responses",
               %{
                 "model" => setup.model.exposed_model_id,
                 "input" => native_text_input("stream retry fallback dispatch error fixture"),
                 "stream" => true
               },
               %{
                 request_id: deterministic_rotation_seed(2, 0),
                 upstream_endpoint: "/backend-api/codex/responses"
               }
             )

    stream_conn =
      Phoenix.ConnTest.build_conn()
      |> Plug.Conn.put_resp_content_type("text/event-stream")
      |> Plug.Conn.send_chunked(200)

    logs =
      capture_log(fn ->
        assert {:error, %{code: "upstream_request_failed"}} = stream.(stream_conn)
      end)

    assert logs =~ "gateway upstream transport failed"
    assert logs =~ "transport=http_sse"
    assert logs =~ "endpoint=/backend-api/codex/responses"
    assert logs =~ "upstream_identity_id=#{setup.fallback_assignment.upstream_identity_id}"
    assert logs =~ "pool_upstream_assignment_id=#{setup.fallback_assignment.id}"
    assert logs =~ "exception="
    assert logs =~ "reason="
    refute logs =~ "stream retry fallback dispatch error fixture"
    refute logs =~ "upstream-token"
    refute logs =~ "authorization"
    assert FakeUpstream.count(first_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.status == "retryable_failed"
    assert first_attempt.network_error_code == "upstream_request_timeout"
    refute Map.has_key?(first_attempt.response_metadata, "transport_failure")

    assert second_attempt.status == "failed"
    assert second_attempt.network_error_code == "upstream_network_error"

    assert_safe_transport_failure_metadata!(second_attempt, [
      "stream retry fallback dispatch error fixture",
      "upstream-token",
      "authorization"
    ])

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.transport == "http_sse"
    assert request.last_error_code == "upstream_network_error"
  end

  @tag committed_event_dispatcher: true
  @tag slow: "observes the real one-second outbox poll before releasing the held routing circuit"
  test "POST /backend-api/codex/responses finalizes reservation when all planned candidates reject at circuit begin",
       %{
         conn: conn
       } do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_circuit_first_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_circuit_second_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    {setup, first_state, second_state} =
      unboxed_run(fn ->
        setup = gateway_setup(first_upstream)

        second =
          gateway_upstream(setup.pool, second_upstream, "upstream-token-second", compact?: false)

        prime_routing_quota!(second.identity)
        use_deterministic_rotation!(setup.pool, 2)

        setup =
          Map.put(
            setup,
            :model,
            put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
          )

        first_state = half_open_circuit!(setup, setup.assignment)
        second_state = half_open_circuit!(setup, second.assignment)

        {setup, first_state, second_state}
      end)

    register_unboxed_pool_cleanup!(setup)
    first_lock = lock_circuit_probe!(first_state)
    second_lock = lock_circuit_probe!(second_state)

    :ok = CodexPooler.Events.subscribe_pool(setup.pool)

    request_task =
      Task.async(fn ->
        unboxed_run(fn ->
          conn
          |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("post reservation circuit rejection")
          })
        end)
      end)

    request_id = assert_request_reserved!()
    release_circuit_probe!(first_lock, first_state)
    release_circuit_probe!(second_lock, second_state)

    conn = Task.await(request_task, 5_000)

    assert %{"error" => %{"code" => "no_eligible_backend"}} = json_response(conn, 503)
    assert FakeUpstream.count(first_upstream) == 0
    assert FakeUpstream.count(second_upstream) == 0

    request = Repo.get!(Request, request_id)
    assert request.status == "failed"
    assert request.last_error_code == "no_eligible_backend"

    refute Repo.exists?(from(r in Request, where: r.pool_id == ^setup.pool.id and r.status == "in_progress"))

    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0

    assert ["release", "reservation"] == ledger_entry_kinds(request)
  end

  test "POST /backend-api/codex/responses keeps an all-open pool untried", %{conn: conn} do
    first_upstream =
      start_upstream(FakeUpstream.json_response(%{"id" => "resp_open_first_should_not_run"}))

    second_upstream =
      start_upstream(FakeUpstream.json_response(%{"id" => "resp_open_second_should_not_run"}))

    setup = gateway_setup(first_upstream)

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-open-second", compact?: false)

    prime_routing_quota!(second.identity)

    setup = %{
      setup
      | model: put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
    }

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    for {assignment, identity} <- [
          {setup.assignment, setup.identity},
          {second.assignment, second.identity}
        ] do
      %RoutingCircuitState{
        pool_id: setup.pool.id,
        pool_upstream_assignment_id: assignment.id,
        upstream_identity_id: identity.id,
        model_identifier: setup.model.exposed_model_id,
        route_class: "proxy_http",
        status: "open",
        reason_code: "upstream_network_error",
        failure_count: 3,
        success_count: 0,
        opened_at: now,
        next_probe_at: DateTime.add(now, 60, :second),
        metadata: %{"probe_in_flight_count" => 0},
        created_at: now,
        updated_at: now
      }
      |> Repo.insert!()
    end

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic all-open pool characterization")
      })

    assert response.status == 503

    assert response.resp_body ==
             CodexPooler.JSON.encode!(%{
               "error" => %{
                 "code" => "no_eligible_backend",
                 "message" => "no healthy eligible backend is currently available",
                 "param" => "model",
                 # findings#191: a 503 is retryable once a backend recovers, and
                 # the terminal client class said the opposite.
                 "type" => "server_error"
               }
             })

    assert FakeUpstream.count(first_upstream) == 0
    assert FakeUpstream.count(second_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "no_eligible_backend"
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0

    exclusions = request.request_metadata["candidate_exclusions"]

    assert MapSet.new(exclusions, fn exclusion ->
             {exclusion["pool_upstream_assignment_id"], exclusion["upstream_identity_id"]}
           end) ==
             MapSet.new([
               {setup.assignment.id, setup.identity.id},
               {second.assignment.id, second.identity.id}
             ])

    assert Enum.all?(exclusions, fn exclusion ->
             exclusion["reasons"] == [
               %{"code" => "routing_circuit_open", "route_class" => "proxy_http"}
             ]
           end)
  end

  test "GET models keeps a degraded-only source visible while inference has no eligible backend",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_degraded_visible_model_should_not_run",
          "object" => "response"
        })
      )

    setup = gateway_setup(upstream, exposed_model_id: "gpt-example-degraded-visible")
    hidden_pool = pool_fixture()
    hidden_model = model_fixture(hidden_pool, %{exposed_model_id: "gpt-example-hidden-degraded"})

    %{assignment: hidden_assignment, identity: hidden_identity} =
      upstream_assignment_fixture(hidden_pool)

    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %RoutingCircuitState{
      pool_id: setup.pool.id,
      pool_upstream_assignment_id: setup.assignment.id,
      upstream_identity_id: setup.identity.id,
      model_identifier: setup.model.exposed_model_id,
      route_class: "proxy_http",
      status: "open",
      reason_code: "upstream_model_unavailable",
      failure_count: 3,
      success_count: 0,
      opened_at: now,
      next_probe_at: DateTime.add(now, 60, :second),
      metadata: %{"probe_in_flight_count" => 0},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()

    %RoutingCircuitState{
      pool_id: hidden_pool.id,
      pool_upstream_assignment_id: hidden_assignment.id,
      upstream_identity_id: hidden_identity.id,
      model_identifier: hidden_model.exposed_model_id,
      route_class: "proxy_http",
      status: "open",
      reason_code: "upstream_model_unavailable",
      failure_count: 3,
      success_count: 0,
      opened_at: now,
      next_probe_at: DateTime.add(now, 60, :second),
      metadata: %{"probe_in_flight_count" => 0},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()

    models_conn = conn |> auth(setup) |> get("/backend-api/codex/models")

    assert %{"models" => models} = json_response(models_conn, 200)
    assert Enum.any?(models, &(&1["slug"] == setup.model.exposed_model_id))
    refute Enum.any?(models, &(&1["slug"] == hidden_model.exposed_model_id))

    inference_conn =
      models_conn
      |> recycle()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic degraded source visibility check")
      })

    assert %{"error" => %{"code" => "no_eligible_backend"}} =
             json_response(inference_conn, 503)

    assert FakeUpstream.count(upstream) == 0

    assert [models_request, inference_request] =
             Repo.all(
               from(request in Request,
                 where: request.pool_id == ^setup.pool.id,
                 order_by: [asc: request.admitted_at, asc: request.id]
               )
             )

    assert models_request.status == "succeeded"
    assert inference_request.status == "rejected"
    assert inference_request.last_error_code == "no_eligible_backend"

    assert Repo.aggregate(
             from(a in Attempt, where: a.request_id == ^inference_request.id),
             :count
           ) == 0
  end

  @tag committed_event_dispatcher: true
  @tag slow: "observes the real one-second outbox poll before releasing the held routing circuit"
  test "POST /backend-api/codex/responses retries the next planned candidate after circuit begin rejects",
       %{
         conn: conn
       } do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_circuit_first_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_circuit_second_success",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    {setup, second, first_state} =
      unboxed_run(fn ->
        setup = gateway_setup(first_upstream)

        second =
          gateway_upstream(setup.pool, second_upstream, "upstream-token-second", compact?: false)

        prime_routing_quota!(second.identity)
        use_deterministic_rotation!(setup.pool, 2)

        setup =
          Map.put(
            setup,
            :model,
            put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
          )

        first_state = half_open_circuit!(setup, setup.assignment)

        {setup, second, first_state}
      end)

    register_unboxed_pool_cleanup!(setup)
    first_lock = lock_circuit_probe!(first_state)

    :ok = CodexPooler.Events.subscribe_pool(setup.pool)

    request_task =
      Task.async(fn ->
        unboxed_run(fn ->
          conn
          |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
          |> auth(setup)
          |> post("/backend-api/codex/responses", %{
            "model" => setup.model.exposed_model_id,
            "input" => native_text_input("retry post reservation circuit rejection")
          })
        end)
      end)

    request_id = assert_request_reserved!()
    release_circuit_probe!(first_lock, first_state)

    conn = Task.await(request_task, 5_000)

    assert %{"id" => "resp_circuit_second_success"} = json_response(conn, 200)
    assert FakeUpstream.count(first_upstream) == 0
    assert FakeUpstream.count(second_upstream) == 1

    request = Repo.get!(Request, request_id)
    assert request.status == "succeeded"

    refute Repo.exists?(from(r in Request, where: r.pool_id == ^setup.pool.id and r.status == "in_progress"))

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == second.assignment.id
    assert attempt.status == "succeeded"
    assert ["release", "reservation", "settlement"] == ledger_entry_kinds(request)
  end

  test "POST /backend-api/codex/responses/compact rewrites ultra to the highest catalog level when the model lacks max",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
      )

    setup =
      gateway_setup(upstream,
        compact?: true,
        model_metadata: %{"supported_reasoning_levels" => ~w(low medium high xhigh)}
      )

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact"),
        "reasoning" => %{"effort" => "ultra"}
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert captured.json["reasoning"] == %{"effort" => "xhigh"}
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert get_in(attempt.response_metadata, ["reasoning", "rewrite"]) == "ultra_to_xhigh"
  end

  @tag :prompt_cache_adaptation
  test "POST /backend-api/codex/responses/compact projects compact fields at egress",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
      )

    setup = gateway_setup(upstream, compact?: true)

    raw_prompt_cache_key = "raw-compact-prompt-cache-routing-key-do-not-log"

    conn =
      conn
      |> put_req_header("x-codex-turn-state", "compact-turn-state")
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact"),
        "prompt_cache_key" => raw_prompt_cache_key,
        "prompt_cache_options" => %{"mode" => "explicit", "ttl" => "30m"},
        "max_output_tokens" => 128,
        "temperature" => 0.2,
        "top_p" => 0.9,
        "reasoning" => %{"effort" => "ultra"}
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    refute Map.has_key?(captured.json, "max_output_tokens")
    refute Map.has_key?(captured.json, "temperature")
    refute Map.has_key?(captured.json, "top_p")
    # The selected assignment's source model advertises levels up to xhigh, so
    # ultra lands there rather than on a Pool-wide `max` (findings#221).
    assert captured.json["reasoning"] == %{"effort" => "xhigh"}
    assert captured.json["prompt_cache_key"] == raw_prompt_cache_key
    refute Map.has_key?(captured.json, "prompt_cache_options")
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.transport == "http_compact_json"
    assert request.status == "succeeded"

    routing = request.request_metadata["routing"]
    assert routing["routing_locality_status"] == "unavailable"
    assert routing["routing_locality_applied"] == false
    assert routing["routing_locality_unhonored_reason"] == "route_excluded"
    refute Map.has_key?(routing, "routing_locality_seed_fingerprint")
    refute Map.has_key?(routing, "routing_locality_assignment_fingerprint")

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.response_metadata["prompt_cache_controls_downgraded"] == true
    refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")
    metadata_text = inspect({request.request_metadata, attempt.response_metadata})
    refute metadata_text =~ raw_prompt_cache_key
    refute metadata_text =~ "cache_hit"
    refute metadata_text =~ "provider_cache"

    assert [turn] = Repo.all(from(t in CodexTurn, where: t.request_id == ^request.id))
    assert turn.transport_kind == "http_json"
    assert turn.status == "succeeded"
  end

  test "POST /backend-api/codex/responses/compact preserves ordinary compact input",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
      )

    setup = gateway_setup(upstream, preservation_model_opts(compact?: true))

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact without candidate output")
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert captured.json["input"] == native_text_input("compact without candidate output")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.transport == "http_compact_json"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

    refute Map.has_key?(attempt.response_metadata, "payload_compression")
  end

  @tag :client_metadata
  test "POST /backend-api/codex/responses/compact forwards and relays x-codex-turn-state",
       %{conn: conn} do
    request_turn_state = "compact-request-turn-state-#{System.unique_integer([:positive])}"
    response_turn_state = "compact-response-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "object" => "response.compaction",
            "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
          },
          [{"x-codex-turn-state", response_turn_state}]
        )
      )

    setup = gateway_setup(upstream, compact?: true)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic compact turn-state forwarding request")
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert get_resp_header(conn, "x-codex-turn-state") == [response_turn_state]

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert Map.new(captured.headers)["x-codex-turn-state"] == request_turn_state

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  @tag :client_metadata
  test "native Responses JSON and SSE aliases relay only closed response controls", %{
    conn: conn
  } do
    response_headers = [
      {"OpenAI-Model", "provider-model"},
      {"X-Reasoning-Included", "included"},
      {"X-Codex-Safety-Buffering-Enabled", "enabled"},
      {"X-Codex-Safety-Buffering-Faster-Model", "provider-fast-model"},
      {"etag", "hostile-upstream-standard-etag"},
      {"x-models-etag", "hostile-upstream-models-etag"},
      {"x-request-id", "hostile-upstream-request-id"},
      {"x-unknown-control", "hostile-upstream-unknown-control"}
    ]

    for path <- ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"],
        stream? <- [false, true] do
      response_turn_state = "native-response-control-turn-state"

      body = %{
        "id" => "resp_native_response_controls",
        "object" => "response",
        "status" => "completed",
        "metadata" => %{"trusted_access_for_cyber" => true},
        "headers" => %{"body-control-sentinel" => "preserved"},
        "safety_buffering" => %{
          "model" => "body-safety-model",
          "reasons" => ["body-safety-reason"]
        },
        "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
      }

      event = %{
        "type" => "response.completed",
        "response" => body
      }

      metadata_event = fn metadata -> {"response.metadata", %{"type" => "response.metadata", "response_id" => body["id"], "metadata" => metadata}} end

      stream_events = [
        metadata_event.(%{"type" => "safety_buffering", "use_cases" => [], "reasons" => ["synthetic"]}),
        metadata_event.(%{"type" => "safety_buffering_released"}),
        {"response.completed", event}
      ]

      upstream_mode =
        if stream? do
          FakeUpstream.sse_stream(
            stream_events,
            headers: [{"x-codex-turn-state", response_turn_state} | response_headers]
          )
        else
          FakeUpstream.json_response_with_headers(
            body,
            [{"x-codex-turn-state", response_turn_state} | response_headers]
          )
        end

      upstream = start_upstream(upstream_mode)
      setup = gateway_setup(upstream)

      expected_models_etag =
        if stream? do
          models_response =
            conn
            |> recycle()
            |> auth(setup)
            |> get("/backend-api/codex/models")

          assert [models_etag] = get_resp_header(models_response, "etag")
          models_etag
        end

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(path, %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic native response-control request"),
          "stream" => stream?
        })

      assert_native_response_controls!(response)
      assert get_resp_header(response, "etag") == []
      refute "hostile-upstream-request-id" in get_resp_header(response, "x-request-id")
      assert get_resp_header(response, "x-unknown-control") == []

      if stream? do
        assert get_resp_header(response, "x-models-etag") == [expected_models_etag]
        assert get_resp_header(response, "cache-control") == ["no-cache"]
        assert ["text/event-stream" <> _suffix] = get_resp_header(response, "content-type")

        relayed_events =
          response.resp_body
          |> String.split("\n\n", trim: true)
          |> Enum.map(&SSEParser.stream_block_event/1)
          |> Enum.filter(fn {event_type, _decoded} -> event_type in ["response.metadata", "response.completed"] end)

        assert relayed_events == stream_events
      else
        assert get_resp_header(response, "x-models-etag") == []
        assert ["application/json" <> _suffix] = get_resp_header(response, "content-type")
        assert json_response(response, 200) == body
      end

      assert get_resp_header(response, "x-codex-turn-state") == [response_turn_state]
      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.path == "/backend-api/codex/responses"
    end
  end

  @tag :client_metadata
  test "native Responses controls fail closed for malformed upstream values", %{conn: conn} do
    oversized_value = String.duplicate("m", 1_025)

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{"id" => "resp_malformed_native_response_controls"},
          [
            {"openai-model", ""},
            {"x-reasoning-included", "present"},
            {"x-codex-safety-buffering-faster-model", oversized_value}
          ]
        )
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic malformed response-control request")
      })

    assert %{"id" => "resp_malformed_native_response_controls"} = json_response(response, 200)
    assert get_resp_header(response, "openai-model") == []
    assert get_resp_header(response, "x-reasoning-included") == ["true"]
    assert get_resp_header(response, "x-codex-safety-buffering-enabled") == []
    assert get_resp_header(response, "x-codex-safety-buffering-faster-model") == []
  end

  @tag :client_metadata
  test "response controls stay absent from compact public chat usage unauthenticated and unrelated routes",
       %{conn: conn} do
    response_headers = [
      {"openai-model", "excluded-provider-model"},
      {"x-reasoning-included", "excluded-reasoning"},
      {"x-codex-safety-buffering-enabled", "excluded-safety"},
      {"x-codex-safety-buffering-faster-model", "excluded-fast-model"},
      {"x-models-etag", "excluded-provider-etag"}
    ]

    for path <- [
          "/backend-api/codex/responses/compact",
          "/backend-api/codex/v1/responses/compact"
        ] do
      compact_upstream =
        start_upstream(
          FakeUpstream.json_response_with_headers(
            %{"object" => "response.compaction"},
            response_headers
          )
        )

      compact_setup = gateway_setup(compact_upstream, compact?: true)

      compact_response =
        conn
        |> recycle()
        |> auth(compact_setup)
        |> post(path, %{
          "model" => compact_setup.model.exposed_model_id,
          "input" => native_text_input("synthetic excluded compact request")
        })

      assert %{"object" => "response.compaction"} = json_response(compact_response, 200)
      refute_native_response_controls!(compact_response)
      assert get_resp_header(compact_response, "x-models-etag") == []
    end

    public_upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "id" => "resp_excluded_public_controls",
            "object" => "response",
            "status" => "completed",
            "output" => []
          },
          response_headers
        )
      )

    public_setup = gateway_setup(public_upstream)

    public_response =
      conn
      |> recycle()
      |> auth(public_setup)
      |> post("/v1/responses", %{
        "model" => public_setup.model.exposed_model_id,
        "input" => "synthetic excluded public request"
      })

    assert %{"id" => "resp_excluded_public_controls"} = json_response(public_response, 200)
    refute_native_response_controls!(public_response)
    assert get_resp_header(public_response, "x-models-etag") == []

    public_stream_upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_excluded_public_stream_controls",
                 "status" => "completed",
                 "output" => [],
                 "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
               }
             }}
          ],
          headers: response_headers
        )
      )

    public_stream_setup = gateway_setup(public_stream_upstream)

    public_stream_response =
      conn
      |> recycle()
      |> auth(public_stream_setup)
      |> post("/v1/responses", %{
        "model" => public_stream_setup.model.exposed_model_id,
        "input" => "synthetic excluded public stream request",
        "stream" => true
      })

    assert public_stream_response.status == 200
    assert public_stream_response.resp_body =~ "resp_excluded_public_stream_controls"
    refute_native_response_controls!(public_stream_response)
    assert get_resp_header(public_stream_response, "x-models-etag") == []

    chat_upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_excluded_chat_controls",
                 "status" => "completed",
                 "output" => [],
                 "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
               }
             }}
          ],
          headers: response_headers
        )
      )

    chat_setup = gateway_setup(chat_upstream)

    chat_response =
      conn
      |> recycle()
      |> auth(chat_setup)
      |> post("/backend-api/codex/v1/chat/completions", %{
        "model" => chat_setup.model.exposed_model_id,
        "messages" => [%{"role" => "user", "content" => "synthetic excluded chat request"}]
      })

    assert %{"id" => "resp_excluded_chat_controls"} = json_response(chat_response, 200)
    refute_native_response_controls!(chat_response)
    assert get_resp_header(chat_response, "x-models-etag") == []

    public_chat_response =
      conn
      |> recycle()
      |> auth(chat_setup)
      |> post("/v1/chat/completions", %{
        "model" => chat_setup.model.exposed_model_id,
        "messages" => [%{"role" => "user", "content" => "synthetic excluded public chat"}]
      })

    assert %{"id" => "resp_excluded_chat_controls"} = json_response(public_chat_response, 200)
    refute_native_response_controls!(public_chat_response)
    assert get_resp_header(public_chat_response, "x-models-etag") == []

    usage_response =
      conn
      |> recycle()
      |> auth(chat_setup)
      |> get("/api/codex/usage")

    assert %{"plan_type" => _plan_type} = json_response(usage_response, 200)
    refute_native_response_controls!(usage_response)
    assert get_resp_header(usage_response, "x-models-etag") == []

    models_response =
      conn
      |> recycle()
      |> auth(chat_setup)
      |> get("/backend-api/codex/models")

    assert %{"models" => [_model]} = json_response(models_response, 200)
    refute_native_response_controls!(models_response)
    assert get_resp_header(models_response, "x-models-etag") == []

    unauthenticated_upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{"id" => "resp_must_not_dispatch_response_controls"},
          response_headers
        )
      )

    unauthenticated_setup = gateway_setup(unauthenticated_upstream)

    for path <- ["/backend-api/codex/responses", "/backend-api/codex/v1/responses"] do
      unauthenticated_response =
        conn
        |> recycle()
        |> post(path, %{
          "model" => unauthenticated_setup.model.exposed_model_id,
          "input" => native_text_input("synthetic unauthenticated response-control request")
        })

      assert %{"error" => %{"code" => "api_key_missing"}} =
               json_response(unauthenticated_response, 401)

      refute_native_response_controls!(unauthenticated_response)
      assert get_resp_header(unauthenticated_response, "x-models-etag") == []
    end

    assert FakeUpstream.count(unauthenticated_upstream) == 0
  end

  @tag :client_metadata
  test "backend Responses SSE aliases ignore upstream ETag headers and emit the exact predispatch models ETag",
       %{conn: conn} do
    for {alias_path, response_id} <- [
          {"/backend-api/codex/responses", "resp_backend_models_etag"},
          {"/backend-api/codex/v1/responses", "resp_backend_v1_models_etag"}
        ] do
      upstream =
        start_upstream(
          FakeUpstream.sse_stream(
            [
              {"response.completed",
               %{
                 "type" => "response.completed",
                 "response" => %{
                   "id" => response_id,
                   "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
                 }
               }}
            ],
            headers: [
              {"etag", "upstream-standard-etag-must-not-relay"},
              {"x-models-etag", "upstream-models-etag-must-not-relay"}
            ]
          )
        )

      setup = gateway_setup(upstream)

      models_conn =
        conn
        |> recycle()
        |> auth(setup)
        |> get("/backend-api/codex/models")

      assert [models_etag] = get_resp_header(models_conn, "etag")

      stream_conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post(alias_path, %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic backend catalog token request"),
          "stream" => true
        })

      assert get_resp_header(stream_conn, "x-models-etag") == [models_etag]
      assert get_resp_header(stream_conn, "etag") == []
      assert get_resp_header(stream_conn, "cache-control") == ["no-cache"]
      assert ["text/event-stream" <> _suffix] = get_resp_header(stream_conn, "content-type")
      assert stream_conn.resp_body =~ response_id
      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.path == "/backend-api/codex/responses"
    end
  end

  test "non-SSE backend routes never expose catalog or upstream ETag headers", %{conn: conn} do
    cases = [
      {"/backend-api/codex/responses", false, %{"id" => "resp_json_etag_exclusion"}},
      {"/backend-api/codex/v1/responses", false, %{"id" => "resp_v1_json_etag_exclusion"}},
      {"/backend-api/codex/responses/compact", true, %{"object" => "response.compaction"}},
      {"/backend-api/codex/v1/responses/compact", true, %{"object" => "response.compaction"}}
    ]

    for {endpoint, compact?, response_body} <- cases do
      upstream =
        start_upstream(
          FakeUpstream.json_response_with_headers(
            response_body,
            [
              {"etag", "upstream-standard-etag-must-not-relay"},
              {"x-models-etag", "upstream-models-etag-must-not-relay"}
            ]
          )
        )

      setup = gateway_setup(upstream, compact?: compact?)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(endpoint, %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic excluded catalog header request"),
          "stream" => false
        })

      assert response.status == 200
      assert get_resp_header(response, "etag") == []
      assert get_resp_header(response, "x-models-etag") == []
    end
  end

  @tag :client_metadata
  test "POST /backend-api/codex/responses forwards and relays x-codex-turn-state for streaming responses",
       %{conn: conn} do
    request_turn_state = "backend-stream-turn-state-#{System.unique_integer([:positive])}"
    response_turn_state = "upstream-stream-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_backend_stream_turn_state",
                 "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
               }
             }}
          ],
          headers: [{"x-codex-turn-state", response_turn_state}]
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic streaming turn-state relay request"),
        "stream" => true
      })

    assert get_resp_header(conn, "x-codex-turn-state") == [response_turn_state]
    assert [_models_etag] = get_resp_header(conn, "x-models-etag")
    assert conn.resp_body =~ "event: response.completed\n"
    assert conn.resp_body =~ "resp_backend_stream_turn_state"
    assert conn.resp_body =~ "data: [DONE]\n\n"

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert Map.new(captured.headers)["x-codex-turn-state"] == request_turn_state

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  test "backend Responses SSE retry retains the original predispatch models ETag", %{conn: conn} do
    {setup, failing_upstream, success_upstream} =
      stream_retry_setup(first_event_terminal_sse("response.failed", "server_error"))

    models_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> get("/backend-api/codex/models")

    assert [models_etag] = get_resp_header(models_conn, "etag")

    stream_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("x-request-id", deterministic_rotation_seed(2, 0))
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic retry catalog token request"),
        "stream" => true
      })

    assert get_resp_header(stream_conn, "x-models-etag") == [models_etag]
    assert FakeUpstream.count(failing_upstream) == 1
    assert FakeUpstream.count(success_upstream) == 1
    assert stream_conn.resp_body =~ "resp_stream_retry_success"
  end

  test "POST /backend-api/codex/responses does not synthesize public terminal events for raw backend stream closes",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "backend-visible-before-close"}}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic backend interrupted stream request"),
        "stream" => true
      })

    assert conn.status == 200
    assert conn.resp_body =~ "backend-visible-before-close"
    refute conn.resp_body =~ "event: response.failed"
    refute conn.resp_body =~ "upstream_stream_error"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_sse"
    assert request.status == "succeeded"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
  end

  @tag :encrypted_function_args
  test "POST /backend-api/codex/responses preserves encrypted function-call args in raw SSE", %{
    conn: conn
  } do
    item = %{
      "type" => "function_call",
      "call_id" => "call_backend_encrypted_args",
      "name" => "lookup_fixture",
      "arguments" => "{}",
      "encrypted_function_args" => []
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.output_item.done", %{"type" => "response.output_item.done", "item" => item}},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_backend_encrypted_args",
               "status" => "completed",
               "output" => [item],
               "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic native encrypted-args relay"),
        "stream" => true
      })

    assert response.status == 200

    events =
      response.resp_body
      |> String.split("\n\n", trim: true)
      |> Enum.map(&SSEParser.stream_block_event/1)

    assert {"response.output_item.done", %{"item" => output_item_done}} =
             Enum.find(events, fn {event_type, _decoded} ->
               event_type == "response.output_item.done"
             end)

    assert Map.fetch(output_item_done, "encrypted_function_args") == {:ok, []}

    assert {"response.completed", %{"response" => %{"output" => [completed_item]}}} =
             Enum.find(events, fn {event_type, _decoded} -> event_type == "response.completed" end)

    assert Map.fetch(completed_item, "encrypted_function_args") == {:ok, []}
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
  end

  test "POST /backend-api/codex/responses relays stream safety-buffering metadata without persisting it",
       %{conn: conn} do
    safety_buffering = %{
      "model" => "safety-buffering-model-sentinel",
      "use_cases" => ["cyber"],
      "reasons" => ["user-risk-sentinel"]
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.output_text.delta",
           %{
             "type" => "response.output_text.delta",
             "delta" => "visible synthetic safety-buffered text",
             "safety_buffering" => safety_buffering
           }},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_backend_stream_safety_buffering",
               "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic streaming safety-buffering relay request"),
        "stream" => true
      })

    assert conn.resp_body =~ "event: response.output_text.delta\n"
    assert conn.resp_body =~ ~s("safety_buffering":)
    assert conn.resp_body =~ "safety-buffering-model-sentinel"
    assert conn.resp_body =~ "user-risk-sentinel"
    assert conn.resp_body =~ "data: [DONE]\n\n"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})
    refute metadata_text =~ "safety-buffering-model-sentinel"
    refute metadata_text =~ "user-risk-sentinel"
  end

  test "POST /backend-api/codex/responses/compact keeps opencode continuity headers local without forwarding",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, compact?: true)
    session_id_header = "compact-session-id-#{System.unique_integer([:positive])}"
    x_session_id_header = "compact-x-session-id-#{System.unique_integer([:positive])}"
    affinity_header = "compact-session-affinity-#{System.unique_integer([:positive])}"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("x-codex-session-id", " ")
      |> put_req_header("session-id", session_id_header)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact session-id continuity fixture")
      })

    second_conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("session-id", " ")
      |> put_req_header("x-session-id", x_session_id_header)
      |> put_req_header("x-session-affinity", "compact-lower-priority-affinity")
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact x-session-id continuity fixture")
      })

    third_conn =
      build_conn()
      |> auth(setup)
      |> put_req_header("session-id", " ")
      |> put_req_header("x-session-id", " ")
      |> put_req_header("x-session-affinity", affinity_header)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact affinity continuity fixture")
      })

    assert %{"object" => "response.compaction"} = json_response(first_conn, 200)
    assert %{"object" => "response.compaction"} = json_response(second_conn, 200)
    assert %{"object" => "response.compaction"} = json_response(third_conn, 200)

    assert %CodexSession{} =
             session_id_session = Repo.get_by(CodexSession, session_key: session_id_header)

    assert %CodexSession{} =
             x_session_id_session = Repo.get_by(CodexSession, session_key: x_session_id_header)

    assert %CodexSession{} =
             affinity_session = Repo.get_by(CodexSession, session_key: affinity_header)

    refute Repo.get_by(CodexSession, session_key: "compact-lower-priority-affinity")

    requests =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert Enum.map(requests, & &1.request_metadata["codex_session_id"]) == [
             session_id_session.id,
             x_session_id_session.id,
             affinity_session.id
           ]

    assert Enum.map(requests, & &1.request_metadata["codex_session_key"]) == [
             session_id_header,
             x_session_id_header,
             affinity_header
           ]

    assert [first_upstream_request, second_upstream_request, third_upstream_request] =
             FakeUpstream.requests(upstream)

    for {captured, forwarded_session_id} <-
          Enum.zip(
            [first_upstream_request, second_upstream_request, third_upstream_request],
            [
              session_id_header,
              continuity_alias_session_id(setup, x_session_id_header),
              continuity_alias_session_id(setup, affinity_header)
            ]
          ) do
      assert captured.path == "/backend-api/codex/responses/compact"
      captured_headers = Map.new(captured.headers)

      # Only a non-blank client session-id is forwarded as the provider's
      # sticky-routing key; blank values and Pooler-local headers stay local,
      # and a Pooler-local alias reaches the provider only as its scoped digest
      # (findings#206 row 206-606).
      assert Map.get(captured_headers, "session-id") == forwarded_session_id
      refute Map.has_key?(captured_headers, "x-session-id")
      refute Map.has_key?(captured_headers, "x-session-affinity")
    end
  end

  test "POST /backend-api/codex/v1/responses/compact proxies to canonical compact path", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, compact?: true)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", "v1-compact-turn-state")
      |> auth(setup)
      |> post("/backend-api/codex/v1/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact through v1 alias")
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert get_resp_header(conn, "x-models-etag") == []
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.transport == "http_compact_json"
    assert request.status == "succeeded"
  end

  test "POST /backend-api/codex/responses/compact accepts large raw JSON bodies", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 8, "output_tokens" => 2, "total_tokens" => 10}
        })
      )

    setup = gateway_setup(upstream, compact?: true)
    large_entry = String.duplicate("a", 8_100_000)

    body =
      CodexPooler.JSON.encode!(%{
        "model" => setup.model.exposed_model_id,
        "input" => large_entry
      })

    assert byte_size(body) > 8_000_000
    assert byte_size(body) < OperationalSettings.current().max_decompressed_body_bytes

    conn =
      conn
      |> put_req_header("content-type", "application/json")
      |> put_req_header("x-codex-turn-state", "compact-large-turn-state")
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", body)

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert byte_size(captured.json["input"]) == byte_size(large_entry)
  end

  test "POST /backend-api/codex/responses/compact finalizes upstream demand failures", %{
    conn: conn
  } do
    request_turn_state = "compact-failure-turn-state-#{System.unique_integer([:positive])}"

    response_turn_state =
      "compact-failure-response-turn-state-#{System.unique_integer([:positive])}"

    upstream =
      start_upstream(
        FakeUpstream.json_response_with_headers(
          %{
            "error" => %{
              "code" => "rate_limit_exceeded",
              "message" => "We're currently experiencing high demand, which may cause temporary errors."
            }
          },
          [{"x-codex-turn-state", response_turn_state}],
          429
        )
      )

    setup = gateway_setup(upstream, compact?: true)

    conn =
      conn
      |> put_req_header("x-codex-turn-state", request_turn_state)
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact failure")
      })

    assert %{"error" => %{"code" => "rate_limit_exceeded"}} = json_response(conn, 429)
    assert get_resp_header(conn, "x-codex-turn-state") == [response_turn_state]

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert Map.new(captured.headers)["x-codex-turn-state"] == request_turn_state

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.transport == "http_compact_json"
    assert request.status == "failed"
    assert request.response_status_code == 429
    assert request.last_error_code == "upstream_rate_limited"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.upstream_status_code == 429
    assert attempt.network_error_code == "upstream_rate_limited"

    assert [turn] = Repo.all(from(t in CodexTurn, where: t.request_id == ^request.id))
    assert turn.transport_kind == "http_json"
    assert turn.status == "failed"

    assert_turn_state_not_persisted!(setup, request_turn_state)
    assert_turn_state_not_persisted!(setup, response_turn_state)
  end

  test "POST /backend-api/codex/responses/compact proxies without explicit compact metadata", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 1, "total_tokens" => 4}
        })
      )

    setup = gateway_setup(upstream, compact?: false)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses/compact", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("compact")
      })

    assert %{"object" => "response.compaction"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"
    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses/compact"
    assert request.transport == "http_compact_json"
    assert request.status == "succeeded"
  end

  @tag :lineage_metadata_forwarding
  test "POST /backend-api/codex/responses/compact forwards approved lineage metadata headers and redacts metadata",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_compact_lineage_headers",
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
      )

    setup = gateway_setup(upstream, compact?: true)
    metadata = lineage_metadata_fixture("forked-thread-compact-compact-canonical")

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses/compact",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic compact lineage forwarding request")
        },
        lineage_request_headers(metadata)
      )

    assert %{"object" => "response.compaction"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"

    captured_headers = Map.new(captured.headers)

    assert Map.take(captured_headers, approved_lineage_header_names()) == %{
             "x-codex-turn-metadata" => metadata.turn_metadata,
             "x-codex-window-id" => metadata.window_id,
             "x-codex-parent-thread-id" => metadata.parent_thread_id,
             "x-openai-subagent" => metadata.subagent,
             "x-openai-memgen-request" => metadata.memgen_request,
             "x-codex-guardian" => metadata.guardian,
             "x-codex-inference-call-id" => metadata.inference_call_id,
             "session-id" => "lineage-session-id",
             "thread-id" => "lineage-thread-id",
             "x-client-request-id" => "lineage-thread-id"
           }

    assert_approved_lineage_headers_forwarded!(captured, metadata)
    assert_disallowed_client_headers_not_forwarded!(captured, setup)
    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  test "POST /backend-api/codex/responses/compact sends trusted Responses Lite marker from selected model metadata",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
        })
      )

    setup =
      upstream
      |> gateway_setup(compact?: true)
      |> put_setup_model_source_metadata!(%{"use_responses_lite" => true})

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/responses/compact",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic compact Responses Lite marker request")
        },
        [{"x-openai-internal-unapproved", "client-internal-spoof"}]
      )

    assert %{"object" => "response.compaction"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    captured_headers = Map.new(captured.headers)

    assert captured_headers["x-openai-internal-codex-responses-lite"] == "true"
    refute Map.has_key?(captured_headers, "x-openai-internal-unapproved")
  end

  @tag :lineage_metadata_forwarding
  test "POST /backend-api/codex/v1/responses/compact forwards approved lineage metadata with trusted Codex identity",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_backend_v1_compact_lineage_headers",
          "object" => "response.compaction",
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, compact?: true)
    metadata = lineage_metadata_fixture("forked-thread-compact-compact-alias")

    conn =
      conn
      |> auth(setup)
      |> post_json_runtime_with_headers(
        "/backend-api/codex/v1/responses/compact",
        %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("synthetic alias compact lineage forwarding request")
        },
        lineage_request_headers(metadata)
      )

    assert %{"object" => "response.compaction"} = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses/compact"

    captured_headers = Map.new(captured.headers)

    assert Map.take(captured_headers, approved_lineage_header_names()) == %{
             "x-codex-turn-metadata" => metadata.turn_metadata,
             "x-codex-window-id" => metadata.window_id,
             "x-codex-parent-thread-id" => metadata.parent_thread_id,
             "x-openai-subagent" => metadata.subagent,
             "x-openai-memgen-request" => metadata.memgen_request,
             "x-codex-guardian" => metadata.guardian,
             "x-codex-inference-call-id" => metadata.inference_call_id,
             "session-id" => "lineage-session-id",
             "thread-id" => "lineage-thread-id",
             "x-client-request-id" => "lineage-thread-id"
           }

    assert_approved_lineage_headers_forwarded!(captured, metadata)
    assert_disallowed_client_headers_not_forwarded!(captured, setup)
    assert_lineage_metadata_not_persisted!(setup, metadata)
  end

  test "POST /backend-api/codex/responses includes weekly-only probe candidates beside precise candidates",
       %{conn: conn} do
    precise_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_precise_candidate",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    weekly_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_weekly_candidate",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(precise_upstream)

    weekly =
      gateway_upstream(setup.pool, weekly_upstream, "upstream-token-weekly", compact?: false)

    prime_weekly_probe_quota!(weekly.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, weekly.assignment])
      )

    request_id =
      seed_preferring_assignment(
        [setup.assignment.id, weekly.assignment.id],
        weekly.assignment.id
      )

    conn =
      conn
      |> put_req_header("x-request-id", request_id)
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("route weekly probe quota")
      })

    assert %{"id" => "resp_weekly_candidate"} = json_response(conn, 200)
    assert FakeUpstream.count(precise_upstream) == 0
    assert FakeUpstream.count(weekly_upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "eligible_candidate_count"]) == 2
    assert get_in(request.request_metadata, ["quota_decision", "precise_candidate_count"]) == 1

    assert get_in(request.request_metadata, ["quota_decision", "weekly_probe_candidate_count"]) ==
             1
  end

  test "POST /backend-api/codex/responses allows weekly-only probe fallback when no precise candidate exists",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_weekly_probe_only",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, quota?: false)
    prime_weekly_probe_quota!(setup.identity)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("weekly probe fallback")
      })

    assert %{"id" => "resp_weekly_probe_only"} = json_response(conn, 200)
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) ==
             "weekly_only_probe"
  end

  for days <- [30, 31] do
    @tag :monthly_duration
    test "reconciles a #{days}-day primary before ordinary generation", %{conn: conn} do
      days = unquote(days)
      minutes = days * 1440
      primary = %{"used_percent" => 25, "limit_window_seconds" => minutes * 60, "reset_at" => System.system_time(:second) + 3600}
      usage = %{"rate_limit" => %{"allowed" => true, "limit_reached" => false, "primary_window" => primary}}
      upstream = start_windowless_lifecycle_upstream(usage, "resp_duration")
      setup = gateway_setup(upstream, quota?: false)
      assert {:ok, identity} = PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)
      assert [%{window_minutes: ^minutes, source: "codex_usage_api", reset_at: %DateTime{}}] = QuotaWindows.list_quota_windows(identity)
      assert Enum.map(FakeUpstream.requests(upstream), &{&1.method, &1.path}) == [{"GET", "/backend-api/wham/usage"}, {"GET", "/backend-api/codex/usage"}]
      response = conn |> auth(setup) |> post("/backend-api/codex/responses", %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic")})

      if days == 30 do
        assert %{"id" => "resp_duration"} = json_response(response, 200)
        assert model_dispatch_count(upstream) == 1
      else
        assert %{"error" => %{"code" => "quota_evidence_unavailable"}} = json_response(response, 503)
        assert model_dispatch_count(upstream) == 0
      end
    end
  end

  test "POST /backend-api/codex/responses routes monthly-only account primary quota evidence",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_monthly_primary_only",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream, quota?: false)

    assert {:ok, [_monthly]} =
             QuotaWindows.upsert_quota_windows(setup.identity, [
               monthly_only_account_primary_quota_window_attrs()
             ])

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("monthly account primary only")
      })

    assert %{"id" => "resp_monthly_primary_only"} = json_response(conn, 200)
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "precise_candidate_count"]) == 1
    refute inspect(request.request_metadata) =~ "quota_account_primary_missing"
  end

  test "POST /backend-api/codex/responses reconciles affirmative flags into a settled windowless route",
       %{conn: conn} do
    payload = %{
      "plan_type" => "sample_flags_plan",
      "rate_limit" => %{
        "allowed" => true,
        "limit_reached" => false,
        "primary_window" => nil,
        "secondary_window" => nil
      }
    }

    assert_windowless_backend_lifecycle!(conn, payload,
      response_id: "resp_windowless_flags",
      forbidden_values: ["sample_flags_plan", "limit_reached"]
    )
  end

  test "POST /backend-api/codex/responses refuses unqualified windowless credits before dispatch",
       %{conn: conn} do
    payload = %{
      "plan_type" => "sample_credits_plan",
      "credits" => %{"has_credits" => true, "unlimited" => false}
    }

    upstream = start_windowless_lifecycle_upstream(payload, "resp_windowless_credits_must_not_dispatch")
    setup = gateway_setup(upstream, quota?: false)
    assert {:ok, _identity} = PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    response = conn |> auth(setup) |> post("/backend-api/codex/responses", %{"model" => setup.model.exposed_model_id, "input" => native_text_input("synthetic unqualified credit request")})
    assert response.status == 503
    assert model_dispatch_count(upstream) == 0
    assert Repo.aggregate(from(attempt in Attempt, where: attempt.upstream_identity_id == ^setup.identity.id), :count) == 0
  end

  test "POST /backend-api/codex/responses rejects blocked and unknown no-window observations before dispatch",
       %{conn: conn} do
    cases = [
      {%{
         "plan_type" => "sample_blocked_plan",
         "rate_limit" => %{"allowed" => false, "limit_reached" => true}
       }, "quota_exhausted", "upstream quota is exhausted until its reset time"},
      {%{
         "plan_type" => "sample_unknown_plan",
         "rate_limit" => %{"allowed" => true, "limit_reached" => true}
       }, "quota_evidence_unavailable", "no upstream account has fresh reset-bearing quota evidence for this model"},
      {%{
         "plan_type" => "sample_malformed_additional_plan",
         "rate_limit" => %{"allowed" => true, "limit_reached" => false},
         "additional_rate_limits" => [
           %{
             "limit_name" => "Sample model",
             "metered_feature" => "sample_model",
             "rate_limit" => %{
               "allowed" => true,
               "limit_reached" => false,
               "primary_window" => "malformed"
             }
           }
         ]
       }, "quota_evidence_unavailable", "no upstream account has fresh reset-bearing quota evidence for this model"},
      {%{
         "plan_type" => "sample_blocked_additional_plan",
         "rate_limit" => %{"allowed" => true, "limit_reached" => false},
         "additional_rate_limits" => [
           %{
             "limit_name" => "Sample model",
             "metered_feature" => "sample_model",
             "rate_limit" => %{"allowed" => false, "limit_reached" => true}
           }
         ]
       }, "quota_evidence_unavailable", "no upstream account has fresh reset-bearing quota evidence for this model"}
    ]

    Enum.each(cases, fn {usage_payload, code, message} ->
      upstream = start_windowless_lifecycle_upstream(usage_payload, "resp_must_not_dispatch")
      setup = gateway_setup(upstream, quota?: false)

      assert {:ok, _identity} =
               PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("negative windowless routing fixture")
        })

      assert %{"error" => %{"code" => ^code, "message" => ^message}} =
               json_response(conn, 503)

      assert model_dispatch_count(upstream) == 0
      assert Repo.aggregate(Attempt, :count) == 0

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "rejected"
      assert request.last_error_code == code

      metadata_text = inspect(request.request_metadata)
      refute metadata_text =~ usage_payload["plan_type"]
      refute metadata_text =~ "limit_reached"
      refute metadata_text =~ setup.identity.chatgpt_account_id
      refute metadata_text =~ "negative windowless routing fixture"
    end)
  end

  test "POST /backend-api/codex/responses rejects scalar additional collections without dispatch",
       %{conn: conn} do
    Enum.each(["account", 42, %{"unexpected" => "map"}], fn malformed ->
      usage_payload = %{
        "plan_type" => "sample_scalar_additional_plan",
        "rate_limit" => %{"allowed" => true, "limit_reached" => false},
        "additional_rate_limits" => malformed
      }

      upstream = start_windowless_lifecycle_upstream(usage_payload, "resp_must_not_dispatch")
      setup = gateway_setup(upstream, quota?: false)

      assert {:ok, _identity} =
               PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

      snapshot =
        setup.identity
        |> Repo.reload!()
        |> Map.fetch!(:metadata)
        |> Map.fetch!(AccountAvailabilityStore.metadata_key())

      assert snapshot["state"] == "unknown"
      assert QuotaWindows.list_quota_windows(setup.identity) == []

      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("malformed additional collection")
        })

      assert %{"error" => %{"code" => "quota_evidence_unavailable"}} =
               json_response(conn, 503)

      assert model_dispatch_count(upstream) == 0
      assert Repo.aggregate(Attempt, :count) == 0
    end)
  end

  for field <- ~w(limit_window_seconds reset_after_seconds reset_at), mutation <- [:missing, :wrong_type], scope <- [:account, :additional] do
    @tag window_field: field, window_mutation: mutation, window_scope: scope
    test "POST /backend-api/codex/responses rejects #{scope} window #{field} #{mutation} before dispatch", %{conn: conn, window_field: field, window_mutation: mutation, window_scope: scope} do
      valid_window = %{
        "used_percent" => 25,
        "limit_window_seconds" => 18_000,
        "reset_after_seconds" => 3_600,
        "reset_at" => DateTime.utc_now() |> DateTime.add(3_600, :second) |> DateTime.to_unix()
      }

      window =
        case mutation do
          :missing -> Map.delete(valid_window, field)
          :wrong_type -> Map.put(valid_window, field, "invalid")
        end

      usage_payload =
        case scope do
          :account ->
            %{
              "plan_type" => "sample_malformed_account_window",
              "rate_limit" => %{
                "allowed" => true,
                "limit_reached" => false,
                "primary_window" => window
              }
            }

          :additional ->
            %{
              "plan_type" => "sample_malformed_additional_window",
              "rate_limit" => %{"allowed" => true, "limit_reached" => false},
              "additional_rate_limits" => [
                %{
                  "limit_name" => "Sample model",
                  "metered_feature" => "sample_model",
                  "rate_limit" => %{
                    "allowed" => true,
                    "limit_reached" => false,
                    "primary_window" => window
                  }
                }
              ]
            }
        end

      upstream = start_windowless_lifecycle_upstream(usage_payload, "resp_must_not_dispatch")
      setup = gateway_setup(upstream, quota?: false)

      assert {:ok, _identity} =
               PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("malformed selected window")
        })

      assert %{"error" => %{"code" => "quota_evidence_unavailable"}} =
               json_response(conn, 503)

      assert model_dispatch_count(upstream) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      assert QuotaWindows.list_quota_windows(setup.identity) == []
    end
  end

  test "POST /backend-api/codex/responses invalidates a positive snapshot after credential rotation",
       %{conn: conn} do
    usage_payload = %{
      "plan_type" => "sample_rotation_plan",
      "rate_limit" => %{"allowed" => true, "limit_reached" => false}
    }

    upstream = start_windowless_lifecycle_upstream(usage_payload, "resp_rotation_must_not_run")
    setup = gateway_setup(upstream, quota?: false)

    assert {:ok, refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    rotated_identity =
      refreshed_identity
      |> Ecto.Changeset.change(metadata: CredentialFencing.advance_credential_epoch(refreshed_identity))
      |> Repo.update!()

    assert get_in(rotated_identity.metadata, ["credential_epoch"]) == 2

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("rotated credential must not use stale availability")
      })

    assert %{
             "error" => %{
               "code" => "quota_evidence_unavailable",
               "message" => "no upstream account has fresh reset-bearing quota evidence for this model"
             }
           } = json_response(conn, 503)

    assert model_dispatch_count(upstream) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "POST /backend-api/codex/responses persists false credits as unknown after availability",
       %{conn: conn} do
    available = %{
      "plan_type" => "sample_available_plan",
      "rate_limit" => %{"allowed" => true, "limit_reached" => false}
    }

    no_proof = %{
      "plan_type" => "sample_no_proof_plan",
      "credits" => %{"has_credits" => false, "unlimited" => false}
    }

    upstream = start_windowless_lifecycle_upstream(available, "resp_no_proof_must_not_run")
    setup = gateway_setup(upstream, quota?: false)

    assert {:ok, available_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    FakeUpstream.set_mode(
      upstream,
      windowless_lifecycle_mode(no_proof, "resp_no_proof_must_not_run")
    )

    assert {:ok, unknown_identity} =
             PoolReconciliation.refresh_quota_from_usage(available_identity, setup.assignment)

    assert get_in(Repo.reload!(unknown_identity).metadata, [
             AccountAvailabilityStore.metadata_key(),
             "state"
           ]) == "unknown"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("no proof must fail closed")
      })

    assert %{"error" => %{"code" => "quota_evidence_unavailable"}} =
             json_response(conn, 503)

    assert model_dispatch_count(upstream) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "POST /backend-api/codex/responses scopes exhausted model aliases before dispatch",
       %{conn: conn} do
    cases = [
      {:model, "gpt-test-model", "provider-gpt-test-model", 429, 0},
      {:upstream_model, nil, "provider-gpt-test-model", 429, 0},
      {:model, "unrelated-model", "unrelated-upstream", 200, 1}
    ]

    Enum.each(cases, fn {scope, model, upstream_model, status, dispatch_count} ->
      usage_payload = %{
        "plan_type" => "sample_model_scope_plan",
        "rate_limit" => %{"allowed" => true, "limit_reached" => false}
      }

      upstream =
        start_windowless_lifecycle_upstream(usage_payload, "resp_model_scope_windowless")

      setup = gateway_setup(upstream, quota?: false)

      assert {:ok, identity} =
               PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

      assert {:ok, [_window]} =
               QuotaWindows.upsert_quota_windows(identity, [
                 model_quota_window_attrs(setup.model, "primary", %{
                   quota_scope: Atom.to_string(scope),
                   model: model,
                   upstream_model: upstream_model,
                   used_percent: Decimal.new("100")
                 })
               ])

      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("model alias scope fixture")
        })

      if status == 200 do
        assert %{"id" => "resp_model_scope_windowless"} = json_response(conn, 200)
      else
        # The model-scoped window is exhausted with a known reset, so the
        # sole candidate answers the terminal usage limit (findings#206 row
        # 206-508).
        assert %{"error" => %{"code" => "quota_exhausted", "type" => "usage_limit_reached"}} = json_response(conn, status)
      end

      assert model_dispatch_count(upstream) == dispatch_count

      attempts =
        Repo.aggregate(
          from(a in Attempt,
            join: r in Request,
            on: r.id == a.request_id,
            where: r.pool_id == ^setup.pool.id
          ),
          :count
        )

      assert attempts == dispatch_count
    end)
  end

  test "POST /backend-api/codex/responses ignores future raw rows and rejects retained resetless sources",
       %{conn: conn} do
    scenarios = [
      {"codex_response_headers", DateTime.utc_now() |> DateTime.add(1, :hour), 200},
      {"codex_response_headers", DateTime.utc_now(), 503},
      {"codex_rate_limit_event", DateTime.utc_now(), 503},
      {"codex_rate_limit_error", DateTime.utc_now(), 503},
      {"local_reconciliation", DateTime.utc_now(), 503}
    ]

    Enum.each(scenarios, fn {source, observed_at, status} ->
      usage_payload = %{
        "plan_type" => "sample_source_plan",
        "rate_limit" => %{"allowed" => true, "limit_reached" => false}
      }

      upstream = start_windowless_lifecycle_upstream(usage_payload, "resp_source_windowless")
      setup = gateway_setup(upstream, quota?: false)

      assert {:ok, identity} =
               PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

      assert {:ok, [_window]} =
               QuotaWindows.upsert_quota_windows(identity, [
                 primary_quota_window_attrs(%{
                   source: source,
                   reset_at: nil,
                   observed_at: DateTime.truncate(observed_at, :microsecond),
                   last_sync_at: DateTime.truncate(observed_at, :microsecond)
                 })
               ])

      conn =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/backend-api/codex/responses", %{
          "model" => setup.model.exposed_model_id,
          "input" => native_text_input("retained source fixture")
        })

      if status == 200 do
        assert %{"id" => "resp_source_windowless"} = json_response(conn, 200)
        assert model_dispatch_count(upstream) == 1
      else
        assert %{"error" => %{"code" => "quota_evidence_unavailable"}} =
                 json_response(conn, 503)

        assert model_dispatch_count(upstream) == 0
      end
    end)
  end

  test "POST /backend-api/codex/responses reverses ordinary and windowless provider evidence",
       %{conn: conn} do
    available_payload = %{
      "plan_type" => "sample_transition_plan",
      "rate_limit" => %{"allowed" => true, "limit_reached" => false}
    }

    upstream =
      start_windowless_lifecycle_upstream(available_payload, "resp_windowless_transition")

    setup = gateway_setup(upstream, quota?: false)
    usage_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    assert {:ok, [_usage_window]} =
             QuotaWindows.upsert_quota_windows(setup.identity, [
               primary_quota_window_attrs(%{
                 source: "codex_usage_api",
                 observed_at: DateTime.add(usage_at, -60, :second),
                 last_sync_at: DateTime.add(usage_at, -60, :second)
               })
             ])

    assert {:ok, _identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment, observed_at: usage_at)

    assert QuotaWindows.list_quota_windows(setup.identity) == []

    assert get_in(Repo.reload!(setup.identity).metadata, [
             AccountAvailabilityStore.metadata_key(),
             "state"
           ]) == "available"

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("windowless transition request")
      })

    assert %{"id" => "resp_windowless_transition"} = json_response(conn, 200)

    ordinary_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    reset_at = DateTime.add(ordinary_at, 1, :hour)

    ordinary_payload = %{
      "plan_type" => "sample_transition_plan",
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => 4,
          "limit_window_seconds" => 18_000,
          "reset_after_seconds" => DateTime.diff(reset_at, ordinary_at, :second),
          "reset_at" => DateTime.to_unix(reset_at)
        }
      }
    }

    FakeUpstream.set_mode(
      upstream,
      windowless_lifecycle_mode(ordinary_payload, "resp_ordinary_transition")
    )

    assert {:ok, ordinary_identity} =
             PoolReconciliation.refresh_quota_from_usage(
               Repo.reload!(setup.identity),
               setup.assignment,
               observed_at: ordinary_at
             )

    refute Map.has_key?(
             Repo.reload!(ordinary_identity).metadata,
             AccountAvailabilityStore.metadata_key()
           )

    assert [%{source: "codex_usage_api"} = window] =
             QuotaWindows.list_quota_windows(ordinary_identity)

    assert QuotaWindows.usable_window?(window)

    conn =
      conn
      |> recycle()
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("ordinary transition request")
      })

    assert %{"id" => "resp_ordinary_transition"} = json_response(conn, 200)

    assert [first_request, second_request] =
             Repo.all(
               from(r in Request,
                 where: r.pool_id == ^setup.pool.id,
                 order_by: [asc: r.admitted_at]
               )
             )

    assert get_in(first_request.request_metadata, ["quota_decision", "routing_state"]) ==
             "windowless_provider_available"

    assert get_in(second_request.request_metadata, ["quota_decision", "routing_state"]) ==
             "precise"
  end

  test "POST /backend-api/codex/responses refreshes stale reset-bearing quota before rejecting",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "primary_window" => %{
                    "used_percent" => 12,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  }
                }
              }},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_refreshed_stale_quota",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    setup = gateway_setup(upstream, quota?: false)
    prime_stale_routing_quota!(setup.identity)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("recover stale quota")
      })

    assert %{"id" => "resp_refreshed_stale_quota"} = json_response(conn, 200)

    {_usage_request, response_request} = assert_usage_probe_then_response(upstream)
    assert response_request.path == "/backend-api/codex/responses"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "refreshed_stale_quota"]) == true

    assert [window] = QuotaWindows.list_quota_windows(setup.identity)
    assert window.source == "codex_usage_api"
    assert QuotaWindows.usable_window?(window)
  end

  test "candidate quota classification returns a refresh plan without refreshing itself" do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "primary_window" => %{
                    "used_percent" => 12,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  }
                }
              }}
         }}
      )

    setup = gateway_setup(upstream, quota?: false)
    prime_stale_routing_quota!(setup.identity)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    payload = %{
      "model" => setup.model.exposed_model_id,
      "input" => native_text_input("classify stale quota")
    }

    request_options =
      RequestOptions.build(
        %{upstream_endpoint: "/backend-api/codex/responses"},
        "/backend-api/codex/responses",
        payload
      )

    input =
      CandidateEligibility.FilterInput.new(%{
        auth: auth,
        model: setup.model,
        endpoint: "/backend-api/codex/responses",
        payload: payload,
        request_options: request_options,
        candidates: [{setup.assignment, setup.identity}]
      })

    assert {:refreshable_quota, plan} =
             CandidateEligibility.filter_quota_eligible_candidates(input)

    assert plan.filter_input == input
    assert plan.refreshable_candidates == [{setup.assignment, setup.identity}]

    assert [%{freshness_state: "stale"}] =
             QuotaWindows.list_quota_windows(setup.identity)

    assert FakeUpstream.requests(upstream) == []
  end

  test "POST /backend-api/codex/responses refreshes expired stale quota before rejecting",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "primary_window" => %{
                    "used_percent" => 12,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  }
                }
              }},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_refreshed_expired_stale_quota",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    setup = gateway_setup(upstream, quota?: false)
    prime_expired_stale_routing_quota!(setup.identity)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("recover expired stale quota")
      })

    assert %{"id" => "resp_refreshed_expired_stale_quota"} = json_response(conn, 200)

    {_usage_request, response_request} = assert_usage_probe_then_response(upstream)
    assert response_request.path == "/backend-api/codex/responses"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "refreshed_stale_quota"]) == true

    assert [window] = QuotaWindows.list_quota_windows(setup.identity)
    assert window.source == "codex_usage_api"
    assert QuotaWindows.usable_window?(window)
  end

  test "POST /backend-api/codex/responses refreshes expired stale account and model quota windows",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)
    secondary_reset_at = DateTime.add(DateTime.utc_now(), 7, :day) |> DateTime.truncate(:second)

    upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "primary_window" => %{
                    "used_percent" => 12,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  },
                  "secondary_window" => %{
                    "used_percent" => 24,
                    "limit_window_seconds" => 604_800,
                    "reset_after_seconds" => 604_800,
                    "reset_at" => DateTime.to_unix(secondary_reset_at)
                  }
                },
                "additional_rate_limits" => [
                  %{
                    "limit_name" => "gpt-test-model",
                    "rate_limit" => %{
                      "primary_window" => %{
                        "used_percent" => 8,
                        "limit_window_seconds" => 18_000,
                        "reset_after_seconds" => 900,
                        "reset_at" => DateTime.to_unix(reset_at)
                      },
                      "secondary_window" => %{
                        "used_percent" => 16,
                        "limit_window_seconds" => 604_800,
                        "reset_after_seconds" => 604_800,
                        "reset_at" => DateTime.to_unix(secondary_reset_at)
                      }
                    }
                  }
                ]
              }},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_refreshed_all_known_quota_windows",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    setup = gateway_setup(upstream, quota?: false)
    prime_expired_stale_known_quota_windows!(setup.identity, setup.model)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("recover all known quota windows")
      })

    assert %{"id" => "resp_refreshed_all_known_quota_windows"} = json_response(conn, 200)

    {_usage_request, response_request} = assert_usage_probe_then_response(upstream)
    assert response_request.path == "/backend-api/codex/responses"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "refreshed_stale_quota"]) == true

    window_keys =
      setup.identity
      |> QuotaWindows.list_quota_windows()
      |> Enum.map(&{&1.quota_scope, &1.quota_family, &1.quota_key, &1.window_kind})
      |> Enum.sort()

    assert window_keys ==
             [
               {"account", "account", "account", "primary"},
               {"account", "account", "account", "secondary"},
               {"model", "codex_model", "gpt_test_model", "primary"},
               {"model", "codex_model", "gpt_test_model", "secondary"}
             ]
  end

  test "POST /backend-api/codex/responses keeps local session pin soft when pinned quota is exhausted",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_soft_pinned_quota_fallback",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_soft_pin_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-soft-pinned", compact?: false)

    prime_exhausted_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    session_header = "soft-quota-session-#{System.unique_integer([:positive])}"
    session = register_session_header_anchor!(auth, pinned.assignment, session_header)

    conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("soft pinned quota fallback"),
        "stream" => true
      })

    assert %{"id" => "resp_soft_pinned_quota_fallback"} = json_response(conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 0
    assert FakeUpstream.count(fallback_upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_sse"
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.request_metadata["codex_session_key"] == session_header
    assert get_in(request.request_metadata, ["quota_decision", "eligible_candidate_count"]) == 1

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
  end

  test "POST /backend-api/codex/responses keeps local session pin soft for non-streaming fallback",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_soft_pinned_non_streaming_quota_fallback",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_non_streaming_soft_pin_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-soft-pinned-json", compact?: false)

    prime_exhausted_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    session_header = "soft-json-quota-session-#{System.unique_integer([:positive])}"
    session = register_session_header_anchor!(auth, pinned.assignment, session_header)

    conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("non-streaming soft pinned quota fallback")
      })

    assert %{"id" => "resp_soft_pinned_non_streaming_quota_fallback"} =
             json_response(conn, 200)

    assert FakeUpstream.count(pinned_upstream) == 0
    assert FakeUpstream.count(fallback_upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.transport == "http_json"
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.request_metadata["codex_session_key"] == session_header
    assert get_in(request.request_metadata, ["quota_decision", "eligible_candidate_count"]) == 1

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == setup.assignment.id

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})
    refute metadata_text =~ "non-streaming soft pinned quota fallback"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ "upstream-token-soft-pinned-json"
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses retries an accepted model miss from a local session-header preference",
       %{conn: conn} do
    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"code" => "model_not_found", "param" => "model"}},
          404
        )
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_session_header_model_fallback",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(pinned_upstream, exposed_model_id: "gpt-example-luna")

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-session-header-fallback", compact?: false)

    prime_routing_quota!(fallback.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    session_header = "model-miss-session-#{System.unique_integer([:positive])}"
    session = register_session_header_anchor!(auth, setup.assignment, session_header)

    conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic local session accepted miss")
      })

    assert %{"id" => "resp_session_header_model_fallback"} = json_response(conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert first_attempt.usage_status == "usage_unknown"
    assert second_attempt.pool_upstream_assignment_id == fallback.assignment.id
    assert second_attempt.status == "succeeded"
    assert second_attempt.usage_status == "usage_known"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.retry_count == 1
  end

  @tag assignment_model_http: true
  test "POST /backend-api/codex/responses retries an accepted model miss from accepted turn state",
       %{conn: conn} do
    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(
          %{"error" => %{"code" => "model_not_found", "param" => "model"}},
          404
        )
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_turn_state_model_fallback",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(pinned_upstream, exposed_model_id: "gpt-example-luna")

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-turn-state-fallback", compact?: false)

    prime_routing_quota!(fallback.identity)
    use_routing_strategy!(setup.pool, "bridge_ring", 2)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "model-miss-turn-#{System.unique_integer([:positive])}"
    {:ok, session} = Gateway.start_codex_session(auth, %{accepted_turn_state: turn_state})
    session = pin_session_to_assignment!(session, setup.assignment)

    conn =
      conn
      |> auth(setup)
      |> put_req_header("x-codex-turn-state", turn_state)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("synthetic accepted turn state model miss")
      })

    assert %{"id" => "resp_turn_state_model_fallback"} = json_response(conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 1

    assert [first_attempt, second_attempt] =
             Repo.all(from(a in Attempt, order_by: [asc: a.attempt_number]))

    assert first_attempt.pool_upstream_assignment_id == setup.assignment.id
    assert first_attempt.status == "retryable_failed"
    assert first_attempt.usage_status == "usage_unknown"
    assert second_attempt.pool_upstream_assignment_id == fallback.assignment.id
    assert second_attempt.status == "succeeded"
    assert second_attempt.usage_status == "usage_known"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.retry_count == 1
  end

  @tag :hard_pinned_quota_recovery
  test "POST /backend-api/codex/responses keeps previous_response_id hard pinned when pinned quota is exhausted",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_hard_anchor_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_hard_pin_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-hard-pinned", compact?: false)

    prime_exhausted_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_hard_quota_anchor_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, pinned.assignment, previous_response_id)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pinned quota rejection"),
        "previous_response_id" => previous_response_id
      })

    assert_pinned_unavailable_recovery_response!(conn)
    assert FakeUpstream.count(pinned_upstream) == 0
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "pinned_continuation_unavailable"
    assert Repo.aggregate(Attempt, :count) == 0

    assert_pinned_unavailable_metadata!(
      request,
      pinned.assignment,
      pinned.identity,
      "previous_response_id",
      "quota_exhausted"
    )
  end

  @tag :hard_pinned_quota_recovery
  test "POST /backend-api/codex/responses retries the same hard pin after quota recovery",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    pinned_upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "allowed" => true,
                  "limit_reached" => false,
                  "primary_window" => %{
                    "used_percent" => 20,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  }
                }
              }},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_hard_pin_recovery",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_hard_pin_recovery_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(pinned_upstream)

    fallback =
      gateway_upstream(setup.pool, fallback_upstream, "upstream-token-hard-pin-recovery-fallback", compact?: false)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    # The primed windows carry the provider's own reset and source so the
    # fixture and the usage payload describe one observed cycle: a lower
    # same-cycle usage reading is then retained as a candidate until a second
    # observation confirms it, instead of competing with a fresh header row.
    prime_routing_quota!(setup.identity, %{reset_at: reset_at, source: "codex_usage_api"})

    session_header = "hard-pin-recovery-session-#{System.unique_integer([:positive])}"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery first request"),
        "stream" => true
      })

    assert %{"id" => previous_response_id} = json_response(first_conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 1

    prime_exhausted_routing_quota!(setup.identity, %{
      reset_at: reset_at,
      source: "codex_usage_api"
    })

    denied_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery denied request"),
        "previous_response_id" => previous_response_id,
        "stream" => true
      })

    assert_pinned_unavailable_recovery_response!(denied_conn)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    # A single lower same-cycle provider observation after an exhausted
    # snapshot is retained as a candidate; the second equivalent observation
    # confirms it and restores the measured usage.
    assert {:ok, _refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    assert [%{used_percent: pending_percent, metadata: pending_metadata}] =
             QuotaWindows.list_quota_windows(setup.identity)

    assert Decimal.equal?(pending_percent, Decimal.new("100"))
    assert {:ok, candidate} = EvidenceStore.parse_candidate(pending_metadata)
    assert Decimal.equal?(candidate.used_percent, Decimal.new("20"))

    assert {:ok, _refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    assert [%{used_percent: recovered_percent}] = QuotaWindows.list_quota_windows(setup.identity)
    assert Decimal.equal?(recovered_percent, Decimal.new("20"))

    recovered_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery retry"),
        "previous_response_id" => previous_response_id,
        "stream" => true
      })

    assert %{"id" => ^previous_response_id} = json_response(recovered_conn, 200)

    assert pinned_upstream
           |> FakeUpstream.requests()
           |> Enum.frequencies_by(& &1.path) ==
             %{"/backend-api/codex/responses" => 2, "/backend-api/wham/usage" => 2}

    assert FakeUpstream.count(fallback_upstream) == 0

    requests =
      Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id, order_by: [asc: r.admitted_at]))

    assert Enum.map(requests, &{&1.status, &1.last_error_code}) ==
             [
               {"succeeded", nil},
               {"rejected", "pinned_continuation_unavailable"},
               {"succeeded", nil}
             ]

    request_ids = Enum.map(requests, & &1.id)

    assert Repo.aggregate(from(a in Attempt, where: a.request_id in ^request_ids), :count) == 2

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.pool_id == ^setup.pool.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 2
  end

  @tag :hard_pinned_quota_recovery
  test "POST /backend-api/codex/responses retries the same hard pin once usage readings confirm recovery over header exhaustion",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    pinned_upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" =>
             {200,
              %{
                "rate_limit" => %{
                  "allowed" => true,
                  "limit_reached" => false,
                  "primary_window" => %{
                    "used_percent" => 20,
                    "limit_window_seconds" => 18_000,
                    "reset_after_seconds" => 900,
                    "reset_at" => DateTime.to_unix(reset_at)
                  }
                }
              }},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_hard_pin_header_recovery",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_hard_pin_header_recovery_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    # Prime the header row here rather than in the setup helper: the helper
    # computes its own reset time, and on a slow runner it lands a few seconds
    # after `reset_at`, so the later header exhaustion carrying `reset_at`
    # would be rejected as an older cycle and the account would never deny.
    setup = gateway_setup(pinned_upstream, quota?: false)

    fallback =
      gateway_upstream(
        setup.pool,
        fallback_upstream,
        "upstream-token-hard-pin-header-recovery-fallback",
        compact?: false
      )

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, fallback.assignment])
      )

    # The exhaustion was observed from response headers: the usage endpoint
    # cannot merge into that row, so its lower readings stay beside it and
    # the exhausted row keeps winning until the provider has reported usable
    # capacity twice for the same cycle.
    prime_routing_quota!(setup.identity, %{reset_at: reset_at})

    session_header = "hard-pin-header-recovery-session-#{System.unique_integer([:positive])}"

    first_conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery first request"),
        "stream" => true
      })

    assert %{"id" => previous_response_id} = json_response(first_conn, 200)
    assert FakeUpstream.count(pinned_upstream) == 1

    prime_exhausted_routing_quota!(setup.identity, %{reset_at: reset_at})

    denied_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery denied request"),
        "previous_response_id" => previous_response_id,
        "stream" => true
      })

    assert_pinned_unavailable_recovery_response!(denied_conn)
    assert FakeUpstream.count(pinned_upstream) == 1
    assert FakeUpstream.count(fallback_upstream) == 0

    # One usable usage reading beside the fresh header exhaustion is only a
    # suspicion: the effective view still shows the exhausted header row.
    assert {:ok, _refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    assert [%{used_percent: pending_percent, source: "codex_response_headers"}] =
             QuotaWindows.list_quota_windows(setup.identity)

    assert Decimal.equal?(pending_percent, Decimal.new("100"))

    assert {:ok, _refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    assert [%{used_percent: recovered_percent, source: "codex_usage_api", metadata: metadata}] =
             QuotaWindows.list_quota_windows(setup.identity)

    assert Decimal.equal?(recovered_percent, Decimal.new("20"))
    assert metadata[UsageCoherence.metadata_key()]["count"] == 2

    recovered_conn =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("session-id", session_header)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard pin recovery retry"),
        "previous_response_id" => previous_response_id,
        "stream" => true
      })

    assert %{"id" => ^previous_response_id} = json_response(recovered_conn, 200)

    assert pinned_upstream
           |> FakeUpstream.requests()
           |> Enum.frequencies_by(& &1.path) ==
             %{"/backend-api/codex/responses" => 2, "/backend-api/wham/usage" => 2}

    assert FakeUpstream.count(fallback_upstream) == 0

    requests =
      Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id, order_by: [asc: r.admitted_at]))

    assert Enum.map(requests, &{&1.status, &1.last_error_code}) ==
             [
               {"succeeded", nil},
               {"rejected", "pinned_continuation_unavailable"},
               {"succeeded", nil}
             ]

    request_ids = Enum.map(requests, & &1.id)

    assert Repo.aggregate(from(a in Attempt, where: a.request_id in ^request_ids), :count) == 2

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.pool_id == ^setup.pool.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 2
  end

  @tag :hard_pinned_quota_recovery
  test "POST /backend-api/codex/responses keeps file affinity hard pinned when quota is exhausted",
       %{conn: conn} do
    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_file_affinity_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    pinned_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_file_affinity_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-file-affinity-exhausted", compact?: false)

    prime_exhausted_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    file_id =
      response_affinity_file_fixture(setup, pinned.assignment, pinned.identity,
        file_id: "file_exhausted_quota_affinity_#{System.unique_integer([:positive])}",
        filename: "exhausted-quota-affinity.txt",
        byte_size: 23,
        status: "uploaded",
        finalize_status: "succeeded"
      ).file_id

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => file_id}]
      })

    assert_pinned_unavailable_recovery_response!(conn)
    assert FakeUpstream.count(pinned_upstream) == 0
    assert FakeUpstream.count(fallback_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "pinned_continuation_unavailable"
    assert Repo.aggregate(Attempt, :count) == 0

    assert_pinned_unavailable_metadata!(
      request,
      pinned.assignment,
      pinned.identity,
      "file_affinity",
      "quota_exhausted"
    )

    metadata_text = inspect(request.request_metadata)
    refute metadata_text =~ file_id
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ "upstream-token-file-affinity-exhausted"
  end

  @tag :hard_pinned_quota_recovery
  test "POST /backend-api/codex/responses refreshes hard previous-response stale quota before rejection",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    exhausted_quota_response = %{
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => 100,
          "limit_window_seconds" => 18_000,
          "reset_after_seconds" => 900,
          "reset_at" => DateTime.to_unix(reset_at)
        }
      }
    }

    pinned_upstream =
      start_upstream({:path_json, %{"/backend-api/wham/usage" => {200, exhausted_quota_response}}})

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_previous_anchor_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-previous-anchor-stale", compact?: false)

    prime_stale_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    previous_response_id = "resp_stale_quota_anchor_#{System.unique_integer([:positive])}"
    register_previous_response_anchor!(auth, pinned.assignment, previous_response_id)

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("hard previous-response quota rejection"),
        "previous_response_id" => previous_response_id
      })

    assert_pinned_unavailable_recovery_response!(conn)
    assert_usage_probe_requests(pinned_upstream)
    assert FakeUpstream.requests(fallback_upstream) == []
    assert Repo.aggregate(Attempt, :count) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "pinned_continuation_unavailable"

    assert_pinned_unavailable_metadata!(
      request,
      pinned.assignment,
      pinned.identity,
      "previous_response_id",
      "quota_exhausted"
    )
  end

  test "POST /backend-api/codex/responses refreshes hard file-affinity stale quota before fallback candidates",
       %{conn: conn} do
    reset_at = DateTime.add(DateTime.utc_now(), 900, :second) |> DateTime.truncate(:second)

    stale_quota_response = %{
      "rate_limit" => %{
        "primary_window" => %{
          "used_percent" => 12,
          "limit_window_seconds" => 18_000,
          "reset_after_seconds" => 900,
          "reset_at" => DateTime.to_unix(reset_at)
        }
      }
    }

    pinned_upstream =
      start_upstream(
        {:path_json,
         %{
           "/backend-api/wham/usage" => {200, stale_quota_response},
           "/backend-api/codex/responses" =>
             {200,
              %{
                "id" => "resp_file_affinity_refreshed_quota",
                "object" => "response",
                "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
              }}
         }}
      )

    fallback_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_file_affinity_fallback_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(fallback_upstream)

    pinned =
      gateway_upstream(setup.pool, pinned_upstream, "upstream-token-file-affinity-stale", compact?: false)

    prime_stale_routing_quota!(pinned.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [pinned.assignment, setup.assignment])
      )

    file_id =
      response_affinity_file_fixture(setup, pinned.assignment, pinned.identity,
        file_id: "file_stale_quota_affinity_#{System.unique_integer([:positive])}",
        filename: "stale-quota-affinity.txt",
        byte_size: 21,
        status: "uploaded",
        finalize_status: "succeeded"
      ).file_id

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => [%{"type" => "input_file", "file_id" => file_id}]
      })

    assert %{"id" => "resp_file_affinity_refreshed_quota"} = json_response(conn, 200)
    assert FakeUpstream.requests(fallback_upstream) == []

    {_usage_request, response_request} = assert_usage_probe_then_response(pinned_upstream)
    assert response_request.path == "/backend-api/codex/responses"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "refreshed_stale_quota"]) == true

    assert get_in(request.request_metadata, ["routing", "selected_bridge_candidate_id"]) ==
             pinned.assignment.id

    assert [attempt] = Repo.all(from(a in Attempt))
    assert attempt.pool_upstream_assignment_id == pinned.assignment.id
  end

  test "POST /backend-api/codex/responses excludes exhausted stale and resetless quota candidates from routing",
       %{conn: conn} do
    precise_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_precise_survivor",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    exhausted_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_candidate",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    stale_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_stale_candidate",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    resetless_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_resetless_candidate",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(precise_upstream)

    exhausted =
      gateway_upstream(setup.pool, exhausted_upstream, "upstream-token-exhausted", compact?: false)

    stale = gateway_upstream(setup.pool, stale_upstream, "upstream-token-stale", compact?: false)

    resetless =
      gateway_upstream(setup.pool, resetless_upstream, "upstream-token-resetless", compact?: false)

    prime_exhausted_routing_quota!(exhausted.identity)
    prime_stale_routing_quota!(stale.identity)
    prime_resetless_routing_quota!(resetless.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          exhausted.assignment,
          stale.assignment,
          resetless.assignment
        ])
      )

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("exclude unusable quota windows")
      })

    assert %{"id" => "resp_precise_survivor"} = json_response(conn, 200)
    assert FakeUpstream.count(precise_upstream) == 1
    assert FakeUpstream.count(exhausted_upstream) == 0

    refute Enum.any?(
             FakeUpstream.requests(stale_upstream),
             &(&1.path == "/backend-api/codex/responses")
           )

    assert FakeUpstream.count(resetless_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) == "precise"
    assert get_in(request.request_metadata, ["quota_decision", "eligible_candidate_count"]) == 1
  end

  test "POST /backend-api/codex/responses returns deterministic quota_exhausted when all candidates are exhausted",
       %{conn: conn} do
    first_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_first_exhausted_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    second_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_second_exhausted_should_not_run",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(first_upstream, quota?: false)

    second =
      gateway_upstream(setup.pool, second_upstream, "upstream-token-second-exhausted", compact?: false)

    prime_exhausted_routing_quota!(setup.identity)
    prime_exhausted_routing_quota!(second.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [setup.assignment, second.assignment])
      )

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("all exhausted quota rejection")
      })

    # Both candidates are exhausted with a known reset: the provider's terminal
    # usage-limit answer (findings#206 row 206-508).
    response = json_response(conn, 429)

    assert %{"error" => %{"code" => "quota_exhausted", "message" => message, "type" => "usage_limit_reached"}} = response
    assert message == "upstream quota is exhausted until its reset time"
    assert FakeUpstream.count(first_upstream) == 0
    assert FakeUpstream.count(second_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "quota_exhausted"
    assert Repo.aggregate(Attempt, :count) == 0

    reason_codes =
      request.request_metadata["candidate_exclusions"]
      |> Enum.map(fn exclusion -> exclusion["reasons"] |> hd() |> Map.fetch!("reason_codes") end)
      |> Enum.sort()

    assert reason_codes == [["exhausted"], ["exhausted"]]

    metadata_text = inspect({response, request.request_metadata})
    refute metadata_text =~ "all exhausted quota rejection"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ "upstream-token-second-exhausted"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  test "POST /backend-api/codex/responses returns metadata-only 503 details when all quota candidates are excluded",
       %{conn: conn} do
    exhausted_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_exhausted_only",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    stale_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_stale_only",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    resetless_upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_resetless_only",
          "object" => "response",
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(exhausted_upstream, quota?: false)

    stale = gateway_upstream(setup.pool, stale_upstream, "upstream-token-stale", compact?: false)

    resetless =
      gateway_upstream(setup.pool, resetless_upstream, "upstream-token-resetless", compact?: false)

    prime_exhausted_routing_quota!(setup.identity)
    prime_stale_routing_quota!(stale.identity)
    prime_resetless_routing_quota!(resetless.identity)

    setup =
      Map.put(
        setup,
        :model,
        put_model_source_assignments!(setup.model, [
          setup.assignment,
          stale.assignment,
          resetless.assignment
        ])
      )

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("sensitive prompt body for quota exclusion")
      })

    response = json_response(conn, 503)

    assert %{"error" => %{"code" => "quota_exhausted", "message" => message}} = response
    assert message == "upstream quota is exhausted until its reset time"
    assert FakeUpstream.count(exhausted_upstream) == 0

    refute Enum.any?(
             FakeUpstream.requests(stale_upstream),
             &(&1.path == "/backend-api/codex/responses")
           )

    assert FakeUpstream.count(resetless_upstream) == 0

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "rejected"
    assert request.last_error_code == "quota_exhausted"

    reason_codes =
      request.request_metadata["candidate_exclusions"]
      |> Enum.map(fn exclusion -> exclusion["reasons"] |> hd() |> Map.fetch!("reason_codes") end)
      |> Enum.sort()

    assert reason_codes == [["exhausted"], ["not_fresh"], ["reset_missing"]]

    metadata_text = inspect({response, request.request_metadata})
    refute metadata_text =~ "sensitive prompt body for quota exclusion"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ "upstream-token-stale"
    refute metadata_text =~ "upstream-token-resetless"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
  end

  defp seed_with_assignment_order(assignment_ids) do
    Enum.find_value(1..500, fn index ->
      seed = "bridge-ring-ordered-seed-#{index}"

      ordered_ids =
        assignment_ids
        |> Enum.sort_by(&rendezvous_score(seed, &1), :desc)

      if ordered_ids == assignment_ids, do: seed
    end) || raise "missing bridge ring ordered seed"
  end

  defp prompt_cache_key_with_assignment_order(setup, assignment_ids) do
    Enum.find_value(1..500, fn index ->
      prompt_cache_key = "retry-cache-key-#{index}"

      prompt_cache_seed =
        [
          setup.pool.id,
          setup.api_key.id,
          setup.model.exposed_model_id,
          "prompt_cache",
          prompt_cache_key_hash(prompt_cache_key)
        ]
        |> Enum.join(":")

      ordered_ids =
        assignment_ids
        |> Enum.sort_by(&rendezvous_score(prompt_cache_seed, &1), :desc)

      if ordered_ids == assignment_ids, do: prompt_cache_key
    end) || raise "missing prompt cache key with assignment order"
  end

  defp prompt_cache_key_hash(value) do
    :crypto.hash(:sha256, value)
    |> Base.encode16(case: :lower)
  end

  defp assert_http_sse_routing_metadata!(request, strategy, assignment, ring_size) do
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_sse"

    assert %{"routing" => routing} = request.request_metadata
    assert routing["strategy"] == strategy
    assert routing["bridge_ring_size"] == ring_size
    assert routing["selected_bridge_candidate_id"] == assignment.id
    assert routing["affinity_enabled"] in [true, false]
    assert routing["affinity_status"] in ["disabled", "miss", "hit"]
    assert is_boolean(routing["affinity_hit"])
  end

  defp assert_http_json_routing_metadata!(request, strategy, assignment, ring_size) do
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_json"

    assert %{"routing" => routing} = request.request_metadata
    assert routing["strategy"] == strategy
    assert routing["bridge_ring_size"] == ring_size
    assert routing["selected_bridge_candidate_id"] == assignment.id
    assert routing["affinity_enabled"] in [true, false]
    assert routing["affinity_status"] in ["disabled", "miss", "hit"]
    assert is_boolean(routing["affinity_hit"])
  end

  defp set_reasoning_policy!(setup, attrs) do
    setup.api_key
    |> Ecto.Changeset.change(attrs)
    |> Repo.update!()
  end

  defp assert_attempt_routing_metadata!(attempt, assignment, identity, rank) do
    assert %{"routing" => routing} = attempt.response_metadata
    assert routing["bridge_candidate_id"] == assignment.id
    assert routing["bridge_candidate_rank"] == rank
    assert routing["upstream_identity_id"] == identity.id
  end

  defp assert_transport_failure_metadata!(attempt, expected) do
    assert %{} = transport_failure = attempt.response_metadata["transport_failure"]

    Enum.each(expected, fn {key, value} ->
      assert transport_failure[key] == value
    end)

    transport_failure
  end

  defp assert_local_pool_failure!(conn, logs, setup, transport, reason, private_input) do
    assert %{"error" => %{"code" => "upstream_request_failed", "message" => "upstream request failed"}} = json_response(conn, 502)
    refute conn.resp_body =~ reason
    assert logs =~ "reason=#{reason}"
    refute logs =~ private_input

    assert [%Request{status: "failed", transport: ^transport, retry_count: 0, last_error_code: "upstream_network_error"} = request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [%Attempt{status: "failed", network_error_code: "upstream_network_error"} = attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
    assert_transport_failure_metadata!(attempt, %{"phase" => "request", "reason" => reason})
    refute Repo.exists?(from(d in BridgeDemotion, where: d.pool_id == ^setup.pool.id))

    # Nothing left the node, so the key is charged neither tokens nor the reservation estimate.
    assert {request.usage_status, attempt.usage_status} == {"not_applicable", "not_applicable"}
    assert %LedgerEntry{usage_status: "not_applicable", total_tokens: nil} = Repo.get_by!(LedgerEntry, request_id: request.id, entry_kind: "settlement")
    assert %{provisional_total_tokens: 0, effective_total_tokens: 0} = day_usage(setup)
  end

  defp day_usage(setup), do: WindowUsage.window_usages(setup.api_key.id, day: DateTime.add(DateTime.utc_now(), -1, :hour)).day

  defp start_gateway_finch!(upstream, pool_overrides \\ []) do
    # A distinct connect timeout gives these requests a dedicated Req pool name.
    connect_timeout = 20_000 + System.unique_integer([:positive])
    CodexPooler.TestAppEnv.restore_on_exit(OperationalSettings)
    settings = %{OperationalSettings.current() | upstream_connect_timeout_ms: connect_timeout, upstream_pool_timeout_ms: 25}
    Application.put_env(:codex_pooler, OperationalSettings, settings: settings)
    pool_options = OperationalSettings.upstream_http_pool_options(FakeUpstream.url(upstream), transport_opts: [timeout: connect_timeout])
    options = Keyword.merge(Req.Finch.pool_options([]), pool_options)
    finch = Req.Finch.pool_name(options)
    start_supervised!({Finch, name: finch, pools: %{default: Keyword.merge(options, pool_overrides)}})
    finch
  end

  defp assert_safe_transport_failure_metadata!(attempt, forbidden_values) do
    transport_failure = assert_transport_failure_metadata!(attempt, %{"phase" => "request"})

    assert is_binary(transport_failure["exception"])
    assert is_binary(transport_failure["reason_class"])
    assert Map.keys(transport_failure) -- transport_failure_metadata_keys() == []

    metadata_text = inspect(transport_failure)

    Enum.each(forbidden_values, fn forbidden ->
      refute metadata_text =~ forbidden
    end)

    transport_failure
  end

  defp transport_failure_metadata_keys do
    ~w(exception phase pre_visible_output reason reason_class terminal_seen text_frame_count)
  end

  defp assert_prompt_cache_locality_metadata_safe!(
         routing,
         raw_prompt_cache_key,
         assignment_id,
         count
       ) do
    assert routing["routing_locality_strategy"] == "prompt_cache_routing_locality"
    assert routing["routing_locality_status"] == "applied"
    assert routing["routing_locality_applied"] == true
    assert routing["routing_locality_eligible_candidate_count"] == count
    assert routing["routing_locality_seed_basis_class"] == "pool_api_key_model_prompt_cache"
    assert routing["routing_locality_seed_fingerprint"] =~ ~r/\A[0-9a-f]{16}\z/
    assert routing["routing_locality_assignment_fingerprint"] =~ ~r/\A[0-9a-f]{16}\z/
    refute routing["routing_locality_seed_fingerprint"] == raw_prompt_cache_key
    refute routing["routing_locality_assignment_fingerprint"] == assignment_id
    refute inspect(routing) =~ raw_prompt_cache_key
    refute inspect(routing) =~ "cache_hit"
    refute inspect(routing) =~ "provider_cache"
  end

  defp assert_safe_runtime_routing_metadata!(request, attempts, setup) do
    metadata_text =
      inspect({request.request_metadata, Enum.map(attempts, & &1.response_metadata)})

    refute metadata_text =~ "metadata sentinel"
    refute metadata_text =~ "retry within shortlist"
    refute metadata_text =~ "least recent success"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "Bearer "
    refute metadata_text =~ "upstream-token"
  end

  defp preservation_log_fixture(omitted_sentinel) do
    middle =
      1..96
      |> Enum.map(fn
        48 -> "ordinary build line 48 #{omitted_sentinel}"
        index -> "ordinary build line #{index}"
      end)

    [
      "command started",
      "context before first",
      "error: first failure",
      "context after first"
    ]
    |> Kernel.++(middle)
    |> Kernel.++([
      "context before final",
      "fatal: final failure",
      "context after final"
    ])
    |> Enum.join("\n")
  end

  defp preservation_rows_fixture do
    for index <- 1..32 do
      %{
        "id" => index,
        "status" => "ok",
        "value" => "row value #{index}"
      }
    end
  end

  defp preservation_model_opts(opts \\ []) do
    Keyword.merge(
      [
        exposed_model_id: @preservation_model,
        upstream_model_id: @preservation_model,
        pricing_ref: @preservation_model
      ],
      opts
    )
  end

  defp execute_gateway(auth, endpoint, payload, opts) do
    request_options = RequestOptions.build(opts, endpoint, payload)
    RuntimeGateway.execute(auth, endpoint, payload, request_options)
  end

  defp assert_native_response_controls!(response) do
    assert get_resp_header(response, "openai-model") == ["provider-model"]
    assert get_resp_header(response, "x-reasoning-included") == ["true"]
    assert get_resp_header(response, "x-codex-safety-buffering-enabled") == ["true"]

    assert get_resp_header(response, "x-codex-safety-buffering-faster-model") == [
             "provider-fast-model"
           ]
  end

  defp refute_native_response_controls!(response) do
    Enum.each(@native_response_control_headers, fn header ->
      assert get_resp_header(response, header) == []
    end)
  end

  defp assert_native_image_accounting!(setup, endpoint, image_model, forbidden_values) do
    assert [request] =
             Repo.all(
               from(r in Request,
                 where: r.pool_id == ^setup.pool.id and r.endpoint == ^endpoint
               )
             )

    assert request.model_id == setup.model.id
    assert request.requested_model == image_model
    assert request.transport == "http_json"
    assert request.status == "succeeded"
    assert request.response_status_code == 200
    assert request.request_metadata["requested_model"] == image_model
    assert request.request_metadata["effective_model"] == image_model

    assert get_in(request.request_metadata, ["routing", "selected_bridge_candidate_id"]) ==
             setup.assignment.id

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.attempt_number == 1
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
    assert attempt.upstream_identity_id == setup.identity.id
    assert attempt.model_id == setup.model.id
    assert attempt.upstream_model_id == setup.model.upstream_model_id
    assert attempt.status == "succeeded"
    assert attempt.upstream_status_code == 200

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})

    Enum.each(forbidden_values, fn forbidden_value ->
      refute metadata_text =~ forbidden_value
    end)
  end

  defp assert_no_native_dispatch!(upstream, pool_id) do
    assert FakeUpstream.count(upstream) == 0

    requests = Repo.all(from(r in Request, where: r.pool_id == ^pool_id))
    request_ids = Enum.map(requests, & &1.id)

    assert Repo.aggregate(from(a in Attempt, where: a.request_id in ^request_ids), :count) == 0
  end

  defp execute_stream_after_releasing_barrier(
         auth,
         payload,
         opts,
         release_ref
       ) do
    parent = self()

    task =
      Task.async(fn ->
        receive do
          :sandbox_allowed -> :ok
        after
          @detection_timeout_ms -> raise "timed out waiting for stream task sandbox allowance"
        end

        assert {:ok, %{stream: stream}} =
                 execute_gateway(
                   auth,
                   "/backend-api/codex/responses",
                   payload,
                   opts
                 )

        stream_conn =
          Phoenix.ConnTest.build_conn()
          |> Plug.Conn.put_resp_content_type("text/event-stream")
          |> Plug.Conn.send_chunked(200)
          |> notify_on_keepalive(parent, release_ref)

        stream.(stream_conn)
      end)

    Sandbox.allow(Repo, parent, task.pid)
    send(task.pid, :sandbox_allowed)

    assert_receive {:fake_upstream_chunk_barrier, _index, upstream_pid, ^release_ref}, @detection_timeout_ms
    assert_receive {:stream_keepalive_written, ^release_ref}, @detection_timeout_ms
    send(upstream_pid, {:fake_upstream_release_chunk, release_ref})

    Task.await(task, 2_000)
  end

  defp notify_on_keepalive(%Plug.Conn{adapter: {adapter, payload}} = conn, notify, release_ref) do
    adapter_state = %{
      adapter: adapter,
      payload: payload,
      notify: notify,
      release_ref: release_ref
    }

    %{conn | adapter: {KeepaliveNotifyingAdapter, adapter_state}}
  end

  defp lineage_metadata_fixture(forked_thread_id) do
    request_kind = "compaction-lineage-request-#{forked_thread_id}"
    window_id = "window-#{forked_thread_id}"
    installation_id = "installation-#{forked_thread_id}"
    compaction_source_window_id = "compaction-source-#{forked_thread_id}"
    compaction_target_window_id = "compaction-target-#{forked_thread_id}"
    compaction_strategy = "compaction-synthetic-summary"
    compaction_trigger = "compaction-manual-fixture"

    %{
      turn_metadata:
        CodexPooler.JSON.encode!(%{
          "forked_from_thread_id" => forked_thread_id,
          "request_kind" => request_kind,
          "window_id" => window_id,
          "compaction" => %{
            "source_window_id" => compaction_source_window_id,
            "target_window_id" => compaction_target_window_id,
            "strategy" => compaction_strategy,
            "trigger" => compaction_trigger
          }
        }),
      forked_thread_id: forked_thread_id,
      request_kind: request_kind,
      window_id: window_id,
      installation_id: installation_id,
      parent_thread_id: "parent-#{forked_thread_id}",
      subagent: "subagent-#{forked_thread_id}",
      memgen_request: "true",
      guardian: "reviewer",
      inference_call_id: "inference-call-#{forked_thread_id}",
      compaction_source_window_id: compaction_source_window_id,
      compaction_target_window_id: compaction_target_window_id,
      compaction_strategy: compaction_strategy,
      compaction_trigger: compaction_trigger
    }
  end

  defp client_metadata_fixture(label) do
    forked_thread_id = "client-metadata-fork-#{label}"
    window_id = "client-metadata-window-#{label}"
    sentinel = "client-metadata-sentinel-#{label}"

    turn_metadata =
      CodexPooler.JSON.encode!(%{
        "forked_from_thread_id" => forked_thread_id,
        "window_id" => window_id,
        "sentinel" => sentinel
      })

    %{
      turn_metadata: turn_metadata,
      forked_thread_id: forked_thread_id,
      window_id: window_id,
      sentinel: sentinel,
      client_metadata: %{
        "x-codex-turn-metadata" => turn_metadata,
        "existing_client_metadata" => "existing-client-metadata-#{label}"
      }
    }
  end

  defp code_mode_turn_metadata_projection_fixture do
    code_mode_tool_names =
      Map.new(1..256, fn index ->
        {"code-mode-tool-#{index}", "code-mode-handler-#{index}"}
      end)

    non_ascii_sentinel = "code-mode-cafe \u2615"
    nested_sentinel = "code-mode-nested-sentinel"
    existing_client_metadata = "code-mode-existing-client-metadata"

    turn_metadata_object = %{
      "code_mode_tool_names" => code_mode_tool_names,
      "nested" => %{
        "code_mode_tool_names" => %{"nested-tool" => nested_sentinel}
      },
      "non_ascii" => non_ascii_sentinel,
      "unrelated" => "code-mode-unrelated-field"
    }

    turn_metadata = CodexPooler.JSON.encode!(turn_metadata_object)

    lineage_metadata_fixture("code-mode-turn-metadata-projection")
    |> Map.merge(%{
      turn_metadata: turn_metadata,
      turn_metadata_object: turn_metadata_object,
      code_mode_tool_names: code_mode_tool_names,
      synthetic_tool_name: "code-mode-tool-1",
      synthetic_tool_handler: "code-mode-handler-1",
      non_ascii_sentinel: non_ascii_sentinel,
      nested_sentinel: nested_sentinel,
      existing_client_metadata: existing_client_metadata,
      client_metadata: %{
        "x-codex-turn-metadata" => turn_metadata,
        "existing_client_metadata" => existing_client_metadata
      }
    })
  end

  defp additional_tools_item do
    %{
      "type" => "additional_tools",
      "role" => "developer",
      "tools" => [
        %{
          "type" => "function",
          "name" => "lookup_additional_fixture",
          "parameters" => %{"type" => "object", "properties" => %{}}
        }
      ]
    }
  end

  defp put_setup_model_source_metadata!(setup, source_metadata) when is_map(source_metadata) do
    source_metadata = Map.put_new(source_metadata, "slug", setup.model.exposed_model_id)

    metadata =
      setup.model.metadata
      |> Map.put("source_assignment_models", %{setup.assignment.id => source_metadata})

    model =
      setup.model
      |> Ecto.Changeset.change(%{metadata: metadata})
      |> Repo.update!()

    %{setup | model: model}
  end

  defp count_repo_sources(fun) do
    parent = self()
    handler_id = {__MODULE__, System.unique_integer([:positive])}

    # Also on_exit: a linked crash or the ExUnit timeout kills the test before `after` runs.
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:repo] == Repo and is_binary(metadata[:source]) do
            send(parent, {handler_id, metadata.source})
          end
        end,
        nil
      )

    try do
      {fun.(), drain_repo_sources(handler_id, %{})}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp header_entries(headers, name) do
    Enum.filter(headers, fn {header_name, _value} ->
      String.downcase(header_name) == name
    end)
  end

  defp residency_upstream(:json) do
    FakeUpstream.json_response(%{
      "id" => "resp_residency_json",
      "object" => "response",
      "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
    })
  end

  defp residency_upstream(:sse) do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_residency_sse",
           "status" => "completed",
           "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
         }
       }}
    ])
  end

  defp synthetic_access_jwt(residency) do
    header = Base.url_encode64(CodexPooler.JSON.encode!(%{"alg" => "none"}), padding: false)

    payload =
      Base.url_encode64(
        CodexPooler.JSON.encode!(%{
          "https://api.openai.com/auth" => %{"chatgpt_compute_residency" => residency}
        }),
        padding: false
      )

    header <> "." <> payload <> ".synthetic-signature"
  end

  defp drain_repo_sources(handler_id, sources) do
    receive do
      {^handler_id, source} ->
        drain_repo_sources(handler_id, Map.update(sources, source, 1, &(&1 + 1)))
    after
      0 -> sources
    end
  end

  defp pristine_catalog_source(slug, marker) do
    %{
      "slug" => slug,
      "display_name" => "Synthetic Canonical Catalog",
      "description" => "Synthetic canonical catalog source",
      "multi_agent_version" => "v2",
      "default_reasoning_level" => "high",
      "supported_reasoning_levels" => [
        %{"effort" => "high", "description" => "High"}
      ],
      "service_tiers" => [%{"id" => "priority", "name" => "Priority"}],
      "future_schema_field" => %{"marker" => marker},
      "use_responses_lite" => false
    }
  end

  defp lineage_request_headers(metadata) do
    [
      {"accept", "application/json; lineage-client-accept=1"},
      {"cookie", "lineage-client-cookie=secret"},
      {"idempotency-key", "lineage-client-idempotency-secret"},
      {"user-agent", "lineage-client-user-agent"},
      {"x-request-id", "lineage-request-correlation"},
      {"x-codex-turn-metadata", metadata.turn_metadata},
      {"x-codex-window-id", metadata.window_id},
      {"x-codex-parent-thread-id", metadata.parent_thread_id},
      {"x-codex-installation-id", metadata.installation_id},
      {"x-openai-subagent", metadata.subagent},
      {"x-openai-memgen-request", metadata.memgen_request},
      {"x-codex-guardian", metadata.guardian},
      {"x-codex-inference-call-id", metadata.inference_call_id},
      {"session-id", "lineage-session-id"},
      {"thread-id", "lineage-thread-id"},
      {"x-client-request-id", "lineage-thread-id"},
      {"x-openai-internal-codex-responses-lite", "lineage-spoofed-lite"},
      {"x-codex-unapproved", "lineage-unapproved-codex"},
      {"x-openai-unapproved", "lineage-unapproved-openai"},
      {"x-unrelated-lineage", "lineage-unrelated"}
    ]
  end

  defp approved_lineage_header_names do
    [
      "x-codex-turn-metadata",
      "x-codex-window-id",
      "x-codex-parent-thread-id",
      "x-openai-subagent",
      "x-openai-memgen-request",
      "x-codex-guardian",
      "x-codex-inference-call-id",
      "session-id",
      "thread-id",
      "x-client-request-id"
    ]
  end

  defp assert_provider_session_headers_forwarded!(captured_headers) do
    assert captured_headers["session-id"] == "lineage-session-id"
    assert captured_headers["thread-id"] == "lineage-thread-id"
    assert captured_headers["x-client-request-id"] == "lineage-thread-id"
  end

  defp assert_approved_lineage_headers_forwarded!(captured, metadata) do
    captured_headers = Map.new(captured.headers)

    assert captured_headers["x-codex-turn-metadata"] == metadata.turn_metadata
    assert captured_headers["x-codex-turn-metadata"] =~ ~s("request_kind")
    assert captured_headers["x-codex-turn-metadata"] =~ metadata.request_kind
    assert captured_headers["x-codex-turn-metadata"] =~ ~s("window_id")
    assert captured_headers["x-codex-turn-metadata"] =~ metadata.window_id
    assert captured_headers["x-codex-turn-metadata"] =~ ~s("compaction")
    assert captured_headers["x-codex-turn-metadata"] =~ metadata.compaction_source_window_id
    assert captured_headers["x-codex-turn-metadata"] =~ metadata.compaction_target_window_id
    assert captured_headers["x-codex-window-id"] == metadata.window_id
    assert captured_headers["x-codex-parent-thread-id"] == metadata.parent_thread_id
    assert captured_headers["x-openai-subagent"] == metadata.subagent
    assert captured_headers["x-openai-memgen-request"] == metadata.memgen_request
    assert captured_headers["x-codex-guardian"] == metadata.guardian
    assert captured_headers["x-codex-inference-call-id"] == metadata.inference_call_id
    # The client sends the installation id only as a websocket frame
    # `client_metadata` key; its header form is not in the allowlist.
    refute Map.has_key?(captured_headers, "x-codex-installation-id")
    assert_provider_session_headers_forwarded!(captured_headers)
  end

  defp assert_approved_lineage_headers_except_turn_metadata_forwarded!(captured, metadata) do
    captured_headers = Map.new(captured.headers)

    assert captured_headers["x-codex-window-id"] == metadata.window_id
    assert captured_headers["x-codex-parent-thread-id"] == metadata.parent_thread_id
    assert captured_headers["x-openai-subagent"] == metadata.subagent
    assert captured_headers["x-openai-memgen-request"] == metadata.memgen_request
    assert captured_headers["x-codex-guardian"] == metadata.guardian
    assert captured_headers["x-codex-inference-call-id"] == metadata.inference_call_id
    # The client sends the installation id only as a websocket frame
    # `client_metadata` key; its header form is not in the allowlist.
    refute Map.has_key?(captured_headers, "x-codex-installation-id")
    assert_provider_session_headers_forwarded!(captured_headers)
  end

  defp assert_code_mode_turn_metadata_header_projected!(captured, metadata) do
    projected = Map.fetch!(Map.new(captured.headers), "x-codex-turn-metadata")
    expected = Map.delete(metadata.turn_metadata_object, "code_mode_tool_names")

    assert projected != metadata.turn_metadata
    assert byte_size(projected) < byte_size(metadata.turn_metadata)
    assert ascii_only?(projected)
    assert CodexPooler.JSON.decode!(projected) == expected

    assert get_in(CodexPooler.JSON.decode!(projected), ["nested", "code_mode_tool_names"]) == %{
             "nested-tool" => metadata.nested_sentinel
           }

    assert CodexPooler.JSON.decode!(projected)["non_ascii"] == metadata.non_ascii_sentinel
  end

  defp assert_code_mode_client_metadata_preserved!(captured, metadata) do
    client_metadata = captured.json["client_metadata"]

    assert client_metadata == metadata.client_metadata
    assert client_metadata["x-codex-turn-metadata"] == metadata.turn_metadata

    assert CodexPooler.JSON.decode!(client_metadata["x-codex-turn-metadata"]) ==
             metadata.turn_metadata_object

    assert CodexPooler.JSON.decode!(client_metadata["x-codex-turn-metadata"])[
             "code_mode_tool_names"
           ] ==
             metadata.code_mode_tool_names

    assert get_in(CodexPooler.JSON.decode!(client_metadata["x-codex-turn-metadata"]), [
             "nested",
             "code_mode_tool_names"
           ]) == %{"nested-tool" => metadata.nested_sentinel}

    assert client_metadata["existing_client_metadata"] == metadata.existing_client_metadata
  end

  defp assert_disallowed_client_headers_not_forwarded!(captured, setup) do
    captured_headers = Map.new(captured.headers)
    codex_version = CodexClientIdentity.version()

    assert captured_headers["authorization"] == "Bearer upstream-token"
    assert captured_headers["accept"] in ["application/json", "text/event-stream"]
    assert captured_headers["content-type"] == "application/json"
    assert captured_headers["user-agent"] == "codex_cli_rs/#{codex_version}"
    assert captured_headers["originator"] == CodexClientIdentity.originator()
    assert captured_headers["version"] == codex_version

    refute Map.has_key?(captured_headers, "cookie")
    refute Map.has_key?(captured_headers, "idempotency-key")
    refute Map.has_key?(captured_headers, "x-request-id")
    refute Map.has_key?(captured_headers, "x-openai-internal-codex-responses-lite")
    refute Map.has_key?(captured_headers, "x-codex-unapproved")
    refute Map.has_key?(captured_headers, "x-openai-unapproved")
    refute Map.has_key?(captured_headers, "x-unrelated-lineage")
    refute inspect(captured.headers) =~ setup.authorization
    refute inspect(captured.headers) =~ setup.raw_key
    refute inspect(captured.headers) =~ "lineage-client-cookie=secret"
    refute inspect(captured.headers) =~ "lineage-client-idempotency-secret"
    refute inspect(captured.headers) =~ "lineage-client-accept"
    refute inspect(captured.headers) =~ "lineage-request-correlation"
    refute inspect(captured.headers) =~ "lineage-spoofed-lite"
    refute inspect(captured.headers) =~ "lineage-unapproved-codex"
    refute inspect(captured.headers) =~ "lineage-unapproved-openai"
    refute inspect(captured.headers) =~ "lineage-unrelated"
  end

  defp hashed_window_session_key(raw_window_id) do
    digest =
      :crypto.hash(:sha256, raw_window_id)
      |> Base.encode16(case: :lower)

    "x-codex-window-id:" <> digest
  end

  defp assert_lineage_metadata_not_persisted!(setup, metadata) do
    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    attempts =
      Repo.all(
        from(a in Attempt,
          join: r in Request,
          on: a.request_id == r.id,
          where: r.pool_id == ^setup.pool.id
        )
      )

    logs = RequestLogs.list(setup.pool.id, limit: 10)

    refute_lineage_text!(inspect(Enum.map(requests, & &1.request_metadata)), metadata)
    refute_lineage_text!(inspect(Enum.map(attempts, & &1.response_metadata)), metadata)
    refute_lineage_text!(inspect(logs.items), metadata)
  end

  defp assert_client_metadata_not_persisted!(setup, metadata) do
    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    attempts =
      Repo.all(
        from(a in Attempt,
          join: r in Request,
          on: a.request_id == r.id,
          where: r.pool_id == ^setup.pool.id
        )
      )

    sessions = Repo.all(from(s in CodexSession))
    turns = Repo.all(from(t in CodexTurn))
    audit_events = Repo.all(from(e in AuditEvent))
    logs = RequestLogs.list(setup.pool.id, limit: 10)

    persistence_text =
      inspect({requests, attempts, sessions, turns, audit_events, logs.items})

    refute_client_metadata_text!(persistence_text, metadata)
  end

  defp assert_code_mode_turn_metadata_not_persisted!(setup, metadata) do
    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    attempts =
      Repo.all(
        from(a in Attempt,
          join: r in Request,
          on: a.request_id == r.id,
          where: r.pool_id == ^setup.pool.id
        )
      )

    sessions = Repo.all(from(s in CodexSession, where: s.pool_id == ^setup.pool.id))
    request_ids = Enum.map(requests, & &1.id)
    turns = Repo.all(from(t in CodexTurn, where: t.request_id in ^request_ids))
    audit_events = Repo.all(from(e in AuditEvent, where: e.pool_id == ^setup.pool.id))
    logs = RequestLogs.list(setup.pool.id, limit: 10)
    persistence_text = inspect({requests, attempts, sessions, turns, audit_events, logs.items})

    for sentinel <- [
          metadata.turn_metadata,
          metadata.synthetic_tool_name,
          metadata.synthetic_tool_handler,
          metadata.non_ascii_sentinel,
          metadata.nested_sentinel,
          metadata.existing_client_metadata
        ] do
      refute persistence_text =~ sentinel
    end
  end

  defp assert_turn_state_not_persisted!(setup, turn_state) do
    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))

    attempts =
      Repo.all(
        from(a in Attempt,
          join: r in Request,
          on: a.request_id == r.id,
          where: r.pool_id == ^setup.pool.id
        )
      )

    sessions = Repo.all(from(s in CodexSession, where: s.pool_id == ^setup.pool.id))
    turns = Repo.all(from(t in CodexTurn))
    audit_events = Repo.all(from(e in AuditEvent))
    logs = RequestLogs.list(setup.pool.id, limit: 10)

    persistence_text =
      inspect({requests, attempts, sessions, turns, audit_events, logs.items})

    refute persistence_text =~ turn_state
  end

  defp backend_chat_completed_upstream do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_backend_chat_reasoning_policy",
           "status" => "completed",
           "model" => "provider-gpt-test-model",
           "output" => [
             %{
               "type" => "message",
               "content" => [%{"type" => "output_text", "text" => "synthetic answer"}]
             }
           ],
           "usage" => %{"input_tokens" => 4, "output_tokens" => 6, "total_tokens" => 10}
         }
       }}
    ])
  end

  defp refute_lineage_text!(text, metadata) do
    refute text =~ metadata.turn_metadata
    refute text =~ metadata.forked_thread_id
    refute text =~ metadata.request_kind
    refute text =~ metadata.window_id
    refute text =~ metadata.installation_id
    refute text =~ metadata.parent_thread_id
    refute text =~ metadata.subagent
    refute text =~ metadata.inference_call_id
    refute text =~ metadata.compaction_source_window_id
    refute text =~ metadata.compaction_target_window_id
    refute text =~ metadata.compaction_strategy
    refute text =~ metadata.compaction_trigger
  end

  defp refute_client_metadata_text!(text, metadata) do
    refute text =~ metadata.turn_metadata
    refute text =~ metadata.forked_thread_id
    refute text =~ metadata.window_id
    refute text =~ metadata.sentinel
    refute text =~ "existing-client-metadata"
  end

  defp ascii_only?(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.all?(&(&1 < 128))
  end

  defp pruned_control_plane_requests do
    [
      {"GET", "/backend-api/codex/thread/goal/get?thread_id=absent", nil},
      {"POST", "/backend-api/codex/thread/goal/get", "application/json"},
      {"POST", "/backend-api/codex/thread/goal/set", "application/json"},
      {"POST", "/backend-api/codex/thread/goal/clear", "application/json"},
      {"POST", "/backend-api/codex/analytics-events/events", "application/json"},
      {"POST", "/backend-api/codex/memories/trace_summarize", "application/json"},
      {"POST", "/backend-api/codex/realtime/calls", "application/sdp"},
      {"POST", "/backend-api/codex/safety/arc", "application/json"},
      {"GET", "/backend-api/codex/agent-identities/jwks?kid=absent", nil},
      {"GET", "/backend-api/wham/agent-identities/jwks?kid=absent", nil}
    ]
  end

  defp dispatch_pruned_control_plane_request(conn, "GET", path, _content_type) do
    get(conn, path)
  end

  defp dispatch_pruned_control_plane_request(conn, "POST", path, "application/sdp") do
    post_raw_runtime(conn, path, "v=0\r\ns=codex-pooler-test\r\n", "application/sdp")
  end

  defp dispatch_pruned_control_plane_request(conn, "POST", path, _content_type) do
    post_raw_runtime(conn, path, ~s({"sentinel":"not parsed"}), "application/json")
  end

  defp post_json_runtime_with_headers(conn, path, payload, headers) do
    post_raw_runtime(conn, path, CodexPooler.JSON.encode!(payload), "application/json", headers)
  end

  defp post_raw_runtime(conn, path, body, content_type, headers \\ []) do
    Plug.Test.conn("POST", path, body)
    |> Map.update!(:req_headers, fn headers ->
      headers
      |> Enum.reject(fn {name, _value} -> name in ["content-type", "authorization"] end)
      |> then(&[{"content-type", content_type} | &1])
    end)
    |> put_runtime_req_headers(headers)
    |> copy_auth_header(conn)
    |> @endpoint.call(@endpoint.init([]))
  end

  defp put_runtime_req_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {name, value}, conn ->
      put_req_header(conn, name, value)
    end)
  end

  defp copy_auth_header(conn, source_conn) do
    case get_req_header(source_conn, "authorization") do
      [value | _rest] -> put_req_header(conn, "authorization", value)
      [] -> conn
    end
  end

  defp post_backend_response(setup, headers, payload) do
    payload = Map.put(payload, "model", setup.model.exposed_model_id)

    build_conn()
    |> auth(setup)
    |> put_request_headers(headers)
    |> post("/backend-api/codex/responses", payload)
  end

  defp put_request_headers(conn, headers) do
    Enum.reduce(headers, conn, fn {key, value}, conn -> put_req_header(conn, key, value) end)
  end

  defp register_previous_response_anchor!(auth, assignment, previous_response_id) do
    session = register_session_header_anchor!(auth, assignment, "previous-anchor-session")

    assert :ok =
             Gateway.register_codex_session_continuity(
               session,
               %{},
               CodexPooler.JSON.encode!(%{"id" => previous_response_id})
             )

    session
  end

  defp register_session_header_anchor!(auth, assignment, session_header) do
    {:ok, session} = Gateway.start_codex_session(auth, %{session_header: session_header})
    pin_session_to_assignment!(session, assignment)
  end

  defp pin_session_to_assignment!(session, assignment) do
    session
    |> Ecto.Changeset.change(%{pool_upstream_assignment_id: assignment.id})
    |> Repo.update!()
  end

  defp assert_usage_probe_then_response(upstream) do
    assert [
             usage_request,
             response_request
           ] = FakeUpstream.requests(upstream)

    assert usage_request.path == "/backend-api/wham/usage"
    {usage_request, response_request}
  end

  defp assert_usage_probe_requests(upstream) do
    assert [usage_request] = FakeUpstream.requests(upstream)

    assert usage_request.path == "/backend-api/wham/usage"
    usage_request
  end

  defp assert_windowless_backend_lifecycle!(conn, usage_payload, opts) do
    response_id = Keyword.fetch!(opts, :response_id)
    upstream = start_windowless_lifecycle_upstream(usage_payload, response_id)
    setup = gateway_setup(upstream, quota?: false)

    assert {:ok, refreshed_identity} =
             PoolReconciliation.refresh_quota_from_usage(setup.identity, setup.assignment)

    snapshot =
      refreshed_identity
      |> Repo.reload!()
      |> Map.fetch!(:metadata)
      |> Map.fetch!(AccountAvailabilityStore.metadata_key())

    assert Map.keys(snapshot) |> Enum.sort() ==
             ~w(credential_epoch observed_at state version)

    assert snapshot["version"] == 1
    assert snapshot["state"] == "available"
    assert snapshot["credential_epoch"] == 1
    assert {:ok, _observed_at, 0} = DateTime.from_iso8601(snapshot["observed_at"])
    assert QuotaWindows.list_quota_windows(refreshed_identity) == []

    conn =
      conn
      |> auth(setup)
      |> post("/backend-api/codex/responses", %{
        "model" => setup.model.exposed_model_id,
        "input" => native_text_input("windowless lifecycle request")
      })

    assert %{"id" => ^response_id, "object" => "response"} = json_response(conn, 200)
    assert model_dispatch_count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.response_status_code == 200

    assert get_in(request.request_metadata, ["quota_decision", "routing_state"]) ==
             "windowless_provider_available"

    assert get_in(request.request_metadata, [
             "quota_decision",
             "windowless_provider_available_candidate_count"
           ]) == 1

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.attempt_number == 1
    assert attempt.status == "succeeded"
    assert attempt.upstream_status_code == 200
    assert attempt.pool_upstream_assignment_id == setup.assignment.id
    assert attempt.upstream_identity_id == setup.identity.id

    assert [_settlement] =
             Repo.all(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
               )
             )

    metadata_text = inspect({request.request_metadata, attempt.response_metadata})

    Enum.each(
      Keyword.fetch!(opts, :forbidden_values) ++
        [
          setup.identity.chatgpt_account_id,
          setup.authorization,
          setup.raw_key,
          "windowless lifecycle request",
          response_id,
          "upstream-token"
        ],
      fn forbidden_value -> refute metadata_text =~ forbidden_value end
    )

    setup
  end

  defp start_windowless_lifecycle_upstream(usage_payload, response_id) do
    start_upstream(windowless_lifecycle_mode(usage_payload, response_id))
  end

  defp windowless_lifecycle_mode(usage_payload, response_id) do
    {:path_json,
     %{
       "/backend-api/wham/usage" => {200, usage_payload},
       "/backend-api/codex/usage" => {200, usage_payload},
       "/backend-api/codex/responses" =>
         {200,
          %{
            "id" => response_id,
            "object" => "response",
            "status" => "completed",
            "output" => [],
            "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
          }}
     }}
  end

  defp model_dispatch_count(upstream) do
    Enum.count(FakeUpstream.requests(upstream), &(&1.path == "/backend-api/codex/responses"))
  end

  defp mark_pinned_assignment_reauth_required!(setup) do
    setup.identity
    |> Ecto.Changeset.change(%{
      status: "reauth_required",
      metadata: %{
        "base_url" => setup.identity.metadata["base_url"],
        "token_refresh" => %{
          "status" => "reauth_required",
          "reason" => %{
            "code" => "refresh_token_revoked",
            "message" => "synthetic refresh state"
          }
        }
      }
    })
    |> Repo.update!()

    setup.assignment
    |> Ecto.Changeset.change(%{
      health_status: "disabled",
      eligibility_status: "ineligible"
    })
    |> Repo.update!()
  end

  defp assert_pinned_reauth_recovery_response!(conn) do
    assert get_resp_header(conn, "x-codex-recovery-kind") == ["restart_with_full_context"]

    assert %{
             "error" => %{
               "code" => "pinned_continuation_reauth_required",
               "retryable" => false,
               "requires_new_upstream_session" => true,
               "recovery_kind" => "restart_with_full_context",
               "recovery" => recovery
             }
           } = json_response(conn, 503)

    assert recovery["kind"] == "restart_with_full_context"
    assert recovery["anchor_removal"]["body"] == ["previous_response_id"]

    assert recovery["anchor_removal"]["headers"] == [
             "x-codex-previous-response-id",
             "x-codex-turn-state",
             "x-codex-window-id",
             "x-codex-session-id",
             "session-id",
             "x-session-id",
             "x-session-affinity",
             "session_id",
             "x-codex-conversation-id"
           ]
  end

  defp assert_pinned_unavailable_recovery_response!(conn) do
    assert get_resp_header(conn, "x-codex-recovery-kind") == ["restart_with_full_context"]

    assert %{
             "error" => %{
               "code" => "pinned_continuation_unavailable",
               "retryable" => false,
               "requires_new_upstream_session" => true,
               "recovery_kind" => "restart_with_full_context",
               "recovery" => recovery
             }
           } = json_response(conn, 503)

    assert recovery["kind"] == "restart_with_full_context"
    assert recovery["anchor_removal"]["body"] == ["previous_response_id"]
  end

  defp assert_pinned_unavailable_metadata!(
         request,
         assignment,
         identity,
         pin_reason,
         internal_reason
       ) do
    assert %{
             "denial_family" => "pinned_continuation_unavailable",
             "continuity_family" => "pinned_codex_session",
             "pin_mode" => "hard",
             "pin_reason" => ^pin_reason,
             "internal_reason" => ^internal_reason,
             "pool_upstream_assignment_id" => assignment_id,
             "upstream_identity_id" => identity_id,
             "operator_action" => operator_action
           } = request.request_metadata["continuity_denial"]

    assert assignment_id == assignment.id
    assert identity_id == identity.id
    assert is_binary(operator_action)
    assert operator_action != ""
  end

  defp assert_file_assignment_conflict_without_recovery!(conn) do
    assert get_resp_header(conn, "x-codex-recovery-kind") == []

    assert %{"error" => %{"code" => "file_assignment_conflict"} = error} =
             json_response(conn, 409)

    refute Map.has_key?(error, "requires_new_upstream_session")
    refute Map.has_key?(error, "recovery_kind")
    refute Map.has_key?(error, "recovery")
  end

  defp full_failure_sentinels do
    suffix = System.unique_integer([:positive]) |> Integer.to_string()

    %{
      message: Enum.join(["message", "projection", suffix], "-"),
      body: Enum.join(["body", "projection", suffix], "-"),
      code: Enum.join(["identity", suffix, "idempotency"], "."),
      param: Enum.join(["identity_" <> suffix, "idempotency_key"], ".")
    }
  end

  defp full_failure_payload(sentinels) do
    %{
      "error" => %{
        "code" => sentinels.code,
        "message" => sentinels.message,
        "param" => sentinels.param,
        "provider_body" => sentinels.body,
        "type" => "invalid_request_error"
      }
    }
  end

  defp relayed_full_failure_body(sentinels) do
    %{
      "error" => %{
        "type" => "invalid_request_error",
        "code" => sentinels.code,
        "param" => sentinels.param,
        # Built from the relayed code and param, not from the provider message
        # (codex-pooler-findings#173): Full and the non-Full relay use one
        # constructor, so serving mode no longer decides what a client is told.
        "message" => "upstream rejected parameter #{sentinels.param} (#{sentinels.code})"
      }
    }
  end

  defp full_failure_sentinels_absent?(observables, sentinels) do
    serialized = inspect(observables, limit: :infinity, printable_limit: :infinity)
    Enum.all?(Map.values(sentinels), &(not String.contains?(serialized, &1)))
  end

  defp canonical_full_failure_response?(response, status) do
    response.status == status and
      CodexPooler.JSON.decode(response.resp_body) == {:ok, @canonical_full_failure_body}
  end

  defp unchanged_upstream_body?(response, upstream_body) do
    response.resp_body == CodexPooler.JSON.encode!(upstream_body)
  end

  defp legacy_compatibility_refusal_error do
    %{
      "type" => "invalid_request_error",
      "code" => "legacy_compatibility_error",
      "param" => "legacy_field",
      "message" => "upstream rejected parameter legacy_field (legacy_compatibility_error); upstream status 422"
    }
  end

  defp legacy_compatibility_failure_body do
    %{
      "error" => %{
        "code" => "legacy_compatibility_error",
        "detail" => %{"classification" => "legacy"},
        "message" => "legacy compatibility response",
        "param" => "legacy_field",
        "type" => "invalid_request_error"
      }
    }
  end

  defp insert_model_serving_override!(pool_id, exposed_model_id, mode) do
    timestamp = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Repo.insert!(%ModelServingOverride{
      pool_id: pool_id,
      exposed_model_id: exposed_model_id,
      mode: mode,
      created_at: timestamp,
      updated_at: timestamp
    })
  end

  defp put_model_serving_mode!(setup, mode) do
    case Repo.get_by(ModelServingOverride,
           pool_id: setup.pool.id,
           exposed_model_id: setup.model.exposed_model_id
         ) do
      nil ->
        insert_model_serving_override!(setup.pool.id, setup.model.exposed_model_id, mode)

      override ->
        override
        |> Ecto.Changeset.change(
          mode: mode,
          updated_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
        )
        |> Repo.update!()
    end
  end

  defp backend_mode_matrix_payload(setup, :chat, stream?) do
    %{
      "model" => setup.model.exposed_model_id,
      "messages" => [%{"role" => "user", "content" => "synthetic backend mode input"}],
      "stream" => stream?
    }
  end

  defp backend_mode_matrix_payload(setup, :responses, stream?) do
    %{
      "model" => setup.model.exposed_model_id,
      "input" => [
        %{
          "type" => "message",
          "role" => "user",
          "content" => [%{"type" => "input_text", "text" => "synthetic backend mode input"}]
        }
      ],
      "stream" => stream?
    }
  end

  defp backend_mode_matrix_upstream(:chat, _stream?) do
    FakeUpstream.sse_stream([
      {"response.created",
       %{
         "type" => "response.created",
         "response" => %{"id" => "resp_backend_mode_matrix", "status" => "in_progress"}
       }},
      {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic backend mode answer"}},
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_backend_mode_matrix",
           "status" => "completed",
           "model" => "provider-gpt-test-model",
           "output" => [],
           "usage" => %{"input_tokens" => 2, "output_tokens" => 3, "total_tokens" => 5}
         }
       }}
    ])
  end

  defp backend_mode_matrix_upstream(:responses, true) do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_backend_mode_matrix",
           "status" => "completed",
           "output" => []
         }
       }}
    ])
  end

  defp backend_mode_matrix_upstream(:responses, false) do
    FakeUpstream.json_response(%{
      "id" => "resp_backend_mode_matrix",
      "object" => "response",
      "status" => "completed",
      "output" => []
    })
  end

  defp assert_backend_mode_matrix_response!(response, :chat, false) do
    assert %{"id" => "resp_backend_mode_matrix", "object" => "chat.completion"} =
             json_response(response, 200)
  end

  defp assert_backend_mode_matrix_response!(response, :chat, true) do
    assert response.status == 200
    assert [content_type] = get_resp_header(response, "content-type")
    assert content_type =~ "text/event-stream"
    assert response.resp_body =~ "chat.completion.chunk"
    assert response.resp_body =~ "synthetic backend mode answer"
  end

  defp assert_backend_mode_matrix_response!(response, :responses, false) do
    assert %{"id" => "resp_backend_mode_matrix", "object" => "response"} =
             json_response(response, 200)
  end

  defp assert_backend_mode_matrix_response!(response, :responses, true) do
    assert response.status == 200
    assert [content_type] = get_resp_header(response, "content-type")
    assert content_type =~ "text/event-stream"
    assert response.resp_body =~ "response.completed"
  end

  defp assert_backend_mode_matrix_headers!(full_capture, lite_capture) do
    mode_header = "x-openai-internal-codex-responses-lite"
    full_headers = Map.new(full_capture.headers)
    lite_headers = Map.new(lite_capture.headers)

    refute Map.has_key?(full_headers, mode_header)
    assert lite_headers[mode_header] == "true"
    assert comparable_backend_headers(full_headers) == comparable_backend_headers(lite_headers)
  end

  defp comparable_backend_headers(headers) do
    Map.drop(headers, [
      "x-openai-internal-codex-responses-lite",
      "content-length",
      "host",
      "authorization",
      "chatgpt-account-id"
    ])
  end

  defp assert_backend_mode_matrix_bodies!(full_capture, lite_capture, _kind) do
    mode_specific_keys = ["input", "instructions", "reasoning", "parallel_tool_calls"]

    assert Map.drop(full_capture.json, mode_specific_keys) ==
             Map.drop(lite_capture.json, mode_specific_keys)

    assert get_in(lite_capture.json, ["reasoning", "context"]) == "all_turns"
    assert lite_capture.json["parallel_tool_calls"] == false
    assert is_list(full_capture.json["input"])
    assert is_list(lite_capture.json["input"])
    assert Enum.drop(lite_capture.json["input"], 1) == full_capture.json["input"]
  end

  defp assert_backend_mode_matrix_metadata!(setup, modes) do
    expected_keys = [
      "model_serving_mode_configured",
      "model_serving_mode",
      "model_serving_mode_source"
    ]

    requests =
      Repo.all(
        from(r in Request,
          where: r.pool_id == ^setup.pool.id,
          order_by: [asc: r.admitted_at]
        )
      )

    assert length(requests) == length(modes)

    for {request, mode} <- Enum.zip(requests, modes) do
      expected = %{
        "model_serving_mode_configured" => mode,
        "model_serving_mode" => mode,
        "model_serving_mode_source" => "override"
      }

      assert request.status == "succeeded"
      assert Map.take(request.request_metadata["routing"], expected_keys) == expected

      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert attempt.status == "succeeded"
      assert Map.take(attempt.response_metadata["routing"], expected_keys) == expected
    end
  end

  defp backend_namespace_tool do
    %{
      "type" => "namespace",
      "name" => "fixture_namespace",
      "description" => "Synthetic namespace tools",
      "encrypted" => true,
      "unknown_namespace_key" => %{"encrypted" => true, "preserve" => [1, nil, false]},
      "tools" => [
        %{
          "type" => "function",
          "name" => "namespaced_lookup",
          "strict" => false,
          "encrypted" => true,
          "parameters" => backend_function_schema(),
          "unknown_function_key" => %{"encrypted" => true}
        },
        %{
          "type" => "namespace",
          "name" => "nested_namespace",
          "tools" => [%{"type" => "future_tool", "encrypted" => true}],
          "unknown_nested_key" => true
        }
      ]
    }
  end

  defp backend_ordinary_function_tool do
    %{
      "type" => "function",
      "name" => "ordinary_lookup",
      "strict" => false,
      "encrypted" => true,
      "parameters" => backend_function_schema()
    }
  end

  defp backend_function_schema do
    %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "properties" => %{
        "mode" => %{"const" => "fast", "title" => "drop me", "encrypted" => true},
        "nested" => %{
          "properties" => %{"value" => %{"type" => "string", "encrypted" => true}},
          "required" => ["value"],
          "encrypted" => true
        }
      },
      "required" => ["mode"],
      "additionalProperties" => false,
      "encrypted" => true
    }
  end

  defp lowered_backend_function_schema do
    %{
      "type" => "object",
      "properties" => %{
        "mode" => %{"enum" => ["fast"]},
        "nested" => %{
          "type" => "object",
          "properties" => %{"value" => %{"type" => "string"}},
          "required" => ["value"]
        }
      },
      "required" => ["mode"],
      "additionalProperties" => false
    }
  end

  defp issue_78_durable_accounting_counts do
    %{
      requests: Repo.aggregate(Request, :count),
      attempts: Repo.aggregate(Attempt, :count),
      ledger_entries: Repo.aggregate(LedgerEntry, :count),
      request_log_facts: Repo.aggregate(RequestLogFact, :count)
    }
  end

  defp pre_dispatch_durable_counts do
    %{
      requests: Repo.aggregate(Request, :count),
      attempts: Repo.aggregate(Attempt, :count),
      file_records: Repo.aggregate(FileRecord, :count)
    }
  end

  defp start_invalid_content_length_server! do
    {:ok, listen_socket} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, reuseaddr: true])

    {:ok, port} = :inet.port(listen_socket)
    parent = self()
    served_ref = make_ref()

    pid =
      spawn_link(fn ->
        {:ok, socket} = :gen_tcp.accept(listen_socket)
        _request = read_raw_http_request(socket)

        :ok =
          :gen_tcp.send(socket, [
            "HTTP/1.1 200 OK\r\n",
            "content-type: application/json\r\n",
            "content-length: +0\r\n",
            "connection: close\r\n\r\n"
          ])

        :gen_tcp.close(socket)
        :gen_tcp.close(listen_socket)
        send(parent, {served_ref, :served})
      end)

    on_exit(fn ->
      if Process.alive?(pid), do: Process.exit(pid, :kill)
      :gen_tcp.close(listen_socket)
    end)

    %{base_url: "http://127.0.0.1:#{port}", served_ref: served_ref}
  end

  defp read_raw_http_request(socket, acc \\ "") do
    case :gen_tcp.recv(socket, 0, 1_000) do
      {:ok, data} ->
        acc = acc <> data

        if raw_http_request_complete?(acc) do
          acc
        else
          read_raw_http_request(socket, acc)
        end

      {:error, _reason} ->
        acc
    end
  end

  defp raw_http_request_complete?(data) do
    case :binary.split(data, "\r\n\r\n") do
      [headers, body] ->
        case Regex.run(~r/\r\ncontent-length:\s*(\d+)/i, "\r\n" <> headers, capture: :all_but_first) do
          [length] -> byte_size(body) >= String.to_integer(length)
          nil -> true
        end

      _incomplete ->
        false
    end
  end

  defp retry_preamble_event(event_type, response_id, model \\ nil)

  defp retry_preamble_event("response.created", response_id, model) do
    response =
      %{"id" => response_id, "status" => "in_progress"}
      |> then(fn response ->
        if is_binary(model),
          do: Map.put(response, "headers", %{"OpenAI-Model" => model}),
          else: response
      end)

    {"response.created", %{"type" => "response.created", "response" => response}}
  end

  defp retry_preamble_event("response.in_progress", response_id, _model),
    do:
      {"response.in_progress",
       %{
         "type" => "response.in_progress",
         "response" => %{"id" => response_id, "status" => "in_progress"}
       }}

  defp retry_completed_event(response_id),
    do: {"response.completed", retry_completed_payload(response_id)}

  defp retry_completed_payload(response_id) do
    %{
      "type" => "response.completed",
      "response" => %{
        "id" => response_id,
        "status" => "completed",
        "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
      }
    }
  end

  defp retry_metadata_fixture(candidate) do
    %{
      response_id: "resp_retry_metadata_#{candidate}",
      model: "fixture-metadata-model-#{candidate}",
      verification: "fixture-verification-#{candidate}",
      moderation: "fixture-moderation-#{candidate}",
      safety_reason: "fixture-safety-reason-#{candidate}",
      turn_state: "fixture-turn-state-#{candidate}"
    }
  end

  defp retry_response_metadata_event(fixture),
    do: {"response.metadata", retry_response_metadata_payload(fixture)}

  defp retry_response_metadata_payload(fixture) do
    %{
      "type" => "response.metadata",
      "sequence_number" => 1,
      "response_id" => fixture.response_id,
      "headers" => %{
        "OpenAI-Model" => fixture.model,
        "x-codex-turn-state" => fixture.turn_state
      },
      "metadata" => %{
        "type" => "safety_buffering",
        "openai_verification_recommendation" => [fixture.verification],
        "openai_chatgpt_moderation_metadata" => %{"presentation" => fixture.moderation},
        "use_cases" => ["fixture-use-case"],
        "reasons" => [fixture.safety_reason],
        "retry_model" => fixture.model
      }
    }
  end

  defp retry_candidate_http_header(header_name, fixture),
    do: {header_name, retry_header_value(header_name, fixture)}

  defp retry_header_value("openai-model", fixture), do: fixture.model
  defp retry_header_value("x-codex-turn-state", fixture), do: fixture.turn_state

  defp streamed_response_events(body) do
    {blocks, _residue} = SSEParser.complete_sse_blocks(body, bounded?: false)

    Enum.flat_map(blocks, fn block ->
      {_event, decoded} = SSEParser.stream_block_event(block)

      if is_binary(decoded["type"]), do: [decoded], else: []
    end)
  end

  defp continuity_alias_session_id(setup, alias) do
    TransportEnvelope.continuity_alias_session_id(%{pool_id: setup.pool.id, api_key_id: setup.api_key.id}, alias)
  end
end
