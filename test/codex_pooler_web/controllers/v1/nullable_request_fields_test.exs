defmodule CodexPoolerWeb.V1.NullableRequestFieldsTest do
  # The OpenAI SDKs type these optional fields as nullable and send an argument
  # passed as None/null as JSON null, so null has to mean the field is unset.
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [auth: 2, gateway_setup: 1, public_websocket_connect_with_request_headers!: 5, public_websocket_receive_text!: 3, public_websocket_send_text!: 4, start_public_endpoint!: 0, start_upstream: 1]

  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport, only: [model_serving_scope: 0, set_model_serving_mode!: 3]

  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.OpenAICompatibility.{Chat, Responses}

  @chat "/v1/chat/completions"
  @responses "/v1/responses"

  @nullable %{
    @chat => ~w(audio frequency_penalty logit_bias logprobs max_completion_tokens max_tokens modalities moderation n prediction presence_penalty reasoning_effort seed service_tier stop stream_options top_logprobs verbosity),
    @responses => ~w(background context_management conversation max_output_tokens max_tool_calls moderation previous_response_id prompt reasoning service_tier storage_routing stream_options top_logprobs truncation)
  }

  @not_nullable %{
    @chat => ~w(functions function_call prompt_cache_options response_format tool_choice tools web_search_options),
    @responses => ~w(access_programs background_options image prompt_cache_options tool_choice tools)
  }

  for route <- [@chat, @responses], mode <- ~w(full lite) do
    @tag route: route, mode: mode
    test "#{route} #{mode} dispatches null optional fields like omitted ones", %{route: route, mode: mode} do
      upstream = start_upstream(FakeUpstream.sse_stream([{"response.completed", completed()}]))
      setup = gateway_setup(upstream)
      set_model_serving_mode!(model_serving_scope(), setup, mode)
      assert post_payload(setup, route, %{}).status == 200
      assert post_payload(setup, route, Map.new(@nullable[route], &{&1, nil})).status == 200
      assert [control, sent] = FakeUpstream.requests(upstream)
      # client_metadata carries per-request identifiers.
      assert Map.delete(sent.json, "client_metadata") == Map.delete(control.json, "client_metadata")
    end
  end

  for {route, adapter} <- [{@chat, Chat}, {@responses, Responses}] do
    @tag route: route, adapter: adapter
    test "#{route} still refuses malformed values and nulls outside the nullable fields", %{route: route, adapter: adapter} do
      assert {:ok, _coerced} = adapter.coerce(payload(route, "sample-model", %{}))
      refused = Enum.map(@nullable[route], &{&1, ["synthetic malformed value"]}) ++ Enum.map(@not_nullable[route], &{&1, nil})

      for {field, value} <- refused do
        assert {:error, %{status: 400}} = adapter.coerce(payload(route, "sample-model", %{field => value}))
      end
    end
  end

  test "a websocket response.create treats null optional fields as omitted" do
    upstream = start_upstream(FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(completed())]))
    setup = gateway_setup(upstream)
    port = start_public_endpoint!()
    {conn, websocket, ref, _headers} = public_websocket_connect_with_request_headers!(port, setup, "nullable-fields-#{System.unique_integer([:positive])}", @responses, [{"openai-beta", "responses_websockets=2026-02-06"}])

    try do
      create = Map.merge(%{"type" => "response.create", "model" => setup.model.exposed_model_id, "input" => "synthetic"}, Map.new(@nullable[@responses], &{&1, nil}))
      {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(create))
      {_conn, _websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
      assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(frame)
      assert [captured] = FakeUpstream.requests(upstream)
      assert Enum.filter(@nullable[@responses], &(Map.has_key?(captured.json, &1) and is_nil(captured.json[&1]))) == []
    after
      Mint.HTTP.close(conn)
    end
  end

  defp post_payload(setup, route, fields), do: build_conn() |> auth(setup) |> post(route, payload(route, setup.model.exposed_model_id, fields))

  defp payload(@chat, model, fields), do: Map.merge(%{"model" => model, "messages" => [%{"role" => "user", "content" => "synthetic"}]}, fields)
  defp payload(@responses, model, fields), do: Map.merge(%{"model" => model, "input" => "synthetic"}, fields)

  defp completed, do: %{"type" => "response.completed", "response" => %{"id" => "resp_nullable_fields", "object" => "response", "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 1, "output_tokens" => 1, "total_tokens" => 2}}}
end
