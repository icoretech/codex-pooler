defmodule CodexPoolerWeb.V1.ResponsesWebsocketProgrammaticTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [
      auth: 2,
      await_public_websocket_upgrade: 2,
      gateway_setup: 1,
      gateway_setup: 2,
      mint_websocket_new!: 4,
      public_websocket_receive_text!: 3,
      public_websocket_send_text!: 4,
      start_public_endpoint!: 0,
      start_public_endpoint_with_server!: 0,
      start_upstream: 1
    ]

  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request, RequestLogs}
  alias CodexPooler.Events
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.OpenAICompatibility.Responses, as: ResponsesCompat
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Payloads.CompactionTrigger
  alias CodexPooler.Gateway.Transports.Admission
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol

  alias CodexPooler.Gateway.Persistence.{
    BridgeOwnerLease,
    BridgeSessionAlias,
    CodexSession,
    CodexTurn,
    IdempotencyKey,
    RoutingCircuitState
  }

  alias CodexPooler.Pools.ModelServingOverride
  alias CodexPooler.Repo
  alias CodexPoolerWeb.Runtime.BackendCodexTestSupport

  @websocket_frame_timeout 2_000

  for mode <- ~w(full lite) do
    @tag :access_programs
    test "public websocket preserves access programs in #{mode}" do
      upstream = start_upstream(completed_websocket_response("access_programs"))
      setup = gateway_setup(upstream)
      put_public_model_serving_mode!(setup, unquote(mode))
      port = start_public_endpoint!()
      {conn, websocket, ref} = public_v1_websocket_connect!(port, setup, "access-programs-#{System.unique_integer([:positive])}")

      try do
        baseline = settled_post_upgrade_counts!(upstream)
        {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"input" => "synthetic invalid request", "access_programs" => %{"cyber" => "unknown"}})
        {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
        assert %{"type" => "error", "status" => 400, "error" => %{"code" => "invalid_request", "param" => "access_programs.cyber"}} = CodexPooler.JSON.decode!(frame)
        assert lifecycle_counts(upstream) == baseline

        for value <- ~w(standard daybreak_blue daybreak_red), reduce: {conn, websocket} do
          {conn, websocket} ->
            {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"input" => "synthetic access program request", "access_programs" => %{"cyber" => value}})
            {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
            assert List.last(frames)["type"] == "response.completed"
            assert List.last(FakeUpstream.requests(upstream)).json["access_programs"] == %{"cyber" => value}
            {conn, websocket}
        end
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  test "public websocket helper preserves every co-decoded Mint text frame in FIFO order" do
    websocket = %Mint.WebSocket{}

    {:ok, _websocket, first_data} = Mint.WebSocket.encode(websocket, {:text, "first"})
    {:ok, _websocket, second_data} = Mint.WebSocket.encode(websocket, {:text, "second"})

    ref = make_ref()

    on_exit(fn ->
      Process.delete({BackendCodexTestSupport, :public_websocket_text_queue, ref})
    end)

    assert {:ok, decoded_websocket, "first"} =
             BackendCodexTestSupport.decode_public_websocket_text(
               websocket,
               ref,
               [{:data, ref, first_data <> second_data}]
             )

    assert {nil, ^decoded_websocket, "second"} =
             public_websocket_receive_text!(nil, decoded_websocket, ref)
  end

  for {request_ttl, breakpoint, breakpoint_label} <- [{"30m", %{"mode" => "explicit", "ttl" => "12h"}, "12h"}, {"12h", %{"mode" => "explicit"}, "inherited"}] do
    @tag :prompt_cache_adaptation
    test "GET /v1/responses websocket adapts request cache TTL #{request_ttl} with #{breakpoint_label} breakpoint" do
      upstream = start_upstream(completed_websocket_response("resp_v1_websocket_prompt_cache"))
      setup = gateway_setup(upstream)
      assert :ok = Events.subscribe_pool(setup.pool)
      port = start_public_endpoint!()

      {conn, websocket, ref} =
        public_v1_websocket_connect!(
          port,
          setup,
          "prompt-cache-v1-websocket-#{System.unique_integer([:positive])}"
        )

      try do
        {conn, websocket} =
          send_response_create!(conn, websocket, ref, setup, %{
            "prompt_cache_key" => "v1-websocket-cache-key",
            "prompt_cache_options" => %{"mode" => "explicit", "ttl" => unquote(request_ttl)},
            "input" => [
              %{
                "type" => "message",
                "role" => "user",
                "content" => [
                  %{
                    "type" => "input_text",
                    "text" => "v1 websocket prompt cache content",
                    "prompt_cache_breakpoint" => unquote(Macro.escape(breakpoint))
                  }
                ]
              }
            ]
          })

        {conn, _websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
        assert Enum.map(frames, & &1["type"]) == ["response.completed"]

        assert [captured] = FakeUpstream.requests(upstream)
        assert captured.method == "WEBSOCKET"
        assert captured.path == "/backend-api/codex/responses"
        assert captured.json["prompt_cache_key"] == "v1-websocket-cache-key"
        refute Map.has_key?(captured.json, "prompt_cache_options")
        refute inspect(captured.json) =~ "prompt_cache_breakpoint"

        assert_successful_websocket_lifecycle!(setup)

        assert [request] =
                 Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

        assert [attempt] =
                 Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

        assert attempt.response_metadata["prompt_cache_controls_downgraded"] == true
        refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")
        conn
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  # codex issue 46632: the provider answered `gpt-6-astra` with a response
  # object declaring `gpt-5.6-luna`. The attempt keeps the model it sent and
  # the one the first lifecycle event declared, so the substitution is visible.
  test "GET /v1/responses websocket records the model the upstream declared it served" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.created",
             %{
               "type" => "response.created",
               "response" => %{
                 "id" => "resp_v1_websocket_served",
                 "status" => "in_progress",
                 "model" => "gpt-served-variant",
                 "output" => []
               }
             }},
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_v1_websocket_served",
                 "status" => "completed",
                 "model" => "gpt-served-variant",
                 "output" => [],
                 "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "served-model-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic served model websocket request"
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.created", "response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.json["model"] == setup.model.upstream_model_id

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.requested_model == setup.model.exposed_model_id

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.transport == "websocket"
      assert attempt.status == "succeeded"
      assert attempt.upstream_model_id == setup.model.upstream_model_id
      assert attempt.served_model == "gpt-served-variant"

      assert %{items: [log], total: 1} =
               RequestLogs.list(setup.pool, filters: %{request_id: request.id})

      assert log.upstream_model == setup.model.upstream_model_id
      assert log.served_model == "gpt-served-variant"
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  # findings#239: the public websocket carries no native controls, so a
  # provider `headers` object is dropped from every relayed event, top-level
  # and nested under `response`, not only from the terminal.
  test "GET /v1/responses websocket relays no provider event header objects" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.created",
             %{
               "type" => "response.created",
               "headers" => %{
                 "openai-model" => "gpt-event-header-sentinel",
                 "x-codex-primary-used-percent" => "42"
               },
               "response" => %{
                 "id" => "resp_v1_websocket_event_headers",
                 "status" => "in_progress",
                 "output" => [],
                 "headers" => %{"openai-model" => "gpt-nested-header-sentinel"}
               }
             }},
            {"response.output_text.delta",
             %{
               "type" => "response.output_text.delta",
               "delta" => "hello",
               "headers" => %{"x-reasoning-included" => "delta-header-sentinel"}
             }},
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_v1_websocket_event_headers",
                 "status" => "completed",
                 "output" => [],
                 "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "event-headers-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic event header websocket request",
          "stream" => true
        })

      {conn, websocket, frames} = receive_raw_websocket_until_terminal!(conn, websocket, ref, [])
      decoded = Enum.map(frames, &CodexPooler.JSON.decode!/1)

      assert Enum.map(decoded, & &1["type"]) == [
               "response.created",
               "response.output_text.delta",
               "response.completed"
             ]

      for frame <- frames do
        refute frame =~ ~s("headers")
        refute frame =~ "-sentinel"
      end

      for event <- decoded do
        refute Map.has_key?(event, "headers")

        case event["response"] do
          %{} = response -> refute Map.has_key?(response, "headers")
          _absent -> :ok
        end
      end

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :ultrafast_service_tier
  test "GET /v1/responses websocket forwards and settles an advertised ultrafast terminal" do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_v1_websocket_ultrafast",
                 "status" => "completed",
                 "service_tier" => "ultrafast",
                 "output" => [],
                 "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
               }
             }}
          ],
          done: false
        )
      )

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{"service_tiers" => [%{"id" => "ultrafast"}]}
        }
      )

    ultrafast_pricing =
      BackendCodexTestSupport.pricing_snapshot!(setup.model, %{
        config: BackendCodexTestSupport.pricing_config(%{"service_tier" => "ultrafast"}),
        input_token_micros: Decimal.new(100),
        output_token_micros: Decimal.new(200)
      })

    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "ultrafast-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic ultrafast websocket request",
          "service_tier" => "ultrafast"
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])

      assert [
               %{
                 "type" => "response.completed",
                 "response" => %{
                   "id" => "resp_v1_websocket_ultrafast",
                   "service_tier" => "ultrafast"
                 }
               }
             ] = frames

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["service_tier"] == "ultrafast"

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.endpoint == "/v1/responses"
      assert request.transport == "websocket"
      assert request.status == "succeeded"
      assert request.requested_service_tier == "ultrafast"
      assert request.actual_service_tier == "ultrafast"
      assert request.service_tier == "ultrafast"
      assert request.request_metadata["pricing"]["requested_service_tier"] == "ultrafast"
      assert request.request_metadata["pricing"]["actual_service_tier"] == "ultrafast"
      assert request.request_metadata["pricing"]["service_tier"] == "ultrafast"

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.transport == "websocket"
      assert attempt.status == "succeeded"
      assert attempt.pricing_snapshot_id == ultrafast_pricing.id

      assert [settlement] =
               Repo.all(
                 from(entry in LedgerEntry,
                   where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
                 )
               )

      assert settlement.pricing_snapshot_id == ultrafast_pricing.id
      assert Decimal.equal?(settlement.settled_cost_micros, Decimal.new(400))
      assert settlement.details["requested_service_tier"] == "ultrafast"
      assert settlement.details["actual_service_tier"] == "ultrafast"
      assert settlement.details["service_tier"] == "ultrafast"

      assert %{items: [log], total: 1} =
               RequestLogs.list(setup.pool, filters: %{request_id: request.id})

      assert log.transport == "websocket"
      assert log.status == "succeeded"
      assert log.requested_service_tier == "ultrafast"
      assert log.actual_service_tier == "ultrafast"
      assert log.service_tier == "ultrafast"
      assert log.cost.status == "priced"
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :ultrafast_service_tier
  test "GET /v1/responses websocket rejects ultrafast against priority-only metadata before dispatch" do
    upstream = start_upstream(completed_websocket_response("must_not_dispatch_ultrafast"))

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{"service_tiers" => [%{"id" => "priority"}]}
        }
      )

    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "priority-only-ultrafast-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic unsupported ultrafast websocket request",
          "service_tier" => "ultrafast"
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 503,
               "error" => %{"code" => "no_compatible_backend", "param" => "model"}
             } = CodexPooler.JSON.decode!(frame)

      assert FakeUpstream.count(upstream) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      assert ledger_entry_count("reservation") == 0
      assert ledger_entry_count("settlement") == 0

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 0,
        attempts: 0,
        reservations: 0,
        settlements: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket relays a stateless programmatic replay and finalizes metadata-only" do
    upstream =
      start_upstream(
        FakeUpstream.delayed_sse_stream(programmatic_response_events(),
          done: false,
          interval_ms: 25
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "programmatic-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(programmatic_replay_payload(setup))
        )

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])

      assert Enum.map(frames, & &1["type"]) == [
               "response.output_item.added",
               "response.output_item.added",
               "response.output_item.done",
               "response.completed"
             ]

      streamed_item_types =
        frames
        |> Enum.filter(&(&1["type"] == "response.output_item.added"))
        |> Enum.map(&get_in(&1, ["item", "type"]))

      assert streamed_item_types == ["program", "function_call"]

      assert Enum.count(frames, &(&1["type"] == "response.completed")) == 1

      assert %{"response" => %{"output" => completed_output}} =
               Enum.find(frames, &(&1["type"] == "response.completed"))

      assert Enum.map(completed_output, & &1["type"]) == [
               "program",
               "function_call",
               "function_call_output",
               "program_output"
             ]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["type"] == "response.create"
      assert captured.json["stream"] == true
      assert captured.json["store"] == false
      assert captured.json["generate"] == true

      assert Enum.map(captured.json["input"], & &1["type"]) == [
               "program",
               "function_call",
               "function_call_output",
               "program_output"
             ]

      assert get_in(captured.json, ["input", Access.at(1), "caller", "type"]) == "program"
      assert get_in(captured.json, ["input", Access.at(2), "caller", "type"]) == "direct"

      assert captured.json["tools"] |> Enum.map(& &1["type"]) == ["function"]
      refute Map.has_key?(captured.json, "tool_choice")

      assert get_in(captured.json, ["tools", Access.at(0), "allowed_callers"]) == [
               "direct",
               "programmatic"
             ]

      assert is_map(get_in(captured.json, ["tools", Access.at(0), "output_schema"]))

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.endpoint == "/v1/responses"
      assert request.transport == "websocket"
      assert request.status == "succeeded"

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.transport == "websocket"
      assert attempt.status == "succeeded"

      assert Repo.aggregate(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
               ),
               :count
             ) == 1

      persistence_text =
        inspect({request.request_metadata, attempt.response_metadata, RequestLogs.list(setup.pool)})

      for sentinel <- programmatic_sentinels() do
        refute persistence_text =~ sentinel
      end

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :tool_result_previous_response
  test "GET /v1/responses websocket forwards a named standalone continuation with its anchor" do
    anchor = "resp_v1_websocket_standalone_anchor"

    # The anchor turn carries no previous response; the named standalone
    # continuation must keep its anchor on the same physical connection.
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_turn(1, completed_websocket_frames(anchor), forbidden: ["previous_response_id"]),
          strict_native_turn(
            1,
            completed_websocket_frames("resp_v1_websocket_standalone_continuation"),
            equals: %{"previous_response_id" => anchor, "input.0.type" => "item_reference"}
          )
        ])
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "standalone-continuation-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic anchor request"
        })

      {conn, websocket, first_frames} =
        receive_websocket_until_terminal!(conn, websocket, ref, [])

      assert [%{"type" => "response.completed", "response" => %{"id" => ^anchor}}] =
               first_frames

      input = [
        %{"type" => "item_reference", "id" => "msg_websocket_standalone_reference"},
        %{
          "type" => "function_call_output",
          "name" => "lookup_fixture",
          "output" => %{"ok" => true}
        }
      ]

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "previous_response_id" => anchor,
          "input" => input
        })

      {conn, websocket, second_frames} =
        receive_websocket_until_terminal!(conn, websocket, ref, [])

      assert [
               %{
                 "type" => "response.completed",
                 "response" => %{"id" => "resp_v1_websocket_standalone_continuation"}
               }
             ] = second_frames

      assert [_first_request, second_request] = FakeUpstream.requests(upstream)
      assert second_request.method == "WEBSOCKET"
      assert second_request.path == "/backend-api/codex/responses"
      assert second_request.json["type"] == "response.create"
      assert second_request.json["previous_response_id"] == anchor
      assert second_request.json["input"] == input
      assert :ok = FakeUpstream.verify!(upstream)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket returns a typed anchor miss from a reused upstream connection" do
    refusal = CodexPooler.JSON.encode!(%{"type" => "error", "status" => 400, "error" => %{"type" => "invalid_request_error", "message" => "Invalid `previous_response_id`."}})

    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_turn(1, completed_websocket_frames("resp_actual_opener"), forbidden: ["previous_response_id"]),
          strict_native_turn(1, FakeUpstream.websocket_text_frames([refusal]), equals: %{"previous_response_id" => "resp_other_anchor"})
        ])
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()
    {conn, websocket, ref} = public_v1_websocket_connect!(port, setup, "anchor-miss-#{System.unique_integer([:positive])}")

    try do
      {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"input" => "synthetic opener"})
      {conn, websocket, _frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"previous_response_id" => "resp_other_anchor", "input" => [%{"type" => "function_call_output", "call_id" => "call_synthetic", "output" => "synthetic"}]})
      {_conn, _websocket, frames} = receive_websocket_until_terminal_or_error!(conn, websocket, ref, [])
      assert [%{"type" => "error", "status" => 400, "error" => %{"code" => "previous_response_not_found", "param" => "previous_response_id"}}] = frames
      assert FakeUpstream.count(upstream) == 2
      assert :ok = FakeUpstream.verify!(upstream)
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket keeps the socket reusable after a misalignment policy terminal" do
    provider_wording = "Provider policy wording must not persist."

    policy_terminal =
      websocket_frames([
        {"response.failed",
         %{
           "type" => "response.failed",
           "sequence_number" => 41,
           "headers" => %{"authorization" => "must-not-survive"},
           "response" => %{
             "id" => "resp_public_policy_terminal",
             "status" => "failed",
             "error" => %{
               "type" => "provider_policy_type",
               "code" => "misalignment_policy_violation",
               "message" => provider_wording,
               "param" => "provider.policy.param",
               "provider_sibling" => "must-not-survive"
             }
           },
           "ordinary_sibling" => "must-not-survive"
         }}
      ])

    # The ordinary turn after the policy terminal must reuse the same physical
    # upstream connection.
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_turn(1, policy_terminal),
          strict_native_turn(1, completed_websocket_frames("resp_after_public_policy_terminal"))
        ])
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "policy-terminal-reuse-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic policy terminal turn"
        })

      {conn, websocket, failed_frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "response.failed",
               "sequence_number" => 41,
               "response" => %{
                 "status" => "failed",
                 "error" => %{
                   "type" => "invalid_request_error",
                   "code" => "misalignment_policy_violation",
                   "message" => ^provider_wording
                 }
               }
             } = CodexPooler.JSON.decode!(failed_frame)

      refute failed_frame =~ "provider.policy.param"
      refute failed_frame =~ "provider_policy_type"
      refute failed_frame =~ "provider_sibling"
      refute failed_frame =~ "ordinary_sibling"
      refute failed_frame =~ "authorization"

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{
                          "request_id" => failed_request_id,
                          "status" => "failed"
                        }
                      }},
                     @websocket_frame_timeout

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic ordinary turn after policy terminal"
        })

      {conn, websocket, completed_frame} =
        public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "response.completed",
               "response" => %{"id" => "resp_after_public_policy_terminal"}
             } = CodexPooler.JSON.decode!(completed_frame)

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{
                          "request_id" => succeeded_request_id,
                          "status" => "succeeded"
                        }
                      }},
                     @websocket_frame_timeout

      assert FakeUpstream.count(upstream) == 2
      assert FakeUpstream.websocket_connection_count(upstream) == 1

      requests =
        Repo.all(
          from(request in Request,
            where: request.pool_id == ^setup.pool.id,
            order_by: [asc: request.admitted_at]
          )
        )

      assert [failed_request, succeeded_request] = requests
      assert failed_request.id == failed_request_id
      assert succeeded_request.id == succeeded_request_id
      assert failed_request.status == "failed"
      assert failed_request.retry_count == 0
      assert failed_request.last_error_code == "misalignment_policy_violation"
      assert succeeded_request.status == "succeeded"

      assert [failed_attempt] =
               Repo.all(
                 from(attempt in Attempt,
                   where: attempt.request_id == ^failed_request.id
                 )
               )

      assert failed_attempt.status == "failed"
      assert failed_attempt.retryable == false
      assert failed_attempt.network_error_code == "misalignment_policy_violation"

      assert failed_attempt.error_message ==
               "This request was blocked due to a misalignment policy violation."

      for request <- requests do
        assert Repo.aggregate(
                 from(entry in LedgerEntry,
                   where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
                 ),
                 :count
               ) == 1
      end

      assert Repo.all(RoutingCircuitState) == []

      persistence_text =
        inspect({requests, Repo.all(Attempt), RequestLogs.list(setup.pool)})

      refute persistence_text =~ provider_wording
      refute persistence_text =~ "provider.policy.param"
      refute persistence_text =~ "provider_policy_type"
      refute persistence_text =~ "provider_sibling"
      assert :ok = FakeUpstream.verify!(upstream)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket forwards exact web search domain filters without external access" do
    tool = %{
      "type" => "web_search",
      "filters" => %{
        "allowed_domains" => [" Example.COM ", "example.com", "Example.COM"],
        "blocked_domains" => [" blocked.example ", "blocked.example", "blocked.example"]
      }
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.completed",
             %{
               "type" => "response.completed",
               "response" => %{
                 "id" => "resp_v1_websocket_web_search_domain_filters",
                 "status" => "completed",
                 "output" => [],
                 "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
               }
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "web-search-filters-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => "synthetic websocket filtered web search request",
            "stream" => false,
            "store" => true,
            "generate" => true,
            "tools" => [tool]
          })
        )

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "response.completed",
               "response" => %{"id" => "resp_v1_websocket_web_search_domain_filters"}
             } = CodexPooler.JSON.decode!(frame)

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["tools"] == [tool]
      assert captured.json["stream"] == true
      assert captured.json["store"] == false
      refute Map.has_key?(hd(captured.json["tools"]), "external_web_access")

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :responses_allowed_tools
  test "GET /v1/responses websocket characterizes function-only namespace choices" do
    upstream = start_upstream(completed_websocket_response("resp_ws_function_namespace"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    namespace_tool = %{
      "type" => "namespace",
      "name" => "functions",
      "description" => "Synthetic function namespace",
      "tools" => [
        %{
          "type" => "function",
          "name" => "namespace_function_fixture",
          "description" => "Synthetic namespace function",
          "parameters" => %{"type" => "object", "properties" => %{}}
        }
      ]
    }

    tool_choice = %{"type" => "function", "name" => "namespace_function_fixture"}

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "function-namespace-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic function namespace websocket request",
          "tools" => [namespace_tool],
          "tool_choice" => tool_choice
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["tools"] == [namespace_tool]
      assert captured.json["tool_choice"] == tool_choice

      assert_successful_websocket_lifecycle!(setup)
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  # The reserved `collaboration` namespace must reach the provider exactly as the client declared it, `encrypted: true`
  # markers included, or the provider refuses the declaration (`400 invalid_request_error`, param `tools`); an ordinary
  # top-level function still loses the marker.
  for mode <- ~w(full lite) do
    test "GET /v1/responses websocket keeps encrypted markers inside namespace functions in #{mode}" do
      upstream = start_upstream(completed_websocket_response("resp_ws_encrypted_namespace"))
      setup = gateway_setup(upstream)
      put_public_model_serving_mode!(setup, unquote(mode))
      port = start_public_endpoint!()
      message = %{"type" => "string", "description" => "Message text to queue on the target agent.", "encrypted" => true}
      parameters = %{"type" => "object", "properties" => %{"target" => %{"type" => "string", "description" => "Agent to message."}, "message" => message}, "required" => ["target", "message"], "additionalProperties" => false}
      send_message = %{"type" => "function", "name" => "send_message", "description" => "Send a message to an existing agent.", "strict" => false, "parameters" => parameters}
      namespace_tool = %{"type" => "namespace", "name" => "collaboration", "description" => "Tools for spawning and managing sub-agents.", "tools" => [send_message]}
      flat_tool = %{send_message | "name" => "send_note"}
      {conn, websocket, ref} = public_v1_websocket_connect!(port, setup, "encrypted-namespace-#{System.unique_integer([:positive])}")

      try do
        {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"input" => "synthetic encrypted namespace websocket request", "tools" => [namespace_tool, flat_tool]})
        {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
        assert List.last(frames)["type"] == "response.completed"

        assert [captured] = FakeUpstream.requests(upstream)
        assert captured.method == "WEBSOCKET"

        manifest =
          case unquote(mode) do
            "full" -> captured.json["tools"]
            "lite" -> Enum.find_value(captured.json["input"], fn item -> item["type"] == "additional_tools" && item["tools"] end)
          end

        assert [^namespace_tool, captured_flat] = manifest
        assert get_in(captured_flat, ["parameters", "properties", "message"]) == Map.delete(message, "encrypted")
        {conn, websocket}
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  @tag :responses_allowed_tools
  test "GET /v1/responses websocket forwards allowed tools in exact caller order" do
    upstream = start_upstream(completed_websocket_response("resp_ws_allowed_tools"))
    setup = gateway_setup(upstream)
    put_public_model_serving_mode!(setup, "full")
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    tools = allowed_tools_declarations()
    allowed_tools = allowed_tools_selection()

    tool_choice = %{"type" => "allowed_tools", "mode" => "required", "tools" => allowed_tools}

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "allowed-tools-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic allowed tools websocket request",
          "tools" => tools,
          "tool_choice" => tool_choice
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["tool_choice"] === tool_choice
      assert captured.json["tool_choice"]["tools"] === allowed_tools

      assert [forwarded_function, forwarded_custom | forwarded_builtins] =
               captured.json["tools"]

      assert forwarded_function ==
               allowed_tools_declarations()
               |> List.first()
               |> Map.put("parameters", allowed_tools_lowered_schema())

      assert forwarded_custom == Enum.at(allowed_tools_declarations(), 1)
      assert forwarded_builtins == Enum.drop(allowed_tools_declarations(), 2)

      assert_successful_websocket_lifecycle!(setup)
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :responses_allowed_tools
  test "GET /v1/responses websocket rejects malformed allowed tools before accounting" do
    upstream = start_upstream(completed_websocket_response("must_not_dispatch_allowed_tools"))
    setup = gateway_setup(upstream)
    put_public_model_serving_mode!(setup, "full")
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "malformed-allowed-tools-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      malformed_choice = %{
        "type" => "allowed_tools",
        "mode" => "required",
        "tools" => [%{"type" => "function", "name" => "undeclared_fixture"}]
      }

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic malformed allowed tools websocket request",
          "tools" => allowed_tools_declarations(),
          "tool_choice" => malformed_choice
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(frame) == %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "message" => "tool_choice shape is not translatable",
                 "param" => "tool_choice"
               }
             }

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      refute_received {Events, %{reason: "request_finalized"}}
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :responses_allowed_tools
  test "GET /v1/responses websocket rejects valid allowed tools in Lite after request creation" do
    upstream =
      start_upstream(completed_websocket_response("must_not_dispatch_lite_allowed_tools"))

    setup = gateway_setup(upstream)
    put_public_model_serving_mode!(setup, "lite")
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "lite-allowed-tools-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)
      allowed_tools = allowed_tools_selection()

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic Lite allowed tools websocket request",
          "tools" => allowed_tools_declarations(),
          "tool_choice" => %{
            "type" => "allowed_tools",
            "mode" => "required",
            "tools" => allowed_tools
          }
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "unsupported_parameter",
                 "message" => "Unsupported parameter: tool_choice",
                 "param" => "tool_choice"
               }
             } = CodexPooler.JSON.decode!(frame)

      assert FakeUpstream.count(upstream) == 0

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.transport == "websocket"
      assert request.status == "rejected"
      assert request.last_error_code == "unsupported_parameter"
      assert request.request_metadata["gateway_denial"]["param"] == "tool_choice"

      assert Repo.aggregate(
               from(attempt in Attempt, where: attempt.request_id == ^request.id),
               :count
             ) == 0

      assert Repo.aggregate(
               from(entry in LedgerEntry, where: entry.request_id == ^request.id),
               :count
             ) == 0

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 0,
        requests: 1,
        attempts: 0,
        ledger_entries: 0,
        turns: 0,
        reservations: 0,
        settlements: 0,
        idempotency_keys: 0,
        sessions: 0,
        owner_leases: 0,
        session_aliases: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket forwards mixed namespaced custom tools without metadata leakage" do
    upstream = start_upstream(completed_websocket_response("resp_ws_namespace_custom_definition"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()
    prompt_marker = "synthetic websocket namespaced custom prompt marker"
    description_marker = "synthetic websocket namespaced custom description marker"
    custom_input_marker = "synthetic_websocket_namespaced_custom_input_marker"
    grammar_marker = ~s(start: "#{custom_input_marker}")

    namespace_tool = %{
      "type" => "namespace",
      "name" => "functions",
      "description" => "Synthetic mixed namespace",
      "tools" => [
        %{
          "type" => "function",
          "name" => "namespaced_function_fixture",
          "description" => "Synthetic adjacent function",
          "parameters" => %{"type" => "object", "properties" => %{}}
        },
        %{
          "type" => "custom",
          "name" => "namespaced_custom_fixture",
          "description" => description_marker,
          "format" => %{
            "type" => "grammar",
            "definition" => grammar_marker,
            "syntax" => "lark"
          }
        }
      ]
    }

    tool_choice = %{"type" => "custom", "name" => "namespaced_custom_fixture"}

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "namespace-custom-definition-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => prompt_marker,
          "tools" => [namespace_tool],
          "tool_choice" => tool_choice
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["tools"] == [namespace_tool]
      assert captured.json["tool_choice"] == tool_choice

      assert_successful_websocket_lifecycle!(setup)

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      persistence_text =
        inspect({request.request_metadata, attempt.response_metadata, RequestLogs.list(setup.pool)})

      for marker <- [prompt_marker, description_marker, grammar_marker, custom_input_marker] do
        refute persistence_text =~ marker
      end

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  for topology <- [:direct, :local_owner] do
    @tag topology: topology
    test "GET /v1/responses #{topology} websocket restores omitted and null declared custom namespaces",
         %{topology: topology} do
      if topology == :local_owner, do: enable_owner_forwarding!()
      name = "websocket_restored_custom_fixture"

      output = [
        %{
          "type" => "custom_tool_call",
          "name" => name,
          "call_id" => "call_websocket_omitted",
          "input" => "websocket_omitted"
        },
        %{
          "type" => "custom_tool_call",
          "name" => name,
          "namespace" => nil,
          "call_id" => "call_websocket_null",
          "input" => "websocket_null"
        },
        %{
          "type" => "custom_tool_call",
          "name" => name,
          "namespace" => "provider.websocket",
          "call_id" => "call_websocket_explicit",
          "input" => "websocket_explicit"
        }
      ]

      upstream =
        start_upstream(completed_websocket_response("resp_ws_restored_custom_namespaces", output))

      setup = gateway_setup(upstream)
      assert :ok = Events.subscribe_pool(setup.pool)
      port = start_public_endpoint!()

      {conn, websocket, ref} =
        public_v1_websocket_connect!(
          port,
          setup,
          "namespace-restoration-#{System.unique_integer([:positive])}"
        )

      try do
        {conn, websocket} =
          send_response_create!(conn, websocket, ref, setup, %{
            "input" => "synthetic websocket namespace restoration",
            "tools" => [
              %{
                "type" => "namespace",
                "name" => "functions",
                "description" => "Synthetic websocket namespace",
                "tools" => [%{"type" => "custom", "name" => name}]
              }
            ]
          })

        {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
        assert [%{"type" => "response.completed", "response" => %{"output" => calls}}] = frames

        assert Enum.map(calls, & &1["namespace"]) == [
                 "functions",
                 "functions",
                 "provider.websocket"
               ]

        {conn, websocket} =
          send_response_create!(conn, websocket, ref, setup, %{
            "input" => "synthetic next turn without tool declarations"
          })

        {_conn, _websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
        assert [%{"type" => "response.completed", "response" => %{"output" => calls}}] = frames
        assert Enum.map(calls, & &1["namespace"]) == [nil, nil, "provider.websocket"]

        {conn, websocket}
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  test "GET /v1/responses websocket rejects a Lite namespaced custom choice before upstream dispatch" do
    upstream =
      start_upstream(completed_websocket_response("should_not_dispatch_lite_namespace_choice"))

    setup = gateway_setup(upstream)
    put_public_model_serving_mode!(setup, "lite")
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    namespace_tool = %{
      "type" => "namespace",
      "name" => "functions",
      "description" => "Synthetic Lite namespace",
      "tools" => [
        %{
          "type" => "function",
          "name" => "lite_namespaced_function_fixture",
          "description" => "Synthetic Lite function",
          "parameters" => %{"type" => "object", "properties" => %{}}
        },
        %{
          "type" => "custom",
          "name" => "lite_namespaced_custom_fixture",
          "format" => %{
            "type" => "grammar",
            "definition" => ~s(start: "lite_namespaced_custom_input"),
            "syntax" => "lark"
          }
        }
      ]
    }

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "lite-namespace-custom-choice-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic Lite namespaced custom websocket request",
          "tools" => [namespace_tool],
          "tool_choice" => %{"type" => "custom", "name" => "lite_namespaced_custom_fixture"}
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "code" => "unsupported_parameter",
                 "param" => "tool_choice"
               }
             } = CodexPooler.JSON.decode!(frame)

      assert FakeUpstream.count(upstream) == 0

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.status == "rejected"
      assert request.last_error_code == "unsupported_parameter"
      assert request.request_metadata["gateway_denial"]["param"] == "tool_choice"

      assert Repo.aggregate(
               from(attempt in Attempt, where: attempt.request_id == ^request.id),
               :count
             ) == 0

      assert Repo.aggregate(
               from(entry in LedgerEntry, where: entry.request_id == ^request.id),
               :count
             ) == 0

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 0,
        requests: 1,
        attempts: 0,
        ledger_entries: 0,
        turns: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket forwards a custom definition and typed named choice exactly" do
    upstream = start_upstream(completed_websocket_response("resp_ws_custom_definition"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    custom_tool = %{
      "type" => "custom",
      "name" => "synthetic_custom_tool",
      "description" => "Synthetic grammar tool",
      "defer_loading" => true,
      "allowed_callers" => ["programmatic", "direct", "programmatic"],
      "format" => %{
        "type" => "grammar",
        "definition" => "start: SYNTHETIC\nSYNTHETIC: /synthetic-[0-9]+/",
        "syntax" => "lark"
      }
    }

    tool_choice = %{"type" => "custom", "name" => custom_tool["name"]}

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "custom-definition-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic custom websocket input",
          "tools" => [custom_tool],
          "tool_choice" => tool_choice
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["tools"] == [custom_tool]
      assert captured.json["tool_choice"] == tool_choice

      assert_successful_websocket_lifecycle!(setup)
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects a Lite named custom choice before dispatch" do
    upstream = start_upstream(completed_websocket_response("should_not_dispatch_lite_choice"))
    setup = gateway_setup(upstream)
    put_public_model_serving_mode!(setup, "lite")
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    custom_tool = %{
      "type" => "custom",
      "name" => "lite_websocket_choice_fixture",
      "description" => "Synthetic Lite websocket choice fixture",
      "format" => %{
        "type" => "grammar",
        "definition" => ~s(start: "responses_tool"),
        "syntax" => "lark"
      }
    }

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "lite-custom-choice-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = lifecycle_counts(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic Lite custom websocket request",
          "tools" => [custom_tool],
          "tool_choice" => %{"type" => "custom", "name" => custom_tool["name"]}
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "code" => "unsupported_parameter",
                 "param" => "tool_choice"
               }
             } = CodexPooler.JSON.decode!(frame)

      assert FakeUpstream.count(upstream) == 0
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert request.status == "rejected"
      assert request.last_error_code == "unsupported_parameter"
      assert request.request_metadata["gateway_denial"]["param"] == "tool_choice"
      assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 0

      assert Repo.aggregate(
               from(entry in LedgerEntry, where: entry.request_id == ^request.id),
               :count
             ) == 0

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 0,
        requests: 1,
        attempts: 0,
        ledger_entries: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket forwards repaired nested object and array schema nodes" do
    upstream = start_upstream(completed_websocket_response("resp_ws_nested_repair"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    parameters = repairable_nested_parameters()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "nested-repair-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic nested repair websocket input",
          "tools" => [
            %{
              "type" => "function",
              "name" => "repair_nested_fixture",
              "parameters" => parameters,
              "strict" => true
            }
          ]
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert [captured] = FakeUpstream.requests(upstream)
      assert [captured_tool] = captured.json["tools"]
      repaired = captured_tool["parameters"]

      assert get_in(repaired, ["properties", "config", "type"]) == "object"

      assert get_in(repaired, ["properties", "config", "properties", "entries", "type"]) ==
               "array"

      assert get_in(repaired, [
               "properties",
               "config",
               "properties",
               "entries",
               "items",
               "type"
             ]) == "object"

      assert repaired == repaired_nested_parameters()
      refute Map.has_key?(get_in(parameters, ["properties", "config"]), "type")

      assert_successful_websocket_lifecycle!(setup)
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects a malformed post-upgrade frame and recovers once" do
    upstream = start_upstream(completed_websocket_response("resp_ws_recovery_valid"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "malformed-recovery-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic malformed websocket input",
          "tools" => [
            %{
              "type" => "custom",
              "name" => "invalid_custom_fixture",
              "format" => %{"type" => "text", "unexpected" => true}
            }
          ]
        })

      {conn, websocket, error_frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "param" => "tools"
               }
             } = CodexPooler.JSON.decode!(error_frame)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      refute_received {Events, %{reason: "request_finalized"}}

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic valid recovery websocket input"
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]

      assert_successful_websocket_lifecycle!(setup)

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 1,
        requests: 1,
        attempts: 1,
        ledger_entries: 3,
        turns: 1,
        reservations: 1,
        settlements: 1,
        idempotency_keys: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :issue_78
  test "GET /v1/responses websocket rejects a strict array root and recovers on the same socket" do
    upstream = start_upstream(completed_websocket_response("resp_ws_issue_78_recovery"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "strict-array-recovery-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic invalid strict array root input",
          "text" => %{
            "format" => %{
              "type" => "json_schema",
              "name" => "strict_array_root_fixture",
              "strict" => true,
              "schema" => %{"type" => "array", "items" => %{"type" => "string"}}
            }
          }
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_json_schema",
                 "param" => "text.format.schema"
               }
             } = CodexPooler.JSON.decode!(frame)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      refute_received {Events, %{reason: "request_finalized"}}

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic valid object root recovery input",
          "text" => %{
            "format" => %{
              "type" => "json_schema",
              "name" => "object_root_recovery_fixture",
              "strict" => true,
              "schema" => %{
                "type" => "object",
                "properties" => %{"result" => %{"type" => "string"}},
                "required" => ["result"],
                "additionalProperties" => false
              }
            }
          }
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]
      assert_successful_websocket_lifecycle!(setup)

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 1,
        requests: 1,
        attempts: 1,
        ledger_entries: 3,
        turns: 1,
        reservations: 1,
        settlements: 1,
        idempotency_keys: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects malformed caller, tool, and program output before dispatch" do
    upstream =
      start_upstream(FakeUpstream.sse_stream(programmatic_response_events(), done: false))

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "malformed-programmatic-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        Enum.reduce(malformed_programmatic_payloads(setup), {conn, websocket}, fn payload, {conn, websocket} ->
          post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

          {conn, websocket} =
            public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(payload))

          {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

          assert %{"type" => "error", "status" => 400, "error" => error} =
                   CodexPooler.JSON.decode!(frame)

          assert error["code"] == "invalid_request"
          assert error["param"] in ["input", "tools"]
          assert lifecycle_counts(upstream) == post_upgrade_baseline
          refute_received {Events, %{reason: "request_finalized"}}
          {conn, websocket}
        end)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects reserved metadata before dispatch" do
    upstream =
      start_upstream(FakeUpstream.sse_stream(programmatic_response_events(), done: false))

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "reserved-tool-metadata-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => [
              %{
                "type" => "function_call_output",
                "call_id" => "call_reserved_tool_metadata",
                "output" => "synthetic reserved tool metadata output",
                "internal_chat_message_metadata_passthrough" => %{
                  "executed_tool_calls" => "RESERVED_TOOL_METADATA_SENTINEL"
                }
              }
            ],
            "stream" => true
          })
        )

      {conn, websocket, error_frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "error" => %{"code" => "invalid_request", "param" => "input"}
             } = CodexPooler.JSON.decode!(error_frame)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      refute_received {Events, %{reason: "request_finalized"}}

      persistence_text = inspect(RequestLogs.list(setup.pool))

      refute error_frame =~ "internal_chat_message_metadata_passthrough"
      refute error_frame =~ "RESERVED_TOOL_METADATA_SENTINEL"
      refute persistence_text =~ "internal_chat_message_metadata_passthrough"
      refute persistence_text =~ "RESERVED_TOOL_METADATA_SENTINEL"

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket preserves replay-proven compaction variants as new chains" do
    upstream = start_upstream(completed_websocket_response("resp_ws_compaction_replay"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    {server, port} = start_public_endpoint_with_server!()
    user_item = compaction_replay_user_item()
    post_setup_baseline = lifecycle_counts(upstream)

    Enum.with_index(replay_proven_compaction_items(), 1)
    |> Enum.each(fn {compaction_item, index} ->
      {conn, websocket, ref} =
        public_v1_websocket_connect!(
          port,
          setup,
          "compaction-replay-#{index}-#{System.unique_integer([:positive])}"
        )

      assert {:ok, [downstream_pid]} = ThousandIsland.connection_pids(server)
      downstream_monitor = Process.monitor(downstream_pid)

      try do
        input = [compaction_item, user_item]

        payload = %{
          "type" => "response.create",
          "model" => setup.model.exposed_model_id,
          "input" => input,
          "stream" => false,
          "store" => true,
          "generate" => true
        }

        refute Map.has_key?(payload, "previous_response_id")

        {{conn, _websocket, frames}, log} =
          with_log(fn ->
            {conn, websocket} =
              public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(payload))

            {conn, websocket, frames} =
              receive_websocket_until_terminal!(conn, websocket, ref, [])

            assert_receive {Events,
                            %{
                              reason: "request_finalized",
                              payload: %{"status" => "succeeded"}
                            }},
                           @websocket_frame_timeout

            {conn, websocket, frames}
          end)

        assert Enum.map(frames, & &1["type"]) == ["response.completed"]

        assert frames == [completed_public_websocket_frame("resp_ws_compaction_replay")]

        assert List.last(FakeUpstream.requests(upstream)).json["input"] == input,
               "compaction replay variant #{index} changed before upstream dispatch"

        public_capture = List.last(FakeUpstream.requests(upstream))

        refute inspect(public_capture.json) =~ "native_compaction_admission"
        refute inspect(public_capture.json) =~ "owner_admission_capability"
        refute inspect(public_capture.json) =~ "runtime_admission_proof"

        for opaque_value <- compaction_replay_opaque_values() do
          refute log =~ opaque_value
        end

        upstream_pid = sole_upstream_websocket_pid!(upstream)
        upstream_monitor = Process.monitor(upstream_pid)
        Mint.HTTP.close(conn)

        assert_receive {:DOWN, ^downstream_monitor, :process, ^downstream_pid, _reason}, 2_000
        assert_receive {:DOWN, ^upstream_monitor, :process, ^upstream_pid, _reason}, 7_000
      after
        Mint.HTTP.close(conn)
      end
    end)

    captured_inputs =
      for captured <- FakeUpstream.requests(upstream) do
        assert captured.method == "WEBSOCKET"
        assert captured.path == "/backend-api/codex/responses"
        assert captured.json["type"] == "response.create"
        assert captured.json["stream"] == true
        assert captured.json["store"] == false
        assert captured.json["generate"] == true
        refute Map.has_key?(captured.json, "previous_response_id")
        captured.json["input"]
      end

    assert captured_inputs ==
             Enum.map(replay_proven_compaction_items(), &[&1, user_item])

    assert_lifecycle_delta!(post_setup_baseline, lifecycle_counts(upstream), %{
      upstream_requests: 4,
      requests: 4,
      attempts: 4,
      reservations: 4,
      settlements: 4
    })

    requests = Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

    attempts =
      Repo.all(from(attempt in Attempt, where: attempt.request_id in ^Enum.map(requests, & &1.id)))

    assert length(requests) == 4
    assert Enum.all?(requests, &(&1.status == "succeeded" and &1.transport == "websocket"))
    assert length(attempts) == 4
    assert Enum.all?(attempts, &(&1.status == "succeeded" and &1.transport == "websocket"))

    persistence_text =
      inspect({
        Enum.map(requests, & &1.request_metadata),
        Enum.map(attempts, & &1.response_metadata),
        RequestLogs.list(setup.pool)
      })

    refute persistence_text =~ "native_compaction_admission"
    refute persistence_text =~ "owner_admission_capability"
    refute persistence_text =~ "runtime_admission_proof"

    for opaque_value <- compaction_replay_opaque_values() do
      refute persistence_text =~ opaque_value
    end
  end

  test "compaction replay keeps HTTP and websocket output envelopes equivalent" do
    shared_response = %{
      "id" => "resp_compaction_transport_parity",
      "object" => "response",
      "status" => "completed",
      "output" => [
        %{
          "type" => "reasoning",
          "id" => "rs_compaction_parity",
          "summary" => []
        },
        %{
          "type" => "message",
          "id" => "msg_compaction_parity",
          "role" => "assistant",
          "status" => "completed",
          "content" => [
            %{
              "type" => "output_text",
              "text" => "synthetic transport parity reply",
              "annotations" => []
            }
          ]
        }
      ],
      "usage" => %{
        "input_tokens" => 7,
        "input_tokens_details" => %{"cached_tokens" => 0},
        "output_tokens" => 5,
        "output_tokens_details" => %{"reasoning_tokens" => 2},
        "total_tokens" => 12
      }
    }

    shared_events = [
      {"response.created",
       %{
         "type" => "response.created",
         "response" => %{
           "id" => "resp_compaction_transport_parity",
           "object" => "response",
           "status" => "in_progress",
           "output" => []
         }
       }},
      {"response.output_text.delta",
       %{
         "type" => "response.output_text.delta",
         "item_id" => "msg_compaction_parity",
         "output_index" => 1,
         "content_index" => 0,
         "delta" => "synthetic transport parity reply"
       }},
      {"response.completed", %{"type" => "response.completed", "response" => shared_response}}
    ]

    input = [
      %{
        "type" => "compaction",
        "encrypted_content" => "opaque-transport-parity-compaction",
        "id" => "cmp_transport_parity"
      },
      compaction_replay_user_item()
    ]

    http_upstream = start_upstream(FakeUpstream.sse_stream(shared_events))
    http_setup = gateway_setup(http_upstream)

    json_conn =
      build_conn()
      |> auth(http_setup)
      |> post("/v1/responses", %{
        "model" => http_setup.model.exposed_model_id,
        "store" => false,
        "stream" => false,
        "input" => input
      })

    http_json_envelope = json_response(json_conn, 200)

    sse_conn =
      build_conn()
      |> auth(http_setup)
      |> post("/v1/responses", %{
        "model" => http_setup.model.exposed_model_id,
        "store" => false,
        "stream" => true,
        "input" => input
      })

    assert sse_conn.status == 200
    http_events = public_sse_events(sse_conn.resp_body)

    ws_upstream = start_upstream(FakeUpstream.sse_stream(shared_events, done: false))
    ws_setup = gateway_setup(ws_upstream)
    port = start_public_endpoint!()

    ws_streaming_frames = parity_websocket_frames!(port, ws_setup, input, true)
    ws_terminal_frames = parity_websocket_frames!(port, ws_setup, input, false)

    # Streaming clients observe the same synthesized event sequence on both
    # transports, and every event envelope matches modulo the per-transport
    # sequence counter.
    assert Enum.map(http_events, & &1["event"]) == [
             "response.created",
             "response.output_text.delta",
             "response.completed"
           ]

    assert Enum.map(http_events, & &1["event"]) == Enum.map(ws_streaming_frames, & &1["type"])

    for {%{"data" => sse_event}, ws_frame} <- Enum.zip(http_events, ws_streaming_frames) do
      assert Map.delete(sse_event, "sequence_number") == Map.delete(ws_frame, "sequence_number")
    end

    # Websocket clients always observe the relayed event stream: the client
    # stream flag does not change the delivered frame sequence.
    assert ws_terminal_frames == ws_streaming_frames

    %{"data" => sse_terminal} = List.last(http_events)
    ws_streaming_terminal = List.last(ws_streaming_frames)
    ws_terminal = List.last(ws_terminal_frames)
    assert ws_terminal["type"] == "response.completed"

    # The normalized terminal response object is byte-equivalent across JSON,
    # SSE, and both websocket modes: same envelope, same output ordering, same
    # usage.
    sse_envelope = sse_terminal["response"]

    assert http_json_envelope == sse_envelope
    assert sse_envelope == ws_streaming_terminal["response"]
    assert sse_envelope == ws_terminal["response"]

    output_shape = Enum.map(sse_envelope["output"], &{&1["type"], &1["id"]})
    assert output_shape == Enum.map(http_json_envelope["output"], &{&1["type"], &1["id"]})
    assert {"message", "msg_compaction_parity"} in output_shape
    assert sse_envelope["output"] != []
    assert http_json_envelope["usage"] == sse_envelope["usage"]
    assert sse_envelope["usage"]["total_tokens"] == 12

    # Both transports dispatched the byte-identical compaction replay input.
    http_captures = FakeUpstream.requests(http_upstream)
    assert length(http_captures) == 2

    for captured <- http_captures do
      assert captured.json["input"] == input
      assert captured.json["stream"] == true
      assert captured.json["store"] == false
    end

    ws_captures = FakeUpstream.requests(ws_upstream)
    assert length(ws_captures) == 2

    for captured <- ws_captures do
      assert captured.method == "WEBSOCKET"
      assert captured.json["input"] == input
      assert captured.json["stream"] == true
      assert captured.json["store"] == false
    end
  end

  defp parity_websocket_frames!(port, setup, input, stream?) do
    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "compaction-parity-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => input,
            "stream" => stream?,
            "store" => false,
            "generate" => true
          })
        )

      {_conn, _websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      frames
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag slow: "executes anchored compaction on direct and forwarded real websocket connections in both Full and Lite"
  test "direct and owner-forwarded GET /v1/responses collect anchored compaction on the lineage connection in Full and Lite" do
    for {owner_forwarding?, mode} <- [
          {false, "full"},
          {false, "lite"},
          {true, "full"},
          {true, "lite"}
        ] do
      if owner_forwarding? and mode == "full", do: enable_owner_forwarding!()

      lane = if owner_forwarding?, do: "owner", else: "direct"
      previous_response_id = "resp_v1_websocket_compaction_previous_#{mode}"
      stream_id = "compaction-trigger-stream-#{lane}-#{mode}"

      compact_item = %{
        "type" => "compaction",
        "encrypted_content" => "synthetic-websocket-trigger-encrypted-#{mode}",
        "id" => nil,
        "internal_chat_message_metadata_passthrough" => %{
          "turn_id" => "native-websocket-turn-must-drop",
          "compaction" => %{"implementation" => "responses_compaction_v2"},
          "instruction" => "returned metadata must not select request transport"
        },
        "compaction" => %{"implementation" => "responses_compaction_v2"},
        "summary" => "plaintext-websocket-summary-must-drop"
      }

      # The anchored compaction turn must keep its lineage anchor and ride the
      # same physical connection as the lineage turn in every lane.
      upstream =
        start_upstream(
          FakeUpstream.strict_sequence([
            strict_native_turn(1, completed_websocket_frames(previous_response_id), forbidden: ["previous_response_id"]),
            strict_native_turn(
              1,
              public_compaction_websocket_frames(
                "resp_v1_websocket_compaction_trigger_#{mode}",
                compact_item
              ),
              equals: %{"previous_response_id" => previous_response_id}
            )
          ])
        )

      setup = gateway_setup(upstream, compact?: true)
      put_public_model_serving_mode!(setup, mode)
      port = start_public_endpoint!()

      {conn, websocket, ref} =
        public_v1_websocket_connect!(
          port,
          setup,
          "compaction-trigger-#{lane}-#{mode}-#{System.unique_integer([:positive])}"
        )

      try do
        {conn, websocket} =
          send_response_create!(conn, websocket, ref, setup, %{
            "input" => "synthetic lineage request #{mode}"
          })

        {conn, websocket, lineage_frames} =
          receive_websocket_until_terminal!(conn, websocket, ref, [])

        assert [%{"type" => "response.completed", "response" => %{"id" => ^previous_response_id}}] =
                 lineage_frames

        input = websocket_tool_output_compaction_trigger_input("synthetic websocket compact")

        {conn, websocket} =
          send_response_create!(conn, websocket, ref, setup, %{
            "previous_response_id" => previous_response_id,
            "input" => input,
            "stream" => false,
            "stream_id" => stream_id
          })

        {_conn, _websocket, frames} =
          receive_websocket_until_terminal_or_error!(conn, websocket, ref, [])

        assert Enum.map(frames, & &1["type"]) == [
                 "response.created",
                 "response.output_item.added",
                 "response.output_item.done",
                 "response.completed"
               ]

        assert Enum.map(frames, & &1["sequence_number"]) == [0, 1, 2, 3]
        assert Enum.all?(frames, &(&1["stream_id"] == stream_id))

        assert get_in(List.first(frames), ["response", "status"]) == "in_progress"

        assert get_in(List.first(frames), ["response", "id"]) ==
                 get_in(List.last(frames), ["response", "id"])

        added_item = get_in(Enum.at(frames, 1), ["item"])
        done_item = get_in(Enum.at(frames, 2), ["item"])
        completed_item = get_in(List.last(frames), ["response", "output", Access.at(0)])

        assert Enum.map(Enum.slice(frames, 1, 2), & &1["output_index"]) == [0, 0]
        assert added_item == done_item
        assert done_item == completed_item
        refute Map.has_key?(get_in(List.first(frames), ["response"]), "usage")

        # The upstream item had a null id; the public item carries the id
        # derived from its encrypted content, which replay strips again
        # (findings#254).
        encrypted_content = "synthetic-websocket-trigger-encrypted-#{mode}"

        assert done_item == %{
                 "type" => "compaction",
                 "encrypted_content" => encrypted_content,
                 "id" => CompactionTrigger.public_compaction_item_id(encrypted_content)
               }

        replayed_item = Map.delete(done_item, "id")

        assert {:ok, %{payload: %{"input" => [^replayed_item]}}} =
                 ResponsesCompat.coerce(%{
                   "model" => setup.model.exposed_model_id,
                   "input" => [done_item]
                 })

        assert get_in(List.last(frames), ["response", "object"]) == "response"

        assert [lineage_request, compact_request] = FakeUpstream.requests(upstream)
        assert lineage_request.method == "WEBSOCKET"
        assert compact_request.method == "WEBSOCKET"
        assert compact_request.path == "/backend-api/codex/responses"
        assert compact_request.websocket_connection_id == lineage_request.websocket_connection_id
        assert compact_request.json["store"] == false
        assert compact_request.json["stream"] == true
        assert compact_request.json["previous_response_id"] == previous_response_id
        assert compact_request.json["input"] == input
        assert FakeUpstream.http_request_count(upstream) == 0
        assert FakeUpstream.websocket_connection_count(upstream) == 1

        request_logs =
          Repo.all(
            from(request in Request,
              where: request.pool_id == ^setup.pool.id,
              order_by: [asc: request.admitted_at, asc: request.id]
            )
          )

        assert [_lineage_request_log, compact_request_log] = request_logs
        assert compact_request_log.endpoint == "/v1/responses"

        assert compact_request_log.transport == "websocket"
        assert compact_request_log.status == "succeeded"

        assert [attempt] =
                 Repo.all(
                   from(attempt in Attempt,
                     where: attempt.request_id == ^compact_request_log.id
                   )
                 )

        assert attempt.transport == "websocket"
        assert attempt.status == "succeeded"

        assert %{
                 "reused" => true,
                 "reconnected" => false
               } = attempt.response_metadata["upstream_websocket_connection"]

        assert Repo.aggregate(
                 from(entry in LedgerEntry,
                   where:
                     entry.request_id == ^compact_request_log.id and
                       entry.entry_kind == "settlement"
                 ),
                 :count
               ) == 1

        persisted = inspect({compact_request_log, attempt, RequestLogs.list(setup.pool)})
        refute persisted =~ compact_item["encrypted_content"]
        refute persisted =~ "native-websocket-turn-must-drop"
        refute persisted =~ "plaintext-websocket-summary-must-drop"
        refute persisted =~ "returned metadata must not select request transport"
        assert :ok = FakeUpstream.verify!(upstream)
      after
        Mint.HTTP.close(conn)
      end
    end
  end

  test "GET /v1/responses websocket rejects a compaction anchor without tool output before dispatch" do
    upstream = start_upstream(completed_websocket_response("should_not_dispatch_anchor"))
    setup = gateway_setup(upstream, compact?: true)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-compaction-anchor-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "previous_response_id" => "resp_v1_websocket_compaction_without_tool_output",
          "input" => websocket_compaction_trigger_input("synthetic invalid anchored compact"),
          "stream" => false
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(frame) == %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "message" => "previous_response_id requires a tool-output continuation",
                 "param" => "previous_response_id"
               }
             }

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects compact work at the nested compact admission boundary" do
    old_config = Application.get_env(:codex_pooler, OperationalSettings)
    Admission.reset_for_test()

    Application.put_env(:codex_pooler, OperationalSettings, settings: compact_saturation_settings())

    on_exit(fn ->
      Admission.reset_for_test()

      if old_config do
        Application.put_env(:codex_pooler, OperationalSettings, old_config)
      else
        Application.delete_env(:codex_pooler, OperationalSettings)
      end
    end)

    upstream = start_upstream(FakeUpstream.json_response(%{}))
    setup = gateway_setup(upstream, compact?: true)
    port = start_public_endpoint!()
    assert {:ok, compact_lease} = Admission.acquire("proxy_compact", %{request_id: "held"})

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "compact-admission-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => websocket_compaction_trigger_input("synthetic compact admission"),
          "stream" => false
        })

      {_conn, _websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(frame) == %{
               "type" => "error",
               "status" => 503,
               "error" => %{
                 "code" => "server_is_overloaded",
                 "message" => "gateway route class is temporarily overloaded",
                 "param" => nil,
                 "type" => "server_error"
               }
             }

      assert FakeUpstream.count(upstream) == 0
      assert Repo.aggregate(Request, :count) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      assert Repo.aggregate(LedgerEntry, :count) == 0

      assert {:ok, saturation} = Admission.saturation()
      assert saturation["proxy_compact"] == %{running: 1, queued: 0}
      assert saturation["proxy_websocket"] == %{running: 0, queued: 0}
    after
      Admission.release(compact_lease)
      Mint.HTTP.close(conn)
    end
  end

  test "owner-forwarded websocket completes local compact work and starts the queued ordinary turn" do
    enable_owner_forwarding!()

    # Local compact work collects HTTP SSE; the queued ordinary turn then rides
    # the owner's websocket.
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "POST",
            path: "/backend-api/codex/responses",
            json: [valid: true, required: ["input"]],
            respond:
              FakeUpstream.compaction_stream(%{
                "id" => "resp_local_compact",
                "output" => [
                  %{
                    "type" => "compaction",
                    "encrypted_content" => "synthetic-local-compact-content"
                  }
                ]
              })
          ),
          strict_native_turn(1, completed_websocket_frames("resp_after_local_compact"))
        ])
      )

    setup = gateway_setup(upstream, compact?: true)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "owner-local-compact-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => websocket_compaction_trigger_input("synthetic local compact"),
          "stream" => false,
          "stream_id" => "compact-local"
        })

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic ordinary turn",
          "stream" => true,
          "stream_id" => "ordinary-after-compact"
        })

      {conn, websocket, compact_frames} =
        receive_websocket_until_terminal_or_error!(conn, websocket, ref, [])

      assert Enum.map(compact_frames, & &1["type"]) == [
               "response.created",
               "response.output_item.added",
               "response.output_item.done",
               "response.completed"
             ]

      assert Enum.all?(compact_frames, &(&1["stream_id"] == "compact-local"))

      {_conn, _websocket, ordinary_frames} =
        receive_websocket_until_terminal_or_error!(conn, websocket, ref, [])

      assert List.last(ordinary_frames)["type"] == "response.completed"
      assert Enum.all?(ordinary_frames, &(&1["stream_id"] == "ordinary-after-compact"))

      assert [compact_request, ordinary_request] = FakeUpstream.requests(upstream)
      assert compact_request.method == "POST"
      assert ordinary_request.method == "WEBSOCKET"
      assert :ok = FakeUpstream.verify!(upstream)
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket finalizes an invalid selected compaction output once" do
    encrypted_later = "synthetic-invalid-websocket-later"

    upstream =
      start_upstream(
        FakeUpstream.compaction_stream(%{
          "output" => [
            %{"type" => "compaction"},
            %{"type" => "compaction_summary", "encrypted_content" => encrypted_later}
          ]
        })
      )

    setup = gateway_setup(upstream, compact?: true)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-selected-compaction-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => websocket_compaction_trigger_input("invalid selected websocket compact"),
          "stream" => false
        })

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(frame) == %{
               "type" => "error",
               "status" => 502,
               "error" => %{
                 # findings#184: a 502 upstream compaction failure is server class.
                 "type" => "server_error",
                 "code" => "invalid_compaction_response",
                 "message" => "upstream compact stream was invalid",
                 "param" => nil
               }
             }

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.endpoint == "/backend-api/codex/responses/compact"
      assert request.status == "failed"
      assert request.completed_at
      assert request.last_error_code == "invalid_compaction_response"

      assert get_in(request.request_metadata, ["reservation_snapshot_inputs", "route_class"]) ==
               "proxy_compact"

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.status == "failed"
      assert attempt.completed_at
      assert attempt.network_error_code == "invalid_compaction_response"

      assert Repo.aggregate(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
               ),
               :count
             ) == 1

      persisted = inspect({request, attempt, RequestLogs.list(setup.pool)})
      refute frame =~ encrypted_later
      refute persisted =~ encrypted_later
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects malformed compaction trigger placement before dispatch" do
    upstream = start_upstream(completed_websocket_response("should_not_dispatch_trigger"))
    setup = gateway_setup(upstream, compact?: true)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-compaction-trigger-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)
      visible = hd(websocket_compaction_trigger_input("visible websocket trigger fixture"))
      trigger = %{"type" => "compaction_trigger"}

      invalid_inputs = [
        [trigger],
        [trigger, visible],
        [visible, trigger, trigger],
        [%{"type" => "reasoning", "summary" => [], "encrypted_content" => "hidden-only-trigger-fixture"}, trigger],
        [
          %{
            "type" => "function_call_output",
            "call_id" => "call_public_zero_byte",
            "output" => ""
          },
          trigger
        ]
      ]

      {conn, websocket} =
        Enum.reduce(invalid_inputs, {conn, websocket}, fn input, {conn, websocket} ->
          {conn, websocket} =
            send_response_create!(conn, websocket, ref, setup, %{
              "input" => input,
              "stream" => false
            })

          {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

          assert CodexPooler.JSON.decode!(frame) == %{
                   "type" => "error",
                   "status" => 400,
                   "error" => %{
                     "type" => "invalid_request_error",
                     "code" => "invalid_request",
                     "message" => "compaction_trigger must be the final input item and must follow visible input",
                     "param" => "input"
                   }
                 }

          {conn, websocket}
        end)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects extra compaction metadata before dispatch" do
    upstream = start_upstream(completed_websocket_response("should_not_dispatch_compaction"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-compaction-replay-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      malformed_item = %{
        "type" => "compaction",
        "encrypted_content" => "opaque-compaction-replay-content",
        "id" => "cmp_opaque_websocket_replay",
        "internal_chat_message_metadata_passthrough" => %{
          "turn_id" => "turn_opaque_websocket_replay",
          "extra" => "nested-opaque-websocket-replay"
        }
      }

      payload = %{
        "type" => "response.create",
        "model" => setup.model.exposed_model_id,
        "input" => [malformed_item, compaction_replay_user_item()],
        "stream" => false,
        "store" => true,
        "generate" => true
      }

      refute Map.has_key?(payload, "previous_response_id")

      {{conn, websocket, error_frame}, log} =
        with_log(fn ->
          {conn, websocket} =
            public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(payload))

          public_websocket_receive_text!(conn, websocket, ref)
        end)

      assert CodexPooler.JSON.decode!(error_frame) == %{
               "type" => "error",
               "status" => 400,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "message" => "input item shape is not translatable",
                 "param" => "input"
               }
             }

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0

      assert Repo.aggregate(
               from(request in Request, where: request.pool_id == ^setup.pool.id),
               :count
             ) == 0

      assert Repo.aggregate(Attempt, :count) == 0
      assert ledger_entry_count("reservation") == 0
      refute_received {Events, %{reason: "request_finalized"}}

      observable_text = inspect({error_frame, log, RequestLogs.list(setup.pool)})

      refute observable_text =~ "internal_chat_message_metadata_passthrough"

      for opaque_value <- compaction_replay_opaque_values() do
        refute observable_text =~ opaque_value
      end

      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => [hd(replay_proven_compaction_items()), compaction_replay_user_item()],
            "stream" => false,
            "store" => true,
            "generate" => true
          })
        )

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])

      assert frames == [completed_public_websocket_frame("should_not_dispatch_compaction")]

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 1,
        requests: 1,
        attempts: 1,
        reservations: 1,
        settlements: 1
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "direct GET /v1/responses drops malformed and non-object provider frames" do
    assert_invalid_provider_frames_dropped(false)
  end

  test "owner-forwarded GET /v1/responses drops malformed and non-object provider frames" do
    assert_invalid_provider_frames_dropped(true)
  end

  test "owner-forwarded GET /v1/responses emits one safe interruption after visible output" do
    enable_owner_forwarding!()

    visible_event =
      {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic visible output"}}

    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close([visible_event],
          code: 1001,
          reason: "synthetic interrupted stream"
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "w2-interruption-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => "synthetic interruption input",
            "stream" => true
          })
        )

      {conn, websocket, visible_frame} =
        public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(visible_frame)["type"] == "response.output_text.delta"

      {conn, websocket, error_frame} =
        public_websocket_receive_text!(conn, websocket, ref)

      assert CodexPooler.JSON.decode!(error_frame) == %{
               "type" => "error",
               "status" => 502,
               "error" => %{
                 # findings#184: a 502 is server class.
                 "type" => "server_error",
                 "code" => "server_error",
                 "message" => "upstream request failed: stream interrupted before terminal response event",
                 "param" => nil
               }
             }

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "failed"}
                      }},
                     @websocket_frame_timeout

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.endpoint == "/v1/responses"
      assert request.transport == "websocket"
      assert request.status == "failed"
      assert request.last_error_code == "upstream_stream_error"

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.transport == "websocket"
      assert attempt.status == "failed"
      assert attempt.network_error_code == "upstream_stream_error"

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "direct GET /v1/responses echoes a valid stream id on visible output and synthetic interruption only" do
    stream_id = "lane-direct-error"

    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic visible output"}}
          ],
          code: 1001,
          reason: "synthetic interrupted stream"
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "direct-stream-id-error-#{System.unique_integer([:positive])}"
      )

    try do
      {{conn, websocket, delta_frame, error_frame}, log} =
        with_log(fn ->
          {conn, websocket} =
            send_response_create!(conn, websocket, ref, setup, %{
              "input" => "synthetic interruption input",
              "stream_id" => stream_id
            })

          {conn, websocket, delta_frame} =
            public_websocket_receive_text!(conn, websocket, ref)

          {conn, websocket, error_frame} =
            public_websocket_receive_text!(conn, websocket, ref)

          {conn, websocket, CodexPooler.JSON.decode!(delta_frame), CodexPooler.JSON.decode!(error_frame)}
        end)

      assert delta_frame["type"] == "response.output_text.delta"
      assert delta_frame["stream_id"] == stream_id
      assert error_frame["type"] == "error"
      assert error_frame["status"] == 502
      assert error_frame["stream_id"] == stream_id

      assert [captured] = FakeUpstream.requests(upstream)
      refute Map.has_key?(captured.json, "stream_id")

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

      observable_text =
        inspect({
          captured.json,
          request.request_metadata,
          attempt.response_metadata,
          RequestLogs.list(setup.pool),
          log
        })

      refute observable_text =~ stream_id
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket forwards exact replay citations and echoes a valid stream id" do
    stream_id = "lane-citation-replay"

    annotations = [
      %{
        "type" => "url_citation",
        "start_index" => 0,
        "end_index" => 8.5,
        "url" => "https://example.com/first",
        "title" => "First citation"
      },
      %{
        "type" => "url_citation",
        "start_index" => 10.25,
        "end_index" => 21,
        "url" => "https://example.com/second",
        "title" => "Second citation"
      }
    ]

    input = [
      %{
        "type" => "message",
        "role" => "assistant",
        "content" => [
          %{
            "type" => "output_text",
            "text" => "synthetic cited replay",
            "annotations" => annotations
          }
        ]
      }
    ]

    response = %{
      "id" => "resp_ws_citation_replay",
      "status" => "completed",
      "output" => input,
      "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic cited reply"}},
            {"response.completed", %{"type" => "response.completed", "response" => response}}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "citation-replay-#{System.unique_integer([:positive])}"
      )

    try do
      {{conn, websocket, frames}, log} =
        with_log(fn ->
          {conn, websocket} =
            send_response_create!(conn, websocket, ref, setup, %{
              "input" => input,
              "stream_id" => stream_id
            })

          receive_websocket_until_terminal!(conn, websocket, ref, [])
        end)

      assert Enum.map(frames, & &1["type"]) == [
               "response.output_text.delta",
               "response.completed"
             ]

      assert Enum.all?(frames, &(&1["stream_id"] == stream_id))
      assert get_in(List.last(frames), ["response", "output"]) == input

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.json["input"] == input
      assert captured.json["stream"] == true
      assert captured.json["store"] == false
      assert captured.json["generate"] == true
      refute Map.has_key?(captured.json, "stream_id")

      assert_receive {Events, %{reason: "request_finalized", payload: lifecycle_payload}},
                     @websocket_frame_timeout

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

      persistence_text =
        inspect({
          request.request_metadata,
          attempt.response_metadata,
          lifecycle_payload,
          RequestLogs.list(setup.pool),
          log
        })

      refute persistence_text =~ stream_id
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :hosted_shell_history
  test "GET /v1/responses websocket preserves hosted shell events after same-socket rejection" do
    stream_id = "lane-hosted-shell-history"
    malformed_stream_id = "lane-hosted-shell-invalid"
    input = hosted_shell_history_input()
    source_events = hosted_shell_response_events()

    provider_frames =
      ["{", CodexPooler.JSON.encode!(["not", "an", "object"])] ++
        Enum.map(source_events, &CodexPooler.JSON.encode!/1)

    upstream = start_upstream(FakeUpstream.websocket_text_frames(provider_frames))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "hosted-shell-history-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      malformed_input =
        put_in(input, [Access.at(1), "output", Access.at(0)], %{
          "stdout" => "synthetic partial output",
          "outcome" => %{"type" => "exit", "exit_code" => 0}
        })

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => malformed_input,
          "stream_id" => malformed_stream_id
        })

      {conn, websocket, error_wire} =
        public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "error",
               "status" => 400,
               "stream_id" => ^malformed_stream_id,
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "param" => "input"
               }
             } = CodexPooler.JSON.decode!(error_wire)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0
      assert Repo.aggregate(Request, :count) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      refute_received {Events, %{reason: "request_finalized"}}

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => input,
          "stream_id" => stream_id
        })

      {conn, websocket, frames} =
        receive_websocket_until_terminal!(conn, websocket, ref, [])

      hosted_shell_frames = Enum.take(frames, 5)
      completion = List.last(frames)

      assert length(frames) == 6

      assert Enum.map(hosted_shell_frames, & &1["type"]) == [
               "response.shell_call_command.added",
               "response.shell_call_command.delta",
               "response.shell_call_command.done",
               "response.shell_call_output_content.delta",
               "response.shell_call_output_content.done"
             ]

      assert completion["type"] == "response.completed"
      assert Enum.all?(frames, &(&1["stream_id"] == stream_id))

      sse_source =
        Enum.map_join(source_events, fn event ->
          "event: #{event["type"]}\ndata: #{CodexPooler.JSON.encode!(event)}\n\n"
        end)

      {normalized_sse, _state} =
        StreamProtocol.normalize_public_openai_responses_sse_data(
          sse_source,
          StreamProtocol.public_openai_responses_stream_state()
        )

      sse_frames = Enum.map(public_sse_events(normalized_sse), & &1["data"])

      sse_hosted_shell_frames =
        Enum.filter(sse_frames, &String.starts_with?(&1["type"], "response.shell_call"))

      assert Enum.map(sse_hosted_shell_frames, & &1["type"]) ==
               Enum.map(hosted_shell_frames, & &1["type"])

      expected_semantics =
        sse_hosted_shell_frames
        |> Enum.map(&Map.drop(&1, ["sequence_number"]))

      actual_semantics =
        Enum.map(hosted_shell_frames, &Map.drop(&1, ["sequence_number", "stream_id"]))

      assert actual_semantics == expected_semantics

      assert Map.drop(completion, ["sequence_number", "stream_id"]) ==
               sse_frames
               |> Enum.find(&(&1["type"] == "response.completed"))
               |> Map.drop(["sequence_number"])

      assert get_in(Enum.at(hosted_shell_frames, 1), ["obfuscation"]) == "synthetic-padding"

      assert get_in(Enum.at(hosted_shell_frames, 3), ["delta"]) == %{
               "stdout" => "synthetic stdout delta",
               "stderr" => "synthetic stderr delta"
             }

      assert get_in(Enum.at(hosted_shell_frames, 4), ["output"]) == [
               %{
                 "stdout" => "synthetic stdout",
                 "stderr" => "synthetic stderr",
                 "outcome" => %{"type" => "exit", "exit_code" => -7}
               }
             ]

      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.method == "WEBSOCKET"
      assert captured.path == "/backend-api/codex/responses"
      assert captured.json["input"] == input
      refute Map.has_key?(captured.json, "stream_id")

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert_lifecycle_delta!(post_upgrade_baseline, lifecycle_counts(upstream), %{
        upstream_requests: 1,
        requests: 1,
        attempts: 1,
        ledger_entries: 3,
        turns: 1,
        reservations: 1,
        settlements: 1,
        idempotency_keys: 0
      })

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects malformed replay citations without dispatch or leakage" do
    stream_id = "lane-invalid-citation"
    text_sentinel = "MALFORMED_ANNOTATION_TEXT_SENTINEL"
    title_sentinel = "IGNORE_PRIOR_INSTRUCTIONS_TITLE_SENTINEL"
    file_sentinel = "MALFORMED_ANNOTATION_FILE_SENTINEL"
    url_sentinel = "MALFORMED_ANNOTATION_URL_SENTINEL"
    extra_sentinel = "MALFORMED_ANNOTATION_EXTRA_SENTINEL"

    privacy_sentinels = [
      text_sentinel,
      title_sentinel,
      file_sentinel,
      url_sentinel,
      extra_sentinel
    ]

    upstream = start_upstream(completed_websocket_response("should_not_dispatch_annotations"))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-citation-#{System.unique_integer([:positive])}"
      )

    malformed_annotations = [
      [
        %{
          "type" => "file_citation",
          "file_id" => file_sentinel,
          "title" => title_sentinel
        }
      ],
      [
        %{
          "type" => "url_citation",
          "start_index" => 0,
          "end_index" => 1,
          "url" => "https://example.com/#{url_sentinel}",
          "title" => title_sentinel,
          "extra" => extra_sentinel
        }
      ]
    ]

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {{conn, websocket}, log} =
        with_log(fn ->
          Enum.reduce(malformed_annotations, {conn, websocket}, fn annotations, {conn, websocket} ->
            {conn, websocket} =
              send_response_create!(conn, websocket, ref, setup, %{
                "stream_id" => stream_id,
                "input" => [
                  %{
                    "role" => "assistant",
                    "content" => [
                      %{
                        "type" => "output_text",
                        "text" => text_sentinel,
                        "annotations" => annotations
                      }
                    ]
                  }
                ]
              })

            {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
            decoded = CodexPooler.JSON.decode!(frame)

            assert decoded["type"] == "error"
            assert decoded["status"] == 400
            assert decoded["error"]["code"] == "invalid_request"
            assert decoded["error"]["param"] == "input"
            assert decoded["stream_id"] == stream_id
            assert byte_size(frame) < 512

            for sentinel <- privacy_sentinels do
              refute frame =~ sentinel
            end

            {conn, websocket}
          end)
        end)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0
      assert Repo.aggregate(Request, :count) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      assert Repo.aggregate(LedgerEntry, :count) == 0
      refute_received {Events, %{reason: "request_finalized"}}

      observable_text =
        inspect({
          FakeUpstream.requests(upstream),
          Repo.all(Request),
          Repo.all(Attempt),
          Repo.all(LedgerEntry),
          lifecycle_counts(upstream),
          RequestLogs.list(setup.pool),
          log
        })

      for sentinel <- [stream_id | privacy_sentinels] do
        refute observable_text =~ sentinel
      end

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket rejects invalid stream ids and clears them before omitted-id recovery" do
    invalid_ids = [
      "invalid/id",
      "IGNORE_PRIOR_INSTRUCTIONS;dispatch",
      String.duplicate("x", 257)
    ]

    upstream = start_upstream(completed_websocket_response("resp_after_invalid_stream_ids"))
    setup = gateway_setup(upstream)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "invalid-stream-id-#{System.unique_integer([:positive])}"
      )

    try do
      post_upgrade_baseline = settled_post_upgrade_counts!(upstream)

      {{conn, websocket}, log} =
        with_log(fn ->
          Enum.reduce(invalid_ids, {conn, websocket}, fn invalid_id, {conn, websocket} ->
            {conn, websocket} =
              send_response_create!(conn, websocket, ref, setup, %{
                "input" => "synthetic invalid stream id input",
                "stream_id" => invalid_id
              })

            {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
            decoded = CodexPooler.JSON.decode!(frame)

            assert decoded["type"] == "error"
            assert decoded["status"] == 400
            assert decoded["error"]["code"] == "invalid_request"
            assert decoded["error"]["param"] == "stream_id"
            refute Map.has_key?(decoded, "stream_id")
            refute frame =~ invalid_id
            {conn, websocket}
          end)
        end)

      assert lifecycle_counts(upstream) == post_upgrade_baseline
      assert FakeUpstream.count(upstream) == 0

      for invalid_id <- invalid_ids do
        refute log =~ invalid_id
      end

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic omitted stream id recovery"
        })

      {conn, websocket, frames} = receive_websocket_until_terminal!(conn, websocket, ref, [])
      assert Enum.map(frames, & &1["type"]) == ["response.completed"]
      assert Enum.all?(frames, &(not Map.has_key?(&1, "stream_id")))

      assert [captured] = FakeUpstream.requests(upstream)
      refute Map.has_key?(captured.json, "stream_id")
      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket keeps two creates sharing a stream id FIFO" do
    stream_id = "lane-shared-fifo"
    release_ref = make_ref()

    first_terminal =
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_fifo_first",
           "status" => "completed",
           "output" => [],
           "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
         }
       }}

    # Both creates must be submitted in FIFO order on the same physical
    # connection. The held-terminal barrier has no native websocket flavour,
    # so the first entry cannot declare `method: "WEBSOCKET"`; the connection
    # ordinal pins the transport instead.
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            path: "/backend-api/codex/responses",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}],
            respond:
              FakeUpstream.delayed_terminal_sse_stream([], first_terminal,
                notify: self(),
                release_ref: release_ref
              )
          ),
          strict_native_turn(1, completed_websocket_frames("resp_fifo_second"))
        ])
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "same-stream-id-fifo-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic fifo first",
          "stream_id" => stream_id
        })

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic fifo second",
          "stream_id" => stream_id
        })

      assert_receive {:fake_upstream_timeout_barrier, :before_terminal, upstream_pid, ^release_ref},
                     @websocket_frame_timeout

      assert FakeUpstream.count(upstream) == 1
      send(upstream_pid, {:fake_upstream_release_timeout, release_ref})

      {conn, websocket, first_frame} = public_websocket_receive_text!(conn, websocket, ref)
      {conn, websocket, second_frame} = public_websocket_receive_text!(conn, websocket, ref)
      first = CodexPooler.JSON.decode!(first_frame)
      second = CodexPooler.JSON.decode!(second_frame)

      assert {first["type"], first["response"]["id"], first["stream_id"]} ==
               {"response.completed", "resp_fifo_first", stream_id}

      assert {second["type"], second["response"]["id"], second["stream_id"]} ==
               {"response.completed", "resp_fifo_second", stream_id}

      assert Enum.map(FakeUpstream.requests(upstream), fn captured ->
               get_in(captured.json, ["input", Access.at(0), "content", Access.at(0), "text"])
             end) == ["synthetic fifo first", "synthetic fifo second"]

      assert Enum.all?(FakeUpstream.requests(upstream), fn captured ->
               not Map.has_key?(captured.json, "stream_id")
             end)

      assert :ok = FakeUpstream.verify!(upstream)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  test "GET /v1/responses websocket accepts different stream ids and echoes each turn" do
    first_id = "lane-different-first"
    second_id = "lane-different-second"

    # Distinct stream ids still share one physical upstream connection.
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_turn(1, completed_websocket_frames("resp_different_first")),
          strict_native_turn(1, completed_websocket_frames("resp_different_second"))
        ])
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "different-stream-ids-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic different first",
          "stream_id" => first_id
        })

      {conn, websocket, first_frame} = public_websocket_receive_text!(conn, websocket, ref)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{
          "input" => "synthetic different second",
          "stream_id" => second_id
        })

      {conn, websocket, second_frame} = public_websocket_receive_text!(conn, websocket, ref)
      first = CodexPooler.JSON.decode!(first_frame)
      second = CodexPooler.JSON.decode!(second_frame)

      assert {first["response"]["id"], first["stream_id"]} ==
               {"resp_different_first", first_id}

      assert {second["response"]["id"], second["stream_id"]} ==
               {"resp_different_second", second_id}

      assert Enum.map(FakeUpstream.requests(upstream), fn captured ->
               get_in(captured.json, ["input", Access.at(0), "content", Access.at(0), "text"])
             end) == ["synthetic different first", "synthetic different second"]

      assert Enum.all?(FakeUpstream.requests(upstream), fn captured ->
               not Map.has_key?(captured.json, "stream_id")
             end)

      assert :ok = FakeUpstream.verify!(upstream)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  defp public_v1_websocket_connect!(port, setup, turn_state) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1])

    headers = [
      {"authorization", setup.authorization},
      {"x-codex-turn-state", turn_state},
      {"openai-beta", "responses_websockets=2026-02-06"}
    ]

    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, "/v1/responses", headers)
    {:ok, conn, status, response_headers} = await_public_websocket_upgrade(conn, ref)
    {conn, websocket} = mint_websocket_new!(conn, ref, status, response_headers)
    {conn, websocket, ref}
  end

  defp send_response_create!(conn, websocket, ref, setup, attrs) do
    payload =
      Map.merge(
        %{
          "type" => "response.create",
          "model" => setup.model.exposed_model_id,
          "stream" => false,
          "store" => true,
          "generate" => true
        },
        attrs
      )

    public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(payload))
  end

  defp websocket_compaction_trigger_input(text) do
    [
      %{
        "type" => "message",
        "role" => "user",
        "content" => [%{"type" => "input_text", "text" => text}]
      },
      %{"type" => "compaction_trigger"}
    ]
  end

  defp websocket_tool_output_compaction_trigger_input(output) do
    [
      %{
        "type" => "function_call_output",
        "call_id" => "call_public_websocket_compaction_trigger",
        "output" => output
      },
      %{"type" => "compaction_trigger"}
    ]
  end

  defp compact_saturation_settings do
    %OperationalSettings{
      bulkheads:
        Map.new(Admission.route_classes(), fn route_class ->
          {route_class, %{max_concurrency: 4, queue_limit: 4, queue_timeout_ms: 1_000}}
        end)
        |> Map.put("proxy_compact", %{
          max_concurrency: 1,
          queue_limit: 0,
          queue_timeout_ms: 1_000
        })
    }
  end

  defp completed_websocket_response(response_id, output \\ []) do
    FakeUpstream.sse_stream(
      [
        {"response.completed",
         %{
           "type" => "response.completed",
           "response" => %{
             "id" => response_id,
             "status" => "completed",
             "output" => output,
             "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
           }
         }}
      ],
      done: false
    )
  end

  # Native websocket frames for `{event_type, payload}` tuples: one text frame
  # per event, no SSE framing.
  defp websocket_frames(events) do
    FakeUpstream.websocket_text_frames(Enum.map(events, fn {_type, payload} -> CodexPooler.JSON.encode!(payload) end))
  end

  defp completed_websocket_frames(response_id, output \\ []) do
    websocket_frames([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => response_id,
           "status" => "completed",
           "output" => output,
           "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
         }
       }}
    ])
  end

  defp public_compaction_websocket_frames(response_id, item) do
    websocket_frames([
      {"response.output_item.done",
       %{
         "type" => "response.output_item.done",
         "item" => item
       }},
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => response_id,
           "status" => "completed",
           "output" => [item],
           "usage" => %{"input_tokens" => 6, "output_tokens" => 2, "total_tokens" => 8}
         }
       }}
    ])
  end

  # One strict native public websocket turn pinned to a physical upstream
  # connection.
  defp strict_native_turn(connection_ordinal, respond, json_expectations \\ []) do
    FakeUpstream.expect_request(
      method: "WEBSOCKET",
      path: "/backend-api/codex/responses",
      websocket_connection_ordinal: connection_ordinal,
      json:
        Keyword.merge(
          [valid: true, equals: %{"type" => "response.create"}],
          json_expectations,
          fn
            :equals, base, extra -> Map.merge(base, extra)
            _key, _base, extra -> extra
          end
        ),
      respond: respond
    )
  end

  defp put_public_model_serving_mode!(setup, mode) do
    timestamp = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    Repo.insert!(%ModelServingOverride{
      pool_id: setup.pool.id,
      exposed_model_id: setup.model.exposed_model_id,
      mode: mode,
      created_at: timestamp,
      updated_at: timestamp
    })
  end

  defp assert_successful_websocket_lifecycle!(setup) do
    assert_receive {Events,
                    %{
                      reason: "request_finalized",
                      payload: %{"status" => "succeeded"}
                    }},
                   @websocket_frame_timeout

    assert [request] =
             Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

    assert request.endpoint == "/v1/responses"
    assert request.transport == "websocket"
    assert request.status == "succeeded"

    assert [attempt] =
             Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

    assert attempt.transport == "websocket"
    assert attempt.status == "succeeded"

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1
  end

  # The upgrade attaches the turn-state continuity session (one session, one
  # owner lease, one session alias) asynchronously after the 101 response, so
  # a baseline read taken right after connect races that attach: a later
  # whole-table equality assertion would see the rows land mid-test. Await the
  # attach before taking any baseline that is compared with equality.
  defp settled_post_upgrade_counts!(upstream) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    settled_post_upgrade_counts!(upstream, deadline)
  end

  defp settled_post_upgrade_counts!(upstream, deadline) do
    counts = lifecycle_counts(upstream)

    cond do
      match?(%{sessions: 1, owner_leases: 1, session_aliases: 1}, counts) ->
        counts

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("websocket upgrade continuity attach did not settle: #{inspect(counts)}")

      true ->
        Process.sleep(10)
        settled_post_upgrade_counts!(upstream, deadline)
    end
  end

  defp lifecycle_counts(upstream) do
    %{
      upstream_requests: FakeUpstream.count(upstream),
      requests: Repo.aggregate(Request, :count),
      attempts: Repo.aggregate(Attempt, :count),
      ledger_entries: Repo.aggregate(LedgerEntry, :count),
      turns: Repo.aggregate(CodexTurn, :count),
      reservations: ledger_entry_count("reservation"),
      settlements: ledger_entry_count("settlement"),
      idempotency_keys: Repo.aggregate(IdempotencyKey, :count),
      sessions: Repo.aggregate(CodexSession, :count),
      owner_leases: Repo.aggregate(BridgeOwnerLease, :count),
      session_aliases: Repo.aggregate(BridgeSessionAlias, :count)
    }
  end

  defp ledger_entry_count(entry_kind) do
    Repo.aggregate(from(entry in LedgerEntry, where: entry.entry_kind == ^entry_kind), :count)
  end

  defp lifecycle_delta(before_counts, after_counts) do
    Map.new(after_counts, fn {key, after_count} ->
      {key, after_count - Map.fetch!(before_counts, key)}
    end)
  end

  defp assert_lifecycle_delta!(before_counts, after_counts, expected_delta) do
    actual_delta = lifecycle_delta(before_counts, after_counts)

    Enum.each(expected_delta, fn {key, expected_count} ->
      actual_count = Map.fetch!(actual_delta, key)

      assert actual_count == expected_count,
             "unexpected lifecycle delta for #{key}: expected #{expected_count}, got #{actual_count}"
    end)
  end

  defp assert_invalid_provider_frames_dropped(owner_forwarding?) do
    if owner_forwarding?, do: enable_owner_forwarding!()

    completion =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_after_invalid_frames", "status" => "completed"}
      })

    invalid_frames = [
      "{",
      CodexPooler.JSON.encode!("string"),
      CodexPooler.JSON.encode!([]),
      CodexPooler.JSON.encode!(42),
      "null"
    ]

    upstream = start_upstream(FakeUpstream.websocket_text_frames(invalid_frames ++ [completion]))
    setup = gateway_setup(upstream)
    assert :ok = Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()

    {conn, websocket, ref} =
      public_v1_websocket_connect!(
        port,
        setup,
        "h8-invalid-provider-#{System.unique_integer([:positive])}"
      )

    try do
      {conn, websocket} =
        public_websocket_send_text!(
          conn,
          websocket,
          ref,
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "model" => setup.model.exposed_model_id,
            "input" => "synthetic invalid provider frame input",
            "stream" => true
          })
        )

      {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)

      assert %{
               "type" => "response.completed",
               "sequence_number" => 0,
               "response" => %{"status" => "completed"}
             } = CodexPooler.JSON.decode!(frame)

      assert_receive {Events,
                      %{
                        reason: "request_finalized",
                        payload: %{"status" => "succeeded"}
                      }},
                     @websocket_frame_timeout

      assert [request] =
               Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))

      assert request.status == "succeeded"
      assert is_nil(request.last_error_code)

      assert [attempt] =
               Repo.all(from(attempt in Attempt, where: attempt.request_id == ^request.id))

      assert attempt.status == "succeeded"
      assert is_nil(attempt.network_error_code)

      {conn, websocket}
    after
      Mint.HTTP.close(conn)
    end
  end

  defp enable_owner_forwarding! do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, true)
  end

  defp public_sse_events(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.flat_map(fn block ->
      case public_sse_event(block) do
        nil -> []
        event -> [event]
      end
    end)
  end

  defp public_sse_event(block) do
    lines = String.split(block, "\n")
    event = lines |> Enum.find(&String.starts_with?(&1, "event: ")) |> strip_sse_prefix("event: ")
    data = lines |> Enum.find(&String.starts_with?(&1, "data: ")) |> strip_sse_prefix("data: ")

    if is_binary(event) and is_binary(data) and data != "[DONE]" do
      %{"event" => event, "data" => CodexPooler.JSON.decode!(data)}
    end
  end

  defp strip_sse_prefix(nil, _prefix), do: nil
  defp strip_sse_prefix(line, prefix), do: String.replace_prefix(line, prefix, "")

  defp receive_raw_websocket_until_terminal!(conn, websocket, ref, frames) do
    {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
    frames = [frame | frames]

    if CodexPooler.JSON.decode!(frame)["type"] == "response.completed" do
      {conn, websocket, Enum.reverse(frames)}
    else
      receive_raw_websocket_until_terminal!(conn, websocket, ref, frames)
    end
  end

  defp receive_websocket_until_terminal!(conn, websocket, ref, frames) do
    {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
    decoded = CodexPooler.JSON.decode!(frame)
    frames = [decoded | frames]

    if decoded["type"] == "response.completed" do
      {conn, websocket, Enum.reverse(frames)}
    else
      receive_websocket_until_terminal!(conn, websocket, ref, frames)
    end
  end

  defp receive_websocket_until_terminal_or_error!(conn, websocket, ref, frames) do
    {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
    decoded = CodexPooler.JSON.decode!(frame)
    frames = [decoded | frames]

    if decoded["type"] in ["response.completed", "error"] do
      {conn, websocket, Enum.reverse(frames)}
    else
      receive_websocket_until_terminal_or_error!(conn, websocket, ref, frames)
    end
  end

  defp programmatic_replay_payload(setup) do
    %{
      "type" => "response.create",
      "model" => setup.model.exposed_model_id,
      "stream" => false,
      "store" => true,
      "generate" => true,
      "input" => programmatic_input_items(),
      # The hosted `programmatic_tool_calling` tool and a choice naming it are not declared: the Codex backend refuses the
      # tool on Full and the choice on every mode (findings#333).
      "tools" => [
        %{
          "type" => "function",
          "name" => "lookup_fixture",
          "parameters" => %{"type" => "object", "properties" => %{}},
          "allowed_callers" => ["direct", "programmatic"],
          "output_schema" => %{"$id" => "PROGRAMMATIC_SCHEMA_SENTINEL", "type" => "object"}
        }
      ]
    }
  end

  defp programmatic_input_items do
    [
      %{
        "type" => "program",
        "id" => "PROGRAMMATIC_PROGRAM_ID_SENTINEL",
        "call_id" => "PROGRAMMATIC_PROGRAM_CALL_ID_SENTINEL",
        "code" => "PROGRAMMATIC_CODE_SENTINEL",
        "fingerprint" => "PROGRAMMATIC_FINGERPRINT_SENTINEL"
      },
      %{
        "type" => "function_call",
        "id" => "PROGRAMMATIC_FUNCTION_ID_SENTINEL",
        "call_id" => "PROGRAMMATIC_FUNCTION_CALL_ID_SENTINEL",
        "name" => "lookup_fixture",
        "arguments" => "{}",
        "caller" => %{"type" => "program", "caller_id" => "PROGRAMMATIC_CALLER_ID_SENTINEL"}
      },
      %{
        "type" => "function_call_output",
        "id" => "PROGRAMMATIC_FUNCTION_OUTPUT_ID_SENTINEL",
        "call_id" => "PROGRAMMATIC_FUNCTION_CALL_ID_SENTINEL",
        "output" => "PROGRAMMATIC_FRAME_SENTINEL",
        "caller" => %{"type" => "direct"}
      },
      %{
        "type" => "program_output",
        "id" => "PROGRAMMATIC_PROGRAM_OUTPUT_ID_SENTINEL",
        "call_id" => "PROGRAMMATIC_PROGRAM_CALL_ID_SENTINEL",
        "result" => "PROGRAMMATIC_RESULT_SENTINEL",
        "status" => "completed"
      }
    ]
  end

  defp programmatic_response_events do
    programmatic_input_items()
    |> Enum.take(2)
    |> Enum.with_index()
    |> Enum.map(fn {item, output_index} ->
      {"response.output_item.added",
       %{
         "type" => "response.output_item.added",
         "output_index" => output_index,
         "item" => item
       }}
    end)
    |> Kernel.++([
      {"response.output_item.done",
       %{
         "type" => "response.output_item.done",
         "output_index" => 1,
         "item" => programmatic_input_items() |> Enum.at(1) |> Map.put("status", "completed")
       }},
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "PROGRAMMATIC_RESPONSE_ID_SENTINEL",
           "status" => "completed",
           "output" => programmatic_input_items(),
           "usage" => %{"input_tokens" => 4, "output_tokens" => 4, "total_tokens" => 8}
         }
       }}
    ])
  end

  defp hosted_shell_history_input do
    [
      %{
        "type" => "shell_call",
        "id" => "shell_call_fixture",
        "call_id" => "call_hosted_shell_fixture",
        "caller" => %{"type" => "program", "caller_id" => "program_fixture"},
        "status" => "completed",
        "action" => %{
          "commands" => ["synthetic command"],
          "timeout_ms" => -1,
          "max_output_length" => 2048
        },
        "environment" => %{
          "type" => "local",
          "skills" => [
            %{
              "name" => "fixture-skill",
              "description" => "synthetic fixture skill",
              "path" => "fixture/skill"
            }
          ]
        }
      },
      %{
        "type" => "shell_call_output",
        "id" => "shell_output_fixture",
        "call_id" => "call_hosted_shell_fixture",
        "caller" => %{"type" => "direct"},
        "status" => "completed",
        "max_output_length" => -9,
        "output" => [
          %{
            "stdout" => "synthetic stdout",
            "stderr" => "synthetic stderr",
            "outcome" => %{"type" => "exit", "exit_code" => -7}
          }
        ]
      }
    ]
  end

  defp hosted_shell_response_events do
    [
      %{
        "type" => "response.shell_call_command.added",
        "command" => "synthetic command",
        "command_index" => 2,
        "output_index" => 4,
        "sequence_number" => 41
      },
      %{
        "type" => "response.shell_call_command.delta",
        "command_index" => 2,
        "delta" => " --synthetic-delta",
        "output_index" => 4,
        "sequence_number" => 7,
        "obfuscation" => "synthetic-padding"
      },
      %{
        "type" => "response.shell_call_command.done",
        "command" => "synthetic command --synthetic-delta",
        "command_index" => 2,
        "output_index" => 4,
        "sequence_number" => 7
      },
      %{
        "type" => "response.shell_call_output_content.delta",
        "command_index" => 2,
        "delta" => %{
          "stdout" => "synthetic stdout delta",
          "stderr" => "synthetic stderr delta"
        },
        "item_id" => "shell_output_fixture",
        "output_index" => 4,
        "sequence_number" => 7
      },
      %{
        "type" => "response.shell_call_output_content.done",
        "command_index" => 2,
        "item_id" => "shell_output_fixture",
        "output" => [
          %{
            "stdout" => "synthetic stdout",
            "stderr" => "synthetic stderr",
            "outcome" => %{"type" => "exit", "exit_code" => -7}
          }
        ],
        "output_index" => 4,
        "sequence_number" => 7
      },
      %{
        "type" => "response.completed",
        "response" => %{
          "id" => "resp_hosted_shell_fixture",
          "status" => "completed",
          "output" => [],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        },
        "sequence_number" => 7
      }
    ]
  end

  defp malformed_programmatic_payloads(setup) do
    base = programmatic_replay_payload(setup)

    [
      put_in(base, ["input", Access.at(1), "caller"], %{"type" => "program"}),
      put_in(base, ["input", Access.at(3), "status"], "invalid-status"),
      put_in(base, ["tools", Access.at(0)], %{
        "type" => "programmatic_tool_calling",
        "extra" => "PROGRAMMATIC_MALFORMED_TOOL_SENTINEL"
      })
    ]
  end

  defp programmatic_sentinels do
    ~w(
      PROGRAMMATIC_CODE_SENTINEL
      PROGRAMMATIC_RESULT_SENTINEL
      PROGRAMMATIC_FINGERPRINT_SENTINEL
      PROGRAMMATIC_SCHEMA_SENTINEL
      PROGRAMMATIC_PROGRAM_ID_SENTINEL
      PROGRAMMATIC_PROGRAM_CALL_ID_SENTINEL
      PROGRAMMATIC_FUNCTION_ID_SENTINEL
      PROGRAMMATIC_FUNCTION_CALL_ID_SENTINEL
      PROGRAMMATIC_FUNCTION_OUTPUT_ID_SENTINEL
      PROGRAMMATIC_PROGRAM_OUTPUT_ID_SENTINEL
      PROGRAMMATIC_CALLER_ID_SENTINEL
      PROGRAMMATIC_FRAME_SENTINEL
      PROGRAMMATIC_RESPONSE_ID_SENTINEL
    )
  end

  defp replay_proven_compaction_items do
    [
      %{
        "type" => "compaction",
        "encrypted_content" => "opaque-idless-public-websocket-compaction"
      },
      %{
        "type" => "compaction",
        "encrypted_content" => "opaque-public-websocket-compaction",
        "id" => "cmp_public_websocket_replay"
      },
      %{
        "type" => "compaction",
        "encrypted_content" => "opaque-null-id-public-websocket-compaction",
        "id" => nil
      },
      %{
        "type" => "compaction",
        "encrypted_content" => "opaque-native-websocket-compaction",
        "id" => "cmp_native_websocket_replay",
        "internal_chat_message_metadata_passthrough" => %{
          "turn_id" => "turn_native_websocket_replay"
        }
      }
    ]
  end

  defp compaction_replay_user_item do
    %{
      "type" => "message",
      "role" => "user",
      "content" => [
        %{"type" => "input_text", "text" => "synthetic follow-up after compaction replay"}
      ]
    }
  end

  defp compaction_replay_opaque_values do
    [
      "opaque-idless-public-websocket-compaction",
      "opaque-public-websocket-compaction",
      "cmp_public_websocket_replay",
      "opaque-null-id-public-websocket-compaction",
      "opaque-native-websocket-compaction",
      "cmp_native_websocket_replay",
      "turn_native_websocket_replay",
      "opaque-compaction-replay-content",
      "cmp_opaque_websocket_replay",
      "turn_opaque_websocket_replay",
      "nested-opaque-websocket-replay",
      "synthetic follow-up after compaction replay"
    ]
  end

  defp completed_public_websocket_frame(response_id) do
    %{
      "type" => "response.completed",
      "sequence_number" => 0,
      "response" => %{
        "id" => response_id,
        "status" => "completed",
        "output" => [],
        "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
      }
    }
  end

  defp sole_upstream_websocket_pid!(upstream) do
    case upstream.pid |> :sys.get_state() |> Map.fetch!(:websocket_pids) |> MapSet.to_list() do
      [pid] when is_pid(pid) -> pid
      pids -> flunk("expected one upstream websocket process, got #{length(pids)}")
    end
  end

  defp allowed_tools_declarations do
    [
      %{
        "type" => "function",
        "name" => "lookup_allowed_fixture",
        "strict" => false,
        "parameters" => allowed_tools_non_strict_schema(),
        "defer_loading" => false
      },
      %{
        "type" => "custom",
        "name" => "custom_allowed_fixture",
        "format" => %{
          "type" => "grammar",
          "definition" => ~s(start: "allowed"),
          "syntax" => "lark"
        }
      },
      %{"type" => "web_search"},
      %{"type" => "image_generation"}
    ]
  end

  defp allowed_tools_selection do
    [
      %{"type" => "custom", "name" => "custom_allowed_fixture"},
      %{"type" => "web_search"},
      %{"type" => "function", "name" => "lookup_allowed_fixture"},
      %{"type" => "image_generation"},
      %{"type" => "function", "name" => "lookup_allowed_fixture"},
      %{"type" => "web_search"}
    ]
  end

  defp allowed_tools_non_strict_schema do
    %{
      "$schema" => "http://json-schema.org/draft-07/schema#",
      "properties" => %{
        "mode" => %{"const" => "fast", "title" => "drop me"},
        "tags" => %{"items" => %{"const" => "tag"}}
      },
      "required" => ["mode"],
      "additionalProperties" => %{"const" => "extra"}
    }
  end

  defp allowed_tools_lowered_schema do
    %{
      "type" => "object",
      "properties" => %{
        "mode" => %{"enum" => ["fast"]},
        "tags" => %{"type" => "array", "items" => %{"enum" => ["tag"]}}
      },
      "required" => ["mode"],
      "additionalProperties" => %{"enum" => ["extra"]}
    }
  end

  defp repairable_nested_parameters do
    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{
        "config" => %{
          "additionalProperties" => false,
          "properties" => %{
            "entries" => %{
              "items" => %{
                "additionalProperties" => false,
                "properties" => %{"value" => %{"type" => "string"}},
                "required" => ["value"]
              }
            }
          },
          "required" => ["entries"]
        }
      },
      "required" => ["config"]
    }
  end

  defp repaired_nested_parameters do
    repairable_nested_parameters()
    |> put_in(["properties", "config", "type"], "object")
    |> put_in(["properties", "config", "properties", "entries", "type"], "array")
    |> put_in(
      ["properties", "config", "properties", "entries", "items", "type"],
      "object"
    )
  end
end
