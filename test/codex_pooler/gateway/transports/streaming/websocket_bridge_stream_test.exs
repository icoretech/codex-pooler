defmodule CodexPooler.Gateway.Transports.Streaming.WebsocketBridgeStreamTest do
  use ExUnit.Case, async: true

  @moduletag capture_log: true

  import ExUnit.CaptureLog

  alias CodexPooler.Gateway.Transports.Streaming.WebsocketBridgeStream
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerSession
  alias CodexPooler.Gateway.Transports.WebsocketOwnerNodeHarness

  @epoch 1
  @detection_timeout_ms 15_000

  # Scenario budget for a submit the relay releases, never a detection budget.
  # It must outlast every @detection_timeout_ms wait in the same test: a helper
  # that gave up first would hand the relay a *successful* settlement, so the
  # stream closes with :done and a merely slow run fails as a wrong outcome
  # instead of a timeout. Healthy runs never reach it — the relay kills the
  # submit task on cancellation, on settlement, and when the test process dies.
  @submit_hold_timeout_ms 60_000

  defp start_armed(submit_fun, opts \\ []) do
    correlation_id = "bridge-stream-#{System.unique_integer([:positive])}"
    opts = Keyword.put_new(opts, :preflight_timeout_ms, @detection_timeout_ms)
    stream = WebsocketBridgeStream.start(correlation_id, opts)
    :ok = WebsocketBridgeStream.arm(stream, @epoch, submit_fun)
    stream
  end

  defp owner_frame(stream, payload) do
    send(stream.relay, {:websocket_owner_frame, stream.correlation_id, @epoch, payload})
  end

  defp blocking_submit do
    fn ->
      receive do
        :unblock -> :ok
      after
        @submit_hold_timeout_ms -> {:error, :submit_never_unblocked}
      end
    end
  end

  defp registered_submit(test_pid) do
    fn ->
      send(test_pid, {:submit_task, self()})

      receive do
        {:return, value} -> value
      after
        @submit_hold_timeout_ms -> {:error, :submit_never_released}
      end
    end
  end

  defp lifecycle_frame(bytes) when bytes >= 40 do
    prefix = ~s({"type":"response.created","padding":")
    suffix = ~s("})
    prefix <> String.duplicate("x", bytes - byte_size(prefix) - byte_size(suffix)) <> suffix
  end

  defp connection_metadata do
    %{
      lifecycle_id: Ecto.UUID.generate(),
      generation: 2,
      reused: true,
      reconnected: false
    }
  end

  defp attach_overflow_handler(test_pid) do
    handler_id = "websocket-bridge-overflow-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :gateway, :websocket_bridge, :precommit_overflow],
        fn event, measurements, metadata, pid ->
          send(pid, {:overflow, event, measurements, metadata})
        end,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp attach_fallback_handler(test_pid) do
    handler_id = "websocket-bridge-fallback-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :gateway, :websocket_bridge, :fallback],
        fn event, measurements, metadata, pid ->
          send(pid, {:fallback, event, measurements, metadata})
        end,
        test_pid
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  test "nested accepted quota errors become a preflight 429 rejection" do
    error = %{"code" => "usage_limit_reached", "type" => "usage_limit_reached", "resets_in_seconds" => 60}
    body = "data: " <> CodexPooler.JSON.encode!(%{"type" => "response.failed", "response" => %{"status" => "failed", "error" => error}, "error" => %{"code" => "other"}}) <> "\n\n"
    stream = start_armed(fn -> {:error, %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached", quota_rejection_proof_version: 2}}, body: body, websocket_frame_headers: %{}}} end)
    ref = stream.ref
    assert_receive {^ref, {:preflight, decision}}, @detection_timeout_ms
    assert {:rejected, 429, response, _headers} = decision
    assert CodexPooler.JSON.decode!(response)["error"]["code"] == "usage_limit_reached"
  end

  test "an old owner's quota signal cannot authorize a preflight retry" do
    body = ~s(data: {"type":"error","error":{"code":"usage_limit_reached"}}\n\n)
    result = %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached", quota_rejection_before_output?: true}}, body: body, websocket_frame_headers: %{}}
    stream = start_armed(fn -> {:error, result} end)
    ref = stream.ref
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, _reason}}, @detection_timeout_ms
  end

  test "an abnormally exiting submit task fails closed with a scrubbed reason and no log" do
    logs =
      capture_log(fn ->
        stream = start_armed(fn -> exit(:boom) end)

        ref = stream.ref
        assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
        assert_receive {^ref, {:bridge_error, :boom}}, @detection_timeout_ms
      end)

    # Before the catch wrapper this crashed the task and logged the whole
    # "Task ... terminating ... :boom" report.
    refute logs =~ "boom"
  end

  test "an owner death during the submit call leaks neither payload nor authorization" do
    marker = "LEAK_PROBE_PAYLOAD_MARKER"
    authorization = "Bearer LEAK_PROBE_AUTH_TOKEN"
    owner = spawn(fn -> Process.sleep(:infinity) end)

    submit_fun = fn ->
      GenServer.call(
        owner,
        {:submit, %{payload: marker, headers: [{"authorization", authorization}]}},
        30_000
      )
    end

    logs =
      capture_log(fn ->
        stream = start_armed(submit_fun)
        ref = stream.ref

        Process.exit(owner, :kill)

        # :killed when the kill lands mid-call, :owner_not_running when the
        # owner is already gone as the call starts — both scrubbed atoms.
        assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
        assert_receive {^ref, {:bridge_error, reason}}, @detection_timeout_ms
        assert reason in [:killed, :owner_not_running]
      end)

    refute logs =~ marker
    refute logs =~ "LEAK_PROBE_AUTH_TOKEN"
  end

  test "a submit task killed from outside fails closed as task_down" do
    stream = start_armed(registered_submit(self()))
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    Process.exit(task_pid, :kill)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, {:task_down, :killed}}}, @detection_timeout_ms
  end

  test "an unresolved preflight timeout fails the websocket stream and kills its submit task" do
    # The settle fallback that would also kill the task outlasts the detection
    # budget, so only the preflight-timeout kill can satisfy the DOWN below.
    stream = start_armed(registered_submit(self()), preflight_timeout_ms: 25, settle_timeout_ms: @submit_hold_timeout_ms)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    task_monitor = Process.monitor(task_pid)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :bridge_preflight_timeout}}, @detection_timeout_ms
    assert_receive {:DOWN, ^task_monitor, :process, ^task_pid, :killed}, @detection_timeout_ms
  end

  test "a terminal that loses the preflight deadline race cannot reopen the failed stream" do
    stream = start_armed(registered_submit(self()), preflight_timeout_ms: 25, settle_timeout_ms: @submit_hold_timeout_ms)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    task_monitor = Process.monitor(task_pid)
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :bridge_preflight_timeout}}, @detection_timeout_ms
    assert_receive {:DOWN, ^task_monitor, :process, ^task_pid, :killed}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"response.completed","response":{"id":"late"}})})
    owner_frame(stream, :complete)

    refute_receive {^ref, {:data, _data}}, 100
    refute_receive {^ref, :done}, 100
    refute_receive {^ref, {:preflight, _decision}}, 100
  end

  test "committed cancellation kills the submit proxy without waiting for settlement" do
    # A kill that waited for settlement would arrive only after the settle
    # timeout, which outlasts the detection budget of the DOWN below.
    stream = start_armed(registered_submit(self()), settle_timeout_ms: @submit_hold_timeout_ms)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    task_monitor = Process.monitor(task_pid)

    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms

    assert :ok = WebsocketBridgeStream.cancel(stream)
    assert_receive {:DOWN, ^task_monitor, :process, ^task_pid, :killed}, @detection_timeout_ms
  end

  test "queued data and completion deliver the preflight commit and every part in order" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    # Both messages are already queued before the dispatcher looks: the data
    # event must still be delivered ahead of :done.
    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    owner_frame(stream, :complete)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data =~ "response.output_text.delta"
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "lifecycle events buffer until meaningful output commits the stream" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    owner_frame(stream, {:data, ~s({"type":"codex.rate_limits","rate_limits":{}})})
    owner_frame(stream, {:data, ~s({"type":"response.created"})})
    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    owner_frame(stream, :complete)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:data, first}}, @detection_timeout_ms
    assert first =~ "codex.rate_limits"
    assert_receive {^ref, {:data, second}}, @detection_timeout_ms
    assert second =~ "response.created"
    assert_receive {^ref, {:data, third}}, @detection_timeout_ms
    assert third =~ "response.output_text.delta"
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "lifecycle-only frames followed by completion fail closed after submission" do
    stream = start_armed(fn -> :ok end)
    ref = stream.ref

    owner_frame(stream, {:data, ~s({"type":"response.created"})})
    owner_frame(stream, {:data, ~s({"type":"response.in_progress"})})
    owner_frame(stream, {:data, ~s({"type":"response.queued"})})
    owner_frame(stream, {:data, ~s({"type":"codex.rate_limits","rate_limits":{}})})
    owner_frame(stream, :complete)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :upstream_websocket_error}}, @detection_timeout_ms

    refute_receive {^ref, {:data, _data}}, 100
    refute_receive {^ref, :done}, 100
  end

  # A pre-content owner error is reported after one short owner-terminal hop by
  # default; the short `settle_timeout_ms` here only bounds how long the relay
  # then lingers for attempt metadata after the report.
  test "internal-only frames followed by an owner error fail closed" do
    stream = start_armed(blocking_submit(), settle_timeout_ms: 50)
    ref = stream.ref

    owner_frame(stream, {:data, ~s({"type":"codex.rate_limits","rate_limits":{}})})
    owner_frame(stream, {:error, :upstream_websocket_error, %{}})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :upstream_websocket_error}}, @detection_timeout_ms

    refute_receive {^ref, {:data, _data}}, 100
  end

  test "an upstream failure terminal before visible output commits" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    owner_frame(stream, {:data, ~s({"type":"response.failed","response":{"status":"failed"}})})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data =~ "response.failed"
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "a failure-coded incomplete terminal before visible output commits" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    owner_frame(
      stream,
      {:data,
       CodexPooler.JSON.encode!(%{
         "type" => "response.incomplete",
         "response" => %{
           "status" => "incomplete",
           "incomplete_details" => %{"reason" => "context_length_exceeded"}
         }
       })}
    )

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data =~ "response.incomplete"
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "an ordinary incomplete terminal remains downstream-visible" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    owner_frame(
      stream,
      {:data,
       CodexPooler.JSON.encode!(%{
         "type" => "response.incomplete",
         "response" => %{
           "status" => "incomplete",
           "incomplete_details" => %{"reason" => "max_output_tokens"}
         }
       })}
    )

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data =~ "response.incomplete"
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  # codex.* markers moved to the buffer side with the pre-content retry work;
  # unknown response.* types, typeless maps, and malformed frames stay
  # fail-closed commits.
  test "conservative frames commit without waiting for later output" do
    frames = [
      ~s({"type":"response.future_event","detail":{}}),
      ~s({"detail":{"kind":"future"}}),
      ~s({not-json)
    ]

    Enum.each(frames, fn frame ->
      stream = start_armed(blocking_submit())
      ref = stream.ref
      owner_frame(stream, {:data, frame})

      assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
      assert_receive {^ref, {:data, data}}, @detection_timeout_ms
      assert data == WebsocketBridgeStream.sse_block(frame)
    end)
  end

  test "envelope and internal frames buffer until content commits and flushes in order" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    owner_frame(stream, {:data, ~s({"type":"codex.future_event","detail":{}})})
    owner_frame(stream, {:data, ~s({"type":"response.output_item.added","output_index":0})})
    owner_frame(stream, {:data, ~s({"type":"response.content_part.added","output_index":0})})

    refute_receive {^ref, {:preflight, _decision}}, 100

    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, first}}, @detection_timeout_ms
    assert first =~ "codex.future_event"
    assert_receive {^ref, {:data, second}}, @detection_timeout_ms
    assert second =~ "response.output_item.added"
    assert_receive {^ref, {:data, third}}, @detection_timeout_ms
    assert third =~ "response.content_part.added"
    assert_receive {^ref, {:data, fourth}}, @detection_timeout_ms
    assert fourth =~ "response.output_text.delta"
  end

  test "a pre-content peer close after submission commits a fatal stream error" do
    stream =
      start_armed(fn ->
        {:error,
         %{
           body: "",
           reason: :upstream_websocket_closed_before_terminal,
           transport_failure: %{
             "reason" => "upstream_websocket_closed_before_terminal",
             "phase" => "upstream_close",
             "upstream_committed" => true,
             "pre_visible_output" => true,
             "terminal_seen" => false,
             "text_frame_count" => 0
           }
         }}
      end)

    ref = stream.ref

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_closed_before_terminal}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}
  end

  test "a pre-content peer close reported beside owner completion stays fatal" do
    stream = start_armed(registered_submit(self()))
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"codex.rate_limits","rate_limits":{}})})
    owner_frame(stream, :complete)

    send(
      task_pid,
      {:return,
       {:error,
        %{
          body: "",
          reason: :upstream_websocket_closed_before_terminal,
          transport_failure: %{
            "reason" => "upstream_websocket_closed_before_terminal",
            "phase" => "upstream_close",
            "upstream_committed" => true,
            "pre_visible_output" => true,
            "terminal_seen" => false,
            "text_frame_count" => 1
          }
        }}}
    )

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_closed_before_terminal}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}
  end

  test "a pre-content receive timeout stays a committed fatal" do
    stream =
      start_armed(fn ->
        {:error,
         %{
           body: "",
           reason: :upstream_websocket_receive_timeout,
           transport_failure: %{
             "reason" => "upstream_websocket_receive_timeout",
             "phase" => "receive_timeout",
             "upstream_committed" => true,
             "pre_visible_output" => true,
             "terminal_seen" => false,
             "text_frame_count" => 0
           }
         }}
      end)

    ref = stream.ref

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_receive_timeout}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}
  end

  test "an owner error after buffered envelopes fails closed pre-content" do
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 50)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"response.output_item.added","output_index":0})})
    owner_frame(stream, {:error, :owner_drained, %{"code" => "owner_drained"}})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :owner_drained}}, @detection_timeout_ms
    refute_receive {^ref, {:data, _data}}, 100
    send(task_pid, {:return, {:error, :owner_drained}})
  end

  test "the pre-content deadline commits and flushes buffered envelopes in order" do
    stream = start_armed(registered_submit(self()), precontent_deadline_ms: 40)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"response.created"})})
    owner_frame(stream, {:data, ~s({"type":"response.in_progress"})})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, first}}, @detection_timeout_ms
    assert_receive {^ref, {:data, second}}, @detection_timeout_ms
    assert first =~ "response.created"
    assert second =~ "response.in_progress"

    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"late"})})
    assert_receive {^ref, {:data, third}}, @detection_timeout_ms
    assert third =~ "response.output_text.delta"

    send(task_pid, {:return, {:ok, %{}}})
    owner_frame(stream, :complete)
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "exact legacy typeless success commits and latches completion" do
    stream = start_armed(blocking_submit(), settle_timeout_ms: 1)
    ref = stream.ref
    frame = ~s({"id":"resp_legacy_success"})

    owner_frame(stream, {:data, frame})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data == WebsocketBridgeStream.sse_block(frame)
    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "a structural completed frame latches the terminal before close or task settlement" do
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 50)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    completed =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_latched", "status" => "completed"}
      })

    owner_frame(stream, {:data, completed})
    owner_frame(stream, {:error, :upstream_websocket_error, %{}})
    send(task_pid, {:return, {:error, %{reason: :upstream_websocket_error}}})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, data}}, @detection_timeout_ms
    assert data == WebsocketBridgeStream.sse_block(completed)
    assert_receive {^ref, :done}, @detection_timeout_ms
    refute_received {^ref, {:bridge_error, _reason}}
  end

  test "a completion with no data fails closed after submission" do
    stream = start_armed(fn -> :ok end)
    ref = stream.ref

    owner_frame(stream, :complete)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :upstream_websocket_error}}, @detection_timeout_ms

    refute_receive {^ref, :done}, 100
  end

  test "an owner error before data fails closed with the owner error reason" do
    attach_fallback_handler(self())
    stream = start_armed(blocking_submit(), settle_timeout_ms: 50)
    ref = stream.ref

    owner_frame(stream, {:error, :owner_busy, %{"status" => 409}})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :owner_busy}}, @detection_timeout_ms
    refute_received {:fallback, _event, _measurements, _metadata}
  end

  # Findings #119 item 1: an owner error or completion that lands pre-content
  # is terminal for the turn. The relay may wait one scheduling hop for the
  # submit result that the owner has already replied with, never the 5 s
  # settle window, so a blocked submit no longer stalls the fail-closed error.
  @owner_terminal_report_budget_ms 500

  test "a pre-content owner error is reported well under the settle window while the submit stays blocked" do
    attach_fallback_handler(self())
    stream = start_armed(registered_submit(self()))
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    started_ms = System.monotonic_time(:millisecond)
    owner_frame(stream, {:error, :owner_busy, %{"status" => 409}})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :owner_busy}}, @detection_timeout_ms
    elapsed_ms = System.monotonic_time(:millisecond) - started_ms

    assert elapsed_ms < @owner_terminal_report_budget_ms,
           "pre-content owner error reported after #{elapsed_ms} ms"

    refute_received {:fallback, _event, _measurements, _metadata}

    # The report did not discard the still-blocked submit: its late settlement
    # keeps feeding attempt metadata, and the take waits for it deterministically.
    send(
      task_pid,
      {:return,
       {:error,
        %{
          reason: :upstream_websocket_terminal_delivery_timeout,
          transport_failure: terminal_timeout_metadata()
        }}}
    )

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.transport_failure["upstream_committed"]
    assert metadata.transport_failure["reason"] == "upstream_websocket_terminal_delivery_timeout"
  end

  test "a pre-content completion is reported well under the settle window while the submit stays blocked" do
    stream = start_armed(blocking_submit())
    ref = stream.ref

    started_ms = System.monotonic_time(:millisecond)
    owner_frame(stream, {:data, ~s({"type":"response.created"})})
    owner_frame(stream, :complete)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :upstream_websocket_error}}, @detection_timeout_ms
    elapsed_ms = System.monotonic_time(:millisecond) - started_ms

    assert elapsed_ms < @owner_terminal_report_budget_ms,
           "pre-content completion reported after #{elapsed_ms} ms"

    refute_receive {^ref, {:data, _data}}, 100
    refute_received {^ref, {:preflight, {:fallback, _reason}}}
  end

  test "the fallback decision still reads a connect-phase transport failure that settles beside the owner error" do
    attach_fallback_handler(self())

    stream =
      start_armed(registered_submit(self()),
        owner_terminal_settle_timeout_ms: @detection_timeout_ms
      )

    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    # The frame is queued at the relay before the result leaves the task, so
    # the decision has to read the settlement that arrives after the frame.
    owner_frame(stream, {:error, :owner_unavailable, %{"status" => 503}})

    send(
      task_pid,
      {:return,
       {:error,
        %{
          reason: :owner_unavailable,
          transport_failure: %{
            "phase" => "connect",
            "upstream_committed" => false,
            "reason" => "owner_unavailable"
          }
        }}}
    )

    assert_receive {^ref, {:preflight, {:fallback, :owner_unavailable}}}, @detection_timeout_ms

    assert_receive {:fallback, [:codex_pooler, :gateway, :websocket_bridge, :fallback], %{count: 1}, %{reason: "owner_unavailable"}},
                   @detection_timeout_ms

    refute_received {^ref, {:bridge_error, _reason}}
  end

  test "a submit error without pre-submission proof fails closed" do
    stream = start_armed(fn -> {:error, %{reason: :owner_not_running}} end)
    ref = stream.ref

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:bridge_error, :owner_not_running}}, @detection_timeout_ms
  end

  test "a connect-phase submit failure with positive non-commit proof falls back" do
    stream =
      start_armed(fn ->
        {:error,
         %{
           reason: :owner_not_running,
           transport_failure: %{
             "phase" => "connect",
             "upstream_committed" => false,
             "reason" => "owner_not_running"
           }
         }}
      end)

    ref = stream.ref

    assert_receive {^ref, {:preflight, {:fallback, :owner_not_running}}}, @detection_timeout_ms
  end

  test "completed bridge consumes retained diagnostics once and drops unknown fields" do
    connection = connection_metadata()

    stream =
      start_armed(fn ->
        {:ok, %{upstream_websocket_connection: Map.put(connection, :ignored, "sentinel"), request_local_terminal?: true}}
      end)

    ref = stream.ref

    owner_frame(
      stream,
      {:data,
       CodexPooler.JSON.encode!(%{
         "type" => "response.completed",
         "response" => %{"id" => "resp_metadata", "status" => "completed"}
       })}
    )

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms
    assert_receive {^ref, :done}, @detection_timeout_ms

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.upstream_websocket_connection.generation == connection.generation
    assert metadata.request_local_terminal?
    refute Map.has_key?(metadata.upstream_websocket_connection, :ignored)
    refute inspect(metadata) =~ "sentinel"
    assert WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream).upstream_websocket_connection == nil
    refute WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream).request_local_terminal?
  end

  for {scenario, source, expected} <- [
        {:declared_usage, %{response_usage: %{served_model: "model-old-owner", status: "usage_unknown"}}, %{served_model: "model-old-owner"}},
        {:missing_usage, %{response_usage: %{status: "usage_unknown"}}, %{}},
        {:projected_body, %{body: "data: {\"type\":\"response.failed\",\"response\":{\"model\":\"unknown\",\"status\":\"failed\",\"created_at\":0,\"object\":\"response\",\"output\":[],\"tools\":[],\"parallel_tool_calls\":false}}\n\n"}, %{}},
        {:declared_unknown, %{body: "data: {\"type\":\"response.created\",\"response\":{\"model\":\"unknown\"}}\n\ndata: {\"type\":\"response.failed\",\"response\":{\"model\":\"unknown\",\"status\":\"failed\",\"created_at\":0,\"object\":\"response\",\"output\":[],\"tools\":[],\"parallel_tool_calls\":false}}\n\n"}, %{served_model: "unknown"}},
        {:declared_unknown_completed, %{body: "data: {\"type\":\"response.completed\",\"response\":{\"model\":\"unknown\",\"status\":\"completed\"}}\n\n"}, %{served_model: "unknown"}},
        {:unprojected_failure, %{body: "data: {\"type\":\"response.failed\",\"response\":{\"model\":\"unknown\",\"status\":\"failed\"}}\n\n"}, %{served_model: "unknown"}},
        {:declared_body, %{body: "data: {\"type\":\"response.created\",\"response\":{\"model\":\"model-old-owner\"}}\n\n"}, %{served_model: "model-old-owner"}}
      ] do
    @tag model_provenance: true
    test "legacy bridge #{scenario} retains only available source model facts" do
      stream = start_armed(fn -> {:ok, unquote(Macro.escape(source))} end)
      ref = stream.ref
      owner_frame(stream, {:data, CodexPooler.JSON.encode!(%{"type" => "response.failed", "response" => %{"status" => "failed", "model" => "unknown"}})})
      assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
      assert_receive {^ref, {:data, _data}}, @detection_timeout_ms
      assert_receive {^ref, :done}, @detection_timeout_ms
      metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
      assert metadata.model_usage == unquote(Macro.escape(expected))
      refute Map.has_key?(metadata.model_usage, :model_observation)
    end
  end

  test "committed terminal delivery timeout becomes a stream error without fallback" do
    connection = connection_metadata()

    stream =
      start_armed(fn ->
        {:error,
         %{
           reason: :upstream_websocket_terminal_delivery_timeout,
           upstream_websocket_connection: connection,
           transport_failure: %{
             "phase" => "terminal_delivery",
             "reason_class" => "owner_terminal_delivery_timeout",
             "reason" => "upstream_websocket_terminal_delivery_timeout",
             "pre_visible_output" => false,
             "upstream_committed" => true,
             "terminal_seen" => true,
             "terminal_forwarded" => false
           }
         }}
      end)

    ref = stream.ref

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_terminal_delivery_timeout}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}
  end

  test "real owner terminal delivery timeout commits before its direct error can trigger fallback" do
    controls = WebsocketOwnerNodeHarness.two_sender_controls()
    terminal_frame = terminal_frame("resp_real_owner_timeout")

    upstream =
      self()
      |> WebsocketOwnerNodeHarness.two_sender_upstream_boundary(controls,
        terminal_frames: [terminal_frame],
        task_result: terminal_result(terminal_frame)
      )
      |> Map.put(:invalidate, fn _upstream_pid -> :ok end)

    session_id = "bridge-owner-#{System.unique_integer([:positive])}"

    assert {:ok, owner} =
             WebsocketOwnerSession.start_owner(
               codex_session_id: session_id,
               owner_lease_token: "owner-token",
               owner_instance_id: Atom.to_string(node()),
               upstream: upstream,
               persistence: WebsocketOwnerNodeHarness.fake_persistence_boundary()
             )

    on_exit(fn ->
      if Process.alive?(owner), do: GenServer.stop(owner)
    end)

    assert_receive {:websocket_owner_harness_upstream_started, _upstream_pid},
                   @detection_timeout_ms

    stream = WebsocketBridgeStream.start("real-owner-timeout")

    assert {:ok, downstream} =
             WebsocketOwnerSession.attach_downstream(
               owner,
               %{pid: stream.relay, correlation_id: stream.correlation_id},
               reject_if_busy: true
             )

    :ok =
      WebsocketBridgeStream.arm(stream, downstream.epoch, fn ->
        WebsocketOwnerSession.submit_request(owner, downstream, websocket_request())
      end)

    task_result_barrier = await_controlled_barrier(:task_result, controls)
    nonterminal_barrier = await_controlled_barrier(:nonterminal_frames, controls)
    release_controlled(task_result_barrier, controls, :task_result)

    active_turn = await_pending_terminal_result(owner)
    {submitter_pid, _call_tag} = active_turn.reply_to
    assert :erlang.suspend_process(submitter_pid)
    assert :erlang.trace(stream.relay, true, [:receive]) == 1

    on_exit(fn ->
      if Process.alive?(submitter_pid), do: :erlang.resume_process(submitter_pid)

      try do
        :erlang.trace(stream.relay, false, [:receive])
      rescue
        ArgumentError -> false
      end
    end)

    assert Process.cancel_timer(active_turn.terminal_delivery_timer_ref) != false
    {turn_ref, timer_token} = active_turn.terminal_delivery_timeout
    send(owner, {:websocket_owner_terminal_delivery_timeout, turn_ref, timer_token})

    assert %{active_turn: nil} = :sys.get_state(owner)
    relay_pid = stream.relay

    assert_receive {:trace, ^relay_pid, :receive, {:websocket_owner_frame, "real-owner-timeout", 1, {:error, :upstream_websocket_terminal_delivery_timeout, _safe_payload}}},
                   @detection_timeout_ms

    assert :erlang.resume_process(submitter_pid)

    ref = stream.ref
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_terminal_delivery_timeout}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.transport_failure["upstream_committed"]
    assert metadata.transport_failure["terminal_seen"]
    refute metadata.transport_failure["terminal_forwarded"]
    assert WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream).transport_failure == nil

    release_controlled(nonterminal_barrier, controls, :nonterminal_frames)
    terminal_barrier = await_controlled_barrier(:terminal_frames, controls)
    release_controlled(terminal_barrier, controls, :terminal_frames)
  end

  test "real owner terminal delivery timeout stays committed when its submit result arrives first" do
    controls = WebsocketOwnerNodeHarness.two_sender_controls()
    terminal_frame = terminal_frame("resp_real_owner_result_first")

    upstream =
      self()
      |> WebsocketOwnerNodeHarness.two_sender_upstream_boundary(controls,
        terminal_frames: [terminal_frame],
        task_result: terminal_result(terminal_frame)
      )
      |> Map.put(:invalidate, fn _upstream_pid -> :ok end)

    test_pid = self()

    downstream_sender = fn pid, message ->
      case message do
        {:websocket_owner_frame, _correlation_id, _epoch, {:error, :upstream_websocket_terminal_delivery_timeout, _safe_payload}} ->
          WebsocketOwnerNodeHarness.controlled_result(
            test_pid,
            controls,
            :downstream_send_result,
            :ok
          )

          send(pid, message)
          :ok

        _message ->
          send(pid, message)
          :ok
      end
    end

    session_id = "bridge-owner-result-first-#{System.unique_integer([:positive])}"

    assert {:ok, owner} =
             WebsocketOwnerSession.start_owner(
               codex_session_id: session_id,
               owner_lease_token: "owner-token",
               owner_instance_id: Atom.to_string(node()),
               upstream: upstream,
               downstream_sender: downstream_sender,
               persistence: WebsocketOwnerNodeHarness.fake_persistence_boundary()
             )

    on_exit(fn ->
      if Process.alive?(owner), do: GenServer.stop(owner)
    end)

    assert_receive {:websocket_owner_harness_upstream_started, _upstream_pid},
                   @detection_timeout_ms

    stream = WebsocketBridgeStream.start("real-owner-result-first")

    assert {:ok, downstream} =
             WebsocketOwnerSession.attach_downstream(
               owner,
               %{pid: stream.relay, correlation_id: stream.correlation_id},
               reject_if_busy: true
             )

    :ok =
      WebsocketBridgeStream.arm(stream, downstream.epoch, fn ->
        WebsocketOwnerSession.submit_request(owner, downstream, websocket_request())
      end)

    task_result_barrier = await_controlled_barrier(:task_result, controls)
    nonterminal_barrier = await_controlled_barrier(:nonterminal_frames, controls)
    release_controlled(task_result_barrier, controls, :task_result)

    active_turn = await_pending_terminal_result(owner)
    assert Process.cancel_timer(active_turn.terminal_delivery_timer_ref) != false
    {turn_ref, timer_token} = active_turn.terminal_delivery_timeout
    send(owner, {:websocket_owner_terminal_delivery_timeout, turn_ref, timer_token})

    downstream_barrier = await_controlled_barrier(:downstream_send_result, controls)

    ref = stream.ref
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^ref, {:bridge_error, :upstream_websocket_terminal_delivery_timeout}},
                   @detection_timeout_ms

    refute_received {^ref, {:preflight, {:fallback, _reason}}}
    release_controlled(downstream_barrier, controls, :downstream_send_result)
    assert %{active_turn: nil} = :sys.get_state(owner)

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.transport_failure["upstream_committed"]
    assert metadata.transport_failure["reason"] == "upstream_websocket_terminal_delivery_timeout"
    assert WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream).transport_failure == nil

    release_controlled(nonterminal_barrier, controls, :nonterminal_frames)
    terminal_barrier = await_controlled_barrier(:terminal_frames, controls)
    release_controlled(terminal_barrier, controls, :terminal_frames)
  end

  test "post-commit receive failure retains only safe attempt diagnostics" do
    connection = connection_metadata()
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 50)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms

    send(
      task_pid,
      {:return,
       {:error,
        %{
          reason: :upstream_websocket_closed_before_terminal,
          upstream_websocket_connection: Map.put(connection, :raw_identity, "sentinel-identity"),
          transport_failure: %{
            "exception" => "Mint.TransportError",
            "reason_class" => "Mint.TransportError",
            "reason" => "closed",
            "phase" => "upstream_close",
            "pre_visible_output" => true,
            "upstream_committed" => false,
            "terminal_seen" => false,
            "text_frame_count" => 1,
            "peer_close_code" => 1006,
            "peer_close_reason_present" => true,
            "peer_close_reason_bytes" => 8,
            "raw_frame" => "sentinel-frame",
            "raw_body" => "sentinel-body"
          }
        }}}
    )

    assert_receive {^ref, {:bridge_error, :upstream_websocket_closed_before_terminal}},
                   @detection_timeout_ms

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.upstream_websocket_connection == connection

    assert metadata.transport_failure == %{
             "exception" => "Mint.TransportError",
             "reason_class" => "Mint.TransportError",
             "reason" => "closed",
             "phase" => "upstream_close",
             "pre_visible_output" => true,
             "upstream_committed" => true,
             "terminal_seen" => false,
             "text_frame_count" => 1,
             "peer_close_code" => 1006,
             "peer_close_reason_present" => true,
             "peer_close_reason_bytes" => 8
           }

    metadata_text = inspect(metadata)
    refute metadata_text =~ "sentinel"
    refute metadata_text =~ "raw_frame"
    refute metadata_text =~ "raw_body"
  end

  test "attempt metadata rejects malformed connection sentinel values" do
    stream =
      start_armed(fn ->
        {:ok,
         %{
           upstream_websocket_connection: %{
             lifecycle_id: "sentinel-identity",
             generation: 0,
             reused: "sentinel-reused",
             reconnected: false
           }
         }}
      end)

    ref = stream.ref

    owner_frame(
      stream,
      {:data,
       CodexPooler.JSON.encode!(%{
         "type" => "response.completed",
         "response" => %{"id" => "resp_invalid_metadata", "status" => "completed"}
       })}
    )

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms
    assert_receive {^ref, :done}, @detection_timeout_ms

    metadata = WebsocketBridgeStream.take_upstream_websocket_attempt_metadata(stream)
    assert metadata.upstream_websocket_connection == nil
    refute inspect(metadata) =~ "sentinel"
  end

  test "a post-commit task failure fails the stream instead of synthesizing done" do
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 50)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms

    # The turn is committed and the submit settles with a failure; no terminal
    # frame ever arrives, so the stream must fail rather than emit :done.
    send(task_pid, {:return, {:error, %{reason: :upstream_websocket_error}}})

    assert_receive {^ref, {:bridge_error, :upstream_websocket_error}}, @detection_timeout_ms
    refute_receive {^ref, :done}, 100
  end

  test "a post-commit successful settle without a terminal frame still closes with done" do
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 50)
    ref = stream.ref

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms

    owner_frame(stream, {:data, ~s({"type":"response.output_text.delta","delta":"answer"})})
    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms

    send(task_pid, {:return, {:ok, %{}}})

    assert_receive {^ref, :done}, @detection_timeout_ms
  end

  test "precommit overflow after submit success retains the successful settlement" do
    # The submit settles before any frame, so the relay is already counting
    # down its pre-content fallback while the test is still delivering frames.
    # The window has to outlast that delivery (65 local sends, milliseconds)
    # and still expire inside the detection budget, since the closing :done is
    # the settle timeout firing; it is a scenario budget, not a detection one.
    stream = start_armed(registered_submit(self()), settle_timeout_ms: 500)
    ref = stream.ref
    relay = stream.relay

    on_exit(fn ->
      try do
        :erlang.trace(relay, false, [:receive])
      rescue
        ArgumentError -> false
      end
    end)

    assert_receive {:submit_task, task_pid}, @detection_timeout_ms
    :erlang.trace(relay, true, [:receive])
    send(task_pid, {:return, {:ok, %{}}})

    assert_receive {:trace, ^relay, :receive, {task_ref, {:ok, %{}}}}, @detection_timeout_ms
    assert is_reference(task_ref)

    Enum.each(1..65, fn sequence ->
      owner_frame(
        stream,
        {:data, CodexPooler.JSON.encode!(%{"type" => "response.created", "sequence" => sequence})}
      )
    end)

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

    Enum.each(1..65, fn _sequence ->
      assert_receive {^ref, {:data, _data}}, @detection_timeout_ms
    end)

    assert_receive {^ref, :done}, @detection_timeout_ms
    refute_received {^ref, {:bridge_error, _reason}}
  end

  test "precommit frame limit accepts 64 frames and overflows exactly once at 65" do
    attach_overflow_handler(self())

    within_limit = start_armed(blocking_submit(), settle_timeout_ms: 1)
    within_ref = within_limit.ref

    Enum.each(1..64, fn sequence ->
      owner_frame(
        within_limit,
        {:data, CodexPooler.JSON.encode!(%{"type" => "response.created", "sequence" => sequence})}
      )
    end)

    owner_frame(within_limit, :complete)

    assert_receive {^within_ref, {:preflight, :stream}}, @detection_timeout_ms

    assert_receive {^within_ref, {:bridge_error, :upstream_websocket_error}},
                   @detection_timeout_ms

    refute_received {:overflow, _event, _measurements, _metadata}

    over_limit = start_armed(blocking_submit(), settle_timeout_ms: 1)
    over_ref = over_limit.ref

    Enum.each(1..65, fn sequence ->
      owner_frame(
        over_limit,
        {:data, CodexPooler.JSON.encode!(%{"type" => "response.created", "sequence" => sequence})}
      )
    end)

    assert_receive {^over_ref, {:preflight, :stream}}, @detection_timeout_ms

    Enum.each(1..65, fn _sequence ->
      assert_receive {^over_ref, {:data, _data}}, @detection_timeout_ms
    end)

    assert_receive {:overflow, [:codex_pooler, :gateway, :websocket_bridge, :precommit_overflow], %{count: 1, frames: 65}, %{max_frames: 64, max_bytes: 1_048_576}},
                   @detection_timeout_ms

    owner_frame(over_limit, :complete)
    assert_receive {^over_ref, :done}, @detection_timeout_ms
    refute_received {:overflow, _event, _measurements, _metadata}
  end

  test "precommit byte limit accepts limit minus one and limit, then overflows once above it" do
    attach_overflow_handler(self())

    Enum.each([1_048_575, 1_048_576], fn bytes ->
      stream = start_armed(blocking_submit(), settle_timeout_ms: 1)
      ref = stream.ref

      owner_frame(stream, {:data, lifecycle_frame(bytes)})
      owner_frame(stream, :complete)

      assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms

      assert_receive {^ref, {:bridge_error, :upstream_websocket_error}},
                     @detection_timeout_ms

      refute_received {:overflow, _event, _measurements, _metadata}
    end)

    stream = start_armed(blocking_submit(), settle_timeout_ms: 1)
    ref = stream.ref
    owner_frame(stream, {:data, lifecycle_frame(1_048_577)})

    assert_receive {^ref, {:preflight, :stream}}, @detection_timeout_ms
    assert_receive {^ref, {:data, _data}}, @detection_timeout_ms

    assert_receive {:overflow, [:codex_pooler, :gateway, :websocket_bridge, :precommit_overflow], %{bytes: 1_048_577, count: 1, frames: 1}, %{max_bytes: 1_048_576, max_frames: 64}},
                   @detection_timeout_ms

    owner_frame(stream, :complete)
    assert_receive {^ref, :done}, @detection_timeout_ms
    refute_received {:overflow, _event, _measurements, _metadata}
  end

  defp await_controlled_barrier(stage, controls) do
    release_ref = Map.fetch!(controls, stage)

    assert_receive {:websocket_owner_harness_controlled_barrier, ^stage, barrier_pid, ^release_ref},
                   @detection_timeout_ms

    barrier_pid
  end

  defp release_controlled(barrier_pid, controls, stage) do
    WebsocketOwnerNodeHarness.release_controlled(barrier_pid, controls, stage)
  end

  defp await_pending_terminal_result(owner) do
    deadline = System.monotonic_time(:millisecond) + @detection_timeout_ms
    await_pending_terminal_result_until(owner, deadline)
  end

  defp await_pending_terminal_result_until(owner, deadline) do
    case :sys.get_state(owner) do
      %{active_turn: %{pending_result: pending_result} = active_turn}
      when not is_nil(pending_result) ->
        active_turn

      _state ->
        if System.monotonic_time(:millisecond) >= deadline do
          flunk("owner never retained terminal result")
        else
          receive do
          after
            1 -> await_pending_terminal_result_until(owner, deadline)
          end
        end
    end
  end

  defp websocket_request do
    %UpstreamWebsocketSession.Request{
      url: "https://example.com/backend-api/codex/responses",
      headers: [],
      payload: "request-frame",
      timeouts: %{},
      writer: fn _frame -> :ok end
    }
  end

  defp terminal_frame(response_id) do
    CodexPooler.JSON.encode!(%{
      "type" => "response.completed",
      "response" => %{"id" => response_id, "status" => "completed"}
    })
  end

  defp terminal_result(terminal_frame) do
    {:ok,
     %{
       body: "data: #{terminal_frame}\n\n",
       terminal: "response.completed",
       status: 200,
       headers: [],
       websocket_frame_headers: %{}
     }}
  end

  defp terminal_timeout_metadata do
    %{
      "phase" => "terminal_delivery",
      "reason_class" => "owner_terminal_delivery_timeout",
      "reason" => "upstream_websocket_terminal_delivery_timeout",
      "pre_visible_output" => false,
      "upstream_committed" => true,
      "terminal_seen" => true,
      "terminal_forwarded" => false
    }
  end
end
