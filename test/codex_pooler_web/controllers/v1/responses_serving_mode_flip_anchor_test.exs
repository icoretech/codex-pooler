defmodule CodexPoolerWeb.V1.ResponsesServingModeFlipAnchorTest do
  # `/v1/responses` admits `previous_response_id` only on a tool-output
  # continuation, and the provider resolves it only on the upstream websocket
  # connection that produced the response: an anchored `/v1` turn reaches a
  # context only bridged onto its session's connection or on the public
  # websocket (findings#232 rows 232-275 and 232-277; an anchored HTTP turn is
  # answered before dispatch). Neither is refused for the dialect of the
  # context. Lite sends its tool manifest and instructions message only on a
  # request that opens a context (row 232-184), so after the Pool flips the
  # model from Full to Lite the first anchored continuation would reach the
  # provider with no tools and no base instructions, and an SDK does not retry
  # `previous_response_not_found`. The dialect recorded on the anchor's alias
  # makes that continuation carry the prefix (row 232-270).
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query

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
      start_upstream: 1
    ]

  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport,
    only: [model_serving_scope: 0, set_model_serving_mode!: 3, set_model_serving_mode!: 4]

  alias CodexPooler.Accounting.Request
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Repo

  @tools [%{"type" => "function", "name" => "sample_lookup", "parameters" => %{"type" => "object", "properties" => %{}, "required" => []}}]
  @instructions "synthetic base instructions"
  @guidance %{"role" => "developer", "content" => "new guidance"}
  @frame_timeout 5_000

  for transport <- [:http_sse, :websocket] do
    @tag :anchored_guidance
    test "Lite #{transport} keeps new developer guidance after an anchored tool result without repeating the prefix", %{conn: conn} do
      upstream =
        start_upstream(
          # provenance: synthetic_adversarial
          FakeUpstream.strict_sequence([
            websocket_turn(tool_call_frames("resp_guidance_open", "call_guidance"), forbidden: ["previous_response_id"]),
            websocket_turn(completed_frames("resp_guidance_done"), equals: %{"previous_response_id" => "resp_guidance_open"})
          ])
        )

      setup = gateway_setup(upstream, exposed_model_id: "gpt-6.3-astra", upstream_model_id: "gpt-6.3-astra")
      set_model_serving_mode!(model_serving_scope(), setup, "lite")
      result = tool_output("call_guidance")
      delta = %{"previous_response_id" => "resp_guidance_open", "input" => [result, @guidance]}
      send_guidance_turns!(unquote(transport), conn, setup, delta)

      assert [first, second] = FakeUpstream.requests(upstream)
      assert first.websocket_connection_id == second.websocket_connection_id
      assert [%{"type" => "additional_tools"}, %{"role" => "developer", "content" => [%{"text" => @instructions}]}, %{"role" => "user"}] = first.json["input"]
      assert [^result, %{"type" => "message", "role" => "developer", "content" => [%{"text" => "new guidance"}]}] = second.json["input"]
      refute Map.has_key?(second.json, "instructions")
      refute Map.has_key?(second.json, "tools")
      assert_request_modes!(setup, ["lite", "lite"])
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  defp send_guidance_turns!(:http_sse, conn, setup, delta) do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, true)
    session = "guidance-#{System.unique_integer([:positive])}"
    assert post_v1_stream(conn, setup, session, %{"input" => "anchor"}).resp_body =~ "resp_guidance_open"
    assert post_v1_stream(conn, setup, session, delta).resp_body =~ "resp_guidance_done"
  end

  defp send_guidance_turns!(:websocket, _conn, setup, delta) do
    assert :ok = CodexPooler.Events.subscribe_pool(setup.pool)
    {conn, websocket, ref} = public_v1_websocket_connect!(start_public_endpoint!(), setup, "guidance-#{System.unique_integer([:positive])}")

    try do
      Enum.reduce([{%{"input" => "anchor"}, "resp_guidance_open"}, {delta, "resp_guidance_done"}], {conn, websocket}, fn {attrs, id}, {conn, websocket} ->
        {conn, websocket} = send_response_create!(conn, websocket, ref, setup, attrs)
        {conn, websocket, frame} = public_websocket_receive_text!(conn, websocket, ref)
        assert %{"type" => "response.completed", "response" => %{"id" => ^id}} = CodexPooler.JSON.decode!(frame)
        assert_receive {CodexPooler.Events, %{reason: "request_finalized", payload: %{"status" => "succeeded"}}}, @frame_timeout
        {conn, websocket}
      end)
    after
      Mint.HTTP.close(conn)
    end
  end

  @tag :serving_mode_flip_anchor
  test "a bridged HTTP SSE continuation anchored on a response served under Full carries the Lite prefix after a flip", %{conn: conn} do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, true)

    upstream =
      start_upstream(
        # Both bridged turns ride upstream websocket connection 1.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          websocket_turn(tool_call_frames("resp_v1_bridge_flip_open", "call_v1_bridge"), forbidden: ["previous_response_id"]),
          websocket_turn(completed_frames("resp_v1_bridge_flip_call"), equals: %{"previous_response_id" => "resp_v1_bridge_flip_open"})
        ])
      )

    setup = gateway_setup(upstream)
    scope = model_serving_scope()
    revision = set_model_serving_mode!(scope, setup, "full")
    session = "v1-bridge-flip-#{System.unique_integer([:positive])}"

    first = post_v1_stream(conn, setup, session, %{"input" => "anchor"})
    assert first.status == 200
    assert first.resp_body =~ "resp_v1_bridge_flip_open"

    _revision = set_model_serving_mode!(scope, setup, "lite", revision)

    second = post_v1_stream(conn, setup, session, %{"previous_response_id" => "resp_v1_bridge_flip_open", "input" => [tool_output("call_v1_bridge"), @guidance]})
    assert second.status == 200
    assert second.resp_body =~ "resp_v1_bridge_flip_call"

    assert [open_request, continuation_request] = FakeUpstream.requests(upstream)
    assert open_request.websocket_connection_id == continuation_request.websocket_connection_id
    assert_lite_prefix!(continuation_request.json, "call_v1_bridge")
    assert_request_modes!(setup, ["full", "lite"])
    assert Enum.all?(Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id)), &(&1.transport == "http_sse"))
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :serving_mode_flip_anchor
  test "a public websocket continuation anchored on a response served under Full carries the Lite prefix after a flip" do
    upstream =
      start_upstream(
        # Both turns ride upstream websocket connection 1.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          websocket_turn(tool_call_frames("resp_v1_ws_flip_open", "call_v1_ws"), forbidden: ["previous_response_id"]),
          websocket_turn(completed_frames("resp_v1_ws_flip_call"), equals: %{"previous_response_id" => "resp_v1_ws_flip_open"})
        ])
      )

    setup = gateway_setup(upstream)
    scope = model_serving_scope()
    revision = set_model_serving_mode!(scope, setup, "full")
    assert :ok = CodexPooler.Events.subscribe_pool(setup.pool)
    port = start_public_endpoint!()
    {conn, websocket, ref} = public_v1_websocket_connect!(port, setup, "v1-ws-flip-#{System.unique_integer([:positive])}")

    try do
      {conn, websocket} = send_response_create!(conn, websocket, ref, setup, %{"input" => "anchor"})
      {conn, websocket, first_frame} = public_websocket_receive_text!(conn, websocket, ref)
      assert %{"type" => "response.completed", "response" => %{"id" => "resp_v1_ws_flip_open"}} = CodexPooler.JSON.decode!(first_frame)
      assert_receive {CodexPooler.Events, %{reason: "request_finalized", payload: %{"status" => "succeeded"}}}, @frame_timeout

      _revision = set_model_serving_mode!(scope, setup, "lite", revision)

      {conn, websocket} =
        send_response_create!(conn, websocket, ref, setup, %{"previous_response_id" => "resp_v1_ws_flip_open", "input" => [tool_output("call_v1_ws"), @guidance]})

      {conn, _websocket, second_frame} = public_websocket_receive_text!(conn, websocket, ref)
      assert %{"type" => "response.completed", "response" => %{"id" => "resp_v1_ws_flip_call"}} = CodexPooler.JSON.decode!(second_frame)
      assert_receive {CodexPooler.Events, %{reason: "request_finalized", payload: %{"status" => "succeeded"}}}, @frame_timeout

      assert [open_request, continuation_request] = FakeUpstream.requests(upstream)
      assert open_request.websocket_connection_id == continuation_request.websocket_connection_id
      assert_lite_prefix!(continuation_request.json, "call_v1_ws")
      assert_request_modes!(setup, ["full", "lite"])
      assert :ok = FakeUpstream.verify!(upstream)
      conn
    after
      Mint.HTTP.close(conn)
    end
  end

  defp assert_lite_prefix!(upstream_json, call_id) do
    assert upstream_json["previous_response_id"]

    assert [
             %{"type" => "additional_tools", "role" => "developer", "tools" => [%{"name" => "sample_lookup"}]},
             %{"type" => "message", "role" => "developer", "content" => [%{"text" => @instructions}]},
             %{"type" => "function_call_output", "call_id" => ^call_id},
             %{"type" => "message", "role" => "developer", "content" => [%{"text" => "new guidance"}]}
           ] = upstream_json["input"]

    refute Map.has_key?(upstream_json, "tools")
    refute Map.has_key?(upstream_json, "instructions")
  end

  defp assert_request_modes!(setup, modes) do
    requests = Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id, order_by: [asc: request.admitted_at]))
    assert Enum.map(requests, & &1.status) == Enum.map(modes, fn _mode -> "succeeded" end)
    assert Enum.map(requests, & &1.request_metadata["routing"]["model_serving_mode"]) == modes
  end

  defp tool_output(call_id), do: %{"type" => "function_call_output", "call_id" => call_id, "output" => "sample output"}

  defp turn_body(setup, attrs), do: Map.merge(%{"model" => setup.model.exposed_model_id, "instructions" => @instructions, "tools" => @tools}, attrs)

  defp post_v1_stream(conn, setup, session, attrs) do
    conn
    |> recycle()
    |> auth(setup)
    |> put_req_header("x-session-id", session)
    |> post("/v1/responses", turn_body(setup, Map.put(attrs, "stream", true)))
  end

  defp send_response_create!(conn, websocket, ref, setup, attrs) do
    payload = turn_body(setup, Map.merge(%{"type" => "response.create", "stream" => false, "generate" => true}, attrs))
    public_websocket_send_text!(conn, websocket, ref, CodexPooler.JSON.encode!(payload))
  end

  defp public_v1_websocket_connect!(port, setup, turn_state) do
    {:ok, conn} = Mint.HTTP.connect(:http, "127.0.0.1", port, protocols: [:http1])
    headers = [{"authorization", setup.authorization}, {"x-codex-turn-state", turn_state}, {"openai-beta", "responses_websockets=2026-02-06"}]
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, "/v1/responses", headers)
    {:ok, conn, status, response_headers} = await_public_websocket_upgrade(conn, ref)
    {conn, websocket} = mint_websocket_new!(conn, ref, status, response_headers)
    {conn, websocket, ref}
  end

  defp websocket_turn(respond, json_expectations) do
    FakeUpstream.expect_request(
      method: "WEBSOCKET",
      path: "/backend-api/codex/responses",
      websocket_connection_ordinal: 1,
      json: expectations(json_expectations),
      respond: respond
    )
  end

  defp expectations(json_expectations), do: Keyword.put_new(json_expectations, :valid, true)

  defp completed_event(response_id) do
    %{
      "type" => "response.completed",
      "response" => %{
        "id" => response_id,
        "status" => "completed",
        "output" => [],
        "usage" => %{"input_tokens" => 4, "output_tokens" => 2, "total_tokens" => 6}
      }
    }
  end

  defp completed_frames(response_id), do: FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(completed_event(response_id))])

  defp tool_call_frames(response_id, call_id) do
    call = %{"type" => "function_call", "name" => "sample_lookup", "call_id" => call_id, "id" => "fc_guidance", "arguments" => "{}", "status" => "completed"}
    opening = put_in(completed_event(response_id), ["response", "output"], [call])
    FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(opening)])
  end
end
