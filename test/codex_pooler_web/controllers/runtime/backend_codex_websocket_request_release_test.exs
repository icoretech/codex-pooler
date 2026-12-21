defmodule CodexPoolerWeb.Runtime.BackendCodexWebsocketRequestReleaseTest do
  # A native websocket connection and its provider session outlive every turn
  # they carry, and both only relay small frames or idle once a request is on
  # its way. Neither had a reason to collect, so the request frame, the
  # decodings made of it and the encoded provider body stayed referenced as
  # dead data: a synthetic 44 MiB turn left 130 to 175 MiB in the connection
  # process and about 87 MiB in the provider session for as long as the
  # connection stayed open.
  #
  # Now the connection process collects once the frame callback has returned,
  # and the provider session hibernates after it answered a large request.
  # The test never collects on their behalf: it only reads what each process
  # still references. Websocket, one node, Full catalog default, owner
  # forwarding off (the socket then owns its provider session).
  #
  # Without the hibernation the provider session keeps about twice the frame
  # after the turn under any VM flags. Without the connection's collection it
  # keeps about twice the frame while the turn streams under `+hmbs 1000000`,
  # the flag every `make test-fast` partition and hosted CI job runs with; a
  # bare `mix test` VM happens to collect it on its own at this frame size.
  use CodexPoolerWeb.ConnCase, async: false

  @moduletag capture_log: true

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport, only: [await_socket_connection_state!: 2]

  alias CodexPooler.FakeUpstream
  alias CodexPoolerWeb.Runtime.WebsocketCleanupFence

  # Detection budget for a frame, a barrier or a state the test only observes.
  @detection_timeout_ms 15_000

  @session_id "019a0000-0000-7000-8000-00000000e001"
  @thread_id "019a0000-0000-7000-8000-00000000e002"
  @installation_id "00000000-0000-4000-8000-00000000e003"
  @turn_id "019a0000-0000-7000-8000-00000000e005"
  @window_id "#{@thread_id}:0"
  @response_id "resp_request_release_00001"

  test "the connection and the provider session drop a large request while its turn streams and after it" do
    check_released(tool_history(150))
  end

  # The connection records the turn's progress for the next frame, and with a
  # compacted history that record holds the compaction item itself. Its strings
  # were slices of the frame, so a record of a few hundred bytes kept the whole
  # request allocated on an idle connection until a later response replaced it.
  test "the turn progress a connection records from a compacted history does not keep the request" do
    compaction = %{"type" => "compaction", "id" => "cmp_synthetic", "encrypted_content" => String.duplicate("synthetic-encrypted-content", 40)}
    check_released(tool_history(150) ++ [compaction, user_message("synthetic prompt after the compaction")])
  end

  defp check_released(history) do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, false)
    gate = make_ref()

    upstream =
      start_upstream(
        # provenance: synthetic tool-output history; reply frames synthetic
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}],
            respond: FakeUpstream.barrier_websocket_frames(completed_frames(), notify: self(), release_ref: gate)
          )
        ])
      )

    setup = gateway_setup(upstream)
    {_server, port} = start_public_endpoint_with_server!()
    sockets = WebsocketCleanupFence.listener_sockets()

    {conn, websocket, ref, _headers} =
      public_websocket_connect_with_request_headers!(port, setup, "request-release", "/backend-api/codex/responses", [{"session-id", @session_id}, {"thread-id", @thread_id}, {"x-client-request-id", @thread_id}])

    socket = WebsocketCleanupFence.await_new_listener_socket!(sockets)
    %{upstream_websocket_session: provider_session} = await_socket_connection_state!(socket, &is_pid(Map.get(&1, :upstream_websocket_session)))
    frame = frame(setup, history)
    frame_bytes = byte_size(frame)
    # Large enough for both releases, below the fake provider's inbound frame limit.
    assert frame_bytes in 4_000_000..8_000_000

    try do
      {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, frame)
      assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^gate}, @detection_timeout_ms

      # The turn streams: its response task and the provider session carry the
      # request, the connection process only relays.
      assert_binaries_below!(socket, frame_bytes, "connection process while the turn streams")

      assert :ok = FakeUpstream.release_remaining_frames(upstream, gate)
      {conn, websocket, created} = public_websocket_receive_text!(conn, websocket, ref)
      {_conn, _websocket, completed} = public_websocket_receive_text!(conn, websocket, ref)
      assert %{"type" => "response.created"} = CodexPooler.JSON.decode!(created)
      assert %{"type" => "response.completed", "response" => %{"id" => @response_id}} = CodexPooler.JSON.decode!(completed)
      %{last_completed_native_response: %{progress: {_pivot, _user_messages}}} = await_socket_connection_state!(socket, &(MapSet.size(&1.tasks) == 0))

      # Both stay open for the next turn and hold nothing of this one.
      assert_binaries_below!(provider_session, frame_bytes, "provider session after the turn")
      assert_binaries_below!(socket, frame_bytes, "connection process after the turn")
      assert Process.alive?(socket)
      assert Process.alive?(provider_session)
    after
      Mint.HTTP.close(conn)
    end

    :ok = WebsocketCleanupFence.await_listener_socket_cleanup!(socket)
  end

  # Bounded wait for the process's own release; the test never collects for it.
  defp assert_binaries_below!(pid, limit, subject) do
    deadline = System.monotonic_time(:millisecond) + 5_000
    await_binaries_below!(pid, limit, subject, deadline)
  end

  defp await_binaries_below!(pid, limit, subject, deadline) do
    held = referenced_binary_bytes(pid)

    cond do
      held < limit ->
        :ok

      System.monotonic_time(:millisecond) < deadline ->
        receive do
        after
          10 -> await_binaries_below!(pid, limit, subject, deadline)
        end

      true ->
        flunk("#{subject} still references #{held} bytes of binaries, at least the #{limit}-byte request")
    end
  end

  defp referenced_binary_bytes(pid) do
    {:binary, binaries} = Process.info(pid, :binary)
    binaries |> Enum.uniq_by(&elem(&1, 0)) |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  end

  defp user_message(text), do: %{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => text}]}

  defp frame(setup, history) do
    CodexPooler.JSON.encode!(%{
      "type" => "response.create",
      "model" => setup.model.exposed_model_id,
      "instructions" => "synthetic instructions",
      "input" => [user_message("synthetic prompt") | history],
      "tools" => [%{"type" => "function", "name" => "synthetic_tool", "parameters" => %{"type" => "object"}}],
      "tool_choice" => "auto",
      "parallel_tool_calls" => true,
      "reasoning" => %{"effort" => "low"},
      "store" => false,
      "stream" => true,
      "include" => ["reasoning.encrypted_content"],
      "prompt_cache_key" => @thread_id,
      "client_metadata" => %{
        "session_id" => @session_id,
        "thread_id" => @thread_id,
        "turn_id" => @turn_id,
        "root_turn_id" => @turn_id,
        "x-codex-installation-id" => @installation_id,
        "x-codex-window-id" => @window_id,
        "x-codex-turn-metadata" =>
          CodexPooler.JSON.encode!(%{
            "agent_name" => "/root",
            "installation_id" => @installation_id,
            "model" => "gpt-test-model",
            "request_kind" => "turn",
            "root_turn_id" => @turn_id,
            "session_id" => @session_id,
            "thread_id" => @thread_id,
            "thread_source" => "user",
            "turn_id" => @turn_id,
            "turn_started_at_unix_ms" => 1_790_000_000_000,
            "window_id" => @window_id,
            "window_number" => 0
          })
      }
    })
  end

  # About 28 KB per tool output once encoded: the newlines escape to two bytes.
  defp tool_history(count) do
    Enum.flat_map(1..count, fn n ->
      [
        %{"type" => "function_call", "id" => "fc_synthetic_#{n}", "call_id" => "synthetic-call-#{n}", "name" => "synthetic_tool", "arguments" => "{}"},
        %{"type" => "function_call_output", "call_id" => "synthetic-call-#{n}", "output" => String.duplicate("synthetic output line #{rem(n, 10)} of a tool run\n", 690)}
      ]
    end)
  end

  defp completed_frames do
    [
      CodexPooler.JSON.encode!(%{"type" => "response.created", "response" => %{"id" => @response_id, "status" => "in_progress"}}),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => @response_id, "status" => "completed", "output" => [], "usage" => %{"input_tokens" => 20, "output_tokens" => 5, "total_tokens" => 25}}
      })
    ]
  end
end
