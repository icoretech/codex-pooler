defmodule CodexPoolerWeb.V1.InstructionsTypeContractTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [auth: 2, curl_json_request!: 4, gateway_setup: 1, gateway_setup: 2, public_websocket_connect_with_request_headers!: 5, public_websocket_receive_text!: 3, public_websocket_send_text!: 4, start_public_endpoint!: 0, start_upstream: 1]

  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request}
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Pools.ModelServingOverride
  alias CodexPooler.Repo

  for mode <- ~w(full lite), placement <- [:prefix, :explicit] do
    @tag :developer_prefix
    test "#{mode} Responses dispatch preserves #{placement} guidance on GPT-6.3", %{conn: conn} do
      upstream = start_upstream(FakeUpstream.json_response(%{"id" => "resp_guidance"}))
      setup = gateway_setup(upstream, exposed_model_id: "gpt-6.3-astra", upstream_model_id: "gpt-6.3-astra")
      now = DateTime.utc_now()
      mode = unquote(mode)
      Repo.insert!(%ModelServingOverride{pool_id: setup.pool.id, exposed_model_id: setup.model.exposed_model_id, mode: mode, created_at: now, updated_at: now})
      user = %{"role" => "user", "content" => "synthetic input"}
      developer = %{"role" => "developer", "content" => "synthetic guidance"}
      payload = if unquote(placement) == :prefix, do: %{"input" => [developer, user]}, else: %{"instructions" => developer["content"], "input" => [user]}
      response = conn |> auth(setup) |> post("/v1/responses", Map.put(payload, "model", setup.model.exposed_model_id))
      assert response.status == 200
      assert [%{path: "/backend-api/codex/responses", json: body}] = FakeUpstream.requests(upstream)
      assert Repo.one!(Request).request_metadata["routing"]["model_serving_mode"] == mode

      if mode == "full" and unquote(placement) == :explicit do
        assert body["instructions"] == developer["content"]
        assert [%{"role" => "user"}] = body["input"]
      else
        assert body["instructions"] in [nil, ""]

        messages =
          case {mode, body["input"]} do
            {"lite", [%{"type" => "additional_tools"} | messages]} -> messages
            {"full", messages} -> messages
          end

        assert [%{"role" => "developer", "content" => [%{"text" => "synthetic guidance"}]}, %{"role" => "user"}] = messages
      end
    end
  end

  for mode <- ~w(full lite), transport <- [:json, :sse, :websocket] do
    @tag mode: mode, transport: transport
    test "#{mode} Responses #{transport} keeps tool notices beside their declarations", %{conn: conn, transport: transport, mode: mode} do
      terminal = %{"type" => "response.completed", "response" => %{"id" => "resp_manifest_order", "object" => "response", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}}}

      upstream =
        case transport do
          :websocket -> FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(terminal)])
          :sse -> FakeUpstream.sse_stream([terminal])
          :json -> FakeUpstream.json_response(terminal["response"])
        end
        |> start_upstream()

      setup = gateway_setup(upstream)
      now = DateTime.utc_now()
      Repo.insert!(%ModelServingOverride{pool_id: setup.pool.id, exposed_model_id: setup.model.exposed_model_id, mode: mode, created_at: now, updated_at: now})

      manifest = fn name ->
        tool = %{"type" => "function", "name" => name, "parameters" => %{"type" => "object", "properties" => %{}}, "strict" => false}
        %{"type" => "additional_tools", "role" => "developer", "tools" => [tool]}
      end

      first = manifest.("first_tool")
      second = manifest.("second_tool")

      input = [
        first,
        %{"role" => "user", "content" => "first turn"},
        %{"type" => "message", "role" => "developer", "content" => "additional tool follows"},
        second,
        %{"type" => "message", "role" => "developer", "content" => "first tool unavailable"},
        %{"role" => "user", "content" => "second turn"}
      ]

      payload = %{"model" => setup.model.exposed_model_id, "input" => input, "stream" => transport != :json}
      assert_manifest_completion(conn, setup, payload, transport)
      assert [%{path: "/backend-api/codex/responses", json: body}] = FakeUpstream.requests(upstream)
      assert body["instructions"] in [nil, ""]
      assert body["tools"] in [nil, []]

      assert [
               ^first,
               %{"role" => "user", "content" => [%{"text" => "first turn"}]},
               %{"role" => "developer", "content" => [%{"text" => "additional tool follows"}]},
               ^second,
               %{"role" => "developer", "content" => [%{"text" => "first tool unavailable"}]},
               %{"role" => "user", "content" => [%{"text" => "second turn"}]}
             ] = body["input"]

      assert Repo.one!(Request).request_metadata["routing"]["model_serving_mode"] == mode
    end
  end

  defp assert_manifest_completion(_conn, setup, payload, :websocket) do
    {conn, websocket, ref, _headers} = public_websocket_connect_with_request_headers!(start_public_endpoint!(), setup, "manifest-#{System.unique_integer([:positive])}", "/v1/responses", [{"openai-beta", "responses_websockets=2026-02-06"}])

    try do
      {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(Map.put(payload, "type", "response.create")))
      {_conn, _websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
      assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(frame)
    after
      Mint.HTTP.close(conn)
    end
  end

  defp assert_manifest_completion(conn, setup, payload, transport) do
    response = conn |> auth(setup) |> post("/v1/responses", payload)
    assert response.status == 200
    if transport == :sse, do: assert(response.resp_body =~ "response.completed")
  end

  for mode <- ~w(full lite), surface <- [:responses, :chat_messages, :chat_fallback], transport <- [:json, :sse, :websocket], transport != :websocket or surface == :responses do
    @tag :instructions_type_contract
    test "#{mode} #{surface} #{transport} refuses malformed instructions before effects" do
      terminal = %{"type" => "response.completed", "response" => %{"id" => "resp_instructions_contract", "object" => "response", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 2, "output_tokens" => 1, "total_tokens" => 3}}}
      upstream_mode = if unquote(transport) == :websocket, do: FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(terminal)]), else: FakeUpstream.sse_stream([terminal])
      upstream = start_upstream(upstream_mode)
      setup = gateway_setup(upstream)
      now = DateTime.utc_now() |> DateTime.truncate(:microsecond)
      Repo.insert!(%ModelServingOverride{pool_id: setup.pool.id, exposed_model_id: setup.model.exposed_model_id, mode: unquote(mode), created_at: now, updated_at: now})
      port = start_public_endpoint!()

      for lifted? <- [false, true], instructions <- [1, 1.5, true, %{}, [], [%{"role" => "developer", "content" => "synthetic"}]] do
        input = if(lifted?, do: [%{"role" => "system", "content" => "synthetic system"}, %{"role" => "developer", "content" => "synthetic developer"}], else: []) ++ [%{"role" => "user", "content" => "synthetic user"}]
        input_field = if unquote(surface) == :chat_messages, do: "messages", else: "input"
        path = if unquote(surface) == :responses, do: "/v1/responses", else: "/v1/chat/completions"
        payload = %{"model" => setup.model.exposed_model_id, input_field => input, "instructions" => instructions, "stream" => unquote(transport) != :json}

        error =
          if unquote(transport) == :websocket do
            {conn, websocket, ref, _headers} = public_websocket_connect_with_request_headers!(port, setup, "instructions-contract-#{System.unique_integer([:positive])}", path, [{"openai-beta", "responses_websockets=2026-02-06"}])

            try do
              {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(Map.put(payload, "type", "response.create")))
              {_conn, _websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
              assert %{"type" => "error", "status" => 400, "error" => error} = CodexPooler.JSON.decode!(frame)
              error
            after
              Mint.HTTP.close(conn)
            end
          else
            {headers, body} = curl_json_request!(port, setup.authorization, payload, path)
            assert String.starts_with?(headers, "HTTP/1.1 400")
            CodexPooler.JSON.decode!(body)["error"]
          end

        assert error == %{"type" => "invalid_request_error", "code" => "invalid_request", "param" => "instructions", "message" => "instructions must be a string or null"}
        assert FakeUpstream.count(upstream) == 0
        assert Repo.aggregate(Request, :count) == 0
        assert Repo.aggregate(Attempt, :count) == 0
        assert Repo.aggregate(LedgerEntry, :count) == 0
      end
    end
  end
end
