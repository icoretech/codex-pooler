defmodule CodexPoolerWeb.Runtime.HalfOpenProbeClientErrorTest do
  # A half-open circuit admits a bounded number of probes and blocks every
  # other turn on that assignment until each probe resolves (or its lease runs
  # out after `circuit_open_seconds`). A client error proves the upstream
  # answered: the native websocket resolves such a probe neutrally, and the
  # HTTP non-429 4xx path must do the same instead of leaving the probe counted
  # in flight, which kept the only assignment unroutable for the rest of the
  # lease (findings#254 row 254-32).
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport,
    only: [
      auth: 2,
      gateway_setup: 1,
      gateway_setup: 2,
      native_text_input: 1,
      public_websocket_connect!: 3,
      public_websocket_connect_with_request_headers!: 5,
      public_websocket_receive_text!: 3,
      public_websocket_send_text!: 4,
      start_public_endpoint!: 0,
      start_upstream: 1
    ]

  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport,
    only: [assert_single_native_turn_terminal!: 2, collect_native_turn_frames!: 1, strict_native_request: 2]

  alias CodexPooler.Access
  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.{Attempt, Request, RequestReplayEntitlement}
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Persistence.{BridgeDemotion, RoutingCircuitState}
  alias CodexPooler.Repo
  alias CodexPoolerWeb.CodexResponsesSocket
  alias CodexPoolerWeb.Runtime.WebsocketCleanupFence

  @param "input[0].content"
  @detection_timeout_ms 15_000

  test "HTTP JSON: a validation 400 answering the probe releases it and the next turn is admitted", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: {:json_error, 400, %{"error" => provider_error("invalid_value")}}),
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: FakeUpstream.json_response(completed_json()))
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_http")

    probe = conn |> auth(setup) |> post("/backend-api/codex/responses", request_body(setup))
    assert json_response(probe, 400)["error"]["code"] == "invalid_value"

    # Sent right away, well inside the probe lease: a probe still counted in
    # flight would make this turn meet no routable candidate.
    next = build_conn() |> auth(setup) |> post("/backend-api/codex/responses", request_body(setup))
    assert {next.status, json_response(next, next.status)["id"]} == {200, "resp_half_open_after_client_error"}

    assert :ok = FakeUpstream.verify!(upstream)
    assert %{status: "closed"} = Repo.get!(RoutingCircuitState, circuit.id)
    assert Repo.aggregate(BridgeDemotion, :count) == 0
  end

  test "HTTP SSE: a validation 400 answering the probe releases it", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: {:json_error, 400, %{"error" => provider_error("string_above_max_length")}})
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_stream")

    probe = conn |> auth(setup) |> post("/backend-api/codex/responses", Map.put(request_body(setup), "stream", true))
    assert json_response(probe, 400)["error"]["code"] == "string_above_max_length"

    assert :ok = FakeUpstream.verify!(upstream)
    assert [request] = Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id))
    assert request.status == "failed"
    assert %{status: "half_open", failure_count: 1, metadata: %{"probe_in_flight_count" => 0}} = Repo.get!(RoutingCircuitState, circuit.id)
    assert Repo.aggregate(BridgeDemotion, :count) == 0
  end

  test "HTTP JSON: a 403 answering the probe releases it without a circuit failure", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: {:json_error, 403, %{"error" => %{"type" => "invalid_request_error", "code" => "synthetic_forbidden", "message" => "m"}}})
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_http")

    probe = conn |> auth(setup) |> post("/backend-api/codex/responses", request_body(setup))
    # The native answer is the Pooler-authored 400 naming the 403 (findings#254
    # row 254-80); route health still reads the provider's 403.
    assert probe.status == 400
    assert json_response(probe, 400)["error"]["message"] == "upstream rejected the request (synthetic_forbidden); upstream status 403"

    assert :ok = FakeUpstream.verify!(upstream)
    assert %{status: "half_open", failure_count: 1, metadata: %{"probe_in_flight_count" => 0}} = Repo.get!(RoutingCircuitState, circuit.id)
  end

  # Control: the websocket already resolved the probe this way (254-20 made the
  # validation codes health-neutral), so this arm is green before and after.
  test "native websocket: a validation 400 answering the probe releases it" do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_request(1, FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(%{"type" => "error", "status" => 400, "error" => provider_error("invalid_value")})]))
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_websocket")
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)

    {:ok, state} =
      CodexResponsesSocket.init(%{
        auth: auth,
        opts: %{request_id: "ws-half-open-probe-client-error", accepted_turn_state: Ecto.UUID.generate(), client_ip: "127.0.0.1"}
      })

    try do
      payload = CodexPooler.JSON.encode!(Map.merge(request_body(setup), %{"type" => "response.create", "stream" => true, "generate" => true}))

      assert {:ok, turn_state} = CodexResponsesSocket.handle_in({payload, [opcode: :text]}, state)
      {turn_state, frames} = collect_native_turn_frames!(turn_state)
      assert_single_native_turn_terminal!(frames, "error")

      assert :ok = FakeUpstream.verify!(upstream)
      assert %{status: "half_open", failure_count: 1, metadata: %{"probe_in_flight_count" => 0}} = Repo.get!(RoutingCircuitState, circuit.id)
      assert :ok = CodexResponsesSocket.terminate(:closed, turn_state)
    after
      CodexResponsesSocket.terminate(:closed, state)
    end
  end

  test "HTTP SSE: a client leaving the probe mid-stream releases it and the next turn is admitted", %{conn: conn} do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: FakeUpstream.delayed_sse_stream(List.duplicate(visible_delta(), 200), interval_ms: 20)),
          FakeUpstream.expect_request(method: "POST", path: "/backend-api/codex/responses", respond: FakeUpstream.sse_stream([completed_event()]))
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_stream")
    body = Map.put(request_body(setup), "stream", true)

    settled = notify_on_interrupted_stream!()
    leave_after_first_delta!(setup, body)
    # Waiting for the settlement's own event leaves the shared sandbox connection to it.
    assert_receive ^settled, @detection_timeout_ms
    assert %{status: "failed", last_error_code: "client_disconnected"} = await_settled_request!(setup)

    # Settlement and probe release share one transaction.
    assert_probe_released!(circuit)

    next = conn |> auth(setup) |> post("/backend-api/codex/responses", body)
    assert next.status == 200
    assert next.resp_body =~ "response.completed"
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "HTTP JSON: a 200 with an unreadable body answering the probe releases it", %{conn: conn} do
    upstream = start_upstream({:raw_body, 200, "<html>synthetic edge page</html>", [{"content-type", "application/json"}]})
    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_http")

    probe = conn |> auth(setup) |> post("/backend-api/codex/responses", request_body(setup))
    assert json_response(probe, 502)["error"]["code"] == "invalid_upstream_response"
    assert_probe_released!(circuit)
  end

  test "images: a misalignment refusal answering the probe releases it", %{conn: conn} do
    upstream = start_upstream(FakeUpstream.json_response(%{"error" => %{"code" => "misalignment_policy_violation", "message" => "m"}}, 400))
    setup = upstream |> gateway_setup() |> use_image_model!("gpt-image-2")
    circuit = half_open_circuit!(setup, "proxy_http")

    probe = conn |> auth(setup) |> post("/v1/images/generations", %{"model" => "gpt-image-2", "prompt" => "synthetic"})
    assert probe.status == 400
    assert FakeUpstream.count(upstream) == 1
    assert_probe_released!(circuit)
  end

  for {position, preceding} <- [{"first event", []}, {"later terminal", [:created, :delta]}] do
    test "compact SSE: a model miss as the #{position} releases the probe without a route failure", %{conn: conn} do
      preceding = Enum.map(unquote(preceding), &compact_event/1)
      upstream = start_upstream(FakeUpstream.sse_stream(preceding ++ [model_miss_event()]))
      setup = gateway_setup(upstream, compact?: true)
      circuit = half_open_circuit!(setup, "proxy_compact")

      conn |> auth(setup) |> post("/backend-api/codex/responses/compact", Map.put(request_body(setup), "stream", true))

      assert %{status: "failed"} = await_settled_request!(setup)
      assert FakeUpstream.count(upstream) == 1
      assert_probe_released!(circuit)
    end
  end

  for {topology, forwarding?} <- [{"direct", false}, {"owner-forwarded", true}] do
    test "native websocket, #{topology}: a client leaving the probe mid-turn releases it" do
      CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
      Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, unquote(forwarding?))
      hold = make_ref()
      frames = for {_type, event} <- [visible_delta(), completed_event()], do: CodexPooler.JSON.encode!(event)
      upstream = start_upstream(FakeUpstream.barrier_websocket_frames(frames, notify: self(), release_ref: hold))
      setup = gateway_setup(upstream)
      circuit = half_open_circuit!(setup, "proxy_websocket")

      thread = Ecto.UUID.generate()
      headers = [{"session-id", thread}, {"thread-id", thread}, {"x-client-request-id", thread}, {"x-codex-window-id", "#{thread}:0"}, {"openai-beta", "responses_websockets=2026-02-06"}]
      port = start_public_endpoint!()
      before = WebsocketCleanupFence.listener_sockets()
      {client, websocket, ref, _headers} = public_websocket_connect_with_request_headers!(port, setup, thread, "/backend-api/codex/responses", headers)
      socket = WebsocketCleanupFence.await_new_listener_socket!(before)
      payload = CodexPooler.JSON.encode!(Map.merge(request_body(setup), %{"type" => "response.create", "stream" => true}))
      {client, websocket} = public_websocket_send_text!(client, websocket, ref, payload)
      assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^hold}, @detection_timeout_ms
      :ok = FakeUpstream.release_frame(upstream, hold)
      {client, _websocket, _frame} = public_websocket_receive_text!(client, websocket, ref)
      assert %{metadata: %{"probe_in_flight_count" => 1}, probe_admission_ids: [admission_id]} = Repo.get!(RoutingCircuitState, circuit.id)
      for surface <- [:admin, :default], do: refute(inspect(Accounting.list_request_logs(setup.pool, surface: surface), limit: :infinity, printable_limit: :infinity) =~ admission_id)

      {:ok, _closed} = Mint.HTTP.close(client)
      :ok = WebsocketCleanupFence.await_listener_socket_cleanup!(socket)
      assert %{status: "failed", last_error_code: "client_disconnected"} = await_settled_request!(setup)
      assert_probe_released!(circuit)
    end
  end

  # Leaving before any visible output arms a replay instead of interrupting the
  # turn, so the attempt is closed by the arm and not by a settlement.
  test "native websocket, owner-forwarded: a client leaving the probe before visible output releases it and the next turn is admitted" do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, true)
    hold = make_ref()
    {_type, created} = compact_event(:created)
    {_type, completed} = completed_event()

    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_native_request(1, FakeUpstream.barrier_websocket_frames([CodexPooler.JSON.encode!(created)], notify: self(), release_ref: hold)),
          strict_native_request(2, FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(completed)]))
        ])
      )

    setup = gateway_setup(upstream)
    circuit = half_open_circuit!(setup, "proxy_websocket")
    thread = Ecto.UUID.generate()
    port = start_public_endpoint!()

    {client, websocket, ref} = public_websocket_connect!(port, setup, thread)
    {client, websocket} = public_websocket_send_text!(client, websocket, ref, native_turn(setup, thread, "cut-turn"))
    assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^hold}, @detection_timeout_ms
    :ok = FakeUpstream.release_frame(upstream, hold)
    {client, _websocket, _created} = public_websocket_receive_text!(client, websocket, ref)
    assert %{metadata: %{"probe_in_flight_count" => 1}} = Repo.get!(RoutingCircuitState, circuit.id)

    armed = notify_on_replay_armed!()
    {:ok, _closed} = Mint.HTTP.close(client)
    # The arm transaction holds the shared sandbox connection until it commits,
    # so the reads below wait for it.
    assert_receive ^armed, @detection_timeout_ms
    assert [%{status: "armed"}] = Repo.all(RequestReplayEntitlement)
    assert_probe_released!(circuit)
    assert [%Attempt{status: "retryable_failed", response_metadata: %{"native_replay_preparation" => %{}}}] = Repo.all(Attempt)

    {client, websocket, ref} = public_websocket_connect!(port, setup, thread)
    {client, websocket} = public_websocket_send_text!(client, websocket, ref, native_turn(setup, thread, "next-turn"))
    assert receive_terminal_type!(client, websocket, ref) == "response.completed"
    {:ok, _closed} = Mint.HTTP.close(client)
  end

  defp notify_on_replay_armed! do
    test = self()
    armed = {:replay_armed, make_ref()}
    on_exit(fn -> :telemetry.detach(armed) end)

    :ok =
      :telemetry.attach(
        armed,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config -> if metadata.source == "request_replay_entitlements" and metadata.query =~ "INSERT", do: send(test, armed) end,
        nil
      )

    armed
  end

  defp receive_terminal_type!(client, websocket, ref) do
    {client, websocket, text} = public_websocket_receive_text!(client, websocket, ref)
    type = CodexPooler.JSON.decode!(text)["type"]
    if type in ["response.completed", "response.failed", "error"], do: type, else: receive_terminal_type!(client, websocket, ref)
  end

  defp native_turn(setup, thread, turn) do
    identity = %{"session_id" => thread, "thread_id" => thread, "turn_id" => turn}
    turn_metadata = CodexPooler.JSON.encode!(Map.put(identity, "request_kind", "turn"))
    client_metadata = Map.merge(identity, %{"x-codex-window-id" => "#{thread}:0", "x-codex-turn-metadata" => turn_metadata})

    CodexPooler.JSON.encode!(Map.merge(request_body(setup), %{"type" => "response.create", "stream" => true, "store" => false, "client_metadata" => client_metadata, "input" => native_text_input("half-open #{turn}")}))
  end

  # Released means the slot and its receipt are gone while the circuit itself
  # learned nothing: neither a failure nor a success, and no demotion.
  defp assert_probe_released!(circuit) do
    assert %{status: "half_open", failure_count: 1, success_count: 0, probe_admission_ids: [], probe_generation: generation, metadata: %{"probe_in_flight_count" => 0}} = Repo.get!(RoutingCircuitState, circuit.id)
    assert is_binary(generation), "the request never claimed the probe"
    refute Repo.exists?(from(attempt in Attempt, where: fragment("jsonb_exists(?, 'routing_circuit_probe')", attempt.response_metadata))), "a settled attempt kept the consumed receipt"
    assert Repo.aggregate(BridgeDemotion, :count) == 0
  end

  defp notify_on_interrupted_stream! do
    test = self()
    settled = {:interrupted_stream_settled, make_ref()}
    on_exit(fn -> :telemetry.detach(settled) end)

    :ok =
      :telemetry.attach(
        settled,
        [:codex_pooler, :gateway, :stream, :outcome],
        fn _event, _measurements, metadata, _config -> if metadata.outcome == "interrupted" and metadata.downstream_transport == "http_sse", do: send(test, settled) end,
        nil
      )

    settled
  end

  defp leave_after_first_delta!(setup, body) do
    json = CodexPooler.JSON.encode!(body)
    {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, start_public_endpoint!(), [:binary, active: false])

    head = "POST /backend-api/codex/responses HTTP/1.1\r\nhost: localhost\r\nauthorization: #{setup.authorization}\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(json)}\r\n\r\n"
    :ok = :gen_tcp.send(socket, [head, json])
    receive_first_delta!(socket, "")
    :ok = :gen_tcp.close(socket)
  end

  defp receive_first_delta!(socket, seen) do
    {:ok, data} = :gen_tcp.recv(socket, 0, @detection_timeout_ms)
    seen = seen <> data
    if seen =~ "response.output_text.delta", do: :ok, else: receive_first_delta!(socket, seen)
  end

  defp await_settled_request!(setup, deadline \\ System.monotonic_time(:millisecond) + @detection_timeout_ms) do
    case Repo.all(from(request in Request, where: request.pool_id == ^setup.pool.id)) do
      [%Request{completed_at: %DateTime{}} = request] ->
        request

      requests ->
        assert System.monotonic_time(:millisecond) < deadline, "request never settled: #{inspect(Enum.map(requests, & &1.status))}"
        Process.sleep(10)
        await_settled_request!(setup, deadline)
    end
  end

  defp use_image_model!(setup, model_id) do
    metadata =
      setup.model.metadata
      |> Map.put("source_assignment_ids", [setup.assignment.id])
      |> put_in(["source_assignment_models", setup.assignment.id, "slug"], model_id)
      |> put_in(["source_assignment_models", setup.assignment.id, "input_modalities"], ["text", "image"])

    model = setup.model |> Ecto.Changeset.change(exposed_model_id: model_id, upstream_model_id: "provider-host-responses-model", supports_responses: true, supports_streaming: true, metadata: metadata) |> Repo.update!()
    setup.api_key |> Ecto.Changeset.change(allowed_model_identifiers: [model_id]) |> Repo.update!()
    %{setup | model: model}
  end

  defp visible_delta, do: {"response.output_text.delta", %{"type" => "response.output_text.delta", "delta" => String.duplicate("visible ", 64)}}

  defp completed_event, do: {"response.completed", %{"type" => "response.completed", "response" => Map.merge(completed_json(), %{"status" => "completed", "output" => []})}}

  defp compact_event(:created), do: {"response.created", %{"type" => "response.created", "response" => %{"id" => "resp_compact_miss", "status" => "in_progress"}}}
  defp compact_event(:delta), do: visible_delta()

  defp model_miss_event do
    error = %{"code" => "model_not_found", "type" => "invalid_request_error", "param" => "model", "message" => "m"}
    {"response.failed", %{"type" => "response.failed", "response" => %{"id" => "resp_compact_miss", "status" => "failed", "error" => error}}}
  end

  defp half_open_circuit!(setup, route_class) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %RoutingCircuitState{
      pool_id: setup.pool.id,
      pool_upstream_assignment_id: setup.assignment.id,
      upstream_identity_id: setup.assignment.upstream_identity_id,
      model_identifier: setup.model.exposed_model_id,
      route_class: route_class,
      status: "half_open",
      reason_code: "test_probe",
      failure_count: 1,
      success_count: 0,
      opened_at: DateTime.add(now, -120, :second),
      half_opened_at: now,
      metadata: %{"probe_in_flight_count" => 0},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp request_body(setup), do: %{"model" => setup.model.exposed_model_id, "input" => native_text_input("half-open probe")}

  defp provider_error(code), do: %{"type" => "invalid_request_error", "code" => code, "message" => "Invalid '#{@param}'.", "param" => @param}

  defp completed_json do
    %{"id" => "resp_half_open_after_client_error", "object" => "response", "usage" => %{"input_tokens" => 4, "output_tokens" => 1, "total_tokens" => 5}}
  end
end
