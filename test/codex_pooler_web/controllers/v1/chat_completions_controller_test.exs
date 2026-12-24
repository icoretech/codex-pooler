defmodule CodexPoolerWeb.V1.ChatCompletionsControllerTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import ExUnit.CaptureLog

  import CodexPooler.Gateway.OpenAICompatibility.AudioTestSupport,
    only: [
      assert_audio_accounting_metadata_only!: 2,
      assert_captured_audio_summary!: 2,
      assert_no_audio_side_effects!: 1,
      assert_sanitized_audio_error_response!: 3,
      expected_audio_summary: 2,
      input_audio_part: 2,
      public_audio_error: 1,
      safe_audio_part_summary: 1,
      with_ascii_whitespace: 1
    ]

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [
      auth: 2,
      curl_json_request!: 4,
      gateway_setup: 1,
      gateway_setup: 2,
      gateway_upstream: 4,
      prime_weekly_exhausted_quota!: 1,
      prime_weekly_probe_quota!: 1,
      start_public_endpoint!: 0,
      start_upstream: 1
    ]

  alias CodexPooler.Accounting.{Attempt, Request, RequestLogFact, RequestLogs}
  alias CodexPooler.Accounting.LedgerEntry
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Files.FileRecord
  alias CodexPooler.Gateway.Metadata.CanonicalModelSource

  alias CodexPooler.Gateway.Persistence.{
    BridgeDemotion,
    CodexSession,
    RoutingCircuitState
  }

  alias CodexPooler.Pools.ModelServingOverride
  alias CodexPooler.Repo

  @reasoning_denial_message "reasoning effort is not available for this API key"

  for mode <- ~w(full lite), stream <- [false, true], source <- ["messages", "input"] do
    @tag :chat_top_level_instructions
    test "real HTTP Chat preserves #{source} top-level and lifted instructions in #{mode} stream=#{stream}" do
      terminal = %{"type" => "response.completed", "response" => %{"id" => "resp_chat_instructions", "object" => "response", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}}}
      upstream = start_upstream(FakeUpstream.sse_stream([terminal]))
      setup = gateway_setup(upstream)
      put_chat_model_serving_mode!(setup, unquote(mode))
      port = start_public_endpoint!()
      input = [%{"role" => "system", "content" => "synthetic system"}, %{"role" => "developer", "content" => "synthetic developer"}, %{"role" => "user", "content" => "synthetic user"}]
      payload = %{"model" => setup.model.exposed_model_id, unquote(source) => input, "instructions" => "synthetic top", "stream" => unquote(stream)}
      {headers, body} = curl_json_request!(port, setup.authorization, payload, "/v1/chat/completions")
      assert String.starts_with?(headers, "HTTP/1.1 200")
      if unquote(stream), do: assert(body =~ "data: [DONE]"), else: assert(CodexPooler.JSON.decode!(body)["object"] == "chat.completion")
      assert [captured] = FakeUpstream.requests(upstream)
      expected = "synthetic top\nsynthetic system\nsynthetic developer"

      if unquote(mode) == "full" do
        assert captured.json["instructions"] == expected
        assert Enum.map(captured.json["input"], & &1["role"]) == ["user"]
      else
        refute Map.has_key?(captured.json, "instructions")
        assert [instruction, user] = Enum.reject(captured.json["input"], &(&1["type"] == "additional_tools"))
        assert instruction["content"] == [%{"type" => "input_text", "text" => expected}]
        assert user["role"] == "user"
      end
    end
  end

  test "POST /v1/chat/completions enforces reasoning availability before gateway effort", %{
    conn: conn
  } do
    for requested_effort <- ["high", "custom-above-policy"] do
      persisted_effort = if requested_effort == "high", do: "high", else: "unknown"
      upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
      setup = gateway_setup(upstream)
      set_reasoning_policy!(setup, maximum_reasoning_effort: "medium")

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          Map.put(chat_payload(setup), "reasoning_effort", requested_effort)
        )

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

      assert Repo.aggregate(from(l in LedgerEntry, where: l.request_id == ^request.id), :count) ==
               0

      assert get_in(request.request_metadata, ["gateway_denial", "reasoning_policy"]) == %{
               "policy_mode" => "allow_up_to",
               "configured_effort" => "medium",
               "requested_effort" => persisted_effort,
               "applied_effort" => nil
             }
    end
  end

  test "POST /v1/chat/completions applies maximum, exact, and unrestricted reasoning policies", %{
    conn: conn
  } do
    cases = [
      {[maximum_reasoning_effort: "medium"], %{}, "medium", "allow_up_to"},
      {[maximum_reasoning_effort: "high"], %{"reasoning_effort" => "low"}, "low", "allow_up_to"},
      {[enforced_reasoning_effort: "high"], %{"reasoning_effort" => "low"}, "high", "always_use"},
      {[], %{}, nil, "unrestricted"},
      {[], %{"reasoning_effort" => "focused"}, "focused", "unrestricted"}
    ]

    for {policy, extra_payload, expected_effort, expected_mode} <- cases do
      upstream = start_upstream(completed_chat_upstream())
      setup = gateway_setup(upstream)
      set_reasoning_policy!(setup, policy)

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", Map.merge(chat_payload(setup), extra_payload))

      assert %{"id" => "resp_reasoning_policy_chat"} = json_response(response, 200)
      assert [captured] = FakeUpstream.requests(upstream)
      assert get_in(captured.json, ["reasoning", "effort"]) == expected_effort

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert get_in(attempt.response_metadata, ["reasoning", "policy_mode"]) == expected_mode
      assert get_in(attempt.response_metadata, ["reasoning", "applied_effort"]) == expected_effort
    end
  end

  test "POST /v1/chat/completions rewrites ultra to the highest catalog level and forwards none unchanged",
       %{conn: conn} do
    cases = [
      {"ultra", "xhigh", "ultra_to_xhigh"},
      {"none", "none", nil}
    ]

    for {requested_effort, expected_effort, expected_rewrite} <- cases do
      upstream = start_upstream(completed_chat_upstream())

      setup =
        gateway_setup(upstream,
          model_metadata: %{"supported_reasoning_levels" => ~w(low medium high xhigh)}
        )

      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          Map.put(chat_payload(setup), "reasoning_effort", requested_effort)
        )

      assert %{"id" => "resp_reasoning_policy_chat"} = json_response(response, 200)
      assert [captured] = FakeUpstream.requests(upstream)
      assert captured.json["reasoning"]["effort"] == expected_effort
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))

      assert get_in(attempt.response_metadata, ["reasoning", "requested_effort"]) ==
               requested_effort

      assert get_in(attempt.response_metadata, ["reasoning", "effective_effort"]) ==
               expected_effort

      assert get_in(attempt.response_metadata, ["reasoning", "rewrite"]) == expected_rewrite
    end
  end

  test "POST /v1/chat/completions non-streaming returns OpenAI chat shape", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_non_stream",
               "status" => "completed",
               "service_tier" => "fast",
               "model" => "provider-gpt-test-model",
               "output" => [
                 %{
                   "type" => "message",
                   "content" => [%{"type" => "output_text", "text" => "synthetic answer"}]
                 }
               ],
               "usage" => %{
                 "input_tokens" => 4,
                 "output_tokens" => 6,
                 "total_tokens" => 10,
                 "compute_units" => 7
               }
             }
           }}
        ])
      )

    setup =
      gateway_setup(upstream,
        model_metadata: %{
          "upstream_model" => %{"service_tiers" => [%{"id" => "priority"}]}
        }
      )

    payload =
      chat_payload(setup)
      |> Map.put("moderation", %{"model" => "omni-moderation-latest"})
      |> Map.put("reasoning_effort", "focused")
      |> Map.put("service_tier", "fast")

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", payload)

    assert %{
             "id" => "resp_chat_non_stream",
             "object" => "chat.completion",
             "service_tier" => "fast",
             "choices" => [
               %{
                 "index" => 0,
                 "message" => %{"role" => "assistant", "content" => "synthetic answer"},
                 "finish_reason" => "stop"
               }
             ],
             "usage" => %{
               "compute_units" => 7,
               "prompt_tokens" => 4,
               "completion_tokens" => 6,
               "total_tokens" => 10
             }
           } = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["model"] == setup.model.upstream_model_id
    assert captured.json["stream"] == true
    assert captured.json["store"] == false
    assert captured.json["service_tier"] == "priority"
    assert captured.json["moderation"] == %{"model" => "omni-moderation-latest"}

    assert captured.json["instructions"] == "Synthetic system"
    assert [%{"type" => "message", "role" => "user"}] = captured.json["input"]

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.reasoning_effort == "focused"
    assert get_in(request.request_metadata, ["openai_compatibility", "surface"]) == "openai_v1"

    assert get_in(request.request_metadata, ["openai_compatibility", "source_endpoint"]) ==
             "/v1/chat/completions"

    assert get_in(request.request_metadata, ["openai_compatibility", "translated_endpoint"]) ==
             "/backend-api/codex/responses"

    persistence_text = inspect({request.request_metadata, RequestLogs.list(setup.pool)})
    refute persistence_text =~ "Synthetic system"
    refute persistence_text =~ "Synthetic user"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"

    refute inspect({request.request_metadata, attempt.response_metadata, RequestLogs.list(setup.pool)}) =~ "compute_units"
  end

  test "POST /v1/chat/completions derives the Codex routing hint from the effective model and tier",
       %{conn: conn} do
    upstream_model = "provider-chat-routing-hint-model"

    upstream =
      start_upstream(
        # provenance: observed released Codex client source core/src/client.rs build_routing_hint_header (header format; replies invented)
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "POST",
            path: "/backend-api/codex/responses",
            headers: [
              required: %{"x-codex-routing-hint" => "model=#{upstream_model};tier=priority"}
            ],
            json: [
              valid: true,
              equals: %{"model" => upstream_model, "service_tier" => "priority"}
            ],
            respond: chat_routing_hint_completed_response("resp_chat_routing_hint_priority")
          ),
          FakeUpstream.expect_request(
            method: "POST",
            path: "/backend-api/codex/responses",
            headers: [required: %{"x-codex-routing-hint" => "model=#{upstream_model}"}],
            json: [valid: true, forbidden: ["service_tier"]],
            respond: chat_routing_hint_completed_response("resp_chat_routing_hint_default")
          )
        ])
      )

    setup =
      gateway_setup(upstream,
        upstream_model_id: upstream_model,
        model_metadata: chat_priority_tier_metadata()
      )

    priority =
      conn
      |> auth(setup)
      |> put_req_header("x-codex-routing-hint", "model=forged;tier=forged")
      |> post("/v1/chat/completions", Map.put(chat_payload(setup), "service_tier", "priority"))

    assert %{"id" => "resp_chat_routing_hint_priority"} = json_response(priority, 200)

    default =
      conn
      |> recycle()
      |> auth(setup)
      |> put_req_header("x-codex-routing-hint", "model=forged;tier=priority")
      |> post("/v1/chat/completions", chat_payload(setup))

    assert %{"id" => "resp_chat_routing_hint_default"} = json_response(default, 200)
    assert :ok = FakeUpstream.verify!(upstream)
    refute inspect(FakeUpstream.requests(upstream)) =~ "forged"
  end

  defp chat_priority_tier_metadata do
    %{"upstream_model" => %{"service_tiers" => [%{"id" => "priority"}]}}
  end

  defp chat_routing_hint_completed_response(id) do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => id,
           "status" => "completed",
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

  @tag :external_issues_229_231
  @tag :issue_231
  test "POST /v1/chat/completions uses a divergent healthy canonical alternate", %{conn: conn} do
    selected_upstream =
      start_upstream(FakeUpstream.json_response(%{"id" => "selected_must_not_dispatch"}))

    alternate_upstream = start_upstream(issue_231_completed_chat_response())

    {setup, alternate, source_proof} =
      issue_231_chat_gateway_setup(selected_upstream, alternate_upstream)

    assert source_proof.selected_digest != source_proof.alternate_digest

    response =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        setup
        |> chat_payload()
        |> Map.put("service_tier", "priority")
        |> Map.put("reasoning_effort", "high")
        |> put_in(["messages", Access.at(1), "content"], "issue-231-private-chat-input")
      )

    assert %{"id" => "resp_issue_231_chat", "object" => "chat.completion"} =
             json_response(response, 200)

    assert FakeUpstream.count(selected_upstream) == 0
    assert [captured] = FakeUpstream.requests(alternate_upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["model"] == setup.model.upstream_model_id
    assert captured.json["service_tier"] == "priority"
    assert get_in(captured.json, ["reasoning", "effort"]) == "high"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.pool_id == setup.pool.id
    assert request.api_key_id == setup.api_key.id
    assert request.model_id == setup.model.id
    assert request.status == "succeeded"
    assert request.endpoint == "/backend-api/codex/responses"

    assert get_in(request.request_metadata, ["openai_compatibility", "source_endpoint"]) ==
             "/v1/chat/completions"

    assert get_in(request.request_metadata, ["openai_compatibility", "translated_endpoint"]) ==
             "/backend-api/codex/responses"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
    assert attempt.pool_upstream_assignment_id == alternate.assignment.id
    assert attempt.upstream_identity_id == alternate.identity.id
    assert attempt.model_id == setup.model.id

    metadata_text =
      inspect({request.request_metadata, attempt.response_metadata, RequestLogs.list(setup.pool)})

    refute metadata_text =~ "issue-231-private-chat-input"
    refute metadata_text =~ "supported_reasoning_levels"
    refute metadata_text =~ "default_reasoning_level"
    refute metadata_text =~ "default_service_tier"
    refute metadata_text =~ "used_percent"
    refute metadata_text =~ setup.authorization
    refute metadata_text =~ setup.raw_key
    refute metadata_text =~ "upstream-token-issue-231"
  end

  @tag :model_serving_modes
  test "public Chat keeps one model id while switching only the outgoing Pool mode", %{
    conn: conn
  } do
    for stream? <- [false, true] do
      upstream = start_upstream(public_chat_mode_matrix_upstream())
      setup = gateway_setup(upstream)

      payload =
        chat_payload(setup)
        |> Map.put("stream", stream?)

      put_chat_model_serving_mode!(setup, "full")

      full_response =
        conn
        |> recycle()
        |> put_req_header("x-openai-internal-codex-responses-lite", "client-spoofed-lite")
        |> auth(setup)
        |> post("/v1/chat/completions", payload)

      assert_public_chat_mode_matrix_response!(full_response, stream?)

      put_chat_model_serving_mode!(setup, "lite")

      lite_response =
        conn
        |> recycle()
        |> put_req_header("x-openai-internal-codex-responses-lite", "client-spoofed-lite")
        |> auth(setup)
        |> post("/v1/chat/completions", payload)

      assert_public_chat_mode_matrix_response!(lite_response, stream?)

      assert [full_capture, lite_capture] = FakeUpstream.requests(upstream)
      assert full_capture.path == "/backend-api/codex/responses"
      assert lite_capture.path == "/backend-api/codex/responses"
      assert full_capture.json["model"] == setup.model.upstream_model_id
      assert lite_capture.json["model"] == setup.model.upstream_model_id
      assert_public_chat_mode_matrix_bodies!(full_capture, lite_capture)
      assert_public_chat_mode_matrix_headers!(full_capture, lite_capture)
      assert_public_chat_mode_matrix_metadata!(setup, ["full", "lite"])
    end
  end

  # Chat's translated custom choice retains the Lite restriction; named function
  # choices are covered by the Full/Lite HTTP boundary matrix.
  @tag :issue_241
  test "public Chat rejects a named custom choice on a Lite-served model before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(public_chat_mode_matrix_upstream())
    setup = gateway_setup(upstream)

    put_chat_model_serving_mode!(setup, "lite")

    payload =
      chat_payload(setup)
      |> Map.put("tools", [
        %{
          "type" => "custom",
          "custom" => %{"name" => "responses_tool_chat_tool"}
        }
      ])
      |> Map.put("tool_choice", %{
        "type" => "custom",
        "custom" => %{"name" => "responses_tool_chat_tool"}
      })

    response =
      conn
      |> recycle()
      |> auth(setup)
      |> post("/v1/chat/completions", payload)

    assert %{"error" => error} = json_response(response, 400)
    assert error["code"] == "unsupported_parameter"
    assert error["param"] == "tool_choice"

    assert FakeUpstream.requests(upstream) == [],
           "a rejected Lite typed choice must not reach the upstream"
  end

  @tag :prompt_cache_controls
  @tag :prompt_cache_adaptation
  test "POST /v1/chat/completions accepts prompt cache controls and adapts them at egress", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_prompt_cache_controls",
               "status" => "completed",
               "model" => "provider-gpt-test-model",
               "output" => [],
               "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)
    breakpoint = %{"mode" => "explicit"}
    options = %{"mode" => "explicit", "ttl" => "30m"}

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "prompt_cache_key" => "fixture-chat-cache-key",
        "prompt_cache_options" => options,
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "text",
                "text" => "fixture chat cache content",
                "prompt_cache_breakpoint" => breakpoint
              },
              %{
                "type" => "text",
                "text" => "fixture chat cache content after the breakpoint"
              }
            ]
          }
        ]
      })

    assert %{"id" => "resp_chat_prompt_cache_controls"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["prompt_cache_key"] == "fixture-chat-cache-key"
    refute Map.has_key?(captured.json, "prompt_cache_options")

    assert [
             %{
               "content" => [
                 %{"text" => "fixture chat cache content"},
                 %{"text" => "fixture chat cache content after the breakpoint"}
               ]
             }
           ] = captured.json["input"]

    refute inspect(captured.json) =~ "prompt_cache_breakpoint"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.response_metadata["prompt_cache_controls_downgraded"] == true
    refute Map.has_key?(request.request_metadata, "prompt_cache_controls_downgraded")
  end

  test "POST /v1/chat/completions keeps x-session-id local without forwarding it", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_x_session_id",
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
      )

    setup = gateway_setup(upstream)
    session_header = "chat-x-session-id-#{System.unique_integer([:positive])}"

    conn =
      conn
      |> auth(setup)
      |> put_req_header("session-id", " ")
      |> put_req_header("x-session-id", session_header)
      |> put_req_header("x-session-affinity", "chat-lower-priority-affinity")
      |> post("/v1/chat/completions", chat_payload(setup))

    assert %{"id" => "resp_chat_x_session_id"} = json_response(conn, 200)

    assert %CodexSession{} = session = Repo.get_by(CodexSession, session_key: session_header)
    refute Repo.get_by(CodexSession, session_key: "chat-lower-priority-affinity")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.request_metadata["codex_session_id"] == session.id
    assert request.request_metadata["codex_session_key"] == session_header

    assert get_in(request.request_metadata, ["openai_compatibility", "source_endpoint"]) ==
             "/v1/chat/completions"

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    captured_headers = Map.new(captured.headers)
    refute Map.has_key?(captured_headers, "session-id")
    refute Map.has_key?(captured_headers, "x-session-id")
    refute Map.has_key?(captured_headers, "x-session-affinity")
  end

  test "POST /v1/chat/completions preserves json_object response format in the upstream text format",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_json_mode",
          "status" => "completed",
          "model" => "provider-gpt-test-model",
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "json mode answer"}]
            }
          ],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 6, "total_tokens" => 10}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        Map.put(chat_payload(setup), "response_format", %{"type" => "json_object"})
      )

    assert %{
             "id" => "resp_chat_json_mode",
             "object" => "chat.completion",
             "choices" => [
               %{
                 "message" => %{"content" => "json mode answer"}
               }
             ]
           } = json_response(conn, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["text"]["format"]["type"] == "json_object"
    refute Map.has_key?(captured.json, "response_format")
  end

  test "POST /v1/chat/completions non-streaming backfills collected text deltas", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.created",
           %{
             "type" => "response.created",
             "response" => %{"id" => "resp_chat_delta_collect", "status" => "in_progress"}
           }},
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "delta"}},
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => " answer"}},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_delta_collect",
               "status" => "completed",
               "output" => []
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", chat_payload(setup))

    assert %{
             "id" => "resp_chat_delta_collect",
             "choices" => [
               %{"message" => %{"role" => "assistant", "content" => "delta answer"}}
             ]
           } = json_response(conn, 200)
  end

  test "POST /v1/chat/completions maps Responses function calls to chat tool calls", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_tool_call",
          "status" => "completed",
          "output" => [
            %{
              "type" => "function_call",
              "call_id" => "call_fixture",
              "name" => "lookup_fixture",
              "arguments" => "{\"query\":\"fixture\"}"
            }
          ],
          "usage" => %{"input_tokens" => 5, "output_tokens" => 2, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", Map.put(chat_payload(setup), "tools", [function_tool()]))

    assert %{
             "choices" => [
               %{"finish_reason" => "tool_calls", "message" => %{"tool_calls" => [tool_call]}}
             ]
           } =
             json_response(conn, 200)

    assert tool_call["id"] == "call_fixture"
    assert tool_call["type"] == "function"
    assert get_in(tool_call, ["function", "name"]) == "lookup_fixture"
    assert get_in(tool_call, ["function", "arguments"]) == "{\"query\":\"fixture\"}"

    assert [captured] = FakeUpstream.requests(upstream)
    assert [translated_tool] = captured.json["tools"]
    assert translated_tool["type"] == "function"
    assert translated_tool["name"] == "lookup_fixture"
    assert translated_tool["parameters"] == get_in(function_tool(), ["function", "parameters"])
    refute Map.has_key?(translated_tool, "function")
  end

  for upstream_format <- [:json, :sse] do
    test "buffered Chat replays only visible assistant text and tool calls from #{upstream_format}", %{conn: conn} do
      terminal = %{
        "id" => "resp_tool_reasoning",
        "status" => "completed",
        "output" => [
          %{"type" => "reasoning", "content" => [%{"type" => "reasoning_text", "text" => "synthetic private marker"}]},
          %{"type" => "message", "role" => "assistant", "content" => [%{"type" => "output_text", "text" => "checking"}]},
          %{"type" => "function_call", "call_id" => "call_lookup", "name" => "lookup", "arguments" => "{}"}
        ]
      }

      first_response =
        case unquote(upstream_format) do
          :json -> FakeUpstream.json_response(terminal)
          :sse -> FakeUpstream.sse_stream([{"response.completed", %{"type" => "response.completed", "response" => terminal}}])
        end

      final_response = FakeUpstream.json_response(%{"id" => "resp_follow_up", "status" => "completed", "output" => []})
      upstream = start_upstream(FakeUpstream.strict_sequence([first_response, final_response]))
      setup = gateway_setup(upstream)
      payload = %{"model" => setup.model.exposed_model_id, "messages" => [%{"role" => "user", "content" => "lookup"}]}
      path = "/v1/chat/completions"
      first = conn |> auth(setup) |> post(path, payload)

      assert [%{"finish_reason" => "tool_calls", "message" => message}] = json_response(first, 200)["choices"]
      assert message["content"] == "checking"
      assert [%{"id" => "call_lookup", "function" => %{"name" => "lookup", "arguments" => "{}"}}] = message["tool_calls"]
      aliases = ~w(reasoning reasoning_text reasoning_content)
      assert Map.take(message, aliases) == %{}
      assistant = Map.merge(message, Map.new(aliases, &{&1, "synthetic vendor marker"}))
      tool = %{"role" => "tool", "tool_call_id" => "call_lookup", "content" => "found"}
      replay = Map.update!(payload, "messages", &(&1 ++ [assistant, tool]))
      assert %{"id" => "resp_follow_up"} = conn |> auth(setup) |> post(path, replay) |> json_response(200)

      assert [_original, follow_up] = FakeUpstream.requests(upstream)

      assert [
               %{"role" => "user"},
               %{"role" => "assistant", "content" => [%{"type" => "output_text", "text" => "checking"}]},
               %{"type" => "function_call", "call_id" => "call_lookup", "name" => "lookup", "arguments" => "{}"},
               %{"type" => "function_call_output", "call_id" => "call_lookup", "output" => [%{"type" => "input_text", "text" => "found"}]}
             ] = follow_up.json["input"]

      refute CodexPooler.JSON.encode!(follow_up.json) =~ "synthetic vendor marker"
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  test "POST /v1/chat/completions accepts tool replay with empty assistant content", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_replay_fixture",
          "status" => "completed",
          "output" => []
        })
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{
            "role" => "assistant",
            "content" => [],
            "tool_calls" => [
              %{
                "id" => "call_fixture",
                "type" => "function",
                "function" => %{"name" => "fixture", "arguments" => "{}"}
              }
            ]
          },
          %{
            "role" => "tool",
            "tool_call_id" => "call_fixture",
            "content" => [%{"type" => "text", "text" => "synthetic result"}]
          }
        ]
      })

    assert %{"object" => "chat.completion"} = json_response(response, 200)
    assert [captured] = FakeUpstream.requests(upstream)

    assert Enum.any?(
             captured.json["input"],
             &(&1["type"] == "function_call" and &1["call_id"] == "call_fixture")
           )

    assert Enum.any?(
             captured.json["input"],
             &(&1["type"] == "function_call_output" and &1["call_id"] == "call_fixture")
           )
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions streaming emits chat completion chunks and done", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"codex.rate_limits", %{"type" => "codex.rate_limits", "limits" => []}},
          {"response.created",
           %{
             "type" => "response.created",
             "response" => %{
               "id" => "resp_chat_stream",
               "status" => "in_progress",
               "service_tier" => "fast"
             }
           }},
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "streamed answer"}},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_stream",
               "status" => "completed",
               "usage" => %{
                 "input_tokens" => 3,
                 "output_tokens" => 4,
                 "total_tokens" => 7,
                 "compute_units" => 7
               }
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("stream", true)
        |> Map.put("stream_options", %{"include_usage" => true})
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert conn.resp_body =~ "\"object\":\"chat.completion.chunk\""
    assert conn.resp_body =~ "\"role\":\"assistant\""
    assert conn.resp_body =~ "\"content\":\"streamed answer\""
    assert conn.resp_body =~ "\"finish_reason\":\"stop\""
    assert conn.resp_body =~ "\"choices\":[]"
    assert Enum.all?(chat_chunks(conn.resp_body), &(&1["service_tier"] == "fast"))

    assert conn.resp_body =~
             "\"usage\":{\"completion_tokens\":4,\"compute_units\":7,\"prompt_tokens\":3,\"total_tokens\":7}"

    assert conn.resp_body =~ "data: [DONE]\n\n"
    assert conn.resp_body |> chat_chunk_ids() |> Enum.uniq() == ["resp_chat_stream"]
    refute conn.resp_body =~ "response.output_text.delta"
    refute conn.resp_body =~ "codex.rate_limits"

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["stream"] == true
    refute Map.has_key?(captured.json, "stream_options")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "succeeded"
  end

  test "POST /v1/chat/completions rejects invalid service tiers before dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    for tier <- ["ultrafast", 1, []] do
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", Map.put(chat_payload(setup), "service_tier", tier))

      assert %{"error" => %{"code" => "invalid_request", "param" => "service_tier"}} =
               json_response(response, 400)
    end

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions emits a terminal error after visible abrupt close", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.abrupt_close_mid_stream([
          {"response.output_text.delta",
           %{
             "type" => "response.output_text.delta",
             "delta" => "visible-before-abrupt-close"
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", chat_payload(setup) |> Map.put("stream", true))

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert conn.resp_body =~ "\"role\":\"assistant\""
    assert conn.resp_body =~ "\"content\":\"visible-before-abrupt-close\""
    refute conn.resp_body =~ "data: [DONE]\n\n"
    refute conn.resp_body =~ "response.output_text.delta"

    assert [
             %{"choices" => [%{"delta" => %{"role" => "assistant"}}]},
             %{"choices" => [%{"delta" => %{"content" => "visible-before-abrupt-close"}}]},
             terminal
           ] = chat_chunks(conn.resp_body)

    assert terminal == synthetic_terminal_error()

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.endpoint == "/backend-api/codex/responses"
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.last_error_code == "upstream_stream_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_stream_error"

    assert Repo.all(from(d in BridgeDemotion)) == []

    assert Repo.all(from(c in RoutingCircuitState)) == []
    assert FakeUpstream.count(upstream) == 1
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions fails clean no-terminal EOF after visible output", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream(
          [
            {"response.output_text.delta",
             %{
               "type" => "response.output_text.delta",
               "delta" => "visible-before-clean-eof"
             }}
          ],
          done: false
        )
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", chat_payload(setup) |> Map.put("stream", true))

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert conn.resp_body =~ "\"role\":\"assistant\""
    assert conn.resp_body =~ "\"content\":\"visible-before-clean-eof\""
    refute conn.resp_body =~ "data: [DONE]\n\n"

    assert [
             %{"choices" => [%{"delta" => %{"role" => "assistant"}}]},
             %{"choices" => [%{"delta" => %{"content" => "visible-before-clean-eof"}}]},
             terminal
           ] = chat_chunks(conn.resp_body)

    assert terminal == synthetic_terminal_error()

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.last_error_code == "upstream_stream_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "upstream_stream_error"

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
    assert FakeUpstream.count(upstream) == 1
  end

  for {type, terminal} <- [
        {"response.failed", %{"type" => "response.failed", "response" => %{"id" => "resp_chat_split", "status" => "failed", "error" => %{"code" => "server_error", "message" => "synthetic"}}}},
        {"error", %{"type" => "error", "error" => %{"type" => "server_error", "code" => "server_error", "message" => "synthetic"}}}
      ] do
    @tag :streaming_chat
    @tag type: type, terminal: terminal
    test "POST /v1/chat/completions records a failure when #{type} spans two upstream chunks", %{conn: conn, type: type, terminal: terminal} do
      delta = "event: response.output_text.delta\ndata: " <> CodexPooler.JSON.encode!(%{"type" => "response.output_text.delta", "delta" => "visible"}) <> "\n\n"
      event = "event: #{type}\ndata: " <> CodexPooler.JSON.encode!(terminal) <> "\n\n"
      half = div(byte_size(event), 2)
      <<first::binary-size(^half), second::binary>> = event
      upstream = start_upstream(FakeUpstream.chunked_response([delta, first, second], headers: [{"content-type", "text/event-stream"}]))
      setup = gateway_setup(upstream)

      conn = conn |> auth(setup) |> post("/v1/chat/completions", chat_payload(setup) |> Map.put("stream", true))

      assert conn.status == 200
      assert %{"error" => %{"code" => "server_error"}} = List.last(chat_chunks(conn.resp_body))
      refute conn.resp_body =~ "data: [DONE]"

      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert {request.status, request.last_error_code} == {"failed", "server_error"}
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert {attempt.status, attempt.network_error_code} == {"failed", "server_error"}
    end
  end

  for {status, finish_reason} <- [{"completed", "stop"}, {"incomplete", "length"}] do
    @tag :streaming_chat
    @tag status: status, finish_reason: finish_reason
    test "POST /v1/chat/completions stays succeeded when the upstream resets after response.#{status}", %{conn: conn, status: status, finish_reason: finish_reason} do
      type = "response." <> status
      response = %{"id" => "resp_chat_reset", "status" => status, "output" => [], "usage" => %{"input_tokens" => 3, "output_tokens" => 1, "total_tokens" => 4}}
      response = if status == "incomplete", do: Map.put(response, "incomplete_details", %{"reason" => "max_output_tokens"}), else: response

      upstream =
        start_upstream(
          FakeUpstream.abrupt_close_mid_stream([
            {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "visible"}},
            {type, %{"type" => type, "response" => response}}
          ])
        )

      setup = gateway_setup(upstream)
      conn = conn |> auth(setup) |> post("/v1/chat/completions", chat_payload(setup) |> Map.put("stream", true))

      assert conn.resp_body =~ "data: [DONE]\n\n"
      assert %{"choices" => [%{"finish_reason" => ^finish_reason}]} = List.last(chat_chunks(conn.resp_body))
      assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
      assert {request.status, request.last_error_code} == {"succeeded", nil}
      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert attempt.status == "succeeded"
      assert Repo.all(from(d in BridgeDemotion)) == []
      assert Repo.all(from(c in RoutingCircuitState)) == []
    end
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions emits a terminal error after a visible tool call", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.abrupt_close_mid_stream([
          {"response.output_item.added",
           %{
             "type" => "response.output_item.added",
             "output_index" => 0,
             "item_id" => "call_chat_interrupted_tool",
             "item" => %{
               "type" => "function_call",
               "name" => "lookup_fixture",
               "arguments" => ""
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    responses =
      for _ <- 1..2 do
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          chat_payload(setup)
          |> Map.put("stream", true)
          |> Map.put("tools", [function_tool()])
        )
      end

    for response <- responses do
      assert [content_type] = get_resp_header(response, "content-type")
      assert content_type =~ "text/event-stream"
      assert response.status == 200
      refute response.resp_body =~ "\"role\":\"assistant\""
      refute response.resp_body =~ "data: [DONE]\n\n"
      refute response.resp_body =~ "response.output_item.added"

      assert [
               %{
                 "choices" => [
                   %{
                     "delta" => %{
                       "tool_calls" => [
                         %{
                           "id" => "call_chat_interrupted_tool",
                           "type" => "function",
                           "function" => %{"name" => "lookup_fixture", "arguments" => ""}
                         }
                       ]
                     }
                   }
                 ]
               },
               terminal
             ] = chat_chunks(response.resp_body)

      assert terminal == synthetic_terminal_error()
    end

    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert length(requests) == 2
    assert Enum.all?(requests, &(&1.transport == "http_sse"))
    assert Enum.all?(requests, &(&1.status == "failed"))
    assert Enum.all?(requests, &(&1.last_error_code == "upstream_stream_error"))

    attempts = Repo.all(from(a in Attempt, where: a.request_id in ^Enum.map(requests, & &1.id)))
    assert length(attempts) == 2
    assert Enum.all?(attempts, &(&1.status == "failed"))
    assert Enum.all?(attempts, &(&1.network_error_code == "upstream_stream_error"))

    assert Repo.all(from(d in BridgeDemotion)) == []
    assert Repo.all(from(c in RoutingCircuitState)) == []
    assert FakeUpstream.count(upstream) == 2
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions streaming emits early terminal errors as first chunk", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.failed",
           %{
             "type" => "response.failed",
             "error" => %{
               "type" => "invalid_request_error",
               "code" => "invalid_request_error",
               "message" => "synthetic chat streaming validation"
             },
             "response" => %{
               "id" => "resp_chat_stream_failed",
               "status" => "failed",
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request_error",
                 "message" => "synthetic chat streaming validation"
               }
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup) |> Map.put("stream", true)
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert [%{"error" => error}] = chat_chunks(conn.resp_body)
    assert error["message"] == "upstream request failed"
    assert error["type"] == "server_error"
    assert error["code"] == "invalid_request_error"
    refute Map.has_key?(error, "param")
    refute conn.resp_body =~ "synthetic chat streaming validation"
    refute conn.resp_body =~ "\"role\":\"assistant\""
    refute conn.resp_body =~ "\"choices\""
    refute conn.resp_body =~ "data: [DONE]\n\n"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.last_error_code == "invalid_request_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions treats whitespace event labels as absent and drops late frames",
       %{conn: conn} do
    failed =
      %{
        "type" => "response.failed",
        "prompt" => "private-chat-blank-label-sentinel",
        "response" => %{
          "id" => "resp_chat_blank_label",
          "status" => "failed",
          "error" => %{"code" => "server_error", "message" => "private provider detail"}
        }
      }

    raw_failed = "event: \t \ndata: " <> CodexPooler.JSON.encode!(failed) <> "\n\n"

    late_completed =
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{"id" => "resp_chat_late_completed", "status" => "completed"}
       }}

    upstream =
      start_upstream(FakeUpstream.sse_stream([raw_failed, late_completed], done: false))

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", chat_payload(setup) |> Map.put("stream", true))

    assert conn.status == 200
    assert [%{"error" => error}] = chat_chunks(conn.resp_body)
    assert error["message"] == "upstream request failed"
    assert error["code"] == "server_error"
    refute conn.resp_body =~ "private-chat-blank-label-sentinel"
    refute conn.resp_body =~ "private provider detail"
    refute conn.resp_body =~ "resp_chat_late_completed"
    refute conn.resp_body =~ "data: [DONE]"

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert request.last_error_code == "server_error"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == "server_error"
  end

  test "POST /v1/chat/completions streaming emits early incomplete as length finish", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.incomplete",
           %{
             "type" => "response.incomplete",
             "response" => %{
               "id" => "resp_chat_stream_incomplete",
               "status" => "incomplete",
               "incomplete_details" => %{"reason" => "max_output_tokens"},
               "usage" => %{"input_tokens" => 4, "output_tokens" => 0, "total_tokens" => 4}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("stream", true)
        |> Map.put("stream_options", %{"include_usage" => true})
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert conn.resp_body =~ "\"role\":\"assistant\""
    assert conn.resp_body =~ "\"finish_reason\":\"length\""
    assert conn.resp_body =~ "\"choices\":[]"

    assert conn.resp_body =~
             "\"usage\":{\"completion_tokens\":0,\"prompt_tokens\":4,\"total_tokens\":4}"

    assert conn.resp_body =~ "data: [DONE]\n\n"
    refute conn.resp_body =~ "\"error\""
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "succeeded"
    assert request.usage_status == "usage_known"
    assert is_nil(request.last_error_code)

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"
    assert attempt.usage_status == "usage_known"
    assert is_nil(attempt.network_error_code)
  end

  @tag :chat_content_filter_finish
  test "POST /v1/chat/completions non-streaming maps content filter incomplete reasons to finish_reason" do
    for reason <- ["content_filter", "content-filter"] do
      upstream =
        start_upstream(
          FakeUpstream.sse_stream([
            {"response.incomplete",
             %{
               "type" => "response.incomplete",
               "response" => %{
                 "id" => "resp_chat_content_filter_#{reason}",
                 "status" => "incomplete",
                 "incomplete_details" => %{"reason" => reason},
                 "output" => [
                   %{
                     "type" => "message",
                     "content" => [
                       %{"type" => "output_text", "text" => "synthetic filtered output"}
                     ]
                   }
                 ],
                 "usage" => %{"input_tokens" => 4, "output_tokens" => 1, "total_tokens" => 5}
               }
             }}
          ])
        )

      setup = gateway_setup(upstream)

      conn =
        build_conn()
        |> auth(setup)
        |> post("/v1/chat/completions", chat_payload(setup))

      assert %{"choices" => [%{"finish_reason" => "content_filter"}]} =
               json_response(conn, 200)

      refute conn.resp_body =~ "\"error\""
      assert FakeUpstream.count(upstream) == 1
    end
  end

  @tag :chat_content_filter_finish
  test "POST /v1/chat/completions streaming maps content filter incomplete reasons to finish_reason" do
    for reason <- ["content_filter", "content-filter"] do
      upstream =
        start_upstream(
          FakeUpstream.sse_stream([
            {"response.incomplete",
             %{
               "type" => "response.incomplete",
               "response" => %{
                 "id" => "resp_chat_stream_content_filter_#{reason}",
                 "status" => "incomplete",
                 "incomplete_details" => %{"reason" => reason},
                 "usage" => %{"input_tokens" => 4, "output_tokens" => 0, "total_tokens" => 4}
               }
             }}
          ])
        )

      setup = gateway_setup(upstream)

      conn =
        build_conn()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          chat_payload(setup)
          |> Map.put("stream", true)
          |> Map.put("stream_options", %{"include_usage" => true})
        )

      finish_reasons =
        conn.resp_body
        |> chat_chunks()
        |> Enum.flat_map(&Map.get(&1, "choices", []))
        |> Enum.map(& &1["finish_reason"])
        |> Enum.reject(&is_nil/1)

      assert [content_type] = get_resp_header(conn, "content-type")
      assert content_type =~ "text/event-stream"
      assert conn.status == 200
      assert List.last(finish_reasons) == "content_filter"
      assert conn.resp_body =~ "data: [DONE]\n\n"
      refute conn.resp_body =~ "\"error\""
      assert FakeUpstream.count(upstream) == 1
    end
  end

  for mode <- ~w(full lite), type <- ~w(response.failed error), phase <- [:early, :late] do
    @tag :streaming_chat
    test "real HTTP Chat #{mode} relays #{phase} #{type} as a terminal error" do
      assert_chat_terminal_failure(unquote(mode), unquote(type), unquote(phase))
    end
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions streaming backfills tool call ids from item events", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.created",
           %{
             "type" => "response.created",
             "response" => %{"id" => "resp_chat_stream_tool", "status" => "in_progress"}
           }},
          {"response.output_item.added",
           %{
             "type" => "response.output_item.added",
             "output_index" => 0,
             "item_id" => "call_chat_stream_tool",
             "item" => %{
               "type" => "function_call",
               "name" => "lookup_fixture",
               "arguments" => ""
             }
           }},
          {"response.function_call_arguments.delta",
           %{
             "type" => "response.function_call_arguments.delta",
             "output_index" => 0,
             "delta" => "{\"query\":\"fixture\"}"
           }},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_stream_tool",
               "status" => "completed",
               "usage" => %{"input_tokens" => 3, "output_tokens" => 4, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("stream", true)
        |> Map.put("tools", [function_tool()])
      )

    [tool_chunk | _rest] =
      conn.resp_body
      |> chat_chunks()
      |> Enum.filter(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) != nil))

    assert [tool_call] = get_in(tool_chunk, ["choices", Access.at(0), "delta", "tool_calls"])
    assert tool_call["id"] == "call_chat_stream_tool"
    assert conn.resp_body =~ "\"finish_reason\":\"tool_calls\""
    assert tool_call["type"] == "function"
    assert get_in(tool_call, ["function", "name"]) == "lookup_fixture"
    assert is_binary(get_in(tool_call, ["function", "arguments"]))

    refute conn.resp_body =~ ~s("id":null)
    assert conn.resp_body =~ "data: [DONE]\n\n"
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions streaming emits moderation-only chunks", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.created",
           %{
             "type" => "response.created",
             "response" => %{
               "id" => "resp_chat_stream_moderation",
               "status" => "in_progress"
             }
           }},
          {"response.moderation.completed",
           %{
             "type" => "response.moderation.completed",
             "moderation" => %{
               "input" => %{
                 "type" => "moderation_results",
                 "model" => "omni-moderation-latest",
                 "results" => []
               },
               "output" => %{
                 "type" => "moderation_results",
                 "model" => "omni-moderation-latest",
                 "results" => []
               }
             }
           }},
          {"response.output_text.delta",
           %{
             "type" => "response.output_text.delta",
             "delta" => "streamed moderated answer"
           }},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_chat_stream_moderation",
               "status" => "completed",
               "usage" => %{"input_tokens" => 3, "output_tokens" => 4, "total_tokens" => 7}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("moderation", %{"model" => "omni-moderation-latest"})
        |> Map.put("stream", true)
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert conn.resp_body =~ "\"choices\":[]"
    assert conn.resp_body =~ "\"moderation\""
    assert conn.resp_body =~ "\"input\":{\"model\":\"omni-moderation-latest\""
    assert conn.resp_body =~ "\"output\":{\"model\":\"omni-moderation-latest\""
    assert conn.resp_body =~ "\"content\":\"streamed moderated answer\""
    assert conn.resp_body =~ "data: [DONE]\n\n"

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["moderation"] == %{"model" => "omni-moderation-latest"}

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "succeeded"

    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"

    metadata = inspect({request.request_metadata, attempt.response_metadata})
    refute metadata =~ "Synthetic user"
    refute metadata =~ "streamed moderated answer"
    refute metadata =~ "omni-moderation-latest"
  end

  test "POST /v1/chat/completions rejects unsafe reasoning effort before dispatch", %{
    conn: conn
  } do
    unsafe_effort = "synthetic freeform effort text"
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("reasoning_effort", unsafe_effort)
      )

    assert %{"error" => error} = json_response(conn, 400)
    assert error["code"] == "invalid_request"
    assert error["param"] == "reasoning_effort"
    refute conn.resp_body =~ unsafe_effort
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  @tag :invalid_request_error
  test "POST /v1/chat/completions preserves local validation errors before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup) |> Map.put("function_call", "auto")
      )

    assert %{"error" => error} = json_response(conn, 400)
    assert error["type"] == "invalid_request_error"
    assert error["code"] == "invalid_request"
    assert error["message"] == "legacy function_call is not translatable"
    assert error["param"] == "function_call"
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  @tag :provider_invalid_request_redaction
  test "POST /v1/chat/completions non-streaming redacts provider invalid_request_error", %{
    conn: conn
  } do
    provider_message =
      "provider 400 leaked https://provider.internal.example/chat?key=sk-secret and account acct_123"

    upstream_error =
      provider_invalid_request_error("context_length_exceeded", provider_message, "messages")

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.failed",
           %{
             "type" => "response.failed",
             "error" => upstream_error,
             "response" => %{
               "id" => "resp_chat_provider_invalid_request",
               "status" => "failed",
               "error" => upstream_error
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn = conn |> auth(setup) |> post("/v1/chat/completions", chat_payload(setup))

    assert %{"error" => error} = json_response(conn, 502)
    assert error["message"] == "upstream request failed"
    assert error["type"] == "server_error"
    assert error["code"] == "context_length_exceeded"
    refute Map.has_key?(error, "param")
    refute conn.resp_body =~ provider_message
    refute conn.resp_body =~ "provider.internal.example"
    refute conn.resp_body =~ "sk-secret"
    refute conn.resp_body =~ "acct_123"
    refute conn.resp_body =~ "messages"
    assert FakeUpstream.count(upstream) == 1
  end

  @tag :provider_invalid_request_redaction
  test "POST /v1/chat/completions streaming redacts provider invalid_request_error", %{
    conn: conn
  } do
    provider_message =
      "provider 400 leaked https://provider.internal.example/chat-stream?key=sk-secret and prompt SENTINEL_CHAT_STREAM"

    upstream_error =
      provider_invalid_request_error("context_length_exceeded", provider_message, "messages")

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.failed",
           %{
             "type" => "response.failed",
             "error" => upstream_error,
             "response" => %{
               "id" => "resp_chat_stream_provider_invalid_request",
               "status" => "failed",
               "error" => upstream_error
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup) |> Map.put("stream", true)
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert [%{"error" => error}] = chat_chunks(conn.resp_body)
    assert error["message"] == "upstream request failed"
    assert error["type"] == "server_error"
    assert error["code"] == "context_length_exceeded"
    refute Map.has_key?(error, "param")
    refute conn.resp_body =~ provider_message
    refute conn.resp_body =~ "provider.internal.example"
    refute conn.resp_body =~ "sk-secret"
    refute conn.resp_body =~ "SENTINEL_CHAT_STREAM"
    refute conn.resp_body =~ "\"param\""
    refute conn.resp_body =~ "data: [DONE]\n\n"
    assert FakeUpstream.count(upstream) == 1
  end

  @tag :server_error_redaction
  test "POST /v1/chat/completions streaming redacts safe-looking terminal 502 errors", %{
    conn: conn
  } do
    provider_message =
      "provider failed at https://upstream.internal.example/internal/rate?token=secret"

    upstream_error = %{
      "type" => "api_error",
      "code" => "rate_limit_exceeded",
      "message" => provider_message,
      "param" => "provider_stack"
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.failed",
           %{
             "type" => "response.failed",
             "error" => upstream_error,
             "response" => %{
               "id" => "resp_chat_stream_safe_looking_server_failed",
               "status" => "failed",
               "error" => upstream_error
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup) |> Map.put("stream", true)
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert [%{"error" => error}] = chat_chunks(conn.resp_body)
    assert error["message"] == "upstream request failed"
    assert error["type"] == "server_error"
    assert error["code"] == "rate_limit_exceeded"
    refute Map.has_key?(error, "param")
    refute conn.resp_body =~ "provider failed"
    refute conn.resp_body =~ "upstream.internal.example"
    refute conn.resp_body =~ "/internal/rate"
    refute conn.resp_body =~ "provider_stack"
    refute conn.resp_body =~ "data: [DONE]\n\n"
    assert FakeUpstream.count(upstream) == 1
  end

  @tag :server_error_redaction
  test "POST /v1/chat/completions streaming redacts server-class upstream errors", %{
    conn: conn
  } do
    provider_message =
      "provider failed at https://upstream.internal.example/internal/path?token=secret"

    upstream_error = %{
      "type" => "internal_error",
      "code" => "internal_error",
      "message" => provider_message,
      "param" => "provider_stack"
    }

    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.failed",
           %{
             "type" => "response.failed",
             "error" => upstream_error,
             "response" => %{
               "id" => "resp_chat_stream_server_failed",
               "status" => "failed",
               "error" => upstream_error
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup) |> Map.put("stream", true)
      )

    assert [content_type] = get_resp_header(conn, "content-type")
    assert content_type =~ "text/event-stream"
    assert conn.status == 200
    assert [%{"error" => error}] = chat_chunks(conn.resp_body)
    assert error["message"] == "upstream request failed"
    assert error["type"] == "server_error"
    assert error["code"] == "internal_error"
    refute Map.has_key?(error, "param")
    refute conn.resp_body =~ "provider failed"
    refute conn.resp_body =~ "upstream.internal.example"
    refute conn.resp_body =~ "/internal/path"
    refute conn.resp_body =~ "provider_stack"
    refute conn.resp_body =~ "data: [DONE]\n\n"
    assert FakeUpstream.count(upstream) == 1
  end

  test "POST /v1/chat/completions falls back to Responses input and preserves additional tools",
       %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_fallback_input",
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "fallback answer"}]
            }
          ],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 3, "total_tokens" => 7}
        })
      )

    setup = gateway_setup(upstream)
    additional_tools_item = additional_tools_item()

    absent_messages_conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{"role" => "user", "content" => "synthetic chat fallback input"},
          additional_tools_item
        ]
      })

    empty_messages_conn =
      build_conn()
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [],
        "input" => "synthetic empty-message fallback input"
      })

    assert %{"id" => "resp_chat_fallback_input", "object" => "chat.completion"} =
             json_response(absent_messages_conn, 200)

    assert %{"id" => "resp_chat_fallback_input", "object" => "chat.completion"} =
             json_response(empty_messages_conn, 200)

    assert [absent_messages_request, empty_messages_request] = FakeUpstream.requests(upstream)

    assert absent_messages_request.path == "/backend-api/codex/responses"
    assert absent_messages_request.json["stream"] == true
    assert absent_messages_request.json["store"] == false
    refute Map.has_key?(absent_messages_request.json, "tools")
    refute Map.has_key?(absent_messages_request.json, "tool_choice")

    assert absent_messages_request.json["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic chat fallback input"}
               ]
             },
             additional_tools_item
           ]

    assert empty_messages_request.path == "/backend-api/codex/responses"

    assert empty_messages_request.json["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic empty-message fallback input"}
               ]
             }
           ]

    requests = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert length(requests) == 2
    assert Enum.all?(requests, &(&1.status == "succeeded"))
    assert Enum.all?(requests, &(&1.endpoint == "/backend-api/codex/responses"))
    assert Repo.aggregate(Attempt, :count) == 2

    metadata_text = inspect(Enum.map(requests, & &1.request_metadata))
    refute metadata_text =~ "synthetic chat fallback input"
    refute metadata_text =~ "synthetic empty-message fallback input"
    refute metadata_text =~ "lookup_additional_fixture"
  end

  test "POST /v1/chat/completions streams Responses-shaped fallbacks with terminal usage",
       %{
         conn: conn
       } do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.created",
           %{
             "type" => "response.created",
             "response" => %{"id" => "resp_fallback_chat_stream", "status" => "in_progress"}
           }},
          {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic fallback answer"}},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{
               "id" => "resp_fallback_chat_stream",
               "status" => "completed",
               "usage" => %{"input_tokens" => 5, "output_tokens" => 4, "total_tokens" => 9}
             }
           }}
        ])
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "input" => "synthetic fallback fallback input",
        "reasoning" => %{"effort" => "low"},
        "text" => %{"verbosity" => "low"},
        "include" => ["reasoning.encrypted_content"],
        "stream" => true,
        "stream_options" => %{"include_usage" => true}
      })

    assert response.status == 200
    assert [content_type] = get_resp_header(response, "content-type")
    assert content_type =~ "text/event-stream"
    assert response.resp_body =~ "\"object\":\"chat.completion.chunk\""
    assert response.resp_body =~ "\"content\":\"synthetic fallback answer\""
    assert response.resp_body =~ "\"finish_reason\":\"stop\""
    assert response.resp_body =~ "\"choices\":[]"

    assert response.resp_body =~
             "\"usage\":{\"completion_tokens\":4,\"prompt_tokens\":5,\"total_tokens\":9}"

    assert response.resp_body =~ "data: [DONE]\n\n"

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["stream"] == true
    assert captured.json["reasoning"] == %{"effort" => "low"}
    assert captured.json["text"] == %{"verbosity" => "low"}
    assert captured.json["include"] == ["reasoning.encrypted_content"]

    assert captured.json["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic fallback fallback input"}
               ]
             }
           ]

    refute Map.has_key?(captured.json, "stream_options")
  end

  test "POST /v1/chat/completions returns JSON for Responses-shaped fallbacks", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_fallback_chat_json",
          "status" => "completed",
          "model" => "provider-gpt-test-model",
          "output" => [
            %{
              "type" => "message",
              "content" => [
                %{"type" => "output_text", "text" => "synthetic fallback JSON answer"}
              ]
            }
          ],
          "usage" => %{"input_tokens" => 5, "output_tokens" => 4, "total_tokens" => 9}
        })
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "input" => "synthetic fallback JSON fallback input",
        "user" => "synthetic-client-identifier",
        "reasoning" => %{"effort" => "low"},
        "text" => %{"verbosity" => "low"},
        "include" => ["reasoning.encrypted_content"],
        "stream" => false
      })

    assert %{
             "id" => "resp_fallback_chat_json",
             "object" => "chat.completion",
             "choices" => [
               %{
                 "message" => %{
                   "role" => "assistant",
                   "content" => "synthetic fallback JSON answer"
                 },
                 "finish_reason" => "stop"
               }
             ],
             "usage" => %{"prompt_tokens" => 5, "completion_tokens" => 4, "total_tokens" => 9}
           } = json_response(response, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.path == "/backend-api/codex/responses"
    assert captured.json["stream"] == true
    assert captured.json["reasoning"] == %{"effort" => "low"}
    assert captured.json["text"] == %{"verbosity" => "low"}
    assert captured.json["include"] == ["reasoning.encrypted_content"]

    assert captured.json["input"] == [
             %{
               "type" => "message",
               "role" => "user",
               "content" => [
                 %{"type" => "input_text", "text" => "synthetic fallback JSON fallback input"}
               ]
             }
           ]

    refute Map.has_key?(captured.json, "messages")
    refute Map.has_key?(captured.json, "stream_options")

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.status == "succeeded"
    assert request.endpoint == "/backend-api/codex/responses"
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "succeeded"

    metadata_text =
      inspect({request.request_metadata, attempt.response_metadata, RequestLogs.list(setup.pool)})

    refute metadata_text =~ "synthetic fallback JSON fallback input"
    refute metadata_text =~ "synthetic fallback JSON answer"
    refute Map.has_key?(captured.json, "user")
    refute metadata_text =~ "synthetic-client-identifier"
  end

  test "POST /v1/chat/completions rejects malformed fallback input before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    invalid_cases = [
      {%{"messages" => []}, "invalid_request", "messages", "messages must be a non-empty array"},
      {%{
         "input" => [
           %{
             "type" => "additional_tools",
             "role" => "assistant",
             "tools" => [],
             "status" => "completed"
           }
         ]
       }, "invalid_request", "input", nil},
      {%{
         "input" => [
           %{
             "type" => "additional_tools",
             "role" => "developer",
             "tools" => [
               %{
                 "type" => "mcp",
                 "server_label" => "fixture-mcp",
                 "tunnel_id" => "mcp_tunnel_fixture"
               }
             ]
           }
         ]
       }, "invalid_request", "input", "remote MCP tools are not supported"},
      {%{"input" => "synthetic fallback input", "additional_tools" => []}, "unsupported_parameter", "additional_tools", "Unsupported parameter: additional_tools"}
    ]

    Enum.each(invalid_cases, fn {payload_update, expected_code, expected_param, expected_message} ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          Map.put(payload_update, "model", setup.model.exposed_model_id)
        )

      assert %{"error" => error} = json_response(response, 400)
      assert error["code"] == expected_code
      assert error["param"] == expected_param

      if expected_message do
        assert error["message"] == expected_message
      end

      refute response.resp_body =~ "synthetic fallback input"
      refute response.resp_body =~ "completed"
    end)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "POST /v1/chat/completions rejects malformed fallback instruction-role content before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "input" => [
          %{
            "role" => "developer",
            "content" => [%{"type" => "input_image", "image_url" => %{"url" => nil}}]
          }
        ]
      })

    assert %{"error" => error} = json_response(conn, 400)
    assert error["code"] == "invalid_request"
    assert error["param"] == "input"
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  @tag :unsupported_logprobs
  test "POST /v1/chat/completions rejects unsupported logprobs before dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    conn =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", Map.put(chat_payload(setup), "logprobs", true))

    assert %{"error" => error} = json_response(conn, 400)
    assert error["code"] == "unsupported_parameter"
    assert error["param"] == "logprobs"
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  @tag :input_audio_backport
  test "POST /v1/chat/completions translates SDK image and audio content parts", %{conn: conn} do
    audio_bytes = "synthetic wav bytes"
    audio_data = Base.encode64(audio_bytes)

    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_multimodal",
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "synthetic multimodal answer"}]
            }
          ],
          "usage" => %{"input_tokens" => 4, "output_tokens" => 6, "total_tokens" => 10}
        })
      )

    setup = gateway_setup(upstream, model_metadata: %{"input_modalities" => ["text", "image"]})

    payload = %{
      "model" => setup.model.exposed_model_id,
      "messages" => [
        %{
          "role" => "user",
          "content" => [
            %{"type" => "text", "text" => "synthetic multimodal chat"},
            %{"type" => "image_url", "image_url" => %{"url" => "https://example.com/sample.png"}},
            %{
              "type" => "input_audio",
              "input_audio" => %{"data" => audio_data, "format" => "wav"}
            }
          ]
        }
      ]
    }

    conn = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert_successful_chat_response!(conn, "resp_chat_multimodal")

    assert_captured_multimodal_summary!(
      upstream,
      "https://example.com/sample.png",
      expected_multimodal_summary("audio/wav", audio_bytes)
    )

    assert_audio_accounting_metadata_only!(setup.pool, [
      audio_bytes,
      audio_data,
      "synthetic multimodal chat",
      "https://example.com/sample.png"
    ])
  end

  @tag :input_audio_backport
  test "POST /v1/chat/completions translates OGG input audio with a safe upstream summary", %{
    conn: conn
  } do
    audio_source = "synthetic ogg fixture"
    canonical_data = Base.encode64(audio_source)
    audio_data = with_ascii_whitespace(canonical_data)
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_chat_audio_ogg"}))
    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post("/v1/chat/completions", %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{
            "role" => "user",
            "content" => [input_audio_part("ogg", audio_data)]
          }
        ]
      })

    assert_successful_chat_response!(response, "resp_chat_audio_ogg")
    assert_captured_audio_summary!(upstream, expected_audio_summary("audio/ogg", audio_source))

    assert_audio_accounting_metadata_only!(setup.pool, [audio_source, audio_data, canonical_data])
  end

  @tag :input_audio_backport
  test "POST /v1/chat/completions rejects malformed and unsupported input audio before side effects",
       %{
         conn: conn
       } do
    malformed_data = "not base64"
    flac_source = "synthetic flac fixture"
    flac_data = Base.encode64(flac_source)
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "must_not_dispatch"}))
    setup = gateway_setup(upstream)

    invalid_cases = [
      {input_audio_part("ogg", malformed_data), public_audio_error("input_audio data must be base64"), [malformed_data]},
      {input_audio_part("flac", flac_data), public_audio_error("message content part is not translatable"), [flac_source, flac_data, "flac"]}
    ]

    Enum.each(invalid_cases, fn {audio_part, expected_error, forbidden_values} ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", %{
          "model" => setup.model.exposed_model_id,
          "messages" => [%{"role" => "user", "content" => [audio_part]}]
        })

      assert_sanitized_audio_error_response!(response, expected_error, forbidden_values)
    end)

    assert_no_audio_side_effects!(upstream)
  end

  test "POST /v1/chat/completions rejects unsupported multimodal content before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    invalid_payloads = [
      %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{"type" => "image_url", "image_url" => "http://example.com/private.png"}
            ]
          }
        ]
      },
      %{
        "model" => setup.model.exposed_model_id,
        "messages" => [
          %{
            "role" => "user",
            "content" => [
              %{
                "type" => "input_audio",
                "input_audio" => %{"data" => Base.encode64("unsupported"), "format" => "flac"}
              }
            ]
          }
        ]
      }
    ]

    Enum.each(invalid_payloads, fn payload ->
      response = conn |> recycle() |> auth(setup) |> post("/v1/chat/completions", payload)

      assert %{"error" => %{"code" => code}} = json_response(response, 400)
      assert code in ["invalid_request", "unsupported_input_image_format"]
    end)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  @tag :unsupported_video_url
  test "POST /v1/chat/completions rejects video_url before dispatch in buffered and streaming modes",
       %{conn: conn} do
    sentinel = "https://example.com/video-url-sentinel.mp4"
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)
    file_count_before = Repo.aggregate(FileRecord, :count)

    assert file_count_before == 0

    for stream <- [false, true] do
      {response, log} =
        with_log(fn ->
          conn
          |> recycle()
          |> auth(setup)
          |> post("/v1/chat/completions", %{
            "model" => setup.model.exposed_model_id,
            "messages" => [
              %{
                "role" => "user",
                "content" => [%{"type" => "video_url", "video_url" => %{"url" => sentinel}}]
              }
            ],
            "stream" => stream
          })
        end)

      assert json_response(response, 400) == %{
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => "invalid_request",
                 "message" => "messages must contain role/content objects",
                 "param" => "messages"
               }
             }

      refute response.resp_body =~ sentinel
      refute log =~ sentinel
      assert FakeUpstream.count(upstream) == 0
      assert Repo.aggregate(Request, :count) == 0
      assert Repo.aggregate(Attempt, :count) == 0
      assert Repo.aggregate(FileRecord, :count) == file_count_before
    end
  end

  test "POST /v1/chat/completions rejects invalid strict nested function tools before dispatch",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)
    sentinel = "STRICT_FUNCTION_SENTINEL_DO_NOT_LOG"

    conn =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        Map.put(chat_payload(setup), "tools", [invalid_function_tool(sentinel)])
      )

    assert %{"error" => error} = json_response(conn, 400)
    assert error["code"] == "invalid_function_parameters"
    assert error["param"] == "tools.0.parameters.required"
    refute conn.resp_body =~ sentinel
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "POST /v1/chat/completions does not repair missing strict function schema types",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    payload =
      Map.put(chat_payload(setup), "tools", [
        strict_function_tool("missing_type_fixture", strict_schema_with_nested_type(nil))
      ])

    response = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert %{
             "error" => %{
               "code" => "invalid_function_parameters",
               "param" => "tools.0.parameters.properties.config.type"
             }
           } = json_response(response, 400)

    assert_no_chat_dispatch!(upstream)
  end

  test "POST /v1/chat/completions rejects public schema types outside the vocabulary",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    payload =
      Map.put(chat_payload(setup), "tools", [
        strict_function_tool(
          "invalid_type_fixture",
          strict_schema_with_nested_type("future-type")
        )
      ])

    response = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert %{
             "error" => %{
               "code" => "invalid_function_parameters",
               "param" => "tools.0.parameters.properties.config.type"
             }
           } = json_response(response, 400)

    assert_no_chat_dispatch!(upstream)
  end

  test "POST /v1/chat/completions translates custom definitions, choices, and completed calls",
       %{conn: conn} do
    input = "print(\"hello\")\nreturn 42"

    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_custom",
          "status" => "completed",
          "output" => [
            %{
              "type" => "custom_tool_call",
              "call_id" => "call_chat_custom",
              "name" => "code_exec",
              "input" => input
            }
          ]
        })
      )

    setup = gateway_setup(upstream)

    custom = %{
      "name" => "code_exec",
      "description" => "Executes fixture input",
      "format" => %{"type" => "text"}
    }

    payload =
      chat_payload(setup)
      |> Map.put("tools", [%{"type" => "custom", "custom" => custom}])
      |> Map.put("tool_choice", %{
        "type" => "custom",
        "custom" => %{"name" => "code_exec"}
      })

    response = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert %{
             "choices" => [
               %{
                 "message" => %{
                   "tool_calls" => [
                     %{
                       "id" => "call_chat_custom",
                       "type" => "custom",
                       "custom" => %{"name" => "code_exec", "input" => ^input}
                     }
                   ]
                 }
               }
             ]
           } = json_response(response, 200)

    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["tools"] == [Map.put(custom, "type", "custom")]
    assert captured.json["tool_choice"] == %{"type" => "custom", "name" => "code_exec"}

    flat_response =
      conn
      |> recycle()
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        Map.put(payload, "tools", [Map.put(custom, "type", "custom")])
      )

    assert %{"choices" => [%{"finish_reason" => "tool_calls"}]} =
             json_response(flat_response, 200)

    assert [_, flat_capture] = FakeUpstream.requests(upstream)
    assert flat_capture.json["tools"] == [Map.put(custom, "type", "custom")]
  end

  for mode <- ~w(full lite) do
    @tag mode: mode
    test "POST /v1/chat/completions replays returned custom and function calls with their results in #{mode} mode", %{conn: conn, mode: mode} do
      calls = [
        %{"type" => "custom_tool_call", "call_id" => "call_custom", "name" => "code_exec", "input" => "print(1)"},
        %{"type" => "function_call", "call_id" => "call_function", "name" => "lookup_fixture", "arguments" => "{}"}
      ]

      completed = %{"type" => "response.completed", "response" => %{"id" => "resp_chat_custom_replay", "status" => "completed", "output" => calls, "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}}}
      upstream = start_upstream(FakeUpstream.sse_stream([{"response.completed", completed}]))
      setup = gateway_setup(upstream)
      put_chat_model_serving_mode!(setup, mode)
      payload = Map.put(chat_payload(setup), "tools", [%{"type" => "custom", "custom" => %{"name" => "code_exec"}}, function_tool()])

      message =
        conn |> auth(setup) |> post("/v1/chat/completions", payload) |> json_response(200) |> get_in(["choices", Access.at(0), "message"])

      results = [
        %{"role" => "tool", "tool_call_id" => "call_function", "content" => "function result"},
        %{"role" => "tool", "tool_call_id" => "call_custom", "content" => "custom result"}
      ]

      replay = conn |> recycle() |> auth(setup) |> post("/v1/chat/completions", Map.update!(payload, "messages", &(&1 ++ [message | results])))
      assert json_response(replay, 200)["object"] == "chat.completion"
      assert [_first, captured] = FakeUpstream.requests(upstream)

      assert [
               %{"type" => "custom_tool_call", "call_id" => "call_custom", "name" => "code_exec", "input" => "print(1)"},
               %{"type" => "function_call", "call_id" => "call_function", "name" => "lookup_fixture", "arguments" => "{}"},
               %{"type" => "function_call_output", "call_id" => "call_function", "output" => [%{"type" => "input_text", "text" => "function result"}]},
               %{"type" => "custom_tool_call_output", "call_id" => "call_custom", "output" => [%{"type" => "input_text", "text" => "custom result"}]}
             ] = Enum.filter(captured.json["input"], &Map.has_key?(&1, "call_id"))
    end
  end

  test "POST /v1/chat/completions rejects malformed custom call replay before dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    for custom <- [%{"name" => "code_exec", "input" => " "}, %{"name" => "code_exec", "input" => %{}}, %{"name" => "code_exec"}, %{"name" => "", "input" => "print(1)"}, %{"input" => "print(1)"}] do
      call = %{"id" => "call_custom", "type" => "custom", "custom" => custom}
      messages = [%{"role" => "assistant", "content" => nil, "tool_calls" => [call]}, %{"role" => "tool", "tool_call_id" => "call_custom", "content" => "synthetic"}]
      response = conn |> recycle() |> auth(setup) |> post("/v1/chat/completions", Map.update!(chat_payload(setup), "messages", &(&1 ++ messages)))
      assert %{"error" => %{"code" => "invalid_request", "param" => "messages"}} = json_response(response, 400)
    end

    assert_no_chat_dispatch!(upstream)
  end

  @tag :streaming_chat
  test "POST /v1/chat/completions streams custom call input without JSON parsing", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.sse_stream([
          {"response.output_item.added",
           %{
             "type" => "response.output_item.added",
             "output_index" => 0,
             "item" => %{
               "type" => "custom_tool_call",
               "call_id" => "call_chat_custom_stream",
               "name" => "code_exec",
               "input" => ""
             }
           }},
          {"response.custom_tool_call_input.delta",
           %{
             "type" => "response.custom_tool_call_input.delta",
             "output_index" => 0,
             "delta" => "not-json:{"
           }},
          {"response.custom_tool_call_input.delta",
           %{
             "type" => "response.custom_tool_call_input.delta",
             "output_index" => 0,
             "delta" => "free-form"
           }},
          {"response.completed",
           %{
             "type" => "response.completed",
             "response" => %{"id" => "resp_chat_custom_stream", "status" => "completed"}
           }}
        ])
      )

    setup = gateway_setup(upstream)

    response =
      conn
      |> auth(setup)
      |> post(
        "/v1/chat/completions",
        chat_payload(setup)
        |> Map.put("stream", true)
        |> Map.put("tools", [
          %{"type" => "custom", "custom" => %{"name" => "code_exec"}}
        ])
      )

    tool_calls =
      response.resp_body
      |> chat_chunks()
      |> Enum.flat_map(&(get_in(&1, ["choices", Access.at(0), "delta", "tool_calls"]) || []))

    assert tool_calls == [
             %{
               "index" => 0,
               "id" => "call_chat_custom_stream",
               "type" => "custom",
               "custom" => %{"name" => "code_exec", "input" => ""}
             },
             %{"index" => 0, "custom" => %{"input" => "not-json:{"}},
             %{"index" => 0, "custom" => %{"input" => "free-form"}}
           ]

    assert response.resp_body =~ "data: [DONE]\n\n"
  end

  test "POST /v1/chat/completions does not repair strict structured output schemas",
       %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    cases = [
      {nil, "invalid_json_schema"},
      {"future-type", "invalid_json_schema"}
    ]

    Enum.each(cases, fn {nested_type, expected_code} ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post(
          "/v1/chat/completions",
          Map.put(chat_payload(setup), "response_format", %{
            "type" => "json_schema",
            "json_schema" => %{
              "name" => "fixture_schema",
              "strict" => true,
              "schema" => strict_schema_with_nested_type(nested_type)
            }
          })
        )

      assert %{
               "error" => %{
                 "code" => ^expected_code,
                 "param" => "text.format.schema.properties.config.type"
               }
             } = json_response(response, 400)
    end)

    assert_no_chat_dispatch!(upstream)
  end

  @tag :issue_78
  test "POST /v1/chat/completions rejects strict non-object roots before dispatch", %{conn: conn} do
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
           strict_function_tool("root_any_of_fixture", %{
             "type" => "object",
             "additionalProperties" => false,
             "properties" => %{"value" => %{"type" => "string"}},
             "required" => ["value"],
             "anyOf" => [
               %{
                 "type" => "object",
                 "additionalProperties" => false,
                 "properties" => %{"value" => %{"type" => "string"}},
                 "required" => ["value"]
               }
             ]
           })
         ]
       }}
    ]

    counts = durable_accounting_counts()

    Enum.each(invalid_cases, fn {expected_code, expected_param, fields} ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", Map.merge(chat_payload(setup), fields))

      assert %{
               "error" => %{
                 "type" => "invalid_request_error",
                 "code" => ^expected_code,
                 "param" => ^expected_param
               }
             } = json_response(response, 400)

      assert_no_chat_dispatch!(upstream)
      assert durable_accounting_counts() == counts
    end)
  end

  test "POST /v1/chat/completions translates named tool_choice and parallel tool call flags", %{
    conn: conn
  } do
    upstream =
      start_upstream(
        FakeUpstream.json_response(%{
          "id" => "resp_chat_tool_choice",
          "status" => "completed",
          "output" => [
            %{
              "type" => "message",
              "content" => [%{"type" => "output_text", "text" => "synthetic answer"}]
            }
          ],
          "usage" => %{"input_tokens" => 2, "output_tokens" => 3, "total_tokens" => 5}
        })
      )

    setup = gateway_setup(upstream)

    payload =
      chat_payload(setup)
      |> Map.put("tools", [function_tool()])
      |> Map.put("tool_choice", %{
        "type" => "function",
        "function" => %{"name" => "lookup_fixture"}
      })
      |> Map.put("parallel_tool_calls", false)

    conn = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert %{"id" => "resp_chat_tool_choice"} = json_response(conn, 200)
    assert [captured] = FakeUpstream.requests(upstream)
    assert captured.json["tool_choice"] == %{"type" => "function", "name" => "lookup_fixture"}
    assert captured.json["parallel_tool_calls"] == false
  end

  @tag :chat_allowed_tools_rejection
  test "POST /v1/chat/completions rejects Responses-only allowed tools before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    payload =
      chat_payload(setup)
      |> Map.put("tools", [function_tool()])
      |> Map.put("tool_choice", %{
        "type" => "allowed_tools",
        "mode" => "required",
        "tools" => [%{"type" => "function", "name" => "lookup_fixture"}]
      })

    response = conn |> auth(setup) |> post("/v1/chat/completions", payload)

    assert %{
             "error" => %{
               "type" => "invalid_request_error",
               "code" => "invalid_request",
               "message" => "tool_choice shape is not translatable",
               "param" => "tool_choice"
             }
           } = json_response(response, 400)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
    assert Repo.aggregate(LedgerEntry, :count) == 0
  end

  test "POST /v1/chat/completions rejects malformed tools and tool_choice before dispatch", %{
    conn: conn
  } do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    invalid_payloads = [
      Map.put(chat_payload(setup), "tools", [
        %{"type" => "function", "function" => %{"name" => "lookup_fixture"}}
      ]),
      Map.put(chat_payload(setup), "tools", [
        %{"type" => "function", "function" => %{"name" => "lookup_fixture", "parameters" => []}}
      ]),
      Map.put(chat_payload(setup), "tools", [
        %{"type" => "unknown", "function" => %{"name" => "lookup_fixture", "parameters" => %{}}}
      ]),
      Map.put(chat_payload(setup), "tools", [
        %{"type" => "custom", "name" => 42}
      ]),
      Map.put(chat_payload(setup), "tools", [
        %{"type" => "custom", "custom" => %{}}
      ]),
      Map.put(chat_payload(setup), "tools", [
        %{
          "type" => "custom",
          "custom" => %{"name" => "custom_fixture", "unsupported" => true}
        }
      ]),
      chat_payload(setup)
      |> Map.put("tools", [function_tool()])
      |> Map.put("tool_choice", %{"type" => "function", "name" => "missing_fixture"}),
      chat_payload(setup)
      |> Map.put("tools", [function_tool()])
      |> Map.put("tool_choice", %{"type" => "function", "function" => %{}}),
      chat_payload(setup)
      |> Map.put("tools", [%{"type" => "custom", "custom" => %{"name" => "custom_fixture"}}])
      |> Map.put("tool_choice", %{"type" => "custom", "name" => "custom_fixture"}),
      chat_payload(setup)
      |> Map.put("tools", [%{"type" => "custom", "custom" => %{"name" => "custom_fixture"}}])
      |> Map.put("tool_choice", %{
        "type" => "custom",
        "custom" => %{"name" => "missing_fixture"}
      })
    ]

    Enum.each(invalid_payloads, fn payload ->
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", payload)

      assert %{"error" => error} = json_response(response, 400)
      assert error["code"] == "invalid_request"
      assert error["param"] in ["tools", "tool_choice"]
    end)

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  test "POST /v1/chat/completions rejects legacy function fields before dispatch", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"id" => "should_not_dispatch"}))
    setup = gateway_setup(upstream)

    for {field, value} <- [
          {"functions", [%{"name" => "legacy_fixture"}]},
          {"function_call", "auto"}
        ] do
      response =
        conn
        |> recycle()
        |> auth(setup)
        |> post("/v1/chat/completions", Map.put(chat_payload(setup), field, value))

      assert %{"error" => error} = json_response(response, 400)
      assert error["code"] == "invalid_request"
      assert error["param"] == field
    end

    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  defp assert_chat_terminal_failure(mode, type, phase) do
    code = if phase == :late, do: "server_error", else: "invalid_request_error"
    error = %{"type" => code, "code" => code, "message" => "synthetic provider detail", "param" => "synthetic_param"}
    failed = if type == "error", do: %{"type" => type, "error" => error}, else: %{"type" => type, "response" => %{"id" => "resp_chat_failure", "status" => "failed", "error" => error}}
    prefix = if phase == :late, do: [{"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => "synthetic partial output"}}], else: []
    upstream = start_upstream(FakeUpstream.sse_stream(prefix ++ [{type, failed}]))
    setup = gateway_setup(upstream)
    put_chat_model_serving_mode!(setup, mode)
    port = start_public_endpoint!()
    payload = chat_payload(setup) |> Map.put("stream", true) |> Map.put("stream_options", %{"include_usage" => true})
    {headers, body} = curl_json_request!(port, setup.authorization, payload, "/v1/chat/completions")

    assert String.starts_with?(headers, "HTTP/1.1 200")
    assert String.contains?(String.downcase(headers), "content-type: text/event-stream")
    assert [%{"error" => public_error}] = Enum.filter(chat_chunks(body), &Map.has_key?(&1, "error"))
    assert List.last(chat_chunks(body)) == %{"error" => public_error}
    assert public_error == %{"type" => "server_error", "code" => code, "message" => "upstream request failed"}
    assert body =~ "synthetic partial output" == (phase == :late)
    refute body =~ "synthetic provider detail"
    refute body =~ "synthetic_param"
    refute body =~ "data: [DONE]"
    refute Enum.any?(chat_chunks(body), &(get_in(&1, ["choices", Access.at(0), "finish_reason"]) != nil))
    assert FakeUpstream.count(upstream) == 1

    assert [request] = Repo.all(from(r in Request, where: r.pool_id == ^setup.pool.id))
    assert request.transport == "http_sse"
    assert request.status == "failed"
    assert request.last_error_code == code
    assert request.request_metadata["routing"]["model_serving_mode"] == mode
    assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert attempt.status == "failed"
    assert attempt.network_error_code == code
  end

  defp chat_payload(setup) do
    %{
      "model" => setup.model.exposed_model_id,
      "messages" => [
        %{"role" => "system", "content" => "Synthetic system"},
        %{"role" => "user", "content" => "Synthetic user"}
      ]
    }
  end

  defp issue_231_chat_gateway_setup(selected_upstream, alternate_upstream) do
    setup = gateway_setup(selected_upstream, quota?: false)

    alternate =
      gateway_upstream(
        setup.pool,
        alternate_upstream,
        "upstream-token-issue-231-chat-alternate",
        compact?: false
      )

    prime_weekly_exhausted_quota!(setup.identity)
    prime_weekly_probe_quota!(alternate.identity)

    source = get_in(setup.model.metadata, ["source_assignment_models", setup.assignment.id])

    selected_source =
      source
      |> Map.put("service_tiers", [%{"id" => "priority"}])
      |> Map.put("default_reasoning_level", "medium")
      |> Map.put("default_service_tier", "default")

    # The reported pool diverged on presentation hints, which no longer split
    # a canonical partition. Keep them here as the realistic shape, and add
    # the behavioral field that does still split.
    alternate_source =
      selected_source
      |> Map.put("default_reasoning_level", "high")
      |> Map.put("default_service_tier", "priority")
      |> Map.put("context_window", 111_111)

    metadata =
      setup.model.metadata
      |> Map.put("source_assignment_ids", [setup.assignment.id, alternate.assignment.id])
      |> Map.put("source_assignment_models", %{
        setup.assignment.id => selected_source,
        alternate.assignment.id => alternate_source
      })

    model =
      setup.model
      |> Ecto.Changeset.change(%{source_assignment_count: 2, metadata: metadata})
      |> Repo.update!()

    {:ok, selected_canonical} = CanonicalModelSource.canonical_source(selected_source)
    {:ok, alternate_canonical} = CanonicalModelSource.canonical_source(alternate_source)

    {%{setup | model: model}, alternate,
     %{
       selected_digest: selected_canonical.digest,
       alternate_digest: alternate_canonical.digest
     }}
  end

  defp issue_231_completed_chat_response do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_issue_231_chat",
           "status" => "completed",
           "model" => "provider-gpt-test-model",
           "service_tier" => "priority",
           "output" => [
             %{
               "type" => "message",
               "content" => [%{"type" => "output_text", "text" => "synthetic chat answer"}]
             }
           ],
           "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}
         }
       }}
    ])
  end

  defp put_chat_model_serving_mode!(setup, mode) do
    timestamp = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    case Repo.get_by(ModelServingOverride,
           pool_id: setup.pool.id,
           exposed_model_id: setup.model.exposed_model_id
         ) do
      nil ->
        Repo.insert!(%ModelServingOverride{
          pool_id: setup.pool.id,
          exposed_model_id: setup.model.exposed_model_id,
          mode: mode,
          created_at: timestamp,
          updated_at: timestamp
        })

      override ->
        override
        |> Ecto.Changeset.change(mode: mode, updated_at: timestamp)
        |> Repo.update!()
    end
  end

  defp public_chat_mode_matrix_upstream do
    FakeUpstream.sse_stream([
      {"response.created",
       %{
         "type" => "response.created",
         "response" => %{"id" => "resp_public_chat_mode_matrix", "status" => "in_progress"}
       }},
      {"response.output_text.delta",
       %{
         "type" => "response.output_text.delta",
         "delta" => "synthetic public chat mode answer"
       }},
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_public_chat_mode_matrix",
           "status" => "completed",
           "model" => "provider-gpt-test-model",
           "output" => [],
           "usage" => %{"input_tokens" => 2, "output_tokens" => 3, "total_tokens" => 5}
         }
       }}
    ])
  end

  defp assert_public_chat_mode_matrix_response!(response, false) do
    assert %{"id" => "resp_public_chat_mode_matrix", "object" => "chat.completion"} =
             json_response(response, 200)
  end

  defp assert_public_chat_mode_matrix_response!(response, true) do
    assert response.status == 200
    assert [content_type] = get_resp_header(response, "content-type")
    assert content_type =~ "text/event-stream"
    assert response.resp_body =~ "chat.completion.chunk"
    assert response.resp_body =~ "synthetic public chat mode answer"
  end

  defp assert_public_chat_mode_matrix_headers!(full_capture, lite_capture) do
    mode_header = "x-openai-internal-codex-responses-lite"
    full_headers = Map.new(full_capture.headers)
    lite_headers = Map.new(lite_capture.headers)

    refute Map.has_key?(full_headers, mode_header)
    assert lite_headers[mode_header] == "true"

    assert comparable_public_chat_headers(full_headers) ==
             comparable_public_chat_headers(lite_headers)
  end

  defp comparable_public_chat_headers(headers) do
    Map.drop(headers, [
      "x-openai-internal-codex-responses-lite",
      "content-length",
      "host",
      "authorization",
      "chatgpt-account-id"
    ])
  end

  defp assert_public_chat_mode_matrix_bodies!(full_capture, lite_capture) do
    mode_specific_keys = ["input", "instructions", "reasoning", "parallel_tool_calls"]

    assert Map.drop(full_capture.json, mode_specific_keys) ==
             Map.drop(lite_capture.json, mode_specific_keys)

    assert is_list(full_capture.json["input"])
    assert is_list(lite_capture.json["input"])

    assert [
             %{
               "type" => "message",
               "role" => "developer",
               "content" => [%{"type" => "input_text", "text" => instructions}]
             }
             | lite_input
           ] = Enum.drop(lite_capture.json["input"], 1)

    assert instructions == full_capture.json["instructions"]
    assert lite_input == full_capture.json["input"]
    assert get_in(lite_capture.json, ["reasoning", "context"]) == "all_turns"
    assert lite_capture.json["parallel_tool_calls"] == false
  end

  defp assert_public_chat_mode_matrix_metadata!(setup, modes) do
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

      assert request.endpoint == "/backend-api/codex/responses"
      assert request.transport == "http_sse"
      assert request.status == "succeeded"
      assert Map.take(request.request_metadata["routing"], expected_keys) == expected

      assert [attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
      assert attempt.status == "succeeded"
      assert Map.take(attempt.response_metadata["routing"], expected_keys) == expected
    end
  end

  defp expected_multimodal_summary(mime, source) do
    %{
      content_types: ["input_text", "input_image", "input_audio"],
      image_url_preserved?: true,
      audio: expected_audio_summary(mime, source)
    }
  end

  defp assert_successful_chat_response!(response, expected_id) do
    unless response.status == 200 do
      flunk("expected successful Chat response status")
    end

    case CodexPooler.JSON.decode(response.resp_body) do
      {:ok, %{"id" => ^expected_id}} ->
        :ok

      {:ok, _response_body} ->
        flunk("expected successful Chat response id")

      _other ->
        flunk("expected JSON Chat response")
    end
  end

  defp assert_captured_multimodal_summary!(upstream, expected_image_url, expected) do
    case FakeUpstream.requests(upstream) do
      [captured] ->
        case captured_multimodal_summary(captured, expected_image_url) do
          {:ok, ^expected} ->
            :ok

          {:ok, _summary} ->
            flunk("captured multimodal summary did not match expected metadata")

          {:error, :unexpected_multimodal_shape} ->
            flunk("captured request lacked safe multimodal metadata")
        end

      _requests ->
        flunk("expected one captured request with safe multimodal metadata")
    end
  end

  defp captured_multimodal_summary(
         %{json: %{"input" => [%{"content" => content}]}},
         expected_image_url
       )
       when is_list(content) do
    with {:ok, content_types} <- safe_content_types(content),
         {:ok, audio_summary} <- safe_audio_summary_from_content(content) do
      {:ok,
       %{
         content_types: content_types,
         image_url_preserved?: image_url_preserved?(content, expected_image_url),
         audio: audio_summary
       }}
    else
      _value -> {:error, :unexpected_multimodal_shape}
    end
  end

  defp captured_multimodal_summary(_captured, _expected_image_url),
    do: {:error, :unexpected_multimodal_shape}

  defp safe_content_types(content) do
    content
    |> Enum.reduce_while([], fn
      %{"type" => type}, types when is_binary(type) ->
        {:cont, [type | types]}

      _part, _types ->
        {:halt, :error}
    end)
    |> case do
      :error -> {:error, :unexpected_multimodal_shape}
      types -> {:ok, Enum.reverse(types)}
    end
  end

  defp safe_audio_summary_from_content(content) do
    content
    |> Enum.find(fn
      %{"type" => "input_audio"} -> true
      _part -> false
    end)
    |> safe_audio_part_summary()
  end

  defp image_url_preserved?(content, expected_image_url) do
    case Enum.at(content, 1) do
      %{"type" => "input_image", "image_url" => ^expected_image_url} -> true
      _part -> false
    end
  end

  defp set_reasoning_policy!(setup, attrs) do
    setup.api_key
    |> Ecto.Changeset.change(attrs)
    |> Repo.update!()
  end

  defp completed_chat_upstream do
    FakeUpstream.sse_stream([
      {"response.completed",
       %{
         "type" => "response.completed",
         "response" => %{
           "id" => "resp_reasoning_policy_chat",
           "status" => "completed",
           "model" => "provider-gpt-test-model",
           "output" => [],
           "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}
         }
       }}
    ])
  end

  defp function_tool do
    %{
      "type" => "function",
      "function" => %{
        "name" => "lookup_fixture",
        "parameters" => %{
          "type" => "object",
          "properties" => %{"query" => %{"type" => "string"}}
        }
      }
    }
  end

  defp strict_function_tool(name, parameters) do
    %{
      "type" => "function",
      "function" => %{
        "name" => name,
        "strict" => true,
        "parameters" => parameters
      }
    }
  end

  defp strict_schema_with_nested_type(type) do
    nested = %{
      "additionalProperties" => false,
      "properties" => %{"value" => %{"type" => "string"}},
      "required" => ["value"]
    }

    nested = if is_nil(type), do: nested, else: Map.put(nested, "type", type)

    %{
      "type" => "object",
      "additionalProperties" => false,
      "properties" => %{"config" => nested},
      "required" => ["config"]
    }
  end

  defp assert_no_chat_dispatch!(upstream) do
    assert FakeUpstream.count(upstream) == 0
    assert Repo.aggregate(Request, :count) == 0
    assert Repo.aggregate(Attempt, :count) == 0
  end

  defp durable_accounting_counts do
    %{
      requests: Repo.aggregate(Request, :count),
      attempts: Repo.aggregate(Attempt, :count),
      ledger_entries: Repo.aggregate(LedgerEntry, :count),
      request_log_facts: Repo.aggregate(RequestLogFact, :count)
    }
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

  defp invalid_function_tool(sentinel) do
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
  end

  defp provider_invalid_request_error(code, provider_message, param) do
    %{
      "type" => "invalid_request_error",
      "code" => code,
      "message" => provider_message,
      "param" => param
    }
  end

  defp chat_chunk_ids(body) do
    ~r/"id":"([^"]+)"/
    |> Regex.scan(body)
    |> Enum.map(fn [_match, id] -> id end)
  end

  defp chat_chunks(body) do
    body
    |> String.split("\n\n", trim: true)
    |> Enum.filter(&String.starts_with?(&1, "data: "))
    |> Enum.map(&String.replace_prefix(&1, "data: ", ""))
    |> Enum.reject(&(&1 == "[DONE]"))
    |> Enum.map(&CodexPooler.JSON.decode!/1)
  end

  defp synthetic_terminal_error do
    %{
      "error" => %{
        "message" => "upstream request failed: stream interrupted before terminal response event",
        "type" => "server_error",
        "code" => "server_error",
        "param" => nil
      }
    }
  end
end
