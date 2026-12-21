defmodule CodexPoolerWeb.CodexResponsesSocket do
  @moduledoc false

  @behaviour WebSock

  alias CodexPooler.Access
  alias CodexPooler.Access.APIKey
  alias CodexPooler.Events
  alias CodexPooler.Gateway.Contracts
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Payloads.{CompactionTrigger, NativeCodexTurnMetadata, NativeTurnContinuation}
  alias CodexPooler.Gateway.Payloads.PayloadNormalizer
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Persistence.SessionContinuity
  alias CodexPooler.Gateway.Runtime.DuplicateTurnTelemetry
  alias CodexPooler.Gateway.Runtime.NativeResponseSteering
  alias CodexPooler.Gateway.Runtime.Service
  alias CodexPooler.Gateway.Runtime.SessionLeaseHeartbeat
  alias CodexPooler.Gateway.Transports.Streaming.PreparedWebsocketFrame
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol.ErrorCodes
  alias CodexPooler.Gateway.Transports.Streaming.WebsocketCodec
  alias CodexPooler.Gateway.Transports.Websocket.{ActivityRegistry, WebsocketOwnerContract}
  alias CodexPooler.Gateway.Transports.Websocket.DiagnosticTaxonomy
  alias CodexPooler.Gateway.Transports.Websocket.DownstreamProgress
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionTrace
  alias CodexPooler.Gateway.Transports.Websocket.RemoteReconnectControlV2
  alias CodexPooler.Gateway.Transports.Websocket.ResponseInterrupt
  alias CodexPooler.Gateway.Transports.Websocket.ResponseSteer
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.CloseDiagnostics
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerAdmissionControlV1
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerSession
  alias CodexPooler.Gateway.Websocket
  alias CodexPooler.Gateway.Websocket.Adapter
  alias CodexPooler.Gateway.Websocket.DeliveryReceipt
  alias CodexPooler.Gateway.Websocket.DeliveryReceiptHandoff
  alias CodexPooler.Gateway.Websocket.DirectCleanup
  alias CodexPooler.Gateway.Websocket.DownstreamSession
  alias CodexPooler.Gateway.Websocket.NativeCompactionRefusalLog
  alias CodexPooler.Gateway.Websocket.ResponseTask
  alias CodexPooler.InstanceSettings
  alias CodexPooler.InstanceSettings.Cache, as: InstanceSettingsCache
  alias CodexPooler.Platform.ExecutionRegistry
  alias CodexPooler.Repo
  alias CodexPoolerWeb.Plugs.RuntimeIngress.Firewall
  alias CodexPoolerWeb.WebsocketConnectionLogger
  alias CodexPoolerWeb.WebsocketControlPath
  alias CodexPoolerWeb.WebsocketDownstreamWriteWatch
  alias CodexPoolerWeb.WebsocketResponseTaskFailureDiagnostics

  require Logger

  @typep downstream_delivery_key :: pid() | {pid(), Ecto.UUID.t()}

  @response_task_exception_reason "owner_task_exception"

  @pre_cleanup_response_task_drain_ms 250
  @post_cleanup_owner_response_task_drain_ms 15_000
  @post_cleanup_response_task_drain_ms 5_000
  @firewall_close_detail {1008, "client IP is no longer allowed"}
  @api_key_close_detail {1008, "api key is no longer active"}
  @api_key_disabling_statuses ["paused", "revoked"]

  @impl WebSock
  def init(state) do
    :ok = WebsocketDownstreamWriteWatch.watch()

    case WebsocketControlPath.run(:init, fn -> initialize_socket(state) end) do
      {:ok, result} -> result |> start_downstream_keepalive() |> mark_stopped()
      {:error, _reason} -> mark_stopped({:stop, :normal, {1011, "websocket initialization unavailable"}, state})
    end
  end

  # The downstream idle bound is Bandit's read timeout, set at upgrade from
  # `websocket_idle_timeout_ms`. ThousandIsland re-arms it only on bytes from
  # the client, never on a frame this socket pushes, and the released client
  # sends nothing while it reads a response, so a turn streaming longer than the
  # bound was closed in the middle (findings#302). The first delivered frame
  # immediately pings the client; every third of the bound the socket pings
  # again only for later frames delivered since the previous tick. The client's
  # pong re-arms the read timer. No output buys no ping, and a single frame
  # cannot buy a second extension at the following tick.
  # The same tick tells each owner-forwarded task that progressed
  # (`DownstreamProgress`): a remote owner's submission waits on those notices.
  # The tick carries the counts it saw instead of keeping them in the state
  # (socket tests compare whole states). The interval reads the settings the
  # upgrade read a moment earlier.
  defp start_downstream_keepalive({:ok, _state} = result) do
    interval_ms = max(div(OperationalSettings.current().websocket_idle_timeout_ms, 3), 1)
    :ok = schedule_downstream_keepalive(interval_ms, %{})
    result
  end

  defp start_downstream_keepalive(result), do: result

  defp schedule_downstream_keepalive(interval_ms, delivered_frames) do
    _timer = Process.send_after(self(), {__MODULE__, :downstream_keepalive, interval_ms, delivered_frames}, interval_ms)
    :ok
  end

  defp delivered_frames_by_task(state) do
    state
    |> Map.get(:downstream_delivery_evidence, %{})
    |> Map.new(fn {task, evidence} -> {task, Map.get(evidence, :frames, 0)} end)
    |> then(fn frames ->
      case Map.get(state, :native_response_steering_active) do
        %{evidence: evidence} -> Map.put(frames, state.native_response_steering, evidence.frames)
        _none -> frames
      end
    end)
  end

  defp progressed_tasks(delivered_frames, previous_frames),
    do: for({task, frames} <- delivered_frames, frames > Map.get(previous_frames, task, 0), do: task)

  # Queue the first Ping immediately, but let Bandit write the data before
  # the next callback confirms its receipt. Batching data and Ping would lose
  # a successfully written terminal if the client closes before the Ping write.
  defp schedule_first_downstream_progress({:push, _messages, next_state} = result, state) do
    previous = first_keepalive_frames_by_identity(state)

    for {identity, frames} <- first_keepalive_frames_by_identity(next_state),
        frames > 0 and Map.get(previous, identity, 0) == 0 do
      send(self(), {__MODULE__, :first_downstream_keepalive, identity})
    end

    result
  end

  defp schedule_first_downstream_progress(result, _state), do: result

  defp first_keepalive_frames_by_identity(state) do
    frames = Map.new(Map.get(state, :downstream_delivery_evidence, %{}), fn {task, evidence} -> {{:task, task}, Map.get(evidence, :frames, 0)} end)

    case Map.get(state, :native_response_steering_active) do
      %{identity: identity, evidence: evidence} -> Map.put(frames, {:steering, state.native_response_steering, identity}, evidence.frames)
      _none -> frames
    end
  end

  defp first_keepalive_current?({:task, task} = identity, state),
    do: response_task_delivery_candidate?(state, task) and Map.get(first_keepalive_frames_by_identity(state), identity, 0) > 0

  defp first_keepalive_current?({:steering, _lane, _identity} = identity, state),
    do: Map.get(first_keepalive_frames_by_identity(state), identity, 0) > 0

  defp first_keepalive_current?(_identity, _state), do: false

  # A successful text write can be read by the client before its close takes
  # the port and the write watch inspects the queue. Preserve that evidence:
  # a Ping on this already closed port would only manufacture a write failure.
  defp outbound_ping_allowed?,
    do: is_nil(WebsocketDownstreamWriteWatch.failure()) and not WebsocketDownstreamWriteWatch.closed_before_latest_write_read?()

  defp initialize_socket(state) do
    started_at = System.monotonic_time(:millisecond)

    case Websocket.prepare_websocket_session(state.auth, state.opts) do
      {:ok,
       %{
         codex_session: _session,
         websocket_owner_lease_token: _owner_lease_token,
         websocket_owner_downstream: _downstream
       } = runtime} ->
        state
        |> put_socket_lifecycle_state()
        |> put_response_task_state()
        |> Adapter.put_runtime(runtime)
        |> initialize_revocation_state()

      {:ok, %{codex_session: session, upstream_websocket_session: upstream_websocket_session}} ->
        case Websocket.start_websocket_session_heartbeat(session, state.opts) do
          {:ok, heartbeat} ->
            heartbeat_monitor = Process.monitor(heartbeat)

            state
            |> put_socket_lifecycle_state()
            |> put_response_task_state()
            |> Map.put(:codex_session, session)
            |> Map.put(:upstream_websocket_session, upstream_websocket_session)
            |> Map.put(:session_lease_heartbeat, heartbeat)
            |> Map.put(:session_lease_heartbeat_monitor, heartbeat_monitor)
            |> initialize_revocation_state()

          {:error, reason} ->
            :ok = UpstreamWebsocketSession.close(upstream_websocket_session)
            init_error(reason, state, started_at)
        end

      {:error, reason} ->
        init_error(reason, state, started_at)
    end
  end

  # Once a callback returns a stop, Bandit has already run `terminate/2` and
  # sent the close, but it keeps handing the frames and messages that race
  # that close to these callbacks with the stopped state until the client's
  # own close arrives. The released Codex client writes its first frame right
  # after the 101, so every refused init meets one. Nothing may start on a
  # stopped socket: a frame would open a response task whose session, owner
  # and lease the refusal or `terminate/2` never granted or already released
  # (findings#255).
  @impl WebSock
  def handle_in(_frame, %{socket_stopped?: true} = state), do: {:ok, state}

  def handle_in(frame, state) do
    :ok = record_written_error_frame_receipts(state)
    :ok = confirm_written_delivery_evidence(state)

    :ok = schedule_request_garbage_release(frame)

    case WebsocketControlPath.run(:serve, fn -> handle_socket_frame(frame, state) end) do
      {:ok, result} -> result |> schedule_first_downstream_progress(state) |> mark_stopped()
      {:error, _reason} -> mark_stopped({:stop, :normal, {1011, "websocket control unavailable"}, state})
    end
  end

  # This process decodes a request frame several times before it hands the turn
  # to a response task, and then only relays small frames or waits for the next
  # request. The frame and those decodings are dead once the callback returns,
  # but a process that only relays or idles has little reason to collect: after
  # one synthetic 44 MiB turn an idle connection still held 130 to 175 MiB of
  # dead binaries and up to 136 MiB of heap, for as long as it stayed open.
  # The collection runs from the mailbox, after the callback has returned and
  # the server no longer references the frame; a small frame leaves nothing
  # worth a sweep.
  @request_garbage_release_bytes 1_048_576

  defp schedule_request_garbage_release({payload, [opcode: :text]}) when byte_size(payload) >= @request_garbage_release_bytes do
    send(self(), :release_request_garbage)
    :ok
  end

  defp schedule_request_garbage_release(_frame), do: :ok

  defp handle_socket_frame({payload, [opcode: opcode]} = frame, state)
       when opcode in [:text, :binary] do
    state = state |> cancel_upstream_close(payload) |> cancel_owner_exit_close()

    if socket_revoked?(state) do
      {:ok, state}
    else
      handle_authorized_in(frame, state)
    end
  end

  defp handle_authorized_in({_payload, [opcode: opcode]} = frame, state)
       when opcode in [:text, :binary] do
    case refresh_api_key_authorization(state) do
      {:authorized, state} -> handle_unrevoked_in(frame, state)
      {:revoked, state} -> close_if_revoked_idle({:ok, state})
    end
  end

  defp handle_unrevoked_in({payload, [opcode: :text]}, state) when is_binary(payload) do
    _trace =
      NativeCompactionTrace.emit_full(:downstream_websocket_frame_received, %{
        direction: :downstream_to_pooler,
        opcode: :text,
        socket_pid: self(),
        frame_json: decode_trace_frame(payload),
        frame_text: payload
      })

    case native_response_interrupt(payload, state) do
      :not_interrupt -> dispatch_native_response_steer(payload, state)
      interrupt -> {:ok, relay_response_interrupt(interrupt, state)}
    end
  end

  defp handle_unrevoked_in({_payload, [opcode: :binary]}, state) do
    {:stop, :unsupported_binary_frame, {1003, "binary frames are not supported"}, state}
  end

  # The released client (0.159.0) stops a running Lite turn with
  # `response.interrupt` on the websocket that carries it (findings#270 row
  # 270-272). It is not a request: it goes to the upstream session that carries
  # the turn, the socket's own or its owner's, which writes it only while the
  # response it names runs there, and it never earns an error frame, which
  # would end the client's turn (`ResponseInterrupt`). The public `/v1` socket
  # keeps refusing the frame type.
  defp native_response_interrupt(payload, state) do
    with false <- Adapter.public_responses_stream?(state),
         {:ok, decoded} <- WebsocketCodec.decode_payload(payload) do
      ResponseInterrupt.parse(decoded)
    else
      _public_or_not_an_object -> :not_interrupt
    end
  end

  defp relay_response_interrupt(:malformed, state) do
    :ok = ResponseInterrupt.log(:malformed, response_interrupt_topology(state))
    state
  end

  defp relay_response_interrupt({:ok, interrupt}, state) do
    cond do
      not active_response_task?(state) ->
        :ok = ResponseInterrupt.log(:no_running_turn, response_interrupt_topology(state))

      owner_forwarded_socket?(state) ->
        relay_owner_response_interrupt(interrupt, state)

      is_pid(Map.get(state, :upstream_websocket_session)) ->
        :ok = UpstreamWebsocketSession.interrupt(state.upstream_websocket_session, interrupt)

      true ->
        :ok = ResponseInterrupt.log(:session_unavailable, :direct)
    end

    state
  end

  # The owner may run on another node, so the socket does not wait for it: the
  # provider's answer to the interrupt comes back through the turn's own relay.
  defp relay_owner_response_interrupt(interrupt, state) do
    session = Map.get(state, :codex_session)
    owner_lease_token = Map.get(state, :websocket_owner_lease_token)
    downstream = Map.get(state, :websocket_owner_downstream)
    opts = Map.get(state, :opts, %{})

    relay = fn ->
      case Websocket.interrupt_websocket_owner_turn(session, owner_lease_token, downstream, interrupt, opts) do
        :ok -> :ok
        {:error, :remote_interrupt_v1_unsupported} -> ResponseInterrupt.log(:owner_protocol_unsupported, :owner)
        {:error, _reason} -> ResponseInterrupt.log(:owner_unavailable, :owner)
      end
    end

    case Task.Supervisor.start_child(WebsocketOwnerSession.TaskSupervisor, relay) do
      {:ok, _pid} -> :ok
      {:error, _reason} -> ResponseInterrupt.log(:owner_unavailable, :owner)
    end
  end

  defp response_interrupt_topology(state), do: if(owner_forwarded_socket?(state), do: :owner, else: :direct)

  defp dispatch_native_response_steer(payload, state) do
    parsed =
      with false <- Adapter.public_responses_stream?(state),
           {:ok, decoded} <- WebsocketCodec.decode_payload(payload) do
        ResponseSteer.parse(decoded)
      else
        _public_or_invalid -> :not_steer
      end

    case parsed do
      :not_steer ->
        prepare_and_dispatch_response(payload, state)

      :malformed ->
        :ok = ResponseSteer.log(:malformed, response_interrupt_topology(state))
        {:push, {:text, CodexPooler.JSON.encode!(client_error_event(%{status: 400, code: "invalid_request", message: "response.steer requires a provider previous_response_id and an input list", param: "input"}, state))}, state}

      {:ok, steer} ->
        relay_response_steer(steer, state)
        {:ok, state}
    end
  end

  defp relay_response_steer(steer, state) do
    cond do
      owner_forwarded_socket?(state) ->
        socket = self()

        relay = fn -> relay_owner_response_steer(steer, state, socket) end

        case Task.Supervisor.start_child(WebsocketOwnerSession.TaskSupervisor, relay) do
          {:ok, _pid} ->
            :ok

          {:error, _reason} ->
            ResponseSteer.log(:owner_unavailable, :owner)
            send(self(), {:native_response_steering_unavailable, :owner_unavailable})
        end

      is_pid(Map.get(state, :upstream_websocket_session)) ->
        UpstreamWebsocketSession.steer(state.upstream_websocket_session, steer)

      true ->
        ResponseSteer.log(:session_unavailable, :direct)
        send(self(), {:native_response_steering_unavailable, :session_unavailable})
    end
  end

  defp relay_owner_response_steer(steer, state, socket) do
    case Websocket.steer_websocket_owner_turn(Map.get(state, :codex_session), Map.get(state, :websocket_owner_lease_token), Map.get(state, :websocket_owner_downstream), steer, Map.get(state, :opts, %{})) do
      :ok ->
        :ok

      {:error, :remote_steer_v1_unsupported} ->
        ResponseSteer.log(:owner_protocol_unsupported, :owner)
        send(socket, {:native_response_steering_unavailable, :owner_protocol_unsupported})

      {:error, _reason} ->
        ResponseSteer.log(:owner_unavailable, :owner)
        send(socket, {:native_response_steering_unavailable, :owner_unavailable})
    end
  end

  @impl WebSock
  def handle_control(_frame, %{socket_stopped?: true} = state), do: {:ok, state}
  # Socket-lifetime evidence only: a prior pong does not prove the client was
  # responsive throughout this attempt or identify why delivery stopped.
  def handle_control({_payload, [opcode: :pong]}, state), do: {:ok, Map.put(state, :downstream_pong_observed?, true)}
  def handle_control(_frame, state), do: {:ok, state}

  @impl WebSock
  def handle_info(_message, %{socket_stopped?: true} = state), do: {:ok, state}

  def handle_info(:release_request_garbage, state) do
    :erlang.garbage_collect()
    {:ok, state}
  end

  def handle_info(message, state) do
    :ok = record_written_error_frame_receipts(state)
    :ok = confirm_written_delivery_evidence(state)

    case WebsocketControlPath.run(:serve, fn -> handle_socket_info(message, state) end) do
      {:ok, result} -> result |> schedule_first_downstream_progress(state) |> mark_stopped()
      {:error, _reason} -> mark_stopped({:stop, :normal, {1011, "websocket control unavailable"}, state})
    end
  end

  defp mark_stopped({:stop, reason, state}), do: {:stop, reason, Map.put(state, :socket_stopped?, true)}

  defp mark_stopped({:stop, reason, close_detail, state}),
    do: {:stop, reason, close_detail, Map.put(state, :socket_stopped?, true)}

  defp mark_stopped({:stop, reason, close_detail, messages, state}),
    do: {:stop, reason, close_detail, messages, Map.put(state, :socket_stopped?, true)}

  defp mark_stopped(result), do: result

  # This callback runs after Bandit wrote the preceding push. The public
  # handle_info entry confirms it only after the driver queue is empty or,
  # when the client already closed the connection, with the queue read right
  # after the terminal's write (`WebsocketDownstreamWriteWatch`, findings#303
  # row 303-4).
  defp handle_socket_info(:confirm_content_filter_terminal_write, state), do: {:ok, state}

  defp handle_socket_info({__MODULE__, :first_downstream_keepalive, identity}, state) do
    if outbound_ping_allowed?() and first_keepalive_current?(identity, state) do
      {:push, {:ping, ""}, state}
    else
      {:ok, state}
    end
  end

  defp handle_socket_info({__MODULE__, :downstream_keepalive, interval_ms, previous_frames}, state) do
    delivered_frames = delivered_frames_by_task(state)
    :ok = schedule_downstream_keepalive(interval_ms, delivered_frames)

    if owner_forwarded_socket?(state) do
      Enum.each(progressed_tasks(delivered_frames, previous_frames), &DownstreamProgress.notify/1)
    end

    if outbound_ping_allowed?() and Enum.any?(delivered_frames, fn {task, frames} -> frames > max(Map.get(previous_frames, task, 0), 1) end) do
      {:push, {:ping, ""}, state}
    else
      {:ok, state}
    end
  end

  defp handle_socket_info(
         {InstanceSettingsCache, {:applied, applied_version}},
         state
       )
       when is_integer(applied_version) do
    handle_firewall_applied(applied_version, state)
  end

  defp handle_socket_info(
         {Events, %Events.Event{pool_id: pool_id, topics: topics, reason: reason, payload: payload}},
         state
       )
       when is_list(topics) and is_map(payload) do
    if "pools" in topics and Map.get(state, :api_key_pool_id) == pool_id do
      reason
      |> handle_pool_event(payload, state)
      |> close_if_revoked_idle()
    else
      {:ok, state}
    end
  end

  # A superseded token belongs to a check an edited expiry already replaced,
  # so it falls through to the catch-all below.
  defp handle_socket_info(
         {:api_key_expiry_check, token},
         %{api_key_expiry_check: %{token: token}} = state
       )
       when is_reference(token) do
    state
    |> Map.put(:api_key_expiry_check, nil)
    |> reread_api_key_authorization()
    |> close_if_revoked_idle()
  end

  # A superseded token belongs to a retry that a later reread already settled.
  defp handle_socket_info(
         {:api_key_reread_retry, token},
         %{api_key_reread_retry: %{token: token}} = state
       )
       when is_reference(token) do
    state
    |> reread_api_key_authorization()
    |> close_if_revoked_idle()
  end

  # Pending is transport control, not response output. A fresh challenge must
  # reach the producing receive loop (through the active owner when forwarded).
  defp handle_socket_info({:native_compaction_pending, task, ref, source, event}, state) when is_pid(task) and is_reference(ref) do
    if pending_compaction_task?(state, task, ref, source) and valid_pending_event?(event) and current_pending_receipt?(state, task, event) do
      previous = Map.get(Map.get(state, :native_compaction_pending, %{}), task)

      if fresh_pending_event?(previous, event) do
        challenge = make_ref()
        entry = %{ref: ref, source: source, event: event, challenge: challenge, started_at: System.monotonic_time(:millisecond)}
        send_pending_compaction_probe(task, entry)
        {:ok, Map.update(state, :native_compaction_pending, %{task => entry}, &Map.put(&1, task, entry))}
      else
        {:ok, state}
      end
    else
      {:ok, state}
    end
  end

  defp handle_socket_info({:compaction_pending_ack, challenge, token, request_id, attempt_id, sequence, remaining_ms}, state) when is_reference(challenge) do
    found = Enum.find(Map.get(state, :native_compaction_pending, %{}), fn {_task, entry} -> entry.challenge == challenge end)

    with {task, %{event: %{token: ^token, request_id: ^request_id, attempt_id: ^attempt_id, sequence: ^sequence}} = entry} <- found,
         true <- is_integer(remaining_ms) and remaining_ms > 0,
         true <- System.monotonic_time(:millisecond) < entry.started_at + min(1_000, remaining_ms),
         true <- pending_compaction_task?(state, task, entry.ref, entry.source),
         true <- current_pending_receipt?(state, task, entry.event) do
      entry = entry |> Map.put(:challenge, nil) |> Map.put(:deadline, entry.started_at + remaining_ms)
      state = put_in(state.native_compaction_pending[task], entry)
      send(self(), {:compaction_pending_written, task, token, sequence})
      {:push, {:text, ~s({"type":"codex.compaction.pending"})}, state}
    else
      _stale -> {:ok, state}
    end
  end

  defp handle_socket_info({:compaction_pending_written, task, token, sequence}, state) do
    with %{event: %{token: ^token, sequence: ^sequence}, deadline: deadline, ref: ref, source: source} = entry <- Map.get(Map.get(state, :native_compaction_pending, %{}), task),
         true <- pending_compaction_task?(state, task, ref, source),
         true <- current_pending_receipt?(state, task, entry.event),
         true <- WebsocketDownstreamWriteWatch.writes_confirmed?(),
         remaining when remaining > 0 <- deadline - System.monotonic_time(:millisecond) do
      if source != :direct, do: DownstreamProgress.notify_pending(task, remaining)
      state = put_in(state.native_compaction_pending[task], Map.delete(entry, :deadline))
      if outbound_ping_allowed?(), do: {:push, {:ping, ""}, state}, else: {:ok, state}
    else
      _unconfirmed -> {:ok, state}
    end
  end

  # Chunks are attributed to their producing turn by pid. A chunk from a task the
  # socket no longer tracks belongs to a turn that already settled, so it is
  # dropped rather than injected into whatever turn is running now.
  defp handle_socket_info({:codex_response_chunk, task_pid, data}, state)
       when is_pid(task_pid) and is_binary(data) do
    _trace =
      NativeCompactionTrace.emit_full(:downstream_websocket_frame_sent, %{
        direction: :pooler_to_downstream,
        response_task_pid: task_pid,
        socket_pid: self(),
        frame_json: decode_trace_frame(data),
        frame_text: data
      })

    cond do
      active_public_turn?(state, task_pid) and not public_turn_aborted?(state) ->
        public_chunk_result(data, state)

      tracked_response_task?(state, task_pid) and
          not Adapter.public_responses_stream?(state) ->
        state =
          state
          |> maybe_mark_native_turn_output_pushed(task_pid, data)
          |> maybe_mark_client_visible_output(task_pid, data)
          |> count_downstream_frame(task_pid, data)
          |> maybe_accept_response_task_terminal(task_pid, data)
          |> maybe_schedule_accepted_response_task_delivery(task_pid)

        data
        |> Adapter.native_downstream_response_chunk(sole_account_check(state, task_pid), usage_limit_originator(state))
        |> native_push(state)

      true ->
        {:ok, maybe_record_skipped_downstream_terminal(state, task_pid, data)}
    end
  end

  defp handle_socket_info({:websocket_owner_runtime_recovered, _, _, _} = message, state) do
    case Adapter.accept_recovered_runtime(message, state) do
      {:ok, state} -> {:ok, reset_owner_turn_output(state)}
      :drop -> {:ok, state}
    end
  end

  defp handle_socket_info(
         {:websocket_owner_handoff_ready, _correlation_id, _epoch, _owner_turn_id, _downstream_pid, _control_ref} = message,
         state
       ) do
    handle_owner_handoff_message(message, state)
  end

  defp handle_socket_info(
         {:websocket_owner_handoff_failed, _correlation_id, _epoch, _owner_turn_id, _downstream_pid, _control_ref, _reason} = message,
         state
       ) do
    handle_owner_handoff_message(message, state)
  end

  defp handle_socket_info(
         {:websocket_owner_cleanup_witness, _correlation, _epoch, _task, _witness} = message,
         state
       ) do
    {:ok, DownstreamSession.accept_cleanup_witness(message, state)}
  end

  defp handle_socket_info(
         {:websocket_owner_frame, _correlation_id, _epoch, _owner_turn_id, _payload} = message,
         state
       ) do
    message
    |> handle_owner_frame(state)
    |> close_if_revoked_idle()
  end

  defp handle_socket_info(
         {:websocket_owner_output_commit_probe, _correlation_id, _epoch, _owner_turn_id, _active_turn_ref, _owner_pid, _probe_ref} = message,
         state
       ) do
    handle_output_commit_probe(message, state)
  end

  defp handle_socket_info(
         {:websocket_owner_frame, _correlation_id, _epoch, _payload} = message,
         state
       ) do
    message
    |> handle_owner_frame(state)
    |> close_if_revoked_idle()
  end

  defp handle_socket_info({:websocket_response_activity, pid, token}, state)
       when is_pid(pid) and is_reference(token) do
    _trace =
      NativeCompactionTrace.emit(:response_task_started, %{
        pid_role: :response_task,
        response_task_pid: pid,
        activity_token: token
      })

    state =
      state
      |> put_response_task_activity(pid, token)
      |> maybe_schedule_accepted_response_task_delivery(pid)

    {:ok, state}
  end

  defp handle_socket_info({:native_response_steering_prepare, caller, ref, context, callbacks}, state) do
    lane = Map.get(state, :native_response_steering)
    {:ok, lane} = if is_pid(lane) and Process.alive?(lane), do: {:ok, lane}, else: NativeResponseSteering.start(self())

    case NativeResponseSteering.set_context(lane, context, callbacks, caller) do
      :ok ->
        send(caller, {:native_response_steering_prepared, ref, lane})
        {:ok, Map.put(state, :native_response_steering, lane)}

      {:error, reason} ->
        send(caller, {:native_response_steering_prepare_failed, ref, reason})
        {:ok, state}
    end
  end

  defp handle_socket_info({:native_response_steering_open, lane, identity}, %{native_response_steering: lane} = state) do
    entry = %{identity: identity, evidence: new_downstream_delivery_evidence()}
    {:ok, Map.put(state, :native_response_steering_active, entry)}
  end

  defp handle_socket_info({:native_response_steering_frame, lane, identity, data}, %{native_response_steering: lane, native_response_steering_active: %{identity: identity}} = state) do
    case Adapter.native_downstream_response_chunk(data, fn -> false end, usage_limit_originator(state)) do
      :drop ->
        {:ok, state}

      frame when is_binary(frame) ->
        evidence = state.native_response_steering_active.evidence
        class = DeliveryReceipt.frame_class(frame)
        evidence = if StreamProtocol.internal_control_event?(frame), do: evidence, else: evidence |> Map.update!(:frames, &(&1 + 1)) |> Map.put(:highest_class, DeliveryReceipt.higher_frame_class(Map.get(evidence, :highest_class), class)) |> maybe_count_completed_item(class, frame)

        evidence =
          case {evidence.terminal_class, StreamProtocol.terminal_outcome(frame)} do
            {nil, {:ok, outcome}} -> evidence |> Map.put(:terminal_class, DeliveryReceipt.terminal_class_from_outcome(outcome)) |> Map.put(:pushed_at, DateTime.utc_now()) |> Map.put(:incomplete_reason, Map.get(outcome, :incomplete_reason)) |> Map.put(:end_turn, Map.get(outcome, :end_turn))
            _nonterminal_or_already_pushed -> evidence
          end

        state = put_in(state.native_response_steering_active.evidence, evidence)
        native_push(frame, state)
    end
  end

  defp handle_socket_info({:native_response_steering_done, lane, identity, result}, %{native_response_steering: lane, native_response_steering_active: %{identity: identity}} = state) do
    key = {lane, identity.request_id}
    pushed = state.native_response_steering_active.evidence
    outcome = native_terminal_delivery_outcome(key, pushed)
    evidence = written_delivery_evidence(key, pushed)
    _recorded = record_downstream_delivery_receipt(identity, evidence, state, outcome)
    acknowledge_legacy_native_delivery(state, lane, identity, outcome)
    state = state |> Map.delete(:native_response_steering_active) |> Map.update(:receipt_handoffs, %{}, &Map.delete(&1, identity.request_id))

    native_response_steering_completion_result(result, pushed, state)
    |> close_if_revoked_idle()
  end

  defp handle_socket_info({:native_response_steering_close, lane, code, reason}, %{native_response_steering: lane} = state) when code in 1000..4999 and is_binary(reason) do
    close_if_revoked_idle({:stop, :normal, {code, reason}, state})
  end

  defp handle_socket_info({:native_response_steering_control, lane, data}, %{native_response_steering: lane} = state), do: native_push(Adapter.native_downstream_response_chunk(data, fn -> false end, usage_limit_originator(state)), state)

  defp handle_socket_info({:native_response_steering_open, _lane, _identity}, state), do: {:ok, state}
  defp handle_socket_info({:native_response_steering_frame, _lane, _identity, _data}, state), do: {:ok, state}
  defp handle_socket_info({:native_response_steering_done, _lane, _identity, _result}, state), do: {:ok, state}
  defp handle_socket_info({:native_response_steering_close, _lane, _code, _reason}, state), do: {:ok, state}
  defp handle_socket_info({:native_response_steering_control, _lane, _data}, state), do: {:ok, state}

  defp handle_socket_info({:native_response_steering_unavailable, _reason}, state) do
    {:stop, :normal, {1011, "native response steering unavailable"}, state}
  end

  defp handle_socket_info({:downstream_receipt_enrolled, task, identity, token}, state) when is_pid(task) and is_reference(token) do
    {:ok, remember_delivery_handoff(state, task, identity, token)}
  end

  defp handle_socket_info({:direct_request_cleanup, pid, ref, receipt}, state) do
    {:ok, accept_direct_cleanup(state, pid, ref, receipt)}
  end

  defp handle_socket_info({:codex_response_done, pid, result}, state) when is_pid(pid) do
    if tracked_response_task?(state, pid) or active_public_turn?(state, pid) or Map.get(state, :websocket_owner_reconnect_turn_pid) == pid do
      complete_known_response_task(pid, result, state)
    else
      acknowledge_retired_response_task(state, pid)
      {:ok, state}
    end
  end

  defp handle_socket_info({:websocket_response_delivery_complete, pid, token}, state)
       when is_pid(pid) and is_reference(token) do
    state = complete_response_task_delivery(state, pid, token)
    close_if_revoked_idle({:ok, state})
  end

  defp handle_socket_info(
         {:websocket_response_activity_cancelled, pid, token, ack_pid, :owner_drained},
         state
       )
       when is_pid(pid) and is_reference(token) and is_pid(ack_pid) do
    handle_cancelled_response_activity(state, pid, token, ack_pid)
    |> close_if_revoked_idle()
  end

  defp handle_socket_info(
         {:websocket_response_activity_cancelled, pid, token, :owner_drained},
         state
       )
       when is_pid(pid) and is_reference(token) do
    handle_cancelled_response_activity(state, pid, token, pid)
    |> close_if_revoked_idle()
  end

  defp handle_socket_info(
         {:DOWN, ref, :process, pid, reason},
         %{websocket_owner_monitor: ref} = state
       ) do
    outcome = owner_monitor_handoff_outcome(reason)
    owner = owner_location(state)

    state =
      state
      |> clear_pending_owner_handoff(outcome,
        cancel?: false,
        answer: discarded_submission_error(outcome)
      )
      |> maybe_abort_public_owner_turn(:owner_monitor_down)

    case Adapter.handle_monitor_down(state, pid, reason) do
      {:ok, state} ->
        state
        |> note_owner_exit(owner)
        |> then(&close_if_revoked_idle({:ok, &1}))

      {:stop, close_detail, state} ->
        :ok = WebsocketConnectionLogger.log_downstream_closed_after_owner_exit(owner_exit_log_metadata(state, %{reason_code: :owner_crashed, owner: owner}))
        close_if_revoked_idle({:stop, :normal, close_detail, state})
    end
  end

  defp handle_socket_info(
         {:DOWN, ref, :process, pid, _reason},
         %{session_lease_heartbeat_monitor: ref, session_lease_heartbeat: pid} = state
       ) do
    {:stop, :normal, {1011, "websocket session lease unavailable"}, state}
  end

  defp handle_socket_info({:DOWN, ref, :process, pid, _reason}, state) do
    result =
      cond do
        active_public_task_monitor?(state, pid, ref) and public_turn_aborted?(state) ->
          {:ok, remove_tracked_response_task(state, pid, ref)}

        active_public_task_monitor?(state, pid, ref) and
            not Map.get(state, :public_turn_task_done?, false) ->
          state =
            state
            |> remove_tracked_response_task(pid, ref)
            |> abort_public_turn(:response_task_down)

          {:stop, :normal, {1011, "websocket response task failed"}, state}

        unfinished_native_task_monitor?(state, pid, ref) ->
          # A dead native task can never acknowledge its delivery activity. Do
          # not keep the socket and queued work waiting for that handshake.
          {:stop, :normal, {1011, "websocket response task failed"}, state}

        true ->
          state =
            state
            |> remove_tracked_response_task(pid, ref)
            |> remove_native_turn_output(pid)
            |> maybe_start_queued_response_task()

          {:ok, state}
      end

    close_if_revoked_idle(result)
  end

  # This socket's own upstream session (owner forwarding off) closed its
  # connection between two requests (findings#270). A signal from any other
  # session falls through to the catch-all below.
  defp handle_socket_info(
         {:upstream_websocket_connection_closed, session, %{} = signal},
         %{upstream_websocket_session: session} = state
       )
       when is_pid(session) do
    state
    |> note_upstream_connection_closed(signal, :off)
    |> then(&close_if_revoked_idle({:ok, &1}))
  end

  # With owner forwarding on the websocket owner holds the upstream session
  # and relays the same facts (findings#270), only to its attached downstream
  # and only once it holds nothing of it: never under a turn it still runs,
  # after the `:complete` of a turn whose terminal it relayed. The socket
  # takes it only for its own owner binding and decides on its own state as
  # with forwarding off. An owner node of an earlier release never sends it; a
  # socket of an earlier release drops it in the catch-all below.
  defp handle_socket_info({:websocket_owner_upstream_closed, _correlation_id, _epoch, _signal} = message, state) do
    case Adapter.accept_upstream_closed_message(message, state) do
      {:ok, signal} ->
        state
        |> note_upstream_connection_closed(signal, :on)
        |> then(&close_if_revoked_idle({:ok, &1}))

      {:stale, signal} ->
        :ok = log_upstream_close_kept_open(state, Map.put(signal, :forwarding, :on), :stale_downstream)
        {:ok, state}

      :drop ->
        {:ok, state}
    end
  end

  defp handle_socket_info(_message, state), do: {:ok, state}

  # The successor has its own finalized result, not its predecessor's task
  # result or an owner acknowledgement command. Receipt and ACK happen before
  # clearing its generation; a failed turn with no terminal must also release
  # the client's outstanding response promise. A pushed provider terminal keeps
  # its bytes and any provider Close that follows, without another payload.
  defp native_response_steering_completion_result({:error, reason}, evidence, state) do
    if pushed_terminal_evidence?(evidence) do
      {:ok, maybe_start_queued_response_after_steering(state)}
    else
      {:stop, :normal, native_response_steering_failure_close_detail(reason), state}
    end
  end

  defp native_response_steering_completion_result({:ok, _result}, _evidence, state),
    do: {:ok, maybe_start_queued_response_after_steering(state)}

  defp native_response_steering_completion_result(_unfinalized, _evidence, state), do: {:ok, state}

  defp maybe_start_queued_response_after_steering(%{websocket_owner_drain_observed?: true} = state),
    do: state

  defp maybe_start_queued_response_after_steering(state), do: maybe_start_queued_response_task(state)

  defp native_response_steering_failure_close_detail(%{code: code})
       when code in ["upstream_request_failed", "upstream_stream_error", "stream_idle_timeout"],
       do: Adapter.close_detail(:upstream_connection_closed)

  defp native_response_steering_failure_close_detail(reason), do: Adapter.close_detail(reason)

  defp acknowledge_retired_response_task(state, pid) do
    case get_in(state, [:response_task_activities, pid]) do
      token when is_reference(token) ->
        _result = ActivityRegistry.acknowledge_retired_delivery(pid, token, name: response_task_activity_registry(state))
        :ok

      _none ->
        :ok
    end
  end

  defp complete_known_response_task(pid, result, state) do
    _trace =
      NativeCompactionTrace.emit(:finalization_finished, %{
        pid_role: :response_task,
        response_task_pid: pid,
        activity_token: get_in(state, [:response_task_activities, pid]),
        outcome: response_result_outcome(result)
      })

    state =
      state
      |> mark_response_task_result_ready(pid)
      |> put_response_task_cleanup_result(pid, result)

    cleanup_receipt = unacknowledged_delivery_cleanup_receipt(state, pid)
    {completion_source, _response_result} = socket_response_result(result)

    result =
      pid
      |> handle_response_done(result, state)
      |> maybe_schedule_response_delivery(pid, completion_source)
      |> maybe_record_unacknowledged_delivery(pid, cleanup_receipt)

    close_if_revoked_idle(result)
  end

  defp handle_response_done(pid, result, state) do
    case api_key_revocation_disposition(result) do
      {:revoked, disabling_epoch} ->
        # A durable refusal happens before dispatch, so the refused turn has no
        # terminal for the client and delivery would never be scheduled for it
        # on its own. Settling it here releases the parked task; otherwise it
        # would count as admitted work forever and hold the 1008 close open.
        state =
          state
          |> remove_tracked_response_task(pid)
          |> remove_native_turn_output(pid)
          |> finish_revoked_public_turn(pid)
          |> revoke_api_key(disabling_epoch)
          |> schedule_response_task_delivery(pid, :completed)

        {:ok, state}

      :other ->
        cond do
          active_public_turn?(state, pid) ->
            handle_public_response_done(pid, result, state)

          Adapter.public_responses_stream?(state) and not tracked_response_task?(state, pid) ->
            {:ok, state}

          true ->
            handle_non_public_response_done(pid, result, state)
        end
    end
  end

  defp finish_revoked_public_turn(state, pid) do
    if active_public_turn?(state, pid), do: finish_public_turn(state), else: state
  end

  # Every durable runtime-authorization refusal carries the epoch it refuses
  # at, which is what separates it from an ordinary turn failure. A key that
  # no longer exists, an expired key and a key on an inactive Pool latch
  # revocation exactly like pause and revoke, so a claim, replay-intent or
  # reservation refusal for them closes the socket after the drain instead of
  # answering with an error frame on a socket that stays open.
  @api_key_revocation_codes [
    :api_key_paused,
    :api_key_revoked,
    :api_key_inactive,
    :api_key_runtime_epoch_stale,
    :api_key_expired,
    :api_key_missing,
    :pool_inactive
  ]

  defp api_key_revocation_disposition({:socket_response_result, _source, result}),
    do: api_key_revocation_disposition(result)

  defp api_key_revocation_disposition({:response_task_result, result}),
    do: api_key_revocation_disposition(result)

  defp api_key_revocation_disposition({:response_task_failure, result}),
    do: api_key_revocation_disposition(result)

  defp api_key_revocation_disposition({:error, %{code: code, disabling_epoch: disabling_epoch}})
       when code in @api_key_revocation_codes and is_integer(disabling_epoch),
       do: {:revoked, disabling_epoch}

  defp api_key_revocation_disposition(_result), do: :other

  @impl WebSock
  def terminate(reason, state) do
    _result = WebsocketControlPath.run(:terminate, fn -> terminate_socket(reason, state) end)
    :ok
  after
    stop_local_session_lease_heartbeat(state)
  end

  defp terminate_socket(reason, state) do
    state = absorb_delivery_handoffs(state)
    :ok = record_written_error_frame_receipts(state)
    :ok = confirm_written_delivery_evidence(state)
    :ok = log_downstream_idle_timeout(reason, state)
    state = capture_downstream_idle_timeout(reason, state)

    _trace =
      NativeCompactionTrace.emit(:cleanup_finished, %{pid_role: :socket, outcome: :finished})

    state =
      state
      |> clear_pending_owner_handoff(:socket_closed)
      |> clear_public_response_context()

    log_closed_before_request_reservation(reason, state)

    state = arm_previsible_owner_replay(state, reason)

    {remaining_tasks, state} = await_response_task_cleanup_results(state)

    # An owner recovery may already have replaced the lease this socket still
    # carries; a detach with the old token is a silent no-op, so take the
    # replacement runtime from any unprocessed notification first.
    state = absorb_recovered_owner_runtime(state)

    if lane = Map.get(state, :native_response_steering) do
      if entry = Map.get(state, :native_response_steering_active) do
        key = {lane, entry.identity.request_id}
        outcome = native_terminal_delivery_outcome(key, entry.evidence)
        evidence = written_delivery_evidence(key, entry.evidence)
        _recorded = record_downstream_delivery_receipt(entry.identity, evidence, state, outcome)
        acknowledge_legacy_native_delivery(state, lane, entry.identity, outcome)
      end

      NativeResponseSteering.cancel(lane, :client_disconnected)
    end

    WebsocketControlPath.cleanup(fn ->
      cleanup_websocket_session(reason, state)
      record_settled_idle_attribution(state)
    end)

    cancel_abandoned_response_tasks(state, remaining_tasks)

    close_upstream_websocket_session(state)

    state = acknowledge_response_task_cleanup(state)
    remaining_tasks = remaining_tasks |> MapSet.reject(&ActivityRegistry.delivery_settling?(&1, name: response_task_activity_registry(state)))

    {remaining_tasks, state} =
      remaining_response_tasks_after_cleanup(state, reason, remaining_tasks)

    {remaining_tasks, state} = finish_settling_response_tasks(state, reason, remaining_tasks)

    {remaining_tasks, state} =
      await_response_tasks(state, reason, remaining_tasks, response_task_drain_ms(state))

    Enum.each(remaining_tasks, &ExecutionRegistry.mark_interruption(&1, "client_disconnected"))
    Enum.each(remaining_tasks, &Process.exit(&1, :kill))
    killed_tasks = remaining_tasks

    {remaining_tasks, state} =
      await_response_tasks(state, reason, remaining_tasks, response_task_drain_ms(state))

    :ok = interrupt_killed_terminal_pushed_tasks(state, killed_tasks)

    record_unreported_termination_receipts(state)

    await_response_task_registry_cleanup(
      state,
      Map.get(state, :tasks, MapSet.new()),
      remaining_tasks
    )

    :ok
  end

  # Bandit calls `terminate(:timeout, _)` only when its read timeout closed the
  # connection (1002). A turn still tracked then settles `client_disconnected`
  # like any lost client, so this line is the one witness that the server's idle
  # bound cut it: a client that never answered the keepalive pings, or a turn
  # that delivered nothing for the whole bound (findings#302).
  defp log_downstream_idle_timeout(:timeout, state) do
    case MapSet.size(Map.get(state, :tasks, MapSet.new())) do
      0 ->
        :ok

      tracked_tasks ->
        WebsocketConnectionLogger.log_downstream_idle_timeout(%{
          tracked_tasks: tracked_tasks,
          idle_timeout_ms: OperationalSettings.current().websocket_idle_timeout_ms,
          codex_session_id: codex_session_id(state)
        })
    end
  end

  defp log_downstream_idle_timeout(_reason, _state), do: :ok

  defp capture_downstream_idle_timeout(:timeout, state) do
    activity = if Map.get(state, :downstream_pong_observed?, false), do: "pong_observed", else: "unknown"

    state = Map.put(state, :idle_interruption_activity, activity)

    state =
      if is_pid(Map.get(state, :websocket_owner_pid)) do
        case WebsocketOwnerSession.capture_downstream_idle_timeout(state.websocket_owner_pid, state.websocket_owner_downstream, activity) do
          {result, %CodexPooler.Gateway.Websocket.OwnerCleanup{} = witness} ->
            log_idle_attribution_result(result)
            Map.put(state, :idle_interruption_owner_witness, witness)

          result ->
            log_idle_attribution_result(result)
            state
        end
      else
        state
      end

    if entry = Map.get(state, :native_response_steering_active) do
      key = {state.native_response_steering, entry.identity.request_id}

      unless pushed_terminal_evidence?(written_delivery_evidence(key, entry.evidence)) do
        NativeResponseSteering.capture_downstream_idle_timeout(state.native_response_steering, entry.identity, activity)
        |> log_idle_attribution_result()
      end
    end

    receipts =
      for pid <- Map.get(state, :tasks, MapSet.new()),
          not pushed_terminal_evidence?(written_delivery_evidence(pid, downstream_delivery_evidence(state, pid))),
          receipt = get_in(state, [:direct_cleanup_receipts, pid]) do
        receipt
      end

    Map.put(state, :idle_interruption_receipts, receipts)
  rescue
    _exception ->
      Logger.warning("websocket downstream idle timeout attribution unavailable")
      state
  catch
    :exit, _reason ->
      Logger.warning("websocket downstream idle timeout attribution unavailable")
      state
  end

  defp capture_downstream_idle_timeout(_reason, state), do: state

  defp record_settled_idle_attribution(%{idle_interruption_activity: activity} = state) do
    witnesses = Map.get(state, :idle_interruption_receipts, [])

    witnesses =
      case Map.get(state, :idle_interruption_owner_witness) do
        nil -> witnesses
        witness -> [witness | witnesses]
      end

    Enum.each(witnesses, fn witness ->
      DirectCleanup.record_settled_downstream_idle_timeout(witness, activity)
      |> log_idle_attribution_result()
    end)
  end

  defp record_settled_idle_attribution(_state), do: :ok

  defp log_idle_attribution_result({:error, _reason}), do: Logger.warning("websocket downstream idle timeout attribution unavailable")
  defp log_idle_attribution_result(_result), do: :ok

  # A client that loses the socket before any output resends the same request
  # on a new socket; Codex 0.156.0 does so after about 200 ms. The owner must
  # have armed the replay entitlement by then, or the resend meets the
  # predecessor still attached to this closing socket, is refused
  # `409 duplicate_turn` at the owner handoff, and the client falls back to a
  # new HTTP turn while the entitlement expires unredeemed (findings#232, row
  # 232-100). So the owner suspends a replay-active turn before the drain
  # below, which waits up to 250 ms for response tasks the suspension itself
  # releases; every other shape keeps the ordinary detach after the drain.
  defp arm_previsible_owner_replay(state, reason) do
    if owner_forwarded_socket?(state) and active_response_task?(state),
      do: state |> absorb_recovered_owner_runtime() |> detach_previsible_owner_downstream(reason),
      else: state
  end

  # A downstream the owner had accepted nothing of is detached and fenced right
  # away (`:detached`): the socket's task, still reserving or on its way to
  # submit, is then refused `client_disconnected` before any dispatch, and the
  # client's resend is admitted as the turn's successor instead of meeting that
  # task busy at the owner (findings#232 rows 232-171 and 232-175).
  defp detach_previsible_owner_downstream(state, reason) do
    case WebsocketControlPath.run(:terminate, fn -> Adapter.detach_previsible_owner_downstream(state, reason) end) do
      {:ok, :suspended} -> Map.put(state, :websocket_owner_replay_armed_before_drain?, true)
      {:ok, :detached} -> Map.put(state, :websocket_owner_detached_before_drain?, true)
      _not_suspended -> state
    end
  end

  defp cancel_abandoned_response_tasks(state, remaining_tasks) do
    unless owner_forwarded_socket?(state) do
      remaining_tasks
      |> Enum.reject(&authoritative_response_task_activity?(state, &1))
      |> cancel_response_tasks(:websocket_terminated)
    end

    :ok
  end

  defp remaining_response_tasks_after_cleanup(state, reason, remaining_tasks) do
    if owner_forwarded_socket?(state) do
      await_response_tasks(state, reason, remaining_tasks, owner_response_task_drain_ms(state))
    else
      await_response_tasks(state, reason, remaining_tasks, response_task_drain_ms(state))
    end
  end

  defp finish_settling_response_tasks(state, reason, tasks) do
    registry = response_task_activity_registry(state)

    deadline =
      Enum.reduce(tasks, System.monotonic_time(:millisecond), fn pid, deadline ->
        case ActivityRegistry.cancel_unless_settling(pid, :websocket_terminated, name: registry) do
          {:settling, settlement_deadline} -> max(deadline, settlement_deadline)
          :cancelled -> deadline
        end
      end)

    # Keep this socket's real write evidence until the task hands its result
    # back. The existing drain acknowledges and persists the receipt; dropping
    # the task here would retain accounting but lose resend authority.
    await_response_tasks(state, reason, tasks, max(deadline - System.monotonic_time(:millisecond), 0))
  end

  # Both post-cleanup drain budgets default to the module constants and can be
  # shortened per socket through the websocket transport options. They bound
  # a task that is still finishing; a task that reports done or is provably
  # detached ends the drain on that signal instead.
  defp owner_response_task_drain_ms(state) do
    transport_drain_ms(
      state,
      :websocket_owner_response_task_drain_ms,
      @post_cleanup_owner_response_task_drain_ms
    )
  end

  defp response_task_drain_ms(state) do
    transport_drain_ms(
      state,
      :websocket_response_task_drain_ms,
      @post_cleanup_response_task_drain_ms
    )
  end

  defp transport_drain_ms(%{opts: %RequestOptions{transport: transport}}, key, default)
       when is_map(transport) do
    case Map.get(transport, key) do
      drain_ms when is_integer(drain_ms) and drain_ms > 0 -> drain_ms
      _absent_or_invalid -> default
    end
  end

  defp transport_drain_ms(_state, _key, default), do: default

  # Owner recovery notifies the downstream socket before it re-submits the
  # parked request to the replacement owner. Consuming that notification here
  # keeps the socket's session, lease token, and downstream current so the
  # detach below reaches the replacement instead of failing as a stale owner.
  defp absorb_recovered_owner_runtime(state) do
    if owner_forwarded_socket?(state) do
      receive do
        {:websocket_owner_runtime_recovered, _correlation_id, _epoch, _runtime} = message ->
          state
          |> accept_recovered_owner_runtime(message)
          |> absorb_recovered_owner_runtime()
      after
        0 -> state
      end
    else
      state
    end
  end

  defp accept_recovered_owner_runtime(state, message) do
    case Adapter.accept_recovered_runtime(message, state) do
      {:ok, state} -> state
      :drop -> state
    end
  end

  # A recovery notification that arrives while the drain is already waiting
  # means the parked task moved to a replacement owner this socket never
  # detached from; detach it now so the owner settles the turn and the task
  # exits on that signal rather than on the drain timer.
  defp detach_recovered_owner_runtime(state, reason, message) do
    case Adapter.accept_recovered_runtime(message, state) do
      {:ok, state} ->
        _cleanup =
          WebsocketControlPath.cleanup(fn -> Adapter.cleanup_owner_session(state, reason) end)

        state

      :drop ->
        state
    end
  end

  # A tracked task that reports done during the drain is waiting only for its
  # delivery acknowledgement. The terminate-time acknowledgement was sent
  # before the callback returned and may have gone to the cancellation watcher
  # that has since handed off, so re-query the registry and acknowledge the
  # task itself once it is the authoritative recipient.
  defp acknowledge_drained_response_task(state, pid, result) do
    if tracked_response_task?(state, pid) do
      state = put_response_task_cleanup_result(state, pid, result)
      registry = response_task_activity_registry(state)

      case authoritative_delivery_target(state, pid, registry) do
        {:ok, token, ^pid} ->
          outcome = response_task_cleanup_outcome(state, pid, token, pid, registry)
          :ok = handoff_response_task_delivery(state, pid, pid, token, outcome, termination_receipt_outcome(state, pid, outcome))
          Map.update(state, :terminate_pending_receipts, MapSet.new(), &MapSet.delete(&1, pid))

        _watcher_or_unknown ->
          state
      end
    else
      state
    end
  end

  defp log_closed_before_request_reservation(
         reason,
         %{request_response_work_started?: false} = state
       ) do
    unless clean_pre_request_close_reason?(reason) do
      state
      |> Adapter.terminate_close_metadata()
      |> WebsocketConnectionLogger.log_closed_before_request_reservation(reason)
    end

    :ok
  end

  defp log_closed_before_request_reservation(_reason, _state), do: :ok

  defp clean_pre_request_close_reason?(:normal), do: true
  defp clean_pre_request_close_reason?(:shutdown), do: true
  defp clean_pre_request_close_reason?({:shutdown, _reason}), do: true
  defp clean_pre_request_close_reason?(_reason), do: false

  defp log_interrupt_failure({:ok, _result}, _state), do: :ok
  defp log_interrupt_failure(:ok, _state), do: :ok

  # No socket-close path can produce `:superseded_owner_cleanup`: only the
  # owner-scoped interrupt returns it, and it needs an owner cleanup witness in
  # the options, which only the owner detach and the owner itself bind; the
  # socket's own connection options never carry one. The owner detach logs
  # that outcome as routine (findings#225, row 225-85).
  defp log_interrupt_failure({:error, reason}, state) do
    Logger.warning(
      "websocket interrupt cleanup failed " <>
        "codex_session_id=#{codex_session_id(state)} " <>
        "failure_reason=#{failure_reason(reason)} cleanup_path=socket_close"
    )

    :ok
  end

  defp codex_session_id(%{codex_session: %{id: id}}) when is_binary(id), do: id
  defp codex_session_id(_state), do: "none"

  defp failure_reason({reason, _details}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason(%module{}), do: inspect(module)
  defp failure_reason(_reason), do: "unknown"

  defp put_socket_lifecycle_state(state) do
    state
    |> Map.put(:connection_started_at_monotonic_ms, System.monotonic_time(:millisecond))
    |> Map.put(:request_response_work_started?, false)
  end

  defp put_response_task_state(state) do
    state
    |> Map.put(:tasks, MapSet.new())
    |> Map.put(:task_monitors, %{})
    |> Map.put(:direct_cleanup_contexts, %{})
    |> Map.put(:direct_cleanup_receipts, %{})
    |> Map.put(:queued_response_payloads, :queue.new())
    |> Map.put(:public_response_task_pid, nil)
    |> Map.put(:public_response_stream_id, nil)
    |> Map.put(:public_responses_websocket_state, nil)
    |> Map.put(:public_turn_task_done?, false)
    |> Map.put(:public_turn_owner_complete?, false)
    |> Map.put(:public_owner_retarget_error?, false)
    |> Map.put(:public_turn_aborted?, false)
    |> Map.put(:public_turn_output_committed?, false)
    |> Map.put(:native_turn_output_task_pids, MapSet.new())
    |> Map.put(:response_task_activities, %{})
    |> Map.put(:response_task_delivery_scheduled, MapSet.new())
    |> Map.put(:response_task_delivery_recipients, %{})
    |> Map.put(:response_task_delivery_outcomes, %{})
    |> Map.put(:response_task_results_ready, MapSet.new())
    |> Map.put(:response_task_terminals_accepted, MapSet.new())
    |> Map.put(:response_task_completed_terminals, MapSet.new())
    |> Map.put(:response_task_compaction_collectors, MapSet.new())
    |> Map.put(:response_task_cleanup_results, %{})
    |> Map.put(:native_owner_terminal_delivered?, false)
    |> Map.put(:downstream_delivery_evidence, %{})
    |> Map.put(:websocket_owner_pending_handoff, nil)
    |> Map.put(:discarded_submission_terminals, [])
  end

  defp initialize_revocation_state(state) do
    with {:ok, state} <- initialize_api_key_revocation_state(state) do
      initialize_firewall_state(state)
    end
  end

  defp initialize_api_key_revocation_state(%{auth: %{pool: %{id: pool_id}, api_key: %{id: api_key_id}}} = state)
       when is_binary(pool_id) and is_binary(api_key_id) do
    case Events.subscribe_pool(pool_id, "pools") do
      :ok ->
        {:ok,
         state
         |> Map.put(:api_key_id, api_key_id)
         |> Map.put(:api_key_pool_id, pool_id)
         |> Map.put(:api_key_runtime_epoch, captured_api_key_epoch(state))
         |> Map.put(:api_key_revoked?, false)
         |> Map.put(:api_key_close_sent?, false)
         |> schedule_api_key_expiry_check(authenticated_api_key_expiry(state))}

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  defp initialize_api_key_revocation_state(state), do: {:stop, :api_key_identity_required, state}

  defp captured_api_key_epoch(%{
         opts: %{runtime: %{api_key_runtime_epoch: epoch}}
       })
       when is_integer(epoch) and epoch >= 0,
       do: epoch

  defp captured_api_key_epoch(%{auth: %{api_key: %{runtime_revocation_epoch: epoch}}})
       when is_integer(epoch) and epoch >= 0,
       do: epoch

  defp captured_api_key_epoch(_state), do: 0

  defp authenticated_api_key_expiry(%{auth: %{api_key: %{expires_at: %DateTime{} = expires_at}}}),
    do: expires_at

  defp authenticated_api_key_expiry(_state), do: nil

  defp initialize_firewall_state(state) do
    case InstanceSettingsCache.subscribe_applied() do
      :ok ->
        settings = InstanceSettings.current()

        state =
          state
          |> Map.put(:firewall_applied_version, settings.lock_version)
          |> Map.put(:firewall_revoked?, false)
          |> Map.put(:firewall_close_sent?, false)

        settings
        |> evaluate_firewall(state)
        |> close_if_revoked_idle()

      {:error, reason} ->
        {:stop, reason, state}
    end
  end

  defp handle_firewall_applied(_applied_version, %{firewall_revoked?: true} = state),
    do: {:ok, state}

  defp handle_firewall_applied(_applied_version, state) do
    InstanceSettings.current()
    |> evaluate_firewall(state)
    |> close_if_revoked_idle()
  end

  defp evaluate_firewall(settings, state) do
    operational_settings = OperationalSettings.from_instance_settings(settings)
    client_ip = firewall_client_ip(state)

    case Firewall.evaluate_client_ip(client_ip, operational_settings) do
      %{outcome: :allow} ->
        {:ok, put_firewall_watermark(state, settings.lock_version)}

      %{outcome: :deny} ->
        {:ok, revoke_firewall(state, settings.lock_version)}
    end
  end

  defp firewall_client_ip(%{firewall_client_ip: client_ip}), do: client_ip
  defp firewall_client_ip(%{opts: %{request_metadata: %{client_ip: client_ip}}}), do: client_ip
  defp firewall_client_ip(_state), do: nil

  defp revoke_firewall(%{firewall_revoked?: true} = state, _applied_version), do: state

  defp revoke_firewall(state, applied_version) do
    :ok = Firewall.observe_denial(Firewall.denied(:websocket_revoked), :runtime)

    state
    |> clear_pending_owner_handoff(:submission_expired)
    |> put_firewall_watermark(applied_version)
    |> Map.put(:firewall_revoked?, true)
    |> drop_queued_responses()
  end

  # Pause and revoke broadcast the newer runtime epoch they disable at, so that
  # event alone latches. Every other change that can make the key unusable
  # carries nothing the socket could decide from -- a delete keeps the key's
  # old status and epoch, an edited expiry changes neither, a rotation keeps
  # the key active while advancing the epoch this socket captured, and a Pool
  # change names no key -- so those events only prompt a reread of the durable
  # authorization, which stays the authority. Rotation is listed explicitly
  # because its status stays `active`: without the reread an idle socket
  # opened with the rotated, possibly leaked, secret would stay authorized
  # until its next frame (findings#204). Pool events that cannot disable the
  # Pool (a rename, a routing change) do not reread, so an ordinary Pool edit
  # does not make every open socket of that Pool query its key row.
  @api_key_reread_event_reasons ["api_key_deleted", "api_key_rotated", "api_key_updated"]
  @pool_reread_event_reasons ["pool_status_updated", "pool_deleted"]
  @active_pool_status "active"

  defp handle_pool_event(_reason, _payload, %{api_key_revoked?: true} = state), do: {:ok, state}

  defp handle_pool_event(
         _reason,
         %{
           "api_key_id" => api_key_id,
           "status" => status,
           "runtime_revocation_epoch" => event_epoch
         },
         %{api_key_id: api_key_id, api_key_runtime_epoch: captured_epoch} = state
       )
       when status in @api_key_disabling_statuses and is_integer(event_epoch) and
              event_epoch > captured_epoch do
    {:ok, revoke_api_key(state, event_epoch)}
  end

  defp handle_pool_event(reason, %{"api_key_id" => api_key_id}, %{api_key_id: api_key_id} = state)
       when reason in @api_key_reread_event_reasons,
       do: reread_api_key_authorization(state)

  defp handle_pool_event(
         _reason,
         %{"api_key_id" => api_key_id, "status" => status} = payload,
         %{api_key_id: api_key_id} = state
       )
       when status in @api_key_disabling_statuses do
    if Map.has_key?(payload, "runtime_revocation_epoch") do
      {:ok, state}
    else
      reread_api_key_authorization(state)
    end
  end

  defp handle_pool_event(reason, payload, state)
       when reason in @pool_reread_event_reasons and not is_map_key(payload, "api_key_id"),
       do: reread_api_key_authorization(state)

  defp handle_pool_event("pool_updated", %{"status" => status} = payload, state)
       when is_binary(status) and status != @active_pool_status and
              not is_map_key(payload, "api_key_id"),
       do: reread_api_key_authorization(state)

  defp handle_pool_event(_reason, _payload, state), do: {:ok, state}

  # An event or the expiry check only prompts this reread, while the socket may
  # be carrying admitted work that does not need the database at this instant.
  # A database error here therefore keeps the socket open and retries the
  # reread with backoff, instead of ending the connection and cancelling that
  # work. Nothing is authorized meanwhile, and the next client frame still
  # meets the per-frame check, which does not rescue. Only errors reaching or
  # querying PostgreSQL are retried; anything else is a defect and raises.
  @api_key_reread_retry_base_ms 1_000
  @api_key_reread_retry_max_ms 30_000

  defp reread_api_key_authorization(state) do
    {_authorization, state} = refresh_api_key_authorization(state)
    {:ok, clear_api_key_reread_retry(state)}
  rescue
    error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:ok, schedule_api_key_reread_retry(state, error)}
  end

  defp schedule_api_key_reread_retry(state, error) do
    attempt =
      case Map.get(state, :api_key_reread_retry) do
        %{attempt: previous_attempt} = previous_retry ->
          cancel_api_key_timer(previous_retry)
          previous_attempt + 1

        nil ->
          1
      end

    delay_ms = api_key_reread_retry_delay(attempt)
    token = make_ref()
    timer = Process.send_after(self(), {:api_key_reread_retry, token}, delay_ms)

    Logger.warning(
      "api key authorization reread failed; retrying " <>
        "reason=#{inspect(error.__struct__)} attempt=#{attempt} delay_ms=#{delay_ms}"
    )

    Map.put(state, :api_key_reread_retry, %{token: token, timer: timer, attempt: attempt})
  end

  # Doubles from the base up to the cap, with up to a quarter of jitter, so the
  # sockets of one Pool that all failed together do not retry together.
  defp api_key_reread_retry_delay(attempt) do
    delay_ms =
      min(
        @api_key_reread_retry_base_ms * Integer.pow(2, min(attempt - 1, 5)),
        @api_key_reread_retry_max_ms
      )

    delay_ms + :rand.uniform(div(delay_ms, 4) + 1) - 1
  end

  defp clear_api_key_reread_retry(state) do
    case Map.get(state, :api_key_reread_retry) do
      nil ->
        state

      retry ->
        cancel_api_key_timer(retry)
        Map.put(state, :api_key_reread_retry, nil)
    end
  end

  defp refresh_api_key_authorization(%{api_key_revoked?: true} = state),
    do: {:revoked, state}

  # `Repo.transact/1` hands back the function's own `{:ok, authorization}` or
  # rolls back to `{:error, disposition}`; it never nests them, and any other
  # return raises. So the success is matched exactly and every refusal revokes:
  # a disabled, stale, expired or missing key and an inactive Pool all close
  # the socket with the same 1008 after the drain. A refusal without a
  # disabling epoch latches at the epoch the socket captured.
  #
  # A database exception is deliberately not rescued here. On the per-frame
  # path it propagates out of the socket callback, the connection process exits
  # and the client sees the connection end, so nothing is authorized and no
  # frame is dispatched. Every frame this check admits needs the same database
  # next -- the claim, the reservation, the acknowledgement's own authorization
  # -- so answering a retryable error would only move the failure one step later
  # while keeping open a socket that cannot prove its key is still usable. A
  # reread that only an event or the expiry check prompted has no frame waiting
  # on it and retries instead (`reread_api_key_authorization/1`).
  defp refresh_api_key_authorization(%{api_key_id: api_key_id, api_key_runtime_epoch: captured_epoch} = state)
       when is_binary(api_key_id) and is_integer(captured_epoch) and captured_epoch >= 0 do
    case Repo.transact(fn ->
           Access.authorize_api_key_runtime_turn_for_read(api_key_id, captured_epoch)
         end) do
      {:ok, %{api_key: %APIKey{} = api_key, runtime_revocation_epoch: ^captured_epoch}} ->
        {:authorized, schedule_api_key_expiry_check(state, api_key.expires_at)}

      {:error, reason} ->
        {:revoked, revoke_api_key(state, revocation_epoch(reason, captured_epoch))}
    end
  end

  # `init/1` refuses to start a socket without an API-key identity
  # (`:api_key_identity_required`), so a live connection always reaches the
  # clause above. A state without the identity key is one built by hand to
  # exercise transport behaviour; a state that carries an identity this check
  # cannot use is refused rather than passed through.
  defp refresh_api_key_authorization(state) when not is_map_key(state, :api_key_id),
    do: {:authorized, state}

  defp refresh_api_key_authorization(state),
    do: {:revoked, revoke_api_key(state, Map.get(state, :api_key_runtime_epoch))}

  defp revocation_epoch(%{disabling_epoch: epoch}, _captured_epoch) when is_integer(epoch),
    do: epoch

  defp revocation_epoch(_reason, captured_epoch), do: captured_epoch

  # Expiry is a clock crossing rather than an edit, so no event announces it.
  # A socket whose key has an expiry asks the durable authorization again at
  # that instant, which closes an idle connection without waiting for a client
  # frame that may never come. The timer only decides when to ask: the reread
  # compares the expiry with the database clock and stays the authority, so a
  # node whose clock runs ahead of the database finds the key still usable and
  # asks again a little later, and an edited expiry re-arms the check from the
  # row the reread returns. The next frame alone would already be refused, but
  # waiting for it would keep an expired credential's connection, its owner
  # lease and its upstream websocket open for as long as the client stays quiet.
  #
  # A key with no expiry has no clock crossing to schedule against, and it used
  # to get no timer at all -- which made it the one key an idle socket could
  # hold past a change it never heard about. Events are the fast path, not the
  # authority: `LISTEN` delivers nothing while its connection is down, and
  # `Postgrex.Notifications` re-subscribes without replaying what was missed, so
  # a pause, rotation, delete or Pool change published inside that window is
  # simply gone. With no expiry and no frames, the socket then kept its owner
  # lease, its Codex session and its upstream websocket until the client spoke
  # again, which may be never (findings#204). The recheck therefore runs on
  # every socket, on the same cap, which bounds that exposure at one interval
  # instead of leaving it open. The next frame was always refused, so this is
  # not an authorization hole; it is a connection, a lease and an upstream
  # session held for a Pool the key has left.
  @api_key_expiry_recheck_floor_ms 1_000
  @api_key_expiry_check_max_delay_ms 3_600_000

  defp schedule_api_key_expiry_check(state, expires_at)
       when is_nil(expires_at) or is_struct(expires_at, DateTime) do
    case Map.get(state, :api_key_expiry_check) do
      %{expires_at: ^expires_at} ->
        state

      previous_check ->
        cancel_api_key_timer(previous_check)
        token = make_ref()

        timer =
          Process.send_after(
            self(),
            {:api_key_expiry_check, token},
            api_key_authorization_recheck_delay(expires_at)
          )

        Map.put(state, :api_key_expiry_check, %{
          token: token,
          timer: timer,
          expires_at: expires_at
        })
    end
  end

  defp cancel_api_key_timer(%{timer: timer}) when is_reference(timer) do
    _remaining = Process.cancel_timer(timer)
    :ok
  end

  defp cancel_api_key_timer(_check), do: :ok

  # A capped delay rereads when it fires and re-arms from the durable row, so
  # an expiry further ahead than one timer should wait still gets its check, and
  # a key with no expiry gets the cap alone.
  defp api_key_authorization_recheck_delay(%DateTime{} = expires_at) do
    case DateTime.diff(expires_at, DateTime.utc_now(), :millisecond) + 1 do
      remaining_ms when remaining_ms > 0 -> min(remaining_ms, jittered_recheck_delay())
      _already_passed -> @api_key_expiry_recheck_floor_ms
    end
  end

  defp api_key_authorization_recheck_delay(nil), do: jittered_recheck_delay()

  # Jitter subtracts, never adds, so the cap stays the worst case: a rollout
  # that reconnects a Pool's sockets together must not make them all reread in
  # the same instant an hour later.
  defp jittered_recheck_delay do
    @api_key_expiry_check_max_delay_ms -
      :rand.uniform(div(@api_key_expiry_check_max_delay_ms, 4) + 1) + 1
  end

  defp revoke_api_key(%{api_key_revoked?: true} = state, _disabling_epoch), do: state

  defp revoke_api_key(state, disabling_epoch) do
    state
    |> clear_pending_owner_handoff(:submission_expired)
    |> Map.put(:api_key_revoked?, true)
    |> Map.put(:api_key_disabling_epoch, disabling_epoch)
    |> drop_queued_responses()
  end

  defp put_firewall_watermark(state, current_version) do
    previous_version = Map.get(state, :firewall_applied_version, 0)
    Map.put(state, :firewall_applied_version, max(previous_version, current_version))
  end

  # Every `handle_in/2` and `handle_info/2` return already funnels through here,
  # which makes it the one boundary where a discard that happened deep inside a
  # `state -> state` pipeline can still reach the wire (findings#175). Answers
  # accumulate in socket state precisely because `abort_public_turn/2` and
  # `clear_pending_owner_handoff/3` cannot return a push from where they run.
  defp close_if_revoked_idle(result) do
    result
    |> retire_aborted_public_turn_result()
    |> flush_discarded_submissions()
    |> close_revoked_socket_result()
    |> close_upstream_closed_socket_result()
    |> close_owner_exited_socket_result()
  end

  defp retire_aborted_public_turn_result({:ok, state}),
    do: {:ok, maybe_retire_aborted_public_turn(state)}

  defp retire_aborted_public_turn_result({:push, frames, state}),
    do: {:push, frames, maybe_retire_aborted_public_turn(state)}

  defp retire_aborted_public_turn_result(result), do: result

  # Keep the aborted task as a tombstone while either its work or its owner
  # can still answer. Once both are gone, PID/binding checks reject their late
  # messages and the public socket can accept a new turn. Retirement must run
  # for both signal orders, including delivery completion after owner DOWN.
  defp maybe_retire_aborted_public_turn(state) do
    if public_owner_turn_open?(state) and public_turn_aborted?(state) and
         Adapter.owner_lost?(state) and not active_response_task?(state) do
      state = clear_finished_public_turn(state)

      if not socket_revoked?(state) and not :queue.is_empty(Map.get(state, :queued_response_payloads, :queue.new())),
        do: state |> maybe_recover_lost_owner() |> maybe_start_queued_response_task(),
        else: state
    else
      state
    end
  end

  defp flush_discarded_submissions({:ok, state}) do
    case take_discarded_submissions(state) do
      {[], state} -> {:ok, state}
      {frames, state} -> {:push, frames, state}
    end
  end

  defp flush_discarded_submissions({:push, messages, state}) do
    case take_discarded_submissions(state) do
      {[], state} -> {:push, messages, state}
      {frames, state} -> {:push, List.wrap(messages) ++ frames, state}
    end
  end

  # The answers ride out ahead of a close the site already decided on, so a
  # discarded frame keeps its terminal even when the socket is going away.
  defp flush_discarded_submissions({:stop, reason, close_detail, state}) do
    case take_discarded_submissions(state) do
      {[], state} -> {:stop, reason, close_detail, state}
      {frames, state} -> {:stop, reason, close_detail, frames, state}
    end
  end

  defp flush_discarded_submissions({:stop, reason, close_detail, messages, state}) do
    {frames, state} = take_discarded_submissions(state)
    {:stop, reason, close_detail, List.wrap(messages) ++ frames, state}
  end

  # The untouched state is returned verbatim when nothing was discarded: this
  # runs on every socket result, and rewriting the key unconditionally would
  # make every return differ from the state it was handed.
  defp take_discarded_submissions(state) do
    case Map.get(state, :discarded_submission_terminals, []) do
      [] -> {[], state}
      frames -> {frames, Map.put(state, :discarded_submission_terminals, [])}
    end
  end

  defp close_revoked_socket_result({:ok, state}) do
    if close_revoked_socket?(state) do
      {:stop, :normal, revocation_close_detail(state), mark_revocation_closed(state)}
    else
      {:ok, state}
    end
  end

  defp close_revoked_socket_result({:push, messages, state}) do
    if close_revoked_socket?(state) do
      {:stop, :normal, revocation_close_detail(state), List.wrap(messages), mark_revocation_closed(state)}
    else
      {:push, messages, state}
    end
  end

  defp close_revoked_socket_result({:stop, reason, close_detail, state}) do
    if close_revoked_socket?(state) do
      {:stop, :normal, revocation_close_detail(state), mark_revocation_closed(state)}
    else
      {:stop, reason, close_detail, state}
    end
  end

  defp close_revoked_socket_result({:stop, reason, close_detail, messages, state}) do
    if close_revoked_socket?(state) do
      {:stop, :normal, revocation_close_detail(state), List.wrap(messages), mark_revocation_closed(state)}
    else
      {:stop, reason, close_detail, messages, state}
    end
  end

  defp close_revoked_socket?(state) do
    socket_revoked?(state) and not revocation_close_sent?(state) and
      not revocation_drain_active?(state)
  end

  defp socket_revoked?(state) do
    Map.get(state, :firewall_revoked?, false) or Map.get(state, :api_key_revoked?, false)
  end

  defp revocation_close_sent?(state) do
    (Map.get(state, :firewall_revoked?, false) and
       Map.get(state, :firewall_close_sent?, false)) or
      (Map.get(state, :api_key_revoked?, false) and
         Map.get(state, :api_key_close_sent?, false))
  end

  defp revocation_drain_active?(state) do
    active_response_task?(state) or public_turn_open?(state)
  end

  defp revocation_close_detail(%{firewall_revoked?: true}), do: @firewall_close_detail
  defp revocation_close_detail(_state), do: @api_key_close_detail

  defp mark_revocation_closed(state) do
    state
    |> maybe_mark_firewall_closed()
    |> maybe_mark_api_key_closed()
  end

  defp maybe_mark_firewall_closed(%{firewall_revoked?: true} = state),
    do: Map.put(state, :firewall_close_sent?, true)

  defp maybe_mark_firewall_closed(state), do: state

  defp maybe_mark_api_key_closed(%{api_key_revoked?: true} = state),
    do: Map.put(state, :api_key_close_sent?, true)

  defp maybe_mark_api_key_closed(state), do: state

  # The upstream connection a native turn's response came from closed between
  # two requests (findings#270). A `previous_response_id` resolves only on the
  # connection that produced it, so an idle client that goes on anchoring on
  # that response meets `previous_response_not_found` on the next connection
  # and resends the whole request; a client connected to the provider sees the
  # provider's close and resends at once instead. Closing the idle socket gives
  # the client that same close. The socket latches the signal and closes
  # `1001` once idle; the latch is taken only when the client can hold an
  # anchor on this socket (its last pushed terminal completed a native
  # response, `last_completed_native_response`) and nothing newer than that
  # response is under way. Anything else keeps the socket open with one line
  # naming why (`skip_reason`).
  #
  # `signal` is `%{cause: atom, lifecycle_id: binary, generation: pos_integer}`
  # (other keys ignored); `forwarding` is `:off` for this socket's own session
  # signal and `:on` for the same facts relayed by a websocket owner. The
  # close itself happens in `close_upstream_closed_socket_result/1`, the last
  # stage of `close_if_revoked_idle/1`, so every path that can leave the
  # socket idle closes it: a caller runs the note and then the funnel.
  defp note_upstream_connection_closed(
         state,
         %{cause: cause, lifecycle_id: lifecycle_id, generation: generation} = signal,
         forwarding
       )
       when is_atom(cause) and is_binary(lifecycle_id) and is_integer(generation) and generation > 0 and
              forwarding in [:off, :on] do
    upstream_close = %{cause: cause, lifecycle_id: lifecycle_id, generation: generation, forwarding: forwarding}
    upstream_close = put_upstream_signal_close_detail(upstream_close, signal, state)

    cond do
      not CloseDiagnostics.anchor_invalidating_cause?(cause) ->
        state

      skip_reason = upstream_close_skip_reason(state) ->
        :ok = log_upstream_close_kept_open(state, upstream_close, skip_reason)
        state

      true ->
        Map.put(state, :upstream_close_pending, upstream_close)
    end
  end

  defp note_upstream_connection_closed(state, _signal, _forwarding), do: state

  defp put_upstream_signal_close_detail(upstream_close, signal, %{native_response_steering: lane}) when is_pid(lane) do
    case WebsocketOwnerContract.upstream_closed_signal(signal) do
      {:ok, %{steering_peer_close: {^lane, code, reason}}} -> Map.put(upstream_close, :close_detail, {code, reason})
      _other -> upstream_close
    end
  end

  defp put_upstream_signal_close_detail(upstream_close, _signal, _state), do: upstream_close

  # A client frame after the signal shows the client is still using the
  # socket: its request meets the fresh upstream connection as it did before
  # this close existed, and the socket stays open. A request anchored on the
  # closed connection's response is the exception (findings#270 row 270-302):
  # the continuation guard can only refuse it, so the close stays pending, the
  # request waits behind the settling turn, and the close takes its place.
  defp cancel_upstream_close(%{upstream_close_pending: %{} = upstream_close} = state, payload) do
    if closed_anchor_frame?(payload, state),
      do: state,
      else: drop_upstream_close(state, upstream_close, :client_frame)
  end

  defp cancel_upstream_close(state, _payload), do: state

  # The released client anchors only on the socket's last completed response
  # (`record_completed_native_response/3`), and the close is latched only while
  # that response is the socket's last: it came from the closed connection.
  defp closed_anchor_frame?(payload, state) when is_binary(payload) do
    case CodexPooler.JSON.decode(payload) do
      {:ok, %{} = decoded} -> closed_anchor_payload?(decoded, state)
      _not_an_object -> false
    end
  end

  defp closed_anchor_payload?(%{"previous_response_id" => response_id}, %{last_completed_native_response: %{response_digest: digest}})
       when is_binary(response_id) and response_id != "",
       do: NativeCodexTurnMetadata.response_id_digest(response_id) == digest

  defp closed_anchor_payload?(_payload, _state), do: false

  # Unchanged when nothing is latched: every socket result passes here, and
  # socket tests compare whole states. A stop passes through untouched, so a
  # revocation's 1008 always wins. A dropped close lets the queue move again:
  # the queue waits while a close is pending.
  defp close_upstream_closed_socket_result({:ok, %{upstream_close_pending: %{} = upstream_close} = state}) do
    case upstream_close_decision(state) do
      :wait -> {:ok, state}
      {:skip, skip_reason} -> {:ok, state |> drop_upstream_close(upstream_close, skip_reason) |> maybe_start_queued_response_task()}
      :close -> {:stop, :normal, Map.get(upstream_close, :close_detail, Adapter.close_detail(:upstream_connection_closed)), close_after_upstream_close(state, upstream_close)}
    end
  end

  defp close_upstream_closed_socket_result({:push, messages, %{upstream_close_pending: %{} = upstream_close} = state}) do
    case upstream_close_decision(state) do
      :wait ->
        {:push, messages, state}

      {:skip, skip_reason} ->
        {:push, messages, state |> drop_upstream_close(upstream_close, skip_reason) |> maybe_start_queued_response_task()}

      :close ->
        {:stop, :normal, Map.get(upstream_close, :close_detail, Adapter.close_detail(:upstream_connection_closed)), List.wrap(messages), close_after_upstream_close(state, upstream_close)}
    end
  end

  defp close_upstream_closed_socket_result(result), do: result

  # The socket's websocket owner exited without crashing (drained or stopped),
  # here or on another node (findings#276). Every response the client could
  # anchor on went with the owner's upstream connection, so a native socket
  # closes its client `1001` once idle, as for an upstream close, and the
  # released client sends its next request whole on a new socket, which takes
  # the session over. Before, the socket stayed open and every later request
  # met `503 owner_unavailable` until the client reconnected. The close is
  # latched when the owner's exit is seen and taken once idle; what the socket
  # is (public route, revoked key, pending handoff, active-turn reconnect) or a
  # queued frame keeps it open, as does a client frame that reaches the socket
  # first, and its next request takes the session over instead
  # (`maybe_recover_lost_owner/1`). A crashed owner closes the socket `1011`
  # at once, as it did; both closes log one line, every kept-open decision one
  # with its reason.
  defp note_owner_exit(state, owner) do
    if Adapter.owner_lost?(state) do
      owner_exit = %{reason_code: :owner_drained, owner: owner}

      case owner_exit_skip_reason(state) do
        nil ->
          Map.put(state, :owner_exit_close_pending, owner_exit)

        skip_reason ->
          :ok = log_owner_exit_kept_open(state, owner_exit, skip_reason)
          state
      end
    else
      state
    end
  end

  defp cancel_owner_exit_close(%{owner_exit_close_pending: %{} = owner_exit} = state),
    do: drop_owner_exit_close(state, owner_exit, :client_frame)

  defp cancel_owner_exit_close(state), do: state

  # Unchanged when nothing is latched, like the upstream-close stage.
  defp close_owner_exited_socket_result({:ok, %{owner_exit_close_pending: %{} = owner_exit} = state}) do
    case owner_exit_close_decision(state) do
      :wait -> {:ok, state}
      {:skip, skip_reason} -> {:ok, drop_owner_exit_close(state, owner_exit, skip_reason)}
      :close -> {:stop, :normal, Adapter.close_detail(:owner_drained), close_after_owner_exit(state, owner_exit)}
    end
  end

  defp close_owner_exited_socket_result({:push, messages, %{owner_exit_close_pending: %{} = owner_exit} = state}) do
    case owner_exit_close_decision(state) do
      :wait -> {:push, messages, state}
      {:skip, skip_reason} -> {:push, messages, drop_owner_exit_close(state, owner_exit, skip_reason)}
      :close -> {:stop, :normal, Adapter.close_detail(:owner_drained), List.wrap(messages), close_after_owner_exit(state, owner_exit)}
    end
  end

  defp close_owner_exited_socket_result(result), do: result

  defp owner_exit_close_decision(state) do
    cond do
      skip_reason = owner_exit_skip_reason(state) -> {:skip, skip_reason}
      upstream_close_idle?(state) -> :close
      true -> :wait
    end
  end

  defp owner_exit_skip_reason(state) do
    cond do
      skip_reason = upstream_close_socket_skip_reason(state) -> skip_reason
      not :queue.is_empty(Map.get(state, :queued_response_payloads, :queue.new())) -> :queued
      true -> nil
    end
  end

  defp drop_owner_exit_close(state, owner_exit, skip_reason) do
    :ok = log_owner_exit_kept_open(state, owner_exit, skip_reason)
    Map.delete(state, :owner_exit_close_pending)
  end

  defp close_after_owner_exit(state, owner_exit) do
    :ok = WebsocketConnectionLogger.log_downstream_closed_after_owner_exit(owner_exit_log_metadata(state, owner_exit))
    Map.delete(state, :owner_exit_close_pending)
  end

  defp log_owner_exit_kept_open(state, owner_exit, skip_reason) do
    state
    |> owner_exit_log_metadata(owner_exit)
    |> Map.put(:skip_reason, skip_reason)
    |> WebsocketConnectionLogger.log_downstream_kept_open_after_owner_exit()
  end

  defp owner_exit_log_metadata(state, owner_exit),
    do: %{reason_code: owner_exit.reason_code, owner: owner_exit.owner, codex_session_id: codex_session_id(state)}

  defp owner_location(%{codex_session: %{owner_instance_id: owner_instance_id}}) when is_binary(owner_instance_id),
    do: if(owner_instance_id == Atom.to_string(node()), do: :local, else: :remote)

  defp owner_location(_state), do: nil

  defp upstream_close_decision(state) do
    cond do
      skip_reason = upstream_close_skip_reason(state) -> {:skip, skip_reason}
      upstream_close_idle?(state) -> :close
      true -> :wait
    end
  end

  # The same conditions hold when the signal arrives and when the socket goes
  # idle, in this order: first what the socket is (its route, its key, its
  # owner), then what it is doing.
  defp upstream_close_skip_reason(state),
    do: upstream_close_socket_skip_reason(state) || upstream_close_work_skip_reason(state)

  defp upstream_close_socket_skip_reason(state) do
    cond do
      Adapter.public_responses_stream?(state) or is_pid(Map.get(state, :public_response_task_pid)) -> :public_route
      socket_revoked?(state) -> :revoked
      not is_nil(Map.get(state, :websocket_owner_pending_handoff)) -> :handoff
      Map.get(state, :websocket_owner_active_turn_reconnect?, false) == true -> :reconnect
      true -> nil
    end
  end

  # `busy`: a tracked task whose terminal the socket has not accepted is a
  # newer request (or one that failed before any terminal), while tasks whose
  # terminals were all accepted are turns that ended before the close and are
  # still settling, which the close waits for. `queued`: a request waits behind
  # them that the close would not replace, one not anchored on the closed
  # connection's response; the close takes the place of those that are.
  defp upstream_close_work_skip_reason(state) do
    tasks = Map.get(state, :tasks, MapSet.new())

    cond do
      is_map(Map.get(state, :native_response_steering_active)) -> :busy
      queued_request_outlives_close?(state) -> :queued
      not MapSet.subset?(tasks, Map.get(state, :response_task_terminals_accepted, MapSet.new())) -> :busy
      not is_map(Map.get(state, :last_completed_native_response)) -> :no_completed_response
      true -> nil
    end
  end

  defp queued_request_outlives_close?(state) do
    state
    |> Map.get(:queued_response_payloads, :queue.new())
    |> :queue.to_list()
    |> Enum.any?(&(not closed_anchor_request?(&1, state)))
  end

  defp closed_anchor_request?(%PreparedWebsocketFrame{payload: payload}, state), do: closed_anchor_payload?(payload, state)
  defp closed_anchor_request?(_entry, _state), do: false

  defp upstream_close_idle?(state) do
    MapSet.size(Map.get(state, :tasks, MapSet.new())) == 0 and
      map_size(Map.get(state, :direct_cleanup_contexts, %{})) == 0
  end

  defp drop_upstream_close(state, upstream_close, skip_reason) do
    :ok = log_upstream_close_kept_open(state, upstream_close, skip_reason)
    Map.delete(state, :upstream_close_pending)
  end

  # The requests still queued are anchored on the closed connection's response
  # (`queued_request_outlives_close?/1`): the close answers them, and the
  # client resends them whole on its next socket.
  defp close_after_upstream_close(state, upstream_close) do
    queued? = not :queue.is_empty(Map.get(state, :queued_response_payloads, :queue.new()))
    metadata = upstream_close_log_metadata(state, upstream_close)
    metadata = if queued?, do: Map.put(metadata, :queued_request, :closed_anchor), else: metadata
    :ok = WebsocketConnectionLogger.log_downstream_closed_after_upstream_close(metadata)

    state
    |> Map.delete(:upstream_close_pending)
    |> drop_queued_responses()
  end

  defp log_upstream_close_kept_open(state, upstream_close, skip_reason) do
    state
    |> upstream_close_log_metadata(upstream_close)
    |> Map.put(:skip_reason, skip_reason)
    |> WebsocketConnectionLogger.log_downstream_kept_open_after_upstream_close()
  end

  defp upstream_close_log_metadata(state, upstream_close) do
    %{
      reason_code: upstream_close.cause,
      lifecycle_id: upstream_close.lifecycle_id,
      generation: upstream_close.generation,
      forwarding: upstream_close.forwarding,
      codex_session_id: codex_session_id(state)
    }
  end

  defp handle_owner_frame(message, state) do
    state = bind_reconnect_owner_turn(message, state)

    case Adapter.accept_downstream_message(message, state) do
      {:ok, payload} -> handle_accepted_owner_payload(payload, state)
      :drop -> {:ok, state}
      {:error, _reason} -> {:ok, state}
    end
  end

  defp bind_reconnect_owner_turn(
         {:websocket_owner_frame, correlation_id, epoch, owner_turn_id, _payload},
         %{
           websocket_owner_active_turn_reconnect?: true,
           websocket_owner_downstream: %{correlation_id: correlation_id, epoch: epoch}
         } = state
       )
       when is_pid(owner_turn_id) do
    case Map.get(state, :websocket_owner_reconnect_turn_pid) do
      nil -> Map.put(state, :websocket_owner_reconnect_turn_pid, owner_turn_id)
      ^owner_turn_id -> state
      _stale_owner_turn_id -> state
    end
  end

  defp bind_reconnect_owner_turn(_message, state), do: state

  defp handle_accepted_owner_payload(payload, state) do
    if public_owner_turn_open?(state) do
      handle_public_owner_payload(payload, state)
    else
      handle_non_public_owner_payload(payload, state)
    end
  end

  defp handle_public_owner_payload(_payload, %{public_turn_aborted?: true} = state),
    do: {:ok, state}

  defp handle_public_owner_payload({:data, data}, %{public_turn_owner_complete?: true} = state) do
    if public_owner_attempt_reopenable?(state),
      do: state |> reopen_public_owner_attempt() |> then(&public_chunk_result(data, &1)),
      else: {:ok, state}
  end

  defp handle_public_owner_payload({:data, data}, state), do: public_chunk_result(data, state)

  defp handle_public_owner_payload(
         {:error, _reason, _payload} = error,
         %{public_turn_owner_complete?: true} = state
       ) do
    if public_owner_attempt_reopenable?(state),
      do: handle_public_owner_payload(error, reopen_public_owner_attempt(state)),
      else: {:ok, state}
  end

  defp handle_public_owner_payload({:error, :owner_drained, payload}, state) do
    log_failed_native_websocket_turn(state, Map.fetch!(state, :public_response_task_pid), payload)

    encoded = encode_public_error(payload, state)

    state =
      state
      |> record_public_downstream_terminal("error")
      |> Map.put(:websocket_owner_drain_observed?, true)
      |> abort_public_turn(:owner_drained)
      |> schedule_response_task_delivery(Map.get(state, :public_response_task_pid))

    {:push, {:text, encoded}, state}
  end

  defp handle_public_owner_payload({:error, :upstream_stream_error, payload}, state) do
    log_failed_native_websocket_turn(state, Map.fetch!(state, :public_response_task_pid), payload)

    if match?(
         %{terminal_latched?: true},
         Map.get(state, :public_responses_websocket_state)
       ) do
      {:ok, state}
    else
      {:push, {:text, encode_public_error(payload, state)}, record_public_downstream_terminal(state, "error")}
    end
  end

  # A generic owner error does not end the turn, but the client was sent an
  # `error` event: the turn's own error is not sent after it (findings#272).
  defp handle_public_owner_payload({:error, _reason, payload}, state) do
    {:push, {:text, encode_public_error(payload, state)}, Map.put(state, :public_owner_error_pushed?, true)}
  end

  defp handle_public_owner_payload(:complete, %{public_turn_owner_complete?: true} = state),
    do: {:ok, state}

  defp handle_public_owner_payload(:complete, state) do
    state
    |> Map.put(:public_turn_owner_complete?, true)
    |> Map.put(:websocket_owner_active_turn_reconnect?, false)
    |> maybe_finish_public_owner_turn()
  end

  defp handle_non_public_owner_payload({:data, data}, state) do
    state =
      case active_native_owner_turn_pid(state) do
        pid when is_pid(pid) ->
          state
          |> maybe_mark_active_native_owner_turn_output(data)
          |> count_downstream_frame(pid, data)
          |> maybe_accept_response_task_terminal(pid, data)
          |> maybe_schedule_accepted_response_task_delivery(pid)

        nil ->
          state
      end

    data
    |> Adapter.native_downstream_response_chunk(sole_account_check(state, active_native_owner_turn_pid(state)), usage_limit_originator(state))
    |> native_push(state)
  end

  # A draining owner tells its idle downstream too. The client has no request
  # in flight to fail: the released client reads such an event as the first
  # event of its next request and fails that request (findings#276). The drain
  # is noted for the owner's exit that follows, which closes the idle socket
  # (`note_owner_exit/2`), and nothing is sent.
  defp handle_non_public_owner_payload({:error, :owner_drained, payload}, state) do
    if active_native_owner_turn_pid(state) == nil,
      do: {:ok, Map.put(state, :websocket_owner_drain_observed?, true)},
      else: handle_drained_native_owner_turn(payload, state)
  end

  # An owner error on a native turn is that turn's terminal: the owner relays it
  # only when it settles the turn, right before `:complete`. At most one
  # terminal per turn reaches the client and the first wins: an owner error that
  # comes after the turn's terminal went out (the provider's, or an error the
  # socket authored) is logged and not sent, as the socket's own error is
  # (`native_turn_error_result/3`, findings#270 rows 270-325 and 270-345).
  defp handle_non_public_owner_payload({:error, reason, payload}, state) do
    case active_native_owner_turn_pid(state) do
      pid when is_pid(pid) ->
        evidence = downstream_delivery_evidence(state, pid)

        if pushed_terminal_evidence?(evidence) do
          log_turn_error_after_terminal(state, pid, evidence, reason)
          {:ok, state}
        else
          {:push, {:text, CodexPooler.JSON.encode!(client_error_event(payload, state))}, record_downstream_terminal(state, pid, "error")}
        end

      nil ->
        {:push, {:text, CodexPooler.JSON.encode!(client_error_event(payload, state))}, state}
    end
  end

  # The finalized delivery is resolved while the reconnect turn is still the
  # active one; the flag is cleared after it, and with it the reconnect turn's
  # pid stops naming the socket's active owner turn.
  defp handle_non_public_owner_payload(:complete, state) do
    state =
      state
      |> Map.put(:native_owner_terminal_delivered?, true)
      |> reset_owner_turn_output()
      |> maybe_schedule_finalized_owner_task_delivery()
      |> Map.put(:websocket_owner_active_turn_reconnect?, false)

    {:ok, state}
  end

  defp pending_compaction_task?(state, task, ref, source) do
    pending_compaction_socket_open?(state) and tracked_response_task?(state, task) and Process.alive?(task) and
      MapSet.member?(Map.get(state, :response_task_compaction_collectors, MapSet.new()), task) and
      not MapSet.member?(Map.get(state, :response_task_terminals_accepted, MapSet.new()), task) and
      not Map.has_key?(Map.get(state, :response_task_delivery_outcomes, %{}), task) and
      match?(%{ref: ^ref}, Map.get(Map.get(state, :direct_cleanup_contexts, %{}), task)) and
      pending_compaction_source?(state, source)
  end

  defp pending_compaction_socket_open?(state),
    do: not Adapter.public_responses_stream?(state) and not socket_revoked?(state) and not Map.get(state, :websocket_owner_drain_observed?, false)

  defp pending_compaction_source?(state, :direct), do: not owner_forwarded_socket?(state)

  defp pending_compaction_source?(%{websocket_owner_pid: owner, websocket_owner_downstream: %{epoch: epoch, correlation_id: correlation}}, {owner, correlation, epoch}), do: true
  defp pending_compaction_source?(_state, _source), do: false

  defp current_pending_receipt?(state, task, event),
    do: pending_receipt_matches?(Map.get(Map.get(state, :direct_cleanup_receipts, %{}), task), event)

  defp pending_receipt_matches?(%{request_id: request_id, attempt_id: attempt_id}, %{request_id: request_id, attempt_id: attempt_id}), do: true
  defp pending_receipt_matches?(%{attempt_id: _attempt_id}, _event), do: false
  defp pending_receipt_matches?(%{request_id: request_id}, %{request_id: request_id}), do: true
  defp pending_receipt_matches?(nil, _event), do: true
  defp pending_receipt_matches?(_receipt, _event), do: false

  defp reset_pending_compaction_attempt(state, task, receipt) do
    case Map.get(Map.get(state, :native_compaction_pending, %{}), task) do
      %{event: event} ->
        if pending_receipt_matches?(receipt, event), do: state, else: Map.update!(state, :native_compaction_pending, &Map.delete(&1, task))

      nil ->
        state
    end
  end

  defp valid_pending_event?(%{request_id: request_id, attempt_id: attempt_id, upstream_pid: upstream, token: token, sequence: sequence, remaining_ms: remaining}) do
    is_binary(request_id) and is_binary(attempt_id) and is_pid(upstream) and is_reference(token) and is_integer(sequence) and sequence > 0 and is_integer(remaining) and remaining > 0
  end

  defp valid_pending_event?(_event), do: false

  defp fresh_pending_event?(nil, _event), do: true
  defp fresh_pending_event?(%{event: %{token: token, request_id: request_id, attempt_id: attempt_id, upstream_pid: upstream, sequence: previous}}, %{token: token, request_id: request_id, attempt_id: attempt_id, upstream_pid: upstream, sequence: sequence}), do: sequence > previous
  defp fresh_pending_event?(_previous, _event), do: false

  defp send_pending_compaction_probe(_task, %{source: :direct, challenge: challenge, event: event}) do
    send(event.upstream_pid, {:compaction_pending_probe, self(), challenge, event.token, event.request_id, event.attempt_id, event.sequence})
  end

  defp send_pending_compaction_probe(task, %{source: {owner, _correlation, _epoch} = source, ref: ref, challenge: challenge, event: event}) do
    send(owner, {:owner_compaction_pending_probe, task, ref, source, event, challenge, self()})
  end

  # A provider frame the native client never receives (the served account's
  # `codex.rate_limits`, `Adapter.native_downstream_response_chunk/2`) is an
  # internal control: the bookkeeping before it left the turn's latches,
  # delivery evidence and terminal as they were, and nothing goes out.
  defp native_push(:drop, state), do: {:ok, state}
  defp native_push(frame, state) when is_binary(frame), do: {:push, {:text, frame}, state}

  defp handle_drained_native_owner_turn(payload, state) do
    maybe_log_failed_native_websocket_turn(state, tracked_response_task_pid(state), payload)

    state =
      state
      |> record_downstream_terminal(tracked_response_task_pid(state), "error")
      |> Map.put(:websocket_owner_drain_observed?, true)
      |> cancel_tracked_response_tasks(:owner_drained)
      |> reset_owner_turn_output()
      |> schedule_active_response_task_delivery()

    {:push, {:text, CodexPooler.JSON.encode!(Adapter.websocket_error(payload))}, state}
  end

  defp maybe_schedule_finalized_owner_task_delivery(state) do
    case active_native_owner_turn_pid(state) do
      pid when is_pid(pid) ->
        if response_task_result_ready?(state, pid) do
          schedule_response_task_delivery(state, pid, :completed)
        else
          state
        end

      nil ->
        state
    end
  end

  defp public_chunk_result(data, state) do
    turn_state =
      Map.get(state, :public_responses_websocket_state) ||
        Adapter.public_responses_turn_state(Map.get(state, :public_response_stream_id))

    case Adapter.downstream_response_chunk(data, turn_state) do
      {:push, normalized, turn_state} ->
        state =
          state
          |> put_public_turn_state(turn_state)
          |> maybe_mark_public_turn_output_committed(data)
          |> count_public_downstream_frame(data)
          |> record_public_downstream_terminal(pushed_public_terminal_class(normalized, data))
          |> record_public_downstream_end_turn(normalized, data)
          |> maybe_mark_public_pushed_terminal(normalized, data)

        {:push, {:text, normalized}, state}

      {:drop, turn_state} ->
        {:ok, put_public_turn_state(state, turn_state)}

      {:error, reason, turn_state} ->
        state =
          state
          |> put_public_turn_state(turn_state)
          |> Map.put(:public_turn_output_committed?, true)
          |> record_public_downstream_terminal("error")

        {:push, {:text, encode_public_error(reason, state)}, state}
    end
  end

  defp put_public_turn_state(state, turn_state) do
    Map.put(state, :public_responses_websocket_state, turn_state)
  end

  defp handle_public_response_done(pid, result, state) do
    state = remove_tracked_response_task(state, pid)
    {completion_source, result} = socket_response_result(result)

    cond do
      public_turn_aborted?(state) ->
        {:ok, state}

      Map.get(state, :public_owner_retarget_error?, false) ->
        handle_public_retarget_error_done(pid, result, state)

      owner_completion_pending?(completion_source, state) ->
        handle_public_owner_response_done(result, state)

      match?({:response_task_failure, {:error, _reason}}, result) ->
        {:response_task_failure, {:error, reason}} = result
        public_turn_error_result(state, pid, {:unlogged, reason})

      match?({:response_task_result, {:error, _reason}}, result) ->
        {:response_task_result, {:error, reason}} = result
        public_turn_error_result(state, pid, {:log, reason})

      match?({:error, _reason}, result) ->
        {:error, reason} = result
        public_turn_error_result(state, pid, {:log, reason})

      true ->
        {:ok, finish_public_turn(state)}
    end
  end

  # A public turn's own error is its terminal only while the client holds no
  # terminal of that turn, the rule the owner-forwarded path already applies
  # (`put_public_owner_turn_error/2`). An SDK that keeps the socket for its
  # next response would otherwise read an error after the turn's
  # `response.completed`, a task that failed in its settlement for instance
  # (findings#270 row 270-346). The failure is logged and recorded on the
  # rows; nothing more is sent.
  defp public_turn_error_result(state, pid, {logging, reason}) do
    if logging == :log, do: log_failed_native_websocket_turn(state, pid, reason)

    if public_turn_terminal_sent?(state) do
      log_turn_error_after_terminal(state, pid, downstream_delivery_evidence(state, pid), reason)
      {:ok, finish_public_turn(state)}
    else
      payload = encode_public_error(reason, state)
      {:push, {:text, payload}, state |> record_downstream_terminal(pid, "error") |> finish_public_turn()}
    end
  end

  defp socket_response_result({:socket_response_result, completion_source, result})
       when completion_source in [:local_complete, :control_complete, :owner_completion_pending],
       do: {completion_source, result}

  defp socket_response_result(result), do: {:legacy, result}

  defp owner_completion_pending?(:owner_completion_pending, _state), do: true
  defp owner_completion_pending?(:legacy, state), do: owner_forwarded_socket?(state)
  defp owner_completion_pending?(:local_complete, _state), do: false
  defp owner_completion_pending?(:control_complete, _state), do: false

  defp handle_public_owner_response_done(result, state) do
    if not Map.get(state, :public_turn_owner_complete?, false) and owner_liveness_error?(result) do
      reason = owner_liveness_error(result)

      # The fifth abort-shaped drop site, and the last one that answered nothing
      # (findings#183). The close it already decided on stays: the active turn
      # is the owner's to settle and the socket must not fabricate a terminal
      # for it. The turns still waiting in the queue are different — they were
      # submitted by a client that is still holding a per-`stream_id` promise,
      # and a close names the connection, not which of those turns died. The
      # answers ride out ahead of the close through
      # `flush_discarded_submissions/1`, which already has the stop clause.
      state =
        state
        |> discard_queued_responses(reason)
        |> finish_public_turn()

      {:stop, :normal, Adapter.close_detail(reason), state}
    else
      state
      |> Map.put(:public_turn_task_done?, true)
      |> put_public_owner_turn_error(result)
      |> maybe_finish_public_owner_turn()
    end
  end

  defp handle_non_public_response_done(pid, :ok, state) do
    state =
      state
      |> remove_tracked_response_task(pid)
      |> remove_native_turn_output(pid)
      |> maybe_start_queued_response_task()

    {:ok, state}
  end

  defp handle_non_public_response_done(
         pid,
         {:socket_response_result, _completion_source, result},
         state
       ) do
    handle_non_public_response_done(pid, result, state)
  end

  defp handle_non_public_response_done(
         pid,
         {:error, _reason},
         %{websocket_owner_drain_observed?: true} = state
       ) do
    state =
      state
      |> remove_tracked_response_task(pid)
      |> remove_native_turn_output(pid)
      |> maybe_start_queued_response_task()

    {:ok, state}
  end

  defp handle_non_public_response_done(pid, {:response_task_failure, {:error, reason}}, state) do
    native_turn_error_result(state, pid, reason)
  end

  defp handle_non_public_response_done(pid, {:response_task_result, {:error, %{native_websocket_disposition: :size_recovery} = reason}}, state),
    do: handle_non_public_response_done(pid, {:error, reason}, state)

  # Only the confirmed preclaim denial can mint this internal disposition.
  # Mark stopping before acknowledging delivery: acknowledgment normally starts
  # queued work, which must not run while the socket instructs an HTTP retry.
  defp handle_non_public_response_done(pid, {:error, %{native_websocket_disposition: :size_recovery} = reason}, state) do
    message = {:text, CodexPooler.JSON.encode!(client_error_event(reason, state))}

    state =
      state
      |> Map.put(:socket_stopped?, true)
      |> record_downstream_terminal(pid, "error")
      |> remove_tracked_response_task(pid)
      |> remove_native_turn_output(pid)
      |> drop_queued_responses()

    {:stop, :normal, {1011, "upstream websocket message limit"}, [message], state}
  end

  defp handle_non_public_response_done(pid, {:response_task_result, {:error, reason}}, state) do
    log_failed_native_websocket_turn(state, pid, reason)
    native_turn_error_result(state, pid, reason)
  end

  defp handle_non_public_response_done(pid, {:error, reason}, state) do
    log_failed_native_websocket_turn(state, pid, reason)
    native_turn_error_result(state, pid, reason)
  end

  defp handle_non_public_response_done(pid, _result, state) do
    state =
      state
      |> remove_tracked_response_task(pid)
      |> remove_native_turn_output(pid)
      |> maybe_start_queued_response_task()

    {:ok, state}
  end

  # The socket authors its own error for a failed native turn only while the
  # client holds no terminal of that turn. Once one was pushed (the provider's
  # `response.completed` or `response.failed`, an owner-relayed error, an error
  # the socket authored), the failure is logged and recorded on the turn's rows
  # and nothing more is sent. The released client reads the socket only while
  # a request is in flight: a frame after the turn's terminal waits there and
  # is read as the first event of the client's next request, which then fails
  # (a status-500 `error` becomes an HTTP error for that request, findings#276),
  # and the client retries it with the full history on a new connection. That
  # includes a provider success terminal followed by a settlement failure,
  # which used to get its error frame on the premise that the client would
  # resend the turn (5d375fdc4); the released client does not resend a turn
  # whose completion it read (findings#270 row 270-325).
  defp native_turn_error_result(state, pid, reason) do
    evidence = downstream_delivery_evidence(state, pid)

    if pushed_terminal_evidence?(evidence), do: log_turn_error_after_terminal(state, pid, evidence, reason)

    state =
      state
      |> record_downstream_terminal(pid, "error")
      |> remove_tracked_response_task(pid)
      |> remove_native_turn_output(pid)
      |> maybe_start_queued_response_task()

    if pushed_terminal_evidence?(evidence) do
      {:ok, state}
    else
      {:push, {:text, CodexPooler.JSON.encode!(client_error_event(reason, state))}, state}
    end
  end

  # Metadata only: the request, the terminal class the client holds and the
  # failure's code. A raising task's own line carries the exception.
  defp log_turn_error_after_terminal(state, pid, evidence, reason) do
    Logger.info(
      "websocket turn error not sent after its terminal " <>
        "request_id=#{DiagnosticTaxonomy.safe_correlator(Adapter.request_id(response_task_opts(state, pid)))} " <>
        "codex_session_id=#{codex_session_id(state)} " <>
        "terminal_class=#{evidence.terminal_class || "none"} " <>
        "error_code=#{DiagnosticTaxonomy.reason_code(reason) || "none"}"
    )
  end

  defp maybe_finish_public_owner_turn(state) do
    cond do
      not Map.get(state, :public_turn_task_done?, false) or not Map.get(state, :public_turn_owner_complete?, false) or public_turn_aborted?(state) ->
        {:ok, state}

      error = Map.get(state, :public_owner_turn_error) ->
        push_public_owner_turn_error(state, error)

      true ->
        {:ok, finish_public_turn(state)}
    end
  end

  # The owner settles an interruption that showed the client nothing without
  # an error of its own (its output-commit probe answered `false`), expecting
  # a retry that no longer comes once the request reached the provider, so a
  # public turn whose task then failed would end with no terminal at all
  # (findings#272). The error is kept when the task finishes, and only when
  # the client has no terminal of this turn yet; the socket sends it once the
  # owner's leg is complete too, as it does with owner forwarding off.
  defp put_public_owner_turn_error(state, result) do
    case public_owner_turn_error(result) do
      {:ok, error} ->
        if public_turn_terminal_sent?(state), do: state, else: Map.put(state, :public_owner_turn_error, error)

      :none ->
        state
    end
  end

  defp public_owner_turn_error({:response_task_result, {:error, reason}}), do: {:ok, {:log, reason}}
  defp public_owner_turn_error({:error, reason}), do: {:ok, {:log, reason}}
  defp public_owner_turn_error({:response_task_failure, {:error, reason}}), do: {:ok, {:unlogged, reason}}
  defp public_owner_turn_error(_result), do: :none

  defp public_turn_terminal_sent?(state) do
    pid = Map.get(state, :public_response_task_pid)

    Map.get(state, :public_owner_error_pushed?, false) or
      match?(%{terminal_latched?: true}, Map.get(state, :public_responses_websocket_state)) or
      MapSet.member?(Map.get(state, :public_pushed_terminals, MapSet.new()), pid) or
      (is_pid(pid) and is_binary(downstream_delivery_evidence(state, pid).terminal_class))
  end

  defp push_public_owner_turn_error(state, {logging, reason}) do
    pid = Map.fetch!(state, :public_response_task_pid)
    if logging == :log, do: log_failed_native_websocket_turn(state, pid, reason)
    payload = encode_public_error(reason, state)
    {:push, {:text, payload}, state |> record_downstream_terminal(pid, "error") |> finish_public_turn()}
  end

  # A public turn's task can submit more than one attempt to the owner: a
  # pre-output refusal fails over to the next candidate inside the same turn.
  # The owner completes each attempt (`:complete`), so while that task has not
  # finished, anything the owner sends after a `:complete` belongs to the
  # task's next attempt; the owner's messages reach the socket in the order it
  # sent them. A turn whose task is done and whose owner leg completed is
  # finished at once (`maybe_finish_public_owner_turn/1`), so an open turn with
  # a completed leg always has its task running. Keeping the leg closed dropped
  # the next attempt's frames, so a failover the sibling served never reached
  # the client, and ignored its output-commit probe, so the owner held a
  # refused attempt's result until the probe timed out (findings#206 rows
  # 206-598, 206-599).
  defp maybe_reopen_public_owner_attempt(state) do
    if Map.get(state, :public_turn_owner_complete?, false) and public_owner_attempt_reopenable?(state),
      do: reopen_public_owner_attempt(state),
      else: state
  end

  defp public_owner_attempt_reopenable?(state),
    do: public_owner_turn_open?(state) and not public_turn_aborted?(state)

  defp reopen_public_owner_attempt(state), do: Map.put(state, :public_turn_owner_complete?, false)

  defp finish_public_turn(state) do
    state
    |> clear_finished_public_turn()
    |> maybe_start_queued_response_task()
  end

  defp clear_finished_public_turn(state) do
    task_pid = Map.get(state, :public_response_task_pid)

    state
    |> Map.drop([:public_owner_turn_error, :public_owner_error_pushed?])
    |> Map.put(:public_response_task_pid, nil)
    |> clear_public_response_context()
    |> Map.put(:public_turn_task_done?, false)
    |> Map.put(:public_turn_owner_complete?, false)
    |> Map.put(:public_owner_retarget_error?, false)
    |> Map.put(:public_turn_aborted?, false)
    |> Map.put(:public_turn_output_committed?, false)
    |> schedule_response_task_delivery(task_pid)
  end

  defp active_public_turn?(state, pid) when is_pid(pid) do
    Adapter.public_responses_stream?(state) and Map.get(state, :public_response_task_pid) == pid
  end

  defp active_public_task_monitor?(state, pid, ref)
       when is_pid(pid) and is_reference(ref) do
    active_public_turn?(state, pid) and
      Map.get(Map.get(state, :task_monitors, %{}), pid) == ref
  end

  defp unfinished_native_task_monitor?(state, pid, ref) do
    not Adapter.public_responses_stream?(state) and not socket_revoked?(state) and tracked_response_task?(state, pid) and
      Map.get(Map.get(state, :task_monitors, %{}), pid) == ref and
      not response_task_result_ready?(state, pid) and not response_task_terminal_accepted?(state, pid) and
      not MapSet.member?(Map.get(state, :response_task_compaction_collectors, MapSet.new()), pid)
  end

  defp public_owner_turn_open?(state) do
    Adapter.public_responses_stream?(state) and owner_forwarded_socket?(state) and
      public_turn_open?(state)
  end

  defp public_turn_aborted?(state), do: Map.get(state, :public_turn_aborted?, false)

  defp abort_public_turn(state, reason) do
    state
    |> Map.put(:public_turn_aborted?, true)
    |> Map.put(:public_turn_output_committed?, false)
    |> discard_queued_responses(reason)
    |> clear_public_response_context()
    |> cancel_tracked_response_tasks(reason)
  end

  # A lost owner can no longer answer the public turn's task, so its task is
  # cancelled. An owner that completed the turn's leg before it went away
  # (it sends `:complete` in the same callback as the task's reply, then may
  # stop, as it does after its upstream connection process exited) already
  # answered: that task is settling the owner's result, and cancelling it
  # there aborted the settlement transaction (findings#273).
  defp maybe_abort_public_owner_turn(state, reason) do
    if public_owner_turn_open?(state) and not public_turn_aborted?(state) and
         not Map.get(state, :public_turn_owner_complete?, false) do
      abort_public_turn(state, reason)
    else
      state
    end
  end

  defp init_error(reason, state, started_at) do
    case api_key_revocation_disposition({:error, reason}) do
      {:revoked, _disabling_epoch} ->
        {:stop, :normal, @api_key_close_detail, state}

      :other ->
        log_init_failed_before_request_reservation(reason, state, started_at)

        if Adapter.owner_error?(reason) do
          {:stop, :normal, Adapter.close_detail(reason), state}
        else
          {:stop, reason, state}
        end
    end
  end

  defp log_init_failed_before_request_reservation(reason, state, started_at) do
    state
    |> Adapter.init_failure_metadata(started_at)
    |> WebsocketConnectionLogger.log_init_failed_before_request_reservation(reason)
  end

  defp start_response_task(parent, payload, state) do
    direct_ref = make_ref()

    ResponseTask.start(
      parent,
      response_task_activity_kind(payload, state),
      fn task_pid ->
        safe_run_response(
          parent,
          payload,
          put_direct_context(state, task_pid, direct_ref, parent),
          task_pid
        )
      end,
      fn task_pid, reason ->
        cancel_response_task_activity(
          put_direct_context(state, task_pid, direct_ref, parent),
          task_pid,
          reason
        )
      end,
      Keyword.put(
        Map.get(state, :response_task_start_options, []),
        :direct_cleanup_ref,
        direct_ref
      )
    )
    |> case do
      {:ok, pid} -> {:ok, pid, direct_ref}
    end
  end

  defp prepare_and_dispatch_response(_payload, %{firewall_revoked?: true} = state),
    do: {:ok, state}

  defp prepare_and_dispatch_response(payload, state) do
    _trace = NativeCompactionTrace.enroll(:socket, self())
    state = maybe_recover_lost_owner(state)
    original_public_context = public_response_context(state)

    submission_state =
      if Adapter.public_responses_stream?(state),
        do: clear_public_response_context(state),
        else: state

    case prepare_response_payload(payload, submission_state) do
      {:ok, payload, prepared_state} ->
        dispatch_prepared_payload(payload, prepared_state, original_public_context)

      {:error, reason, failed_state} ->
        reject_submission_preserving_active_turn(reason, failed_state, original_public_context)
    end
  end

  defp dispatch_prepared_payload(payload, prepared_state, original_public_context) do
    case prepare_dispatchable_response(payload, prepared_state) do
      {:ok, prepared} ->
        prepared = put_prepared_public_context(prepared, prepared_state)

        dispatch_prepared_response(
          prepared,
          restore_public_response_context(prepared_state, original_public_context)
        )

      {:error, reason, failed_state} ->
        reject_submission_preserving_active_turn(reason, failed_state, original_public_context)
    end
  end

  # Validation belongs to the new submission. Its error uses only that
  # submission's accepted stream id; the active turn keeps its own sequence.
  defp reject_submission_preserving_active_turn(reason, state, original_public_context) do
    case reject_prepared_response(reason, state) do
      {kind, _, _, _} = result when kind == :stop ->
        result

      {kind, _, _, _, _} = result when kind == :stop ->
        result

      result ->
        map_socket_result_state(
          result,
          &restore_active_public_context(&1, original_public_context)
        )
    end
  end

  defp restore_active_public_context(state, original_public_context) do
    if public_turn_open?(state) and not socket_revoked?(state),
      do: restore_public_response_context(state, original_public_context),
      else: state
  end

  defp prepare_dispatchable_response(payload, prepared_state) do
    with {:ok, prepared} <- prepare_websocket_frame(payload, prepared_state),
         {:ok, prepared} <-
           reserve_native_compaction_admission(prepared, payload, prepared_state) do
      _trace = NativeCompactionTrace.emit(:prepared_frame, %{pid_role: :socket})
      {:ok, prepared}
    else
      {:error, reason} -> {:error, reason, prepared_state}
    end
  end

  defp prepare_websocket_frame(payload, state) do
    parent = self()
    decoded = WebsocketCodec.decode_payload(payload)

    opts =
      state
      |> Adapter.response_options(true, nil)
      |> RequestOptions.capture_api_key_runtime_epoch(Map.get(state, :auth))
      |> maybe_put_native_turn_metadata(decoded)
      |> put_last_completed_native_response(state)
      |> put_native_turn_progress(decoded, state)

    Websocket.prepare_websocket_response(
      payload,
      opts,
      fn data -> send(parent, {:codex_response_chunk, self(), data}) end
    )
  end

  defp put_last_completed_native_response(%RequestOptions{} = options, %{last_completed_native_response: %{} = record}),
    do: %{options | extra: Map.put(options.extra, :socket_last_completed_native_response, Map.delete(record, :progress))}

  defp put_last_completed_native_response(%RequestOptions{} = options, _state), do: options

  # The full-history progress digest of this frame, when the socket can know it
  # (`NativeTurnContinuation.websocket_frame_progress/2`). Only the 32-byte
  # digest leaves the socket: the reservation records it on the row, and the
  # claim of a later request of the same turn is compared against it on any
  # socket or transport (findings#206 row 206-412). Its position beside it (the
  # pivot's digest and a count) orders it against that request, so only a frame
  # further along the turn is re-keyed (row 206-423).
  defp put_native_turn_progress(%RequestOptions{} = options, decoded, state) do
    with {:ok, payload} <- decoded,
         {:ok, progress} <- native_turn_frame_progress(payload, options, state) do
      extra =
        options.extra
        |> Map.put(:native_turn_progress, NativeTurnContinuation.progress_digest(progress))
        |> Map.put(:native_turn_position, NativeTurnContinuation.progress_position(progress))

      %{options | extra: extra}
    else
      _unknown -> options
    end
  end

  # Only a model request of a turn carries its turn's progress forward: a
  # compaction's response replaces the history, and the client sends full
  # history after it. The frame's context window counts as its pivot after a
  # local compaction (findings#282).
  defp native_turn_frame_progress(payload, %RequestOptions{} = options, state) do
    if NativeTurnContinuation.request_kind(payload, options) == "turn" do
      window = NativeTurnContinuation.window_number(payload, options)
      NativeTurnContinuation.websocket_frame_progress(payload, Map.get(state, :last_completed_native_response), window)
    else
      :unknown
    end
  end

  defp maybe_put_native_turn_metadata(%RequestOptions{} = options, decoded) do
    with {:ok, payload} <- decoded,
         true <- canonical_native_turn_metadata?(payload),
         {:ok, metadata} <-
           NativeCodexTurnMetadata.parse(payload, native_metadata_scope(payload, options)),
         true <- compaction_authority_metadata?(metadata) do
      RequestOptions.put_payload_context(options, native_codex_turn_metadata: metadata)
    else
      _missing_or_invalid -> options
    end
  end

  # The metadata's semantic turn key feeds the native compaction admission
  # binding, which is checked against the frame's continuity key. Since the
  # duplicate-turn claim is scoped on the client thread (findings#250) that key
  # is derived under the thread scope, so the metadata must use the same scope:
  # the session id alone made every incremental mid-turn compaction of a client
  # that names its thread fail `binding_mismatch` (findings#225, row 225-90).
  defp native_metadata_scope(payload, %RequestOptions{} = options) do
    WebsocketCodec.native_turn_claim_scope(payload, options) || options.continuity.codex_session.id
  end

  defp reserve_native_compaction_admission(
         %PreparedWebsocketFrame{variant: variant} = prepared,
         raw_payload,
         state
       )
       when variant in [:native_response_create, :prewarm] do
    with {:ok, payload} <- WebsocketCodec.decode_payload(raw_payload),
         true <- canonical_native_turn_metadata?(payload),
         {:ok, metadata} <-
           NativeCodexTurnMetadata.parse(
             payload,
             native_metadata_scope(payload, prepared.request_options)
           ) do
      case metadata.request_kind do
        :prewarm ->
          log_native_prewarm_admission(prepared)
          {:ok, prepared}

        :memory ->
          reason = native_memory_websocket_error()
          log_native_metadata_rejection(prepared, raw_payload, reason)
          {:error, reason}

        _native_turn ->
          reserve_native_compaction_phase(prepared, payload, metadata, state)
      end
    else
      false ->
        {:ok, prepared}

      {:error, %{code: _code} = reason} ->
        log_native_metadata_rejection(prepared, raw_payload, reason)
        {:error, reason}

      {:error, _owner_reason} ->
        {:ok, prepared}
    end
  end

  defp reserve_native_compaction_admission(
         %PreparedWebsocketFrame{} = prepared,
         _payload,
         _state
       ),
       do: {:ok, prepared}

  defp log_native_metadata_rejection(prepared, raw_payload, reason) do
    request_kind_class =
      case WebsocketCodec.decode_payload(raw_payload) do
        {:ok, payload} -> native_metadata_request_kind_class(payload)
        _invalid -> :missing
      end

    Logger.warning(
      "native websocket turn metadata rejected " <>
        "route_class=proxy_websocket " <>
        "frame_class=#{native_metadata_frame_class(prepared)} " <>
        "request_kind_class=#{request_kind_class} " <>
        "rejection_class=#{NativeCodexTurnMetadata.rejection_class(reason)}"
    )

    :ok
  end

  defp log_native_prewarm_admission(prepared) do
    Logger.info(
      "native websocket prewarm admitted " <>
        "route_class=proxy_websocket " <>
        "frame_class=#{native_metadata_frame_class(prepared)} " <>
        "request_kind_class=prewarm compaction_authority=absent"
    )

    :ok
  end

  defp native_metadata_frame_class(%PreparedWebsocketFrame{variant: :prewarm}), do: :prewarm

  defp native_metadata_frame_class(%PreparedWebsocketFrame{variant: :native_response_create}),
    do: :response_create

  defp native_metadata_frame_class(_prepared), do: :other

  defp native_metadata_request_kind_class(%{
         "client_metadata" => %{"x-codex-turn-metadata" => canonical}
       }) do
    with {:ok, metadata} <- decode_native_metadata_for_class(canonical),
         request_kind when request_kind in ["turn", "prewarm", "compaction", "memory"] <-
           Map.get(metadata, "request_kind") do
      String.to_existing_atom(request_kind)
    else
      _unknown -> :unsupported
    end
  end

  defp native_metadata_request_kind_class(_payload), do: :missing

  defp decode_native_metadata_for_class(value) when is_map(value), do: {:ok, value}

  defp decode_native_metadata_for_class(value) when is_binary(value) do
    case CodexPooler.JSON.decode(value) do
      {:ok, metadata} when is_map(metadata) -> {:ok, metadata}
      _invalid -> :error
    end
  end

  defp decode_native_metadata_for_class(_value), do: :error

  defp native_memory_websocket_error do
    %{
      status: 400,
      code: "invalid_request",
      message: "native Codex turn metadata is invalid",
      param: "client_metadata.x-codex-turn-metadata.request_kind",
      native_metadata_rejection_class: :unsupported_request_kind
    }
  end

  defp reserve_native_compaction_phase(prepared, payload, metadata, state) do
    case native_compaction_phase(metadata, payload, prepared.request_options) do
      phase when phase in [:compact, :final] ->
        reserve_known_native_compaction_phase(prepared, metadata, phase, state)

      nil ->
        {:ok, prepared}
    end
  end

  defp compaction_authority_metadata?(%NativeCodexTurnMetadata{
         window_id_digest: window_digest,
         context_window_id_digest: context_digest
       }) do
    is_binary(window_digest) and is_binary(context_digest)
  end

  defp reserve_known_native_compaction_phase(prepared, metadata, phase, state) do
    control_ref = make_ref()

    _trace =
      NativeCompactionTrace.emit(:capability_reserve_started, %{
        phase: phase,
        control_ref: control_ref,
        semantic_turn_key: metadata.semantic_turn_key,
        window_number: metadata.window_number,
        pid_role: :socket,
        socket_pid: self()
      })

    case reserve_owner_capability(prepared, metadata, phase, control_ref, state) do
      {:ok, prepared} ->
        trace_reserve_finished(metadata, phase, control_ref, :ok)
        {:ok, prepared}

      {:error, {:owner_unavailable, cause}} ->
        trace_reserve_finished(metadata, phase, control_ref, :queued)
        maybe_defer_native_compaction(prepared, metadata, phase, control_ref, cause, state)

      {:error, reason} ->
        trace_reserve_finished(metadata, phase, control_ref, {:error, reason})
        {:error, reason}
    end
  end

  defp trace_reserve_finished(metadata, phase, control_ref, result) do
    NativeCompactionTrace.emit(:capability_reserve_finished, %{
      phase: phase,
      control_ref: control_ref,
      semantic_turn_key: metadata.semantic_turn_key,
      window_number: metadata.window_number,
      pid_role: :socket,
      socket_pid: self(),
      outcome: trace_outcome(result),
      reason: trace_reason(result)
    })
  end

  defp trace_outcome({:error, _reason}), do: :error
  defp trace_outcome(outcome), do: outcome
  defp trace_reason({:error, reason}), do: reason
  defp trace_reason(_outcome), do: nil

  defp maybe_defer_native_compaction(prepared, metadata, phase, control_ref, cause, state) do
    cond do
      active_response_task?(state) ->
        {:ok, defer_native_compaction_reservation(prepared, metadata, phase, control_ref, cause)}

      phase == :compact ->
        refuse_unadmitted_native_compaction(metadata, cause, state)

      true ->
        {:ok, prepared}
    end
  end

  # An incremental compaction the owner granted no admission can never be
  # confirmed: it used to be dispatched anyway, the provider served and billed
  # it, the confirmation was refused `missing_confirmation_provenance`, and the
  # compaction kept its turn's claim, so every resend of the client met
  # `409 duplicate_turn` and the client paid again over HTTPS (findings#206
  # rows 206-288/206-289). It is answered like a deferred reservation that
  # failed at dequeue, with the retryable `503 owner_unavailable`, before
  # anything is claimed, recorded or sent. The released client drops the
  # connection after the error and retries with its full history, which needs
  # no admission. A final turn without an admission still runs as an ordinary
  # turn.
  defp refuse_unadmitted_native_compaction(metadata, cause, state) do
    refusal = owner_error(:owner_unavailable)
    log_native_compaction_refusal(state, refusal, metadata, :compact, cause, :arrival)
    {:error, refusal}
  end

  # The refusal line of the socket's three routes: on arrival (nothing
  # tracked), at dequeue behind a tracked task, or on the active-turn reconnect
  # route from the cause the frame met on arrival. The deferral routes used to
  # log only the info-level replay rejection, with no cause, next to the
  # generic failed-turn warning, so a query for this line undercounted the
  # refusals decided after a deferral (findings#206 row 206-394). The runtime
  # writes the same line for its own route (`NativeCompactionRefusalLog`).
  defp log_native_compaction_refusal(state, refusal, metadata, reservation_phase, cause, decided_at) do
    NativeCompactionRefusalLog.warn(%{
      refusal: refusal,
      metadata: metadata,
      reservation_phase: reservation_phase,
      cause: cause,
      decided_at: decided_at,
      topology: if(owner_forwarded_socket?(state), do: :forwarded, else: :direct),
      codex_session_id: codex_session_id(state)
    })
  end

  # Why no admission was granted, for the refusal line: the owner's own reason,
  # or `no_admission` when nothing was armed for this socket.
  defp reservation_unavailable_cause({:error, reason}) when is_atom(reason), do: reason
  defp reservation_unavailable_cause({:ok, nil}), do: :no_admission
  defp reservation_unavailable_cause(nil), do: :no_admission
  defp reservation_unavailable_cause(_other), do: :unexpected_result

  defp canonical_native_turn_metadata?(%{
         "client_metadata" => %{"x-codex-turn-metadata" => _metadata}
       }),
       do: true

  defp canonical_native_turn_metadata?(_payload), do: false

  defp native_compaction_phase(
         %NativeCodexTurnMetadata{request_kind: :compaction},
         _payload,
         %RequestOptions{payload_context: %{compaction_input_mode: :incremental}}
       ),
       do: :compact

  defp native_compaction_phase(
         %NativeCodexTurnMetadata{request_kind: :turn},
         %{"input" => input},
         %RequestOptions{}
       )
       when is_list(input) do
    if Enum.any?(
         input,
         &match?(%{"type" => type} when type in ["compaction", "compaction_summary"], &1)
       ),
       do: :final
  end

  defp native_compaction_phase(%NativeCodexTurnMetadata{}, _payload, %RequestOptions{}), do: nil

  defp reserve_owner_capability(prepared, metadata, phase, control_ref, state) do
    prepared = put_standalone_compact_authority(prepared, metadata, state)

    if owner_forwarded_socket?(state) do
      reserve_forwarded_owner_capability(prepared, metadata, phase, control_ref)
    else
      reserve_direct_owner_capability(prepared, metadata, phase, control_ref, state)
    end
  end

  defp put_standalone_compact_authority(
         prepared,
         %NativeCodexTurnMetadata{
           request_kind: :compaction,
           compaction: %NativeCodexTurnMetadata.Compaction{
             trigger: :manual,
             phase: :standalone_turn,
             implementation: :responses_compaction_v2
           }
         },
         state
       ) do
    options = prepared.request_options
    anchor = Map.get(prepared.payload, "previous_response_id")
    session = options.continuity.codex_session

    resolved =
      if is_binary(anchor),
        do:
          SessionContinuity.previous_response_session_id(
            state.auth,
            anchor
          )

    valid =
      not is_nil(resolved) and not is_nil(session) and
        resolved == session.id

    %{
      prepared
      | request_options: %{
          options
          | extra: Map.put(options.extra, :standalone_compact_resolved_anchor?, valid)
        }
    }
  end

  defp put_standalone_compact_authority(prepared, _metadata, _state), do: prepared

  defp reserve_direct_owner_capability(prepared, metadata, phase, control_ref, state) do
    owner = Map.get(state, :upstream_websocket_session)

    with {:ok, snapshot} <- UpstreamWebsocketSession.compaction_reservation_snapshot(owner),
         lifecycle = Map.take(snapshot, [:lifecycle_id, :generation]),
         binding =
           native_compaction_binding(
             metadata,
             prepared,
             phase,
             lifecycle,
             %NativeCompactionAdmission.Topology.Direct{},
             prepared_serving_mode(prepared, snapshot.serving_mode),
             prepared_anchor_digest(prepared),
             final_compaction_item_digest(prepared.payload, phase)
           ),
         {:ok, capability} <-
           UpstreamWebsocketSession.reserve_compaction(
             owner,
             phase,
             binding,
             control_ref,
             System.system_time(:millisecond)
           ) do
      put_owner_capability(prepared, capability, {:direct, owner}, lifecycle)
    else
      {:error, :compaction_item_mismatch} -> {:error, invalid_compaction_binding_error()}
      unavailable -> {:error, {:owner_unavailable, reservation_unavailable_cause(unavailable)}}
    end
  end

  defp reserve_forwarded_owner_capability(prepared, metadata, phase, control_ref) do
    owner = prepared.request_options.transport.websocket_owner
    downstream = Map.take(owner.downstream, [:pid, :epoch, :correlation_id])

    with {:ok, snapshot_control} <- owner_admission_control(:snapshot, downstream),
         {:ok, %NativeCompactionAdmission{binding: previous_binding}} <-
           WebsocketOwnerForwarder.admission_control(
             owner.session,
             owner.lease_token,
             snapshot_control,
             owner.forwarder_opts
           ),
         %NativeCompactionAdmission.Binding{} = previous_binding <- previous_binding,
         topology <-
           WebsocketOwnerAdmissionControlV1.forwarded_topology(
             owner.owner_instance_id,
             owner.lease_token,
             owner.downstream_epoch
           ),
         lifecycle = %{
           lifecycle_id: previous_binding.lifecycle_id,
           generation: previous_binding.generation
         },
         binding =
           native_compaction_binding(
             metadata,
             prepared,
             phase,
             lifecycle,
             topology,
             prepared_serving_mode(prepared, previous_binding.serving_mode),
             prepared_anchor_digest(prepared),
             final_compaction_item_digest(prepared.payload, phase)
           ),
         {:ok, reserve_control} <-
           owner_admission_control(:reserve, downstream,
             binding: binding,
             phase: phase,
             control_ref: control_ref,
             now_ms: System.system_time(:millisecond)
           ),
         {:ok, %NativeCompactionAdmission.Capability{} = capability} <-
           WebsocketOwnerForwarder.admission_control(
             owner.session,
             owner.lease_token,
             reserve_control,
             owner.forwarder_opts
           ) do
      owner_ref =
        {:forwarded, owner.session, owner.lease_token, downstream, owner.forwarder_opts}

      put_owner_capability(prepared, capability, owner_ref, lifecycle)
    else
      {:error, :compaction_item_mismatch} -> {:error, invalid_compaction_binding_error()}
      unavailable -> {:error, {:owner_unavailable, reservation_unavailable_cause(unavailable)}}
    end
  end

  defp invalid_compaction_binding_error do
    %{
      status: 409,
      code: "invalid_runtime_admission",
      message: "websocket compaction admission binding is invalid"
    }
  end

  defp owner_admission_control(action, downstream, updates \\ []) do
    WebsocketOwnerAdmissionControlV1.new(
      %{
        version: 1,
        action: action,
        downstream: downstream,
        binding: nil,
        phase: nil,
        control_ref: nil,
        capability: nil,
        disposition: nil,
        success?: nil,
        compaction_item_digest: nil,
        confirmation: nil,
        first_compact_collection: nil,
        expires_at_ms: nil,
        now_ms: nil
      }
      |> Map.merge(Map.new(updates))
    )
  end

  defp native_compaction_binding(
         metadata,
         prepared,
         phase,
         lifecycle,
         topology,
         serving_mode,
         previous_response_digest,
         compaction_item_digest
       ) do
    %NativeCompactionAdmission.Binding{
      semantic_turn_key: metadata.semantic_turn_key,
      window_digest: metadata.window_id_digest,
      context_digest: metadata.context_window_id_digest,
      window_number: metadata.window_number,
      compaction_item_digest: compaction_item_digest,
      previous_response_digest: previous_response_digest,
      serving_mode: serving_mode,
      topology: topology,
      lifecycle_id: lifecycle.lifecycle_id,
      generation: lifecycle.generation,
      standalone_resolved_anchor?: Map.get(prepared.request_options.extra, :standalone_compact_resolved_anchor?, false),
      pre_turn_continuation?: pre_turn_continuation?(metadata, phase, previous_response_digest)
    }
  end

  # The released client's pre-turn compaction: anchored, incremental, and
  # declaring `phase: pre_turn`. The owner decides whether its anchor is the
  # response the admission was armed for (findings#206 row 206-304).
  defp pre_turn_continuation?(
         %NativeCodexTurnMetadata{request_kind: :compaction, compaction: %NativeCodexTurnMetadata.Compaction{phase: :pre_turn}},
         :compact,
         previous_response_digest
       )
       when is_binary(previous_response_digest),
       do: true

  defp pre_turn_continuation?(_metadata, _phase, _previous_response_digest), do: false

  defp prepared_serving_mode(prepared, pending_owner_mode) do
    case prepared.request_options.routing.model_serving_mode do
      nil -> pending_owner_mode
      "full" -> :full
      "lite" -> :lite
    end
  end

  defp final_compaction_item_digest(%{"input" => input}, :final) when is_list(input) do
    case Enum.filter(
           input,
           &match?(%{"type" => type} when type in ["compaction", "compaction_summary"], &1)
         ) do
      [%{"encrypted_content" => content} = item]
      when is_binary(content) and byte_size(content) > 0 ->
        normalized = CompactionTrigger.normalize_native_item(item)

        if String.trim(content) == "" do
          nil
        else
          NativeCodexTurnMetadata.compaction_item_digest(normalized)
        end

      _missing_multiple_or_malformed ->
        nil
    end
  end

  defp final_compaction_item_digest(_payload, _phase), do: nil

  defp prepared_anchor_digest(prepared) do
    case Map.get(prepared.payload, "previous_response_id") do
      value when is_binary(value) -> NativeCodexTurnMetadata.response_id_digest(value)
      _ -> nil
    end
  end

  defp put_owner_capability(prepared, capability, owner, lifecycle) do
    with {:ok, admission} <-
           RequestOptions.NativeCompactionAdmission.new(capability, owner, lifecycle) do
      _trace =
        NativeCompactionTrace.emit_capability(:capability_reserved, capability, %{
          pid_role: :socket,
          branch: owner_branch(owner)
        })

      WebsocketCodec.attach_native_compaction_admission(prepared, admission)
    end
  end

  defp owner_branch({:direct, _owner}), do: :direct_owner

  defp owner_branch({:forwarded, _session, _lease_token, _downstream, _opts}),
    do: :forwarded_owner

  # Only a full trace reads it; the arguments of a trace call are evaluated in
  # every mode, and a request frame can be tens of megabytes.
  defp decode_trace_frame(text) when is_binary(text) do
    with :full <- NativeCompactionTrace.mode(),
         {:ok, decoded} <- CodexPooler.JSON.decode(text) do
      decoded
    else
      _off_or_not_json -> :not_json
    end
  end

  # `cause` is why the owner granted no admission when the frame arrived. The
  # queue route asks again at dequeue; the active-turn reconnect route cannot
  # queue, so it decides from this cause.
  defp defer_native_compaction_reservation(prepared, metadata, phase, control_ref, cause) do
    request_options = %{
      prepared.request_options
      | native_compaction_reservation: %{
          metadata: metadata,
          phase: phase,
          control_ref: control_ref,
          cause: cause
        }
    }

    %{prepared | request_options: request_options}
  end

  defp dispatch_prepared_response(%PreparedWebsocketFrame{} = prepared, state) do
    cond do
      prepared.variant == :prewarm ->
        {:ok, start_tracked_response_task(prepared, state)}

      owner_forwarded_socket?(state) and active_response_task?(state) and
          not Map.get(state, :websocket_owner_active_turn_reconnect?, false) ->
        {:ok, queue_prepared_response(state, prepared)}

      owner_forwarded_socket?(state) and pending_native_compaction_deferral?(prepared) ->
        dispatch_or_reject_deferred_native_compaction(prepared, state)

      owner_forwarded_socket?(state) ->
        dispatch_owner_prepared_response(prepared, state)

      true ->
        {:ok, start_or_queue_prepared_response(prepared, state)}
    end
  end

  # The deferral means "the owner granted no compaction admission; ask again
  # once the active turn drains". Only the dequeue route can wait, so the
  # owner-forwarded reconnect route, which must not queue because it is
  # reattaching to an owner with a live turn, decides with the dequeue's rule
  # from the cause the reservation met on arrival. A final turn whose owner
  # answered without an admission is dispatched as the ordinary turn, exactly
  # as it is when no task is tracked and nothing is deferred; it used to be
  # refused 503 here, so the released client's next turn after an interrupt in
  # a compacted session was served or refused depending on whether the new
  # socket's prewarm task had reported yet (findings#206 row 206-339). An owner
  # that could not be asked at all and an incremental compaction keep the
  # retryable `503 owner_unavailable` the dequeue answers for the identical
  # condition; this route used to answer `400 invalid_request` (findings#168).
  defp dispatch_or_reject_deferred_native_compaction(
         %PreparedWebsocketFrame{request_options: %RequestOptions{native_compaction_reservation: %{phase: phase, cause: cause}}} = prepared,
         state
       ) do
    if unadmitted_final_runs_as_ordinary?(phase, cause, state) do
      prepared
      |> clear_native_compaction_deferral()
      |> dispatch_owner_prepared_response(state)
    else
      reject_deferred_native_compaction(prepared, state)
    end
  end

  defp clear_native_compaction_deferral(%PreparedWebsocketFrame{} = prepared),
    do: %{prepared | request_options: %{prepared.request_options | native_compaction_reservation: nil}}

  defp reject_deferred_native_compaction(
         %PreparedWebsocketFrame{request_options: %RequestOptions{native_compaction_reservation: %{metadata: metadata, phase: phase, cause: cause}}},
         state
       ) do
    refusal = owner_error(:owner_unavailable)
    log_replay_rejection(state, :owner_unavailable, :native_compaction_deferral, refusal)
    log_native_compaction_refusal(state, refusal, metadata, phase, cause, :reconnect)
    reject_prepared_response(refusal, state)
  end

  defp pending_native_compaction_deferral?(%PreparedWebsocketFrame{
         request_options: %RequestOptions{native_compaction_reservation: %{}}
       }),
       do: true

  defp pending_native_compaction_deferral?(%PreparedWebsocketFrame{}), do: false

  defp dispatch_owner_prepared_response(
         %PreparedWebsocketFrame{
           variant: :native_response_create,
           semantic_turn_key: semantic_turn_key
         } = prepared,
         state
       )
       when is_binary(semantic_turn_key) and byte_size(semantic_turn_key) == 32 do
    if WebsocketCodec.replay_eligible?(prepared) do
      state = take_over_inherited_owner_turn(state, semantic_turn_key)

      with {:ok, intent} <- Service.prepare_replay_intent(state.auth, prepared),
           {:ok, prepared} <- rebind_replay_claim(prepared, intent) do
        dispatch_replay_intent(prepared, state, intent)
      else
        {:error, :rebind_failed} -> reject_owner_preflight(:owner_busy, state)
        {:error, reason} -> reject_prepared_response(reason, state)
      end
    else
      legacy_owner_preflight(prepared, state, semantic_turn_key)
    end
  end

  defp dispatch_owner_prepared_response(%PreparedWebsocketFrame{} = prepared, state) do
    if Map.get(state, :websocket_owner_active_turn_reconnect?, false) or
         is_map(Map.get(state, :websocket_owner_pending_handoff)) do
      reject_owner_preflight(:owner_busy, state)
    else
      {:ok, start_or_queue_prepared_response(prepared, state)}
    end
  end

  # This socket attached while the owner still ran a turn it inherited, and
  # sends a request of its own: the released client dropped the previous socket
  # in the middle of that turn and has moved on (a full-history resend of the
  # same turn, or its next turn). Every such request met a refusal until the
  # client closed this socket too, which cancelled the inherited turn, and its
  # retry on a third socket was then served (findings#206 rows 206-359 and
  # 206-362). The owner now cancels a visible inherited turn here as that close
  # would, the predecessor settles, and the request is judged against settled
  # state. An owner that refuses or predates the take-over leaves everything as
  # it was, and the request meets the refusal it always met. A pre-visible
  # inherited turn is not taken over when a replay serves its same-turn resend;
  # one no replay serves (a native compaction) is, when the socket it came from
  # had already closed (findings#206 row 206-436). The wait covers this
  # request's own semantic turn too, which is the one a resend of that turn
  # carries even when the owner could not key the turn it cancelled.
  defp take_over_inherited_owner_turn(state, semantic_turn_key) do
    if Map.get(state, :websocket_owner_active_turn_reconnect?, false) and
         not is_map(Map.get(state, :websocket_owner_pending_handoff)) do
      case Adapter.take_over_inherited_owner_turn(state, semantic_turn_key) do
        :not_taken_over ->
          state

        outcome ->
          log_reconnect_disposition(state, inherited_take_over_disposition(outcome))

          state
          |> Map.put(:websocket_owner_active_turn_reconnect?, false)
          |> Map.put(:websocket_owner_reconnect_turn_pid, nil)
      end
    else
      state
    end
  end

  defp inherited_take_over_disposition(:taken_over), do: :inherited_turn_taken_over
  defp inherited_take_over_disposition(:unsettled), do: :inherited_turn_unsettled

  defp dispatch_replay_intent(prepared, state, replay_intent) do
    control_ref = make_ref()

    with {:ok, control} <- replay_preflight_control(prepared, state, replay_intent, control_ref),
         result <- Adapter.reconnect_control_v2(state, control) do
      apply_replay_preflight_result(result, prepared, state, replay_intent, control_ref)
    else
      _invalid -> reject_owner_preflight(:owner_busy, state)
    end
  end

  defp replay_preflight_control(prepared, state, %{intent: intent} = replay_intent, control_ref) do
    RemoteReconnectControlV2.new(%{
      version: 2,
      action: :preflight,
      intent: intent,
      codex_session_id: state.codex_session.id,
      downstream: Map.take(state.websocket_owner_downstream, [:pid, :epoch, :correlation_id]),
      semantic_turn_digest: prepared.semantic_turn_key,
      replay_claim_digest: prepared.replay_claim_digest,
      provisional_token: nil,
      replay_generation: nil,
      owner_lease_token: state.websocket_owner_lease_token,
      control_ref: control_ref,
      authorization_binding: replay_intent.authorization_binding,
      consume_binding: active_lifecycle_binding(replay_intent)
    })
  end

  # A native frame the client sends while this socket still tracks its previous
  # turn's response task is queued before the owner preflight above, and the
  # dequeue used to start it without the replay binding that preflight attaches.
  # The owner then ran it as a turn that is never replay-active, so a cut before
  # any output settled it `client_disconnected` instead of suspending it into its
  # replay entitlement. The released client sends a tool continuation the moment
  # the previous response completes, which is exactly when the frame is queued
  # (findings#232 rows 232-181, 232-202). The dequeue therefore asks the owner
  # the same fresh-dispatch question now that the previous turn is gone; any
  # other answer keeps the frame as it was, and its submission meets the owner's
  # ordinary checks exactly as before. Those checks raise again, from durable
  # state, every refusal the replay preflight can raise, which is why a queued
  # turn leaves no `runtime_replay_preflight` line (findings#206 row 206-496).
  #
  # A fresh intent that names a predecessor gets the binding too, lifecycle and
  # all, as on the unqueued route: the client's resend of a turn the provider
  # failed. The released client sends that resend the moment its reconnect's
  # prewarm completes, which can be while the prewarm's task is still tracked
  # (row 206-339). Binding
  # only an intent without a predecessor ran the resend unbound: a cut before any
  # output settled it `client_disconnected` with no replay entitlement, and the
  # next resend met `409 duplicate_turn` where the unqueued resend is replayed
  # (row 206-496). A fresh intent never carries a rebound claim (only an armed
  # replay's does), so no rebind precedes the binding.
  defp attach_queued_owner_replay_intent(%PreparedWebsocketFrame{} = prepared, state) do
    with true <- owner_forwarded_socket?(state),
         false <- Map.get(state, :websocket_owner_active_turn_reconnect?, false),
         false <- is_map(Map.get(state, :websocket_owner_pending_handoff)),
         true <- WebsocketCodec.replay_eligible?(prepared),
         {:ok, %{intent: :fresh} = replay_intent} <- Service.prepare_replay_intent(state.auth, prepared, record_model_denial: false),
         {:ok, control} <- replay_preflight_control(prepared, state, replay_intent, make_ref()),
         {:ok, :fresh_dispatch, binding} <- Adapter.reconnect_control_v2(state, control),
         true <- fresh_owner_binding?(binding, state),
         {:ok, resealed} <-
           WebsocketCodec.attach_replay_intent(
             prepared,
             replay_intent.authorization_binding,
             fresh_replay_lifecycle(replay_intent, state)
           ) do
      resealed
    else
      _not_fresh -> prepared
    end
  end

  defp fresh_replay_lifecycle(replay_intent, state) do
    (replay_intent.lifecycle || %{replay_generation: 0})
    |> Map.merge(%{
      owner_idle_validated?: true,
      owner_lease_token: state.websocket_owner_lease_token,
      owner_instance_id: state.codex_session.owner_instance_id
    })
  end

  # A full-history resend of an anchored request carries the armed request's
  # replay claim from here on (findings#232 row 232-160).
  defp rebind_replay_claim(prepared, %{replay_claim_digest: replay_claim_digest}) do
    case WebsocketCodec.rebind_replay_claim(prepared, replay_claim_digest) do
      {:ok, rebound} -> {:ok, rebound}
      {:error, _reason} -> {:error, :rebind_failed}
    end
  end

  defp rebind_replay_claim(prepared, _intent), do: {:ok, prepared}

  defp active_lifecycle_binding(%{intent: :active_reattach, lifecycle: lifecycle}) do
    %{
      request_id: lifecycle.request_id,
      codex_turn_id: lifecycle.codex_turn_id,
      eligible_attempt_id: lifecycle.eligible_attempt_id,
      replay_attempt_id: nil,
      replay_generation: lifecycle.replay_generation,
      provisional_binding_digest: nil,
      owner_lease_digest: :crypto.hash(:sha256, "active-owner-lease")
    }
  end

  defp active_lifecycle_binding(_intent), do: nil

  defp apply_replay_preflight_result(
         {:ok, :fresh_dispatch, binding},
         prepared,
         state,
         intent,
         _ref
       ) do
    if fresh_owner_binding?(binding, state) do
      case WebsocketCodec.attach_replay_intent(
             prepared,
             intent.authorization_binding,
             fresh_replay_lifecycle(intent, state)
           ) do
        {:ok, resealed} -> {:ok, start_or_queue_prepared_response(resealed, state)}
        {:error, _reason} -> reject_owner_preflight(:owner_busy, state)
      end
    else
      reject_owner_preflight(:owner_busy, state)
    end
  end

  defp apply_replay_preflight_result(
         {:ok, :same_turn_reattach, downstream},
         prepared,
         state,
         _intent,
         _ref
       ) do
    case WebsocketCodec.consume_prepared_frame(prepared) do
      {:ok, nil} ->
        log_reconnect_disposition(state, :same_turn_replay)

        state =
          state
          |> Map.put(:websocket_owner_downstream, downstream)
          |> Map.put(:websocket_owner_active_turn_reconnect?, true)

        {:ok, state}

      _invalid ->
        reject_owner_preflight(:owner_busy, state)
    end
  end

  defp apply_replay_preflight_result(
         {:ok, :provisional, token, 1, owner_process_generation, downstream},
         prepared,
         state,
         intent,
         _ref
       ) do
    consume_suspended_replay(
      prepared,
      state,
      intent,
      token,
      owner_process_generation,
      downstream
    )
  end

  defp apply_replay_preflight_result(
         {:error, %{code: "duplicate_turn"} = reason},
         _prepared,
         state,
         _intent,
         _ref
       ) do
    reject_prepared_response(public_replay_error(reason), state)
  end

  defp apply_replay_preflight_result({:error, reason}, _prepared, state, intent, _ref) do
    refusal = owner_replay_refusal(reason, intent)
    log_replay_rejection(state, reason, :replay_preflight, refusal)
    reject_prepared_response(refusal, state)
  end

  defp apply_replay_preflight_result(_result, _prepared, state, intent, _ref) do
    refusal = owner_replay_refusal(:owner_busy, intent)
    log_replay_rejection(state, :owner_busy, :replay_preflight, refusal)
    reject_prepared_response(refusal, state)
  end

  # A fresh intent without a predecessor lifecycle means the runtime preflight
  # matched no recorded turn: the owner refused a new turn because it is still
  # running or holding the previous one. That is not a duplicate, so the
  # client gets the owner's own bounded refusal (409 owner_busy from a live
  # owner, 503 owner_unavailable from one it could not reach), which the
  # released Codex client retries exactly as it retries a 409, and the
  # duplicate-turn counter does not see it. Every other intent is a resend of
  # a turn already recorded, and stays a counted `duplicate_turn`; so does a
  # fresh frame the owner recognised as the very request it is running, which
  # lost a race to its own winner (findings#225, rows 225-75 and 225-84).
  defp owner_replay_refusal(reason, %{intent: :fresh, lifecycle: nil})
       when reason != :duplicate_active_turn do
    case WebsocketOwnerContract.safe_error_payload(reason, nil) do
      {:ok, payload} -> payload
      {:error, _unknown} -> owner_error(:owner_unavailable)
    end
  end

  defp owner_replay_refusal(reason, _intent) do
    :ok = DuplicateTurnTelemetry.emit_refused("owner_replay_preflight", "websocket")
    public_replay_error(reason)
  end

  defp fresh_owner_binding?(binding, state) when is_map(binding) do
    binding == Map.take(state.websocket_owner_downstream, [:pid, :epoch, :correlation_id]) and
      is_binary(state.codex_session.owner_instance_id) and
      state.codex_session.owner_instance_id != ""
  end

  defp fresh_owner_binding?(_binding, _state), do: false

  defp consume_suspended_replay(
         prepared,
         state,
         intent,
         token,
         owner_process_generation,
         downstream
       ) do
    with {:ok, reserve} <-
           provisional_control(
             state,
             prepared,
             intent,
             token,
             downstream,
             :provisional_reserve,
             nil
           ),
         {:ok, :consume_reserved, reserve_timeout_ms, reserve_receipt, reserve_receipt_digest} <-
           Adapter.reconnect_control_v2(state, reserve),
         consume_input = %{
           auth: state.auth,
           entitlement_id: intent.lifecycle.entitlement_id,
           request_id: intent.lifecycle.request_id,
           codex_turn_id: intent.lifecycle.codex_turn_id,
           eligible_attempt_id: intent.lifecycle.eligible_attempt_id,
           replay_generation: 1,
           provisional_token: token,
           owner_lease_token: state.websocket_owner_lease_token,
           reserve_timeout_ms: reserve_timeout_ms,
           reserve_receipt: reserve_receipt,
           reserve_receipt_digest: reserve_receipt_digest,
           owner_forwarder_opts: prepared.request_options.transport.websocket_owner.forwarder_opts,
           downstream_epoch: downstream.epoch,
           owner_process_generation: owner_process_generation
         },
         {:ok, consumed} <- CodexPooler.Accounting.consume_request_replay(consume_input),
         binding <- replay_binding(prepared, consumed, downstream),
         {:ok, commit} <-
           provisional_control(
             state,
             prepared,
             intent,
             token,
             downstream,
             :provisional_commit,
             consumed.consume_binding
           ),
         {:ok, :committed_not_started, consume_binding} <-
           Adapter.reconnect_control_v2(state, commit),
         true <- consume_binding == consumed.consume_binding,
         request_options <-
           RequestOptions.put_runtime_context(prepared.request_options,
             replay_authorization_binding: intent.authorization_binding,
             replay_lifecycle_binding: consumed.consume_binding,
             replay_generation: 1,
             native_replay_binding: binding,
             native_replay_proof: nil,
             replay_provisional_token: token
           ),
         {:ok, replay_prepared} <- WebsocketCodec.reseal_runtime_frame(prepared, request_options),
         {:ok, replay_prepared} <-
           WebsocketCodec.attach_native_replay_admission(replay_prepared, binding) do
      {:ok, start_or_queue_prepared_response(replay_prepared, state)}
    else
      _failure ->
        reconcile_provisional(state, prepared, token)
        reject_owner_preflight(:owner_busy, state)
    end
  end

  defp reconcile_provisional(state, prepared, token) do
    with {:ok, query} <-
           provisional_control(state, prepared, nil, token, nil, :provisional_query, nil) do
      case Adapter.reconnect_control_v2(state, query) do
        {:ok, status} when status in [:provisional, :consume_reserved] ->
          cancel_provisional(state, prepared, nil, token)

        {:ok, status} when status in [:committed_not_started, :started, :cancelled, :expired] ->
          :ok

        _uncertain ->
          :ok
      end
    end

    :ok
  end

  defp provisional_control(state, prepared, _intent, token, downstream, action, consume_binding) do
    RemoteReconnectControlV2.new(%{
      version: 2,
      action: action,
      intent: :suspended_replay,
      codex_session_id: state.codex_session.id,
      downstream: if(action in [:provisional_reserve, :provisional_commit], do: downstream),
      semantic_turn_digest: prepared.semantic_turn_key,
      replay_claim_digest: prepared.replay_claim_digest,
      provisional_token: token,
      replay_generation: 1,
      owner_lease_token: state.websocket_owner_lease_token,
      control_ref: make_ref(),
      authorization_binding: nil,
      consume_binding: consume_binding
    })
  end

  defp cancel_provisional(state, prepared, _intent, token) do
    with {:ok, control} <-
           provisional_control(state, prepared, nil, token, nil, :provisional_cancel, nil) do
      _result = Adapter.reconnect_control_v2(state, control)
    end

    :ok
  end

  defp replay_binding(prepared, consumed, downstream) do
    struct!(CodexPooler.Gateway.Transports.Websocket.NativeReplayAdmission.Binding, %{
      request_id: consumed.request.id,
      codex_turn_id: consumed.turn.id,
      eligible_attempt_id: consumed.entitlement.eligible_attempt_id,
      replay_attempt_id: consumed.attempt.id,
      replay_generation: 1,
      semantic_turn_digest: prepared.semantic_turn_key,
      replay_claim_digest: prepared.replay_claim_digest,
      provisional_binding_digest: consumed.entitlement.provisional_binding_digest,
      owner_lease_digest: consumed.entitlement.owner_lease_digest,
      downstream_epoch: downstream.epoch,
      owner_process_generation: consumed.owner_process_generation
    })
  end

  defp public_replay_error(_reason) do
    %{
      status: 409,
      code: "duplicate_turn",
      message: "duplicate Codex turn was already recorded for this session",
      param: "request_id"
    }
  end

  defp legacy_owner_preflight(prepared, state, semantic_turn_key) do
    control_ref = make_ref()

    case Adapter.preflight_reconnect(state, semantic_turn_key, control_ref) do
      {:ok, :dispatch} ->
        {:ok, start_or_queue_prepared_response(prepared, state)}

      {:ok, :same_turn_replay} ->
        log_reconnect_disposition(state, :same_turn_replay)
        {:ok, state}

      {:ok, :replacement_handoff, ^control_ref} ->
        log_reconnect_disposition(state, :replacement_handoff)

        {:ok, put_pending_owner_handoff(state, prepared, semantic_turn_key, control_ref)}

      {:ok, :duplicate_replacement, existing_ref} ->
        case Map.get(state, :websocket_owner_pending_handoff) do
          %{semantic_turn_key: ^semantic_turn_key, control_ref: ^existing_ref} -> {:ok, state}
          _other -> reject_owner_preflight(:owner_busy, state)
        end

      {:error, reason} ->
        reject_owner_preflight(reason, state)
    end
  end

  # Same reason as the queue: the frame waits in socket state while the
  # predecessor turn is cancelled, so its capability parks rather than expiring
  # underneath it (findings#169).
  defp put_pending_owner_handoff(state, prepared, semantic_turn_key, control_ref) do
    _parked = WebsocketCodec.park_prepared_frame(prepared)

    Map.put(state, :websocket_owner_pending_handoff, %{
      prepared: prepared,
      semantic_turn_key: semantic_turn_key,
      control_ref: control_ref,
      owner_turn_id: Map.get(state, :websocket_owner_reconnect_turn_pid),
      outcome_logged?: false
    })
  end

  defp reject_owner_preflight(reason, state) do
    refusal = owner_error(reason)
    log_replay_rejection(state, reason, :owner_preflight, refusal)
    log_reconnect_disposition(state, :owner_busy)
    reject_prepared_response(refusal, state)
  end

  # A replay intent reauthorizes the key after the socket's own frame check, so
  # a key that stopped being usable in between reaches this point as a durable
  # fence refusal. That is a revocation rather than a rejected frame: it
  # latches and closes with 1008 once the drain allows, instead of answering
  # with an error frame on a socket that would stay open.
  defp reject_prepared_response(reason, state) do
    case api_key_revocation_disposition({:error, reason}) do
      {:revoked, disabling_epoch} ->
        revoked_state =
          state
          |> clear_public_response_context()
          |> revoke_api_key(disabling_epoch)

        close_if_revoked_idle({:ok, revoked_state})

      :other ->
        render_prepared_response_rejection(reason, state)
    end
  end

  defp render_prepared_response_rejection(reason, state) do
    :telemetry.execute([:codex_pooler, :gateway, :native_compaction, :rejection], %{count: 1}, %{
      reason: DiagnosticTaxonomy.identifier(reason)
    })

    if identity_error?(reason), do: log_reconnect_disposition(state, :identity_rejected)

    rejected_state = clear_public_response_context(state)

    _trace =
      NativeCompactionTrace.emit_full(:socket_request_rejected, %{
        pid_role: :socket,
        socket_pid: self(),
        branch: :prepared_response_rejected,
        reason: reason,
        state_before: trace_socket_state(state),
        state_after: trace_socket_state(rejected_state)
      })

    payload =
      reason
      |> client_error_event(state)
      |> maybe_put_public_stream_id(Map.get(state, :public_response_stream_id))
      |> CodexPooler.JSON.encode!()

    _trace =
      NativeCompactionTrace.emit_full(:downstream_websocket_frame_sent, %{
        direction: :pooler_to_downstream,
        socket_pid: self(),
        frame_json: decode_trace_frame(payload),
        frame_text: payload,
        outcome: :error,
        branch: :prepared_response_rejected
      })

    {:push, {:text, payload}, rejected_state}
  end

  defp trace_socket_state(state) do
    %{
      task_count: state |> Map.get(:tasks, MapSet.new()) |> MapSet.size(),
      queued_count: state |> Map.get(:queued_response_payloads, :queue.new()) |> :queue.len(),
      public_turn_active: is_pid(Map.get(state, :public_response_task_pid)),
      owner_forwarded: owner_forwarded_socket?(state),
      native_output_count: state |> Map.get(:native_turn_output_task_pids, MapSet.new()) |> MapSet.size()
    }
  end

  defp identity_error?(%{param: param}) when is_binary(param) do
    param in [
      "client_metadata",
      "client_metadata.turn_id",
      "client_metadata.x-codex-turn-metadata",
      "client_metadata.x-codex-turn-metadata.turn_id",
      "turn_id",
      "request_id",
      "codex_session_id"
    ]
  end

  defp identity_error?(_reason), do: false

  defp owner_error(reason) do
    case WebsocketOwnerContract.safe_error_payload(reason, nil) do
      {:ok, payload} -> payload
      {:error, _unknown} -> reason
    end
  end

  defp handle_owner_handoff_message(message, state) do
    case Adapter.accept_handoff_message(message, state) do
      {:ok, :ready} ->
        ready_pending_owner_handoff(state)

      {:ok, {:ready, owner_turn_id}} ->
        state
        |> bind_pending_owner_turn(owner_turn_id)
        |> ready_pending_owner_handoff()

      {:ok, {:failed, reason}} ->
        fail_pending_owner_handoff(state, reason)

      {:ok, {{:failed, reason}, owner_turn_id}} ->
        state
        |> bind_pending_owner_turn(owner_turn_id)
        |> fail_pending_owner_handoff(reason)

      :drop ->
        {:ok, state}
    end
  end

  defp bind_pending_owner_turn(state, owner_turn_id) when is_pid(owner_turn_id) do
    Map.update(state, :websocket_owner_pending_handoff, nil, fn pending ->
      Map.put(pending, :owner_turn_id, owner_turn_id)
    end)
  end

  defp ready_pending_owner_handoff(state) do
    case Map.get(state, :websocket_owner_pending_handoff) do
      %{prepared: prepared, owner_turn_id: owner_turn_id} when is_pid(owner_turn_id) ->
        state =
          state
          |> log_pending_handoff_outcome(:ready)
          |> Map.put(:websocket_owner_pending_handoff, nil)
          |> Map.put(:websocket_owner_active_turn_reconnect?, false)
          |> Map.put(:websocket_owner_reconnect_turn_pid, nil)
          |> reset_owner_turn_output()

        {:ok, start_tracked_response_task(prepared, state)}

      _missing ->
        {:ok, state}
    end
  end

  defp fail_pending_owner_handoff(state, reason) do
    outcome = if reason == :owner_drained, do: :owner_drained, else: :timeout

    state =
      state
      |> log_pending_handoff_outcome(outcome)
      |> drop_pending_owner_handoff()

    reject_prepared_response(owner_error(reason), state)
  end

  # `:answer` is what makes this the sibling of `fail_pending_owner_handoff/2`
  # rather than a silent discard (findings#175). The parked frame is a turn a
  # client submitted and is still waiting on, so every caller that leaves the
  # socket alive has to name the owner error the client gets back. The callers
  # that omit it are the two that cannot answer: `terminate/2`, where the socket
  # is already gone, and the revocation paths, whose contract is a 1008 close
  # after pre-admitted work drains (findings#176).
  defp clear_pending_owner_handoff(state, outcome, opts \\ []) do
    case Map.get(state, :websocket_owner_pending_handoff) do
      %{semantic_turn_key: semantic_turn_key, control_ref: control_ref, prepared: prepared} ->
        if Keyword.get(opts, :cancel?, true) do
          _result = Adapter.cancel_reconnect(state, semantic_turn_key, control_ref)
        end

        state
        |> log_pending_handoff_outcome(outcome)
        |> maybe_answer_cleared_handoff(prepared, Keyword.get(opts, :answer))
        |> drop_pending_owner_handoff()

      _missing ->
        state
    end
  end

  defp maybe_answer_cleared_handoff(state, _prepared, nil), do: state

  defp maybe_answer_cleared_handoff(state, prepared, reason),
    do: answer_discarded_submission(state, prepared, reason)

  # The handoff holds a prepared frame in socket state the same way the queue
  # does, and parks its capability for the same reason (findings#169). Both
  # paths that discard it — the handoff failing, and the socket clearing it on
  # owner loss or revocation — leave the socket alive, so the capability needs
  # the same release the queue drop performs (findings#172).
  # `ready_pending_owner_handoff/1` is deliberately not routed here: it hands the
  # frame to a tracked task, which consumes the capability.
  defp drop_pending_owner_handoff(state) do
    case Map.get(state, :websocket_owner_pending_handoff) do
      %{prepared: prepared} -> release_dropped_frame(prepared)
      _missing -> :ok
    end

    Map.put(state, :websocket_owner_pending_handoff, nil)
  end

  defp log_pending_handoff_outcome(state, outcome) do
    log_handoff_outcome(state, outcome)
    state
  end

  defp owner_monitor_handoff_outcome(reason) do
    if reason in [:normal, :shutdown] or match?({:shutdown, _}, reason),
      do: :owner_drained,
      else: :timeout
  end

  defp log_reconnect_disposition(state, disposition) do
    state
    |> reconnect_log_metadata()
    |> WebsocketConnectionLogger.log_reconnect_disposition(disposition)
  end

  defp log_handoff_outcome(state, outcome) do
    state
    |> reconnect_log_metadata()
    |> WebsocketConnectionLogger.log_handoff_outcome(outcome)
  end

  defp log_replay_rejection(state, reason, stage, refusal) do
    state
    |> reconnect_log_metadata()
    |> WebsocketConnectionLogger.log_replay_rejection(stage, reason, refusal_public_code(refusal))
  end

  # The code of the refusal the client receives, for the rejection line
  # (findings#217 row 217-63).
  defp refusal_public_code(%{code: code}), do: code
  defp refusal_public_code(%{"code" => code}), do: code
  defp refusal_public_code(_refusal), do: nil

  defp reconnect_log_metadata(state) do
    state
    |> Adapter.terminate_close_metadata()
    |> Map.put(:phase, "handoff")
  end

  defp request_row_producing_prepared?(%PreparedWebsocketFrame{variant: variant}),
    do: variant in [:native_response_create, :public_response_create, :response_processed]

  defp request_row_producing_prepared?(_prepared), do: false

  defp continuity_ordered_prepared?(%PreparedWebsocketFrame{variant: :response_processed}),
    do: true

  defp continuity_ordered_prepared?(%PreparedWebsocketFrame{
         request_options: %{payload_context: %{compaction_trigger_bridge?: true}}
       }),
       do: true

  # A steered frame is anchored on the response its turn just completed, like a
  # tool-result continuation, and waits for that request to settle the same way:
  # dispatched at once, it met the turn's still in-progress row
  # (`codex_turns_active_semantic_turn_uq`) with owner forwarding off
  # (findings#206 row 206-409).
  defp continuity_ordered_prepared?(%PreparedWebsocketFrame{variant: :native_response_create, payload: payload, semantic_turn_key: <<_::256>> = key, request_options: %RequestOptions{} = options}) do
    NativeTurnContinuation.steered_continuation?(payload, options, key) or
      WebsocketCodec.continuity_ordered_payload?(payload)
  end

  defp continuity_ordered_prepared?(%PreparedWebsocketFrame{payload: payload}) do
    WebsocketCodec.continuity_ordered_payload?(payload)
  end

  defp start_or_queue_prepared_response(prepared, state) do
    if response_payload_requires_queue?(prepared, state) do
      queue_prepared_response(state, prepared)
    else
      start_tracked_response_task(prepared, state)
    end
  end

  defp response_payload_requires_queue?(%PreparedWebsocketFrame{} = prepared, state) do
    # A frame carrying a deferred compaction reservation has to be queued:
    # `start_deferred_or_tracked_response/2` on the dequeue route is the only
    # place that unwinds the deferral and re-attempts the reservation, so
    # dispatching straight to a tracked task would run the turn with an
    # admission the owner never granted (findings#168).
    pending_native_compaction_deferral?(prepared) or
      response_payload_blocked?(prepared, state)
  end

  defp response_payload_blocked?(%PreparedWebsocketFrame{} = prepared, state) do
    (public_response_payload?(prepared, state) and public_turn_open?(state)) or
      (owner_forwarded_socket?(state) and active_response_task?(state)) or
      (active_response_task?(state) and continuity_ordered_prepared?(prepared))
  end

  # While an upstream close is pending, every queued request is anchored on
  # the closed connection's response and waits for the close to take its
  # place (`cancel_upstream_close/2`, findings#270 row 270-302).
  defp maybe_start_queued_response_task(state) do
    if Map.get(state, :socket_stopped?, false) or socket_revoked?(state) or active_response_task?(state) or
         public_turn_open?(state) or is_map(Map.get(state, :upstream_close_pending)) do
      state
    else
      # `queue_prepared_response/2` is the only function that adds queue entries
      # and it adds prepared frames, so the match is the queue's type rather than
      # a filter. A raw-binary clause used to re-parse bytes here. Production
      # queued raw payloads until queueing moved to prepared frames; after that
      # only tests placed them, and the clause threw away the rejection push it
      # got back, so an entry refused at dequeue would have gone unanswered. A
      # foreign entry now raises instead (findings#192).
      case Map.get(state, :queued_response_payloads, :queue.new()) |> :queue.out() do
        {{:value, %PreparedWebsocketFrame{} = prepared}, queue} ->
          state = Map.put(state, :queued_response_payloads, queue)
          start_deferred_or_tracked_response(prepared, state)

        {:empty, _queue} ->
          state
      end
    end
  end

  defp start_deferred_or_tracked_response(
         %PreparedWebsocketFrame{
           request_options: %RequestOptions{
             native_compaction_reservation: %{
               metadata: metadata,
               phase: phase,
               control_ref: control_ref
             }
           }
         } = prepared,
         state
       ) do
    prepared = %{
      prepared
      | request_options: %{prepared.request_options | native_compaction_reservation: nil}
    }

    case put_prepared_runtime_options(prepared, Adapter.response_options(state, true, nil)) do
      {:ok, prepared} ->
        reserve_and_start_deferred_response(prepared, metadata, phase, control_ref, state)

      {:error, reason} ->
        start_prepared_frame_breach_task(reason, prepared, state, "deferred_runtime_options")
    end
  end

  defp start_deferred_or_tracked_response(prepared, state),
    do: prepared |> attach_queued_owner_replay_intent(state) |> start_tracked_response_task(state)

  # The deferral only moves the reservation behind the active task, which may
  # arm the admission when it settles; it never changes what a turn without an
  # admission gets. A final turn (history carrying a compaction item) whose
  # owner answered but holds no admission for it runs as the ordinary turn
  # `maybe_defer_native_compaction/6` runs when no task is tracked. It used to
  # be refused `503 owner_unavailable`, so the released client's resumed turn
  # after a post-turn compaction was refused or served depending on whether its
  # prewarm's task had reported yet (Drone 1525, both topologies). An owner
  # that could not be asked at all keeps the retryable refusal the reconnect
  # route answers (findings#168), and an incremental compaction keeps it as
  # `refuse_unadmitted_native_compaction/3` does.
  defp reserve_and_start_deferred_response(prepared, metadata, phase, control_ref, state) do
    case reserve_owner_capability(prepared, metadata, phase, control_ref, state) do
      {:ok, prepared} ->
        start_tracked_response_task(prepared, state)

      {:error, {:owner_unavailable, cause}} ->
        if unadmitted_final_runs_as_ordinary?(phase, cause, state),
          do: start_deferred_or_tracked_response(prepared, state),
          else: refuse_deferred_native_compaction_at_dequeue(prepared, metadata, phase, cause, state)

      {:error, reason} ->
        start_owner_retarget_error_task(owner_error(reason), prepared, state)
    end
  end

  # The dequeue's refusal carries the stage the reconnect route's refusal logs
  # (`reject_deferred_native_compaction/2`), so one query counts the same
  # decision on both routes. Before, an unreachable owner at dequeue left only
  # the generic failed-turn line, the same line the ordinary run of that turn
  # writes, so nothing told the two apart (findings#206 row 206-342).
  defp refuse_deferred_native_compaction_at_dequeue(prepared, metadata, phase, cause, state) do
    refusal = owner_error(:owner_unavailable)
    log_replay_rejection(state, :owner_unavailable, :native_compaction_deferral, refusal)
    log_native_compaction_refusal(state, refusal, metadata, phase, cause, :dequeue)
    start_owner_retarget_error_task(refusal, prepared, state)
  end

  # The rule both deferral routes apply to a reservation that found no
  # admission: only a final turn whose owner could be asked runs as the
  # ordinary turn.
  defp unadmitted_final_runs_as_ordinary?(phase, cause, state),
    do: phase == :final and not admission_owner_unreachable?(cause, state)

  # Whether a reservation failed because its owner could not be asked at all.
  # The forwarder answers `owner_unavailable` for an owner it could not resolve
  # or reach and `owner_forward_timeout` for one that did not answer within
  # the owner call budget, wherever it runs (an owner that answers without an
  # admission says `no_admission` or its own reason). A timeout used to count
  # as an owner that was asked, so a remote owner's stall ran the final turn as
  # the ordinary turn against that owner, while the same stall on a local owner
  # was refused (findings#270 row 270-245). A direct upstream session answers
  # `owner_unavailable` itself when nothing is armed, and only a session that is
  # gone yields `unavailable`.
  defp admission_owner_unreachable?(cause, state) do
    if owner_forwarded_socket?(state), do: cause in [:owner_unavailable, :owner_forward_timeout], else: cause == :unavailable
  end

  defp start_tracked_response_task(%PreparedWebsocketFrame{} = prepared, state) do
    state = activate_prepared_public_context(state, prepared)

    case Adapter.maybe_retarget_before_start(prepared.payload, state) do
      {:ok, state} ->
        state =
          state
          |> maybe_mark_request_response_work_started(prepared)
          |> reset_native_owner_terminal_delivery()

        parent = self()
        {:ok, pid, direct_ref} = start_response_task(parent, prepared, state)
        _trace_enroll = NativeCompactionTrace.enroll(:response_task, pid)
        monitor = Process.monitor(pid)

        state
        |> track_response_task(pid, monitor)
        |> put_direct_context(pid, direct_ref, parent)
        |> put_response_task_model(pid, prepared)
        |> put_response_task_turn(pid, prepared)
        |> put_response_task_compaction_collector(pid, prepared)
        |> maybe_open_public_turn(prepared, pid)

      {:error, reason} ->
        _cancelled =
          RequestOptions.cancel_native_compaction_reservation(
            prepared.request_options,
            System.system_time(:millisecond)
          )

        start_owner_retarget_error_task(reason, prepared, state)
    end
  end

  # Asked only for a provider 403 that demotes the account (row 254-93): the
  # turn's model is the one its frame named when the socket started its task.
  # The error event a turn's refusal sends the client: on a native socket the
  # Pool-exhausted refusal is answered as the client's own `originator` reads
  # it (`Contracts.native_usage_limit_answer/2`, findings#279 point 2). Only
  # the event changes: the turn's log line, row and settlement keep `reason`.
  defp client_error_event(reason, state), do: reason |> Contracts.native_usage_limit_answer(usage_limit_originator(state)) |> Adapter.websocket_error()

  # The upgrade's `originator` on a native socket; a public `/v1` socket keeps
  # the answer every client gets.
  defp usage_limit_originator(state), do: RequestOptions.native_originator(Map.get(state, :opts))

  defp sole_account_check(state, task_pid) do
    model = state |> Map.get(:response_task_models, %{}) |> Map.get(task_pid)
    session = Map.get(state, :codex_session)
    fn -> Websocket.sole_routable_assignment?(session, model) end
  end

  # Collected compaction settles before its acknowledgement/confirmation. Its
  # existing same-socket lost-ack recovery is not an unanswered stream death.
  defp put_response_task_compaction_collector(state, pid, %PreparedWebsocketFrame{request_options: %RequestOptions{payload_context: %{compaction_result_mode: :native_websocket}}}) do
    Map.update(state, :response_task_compaction_collectors, MapSet.new([pid]), &MapSet.put(&1, pid))
  end

  defp put_response_task_compaction_collector(state, _pid, _prepared), do: state

  defp put_response_task_model(state, pid, %PreparedWebsocketFrame{payload: %{"model" => model}}) when is_binary(model),
    do: Map.update(state, :response_task_models, %{pid => model}, &Map.put(&1, pid, model))

  defp put_response_task_model(state, _pid, _prepared), do: state

  defp forget_response_task_model(%{response_task_models: models} = state, pid),
    do: %{state | response_task_models: Map.delete(models, pid)}

  defp forget_response_task_model(state, _pid), do: state

  defp forget_response_task_compaction_collector(%{response_task_compaction_collectors: collectors} = state, pid),
    do: %{state | response_task_compaction_collectors: MapSet.delete(collectors, pid)}

  defp forget_response_task_compaction_collector(state, _pid), do: state

  # The turn a native request belongs to, so the response it completes on this
  # socket is known to be that turn's (findings#206 row 206-409).
  defp put_response_task_turn(
         state,
         pid,
         %PreparedWebsocketFrame{variant: :native_response_create, semantic_turn_key: <<_::256>> = key, payload: payload, request_options: %RequestOptions{} = options}
       ) do
    turn = {key, options.continuity.request_claim_key}
    state = Map.update(state, :response_task_turns, %{pid => turn}, &Map.put(&1, pid, turn))

    # Carried forward only when it is the very progress this frame's row
    # records, so the socket never knows a turn's history its rows do not.
    with {:ok, progress} <- native_turn_frame_progress(payload, options, state),
         %{native_turn_progress: recorded} <- options.extra,
         true <- NativeTurnContinuation.progress_digest(progress) == recorded do
      progress = NativeTurnContinuation.detach_progress(progress)
      Map.update(state, :response_task_progress, %{pid => progress}, &Map.put(&1, pid, progress))
    else
      _unknown_or_diverged -> state
    end
  end

  defp put_response_task_turn(state, _pid, _prepared), do: state

  defp forget_response_task_turn(%{response_task_turns: turns} = state, pid),
    do: %{state | response_task_turns: Map.delete(turns, pid)} |> forget_response_task_progress(pid)

  defp forget_response_task_turn(state, pid), do: forget_response_task_progress(state, pid)

  defp forget_response_task_progress(%{response_task_progress: progress} = state, pid),
    do: %{state | response_task_progress: Map.delete(progress, pid)}

  defp forget_response_task_progress(state, _pid), do: state

  # The released client drains user input steered into a running turn into the
  # same turn, right after a request of it completed, and sends it on this
  # connection anchored on that response (`session/turn.rs`
  # `can_drain_pending_input`, `client.rs` `prepare_websocket_request`). The
  # codec reads this record to tell such a frame from the turn's opener, which
  # can never be anchored on a response of its own turn (findings#206 row
  # 206-409). Only the last response counts, because the client anchors only on
  # the last one; any other terminal forgets it.
  defp record_completed_native_response(state, pid, data) do
    with {:ok, outcome} <- StreamProtocol.terminal_outcome(data),
         true <- anchorable_native_outcome?(outcome),
         {<<_::256>> = key, claim} <- state |> Map.get(:response_task_turns, %{}) |> Map.get(pid),
         {:ok, %{"response" => %{"id" => id}}} when is_binary(id) and id != "" <- CodexPooler.JSON.decode(data) do
      record = %{semantic_turn_key: key, response_digest: NativeCodexTurnMetadata.response_id_digest(id)}
      record = if outcome.kind == :incomplete, do: Map.put(record, :interrupted_request_claim, claim), else: record

      # The progress of the request that produced this response, so the next
      # frame anchored on it can be read in full-history terms (row 206-412).
      record =
        case state |> Map.get(:response_task_progress, %{}) |> Map.get(pid) do
          {_pivot, _user_messages} = progress -> Map.put(record, :progress, progress)
          nil -> record
        end

      Map.put(state, :last_completed_native_response, record)
    else
      _not_a_completed_native_turn_response -> Map.delete(state, :last_completed_native_response)
    end
  end

  # A response the client may anchor its next request on: one the provider
  # completed, and one the client interrupted, whose follow-up the provider
  # resolves on the same connection and the released client sends anchored on
  # it right away (findings#270 row 270-272).
  defp anchorable_native_outcome?(%{kind: :completed}), do: true
  defp anchorable_native_outcome?(%{kind: :incomplete, incomplete_reason: "interrupted"}), do: true
  defp anchorable_native_outcome?(_outcome), do: false

  defp put_prepared_public_context(%PreparedWebsocketFrame{} = prepared, state) do
    if prepared.variant == :public_response_create do
      stream_id = Map.get(state, :public_response_stream_id)
      websocket_state = Map.get(state, :public_responses_websocket_state)

      request_options = %{
        prepared.request_options
        | extra:
            Map.merge(prepared.request_options.extra, %{
              socket_public_stream_id: stream_id,
              socket_public_websocket_state: websocket_state
            })
      }

      %{prepared | request_options: request_options}
    else
      prepared
    end
  end

  defp activate_prepared_public_context(state, %PreparedWebsocketFrame{
         variant: :public_response_create,
         request_options: %{extra: extra}
       }) do
    state
    |> Map.put(:public_response_stream_id, Map.get(extra, :socket_public_stream_id))
    |> Map.put(
      :public_responses_websocket_state,
      Map.get(extra, :socket_public_websocket_state)
    )
  end

  defp activate_prepared_public_context(state, _prepared), do: state

  defp public_response_context(state) do
    {
      Map.get(state, :public_response_stream_id),
      Map.get(state, :public_responses_websocket_state)
    }
  end

  defp restore_public_response_context(state, {stream_id, websocket_state}) do
    state
    |> Map.put(:public_response_stream_id, stream_id)
    |> Map.put(:public_responses_websocket_state, websocket_state)
  end

  defp prepare_response_payload(payload, state) do
    with {:ok, payload, state} <- prepare_backend_compaction_payload(payload, state) do
      prepare_public_response_payload(payload, state)
    end
  end

  defp prepare_backend_compaction_payload(payload, state) do
    case WebsocketCodec.decode_payload(payload) do
      {:ok, decoded_payload} ->
        case PayloadNormalizer.validate_backend_compaction_turn_state(decoded_payload) do
          :passthrough ->
            {:ok, payload, state}

          {:ok, nil} ->
            {:ok, payload, state}

          {:ok, turn_state} ->
            {:ok, put_frame_turn_state(payload, decoded_payload, turn_state), put_frame_turn_state_options(state, turn_state)}

          {:error, reason} ->
            {:error, reason, state}
        end

      {:error, _reason} ->
        {:ok, payload, state}
    end
  end

  defp put_frame_turn_state(payload, decoded_payload, turn_state) do
    client_metadata =
      decoded_payload
      |> Map.get("client_metadata", %{})
      |> Map.put("x-codex-turn-state", turn_state)

    decoded_payload
    |> Map.put("client_metadata", client_metadata)
    |> CodexPooler.JSON.encode()
    |> case do
      {:ok, encoded_payload} -> encoded_payload
      {:error, _reason} -> payload
    end
  end

  defp put_frame_turn_state_options(state, turn_state) do
    opts = Map.get(state, :opts, %{})

    forwarded_headers =
      opts
      |> Map.get(:forwarded_headers, [])
      |> Enum.reject(fn
        {name, _value} when is_binary(name) -> String.downcase(name) == "x-codex-turn-state"
        _header -> false
      end)
      |> then(&[{"x-codex-turn-state", turn_state} | &1])

    Map.put(
      state,
      :opts,
      Map.merge(opts, %{accepted_turn_state: turn_state, forwarded_headers: forwarded_headers})
    )
  end

  # The frame is now reachable only from socket state and waits for the active
  # turn to drain, which routinely outlasts the capability's 30 s reclaim timer
  # — turns of 70 to 125 s were measured on this installation. Parking refreshes
  # that timer so the dequeue re-seal still verifies, and leaves abandonment to
  # the capability's monitor on this socket (findings#169). Correctness still
  # rests on the dequeue re-seal, which already classifies a capability that is
  # gone, so a capability that has already died needs no separate answer here.
  defp queue_prepared_response(state, prepared) do
    _parked = WebsocketCodec.park_prepared_frame(prepared)

    Map.update(
      state,
      :queued_response_payloads,
      :queue.from_list([prepared]),
      &:queue.in(prepared, &1)
    )
  end

  # Every path that discards the queue funnels through here, so a frame that is
  # dropped rather than dispatched gives its capability back at the drop.
  # Queueing parks the capability (findings#169), parking has no expiry of its
  # own, and `abort_public_turn/2` can run any number of times on one socket
  # because `finish_public_turn/1` clears `public_turn_aborted?` again — so
  # writing `:queue.new()` inline left one live capability per discarded frame
  # for the socket's whole life (findings#172). Every entry is a prepared frame
  # holding a capability reference to give back. That is not a promise of a live
  # parked capability: `queue_prepared_response/2` ignores the parking result and
  # the capability may already be dead, in which case the release returns
  # `{:error, :invalid}` and is ignored the same way.
  defp drop_queued_responses(state) do
    state
    |> Map.get(:queued_response_payloads, :queue.new())
    |> :queue.to_list()
    |> Enum.each(&release_dropped_frame/1)

    Map.put(state, :queued_response_payloads, :queue.new())
  end

  # Releasing the capability fixed the server's half of the discard
  # (findings#172); this is the client's half. A queued frame was submitted by a
  # client that is still waiting for it, and the abort routes that drop it leave
  # the socket open, so without an answer here the turn is thrown away in
  # silence and only a client-side timeout ever ends the wait (findings#175).
  # The answer goes *alongside* the release, not instead of it. Revocation
  # keeps calling `drop_queued_responses/1` directly: it drops queued work and
  # closes with 1008 once pre-admitted work drains, which is its own contract
  # (findings#176).
  defp discard_queued_responses(state, reason) do
    error = discarded_submission_error(reason)

    state
    |> Map.get(:queued_response_payloads, :queue.new())
    |> :queue.to_list()
    |> Enum.reduce(state, &answer_discarded_submission(&2, &1, error))
    |> drop_queued_responses()
  end

  defp discarded_submission_error(:owner_drained), do: :owner_drained
  defp discarded_submission_error(_reason), do: :owner_unavailable

  # A prepared frame carries its own request and public stream identity, so it
  # gets the same bounded owner error `reject_prepared_response/2` gives a frame
  # refused at dispatch — addressed to the stream the frame itself opened, not
  # to whichever turn happened to be active when the discard ran.
  #
  # There is deliberately no clause for any other entry. `queue_prepared_response/2`
  # is the only function that adds queue entries, and `put_pending_owner_handoff/4`
  # is the only function that creates a handoff record; later writes to that
  # record only bind `owner_turn_id` or clear it. Both take prepared frames, so a
  # raw clause here would defend a shape nothing produces — and one did, until
  # findings#192, where it was the reason three analyses read the queue as
  # heterogeneous. A foreign entry now raises instead of being dropped unanswered,
  # the silence findings#175 removed.
  #
  # On the pending-handoff path that raise also lands in `terminate/2`, which
  # clears the handoff before any of its other cleanup: `release_dropped_frame/1`
  # raises ahead of the response-task, websocket-session and upstream cleanup
  # that follows, so a future second writer of the handoff record has to be
  # reviewed with that cost in mind.
  #
  # `CodexPoolerWeb.CodexResponsesSocketOwnerLivenessDiscardTest` pins the shared
  # writer for owner-forwarded public submissions (findings#183). On the other
  # existing writer paths the shape is enforced by struct-only function heads:
  # `dispatch_prepared_response/2`, `dispatch_owner_prepared_response/2`, and
  # `response_payload_requires_queue?/2` ahead of every
  # `start_or_queue_prepared_response/2` call. A new writer gets neither.
  defp answer_discarded_submission(state, %PreparedWebsocketFrame{} = prepared, reason) do
    error = owner_error(reason)

    :telemetry.execute([:codex_pooler, :gateway, :native_compaction, :rejection], %{count: 1}, %{
      reason: DiagnosticTaxonomy.identifier(error)
    })

    public_error = Adapter.websocket_error(error)
    log_replay_rejection(state, reason, :discarded_submission, public_error["error"])

    payload =
      public_error
      |> maybe_put_public_stream_id(discarded_submission_stream_id(prepared))
      |> CodexPooler.JSON.encode!()

    _trace =
      NativeCompactionTrace.emit_full(:downstream_websocket_frame_sent, %{
        direction: :pooler_to_downstream,
        socket_pid: self(),
        frame_json: decode_trace_frame(payload),
        frame_text: payload,
        outcome: :error,
        branch: :discarded_submission
      })

    Map.update(
      state,
      :discarded_submission_terminals,
      [{:text, payload}],
      &(&1 ++ [{:text, payload}])
    )
  end

  defp discarded_submission_stream_id(%PreparedWebsocketFrame{
         variant: :public_response_create,
         request_options: %RequestOptions{extra: extra}
       })
       when is_map(extra),
       do: Map.get(extra, :socket_public_stream_id)

  defp discarded_submission_stream_id(_prepared), do: nil

  defp release_dropped_frame(%PreparedWebsocketFrame{} = prepared) do
    _released = WebsocketCodec.release_prepared_frame(prepared)
    :ok
  end

  # A failed re-seal is always logged and always refuses the turn, instead of
  # returning the original frame and silently losing the runtime options it was
  # supposed to gain (findings#168).
  defp start_prepared_frame_breach_task(reason, prepared, state, stage) do
    log_prepared_frame_breach(reason, prepared, state, stage)

    start_owner_retarget_error_task(
      prepared_frame_reseal_error(reason, prepared),
      prepared,
      state
    )
  end

  # `{:error, :invalid}` conflates "the signed digest no longer verifies" with
  # "the capability process is gone" (findings#165), but the two are still
  # separable here and deserve different answers. A frame whose digest still
  # verifies lost its capability to the hard 30 s TTL while it waited behind an
  # active turn: a transient owner-side condition the client should retry, and
  # the retryable answer this route already gave before the re-seal result
  # started travelling. Anything else is a gateway invariant breach and gets
  # the logged 5xx.
  defp prepared_frame_reseal_error(:invalid, %PreparedWebsocketFrame{} = prepared) do
    if WebsocketCodec.valid_prepared_frame?(prepared),
      do: owner_error(:owner_unavailable),
      else: prepared_frame_breach_error()
  end

  defp prepared_frame_reseal_error(_reason, %PreparedWebsocketFrame{}),
    do: prepared_frame_breach_error()

  defp prepared_frame_breach_error do
    %{
      status: 500,
      code: "server_error",
      message: "prepared websocket frame provenance could not be verified",
      param: nil
    }
  end

  defp log_prepared_frame_breach(reason, %PreparedWebsocketFrame{} = prepared, state, stage) do
    Logger.error(
      "prepared websocket frame reseal failed " <>
        "stage=#{stage} " <>
        "reason_code=#{DiagnosticTaxonomy.reason_code(reason) || "unknown"} " <>
        "frame_variant=#{prepared.variant} " <>
        "route_class=proxy_websocket " <>
        "codex_session_id=#{codex_session_id(state)}"
    )

    :ok
  end

  defp start_owner_retarget_error_task(reason, prepared, state) do
    parent = self()
    {:ok, pid, _direct_ref} = start_response_task(parent, {:owner_retarget_error, reason}, state)
    monitor = Process.monitor(pid)

    state
    |> track_response_task(pid, monitor)
    |> maybe_open_public_turn(prepared, pid)
    |> Map.put(:public_owner_retarget_error?, true)
  end

  defp handle_public_retarget_error_done(pid, {:error, reason}, state) do
    log_failed_native_websocket_turn(state, pid, reason)
    payload = encode_public_error(reason, state)
    {:push, {:text, payload}, finish_public_turn(state)}
  end

  defp handle_public_retarget_error_done(_pid, result, state) do
    handle_public_owner_response_done(result, state)
  end

  @spec maybe_mark_request_response_work_started(map(), term()) :: map()
  defp maybe_mark_request_response_work_started(state, payload) do
    if request_row_producing_prepared?(payload) do
      Map.put(state, :request_response_work_started?, true)
    else
      state
    end
  end

  defp owner_forwarded_socket?(state), do: Adapter.owner?(state)

  # A socket left open after its owner exited without crashing, the public
  # `/v1` socket always and a native one for a reason `note_owner_exit/2`
  # names, takes the session over as a new socket on it would before anything
  # of its next request reaches an owner: the native compaction reservation
  # while the frame is prepared, the replay preflight, the task's admission
  # (findings#276). Only a socket with nothing in flight does; a request queued
  # behind a turn meets the refusal, and the next one recovers. A failed
  # takeover leaves the socket as it was, so the request meets the refusal it
  # met before, and the next request tries again.
  defp maybe_recover_lost_owner(state) do
    if Adapter.owner_lost?(state) and not active_response_task?(state) and not public_turn_open?(state) and
         not Map.get(state, :websocket_owner_active_turn_reconnect?, false) and
         not is_map(Map.get(state, :websocket_owner_pending_handoff)) do
      case Adapter.recover_lost_owner(state) do
        {:ok, recovered} -> recovered
        {:error, _reason} -> state
      end
    else
      state
    end
  end

  defp active_response_task?(state), do: MapSet.size(Map.get(state, :tasks, MapSet.new())) > 0 or is_map(Map.get(state, :native_response_steering_active))

  defp tracked_response_task?(state, pid) when is_pid(pid) do
    MapSet.member?(Map.get(state, :tasks, MapSet.new()), pid)
  end

  defp tracked_response_task_pid(state) do
    state
    |> Map.get(:tasks, MapSet.new())
    |> Enum.find(&is_pid/1)
  end

  defp active_native_owner_turn_pid(state) do
    if owner_forwarded_socket?(state) and not Adapter.public_responses_stream?(state),
      do: reconnect_or_tracked_owner_turn_pid(state)
  end

  # The reconnect turn's pid names the active owner turn only while the socket
  # is still in that reconnect turn. Once its `:complete` cleared the flag, a
  # later turn on the socket is its own tracked task: resolving to the finished
  # reconnect turn attributed the later turn's frames and terminal to it, so
  # that task's delivery was never scheduled, it stayed tracked, and the next
  # frame queued behind it forever (findings#206 row 206-348, reproduced at
  # `80ee3cac4` after a redeemed pre-visible replay: the second turn after it
  # never answered).
  defp reconnect_or_tracked_owner_turn_pid(%{websocket_owner_active_turn_reconnect?: true, websocket_owner_reconnect_turn_pid: pid})
       when is_pid(pid),
       do: pid

  defp reconnect_or_tracked_owner_turn_pid(state) do
    case Map.get(state, :tasks, MapSet.new()) |> MapSet.to_list() do
      [pid] when is_pid(pid) -> pid
      _tasks -> nil
    end
  end

  defp public_response_payload?(%PreparedWebsocketFrame{} = prepared, state) do
    Adapter.public_responses_stream?(state) and
      request_row_producing_prepared?(prepared)
  end

  defp public_response_payload?(payload, state) when is_binary(payload) do
    Adapter.public_responses_stream?(state) and
      Adapter.request_row_producing_response_payload?(payload)
  end

  defp public_turn_open?(state), do: is_pid(Map.get(state, :public_response_task_pid))

  defp track_response_task(state, pid, monitor) when is_pid(pid) and is_reference(monitor) do
    state
    |> Map.update(:tasks, MapSet.new([pid]), &MapSet.put(&1, pid))
    |> Map.update(:task_monitors, %{pid => monitor}, &Map.put(&1, pid, monitor))
  end

  defp put_response_task_activity(state, pid, token) do
    Map.update(
      state,
      :response_task_activities,
      %{pid => token},
      &Map.put(&1, pid, token)
    )
  end

  defp response_task_activity?(state, pid) when is_pid(pid) do
    Map.has_key?(Map.get(state, :response_task_activities, %{}), pid)
  end

  defp maybe_schedule_response_delivery({:stop, reason, detail, state}, pid, _completion_source) do
    {:stop, reason, detail, complete_response_task_delivery_for_pid(state, pid)}
  end

  defp maybe_schedule_response_delivery({:stop, reason, detail, messages, state}, pid, _completion_source) do
    {:stop, reason, detail, messages, complete_response_task_delivery_for_pid(state, pid)}
  end

  defp maybe_schedule_response_delivery(result, pid, completion_source) do
    map_socket_result_state(result, fn state ->
      if response_delivery_safe?(result, state, pid, completion_source) do
        schedule_response_task_delivery(state, pid, :completed)
      else
        state
      end
    end)
  end

  # A successful processed acknowledgement is deliberately silent; it has no
  # generation terminal to deliver before releasing its tracked control task.
  defp response_delivery_safe?(_result, _state, _pid, :control_complete), do: true

  # Prewarm completes on this socket even when inference belongs to a remote
  # owner. Its local terminal is the delivery witness; no owner :complete
  # message will follow it to release the proxy task and queued generation.
  defp response_delivery_safe?(result, state, pid, :local_complete) do
    not match?({:ok, _state}, result) or response_task_terminal_accepted?(state, pid)
  end

  defp response_delivery_safe?(result, state, pid, _completion_source) do
    cond do
      local_owner_socket?(state) and match?({:ok, _state}, result) ->
        response_task_terminal_accepted?(state, pid)

      not owner_forwarded_socket?(state) and match?({:ok, _state}, result) ->
        response_task_terminal_accepted?(state, pid)

      not owner_forwarded_socket?(state) ->
        true

      Adapter.public_responses_stream?(state) ->
        Map.get(state, :public_response_task_pid) != pid

      true ->
        Map.get(state, :native_owner_terminal_delivered?, false)
    end
  end

  defp map_socket_result_state({:ok, state}, fun), do: {:ok, fun.(state)}
  defp map_socket_result_state({:push, frame, state}, fun), do: {:push, frame, fun.(state)}

  defp schedule_active_response_task_delivery(state) do
    state
    |> Map.get(:response_task_activities, %{})
    |> Map.keys()
    |> Enum.find(&tracked_response_task?(state, &1))
    |> then(fn pid ->
      outcome = if response_task_result_ready?(state, pid), do: :completed, else: :delivered
      schedule_response_task_delivery(state, pid, outcome)
    end)
  end

  defp schedule_response_task_delivery(state, pid, outcome \\ :delivered)

  defp schedule_response_task_delivery(state, pid, outcome) when is_pid(pid) do
    activities = Map.get(state, :response_task_activities, %{})
    scheduled = Map.get(state, :response_task_delivery_scheduled, MapSet.new())

    case Map.get(activities, pid) do
      token when is_reference(token) ->
        if MapSet.member?(scheduled, token) do
          put_response_task_delivery_outcome(state, pid, outcome)
        else
          send(self(), {:websocket_response_delivery_complete, pid, token})

          state
          |> Map.put(:response_task_delivery_scheduled, MapSet.put(scheduled, token))
          |> put_response_task_delivery_outcome(pid, outcome)
        end

      _unknown ->
        state
    end
  end

  defp schedule_response_task_delivery(state, _pid, _outcome), do: state

  defp put_response_task_delivery_outcome(state, pid, outcome) do
    Map.update(state, :response_task_delivery_outcomes, %{pid => outcome}, fn outcomes ->
      Map.update(outcomes, pid, outcome, &prefer_response_task_delivery_outcome(&1, outcome))
    end)
  end

  defp prefer_response_task_delivery_outcome(:completed, _new), do: :completed
  defp prefer_response_task_delivery_outcome(:aborted, _new), do: :aborted
  defp prefer_response_task_delivery_outcome(:delivered, new), do: new

  # Downstream delivery evidence is bookkeeping per response task: how many
  # client-visible frames the socket pushed for the turn and which terminal
  # class, if any, it pushed. It becomes one persisted receipt when the task's
  # delivery acknowledgement settles (naturally, on cancellation, or at socket
  # termination), which is after the gateway finalized the attempt row.
  defp new_downstream_delivery_evidence,
    do: %{frames: 0, terminal_class: nil, pushed_at: nil, skipped?: false, completed_items: 0, completed_item_digests: []}

  defp downstream_delivery_evidence(state, pid) do
    state
    |> Map.get(:downstream_delivery_evidence, %{})
    |> Map.get(pid, new_downstream_delivery_evidence())
  end

  defp update_downstream_delivery_evidence(state, pid, fun) when is_pid(pid) do
    evidence = fun.(downstream_delivery_evidence(state, pid))

    Map.update(
      state,
      :downstream_delivery_evidence,
      %{pid => evidence},
      &Map.put(&1, pid, evidence)
    )
  end

  defp clear_downstream_delivery_evidence(state, pid) do
    state
    |> Map.update(:downstream_delivery_evidence, %{}, &Map.delete(&1, pid))
    |> clear_task_delivery_handoffs(pid)
  end

  defp clear_task_delivery_handoffs(%{receipt_handoffs: handoffs} = state, pid),
    do: %{state | receipt_handoffs: Map.reject(handoffs, fn {_request, entry} -> entry.task == pid end)}

  defp clear_task_delivery_handoffs(state, _pid), do: state

  # Besides the count, the evidence keeps the highest class of frame pushed
  # (`DeliveryReceipt.frame_class/1`): a turn cut after only lifecycle, item or
  # part openings and deltas is resent identically by the released client, one
  # that pushed a completed item or a terminal is not (findings#232 row 232-203).
  # Every completed item pushed is also named by its bounded digest, in push
  # order: after such a cut the client resends the turn with exactly those items
  # appended (row 232-232). Both keys exist only once an item completed.
  defp count_downstream_frame(state, pid, data) when is_pid(pid) and is_binary(data) do
    if response_task_delivery_candidate?(state, pid) and
         not StreamProtocol.internal_control_event?(data) do
      class = DeliveryReceipt.frame_class(data)

      update_downstream_delivery_evidence(state, pid, fn evidence ->
        evidence
        |> Map.update!(:frames, &(&1 + 1))
        |> Map.put(:highest_class, DeliveryReceipt.higher_frame_class(Map.get(evidence, :highest_class), class))
        |> maybe_count_completed_item(class, data)
      end)
    else
      state
    end
  end

  defp count_downstream_frame(state, _pid, _data), do: state

  defp maybe_count_completed_item(evidence, "item_done", data) do
    count = Map.get(evidence, :completed_items, 0)
    digests = Map.get(evidence, :completed_item_digests, [])

    digests =
      if count < DeliveryReceipt.completed_item_digest_limit(),
        do: [DeliveryReceipt.completed_item_digest(data) | digests],
        else: digests

    Map.merge(evidence, %{completed_items: count + 1, completed_item_digests: digests})
  end

  defp maybe_count_completed_item(evidence, _class, _data), do: evidence

  defp count_public_downstream_frame(state, data),
    do: count_downstream_frame(state, Map.get(state, :public_response_task_pid), data)

  defp record_downstream_terminal(state, pid, class) when is_pid(pid) and is_binary(class) do
    if response_task_delivery_candidate?(state, pid) do
      update_downstream_delivery_evidence(state, pid, fn
        %{terminal_class: nil} = evidence ->
          %{evidence | terminal_class: class, pushed_at: DateTime.utc_now()}

        evidence ->
          evidence
      end)
    else
      state
    end
  end

  defp record_downstream_terminal(state, _pid, _class), do: state

  defp record_public_downstream_terminal(state, class),
    do: record_downstream_terminal(state, Map.get(state, :public_response_task_pid), class)

  # The terminal class the client was sent: the public route rewrites a
  # provider terminal before it pushes it (a usage-limit `response.failed`
  # goes out as the `error` event), and the receipt names what was pushed
  # (findings#206 row 206-598). A pushed frame that is no terminal of its own
  # keeps the class of the provider frame it carries.
  defp pushed_public_terminal_class(normalized, data),
    do: DeliveryReceipt.terminal_class(normalized) || DeliveryReceipt.terminal_class(data)

  # The public route's own record that the client was sent its turn's
  # terminal: an SDK closes the moment that terminal arrives, while the turn's
  # task is still settling, and the receipt of that turn used to say `aborted`
  # (findings#225 row 225-240, openai-node `ResponsesWS`, for
  # `response.completed`; findings#206 row 206-598 for the `error` event of a
  # refused turn). It feeds only the termination receipt
  # (`termination_receipt_outcome/3`), never the task's acknowledgement, which
  # keeps reading `response_task_completed_terminals` (row 225-130 changed only
  # the receipt).
  defp maybe_mark_public_pushed_terminal(state, normalized, data) do
    pid = Map.get(state, :public_response_task_pid)

    if is_pid(pid) and is_binary(pushed_public_terminal_class(normalized, data)),
      do: Map.update(state, :public_pushed_terminals, MapSet.new([pid]), &MapSet.put(&1, pid)),
      else: state
  end

  defp forget_public_pushed_terminal(%{public_pushed_terminals: pids} = state, pid),
    do: %{state | public_pushed_terminals: MapSet.delete(pids, pid)}

  defp forget_public_pushed_terminal(state, _pid), do: state

  defp maybe_record_skipped_downstream_terminal(state, pid, data) when is_pid(pid) do
    with true <- tracked_response_task?(state, pid),
         class when is_binary(class) <- DeliveryReceipt.terminal_class(data) do
      update_downstream_delivery_evidence(state, pid, fn
        %{terminal_class: nil} = evidence ->
          %{evidence | terminal_class: class, skipped?: true}

        evidence ->
          evidence
      end)
    else
      _not_skipped -> state
    end
  end

  defp remember_delivery_handoff(state, task, identity, token) do
    state
    |> Map.put(:receipt_handoff_socket, self())
    |> Map.update(:receipt_handoffs, %{identity.request_id => %{task: task, identity: identity, token: token}}, &Map.put(&1, identity.request_id, %{task: task, identity: identity, token: token}))
  end

  defp absorb_delivery_handoffs(state) do
    receive do
      {:downstream_receipt_enrolled, task, identity, token} when is_pid(task) and is_reference(token) ->
        state |> remember_delivery_handoff(task, identity, token) |> absorb_delivery_handoffs()
    after
      0 -> state
    end
  end

  defp record_downstream_delivery_receipt(state, pid, ack_outcome) do
    state
    |> Map.get(:direct_cleanup_receipts, %{})
    |> Map.get(pid)
    |> record_downstream_delivery_receipt(
      written_delivery_evidence(pid, downstream_delivery_evidence(state, pid)),
      state,
      ack_outcome
    )
  end

  # Every WebSock callback starts after Bandit wrote what the previous one
  # pushed, so while no write has failed the evidence at a callback's entry is
  # evidence of frames that reached the connection
  # (`WebsocketDownstreamWriteWatch`, findings#232 row 232-256).
  defp confirm_written_delivery_evidence(state) do
    evidence = Map.get(state, :downstream_delivery_evidence, %{})

    evidence =
      case Map.get(state, :native_response_steering_active) do
        %{identity: identity, evidence: receipt} -> Map.put(evidence, {state.native_response_steering, identity.request_id}, receipt)
        _none -> evidence
      end

    WebsocketDownstreamWriteWatch.confirm(evidence)
  end

  # Once a write failed, a receipt records what was written before it: the
  # task's evidence as last confirmed, with the failure's class unless that
  # evidence already holds a terminal it pushed (then the client was written
  # the whole turn before the failure). Bandit discards the result of every
  # pushed frame's write, so without this a client that stopped reading got
  # `delivered` with every frame counted and its resend was refused. The moment
  # the failure was reported goes with its class: the client-retry window of
  # such a turn starts there (findings#232 row 232-261).
  defp written_delivery_evidence(pid, evidence) do
    case WebsocketDownstreamWriteWatch.failure() do
      nil ->
        evidence

      failure ->
        written =
          case WebsocketDownstreamWriteWatch.confirmed() do
            %{^pid => written} -> written
            _none -> new_downstream_delivery_evidence()
          end

        if pushed_terminal_evidence?(written),
          do: written,
          else: Map.merge(written, %{write_failure: failure, write_failed_at: WebsocketDownstreamWriteWatch.failed_at()})
    end
  end

  defp pushed_terminal_evidence?(%{terminal_class: class} = evidence) when is_binary(class), do: Map.get(evidence, :skipped?) != true
  defp pushed_terminal_evidence?(_evidence), do: false

  defp record_downstream_delivery_receipt(
         %{request_id: _request_id} = cleanup,
         evidence,
         state,
         ack
       ),
       do: record_downstream_delivery_receipt(cleanup, evidence, state, ack, :fallback)

  defp record_downstream_delivery_receipt(_cleanup, _evidence, _state, _ack), do: :ok

  defp record_downstream_delivery_receipt(%{request_id: request_id} = cleanup, evidence, state, ack, recipient) do
    state = resolve_delivery_handoff(state, cleanup)

    {context, receipt} = downstream_delivery_packet(cleanup, evidence, state, ack)

    case Map.get(Map.get(state, :receipt_handoffs, %{}), request_id) do
      %{token: token, identity: identity} when state.receipt_handoff_socket == self() ->
        recipient = native_receipt_recipient(state, identity, ack, recipient)
        result = DeliveryReceiptHandoff.publish(token, context, receipt, recipient, name: response_task_activity_registry(state))
        if result != :ok, do: Logger.warning("websocket delivery receipt handoff failed reason=unavailable")
        :ok

      %{token: token} ->
        _result = DeliveryReceiptHandoff.settle_cleanup(token, context, receipt, name: response_task_activity_registry(state))
        :ok

      _legacy ->
        DeliveryReceipt.record(context, receipt)
    end
  end

  defp downstream_delivery_packet(%{request_id: request_id} = cleanup, evidence, state, ack) do
    context =
      %{
        request_id: request_id,
        attempt_id: Map.get(cleanup, :attempt_id),
        replay_generation: Map.get(cleanup, :replay_generation),
        delivery_failure: Map.get(cleanup, :delivery_failure),
        codex_session_id: codex_session_id(state)
      }

    receipt =
      %{
        outcome: downstream_delivery_outcome(ack, evidence),
        terminal_class: evidence.terminal_class,
        pushed_at: evidence.pushed_at,
        frames_after_visible: evidence.frames,
        highest_frame_class: highest_pushed_frame_class(evidence)
      }
      |> Map.merge(pushed_completed_items(evidence))
      |> Map.merge(Map.take(evidence, [:write_failure, :write_failed_at, :incomplete_reason, :end_turn]))
      |> DeliveryReceipt.build()

    {context, receipt}
  end

  defp downstream_delivery_packet(_cleanup, _evidence, _state, _ack), do: nil

  defp resolve_delivery_handoff(state, cleanup) do
    identity = Map.take(cleanup, [:request_id, :attempt_id, :replay_generation])

    case ActivityRegistry.delivery_receipt_token(identity, name: response_task_activity_registry(state)) do
      {:ok, token} -> remember_delivery_handoff(state, get_in(state, [:receipt_handoffs, identity.request_id, :task]) || self(), identity, token)
      :unknown -> state
    end
  end

  defp acknowledge_legacy_native_delivery(state, lane, identity, outcome) do
    state = resolve_delivery_handoff(state, identity)
    unless Map.has_key?(Map.get(state, :receipt_handoffs, %{}), identity.request_id), do: NativeResponseSteering.delivery_complete(lane, identity, outcome)
  end

  defp native_receipt_recipient(%{native_response_steering: lane, native_response_steering_active: %{identity: identity}}, identity, outcome, :fallback),
    do: {:native, lane, identity, outcome}

  defp native_receipt_recipient(_state, _identity, _outcome, recipient), do: recipient

  defp handoff_response_task_delivery(state, pid, ack_pid, token, outcome, receipt_outcome) do
    cleanup = get_in(state, [:direct_cleanup_receipts, pid])
    state = if is_map(cleanup), do: resolve_delivery_handoff(state, cleanup), else: state
    evidence = written_delivery_evidence(pid, downstream_delivery_evidence(state, pid))

    if is_map(cleanup) and Map.has_key?(Map.get(state, :receipt_handoffs, %{}), cleanup.request_id) do
      record_downstream_delivery_receipt(cleanup, evidence, state, receipt_outcome, {:response_task, ack_pid, token, outcome})
    else
      acknowledge_response_task_delivery(ack_pid, token, outcome)

      unless recorded_legacy_termination_receipt?(state, pid, cleanup, evidence, receipt_outcome),
        do: record_downstream_delivery_receipt(state, pid, receipt_outcome)

      :ok
    end
  end

  # A digest that could not be derived stays in the list as `nil` and is
  # dropped by the receipt, so the list no longer matches the count.
  defp pushed_completed_items(%{completed_items: 0, completed_item_digests: [], terminal_class: "response.incomplete", incomplete_reason: "content_filter", skipped?: false}),
    do: %{completed_items: 0, completed_item_digests: []}

  defp pushed_completed_items(%{completed_items: count, completed_item_digests: digests}) when is_integer(count) and count > 0,
    do: %{completed_items: count, completed_item_digests: Enum.reverse(digests)}

  defp pushed_completed_items(_evidence), do: %{}

  # A terminal the socket pushed itself (its own error frame) is recorded only
  # as `terminal_class`; it ranks as a terminal here too. A skipped terminal was
  # never pushed.
  defp highest_pushed_frame_class(%{terminal_class: class} = evidence) when is_binary(class) do
    if Map.get(evidence, :skipped?) == true,
      do: Map.get(evidence, :highest_class),
      else: DeliveryReceipt.higher_frame_class(Map.get(evidence, :highest_class), "terminal")
  end

  defp highest_pushed_frame_class(evidence), do: Map.get(evidence, :highest_class)

  defp downstream_delivery_outcome(:aborted, _evidence), do: "aborted"
  defp downstream_delivery_outcome(_ack, %{write_failure: _failure}), do: "aborted"
  defp downstream_delivery_outcome(_ack, %{skipped?: true}), do: "skipped"

  defp downstream_delivery_outcome(_ack, %{terminal_class: class}) when is_binary(class),
    do: "delivered"

  defp downstream_delivery_outcome(_ack, _evidence), do: "completed"

  # A task that never registered an activity token (a local owner turn whose
  # result is not owner-completion-pending) gets no delivery acknowledgement,
  # so its receipt settles with the gateway result instead.
  defp unacknowledged_delivery_cleanup_receipt(state, pid) do
    if tracked_response_task?(state, pid) and not response_task_activity?(state, pid) do
      Map.get(Map.get(state, :direct_cleanup_receipts, %{}), pid)
    end
  end

  defp maybe_record_unacknowledged_delivery(result, _pid, nil), do: result

  defp maybe_record_unacknowledged_delivery({:ok, state}, pid, cleanup),
    do: {:ok, settle_unacknowledged_delivery(state, pid, cleanup, false)}

  defp maybe_record_unacknowledged_delivery({:push, frame, state}, pid, cleanup),
    do: {:push, frame, settle_unacknowledged_delivery(state, pid, cleanup, true)}

  defp maybe_record_unacknowledged_delivery(result, _pid, _cleanup), do: result

  # A frame pushed together with the gateway result is the socket's own error
  # terminal for the turn.
  defp settle_unacknowledged_delivery(state, pid, cleanup, pushed_error_frame?) do
    if response_task_activity?(state, pid) do
      state
    else
      evidence = downstream_delivery_evidence(state, pid)

      evidence =
        if pushed_error_frame? and is_nil(evidence.terminal_class),
          do: %{evidence | terminal_class: "error", pushed_at: DateTime.utc_now()},
          else: evidence

      if pushed_error_frame?,
        do: :ok = defer_error_frame_receipt(pid, cleanup, evidence),
        else: :ok = record_downstream_delivery_receipt(cleanup, written_delivery_evidence(pid, evidence), state, :completed)

      clear_downstream_delivery_evidence(state, pid)
    end
  end

  # Bandit writes the socket's own error frame after the callback that pushes
  # it returned, so a receipt recorded in that callback could not see a failure
  # of that very write and said `delivered` for an error the client never got
  # (findings#232 row 232-263). The receipt waits for the next callback, or for
  # termination, both of which run after that write: a failure of it is known
  # there, and the evidence last confirmed (at the entry of the callback that
  # pushed the frame) is what was written before it. A message to the socket
  # itself makes sure a next callback comes. Kept in the process dictionary,
  # like the write watch, never in the socket state map.
  @error_frame_receipts_key {__MODULE__, :error_frame_receipts}

  defp defer_error_frame_receipt(pid, cleanup, evidence) do
    _previous = Process.put(@error_frame_receipts_key, Map.put(pending_error_frame_receipts(), pid, {cleanup, evidence}))
    send(self(), {__MODULE__, :error_frame_written})
    :ok
  end

  defp pending_error_frame_receipts, do: Process.get(@error_frame_receipts_key, %{})

  defp record_written_error_frame_receipts(state) do
    case Process.delete(@error_frame_receipts_key) do
      pending when is_map(pending) ->
        Enum.each(pending, fn {pid, {cleanup, evidence}} ->
          :ok = record_downstream_delivery_receipt(cleanup, written_delivery_evidence(pid, evidence), state, :completed)
        end)

      nil ->
        :ok
    end
  end

  defp complete_response_task_delivery(state, pid, token) do
    case Map.get(Map.get(state, :response_task_activities, %{}), pid) do
      ^token ->
        ack_pid = Map.get(Map.get(state, :response_task_delivery_recipients, %{}), pid, pid)
        outcome = Map.get(Map.get(state, :response_task_delivery_outcomes, %{}), pid, :delivered)

        :ok = handoff_response_task_delivery(state, pid, ack_pid, token, outcome, outcome)

        _trace =
          NativeCompactionTrace.emit(:delivery_finished, %{
            pid_role: :response_task,
            response_task_pid: pid,
            activity_token: token,
            outcome: outcome
          })

        state
        |> Map.update(:response_task_activities, %{}, &Map.delete(&1, pid))
        |> Map.update(
          :response_task_delivery_scheduled,
          MapSet.new(),
          &MapSet.delete(&1, token)
        )
        |> Map.update(:response_task_delivery_recipients, %{}, &Map.delete(&1, pid))
        |> Map.update(:response_task_delivery_outcomes, %{}, &Map.delete(&1, pid))
        |> Map.update(:response_task_results_ready, MapSet.new(), &MapSet.delete(&1, pid))
        |> Map.update(:response_task_terminals_accepted, MapSet.new(), &MapSet.delete(&1, pid))
        |> Map.update(:response_task_completed_terminals, MapSet.new(), &MapSet.delete(&1, pid))
        |> forget_public_pushed_terminal(pid)
        |> clear_downstream_delivery_evidence(pid)
        |> do_remove_tracked_response_task(pid)
        |> remove_native_turn_output(pid)
        |> Map.put(:native_owner_terminal_delivered?, false)
        |> maybe_start_queued_response_task()

      _stale ->
        state
    end
  end

  defp complete_response_task_delivery_for_pid(state, pid) do
    case Map.get(Map.get(state, :response_task_activities, %{}), pid) do
      token when is_reference(token) -> complete_response_task_delivery(state, pid, token)
      _unknown -> state
    end
  end

  # Acknowledges, at termination, every task whose acknowledgement is the one
  # its recipient will act on and records that task's delivery receipt; every
  # task gets exactly one receipt (findings#225, row 225-100):
  #
  # * a task that is its own recipient (a tracked task has handed its result
  #   off; a local owner task sent its activity token together with its
  #   result) is parked on this acknowledgement and consumes it; it is
  #   remembered so the drain's re-acknowledgement records nothing;
  # * a cancellation watcher in the owner-drained flow consumes it;
  # * a running tracked task's cancellation watcher ignores a delivery
  #   acknowledgement outside that flow, so it records nothing here: the drain
  #   acknowledges and records the task with its real result once it hands its
  #   result off, and a task that never does gets its `aborted` receipt when the
  #   drains are over (`record_unreported_termination_receipts/1`).
  defp acknowledge_response_task_cleanup(state) do
    registry = response_task_activity_registry(state)

    state
    |> Map.get(:tasks, MapSet.new())
    |> Enum.reduce(state, &acknowledge_terminating_response_task(&2, registry, &1))
  end

  defp acknowledge_terminating_response_task(state, registry, pid) do
    case terminate_delivery_target(state, pid, registry) do
      {:ok, token, ^pid, _status} ->
        acknowledge_and_remember(state, registry, pid, token)

      {:ok, token, ack_pid, status} when status in [:cancelling, :socket_state] ->
        acknowledge_and_record_termination(state, registry, pid, token, ack_pid)

      {:ok, token, ack_pid, _running} ->
        ResponseTask.acknowledge_delivery(ack_pid, token, :aborted)
        put_termination_receipt_pending(state, pid)

      :unknown ->
        record_termination_receipt(state, pid, termination_receipt_outcome(state, pid, :aborted))
    end
  end

  defp acknowledge_and_remember(state, registry, pid, token) do
    result = acknowledge_and_record_termination(state, registry, pid, token, pid)
    cleanup = get_in(state, [:direct_cleanup_receipts, pid])
    state = if is_map(cleanup), do: resolve_delivery_handoff(state, cleanup), else: state
    request_id = if is_map(cleanup), do: cleanup.request_id
    if Map.has_key?(Map.get(state, :receipt_handoffs, %{}), request_id), do: remember_termination_receipt(result, pid), else: result
  end

  defp receipt_recorded_at_termination?(state, pid) do
    MapSet.member?(Map.get(state, :terminate_pending_receipts, MapSet.new()), pid) or
      MapSet.member?(Map.get(state, :terminate_acknowledged_tasks, MapSet.new()), pid)
  end

  defp put_termination_receipt_pending(state, pid),
    do: Map.update(state, :terminate_pending_receipts, MapSet.new([pid]), &MapSet.put(&1, pid))

  defp record_unreported_termination_receipts(state) do
    state
    |> Map.get(:terminate_pending_receipts, MapSet.new())
    |> Enum.each(&record_downstream_delivery_receipt(state, &1, termination_receipt_outcome(state, &1, :aborted)))
  end

  defp acknowledge_and_record_termination(state, registry, pid, token, ack_pid) do
    original_state = state
    outcome = response_task_cleanup_outcome(state, pid, token, ack_pid, registry)
    cleanup = get_in(state, [:direct_cleanup_receipts, pid])
    state = if is_map(cleanup), do: resolve_delivery_handoff(state, cleanup), else: state

    if is_map(cleanup) and Map.has_key?(Map.get(state, :receipt_handoffs, %{}), cleanup.request_id) do
      :ok = handoff_response_task_delivery(state, pid, ack_pid, token, outcome, termination_receipt_outcome(state, pid, outcome))
      original_state
    else
      acknowledge_response_task_delivery(ack_pid, token, outcome)
      record_termination_receipt(state, pid, termination_receipt_outcome(state, pid, outcome))
    end
  end

  defp record_termination_receipt(state, pid, outcome) do
    original_state = state
    cleanup = get_in(state, [:direct_cleanup_receipts, pid])
    state = if is_map(cleanup), do: resolve_delivery_handoff(state, cleanup), else: state
    evidence = written_delivery_evidence(pid, downstream_delivery_evidence(state, pid))

    cond do
      is_map(cleanup) and Map.has_key?(Map.get(state, :receipt_handoffs, %{}), cleanup.request_id) ->
        :ok = record_downstream_delivery_receipt(cleanup, evidence, state, outcome)
        remember_termination_receipt(original_state, pid)

      legacy_receipt_context?(cleanup) ->
        packet = downstream_delivery_packet(cleanup, evidence, state, outcome)
        {context, receipt} = packet

        case DeliveryReceipt.record_result(context, receipt) do
          :ok -> state |> Map.update(:terminate_legacy_receipt_proofs, %{pid => packet}, &Map.put(&1, pid, packet)) |> remember_termination_receipt(pid)
          {:error, _reason} -> state
        end

      true ->
        :ok = record_downstream_delivery_receipt(state, pid, outcome)
        original_state
    end
  end

  defp legacy_receipt_context?(%{attempt_id: attempt} = cleanup) when is_binary(attempt), do: is_nil(Map.get(cleanup, :replay_generation))
  defp legacy_receipt_context?(_cleanup), do: false

  defp remember_termination_receipt(state, pid),
    do: Map.update(state, :terminate_acknowledged_tasks, MapSet.new([pid]), &MapSet.put(&1, pid))

  # The transient proof is bounded by this terminating socket's tasks. An ACK or
  # log alone proves no SQL write; only the exact successfully persisted legacy
  # metadata packet may suppress a repeat operation while a late task still
  # receives its ACK. Generation-authorized persistence can return a no-write
  # disposition, so it never creates this legacy proof.
  defp recorded_legacy_termination_receipt?(state, pid, cleanup, evidence, outcome) when is_map(cleanup) do
    MapSet.member?(Map.get(state, :terminate_acknowledged_tasks, MapSet.new()), pid) and
      get_in(state, [:terminate_legacy_receipt_proofs, pid]) == downstream_delivery_packet(cleanup, evidence, state, outcome)
  end

  defp recorded_legacy_termination_receipt?(_state, _pid, _cleanup, _evidence, _outcome), do: false

  # A terminating socket acknowledges a task whose result it never saw
  # `:aborted` (it cannot certify a settlement it did not observe, findings#225
  # row 225-105). The delivery receipt records what the client received
  # instead: an accepted completed terminal, a public terminal, or a written
  # content-filter terminal keeps the ordinary delivered-receipt contract.
  # Native steering additionally preserves a confirmed steered incomplete;
  # successors use their own exact request-bound write evidence and ACK.
  defp termination_receipt_outcome(state, pid, :aborted) do
    native_steering = match?(%{incomplete_reason: "steered"}, downstream_delivery_evidence(state, pid)) or Map.get(downstream_delivery_evidence(state, pid), :native_steering_error?, false)

    if MapSet.member?(Map.get(state, :response_task_completed_terminals, MapSet.new()), pid) or
         MapSet.member?(Map.get(state, :public_pushed_terminals, MapSet.new()), pid) or
         written_content_filter_terminal?(state, pid) or
         (native_steering and native_terminal_delivery_outcome(pid, downstream_delivery_evidence(state, pid)) == :delivered),
       do: :delivered,
       else: :aborted
  end

  defp termination_receipt_outcome(_state, _pid, outcome), do: outcome

  # The write watch confirms evidence at the next WebSock callback only after
  # Bandit wrote the preceding push and its driver queue drained. The exact
  # task or successor key is the authority, not another turn's terminal, its
  # provider outcome, or the task's cleanup result. A later failed write keeps
  # an already confirmed terminal; a failed/skipped terminal never qualifies.
  @spec native_terminal_delivery_outcome(downstream_delivery_key(), map()) :: :delivered | :aborted
  defp native_terminal_delivery_outcome(key, evidence) do
    confirmed = WebsocketDownstreamWriteWatch.confirmed()

    written? =
      case confirmed_task_evidence(confirmed, key) do
        %{terminal_class: class, pushed_at: %DateTime{}, skipped?: false} when is_binary(class) ->
          pushed_terminal_evidence?(written_delivery_evidence(key, evidence))

        _unconfirmed ->
          content_filter_terminal_written_before_close?(confirmed, key, evidence)
      end

    if written?, do: :delivered, else: :aborted
  end

  # Codex closes immediately after reading a content-filter terminal, before
  # settlement acknowledgement. That changes cleanup, not the written facts.
  defp written_content_filter_terminal?(state, pid) do
    evidence = downstream_delivery_evidence(state, pid)

    case WebsocketDownstreamWriteWatch.confirmed() do
      %{^pid => %{terminal_class: "response.incomplete", incomplete_reason: "content_filter", pushed_at: %DateTime{}, skipped?: false}} -> pushed_terminal_evidence?(written_delivery_evidence(pid, evidence))
      confirmed -> content_filter_terminal_written_before_close?(confirmed, pid, evidence)
    end
  end

  # The client's close can also be processed between the terminal's write and
  # the write watch's reading right after it: the port is gone, the reading
  # cannot tell, and the terminal stayed unconfirmed, so the guided retry of a
  # client that had read it answered 409 duplicate_turn (findings#315, traced
  # on a natural failure). The terminal still counts as written when no write
  # failed, it is the only frame of the turn left unconfirmed, and the driver
  # queue was read empty right before its write
  # (`WebsocketDownstreamWriteWatch.closed_before_latest_write_read?/0`): the
  # frame then went to the kernel directly. What remains is a partial write
  # into a full send buffer with the client closing in that same instant; such
  # a client never read the content-filter terminal, so it cannot send the
  # guided retry this receipt authorizes, and every other resend of the turn
  # is answered the same whatever the receipt says.
  defp content_filter_terminal_written_before_close?(confirmed, pid, %{terminal_class: "response.incomplete", incomplete_reason: "content_filter", pushed_at: %DateTime{}, skipped?: false} = evidence) do
    WebsocketDownstreamWriteWatch.closed_before_latest_write_read?() and
      only_terminal_unconfirmed?(confirmed_task_evidence(confirmed, pid), evidence)
  end

  defp content_filter_terminal_written_before_close?(_confirmed, _pid, _evidence), do: false

  defp confirmed_task_evidence(%{} = confirmed, pid), do: Map.get(confirmed, pid, new_downstream_delivery_evidence())
  defp confirmed_task_evidence(_none, _pid), do: new_downstream_delivery_evidence()

  # Everything the task pushed before its terminal was confirmed: the terminal
  # added exactly one frame and no completed item.
  defp only_terminal_unconfirmed?(%{terminal_class: nil, frames: frames} = before, %{frames: total} = evidence),
    do: frames + 1 == total and Map.get(before, :completed_items, 0) == Map.get(evidence, :completed_items, 0) and Map.get(before, :completed_item_digests, []) == Map.get(evidence, :completed_item_digests, [])

  defp only_terminal_unconfirmed?(_before, _evidence), do: false

  # The authoritative target with its registry status; a task the registry
  # does not track answers from the socket's own state.
  defp terminate_delivery_target(state, pid, registry) do
    case ActivityRegistry.delivery_target(pid, name: registry) do
      {:ok, _token, _ack_pid, _status} = target -> target
      :unknown -> socket_state_delivery_target(state, pid)
    end
  catch
    :exit, _reason -> socket_state_delivery_target(state, pid)
  end

  defp socket_state_delivery_target(state, pid) do
    case state_delivery_target(state, pid) do
      {:ok, token, ack_pid} -> {:ok, token, ack_pid, :socket_state}
      :unknown -> :unknown
    end
  end

  defp response_task_cleanup_outcome(state, pid, token, pid, registry) do
    completed? =
      MapSet.member?(Map.get(state, :response_task_completed_terminals, MapSet.new()), pid)

    if completed? and Map.get(Map.get(state, :response_task_cleanup_results, %{}), pid) == :ok and
         uncancelled_delivery_target?(state, pid, token, registry),
       do: :completed,
       else: :aborted
  catch
    :exit, _reason -> :aborted
  end

  defp response_task_cleanup_outcome(_state, _pid, _token, _ack_pid, _registry), do: :aborted

  # The task itself is the admitted, uncancelled recipient of this token. The
  # activity registry is the authority for the tasks it tracks; a local owner
  # task is never registered there, so for it the socket's own state is: the
  # token it learned from the task and no cancellation recipient recorded for
  # it. Without the second arm a local owner turn whose completion reached the
  # socket only while it terminated was always acknowledged `:aborted`, so a
  # delivered turn retired its execution as `process_down` (findings#217, row
  # 217-60).
  defp uncancelled_delivery_target?(state, pid, token, registry) do
    case ActivityRegistry.delivery_target(pid, name: registry) do
      {:ok, ^token, ^pid, :admitted} ->
        true

      :unknown ->
        Map.get(Map.get(state, :response_task_activities, %{}), pid) == token and
          not Map.has_key?(Map.get(state, :response_task_delivery_recipients, %{}), pid) and
          Map.get(Map.get(state, :response_task_delivery_outcomes, %{}), pid) != :aborted

      _cancelled_or_other ->
        false
    end
  end

  defp put_response_task_cleanup_result(state, pid, result) do
    if tracked_response_task?(state, pid) do
      outcome = response_task_cleanup_result(result)

      Map.update(
        state,
        :response_task_cleanup_results,
        %{pid => outcome},
        &Map.put(&1, pid, outcome)
      )
    else
      state
    end
  end

  defp response_task_cleanup_result({:response_task_failure, {:error, _reason}}),
    do: :task_exception

  defp response_task_cleanup_result(:ok), do: :ok
  defp response_task_cleanup_result({:ok, _result}), do: :ok

  defp response_task_cleanup_result({:socket_response_result, _source, result}),
    do: response_task_cleanup_result(result)

  defp response_task_cleanup_result({:response_task_result, result}),
    do: response_task_cleanup_result(result)

  defp response_task_cleanup_result(_result), do: :error

  defp await_response_task_cleanup_results(state) do
    tasks = Map.get(state, :tasks, MapSet.new())
    monitors = Map.new(tasks, &{&1, Process.monitor(&1)})
    deadline = response_task_deadline(@pre_cleanup_response_task_drain_ms)
    await_response_task_cleanup_results(state, tasks, monitors, %{}, deadline)
  end

  # A task that has reported both its activity token and its result is parked
  # on the delivery acknowledgement this termination sends after the drain,
  # so the drain ends once every remaining task is parked or gone. A turn that
  # completed while its messages were still unprocessed leaves the token in
  # the mailbox; the activity registry never tracks a local owner task, so the
  # token is learned here. Preserve it if the result arrives in the next drain
  # phase: the task may be preempted between its activity and result sends.
  defp await_response_task_cleanup_results(state, tasks, monitors, activities, deadline) do
    if Enum.all?(tasks, &response_task_awaiting_delivery_ack?(state, &1)) do
      demonitor_response_tasks(monitors)
      {tasks, state}
    else
      receive do
        {:native_response_steering_prepare, caller, _ref, _context, _callbacks} = message when is_map_key(monitors, caller) ->
          {:ok, state} = handle_socket_info(message, state)
          await_response_task_cleanup_results(state, tasks, monitors, activities, deadline)

        {:websocket_response_activity, pid, token}
        when is_map_key(monitors, pid) and is_reference(token) ->
          activities = Map.put(activities, pid, token)
          await_response_task_cleanup_results(state, tasks, monitors, activities, deadline)

        {:codex_response_done, pid, result} when is_map_key(monitors, pid) ->
          state =
            state
            |> put_response_task_cleanup_result(pid, result)
            |> put_drained_response_task_activity(pid, Map.get(activities, pid))

          await_response_task_cleanup_results(state, tasks, monitors, activities, deadline)

        {:direct_request_cleanup, pid, ref, receipt} when is_map_key(monitors, pid) ->
          state = accept_direct_cleanup(state, pid, ref, receipt)
          await_response_task_cleanup_results(state, tasks, monitors, activities, deadline)

        {:DOWN, ref, :process, pid, _reason}
        when is_map_key(monitors, pid) and :erlang.map_get(monitors, pid) == ref ->
          tasks = remove_response_task(tasks, monitors, pid)
          await_response_task_cleanup_results(state, tasks, monitors, activities, deadline)
      after
        response_task_wait_timeout(deadline) ->
          demonitor_response_tasks(monitors)

          {tasks, Map.put(state, :pending_cleanup_activities, activities)}
      end
    end
  end

  defp response_task_awaiting_delivery_ack?(state, pid) do
    response_task_activity?(state, pid) and
      Map.has_key?(Map.get(state, :response_task_cleanup_results, %{}), pid)
  end

  defp put_drained_response_task_activity(state, pid, token) when is_reference(token) do
    if tracked_response_task?(state, pid) and not response_task_activity?(state, pid),
      do: put_response_task_activity(state, pid, token),
      else: state
  end

  defp put_drained_response_task_activity(state, _pid, _token), do: state

  defp authoritative_response_task_activity?(state, pid) do
    match?(
      {:ok, _token, _ack_pid},
      authoritative_delivery_target(state, pid, response_task_activity_registry(state))
    )
  end

  defp authoritative_delivery_target(state, pid, registry) do
    case ActivityRegistry.delivery_target(pid, name: registry) do
      {:ok, token, ack_pid, _status} -> {:ok, token, ack_pid}
      :unknown -> state_delivery_target(state, pid)
    end
  catch
    :exit, _reason -> state_delivery_target(state, pid)
  end

  defp state_delivery_target(state, pid) do
    case Map.get(Map.get(state, :response_task_activities, %{}), pid) do
      token when is_reference(token) ->
        ack_pid = Map.get(Map.get(state, :response_task_delivery_recipients, %{}), pid, pid)
        {:ok, token, ack_pid}

      _unknown ->
        :unknown
    end
  end

  defp response_task_activity_registry(state) do
    Map.get(state, :response_task_activity_registry, ActivityRegistry)
  end

  defp handle_cancelled_response_activity(state, pid, token, ack_pid) do
    case Map.get(Map.get(state, :response_task_activities, %{}), pid) do
      ^token ->
        if natural_response_delivery_scheduled?(state, pid) do
          {:ok, state}
        else
          deliver_cancelled_response_activity(state, pid, ack_pid)
        end

      _stale ->
        {:ok, state}
    end
  end

  defp deliver_cancelled_response_activity(state, pid, ack_pid) do
    {:ok, payload} = WebsocketOwnerContract.safe_error_payload(:owner_drained, nil)

    state =
      state
      |> record_downstream_terminal(pid, "error")
      |> Map.update(
        :response_task_delivery_recipients,
        %{pid => ack_pid},
        &Map.put(&1, pid, ack_pid)
      )
      |> put_response_task_delivery_outcome(pid, :aborted)

    if Adapter.public_responses_stream?(state) do
      state =
        state
        |> Map.put(:websocket_owner_drain_observed?, true)
        |> abort_public_turn(:owner_drained)
        |> schedule_response_task_delivery(pid, :aborted)

      {:push, {:text, encode_public_error(payload, state)}, state}
    else
      state =
        state
        |> Map.put(:websocket_owner_drain_observed?, true)
        |> reset_owner_turn_output()
        |> schedule_response_task_delivery(pid, :aborted)

      {:push, {:text, CodexPooler.JSON.encode!(Adapter.websocket_error(payload))}, state}
    end
  end

  defp acknowledge_response_task_delivery(ack_pid, token, outcome)
       when outcome in [:completed, :aborted],
       do: ResponseTask.acknowledge_delivery(ack_pid, token, outcome)

  defp acknowledge_response_task_delivery(ack_pid, token, _outcome),
    do: ResponseTask.acknowledge_delivery(ack_pid, token)

  defp mark_response_task_result_ready(state, pid) do
    if response_task_delivery_candidate?(state, pid) do
      Map.update(
        state,
        :response_task_results_ready,
        MapSet.new([pid]),
        &MapSet.put(&1, pid)
      )
    else
      state
    end
  end

  defp response_task_result_ready?(state, pid) when is_pid(pid) do
    MapSet.member?(Map.get(state, :response_task_results_ready, MapSet.new()), pid)
  end

  defp response_task_result_ready?(_state, _pid), do: false

  defp maybe_accept_response_task_terminal(state, pid, data) do
    with true <- response_task_delivery_candidate?(state, pid),
         {:ok, outcome} <- StreamProtocol.terminal_outcome(data) do
      _trace =
        NativeCompactionTrace.emit(:owner_terminal, %{
          pid_role: :response_task,
          response_task_pid: pid,
          activity_token: get_in(state, [:response_task_activities, pid]),
          outcome: terminal_outcome(data)
        })

      # From here the client holds this turn's outcome: a drain leaves the
      # task to settle instead of cancelling it (findings#287).
      :ok = ActivityRegistry.mark_terminal_delivered(pid, name: response_task_activity_registry(state))

      state
      |> Map.update(:response_task_terminals_accepted, MapSet.new([pid]), &MapSet.put(&1, pid))
      |> maybe_mark_completed_response_task_terminal(pid, terminal_outcome(data))
      |> record_completed_native_response(pid, data)
      |> record_downstream_terminal(pid, DeliveryReceipt.terminal_class_from_outcome(outcome))
      |> record_downstream_incomplete_reason(pid, outcome)
      |> maybe_mark_native_steering_error_terminal(pid, data)
      |> record_downstream_end_turn(pid, outcome)
    else
      _not_terminal -> state
    end
  end

  defp maybe_mark_native_steering_error_terminal(state, pid, data) do
    with lane when is_pid(lane) <- Map.get(state, :native_response_steering),
         {:ok, decoded} <- CodexPooler.JSON.decode(data),
         true <- ResponseSteer.native_lane_error?(decoded) do
      update_downstream_delivery_evidence(state, pid, &Map.put(&1, :native_steering_error?, true))
    else
      _ordinary -> state
    end
  end

  # The class the provider's completion named (`response.end_turn`, findings#311), for the receipt: written with the
  # completed terminal the evidence holds, never with another terminal.
  defp record_downstream_end_turn(state, pid, outcome) when is_pid(pid) do
    with class when is_binary(class) <- DeliveryReceipt.end_turn_class_from_outcome(outcome),
         true <- response_task_delivery_candidate?(state, pid) do
      update_downstream_delivery_evidence(state, pid, fn
        %{terminal_class: "response.completed"} = evidence -> Map.put_new(evidence, :end_turn, class)
        evidence -> evidence
      end)
    else
      _no_class -> state
    end
  end

  # The public route names the class of the completion it pushed. Frames that are not the completion cost one map
  # lookup; the completed frame is parsed once.
  defp record_public_downstream_end_turn(state, normalized, data) do
    pid = Map.get(state, :public_response_task_pid)

    case is_pid(pid) and downstream_delivery_evidence(state, pid) do
      %{terminal_class: "response.completed"} = evidence when not is_map_key(evidence, :end_turn) ->
        record_downstream_end_turn(state, pid, public_pushed_outcome(normalized, data))

      _recorded_or_not_completed ->
        state
    end
  end

  defp public_pushed_outcome(normalized, data) do
    with :error <- StreamProtocol.terminal_outcome(normalized),
         :error <- StreamProtocol.terminal_outcome(data) do
      nil
    else
      {:ok, outcome} -> outcome
    end
  end

  # Why the pushed `response.incomplete` ended the response, for the receipt:
  # `interrupted` names a response the client stopped (findings#270 row 270-272).
  defp record_downstream_incomplete_reason(state, pid, %{event_type: "response.incomplete", incomplete_reason: reason}) when is_binary(reason) do
    if reason == "content_filter", do: send(self(), :confirm_content_filter_terminal_write)

    if response_task_delivery_candidate?(state, pid),
      do: update_downstream_delivery_evidence(state, pid, &Map.put_new(&1, :incomplete_reason, reason)),
      else: state
  end

  defp record_downstream_incomplete_reason(state, _pid, _outcome), do: state

  defp maybe_mark_completed_response_task_terminal(state, pid, :ok) do
    Map.update(state, :response_task_completed_terminals, MapSet.new([pid]), &MapSet.put(&1, pid))
  end

  defp maybe_mark_completed_response_task_terminal(state, _pid, _outcome), do: state

  defp response_task_terminal_accepted?(state, pid) when is_pid(pid) do
    MapSet.member?(Map.get(state, :response_task_terminals_accepted, MapSet.new()), pid)
  end

  defp response_task_delivery_candidate?(state, pid) when is_pid(pid) do
    tracked_response_task?(state, pid) or
      (Map.get(state, :websocket_owner_active_turn_reconnect?, false) and
         Map.get(state, :websocket_owner_reconnect_turn_pid) == pid)
  end

  defp maybe_schedule_accepted_response_task_delivery(state, pid) do
    if response_task_result_ready?(state, pid) and response_task_terminal_accepted?(state, pid) do
      schedule_response_task_delivery(state, pid, :completed)
    else
      state
    end
  end

  defp natural_response_delivery_scheduled?(state, pid) do
    Map.get(Map.get(state, :response_task_delivery_outcomes, %{}), pid) == :completed
  end

  defp reset_native_owner_terminal_delivery(state) do
    if owner_forwarded_socket?(state) and not Adapter.public_responses_stream?(state) do
      Map.put(state, :native_owner_terminal_delivered?, false)
    else
      state
    end
  end

  defp response_result_outcome({:ok, _result}), do: :ok
  defp response_result_outcome({:error, _reason}), do: :error

  defp response_result_outcome({:socket_response_result, _source, result}),
    do: response_result_outcome(result)

  defp response_result_outcome({:response_task_result, result}),
    do: response_result_outcome(result)

  defp response_result_outcome({:response_task_failure, _result}), do: :error
  defp response_result_outcome(_result), do: :finished

  defp terminal_outcome(data) do
    case StreamProtocol.terminal_outcome(data) do
      {:ok, %{kind: :completed}} -> :ok
      {:ok, _outcome} -> :error
      _other -> :error
    end
  end

  defp maybe_open_public_turn(state, %PreparedWebsocketFrame{} = prepared, pid) do
    if public_response_payload?(prepared, state) do
      turn_state =
        state
        |> Map.get(:public_response_stream_id)
        |> Adapter.public_responses_turn_state()
        |> Map.put(
          :tool_namespaces,
          prepared.request_options.openai_compatibility.tool_namespaces
        )

      state
      |> Map.put(:public_response_task_pid, pid)
      |> Map.put(:public_responses_websocket_state, turn_state)
      |> Map.put(:public_turn_task_done?, false)
      |> Map.put(:public_turn_owner_complete?, false)
      |> Map.put(:public_owner_retarget_error?, false)
      |> Map.put(:public_turn_aborted?, false)
      |> Map.put(:public_turn_output_committed?, false)
    else
      state
    end
  end

  defp prepare_public_response_payload(payload, state) do
    if public_response_payload?(payload, state) do
      case WebsocketCodec.stream_id(payload) do
        :omitted ->
          {:ok, payload, put_public_response_context(state, nil)}

        {:ok, stream_id} ->
          {:ok, remove_stream_id(payload), put_public_response_context(state, stream_id)}

        {:error, reason} ->
          {:error, reason, clear_public_response_context(state)}
      end
    else
      {:ok, payload, state}
    end
  end

  defp remove_stream_id(payload) do
    {:ok, decoded} = WebsocketCodec.decode_payload(payload)

    decoded
    |> Map.delete("stream_id")
    |> CodexPooler.JSON.encode!()
  end

  defp put_public_response_context(state, stream_id) do
    state
    |> Map.put(:public_response_stream_id, stream_id)
    |> Map.put(:public_responses_websocket_state, Adapter.public_responses_turn_state(stream_id))
  end

  defp clear_public_response_context(state) do
    state
    |> Map.put(:public_response_stream_id, nil)
    |> Map.put(:public_responses_websocket_state, nil)
  end

  defp encode_public_error(reason, state) do
    reason
    |> Adapter.websocket_error()
    |> maybe_put_public_stream_id(Map.get(state, :public_response_stream_id))
    |> CodexPooler.JSON.encode!()
  end

  defp maybe_put_public_stream_id(payload, stream_id) when is_binary(stream_id) do
    Map.put(payload, "stream_id", stream_id)
  end

  defp maybe_put_public_stream_id(payload, _stream_id), do: payload

  defp handle_output_commit_probe(message, state) do
    with false <- public_turn_aborted?(state),
         %{epoch: epoch, correlation_id: correlation_id} <-
           Map.get(state, :websocket_owner_downstream),
         owner_turn_id when is_pid(owner_turn_id) <- output_commit_probe_task_pid(message, state),
         {:ok, active_turn_ref, owner_pid, probe_ref} <-
           WebsocketOwnerContract.accept_output_commit_probe(
             message,
             epoch,
             correlation_id,
             owner_turn_id
           ),
         state = maybe_reopen_public_owner_attempt(state),
         false <- Map.get(state, :public_turn_owner_complete?, false) do
      send(
        owner_pid,
        {:websocket_owner_output_commit_ack, correlation_id, epoch, owner_turn_id, active_turn_ref, probe_ref, output_commit_probe_visible?(state, owner_turn_id)}
      )

      {:ok, state}
    else
      _rejected -> {:ok, state}
    end
  end

  defp output_commit_probe_task_pid(message, state) do
    cond do
      Adapter.public_responses_stream?(state) ->
        Map.get(state, :public_response_task_pid)

      owner_forwarded_socket?(state) ->
        tracked_native_owner_turn_pid(message, state)

      true ->
        nil
    end
  end

  defp tracked_native_owner_turn_pid(
         {:websocket_owner_output_commit_probe, _correlation_id, _epoch, owner_turn_id, _active_turn_ref, _owner_pid, _probe_ref},
         state
       )
       when is_pid(owner_turn_id) do
    if tracked_response_task?(state, owner_turn_id), do: owner_turn_id
  end

  defp tracked_native_owner_turn_pid(_message, _state), do: nil

  defp output_commit_probe_visible?(state, owner_turn_id) do
    if Adapter.public_responses_stream?(state) do
      Map.get(state, :public_turn_output_committed?, false)
    else
      state
      |> Map.get(:native_turn_output_task_pids, MapSet.new())
      |> MapSet.member?(owner_turn_id)
    end
  end

  defp maybe_mark_public_turn_output_committed(state, data) do
    if StreamProtocol.internal_control_event?(data) do
      state
    else
      Map.put(state, :public_turn_output_committed?, true)
    end
  end

  defp owner_liveness_error?({:response_task_result, {:error, reason}})
       when reason in [
              :owner_crashed,
              :owner_unavailable,
              :owner_forward_timeout,
              :stale_owner,
              :owner_drained
            ],
       do: true

  defp owner_liveness_error?(_result), do: false

  defp owner_liveness_error({:response_task_result, {:error, reason}}),
    do: reason

  defp remove_tracked_response_task(state, pid) when is_pid(pid) do
    if response_task_activity?(state, pid) do
      state
    else
      do_remove_tracked_response_task(state, pid)
    end
  end

  defp do_remove_tracked_response_task(state, pid) when is_pid(pid) do
    if context = Map.get(Map.get(state, :direct_cleanup_contexts, %{}), pid) do
      result = finalize_removed_response_task(state, pid, context)
      if result != :none, do: log_interrupt_failure(result, state)
    end

    {monitor, state} = pop_task_monitor(state, pid)

    if monitor do
      Process.demonitor(monitor, [:flush])
    end

    state
    |> Map.update(:tasks, MapSet.new(), &MapSet.delete(&1, pid))
    |> forget_response_task_compaction_collector(pid)
    |> forget_response_task_model(pid)
    |> forget_response_task_turn(pid)
    |> clear_direct_cleanup(pid)
    |> DownstreamSession.clear_cleanup_witness(pid)
  end

  defp finalize_removed_response_task(state, pid, context) do
    if Map.get(Map.get(state, :response_task_cleanup_results, %{}), pid) == :task_exception do
      # A DB outage can prevent the first finalization; delivery cleanup must
      # preserve the verified task failure instead of recording a disconnect.
      opts =
        state.opts
        |> RequestOptions.for_websocket()
        |> RequestOptions.put_runtime_context(direct_cleanup: context)

      finalize_response_task_exception(opts, state)
    else
      :ok = record_unreported_task_receipt(state, pid)
      DirectCleanup.cancel(context, "client_disconnected")
    end
  end

  # Preserve the server write observation even when a response task exits
  # without handing over its settlement result. This is not a client ack.
  defp record_unreported_task_receipt(state, pid) do
    unless Map.has_key?(Map.get(state, :response_task_cleanup_results, %{}), pid) or accepted_task_delivery_receipt?(state, pid),
      do: record_downstream_delivery_receipt(state, pid, termination_receipt_outcome(state, pid, :aborted))

    :ok
  end

  # Task-removal fallback has no ACK recipient and no new write evidence. An
  # exact accepted packet already belongs to its responsible actor; do not
  # replace it with the empty evidence left after handling that delivery.
  defp accepted_task_delivery_receipt?(state, pid) do
    with false <- Map.has_key?(Map.get(state, :downstream_delivery_evidence, %{}), pid),
         %{} = cleanup <- get_in(state, [:direct_cleanup_receipts, pid]),
         registry = response_task_activity_registry(state),
         {:ok, token} <- ActivityRegistry.delivery_receipt_token(Map.take(cleanup, [:request_id, :attempt_id, :replay_generation]), name: registry),
         {context, _receipt} <- downstream_delivery_packet(cleanup, downstream_delivery_evidence(state, pid), state, :aborted),
         {:accepted, _phase} <- ActivityRegistry.accepted_delivery_receipt(token, context, name: registry) do
      true
    else
      _not_accepted -> false
    end
  end

  defp clear_direct_cleanup(state, pid) do
    Enum.reduce(
      [:direct_cleanup_contexts, :direct_cleanup_receipts, :response_task_cleanup_results, :native_compaction_pending],
      state,
      fn key, current ->
        if Map.has_key?(current, key),
          do: Map.update!(current, key, &Map.delete(&1, pid)),
          else: current
      end
    )
  end

  defp remove_tracked_response_task(state, pid, monitor)
       when is_pid(pid) and is_reference(monitor) do
    case Map.get(Map.get(state, :task_monitors, %{}), pid) do
      ^monitor -> remove_tracked_response_task(state, pid)
      _unknown -> state
    end
  end

  defp cancel_tracked_response_tasks(state, reason) do
    tasks =
      state
      |> Map.get(:tasks, MapSet.new())
      |> Enum.reject(&response_task_activity?(state, &1))

    cancel_response_tasks(tasks, reason)

    if reason == :owner_drained do
      Enum.each(tasks, &cleanup_drained_admission(state, &1))
    end

    state
  end

  defp cleanup_drained_admission(state, task) do
    if context = Map.get(Map.get(state, :direct_cleanup_contexts, %{}), task) do
      case DirectCleanup.cancel(context, "owner_drained") do
        :none -> :ok
        result -> log_interrupt_failure(result, state)
      end
    end
  end

  defp cancel_response_tasks(tasks, reason) do
    tasks
    |> Enum.each(fn
      pid when is_pid(pid) -> Process.exit(pid, {:shutdown, reason})
      _value -> :ok
    end)

    :ok
  end

  defp pop_task_monitor(state, pid) do
    {monitor, task_monitors} =
      state
      |> Map.get(:task_monitors, %{})
      |> Map.pop(pid)

    {monitor, Map.put(state, :task_monitors, task_monitors)}
  end

  defp safe_run_response(_parent, {:owner_retarget_error, reason}, _state, _task_pid) do
    Adapter.retarget_error_payload(reason)
  end

  defp safe_run_response(parent, %PreparedWebsocketFrame{} = prepared, state, task_pid) do
    opts = response_task_opts(state, task_pid)

    opts =
      RequestOptions.put_runtime_context(opts,
        direct_cleanup: Map.get(Map.get(state, :direct_cleanup_contexts, %{}), task_pid)
      )

    case put_prepared_runtime_options(prepared, opts) do
      {:ok, resealed} ->
        run_guarded_prepared_response(parent, resealed, opts, state, task_pid)

      {:error, reason} ->
        log_prepared_frame_breach(reason, prepared, state, "response_task_runtime_options")
        {:error, prepared_frame_reseal_error(reason, prepared)}
    end
  end

  defp run_guarded_prepared_response(parent, prepared, opts, state, task_pid) do
    prepared = %{
      prepared
      | request_options:
          RequestOptions.put_runtime_context(prepared.request_options,
            direct_cleanup: opts.runtime.direct_cleanup
          )
    }

    try do
      case run_prepared_response(parent, task_pid, state.auth, prepared) do
        {:socket_response_result, completion_source, {:error, _reason} = result} ->
          {:socket_response_result, completion_source, {:response_task_result, result}}

        result ->
          result
      end
    rescue
      exception ->
        log_response_task_failure(
          :error,
          exception,
          __STACKTRACE__,
          CodexPooler.JSON.encode!(prepared.payload),
          state,
          opts
        )

        finalize_response_task_exception(opts, state)
        {:response_task_failure, response_task_failure()}
    catch
      kind, reason ->
        if owner_drained_response_task_exit?(kind, reason, state) do
          Adapter.retarget_error_payload(:owner_drained)
        else
          log_response_task_failure(
            kind,
            reason,
            __STACKTRACE__,
            CodexPooler.JSON.encode!(prepared.payload),
            state,
            opts
          )

          finalize_response_task_exception(opts, state)
          {:response_task_failure, response_task_failure()}
        end
    end
  end

  # The task closes its own request, attempt, and turn before the failure
  # reaches the socket, so a byte-identical resend admitted right after the
  # error frame meets a finalized turn rather than an orphaned `in_progress`
  # one. The reason is health-neutral and the owner lease is untouched.
  defp finalize_response_task_exception(
         %RequestOptions{runtime: %{direct_cleanup: %DirectCleanup{} = context}} = opts,
         state
       ) do
    case DirectCleanup.fail_task_exception(context, @response_task_exception_reason) do
      result when result in [:ok, :none] -> :ok
      {:error, reason} -> log_response_task_exception_finalization_failure(reason, state, opts)
    end
  rescue
    exception -> log_response_task_exception_finalization_failure(exception, state, opts)
  catch
    _kind, reason -> log_response_task_exception_finalization_failure(reason, state, opts)
  end

  defp finalize_response_task_exception(_opts, _state), do: :ok

  defp log_response_task_exception_finalization_failure(reason, state, opts) do
    Logger.warning(
      "websocket response task exception finalization failed " <>
        "request_id=#{DiagnosticTaxonomy.safe_correlator(Adapter.request_id(opts))} " <>
        "codex_session_id=#{codex_session_id(state)} " <>
        "reason_code=#{@response_task_exception_reason} " <>
        "failure_reason=#{failure_reason(reason)}"
    )

    :ok
  end

  # Both branches rewrite `continuity.codex_session`, which the frame's own
  # digest covers through `prepared_session_authorization/1` (it signs
  # `{id, pool_id, api_key_id, status}`), so both have to re-seal: the branch
  # that skipped the re-seal poisoned the frame whenever the session it wrote
  # differed from the one present at seal time, exactly as the deferred
  # compaction reservation did. The re-seal result now travels instead of
  # being swallowed — returning the original frame on `{:error, _}` kept a
  # frame whose token no longer verified *and* silently dropped the runtime
  # options this call exists to add, which is the one place that could have
  # caught findings#168 early. `runtime.direct_cleanup`, applied by the caller
  # after this, is deliberately outside the signed basis.
  @spec put_prepared_runtime_options(PreparedWebsocketFrame.t(), RequestOptions.t()) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid}
  defp put_prepared_runtime_options(
         %PreparedWebsocketFrame{} = prepared,
         %RequestOptions{} = opts
       ) do
    WebsocketCodec.reseal_runtime_frame(prepared, prepared_runtime_options(prepared, opts))
  end

  defp prepared_runtime_options(
         %PreparedWebsocketFrame{
           request_options: %RequestOptions{runtime: %{replay_authorization_binding: nil}}
         } = prepared,
         %RequestOptions{} = opts
       ) do
    prepared_options = prepared.request_options

    prepared_options
    |> RequestOptions.put_continuity(
      codex_session: opts.continuity.codex_session,
      semantic_turn_key: prepared.semantic_turn_key,
      turn_claim_key: prepared.turn_claim_key,
      previous_response_id: prepared_options.continuity.previous_response_id,
      accepted_turn_state: prepared_options.continuity.accepted_turn_state
    )
    |> put_prepared_owner_transport(opts)
  end

  defp prepared_runtime_options(%PreparedWebsocketFrame{} = prepared, %RequestOptions{} = opts) do
    prepared.request_options
    |> RequestOptions.put_continuity(codex_session: opts.continuity.codex_session)
    |> put_prepared_owner_transport(opts)
  end

  defp put_prepared_owner_transport(%RequestOptions{} = request_options, %RequestOptions{} = opts) do
    owner = opts.transport.websocket_owner

    RequestOptions.put_transport(request_options,
      websocket_owner_forwarding_enabled?: owner.enabled?,
      websocket_owner_session: owner.session,
      websocket_owner_lease_token: owner.lease_token,
      websocket_owner_downstream: owner.downstream,
      websocket_owner_downstream_epoch: owner.downstream_epoch,
      websocket_owner_proxy_instance_id: owner.proxy_instance_id,
      websocket_owner_instance_id: owner.owner_instance_id,
      websocket_owner_forwarder_opts: owner.forwarder_opts
    )
  end

  defp response_task_activity_kind({:owner_retarget_error, _reason}, _state),
    do: :local_owner

  defp response_task_activity_kind(_payload, state) do
    cond do
      not owner_forwarded_socket?(state) -> :direct
      local_owner_socket?(state) -> :local_owner
      true -> :proxy
    end
  end

  defp local_owner_socket?(%{codex_session: %{owner_instance_id: owner_instance_id}})
       when is_binary(owner_instance_id),
       do: owner_instance_id == Atom.to_string(node())

  defp local_owner_socket?(_state), do: false

  defp cancel_response_task_activity(state, task_pid, :owner_drained) do
    if owner_forwarded_socket?(state) do
      cancel_pending_owner_admission(state, task_pid, "owner_drained")
      :ok = Adapter.cancel_owner_turn(state, task_pid, :owner_drained)
      :await_worker
    else
      cancel_direct_response_task(state, task_pid)
      # The upstream session is still waiting on this task's request. The
      # cancellation watcher stops the task after the drain error is delivered;
      # its monitored exit then interrupts the upstream receive loop. Stopping
      # the session synchronously here only exhausts the GenServer stop timeout.
      :kill_worker
    end
  end

  defp cancel_pending_owner_admission(state, task_pid, reason) do
    if context = Map.get(Map.get(state, :direct_cleanup_contexts, %{}), task_pid) do
      case DirectCleanup.cancel_pending(context, reason) do
        :none -> :ok
        result -> log_interrupt_failure(result, state)
      end
    end
  end

  defp cancel_direct_response_task(state, task_pid) do
    case Map.get(Map.get(state, :direct_cleanup_contexts, %{}), task_pid) do
      %DirectCleanup{} = context ->
        case DirectCleanup.cancel(context, "owner_drained") do
          :none -> :ok
          result -> log_interrupt_failure(result, state)
        end

      nil ->
        cancel_direct_response_receipt(state, task_pid, "owner_drained")
    end
  end

  # With no `%DirectCleanup{}` context this socket bound no request for the
  # task, so the receipt is the only exact request id it could still hold. What
  # it must not fall back to is its own connection-level request id: a native
  # websocket request's `correlation_id` is its claim key, never the connection
  # id, so that selector named no turn and the call returned
  # `interrupted_turn_count: 0` -- indistinguishable from an idle socket, and
  # recorded nowhere (icoretech/codex-pooler-findings#179).
  defp cancel_direct_response_receipt(state, task_pid, reason) do
    case Map.get(Map.get(state, :direct_cleanup_receipts, %{}), task_pid) do
      nil ->
        log_unidentified_direct_cleanup(state, reason)

      receipt ->
        receipt
        |> DirectCleanup.interrupt(reason)
        |> log_interrupt_failure(state)
    end
  end

  defp log_unidentified_direct_cleanup(state, reason) do
    Logger.info(
      "websocket direct cleanup has no turn identity " <>
        "codex_session_id=#{codex_session_id(state)} " <>
        "interrupt_reason=#{interrupt_reason_token(reason)} " <>
        "turn_authority=no_receipt"
    )

    :ok
  end

  defp interrupt_reason_token(reason)
       when reason in ["owner_drained", "client_disconnected"],
       do: reason

  defp interrupt_reason_token(_reason), do: "unknown"

  defp owner_drained_response_task_exit?(:exit, :normal, state),
    do: owner_forwarded_socket?(state)

  defp owner_drained_response_task_exit?(:exit, {:normal, _details}, state),
    do: owner_forwarded_socket?(state)

  defp owner_drained_response_task_exit?(_kind, _reason, _state), do: false

  defp response_task_opts(state, task_pid) when is_pid(task_pid) do
    Adapter.response_options(
      state,
      MapSet.size(Map.get(state, :tasks, MapSet.new())) == 0,
      task_pid
    )
  end

  defp cleanup_websocket_session(reason, %{websocket_owner_downstream: downstream} = state)
       when is_map(downstream) do
    interrupt_reason =
      if reason == :shutdown or match?({:shutdown, _}, reason),
        do: "owner_drained",
        else: "client_disconnected"

    Enum.each(Map.get(state, :tasks, MapSet.new()), fn task_pid ->
      cancel_pending_owner_admission(state, task_pid, interrupt_reason)
    end)

    # A task whose turn's terminal this socket already pushed only has its own
    # settlement left: the owner's detach leaves that turn to it (findings#254
    # row 254-110), so the cleanup must not interrupt it either; it is
    # interrupted only if the task had to be killed
    # (`interrupt_killed_terminal_pushed_tasks/2`, row 254-140).
    state = Map.put(state, :websocket_owner_defer_turn_interrupt?, terminal_pushed_tasks(state) != [])

    # The owner already detached this downstream when it armed the replay, or
    # when it detached it before the drain with nothing of it accepted.
    cond do
      Map.get(state, :websocket_owner_replay_armed_before_drain?, false) -> :ok
      Map.get(state, :websocket_owner_detached_before_drain?, false) -> Adapter.cleanup_detached_owner_session(state)
      true -> Adapter.cleanup_owner_session(state, reason)
    end

    :ok
  end

  defp cleanup_websocket_session(_reason, state) do
    contexts = Map.get(state, :direct_cleanup_contexts, %{})

    if map_size(contexts) == 0 do
      state
      |> Map.get(:codex_session)
      |> Websocket.interrupt_codex_session(state.opts)
      |> log_interrupt_failure(state)
    else
      Enum.each(contexts, fn {pid, context} ->
        result = cleanup_direct_response(state, pid, context)
        log_interrupt_failure(result, state)
      end)
    end
  end

  defp cleanup_direct_response(state, pid, context) do
    cond do
      Map.get(Map.get(state, :response_task_cleanup_results, %{}), pid) == :task_exception ->
        opts =
          state.opts
          |> RequestOptions.for_websocket()
          |> RequestOptions.put_runtime_context(direct_cleanup: context)

        finalize_response_task_exception(opts, state)

      previsible_direct_task?(state, pid) ->
        stop_previsible_direct_task(state, pid, context)

      resendable_postvisible_direct_task?(state, pid) ->
        stop_previsible_direct_task(state, pid, context)

      terminal_pushed_direct_task?(state, pid) ->
        :ok

      true ->
        cancel_direct_response(state, pid, context)
    end
  end

  # The socket already pushed this turn's terminal (a provider refusal the
  # client displayed, typically; Codex closes the connection right after it)
  # and the task only has its own settlement left. Interrupting it here
  # replaced that refusal with `499 client_disconnected` and dropped its
  # rejection fields whenever the settlement took longer than the 250 ms drain,
  # the forwarding-off form of findings#254 row 254-110 (row 254-131, measured
  # with a delayed settlement). The task settles its own turn during the
  # post-cleanup drain; one that never reports is interrupted after it was
  # killed (`interrupt_killed_terminal_pushed_tasks/2`).
  defp terminal_pushed_direct_task?(state, pid) do
    match?(%{terminal_class: class, skipped?: false} when is_binary(class), downstream_delivery_evidence(state, pid)) and
      not Map.has_key?(Map.get(state, :response_task_cleanup_results, %{}), pid)
  end

  defp terminal_pushed_tasks(state),
    do: state |> Map.get(:tasks, MapSet.new()) |> Enum.filter(&terminal_pushed_direct_task?(state, &1))

  # With owner forwarding on the cleanup deferred the turn interrupt for such a
  # task (`cleanup_websocket_session/2`); one that never reported is
  # interrupted here, once it was killed, through the same post-detach cleanup
  # (findings#254 row 254-140).
  defp interrupt_killed_terminal_pushed_tasks(state, killed_tasks) do
    if owner_forwarded_socket?(state),
      do: interrupt_killed_terminal_pushed_owner_tasks(state, killed_tasks),
      else: interrupt_killed_terminal_pushed_direct_tasks(state, killed_tasks)

    :ok
  end

  defp interrupt_killed_terminal_pushed_owner_tasks(state, killed_tasks) do
    killed = Enum.filter(killed_tasks, &terminal_pushed_direct_task?(state, &1))

    # Such a task never handed its result to a drain and was never pending a
    # termination receipt, so its ordinary aborted receipt is recorded here.
    for pid <- killed, not receipt_recorded_at_termination?(state, pid), do: record_downstream_delivery_receipt(state, pid, :aborted)

    if killed != [] and not Map.get(state, :websocket_owner_replay_armed_before_drain?, false),
      do: WebsocketControlPath.run(:terminate, fn -> Adapter.cleanup_detached_owner_session(state) end)
  end

  defp interrupt_killed_terminal_pushed_direct_tasks(state, killed_tasks) do
    contexts = Map.get(state, :direct_cleanup_contexts, %{})

    for pid <- killed_tasks, terminal_pushed_direct_task?(state, pid), context = Map.get(contexts, pid), do: interrupt_killed_direct_task(state, pid, context)
  end

  defp interrupt_killed_direct_task(state, pid, context) do
    WebsocketControlPath.run(:terminate, fn -> state |> cancel_direct_response(pid, context) |> log_interrupt_failure(state) end)
  end

  # A direct task whose client left before it was shown anything is stopped
  # before its request is interrupted: the interrupt settles the request
  # `client_disconnected`, and a task left running settled it a second time
  # when the provider answered afterwards, flipping it to `succeeded` behind a
  # resend that had already been admitted (findings#232 row 232-172, measured
  # with the released client at owner forwarding off). The owner path stops
  # its generation the same way when it arms a pre-visible replay. A task that
  # already reported its result keeps the ordinary cancel.
  defp previsible_direct_task?(state, pid) do
    not client_visible_output?(state, pid) and
      not Map.has_key?(Map.get(state, :response_task_cleanup_results, %{}), pid) and
      Process.alive?(pid)
  end

  # A direct task whose client was shown only frames the released client
  # discards (lifecycle, an item or part opening, deltas; no completed item and
  # no terminal) is stopped the same way: the client resends the identical
  # request, which is admitted as the turn's successor
  # (`ClientRetry.verified_undelivered_partial_output?/3`), and a task left
  # running inside the post-cleanup grace would stream a second generation
  # beside it, the way the owner path already avoids by cancelling its active
  # turn at the detach (findings#232 row 232-203). A turn whose client saw a
  # frame the classification does not rank (`other`, with no completed item)
  # keeps the grace and its late-answer correction (row 232-173).
  defp resendable_postvisible_direct_task?(state, pid) do
    client_visible_output?(state, pid) and
      not Map.has_key?(Map.get(state, :response_task_cleanup_results, %{}), pid) and
      resendable_delivery_evidence?(downstream_delivery_evidence(state, pid)) and
      Process.alive?(pid)
  end

  # A task whose client was also shown completed items, and no terminal, is
  # stopped too: the released client resends that turn with the completed
  # items appended, which is admitted as its successor
  # (`ClientRetry.verified_completed_item_resend?/4`, findings#232 row
  # 232-232), so a generation left running would stream beside it.
  defp resendable_delivery_evidence?(%{terminal_class: nil} = evidence),
    do: Map.get(evidence, :highest_class) in ["item_done" | DeliveryReceipt.resendable_frame_classes()]

  defp resendable_delivery_evidence?(_evidence), do: false

  # Stopped only while it waits on its upstream request (findings#206 row
  # 206-110: under load the stop landed inside a query, a commit or the task's
  # own settlement). A task busy anywhere else keeps the ordinary cancel; if the
  # provider then answers, its settlement is the correction of the interrupt's.
  #
  # The stopped task never hands its result to the drain, which is where a
  # running task's delivery receipt is recorded (findings#225 row 225-100), so
  # its single aborted receipt is recorded here, committed before the kill.
  # The kill is what lets the executor's terminal proof land, and a resend
  # claimed between the proof and this cleanup's interrupt recovers the request
  # as a dead execution's predecessor: the receipt of what the client was shown
  # is durable by then, where it used to be written only after the interrupt
  # (findings#270 row 270-364).
  defp stop_previsible_direct_task(state, pid, context) do
    cleanup = get_in(state, [:direct_cleanup_receipts, pid])
    evidence = written_delivery_evidence(pid, downstream_delivery_evidence(state, pid))
    packet = downstream_delivery_packet(cleanup, evidence, state, :aborted)

    case DirectCleanup.grant_upstream_stop(context, packet) do
      :busy ->
        cancel_direct_response(state, pid, context)

      {:error, reason} ->
        {:error, reason}

      {:stop, envelope} ->
        _result = DeliveryReceiptHandoff.settle_cleanup(envelope.token, envelope.context, envelope.receipt, name: context.registry)

        case DirectCleanup.terminate_admission(context, "client_disconnected") do
          :none -> cancel_direct_response(state, pid, context)
          result -> result
        end
    end
  end

  defp cancel_direct_response(state, pid, context) do
    case DirectCleanup.cancel(context, "client_disconnected") do
      :none ->
        case Map.get(Map.get(state, :direct_cleanup_receipts, %{}), pid) do
          nil -> :ok
          receipt -> DirectCleanup.interrupt(receipt, "client_disconnected")
        end

      result ->
        result
    end
  end

  defp put_direct_context(state, pid, ref, parent) do
    if match?(%{id: id} when is_binary(id), Map.get(state, :codex_session)) do
      context = %DirectCleanup{
        registry: {response_task_activity_registry(state), node(pid)},
        task: pid,
        ref: ref,
        parent: parent,
        session_id: state.codex_session.id,
        session_owner_lease_token: Map.get(state.codex_session, :owner_lease_token),
        owner_binding: pre_attempt_owner_binding(state),
        owner_pid: Map.get(state, :websocket_owner_pid),
        before_ready:
          Keyword.get(
            Map.get(state, :response_task_start_options, []),
            :before_direct_cleanup_ready
          )
      }

      Map.update(state, :direct_cleanup_contexts, %{pid => context}, &Map.put(&1, pid, context))
    else
      state
    end
  end

  defp pre_attempt_owner_binding(state) do
    if owner_forwarded_socket?(state) do
      %{
        owner_instance_id: state.codex_session.owner_instance_id,
        owner_lease_token: state.websocket_owner_lease_token,
        downstream_epoch: state.websocket_owner_downstream.epoch
      }
    end
  end

  defp accept_direct_cleanup(state, pid, ref, receipt) do
    case Map.get(Map.get(state, :direct_cleanup_contexts, %{}), pid) do
      %DirectCleanup{ref: ^ref, session_id: session_id} when session_id == receipt.session_id ->
        if tracked_response_task?(state, pid),
          do:
            Map.update(
              reset_pending_compaction_attempt(state, pid, receipt),
              :direct_cleanup_receipts,
              %{pid => receipt},
              &Map.put(&1, pid, receipt)
            ),
          else: state

      _ ->
        state
    end
  end

  defp run_prepared_response(parent, task_pid, auth, prepared) do
    Websocket.run_prepared_websocket_response_for_socket(auth, prepared, fn data ->
      send(parent, {:codex_response_chunk, task_pid, data})
    end)
  end

  defp log_failed_native_websocket_turn(state, pid, reason) do
    state
    |> failed_native_websocket_turn_metadata(pid, reason, direct_turn_visible_output?(state, pid))
    |> WebsocketConnectionLogger.log_failed_native_websocket_turn(reason)
  end

  defp maybe_log_failed_native_websocket_turn(state, pid, reason) when is_pid(pid),
    do: log_failed_native_websocket_turn(state, pid, reason)

  defp maybe_log_failed_native_websocket_turn(_state, _pid, _reason), do: :ok

  defp failed_native_websocket_turn_metadata(state, pid, reason, visible_output?) do
    opts = response_task_opts(state, pid)

    %{
      request_id: Adapter.request_id(opts),
      endpoint: websocket_turn_endpoint(opts),
      transport: websocket_turn_transport(opts),
      route_class: websocket_turn_route_class(opts),
      error_code: websocket_turn_error_code(reason),
      elapsed_ms: socket_elapsed_ms(Map.get(state, :connection_started_at_monotonic_ms)),
      codex_session_id: session_id(Map.get(state, :codex_session)),
      visible_output: websocket_turn_visible_output(visible_output?)
    }
  end

  defp websocket_turn_endpoint(%{transport: %{upstream_endpoint: endpoint}})
       when is_binary(endpoint),
       do: endpoint

  defp websocket_turn_endpoint(_opts), do: nil

  defp websocket_turn_transport(%{transport: %{transport: transport}}) when is_binary(transport),
    do: transport

  defp websocket_turn_transport(_opts), do: "websocket"

  defp websocket_turn_route_class(%{transport: %{route_class: route_class}})
       when is_binary(route_class),
       do: route_class

  defp websocket_turn_route_class(_opts), do: nil

  defp websocket_turn_error_code(%{code: code}) when is_atom(code), do: Atom.to_string(code)
  defp websocket_turn_error_code(%{code: code}) when is_binary(code), do: code
  defp websocket_turn_error_code(_reason), do: ErrorCodes.websocket_request_failed_code()

  # What the client was shown before the turn failed, read from the socket's
  # own state for both routes: a public turn's committed output and a native
  # turn's pushed output. The response task cannot know it: with owner
  # forwarding off its writer runs in the upstream websocket session's
  # process (findings#271). With forwarding on the owner's `:complete` clears
  # the native marker, which the output-commit probe answers from, before the
  # task's error arrives, so a native turn also counts the frames its
  # delivery evidence recorded.
  defp direct_turn_visible_output?(state, pid) do
    if active_public_turn?(state, pid) do
      Map.get(state, :public_turn_output_committed?, false)
    else
      MapSet.member?(Map.get(state, :native_turn_output_task_pids, MapSet.new()), pid) or
        downstream_delivery_evidence(state, pid).frames > 0
    end
  end

  defp mark_active_native_owner_turn_output(state) do
    case active_native_owner_turn_pid(state) do
      pid when is_pid(pid) -> mark_native_turn_output_pushed(state, pid)
      nil -> state
    end
  end

  defp maybe_mark_active_native_owner_turn_output(state, data) do
    if StreamProtocol.internal_control_event?(data) do
      state
    else
      mark_active_native_owner_turn_output(state)
    end
  end

  defp reset_owner_turn_output(state) do
    state
    |> Map.put(:native_turn_output_task_pids, MapSet.new())
    |> Map.put(:public_turn_output_committed?, false)
  end

  defp mark_native_turn_output_pushed(state, pid) when is_pid(pid) do
    Map.update(
      state,
      :native_turn_output_task_pids,
      MapSet.new([pid]),
      &MapSet.put(&1, pid)
    )
  end

  defp maybe_mark_native_turn_output_pushed(state, pid, data) when is_pid(pid) do
    if StreamProtocol.internal_control_event?(data) do
      state
    else
      mark_native_turn_output_pushed(state, pid)
    end
  end

  defp remove_native_turn_output(state, pid) when is_pid(pid) do
    state =
      case Map.fetch(state, :native_turn_client_output_task_pids) do
        {:ok, task_pids} -> Map.put(state, :native_turn_client_output_task_pids, MapSet.delete(task_pids, pid))
        :error -> state
      end

    case Map.fetch(state, :native_turn_output_task_pids) do
      {:ok, task_pids} ->
        Map.put(state, :native_turn_output_task_pids, MapSet.delete(task_pids, pid))

      :error ->
        state
    end
  end

  # What the client was actually shown: model output or a terminal, never a
  # lifecycle or control frame (`StreamProtocol.client_visible_output_event?/1`).
  # A direct response task without it is still pre-visible when the socket
  # closes (findings#232 row 232-172).
  defp maybe_mark_client_visible_output(state, pid, data) when is_pid(pid) do
    if StreamProtocol.client_visible_output_event?(data),
      do: Map.update(state, :native_turn_client_output_task_pids, MapSet.new([pid]), &MapSet.put(&1, pid)),
      else: state
  end

  defp client_visible_output?(state, pid),
    do: state |> Map.get(:native_turn_client_output_task_pids, MapSet.new()) |> MapSet.member?(pid)

  defp websocket_turn_visible_output(true), do: :after_visible_output
  defp websocket_turn_visible_output(false), do: :before_visible_output

  defp socket_elapsed_ms(started_at) when is_integer(started_at) do
    max(System.monotonic_time(:millisecond) - started_at, 0)
  end

  defp socket_elapsed_ms(_started_at), do: nil

  defp response_task_failure do
    {:error,
     %{
       status: 500,
       code: :websocket_response_task_failed,
       message: "websocket response task failed",
       param: nil
     }}
  end

  defp log_response_task_failure(kind, reason, stacktrace, payload, state, opts) do
    metadata =
      [
        failure_kind: failure_kind(kind),
        failure_reason: failure_reason(kind, reason),
        stacktrace_top: stacktrace_top(stacktrace),
        request_id: Adapter.request_id(opts),
        codex_session_id: session_id(Map.get(state, :codex_session)),
        active_task_count: MapSet.size(Map.get(state, :tasks, MapSet.new()))
      ] ++
        WebsocketResponseTaskFailureDiagnostics.metadata(reason, stacktrace) ++
        safe_payload_metadata(payload)

    Logger.error(
      "websocket response task failed #{format_log_metadata(metadata)}",
      metadata
    )

    :ok
  end

  defp format_log_metadata(metadata) do
    metadata
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{format_log_value(value)}" end)
  end

  defp format_log_value(value) when is_binary(value), do: value
  defp format_log_value(value), do: inspect(value)

  defp failure_kind(:error), do: "exception"
  defp failure_kind(kind) when is_atom(kind), do: Atom.to_string(kind)
  defp failure_kind(_kind), do: "unknown"

  defp failure_reason(:error, %{__struct__: module}) when is_atom(module), do: inspect(module)
  defp failure_reason(_kind, reason) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason(_kind, {reason, _details}) when is_atom(reason), do: Atom.to_string(reason)
  defp failure_reason(_kind, _reason), do: "non_atom_reason"

  defp stacktrace_top([{module, function, arity_or_args, location} | _stacktrace]) do
    [
      inspect(module),
      ".",
      to_string(function),
      "/",
      to_string(stacktrace_arity(arity_or_args)),
      ":",
      to_string(location[:file]),
      ":",
      to_string(location[:line])
    ]
    |> IO.iodata_to_binary()
  end

  defp stacktrace_top(_stacktrace), do: nil

  defp stacktrace_arity(arity) when is_integer(arity), do: arity
  defp stacktrace_arity(args) when is_list(args), do: length(args)

  defp session_id(%{id: id}) when is_binary(id), do: id
  defp session_id(_session), do: nil

  defp safe_payload_metadata(payload) when is_binary(payload) do
    case CodexPooler.JSON.decode(payload) do
      {:ok, %{} = decoded} ->
        [
          payload_type: safe_payload_field(decoded, "type"),
          payload_model: safe_payload_field(decoded, "model"),
          payload_stream: Map.get(decoded, "stream"),
          payload_generate: Map.get(decoded, "generate"),
          payload_has_previous_response_id: is_binary(Map.get(decoded, "previous_response_id")),
          payload_input_count: payload_input_count(Map.get(decoded, "input"))
        ]

      _not_json ->
        [payload_type: "invalid_json"]
    end
  end

  defp safe_payload_field(payload, key) do
    case Map.get(payload, key) do
      value when is_binary(value) -> String.slice(value, 0, 120)
      _value -> nil
    end
  end

  defp payload_input_count(input) when is_list(input), do: length(input)
  defp payload_input_count(nil), do: nil
  defp payload_input_count(_input), do: 1

  defp await_response_tasks(state, reason, tasks, timeout_ms) do
    if MapSet.size(tasks) == 0 do
      {tasks, state}
    else
      monitors = Map.new(tasks, &{&1, Process.monitor(&1)})
      deadline = response_task_deadline(timeout_ms)

      do_await_response_tasks(state, reason, tasks, monitors, deadline)
    end
  end

  defp response_task_deadline(timeout_ms) when is_integer(timeout_ms) do
    System.monotonic_time(:millisecond) + timeout_ms
  end

  defp do_await_response_tasks(state, reason, tasks, monitors, deadline) do
    if MapSet.size(tasks) == 0 do
      {tasks, state}
    else
      timeout = response_task_wait_timeout(deadline)

      receive do
        {:native_response_steering_prepare, caller, _ref, _context, _callbacks} = message when is_map_key(monitors, caller) ->
          {:ok, state} = handle_socket_info(message, state)
          do_await_response_tasks(state, reason, tasks, monitors, deadline)

        {:websocket_response_activity, pid, token}
        when is_map_key(monitors, pid) and is_reference(token) ->
          state = put_drained_response_task_activity(state, pid, token)
          do_await_response_tasks(state, reason, tasks, monitors, deadline)

        # Only a result of a task this drain awaits, as in the pre-cleanup
        # drain: a result from any other pid is not this socket's to take
        # (findings#206 row 206-437).
        {:codex_response_done, pid, result} when is_map_key(monitors, pid) ->
          pending = Map.get(state, :pending_cleanup_activities, %{})

          state =
            state
            |> put_drained_response_task_activity(pid, Map.get(pending, pid))
            |> Map.put(:pending_cleanup_activities, Map.delete(pending, pid))
            |> acknowledge_drained_response_task(pid, result)

          do_await_response_tasks(state, reason, tasks, monitors, deadline)

        {:websocket_owner_runtime_recovered, _correlation_id, _epoch, _runtime} = message ->
          state = detach_recovered_owner_runtime(state, reason, message)
          do_await_response_tasks(state, reason, tasks, monitors, deadline)

        {:DOWN, ref, :process, pid, _reason}
        when is_map_key(monitors, pid) and :erlang.map_get(pid, monitors) == ref ->
          tasks = remove_response_task(tasks, monitors, pid)
          do_await_response_tasks(state, reason, tasks, monitors, deadline)
      after
        timeout ->
          demonitor_response_tasks(monitors)
          {tasks, state}
      end
    end
  end

  defp response_task_wait_timeout(deadline) when is_integer(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end

  defp remove_response_task(tasks, monitors, pid) do
    if ref = Map.get(monitors, pid) do
      Process.demonitor(ref, [:flush])
      MapSet.delete(tasks, pid)
    else
      tasks
    end
  end

  defp demonitor_response_tasks(monitors) do
    Enum.each(monitors, fn {_pid, ref} -> Process.demonitor(ref, [:flush]) end)
  end

  defp await_response_task_registry_cleanup(state, owned_tasks, remaining_tasks) do
    if MapSet.size(remaining_tasks) == 0 do
      registry = response_task_activity_registry(state)
      deadline = response_task_deadline(response_task_drain_ms(state))
      do_await_response_task_registry_cleanup(owned_tasks, registry, deadline)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  defp unsettled_delivery_token(pid, token, registry), do: if(ActivityRegistry.delivery_settling?(pid, name: registry), do: [], else: [token])

  defp do_await_response_task_registry_cleanup(owned_tasks, registry, deadline) do
    active =
      Enum.flat_map(owned_tasks, fn pid ->
        case ActivityRegistry.delivery_target(pid, name: registry) do
          {:ok, token, _ack_pid, _status} -> unsettled_delivery_token(pid, token, registry)
          :unknown -> []
        end
      end)

    cond do
      active == [] ->
        :ok

      response_task_wait_timeout(deadline) > 0 ->
        receive do
        after
          1 -> do_await_response_task_registry_cleanup(owned_tasks, registry, deadline)
        end

      true ->
        Enum.each(active, &ActivityRegistry.unregister(&1, :aborted, name: registry))
    end
  end

  defp close_upstream_websocket_session(state) do
    state
    |> Map.get(:upstream_websocket_session)
    |> Websocket.close_websocket_session()
  end

  defp stop_local_session_lease_heartbeat(state) do
    monitor = Map.get(state, :session_lease_heartbeat_monitor)
    heartbeat = Map.get(state, :session_lease_heartbeat)

    if is_reference(monitor), do: Process.demonitor(monitor, [:flush])
    SessionLeaseHeartbeat.stop(heartbeat)
  end
end
