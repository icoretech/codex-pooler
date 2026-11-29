defmodule CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSessionTest do
  use CodexPooler.DataCase, async: false

  @moduletag capture_log: true

  alias CodexPooler.Accounting.ClientRetry
  alias CodexPooler.AgentV2ContractFixture
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Runtime.Dispatch.AccountingReservation
  alias CodexPooler.Gateway.Runtime.Streaming.CompactionResultCollector
  alias CodexPooler.Gateway.Transports.NativeCodexResponseControl.TurnSnapshot
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.UpstreamDispatch
  alias CodexPooler.Gateway.Transports.Websocket.ForwardedOwnerRequestHandoff
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Binding
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Capability
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Confirmation
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Topology.Direct
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAuthorizationObservation
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionLifecycleObservation
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.CloseDiagnostics
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.ConnectionUpgrade
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketFrameWriter
  alias CodexPooler.Gateway.Transports.WebsocketOwnerNodeHarness

  import ExUnit.CaptureLog

  @timeouts %{connect_timeout_ms: 1_000, receive_timeout_ms: 1_000}

  # Scenario timeouts for a request the test ends itself (a barrier release, an
  # injected close or frame, a caller exit) while the upstream is held: both
  # stay beyond every detection budget, so a test stalled at the barrier cannot
  # see the session's own connect or receive timeout end the request first
  # (findings#206 row 206-291). Tests about those timeouts keep @timeouts.
  @held_timeouts %{connect_timeout_ms: 60_000, receive_timeout_ms: 60_000}

  # The raw peer's wait for the next frame header is an idle wait, not a
  # detection budget: the session closing its socket or stop_raw_websocket_peer/1
  # ends it. At one second a test stalled between two requests found the peer
  # gone and the next request on a new connection (findings#206 row 206-291).
  @raw_peer_idle_timeout_ms 60_000

  # How long a split-upgrade peer holds its next fragment for the test's
  # release. A fixture timer, not a detection budget: the test releases it after
  # its own detection waits, so it stays beyond them (findings#206 row 206-320).
  @raw_peer_release_timeout_ms 60_000

  @raw_websocket_peer_terminal_then_control_modes [
    :terminal_then_coalesced_close,
    :terminal_then_coalesced_ping,
    :terminal_then_invalid_text,
    :terminal_then_invalid_text_then_close,
    :terminal_then_delayed_close
  ]

  @raw_websocket_peer_retryable_first_then_control_modes [
    :retryable_first_then_coalesced_close,
    :retryable_first_then_coalesced_ping,
    :retryable_first_then_delayed_close
  ]

  # Detection budget for observing a call the session itself already bounds by
  # @timeouts. It has to stay above those scenario timeouts, or a loaded run
  # gives up on a request that was still allowed to be in flight.
  @detection_timeout_ms 5_000

  # Detection budget for a notification, frame or DOWN the test waits for;
  # no session call bounds it, so it takes the suite's 15 s detection budget
  # rather than @detection_timeout_ms.
  @message_detection_timeout_ms 15_000

  # Real keepalive and pong-deadline timers the pong-liveness tests never let
  # fire: both stay far beyond @detection_timeout_ms, and the tests deliver the
  # armed timer messages themselves.
  @held_keepalive_interval_ms 60_000
  @held_pong_timeout_ms 120_000

  defmodule ForwardedHandoffProbe do
    use GenServer

    def start_link({expected_lifecycle, expected_mode, observer}) do
      GenServer.start_link(__MODULE__, {expected_lifecycle, expected_mode, observer})
    end

    @impl GenServer
    def init({expected_lifecycle, expected_mode, observer}) do
      {:ok,
       %{
         expected_lifecycle: expected_lifecycle,
         expected_mode: expected_mode,
         observer: observer,
         redeemed?: false
       }}
    end

    @impl GenServer
    def handle_call(
          {:redeem_forwarded_send_v1, _witness, lifecycle, mode},
          _from,
          %{redeemed?: true, observer: observer} = state
        ) do
      send(observer, {:forwarded_handoff_replay, lifecycle, mode})
      {:reply, {:error, :forwarded_send_witness_rejected}, state}
    end

    def handle_call(
          {:redeem_forwarded_send_v1, _witness, lifecycle, mode},
          _from,
          %{expected_lifecycle: lifecycle, expected_mode: mode, observer: observer} = state
        ) do
      send(observer, {:forwarded_handoff_redeemed, lifecycle, mode})
      {:reply, :ok, %{state | redeemed?: true}}
    end

    def handle_call(
          {:redeem_forwarded_send_v1, _witness, lifecycle, mode},
          _from,
          %{observer: observer} = state
        ) do
      send(observer, {:forwarded_handoff_stale, lifecycle, mode})
      {:reply, {:error, :forwarded_send_witness_rejected}, state}
    end
  end

  test "characterization exposes the initial websocket lifecycle through OTP status" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    status = :sys.get_status(session)

    assert Map.take(status_state(status), [:lifecycle_id, :generation]) ==
             lifecycle_state(session)

    assert status_logged_events(status) == []
  end

  test "OTP status and transient request inspection expose only safe projections" do
    header_marker = private_marker(:header)
    payload_marker = private_marker(:payload)
    transport_marker = private_marker(:transport)
    send_text_marker = private_marker(:send_text)

    upstream = start_upstream(websocket_success("resp_ws_status_projection"))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | headers: [{"x-private-status", header_marker}],
        payload: CodexPooler.JSON.encode!(%{"input" => payload_marker})
    }

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert {:ok, :sent} =
             UpstreamWebsocketSession.send_request_frame(session, send_text_marker)

    send(session, {:private_transport_message, transport_marker})
    _state_after_transport_message = :sys.get_state(session)

    status = :sys.get_status(session)

    assert status_state(status) == %{
             lifecycle_id: lifecycle_state(session).lifecycle_id,
             generation: 1,
             connected?: true,
             reconnect_pending?: false,
             request_active?: false,
             keepalive_pending?: true,
             pong_pending?: false,
             admission_phase: :cleared
           }

    assert status_logged_events(status) == []

    assert inspect(request) ==
             "#CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.Request<redacted>"

    dispatch_request = %UpstreamDispatch.Request{
      url: header_marker,
      token: payload_marker,
      upstream_payload: transport_marker,
      original_payload: %{"private" => send_text_marker}
    }

    assert inspect(dispatch_request) ==
             "#CodexPooler.Gateway.Transports.UpstreamDispatch.Request<redacted>"

    formatted =
      UpstreamWebsocketSession.format_status(%{
        reason: RuntimeError.exception(payload_marker),
        message: {:request, request},
        state: :sys.get_state(session),
        log: [{:in, {:private_transport_message, transport_marker}}]
      })

    assert formatted.reason == {:exception, RuntimeError}
    assert formatted.message == :request
    assert formatted.state == status_state(status)
    assert formatted.log == []

    assert %{message: :send_text} =
             UpstreamWebsocketSession.format_status(%{message: {:send_text, send_text_marker}})

    assert %{message: :transport_message} =
             UpstreamWebsocketSession.format_status(%{
               message: {:private_transport_message, transport_marker}
             })

    for marker <- [header_marker, payload_marker, transport_marker, send_text_marker] do
      refute inspect(status) =~ marker
      refute inspect(request) =~ marker
      refute inspect(dispatch_request) =~ marker
      refute inspect(formatted) =~ marker
    end
  end

  test "direct accounting rejection logs the admission state before clearing it" do
    upstream = start_upstream(websocket_success("resp_ws_admission_diagnostics"))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(websocket_request(FakeUpstream.url(upstream)))
             )

    binding = direct_admission_binding(lifecycle_state(session), ordinary_receipt)
    now_ms = System.system_time(:millisecond)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               now_ms + 30_000,
               ordinary_receipt
             )

    assert {:ok, capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               make_ref(),
               now_ms
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               now_ms
             )

    payload = %{"model" => "gpt-test"}

    request_options =
      %{request_id: "admission-diagnostic-request"}
      |> RequestOptions.build("/backend-api/codex/responses", payload)
      |> RequestOptions.put_native_compaction_admission(
        capability,
        {:direct, session},
        lifecycle_state(session)
      )

    for current_state <- [:accounting_started_compact, :cleared] do
      log =
        capture_log(fn ->
          assert {:error, :invalid_transition} =
                   UpstreamWebsocketSession.mark_compaction_accounting_started(
                     session,
                     capability,
                     now_ms
                   )

          assert AccountingReservation.pre_attempt_failure(:invalid_transition, request_options) ==
                   %{
                     status: 500,
                     code: "gateway_reservation_failed",
                     message: "gateway request reservation failed",
                     retryable: false
                   }
        end)

      assert [line, reservation_line] = String.split(log, "\n", trim: true)
      assert line =~ "native compaction admission rejected"
      assert line =~ "step=mark_accounting_started"
      assert line =~ "phase=compact"
      assert line =~ "current_state=#{current_state}"
      assert line =~ "expected_state=reserved_compact"
      assert line =~ "topology=direct"
      assert line =~ "reason=invalid_transition"
      assert line =~ "native_lifecycle_id=#{binding.lifecycle_id}"
      assert reservation_line =~ "native_lifecycle_id=#{binding.lifecycle_id}"
      assert reservation_line =~ "request_id=admission-diagnostic-request"
      refute log =~ Base.encode16(capability.token)
    end

    malformed_capability = %{capability | phase: :private_phase_sentinel, binding: nil}

    malformed_log =
      capture_log(fn ->
        assert {:error, :invalid_transition} =
                 UpstreamWebsocketSession.mark_compaction_accounting_started(
                   session,
                   malformed_capability,
                   now_ms
                 )
      end)

    assert malformed_log =~ "phase=unknown"
    assert malformed_log =~ "native_lifecycle_id=none"
    refute malformed_log =~ "private_phase_sentinel"
  end

  test "direct admission reserves once, consumes immediately before send, and acknowledges compact collection" do
    observer = attach_native_compaction_observer()
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert %{generation: 0} = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    assert_receive {:upstream_websocket_frame, _warmup_frame}, @detection_timeout_ms

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    expires_at_ms = System.system_time(:millisecond) + 30_000

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               expires_at_ms,
               ordinary_receipt
             )

    control_ref = make_ref()

    assert {:ok, %Capability{} = capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               control_ref,
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               System.system_time(:millisecond)
             )

    request = %{
      raw_websocket_request(peer.url, self())
      | native_compaction_capability: capability,
        expected_connection_lifecycle: lifecycle
    }

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert :collected_unconfirmed = UpstreamWebsocketSession.compaction_admission_phase(session)

    digest = :crypto.hash(:sha256, "synthetic-compaction-item")

    confirmation = %Confirmation{
      source_phase: :compact,
      source_control_ref: control_ref,
      binding: %{binding | compaction_item_digest: digest}
    }

    assert :ok =
             UpstreamWebsocketSession.acknowledge_compact_finalization(
               session,
               {:success, digest, confirmation, expires_at_ms}
             )

    assert :pending_final = UpstreamWebsocketSession.compaction_admission_phase(session)

    final_binding = %{
      binding
      | window_digest: :crypto.hash(:sha256, "next-window"),
        context_digest: :crypto.hash(:sha256, "next-context"),
        window_number: binding.window_number + 1,
        compaction_item_digest: digest
    }

    assert {:ok, final_capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :final,
               final_binding,
               make_ref(),
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               final_capability,
               System.system_time(:millisecond)
             )

    final_request = %{
      raw_websocket_request(peer.url, self())
      | native_compaction_capability: final_capability,
        expected_connection_lifecycle: lifecycle
    }

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, final_request)

    assert :consumed_final = UpstreamWebsocketSession.compaction_admission_phase(session)

    assert observer.() ==
             expected_native_compaction_counts()
             |> Map.drop([:compact_runtime_proof_redeemed, :final_runtime_proof_redeemed])
  end

  # The provider's Close coalesced with a compaction's terminal closes the
  # connection between the compaction's collection and its confirmation
  # (findings#275). The close clears the admission but keeps the collection
  # as the one confirmation it can still accept: that confirmation succeeds
  # once and arms nothing, so the client gets its compaction and the final
  # runs as an ordinary turn; any other confirmation is refused as before.
  test "direct compaction whose connection closed behind its terminal is confirmed once without arming a final" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(session, ordinary_request(raw_websocket_request(peer.url, self())))

    assert_receive {:upstream_websocket_frame, _warmup_frame}, @detection_timeout_ms
    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    assert UpstreamWebsocketSession.live_connection(session) == {:ok, lifecycle}
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    expires_at_ms = System.system_time(:millisecond) + 30_000
    assert :ok = UpstreamWebsocketSession.arm_compact(session, binding, expires_at_ms, ordinary_receipt)
    control_ref = make_ref()
    assert {:ok, capability} = UpstreamWebsocketSession.reserve_compaction(session, :compact, binding, control_ref, System.system_time(:millisecond))
    assert :ok = UpstreamWebsocketSession.mark_compaction_accounting_started(session, capability, System.system_time(:millisecond))

    set_raw_websocket_peer_response_mode(peer, :terminal_then_coalesced_close)
    request = %{raw_websocket_request(peer.url, self()) | native_compaction_capability: capability, expected_connection_lifecycle: lifecycle}
    assert {:ok, %{terminal: "response.completed"}} = UpstreamWebsocketSession.request(session, request)

    # The Close came in the terminal's read: the connection and its admission
    # are gone before anything confirmed the compaction.
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
    assert UpstreamWebsocketSession.live_connection(session) == {:ok, %{lifecycle | generation: nil}}

    digest = :crypto.hash(:sha256, "synthetic-compaction-item")
    confirmation = %Confirmation{source_phase: :compact, source_control_ref: control_ref, binding: %{binding | compaction_item_digest: digest}}
    finalization = &UpstreamWebsocketSession.acknowledge_compact_finalization(session, {:success, digest, &1, expires_at_ms})

    assert {:error, :invalid_transition} = finalization.(%{confirmation | source_control_ref: make_ref()})
    assert :ok = finalization.(confirmation)
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
    assert {:error, :invalid_transition} = finalization.(confirmation)
  end

  # findings#270 row 270-334: a final past its bound answers the reservation
  # snapshot `expired`, the reason the admission ended, where it answered the
  # `owner_unavailable` of every other refusal and the socket logged the
  # refused reservation `cause=owner_unavailable`. One node, direct topology,
  # raw websocket peer, Full.
  test "direct reservation snapshot answers expired for a final past its bound" do
    %{session: session, peer: peer, binding: binding, lifecycle: lifecycle} = armed_direct_admission()
    capability = reserve_and_start_direct(session, :compact, binding)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, %{
               raw_websocket_request(peer.url, self())
               | native_compaction_capability: capability,
                 expected_connection_lifecycle: lifecycle
             })

    digest = :crypto.hash(:sha256, "synthetic-expired-final-compaction-item")
    confirmation = %Confirmation{source_phase: :compact, source_control_ref: capability.control_ref, binding: %{binding | compaction_item_digest: digest}}
    assert :ok = UpstreamWebsocketSession.acknowledge_compact_finalization(session, {:success, digest, confirmation, System.system_time(:millisecond) - 1})

    assert {:error, :expired} = UpstreamWebsocketSession.compaction_reservation_snapshot(session)
  end

  describe "direct native compaction admission clear reasons" do
    @short_receive_timeouts %{connect_timeout_ms: 1_000, receive_timeout_ms: 150}

    # findings#258 row 258-60: every clear on the direct upstream session names
    # its cause instead of defaulting to `:request_rejected`, the one reason that
    # stays reserved for the runtime's explicit clear after it rejected the
    # request. One node, direct topology, raw websocket peer, Full.
    test "an unsuccessful compact-phase exchange clears as compact_failure" do
      %{session: session, peer: peer, binding: binding, lifecycle: lifecycle} = armed_direct_admission()
      attach_direct_admission_clear_observer(binding.lifecycle_id)

      capability = reserve_and_start_direct(session, :compact, binding)
      set_raw_websocket_peer_response_mode(peer, :hold)

      assert {:error, _reason} =
               UpstreamWebsocketSession.request(session, %{
                 raw_websocket_request(peer.url, self())
                 | native_compaction_capability: capability,
                   expected_connection_lifecycle: lifecycle,
                   timeouts: @short_receive_timeouts
               })

      assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
      # The receive timeout retires the connection first; the exchange's own
      # clear then names the failed compact phase.
      assert drain_direct_admission_clear_reasons() == [:connection_closed, :compact_failure]
    end

    test "an unsuccessful final-phase exchange clears as final_failure" do
      %{session: session, peer: peer, binding: binding, lifecycle: lifecycle} = armed_direct_admission()
      attach_direct_admission_clear_observer(binding.lifecycle_id)

      final_binding = confirm_direct_compact(session, peer, binding, lifecycle)
      final_capability = reserve_and_start_direct(session, :final, final_binding)
      set_raw_websocket_peer_response_mode(peer, :hold)

      assert {:error, _reason} =
               UpstreamWebsocketSession.request(session, %{
                 raw_websocket_request(peer.url, self())
                 | native_compaction_capability: final_capability,
                   expected_connection_lifecycle: lifecycle,
                   timeouts: @short_receive_timeouts
               })

      assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
      assert drain_direct_admission_clear_reasons() == [:connection_closed, :final_failure]
    end

    test "the explicit clear control is the one request_rejected clear" do
      %{session: session, binding: binding} = armed_direct_admission()
      attach_direct_admission_clear_observer(binding.lifecycle_id)

      capability = reserve_and_start_direct(session, :compact, binding)
      assert :ok = UpstreamWebsocketSession.clear_compaction_admission(session, capability)
      assert [:request_rejected] = drain_direct_admission_clear_reasons()
    end

    # findings#258 row 258-130: the clear reasons were only in a debug log line
    # and an unexported telemetry event, so production could not see them. The
    # real session clears reach the exported counter; a close on a session that
    # never held an admission, which every upstream connection close runs
    # through the same clear path, is not counted.
    test "admission clears reach the exported counter by reason, stage and topology" do
      metric =
        Enum.find(
          CodexPoolerWeb.Telemetry.prometheus_metrics(),
          &(&1.name == [:codex_pooler, :gateway, :native_compaction, :admission_clear, :count])
        )

      assert metric
      registry = :"native_compaction_admission_clear_#{System.unique_integer([:positive])}"
      start_supervised!({TelemetryMetricsPrometheus.Core, metrics: [metric], name: registry, start_async: false})

      %{session: session, binding: binding} = armed_direct_admission()
      _capability = reserve_and_start_direct(session, :compact, binding)
      assert :ok = UpstreamWebsocketSession.close(session)

      {:ok, never_armed} = UpstreamWebsocketSession.start_link([])
      assert :ok = UpstreamWebsocketSession.close(never_armed)

      body = TelemetryMetricsPrometheus.Core.scrape(registry)

      assert body =~
               ~s(codex_pooler_gateway_native_compaction_admission_clear_count{reason="connection_closed",stage="compacting",topology="direct"} 1)

      refute body =~ ~s(stage="unknown")

      # Every admission phase maps to a named stage, so a phase added to the
      # admission cannot silently land in "unknown".
      for phase <- NativeCompactionLifecycleObservation.phases(), phase != :cleared do
        assert metric.tag_values.(%{reason: :final_failure, phase_from: phase, topology: :forwarded}).stage in ~w(armed compacting finalizing)
      end
    end
  end

  test "direct admission failures and replay emit no successful transition facts" do
    observer = attach_native_compaction_observer()
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    assert :ok = UpstreamWebsocketSession.arm_compact(session, binding, 30_000, ordinary_receipt)

    # An armed compaction has no bound any more (findings#270 row 270-317), so
    # the refusal is a reservation of the wrong phase.
    assert {:error, :invalid_transition} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :final,
               binding,
               make_ref(),
               30_001
             )

    assert observer.() == %{}
  end

  test "direct admission rejects stale capability without bytes and releases only pre-accounting cancellation" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    expires_at_ms = System.system_time(:millisecond) + 30_000

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               expires_at_ms,
               ordinary_receipt
             )

    assert {:ok, capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               make_ref(),
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.cancel_compaction_reservation(
               session,
               capability,
               System.system_time(:millisecond)
             )

    assert :pending_compact = UpstreamWebsocketSession.compaction_admission_phase(session)

    assert {:ok, capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               make_ref(),
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               System.system_time(:millisecond)
             )

    stale_capability =
      NativeCompactionAdmission.Capability.replace_token(
        capability,
        :crypto.strong_rand_bytes(32)
      )

    request = %{
      raw_websocket_request(peer.url, self())
      | native_compaction_capability: stale_capability,
        expected_connection_lifecycle: lifecycle
    }

    assert {:error, %{reason: :native_compaction_capability_rejected}} =
             UpstreamWebsocketSession.request(session, request)

    refute_received {:raw_upstream_websocket_request, 1, 2}
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
  end

  test "direct admission clears on finalization failure, invalidation, reconnect, and caller death" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    expires_at_ms = System.system_time(:millisecond) + 30_000

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               expires_at_ms,
               ordinary_receipt
             )

    assert :ok = UpstreamWebsocketSession.acknowledge_compact_finalization(session, :failure)
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    binding = direct_admission_binding(lifecycle, ordinary_receipt)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               expires_at_ms,
               ordinary_receipt
             )

    assert :ok = UpstreamWebsocketSession.invalidate_connection(session)
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    replacement_lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    assert replacement_lifecycle.generation == lifecycle.generation + 1
    refute replacement_lifecycle == lifecycle

    replacement_binding = direct_admission_binding(replacement_lifecycle, ordinary_receipt)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               replacement_binding,
               expires_at_ms,
               ordinary_receipt
             )

    Agent.update(peer.state, &%{&1 | response_mode: :hold})

    owner = self()

    # Held timeouts: with the 1 s receive timeout a late kill found the request
    # already timed out, so its DOWN carried `:normal` and the caller-death
    # path was never taken (findings#206 row 206-320 (e)).
    held_request = %{raw_websocket_request(peer.url, owner) | timeouts: @held_timeouts}
    request_pid = spawn(fn -> UpstreamWebsocketSession.request(session, held_request) end)
    request_monitor = Process.monitor(request_pid)

    assert_receive {:raw_upstream_websocket_request, 2, 2}, @message_detection_timeout_ms
    Process.exit(request_pid, :kill)

    assert_receive {:DOWN, ^request_monitor, :process, ^request_pid, :killed},
                   @message_detection_timeout_ms

    _ = :sys.get_state(session)
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
  end

  test "direct admission rejects malformed controls and stale lifecycle before upstream send" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:error, :invalid_input} = UpstreamWebsocketSession.arm_compact(session, %{}, -1)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.reserve_compaction(session, :unknown, %{}, nil, -1)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    expires_at_ms = System.system_time(:millisecond) + 30_000

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               expires_at_ms,
               ordinary_receipt
             )

    assert {:ok, capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               make_ref(),
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               System.system_time(:millisecond)
             )

    stale_lifecycle = %{lifecycle | generation: lifecycle.generation + 1}

    request = %{
      raw_websocket_request(peer.url, self())
      | native_compaction_capability: capability,
        expected_connection_lifecycle: stale_lifecycle
    }

    assert {:error, %{reason: :native_compaction_capability_rejected}} =
             UpstreamWebsocketSession.request(session, request)

    assert Agent.get(peer.state, & &1.connection_count) == 1
    assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
  end

  test "direct admission preserves the current capability after a stale reserve attempt" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)
    now_ms = System.system_time(:millisecond)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               now_ms + 30_000,
               ordinary_receipt
             )

    assert {:ok, capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               make_ref(),
               now_ms
             )

    stale_binding = %{binding | generation: binding.generation + 1}

    assert {:error, :binding_mismatch} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               stale_binding,
               make_ref(),
               now_ms
             )

    assert :reserved_compact = UpstreamWebsocketSession.compaction_admission_phase(session)
    refute_received {:raw_upstream_websocket_request, 1, 2}

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               now_ms
             )

    request = %{
      raw_websocket_request(peer.url, self())
      | native_compaction_capability: capability,
        expected_connection_lifecycle: lifecycle
    }

    assert {:ok, %{terminal: "response.completed", response_id: "resp_raw_ws_1_2"}} =
             UpstreamWebsocketSession.request(session, request)

    assert :collected_unconfirmed = UpstreamWebsocketSession.compaction_admission_phase(session)
  end

  test "public admission APIs return bounded errors for every malformed call shape" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:error, :invalid_input} = UpstreamWebsocketSession.connection_lifecycle_snapshot(:bad)
    assert {:error, :invalid_input} = UpstreamWebsocketSession.arm_compact(:bad, %{}, -1)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.authorize_first_compact_collection(:bad, %{}, nil)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.record_first_compact_collected(:bad, %{})

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.reserve_compaction(:bad, :unknown, %{}, nil, -1)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.mark_compaction_accounting_started(:bad, %{}, -1)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.cancel_compaction_reservation(:bad, %{}, -1)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.acknowledge_compact_finalization(:bad, :failure)

    assert {:error, :invalid_input} =
             UpstreamWebsocketSession.acknowledge_compact_finalization(session, :invalid)

    assert {:error, :invalid_input} = UpstreamWebsocketSession.clear_compaction_admission(:bad)
    assert {:error, :invalid_input} = UpstreamWebsocketSession.compaction_admission_phase(:bad)
  end

  test "forwarded handoff redeems on the live generation immediately before one physical send" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

    assert_receive {:upstream_websocket_frame, _warmup_frame}, @detection_timeout_ms

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    handoff = forwarded_handoff_probe(lifecycle, :full, self())

    request = %{
      raw_websocket_request(peer.url, self())
      | forwarded_owner_send_handoff: handoff,
        effective_serving_mode: "full"
    }

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:forwarded_handoff_redeemed, ^lifecycle, :full}, @detection_timeout_ms
    assert_receive {:upstream_websocket_frame, _accepted_frame}, @detection_timeout_ms

    assert {:error, %{reason: :native_compaction_capability_rejected}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:forwarded_handoff_replay, ^lifecycle, :full}, @detection_timeout_ms
    refute_received {:upstream_websocket_frame, _extra_frame}
  end

  test "forwarded handoff rejects replacement generation and mixed direct authorization with zero bytes" do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

    assert_receive {:upstream_websocket_frame, _warmup_frame}, @detection_timeout_ms

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    stale_handoff = forwarded_handoff_probe(lifecycle, :full, self())

    assert :ok = UpstreamWebsocketSession.invalidate_connection(session)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

    assert_receive {:upstream_websocket_frame, _replacement_frame}, @detection_timeout_ms

    replacement_lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    assert replacement_lifecycle.generation == lifecycle.generation + 1

    stale_request = %{
      raw_websocket_request(peer.url, self())
      | forwarded_owner_send_handoff: stale_handoff,
        effective_serving_mode: "full"
    }

    assert {:error, %{reason: :native_compaction_capability_rejected}} =
             UpstreamWebsocketSession.request(session, stale_request)

    assert_receive {:forwarded_handoff_stale, ^replacement_lifecycle, :full},
                   @detection_timeout_ms

    refute_received {:upstream_websocket_frame, _stale_frame}

    mixed_handoff = forwarded_handoff_probe(replacement_lifecycle, :full, self())
    mixed_binding = direct_admission_binding(replacement_lifecycle)

    mixed_capability = %Capability{
      phase: :compact,
      binding: mixed_binding,
      control_ref: make_ref(),
      token: :crypto.strong_rand_bytes(32),
      expires_at_ms: System.system_time(:millisecond) + 30_000
    }

    mixed_request = %{
      stale_request
      | forwarded_owner_send_handoff: mixed_handoff,
        native_compaction_capability: mixed_capability,
        expected_connection_lifecycle: replacement_lifecycle
    }

    assert {:error, %{reason: :native_compaction_capability_rejected}} =
             UpstreamWebsocketSession.request(session, mixed_request)

    refute_received {:forwarded_handoff_redeemed, _lifecycle, _mode}
    refute_received {:upstream_websocket_frame, _mixed_frame}
  end

  test "OTP termination report redacts installed request state and crashing transport message" do
    header_marker = private_marker(:crash_header)
    payload_marker = private_marker(:crash_payload)
    transport_marker = private_marker(:crash_transport)

    upstream = start_upstream(websocket_success("resp_ws_crash_projection"))
    {:ok, session} = GenServer.start(UpstreamWebsocketSession, :new)
    monitor = Process.monitor(session)
    :ok = :sys.log(session, true)

    send(session, {:private_transport_message, transport_marker})
    _state_after_transport_message = :sys.get_state(session)

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | headers: [{"x-private-crash", header_marker}],
        payload: CodexPooler.JSON.encode!(%{"input" => payload_marker}),
        writer: fn _text -> raise "synthetic writer crash" end
    }

    captured_log =
      capture_log(fn ->
        assert {:error, %{reason: :upstream_websocket_session_unavailable}} =
                 UpstreamWebsocketSession.request(session, request)

        assert_receive {:DOWN, ^monitor, :process, ^session, _reason}, @detection_timeout_ms
      end)

    assert captured_log =~ "GenServer"
    assert captured_log =~ "terminating"
    assert captured_log =~ "RuntimeError"
    assert captured_log =~ "UpstreamWebsocketSession.handle_text_frame"

    for marker <- [header_marker, payload_marker, transport_marker] do
      refute captured_log =~ marker
    end
  end

  @tag :websocket_owner_pin
  test "PIN-P02 exact legacy typeless binary id remains terminal without status or object" do
    frame = ~s({"id":"resp_pin_legacy_typeless"})
    upstream = start_upstream(FakeUpstream.websocket_text_frames([frame]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{body: body, terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    assert body == "data: #{frame}\n\n"
  end

  test "public mapper classifies a canonicalized typeless detail as a terminal failure" do
    detail = ~s({"detail":"synthetic terminal detail"})
    upstream = start_upstream(FakeUpstream.websocket_text_frames([detail]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1,
        writer: fn frame -> send(parent, {:mapped_terminal_frame, frame}) end
    }

    assert {:ok, %{body: body, terminal: "response.failed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:mapped_terminal_frame, frame}

    assert %{"type" => "response.failed", "error" => %{"code" => "upstream_terminal_failure"}} =
             CodexPooler.JSON.decode!(frame)

    assert body =~ "upstream_terminal_failure"
    refute body =~ "synthetic terminal detail"
  end

  for {delivery, surface} <- [
        {:relay, :unmapped},
        {:relay, :native},
        {:relay, :public},
        {:collect_full_history, :native},
        {:collect_compaction, :native}
      ] do
    @tag delivery: delivery, surface: surface
    test "#{surface} #{delivery} without a steering lane treats the reserved provider error as an ordinary terminal", ctx do
      assert_unsteered_native_lane_error!(ctx.delivery, ctx.surface)
    end
  end

  @tag :websocket_owner_regression
  test "RED-R01 response.done followed by clean close completes before close classification" do
    frame =
      CodexPooler.JSON.encode!(%{
        "type" => "response.done",
        "response" => %{"id" => "resp_red_done", "status" => "completed"}
      })

    upstream = start_upstream(FakeUpstream.websocket_text_frames([frame]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{body: body, terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    assert body == "data: #{frame}\n\n"
  end

  test "malformed response.done stays nonterminal until a valid terminal arrives" do
    malformed =
      CodexPooler.JSON.encode!(%{
        "type" => "response.done",
        "response" => %{"id" => "resp_malformed_done", "status" => "failed"}
      })

    completed =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_after_malformed", "status" => "completed"}
      })

    upstream =
      start_upstream(FakeUpstream.websocket_text_frames([malformed, completed]))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{body: body, terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    assert body == "data: #{malformed}\n\ndata: #{completed}\n\n"
  end

  test "characterization preserves websocket result body status headers and frame metadata" do
    frame = %{
      "type" => "response.failed",
      "response" => %{
        "id" => "resp_ws_result_characterization",
        "error" => %{"code" => "rate_limit_exceeded"}
      },
      "headers" => %{
        "openai-request-id" => "frame-request-characterization",
        "x-private-header" => "private-header-characterization"
      }
    }

    upstream =
      start_upstream(FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(frame)]))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | writer: fn text -> send(parent, {:characterization_writer_frame, text}) end
    }

    assert {:ok, result} =
             UpstreamWebsocketSession.request(session, request)

    expected_frame = Map.delete(frame, "headers")

    assert Map.take(result, [:body, :status, :terminal, :websocket_frame_headers]) == %{
             body: "data: #{CodexPooler.JSON.encode!(frame)}\n\n",
             status: 200,
             terminal: "response.failed",
             websocket_frame_headers: %{
               "openai-request-id" => "frame-request-characterization"
             }
           }

    assert Enum.all?(result.headers, fn {name, value} ->
             is_binary(name) and is_binary(value)
           end)

    assert Enum.any?(result.headers, fn {name, value} ->
             name == "sec-websocket-accept" and byte_size(value) > 0
           end)

    assert_receive {:characterization_writer_frame, downstream_frame}
    assert CodexPooler.JSON.decode!(downstream_frame) == expected_frame
    refute downstream_frame =~ "private-header-characterization"
  end

  test "decoded observer sees raw frames while retained body keeps mapped provider bytes" do
    rate_limit = ~s({"type":"codex.rate_limits","rate_limits":{}})
    malformed = ~s({"type":"response.output_text.delta")

    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.failed",
        "response" => %{
          "id" => "resp_decoded_observer",
          "status" => "failed",
          "error" => %{"code" => "server_error"}
        },
        "headers" => %{"openai-request-id" => "observer-request"}
      })

    upstream =
      start_upstream(FakeUpstream.websocket_text_frames([rate_limit, malformed, terminal]))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1,
        frame_observer: fn frame, decoded ->
          send(parent, {:observed_frame, byte_size(frame), decoded})
        end
    }

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)

    assert_receive {:observed_frame, rate_limit_bytes, %{"type" => "codex.rate_limits"}}
    assert rate_limit_bytes == byte_size(rate_limit)
    assert_receive {:observed_frame, malformed_bytes, :undecodable}
    assert malformed_bytes == byte_size(malformed)

    assert_receive {:observed_frame, terminal_bytes,
                    %{
                      "type" => "response.failed",
                      "response" => %{"status" => "failed"},
                      "headers" => %{"openai-request-id" => "observer-request"}
                    }}

    assert terminal_bytes == byte_size(terminal)
    assert result.terminal == "response.failed"
    assert result.websocket_frame_headers == %{"openai-request-id" => "observer-request"}
    assert result.body =~ "data: #{rate_limit}\n\ndata: #{malformed}\n\n"
    refute result.body =~ "observer-request"
  end

  test "mapper and writer callback failures remain terminal for the upstream session" do
    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_mandatory_callback_failure", "status" => "completed"}
      })

    Enum.each([:mapper, :writer], fn callback_kind ->
      upstream = start_upstream(FakeUpstream.websocket_text_frames([terminal]))
      {:ok, session} = GenServer.start(UpstreamWebsocketSession, :new)
      monitor = Process.monitor(session)
      parent = self()

      request =
        case callback_kind do
          :mapper ->
            %{
              websocket_request(FakeUpstream.url(upstream))
              | message_mapper: fn _text -> raise "synthetic mapper callback failure" end,
                writer: fn _text -> send(parent, :mapper_writer_called) end
            }

          :writer ->
            %{
              websocket_request(FakeUpstream.url(upstream))
              | writer: fn _text -> raise "synthetic writer callback failure" end
            }
        end

      capture_log(fn ->
        assert {:error, %{reason: :upstream_websocket_session_unavailable}} =
                 UpstreamWebsocketSession.request(session, request)

        assert_receive {:DOWN, ^monitor, :process, ^session, {%RuntimeError{}, callback_stacktrace}},
                       @detection_timeout_ms

        {expected_function, expected_arity} =
          if callback_kind == :mapper, do: {:map_message, 3}, else: {:handle_text_frame, 6}

        assert stack_has_mfa?(
                 callback_stacktrace,
                 UpstreamWebsocketSession,
                 expected_function,
                 expected_arity
               )
      end)

      refute_received :mapper_writer_called
    end)
  end

  test "observer exception throw and exit are contained before exactly-once terminal delivery" do
    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_optional_observer_failure", "status" => "completed"}
      })

    Enum.each(
      [
        {:error, "Elixir.RuntimeError", fn marker -> raise RuntimeError, marker end},
        {:throw, "none", fn marker -> throw({:observer_throw, marker}) end},
        {:exit, "none", fn marker -> exit({:observer_exit, marker}) end}
      ],
      fn {failure_kind, exception_class, fail_observer} ->
        marker = private_marker(failure_kind)

        upstream =
          start_upstream(
            # provenance: synthetic_adversarial
            FakeUpstream.strict_sequence([
              strict_websocket_turn(FakeUpstream.websocket_text_frames([terminal])),
              strict_websocket_success("resp_after_optional_observer_failure")
            ])
          )

        {:ok, session} = GenServer.start(UpstreamWebsocketSession, :new)
        monitor = Process.monitor(session)
        parent = self()

        request = %{
          websocket_request(FakeUpstream.url(upstream))
          | frame_observer: fn _text, _decoded ->
              send(parent, {:observer_called, failure_kind})
              fail_observer.(marker)
            end,
            writer: fn frame, discriminator ->
              send(parent, {:observer_failure_writer, failure_kind, frame, discriminator})
            end
        }

        {result, logs} =
          with_log(fn ->
            UpstreamWebsocketSession.request(session, request)
          end)

        assert {:ok, %{terminal: "response.completed", status: 200}} = result
        assert_receive {:observer_called, ^failure_kind}

        assert_receive {:observer_failure_writer, ^failure_kind, ^terminal, %{terminal: "response.completed"}}

        refute_received {:observer_called, ^failure_kind}
        refute_received {:observer_failure_writer, ^failure_kind, _frame, _discriminator}
        refute_received {:DOWN, ^monitor, :process, ^session, _reason}
        assert Process.alive?(session)

        assert length(Regex.scan(~r/upstream websocket frame observer failed/, logs)) == 1
        assert logs =~ "operation=observe_frame"
        assert logs =~ "failure_kind=#{failure_kind}"
        assert logs =~ "exception_class=#{exception_class}"
        refute logs =~ marker

        assert {:ok, %{terminal: "response.completed", status: 200}} =
                 UpstreamWebsocketSession.request(
                   session,
                   websocket_request(FakeUpstream.url(upstream))
                 )

        assert Process.alive?(session)
        assert :ok = FakeUpstream.verify!(upstream)
        :ok = UpstreamWebsocketSession.close(session)
      end
    )
  end

  test "two-argument writers receive the mapped terminal discriminator" do
    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_writer_discriminator", "status" => "completed"}
      })

    upstream = start_upstream(FakeUpstream.websocket_text_frames([terminal]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | writer: fn frame, discriminator ->
          send(parent, {:classified_writer_frame, frame, discriminator})
        end
    }

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:classified_writer_frame, ^terminal, %{terminal: "response.completed"}}
  end

  test "native snapshot emits metadata before a sanitized terminal failure while observers retain raw data" do
    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.failed",
        "headers" => %{
          "openai-model" => "frame-model",
          "x-models-etag" => "provider-etag",
          "authorization" => "hostile-auth"
        },
        "response" => %{
          "status" => "failed",
          "error" => %{"code" => "server_error"},
          "headers" => %{
            "x-reasoning-included" => true,
            "cookie" => "hostile-cookie"
          }
        }
      })

    upstream = start_upstream(FakeUpstream.websocket_text_frames([terminal]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_codex_response_control: %TurnSnapshot{models_etag: "pooler-etag"},
        writer: fn frame -> send(parent, {:native_metadata_frame, frame}) end,
        frame_observer: fn frame, decoded ->
          send(parent, {:native_metadata_observer, frame, decoded})
        end
    }

    assert {:ok, %{terminal: "response.failed"} = result} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:native_metadata_frame, metadata}
    assert metadata_event(metadata) == %{"x-models-etag" => "pooler-etag"}
    assert_receive {:native_metadata_frame, sanitized_terminal}

    assert CodexPooler.JSON.decode!(sanitized_terminal) == %{
             "type" => "response.failed",
             "headers" => %{"openai-model" => "frame-model"},
             "response" => %{
               "status" => "failed",
               "error" => %{"code" => "server_error"},
               "headers" => %{"x-reasoning-included" => "true"}
             }
           }

    assert_receive {:native_metadata_observer, ^terminal, observed}
    assert observed["headers"]["authorization"] == "hostile-auth"
    assert observed["response"]["headers"]["cookie"] == "hostile-cookie"
    assert result.body == "data: #{terminal}\n\n"
    assert result.body =~ "hostile-auth"
    assert result.body =~ "hostile-cookie"
    assert result.body =~ "provider-etag"
    refute sanitized_terminal =~ "hostile-auth"
    refute sanitized_terminal =~ "hostile-cookie"
    refute sanitized_terminal =~ "provider-etag"
    refute_received {:native_metadata_frame, _extra}
  end

  test "native snapshot preserves model and reasoning inclusion from the current upstream handshake" do
    peer =
      start_raw_websocket_peer(
        upgrade_headers: [
          {"OpenAI-Model", "handshake-model"},
          {"x-reasoning-included", "false"},
          {"x-models-etag", "provider-etag"},
          {"set-cookie", "hostile-cookie"},
          {"openai-request-id", "hostile-request-id"}
        ]
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      raw_websocket_request(peer.url, self())
      | native_codex_response_control: %TurnSnapshot{models_etag: "pooler-etag"}
    }

    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)
    assert_receive {:upstream_websocket_frame, metadata}

    assert metadata_event(metadata) == %{
             "openai-model" => "handshake-model",
             "x-reasoning-included" => "true",
             "x-models-etag" => "pooler-etag"
           }

    assert_receive {:upstream_websocket_frame, accepted}
    assert %{"id" => _id} = CodexPooler.JSON.decode!(accepted)
    refute metadata =~ "provider-etag"
    refute metadata =~ "hostile-cookie"
    refute metadata =~ "hostile-request-id"

    assert {:ok, reused_result} = UpstreamWebsocketSession.request(session, request)
    assert reused_result.upstream_websocket_connection.reused
    assert_receive {:upstream_websocket_frame, reused_metadata}
    assert metadata_event(reused_metadata) == metadata_event(metadata)
    assert_receive {:upstream_websocket_frame, reused_accepted}
    assert %{"id" => _id} = CodexPooler.JSON.decode!(reused_accepted)
    refute_received {:upstream_websocket_frame, _extra}

    for {headers, included?} <- [{[], false}, {[{"x-reasoning-included", ""}], true}] do
      Agent.update(peer.state, &%{&1 | upgrade_headers: headers})
      request = %{request | headers: request.headers ++ [{"x-fixture-connection", to_string(included?)}]}
      assert {:ok, fresh_result} = UpstreamWebsocketSession.request(session, request)
      refute fresh_result.upstream_websocket_connection.reused
      assert_receive {:upstream_websocket_frame, fresh_metadata}
      assert Map.has_key?(metadata_event(fresh_metadata), "x-reasoning-included") == included?
      assert_receive {:upstream_websocket_frame, fresh_response}
      assert %{"id" => _id} = CodexPooler.JSON.decode!(fresh_response)
    end
  end

  test "native snapshot removes malformed top-level and nested header containers" do
    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "headers" => ["invalid-container"],
        "response" => %{"status" => "completed", "headers" => "invalid-container"}
      })

    upstream = start_upstream(FakeUpstream.websocket_text_frames([terminal]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_codex_response_control: %TurnSnapshot{models_etag: "pooler-etag"},
        writer: fn frame -> send(parent, {:malformed_metadata_frame, frame}) end,
        frame_observer: fn frame, decoded ->
          send(parent, {:malformed_metadata_observer, frame, decoded})
        end
    }

    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)
    assert_receive {:malformed_metadata_frame, metadata}
    assert metadata_event(metadata) == %{"x-models-etag" => "pooler-etag"}
    assert_receive {:malformed_metadata_frame, sanitized}

    assert CodexPooler.JSON.decode!(sanitized) == %{
             "type" => "response.completed",
             "response" => %{"status" => "completed"}
           }

    assert_receive {:malformed_metadata_observer, ^terminal, observed}
    assert observed["headers"] == ["invalid-container"]
    assert observed["response"]["headers"] == "invalid-container"
    refute_received {:malformed_metadata_frame, _extra}
  end

  test "native snapshot emits none for retryable first output and once for later accepted output" do
    retryable =
      CodexPooler.JSON.encode!(%{
        "type" => "error",
        "status" => 400,
        "headers" => %{"authorization" => "retry-hostile-auth"},
        "response" => %{"headers" => %{"cookie" => "retry-hostile-cookie"}},
        "error" => %{
          "type" => "invalid_request_error",
          "code" => "invalid_api_key"
        }
      })

    accepted =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })

    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(FakeUpstream.websocket_text_frames([retryable])),
          strict_websocket_turn(FakeUpstream.websocket_text_frames([accepted]))
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_codex_response_control: %TurnSnapshot{models_etag: "retry-etag"},
        writer: fn frame -> send(parent, {:retry_metadata_frame, frame}) end,
        frame_observer: fn frame, decoded ->
          send(parent, {:retry_metadata_observer, frame, decoded})
        end
    }

    assert {:error, %{reason: {:auth_refresh_first_event, _failure}} = retry_result} =
             UpstreamWebsocketSession.request(session, request)

    assert retry_result.body == "data: #{retryable}\n\n"
    assert retry_result.body =~ "retry-hostile-auth"
    assert retry_result.body =~ "retry-hostile-cookie"
    refute_received {:retry_metadata_frame, _frame}
    refute_received {:retry_metadata_observer, _frame, _decoded}

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:retry_metadata_frame, metadata}
    assert metadata_event(metadata) == %{"x-models-etag" => "retry-etag"}
    assert_receive {:retry_metadata_frame, ^accepted}
    assert_receive {:retry_metadata_observer, ^accepted, %{"type" => "response.completed"}}
    refute_received {:retry_metadata_frame, _extra}
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "native websocket preserves a structural child text delta byte-for-byte" do
    child_delta =
      ~s({"type":"response.output_text.delta","output_index":1,"content_index":0,"sequence_number":7,"delta":"sanitized-child-delta"})

    terminal =
      ~s({"type":"response.completed","response":{"id":"resp_sanitized_child_delta","status":"completed"}})

    upstream = start_upstream(FakeUpstream.websocket_text_frames([child_delta, terminal]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | writer: fn frame -> send(parent, {:native_child_delta_frame, frame}) end,
        message_mapper: &StreamProtocol.canonicalize_native_codex_responses_json_message/1
    }

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:native_child_delta_frame, ^child_delta}
    assert_receive {:native_child_delta_frame, terminal_frame}
    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(terminal_frame)
  end

  test "same-key requests reuse one FakeUpstream connection and process replacement opens another" do
    upstream =
      start_upstream(
        # Strict finite scenario: the same-key requests share the first physical
        # connection and the replacement session must open a second one.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence(
          Enum.map([{1, 1}, {2, 1}, {3, 2}], fn {index, connection_ordinal} ->
            strict_websocket_success("resp_ws_connection_characterization_#{index}",
              websocket_connection_ordinal: connection_ordinal
            )
          end)
        )
      )

    request = websocket_request(FakeUpstream.url(upstream))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    initial_lifecycle = lifecycle_state(session)
    assert initial_lifecycle.generation == 0

    assert {:ok, first_result} = UpstreamWebsocketSession.request(session, request)

    first_lifecycle = lifecycle_state(session)
    assert first_lifecycle == %{initial_lifecycle | generation: 1}
    assert_connection_metadata(first_result, first_lifecycle, false, false)

    assert {:ok, reused_result} = UpstreamWebsocketSession.request(session, request)

    assert lifecycle_state(session) == first_lifecycle
    assert_connection_metadata(reused_result, first_lifecycle, true, false)
    assert [first_request, second_request] = FakeUpstream.requests(upstream)
    assert first_request.websocket_connection_id == second_request.websocket_connection_id
    assert FakeUpstream.websocket_connection_count(upstream) == 1

    monitor = Process.monitor(session)
    :ok = UpstreamWebsocketSession.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^session, :normal}, @message_detection_timeout_ms

    {:ok, replacement} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(replacement) end)
    replacement_initial_lifecycle = lifecycle_state(replacement)

    assert replacement_initial_lifecycle.generation == 0
    assert replacement_initial_lifecycle.lifecycle_id != initial_lifecycle.lifecycle_id

    assert {:ok, replacement_result} = UpstreamWebsocketSession.request(replacement, request)

    replacement_lifecycle = %{replacement_initial_lifecycle | generation: 1}
    assert lifecycle_state(replacement) == replacement_lifecycle
    assert_connection_metadata(replacement_result, replacement_lifecycle, false, false)

    assert [first_request, second_request, replacement_request] =
             FakeUpstream.requests(upstream)

    assert first_request.websocket_connection_id == second_request.websocket_connection_id
    assert replacement_request.websocket_connection_id != first_request.websocket_connection_id
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "routing hint changes reuse the connection while an account header change opens another" do
    first_hint = "model=provider-routing-model;tier=priority"
    other_model_hint = "model=provider-other-model"

    upstream =
      start_upstream(
        # Tier and model hint changes ride the first physical connection, whose
        # handshake keeps the first hint; an account header change reconnects.
        # provenance: observed released Codex client source core/src/client.rs websocket_connection (reconnect only on endpoint change or close; replies invented)
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_hint_priority",
            websocket_connection_ordinal: 1,
            headers: [
              required: %{
                "x-codex-routing-hint" => first_hint,
                "chatgpt-account-id" => "account-a"
              }
            ]
          ),
          strict_websocket_success("resp_ws_hint_default_tier",
            websocket_connection_ordinal: 1,
            headers: [required: %{"x-codex-routing-hint" => first_hint}]
          ),
          strict_websocket_success("resp_ws_hint_model_switch",
            websocket_connection_ordinal: 1,
            headers: [required: %{"x-codex-routing-hint" => first_hint}]
          ),
          strict_websocket_success("resp_ws_hint_account_switch",
            websocket_connection_ordinal: 2,
            headers: [
              required: %{
                "x-codex-routing-hint" => other_model_hint,
                "chatgpt-account-id" => "account-b"
              }
            ]
          )
        ])
      )

    base_request = websocket_request(FakeUpstream.url(upstream))

    request = fn account, hint ->
      %{
        base_request
        | headers: [{"chatgpt-account-id", account}, {"x-codex-routing-hint", hint}]
      }
    end

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, first_result} =
             UpstreamWebsocketSession.request(session, request.("account-a", first_hint))

    first_lifecycle = lifecycle_state(session)
    assert_connection_metadata(first_result, first_lifecycle, false, false)

    assert {:ok, default_tier_result} =
             UpstreamWebsocketSession.request(
               session,
               request.("account-a", "model=provider-routing-model")
             )

    assert_connection_metadata(default_tier_result, first_lifecycle, true, false)

    assert {:ok, model_switch_result} =
             UpstreamWebsocketSession.request(session, request.("account-a", other_model_hint))

    assert_connection_metadata(model_switch_result, first_lifecycle, true, false)

    assert {:ok, account_switch_result} =
             UpstreamWebsocketSession.request(session, request.("account-b", other_model_hint))

    refute account_switch_result.upstream_websocket_connection.reused
    assert FakeUpstream.websocket_connection_count(upstream) == 2

    assert [first_id, first_id, first_id, account_id] =
             Enum.map(FakeUpstream.requests(upstream), & &1.websocket_connection_id)

    refute account_id == first_id
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "provider session header values scope connection reuse" do
    session_a = %{
      "session-id" => "session-a",
      "thread-id" => "thread-a",
      "x-client-request-id" => "thread-a"
    }

    session_b = %{
      "session-id" => "session-b",
      "thread-id" => "thread-b",
      "x-client-request-id" => "thread-b"
    }

    upstream =
      start_upstream(
        # The same client session values ride one connection; other values or
        # none open another, so a handshake never carries a different session.
        # provenance: observed released Codex client source core/src/client.rs build_websocket_headers and websocket_connection (session headers fixed per client connection; replies invented)
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_session_a_first",
            websocket_connection_ordinal: 1,
            headers: [required: session_a]
          ),
          strict_websocket_success("resp_ws_session_a_second",
            websocket_connection_ordinal: 1,
            headers: [required: session_a]
          ),
          strict_websocket_success("resp_ws_session_b",
            websocket_connection_ordinal: 2,
            headers: [required: session_b]
          ),
          strict_websocket_success("resp_ws_session_absent",
            websocket_connection_ordinal: 3,
            headers: [forbidden: Map.keys(session_a)]
          )
        ])
      )

    base_request = websocket_request(FakeUpstream.url(upstream))

    request = fn session_headers ->
      %{
        base_request
        | headers: [{"chatgpt-account-id", "account-a"} | Enum.sort(session_headers)]
      }
    end

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, first_result} = UpstreamWebsocketSession.request(session, request.(session_a))
    first_lifecycle = lifecycle_state(session)
    assert_connection_metadata(first_result, first_lifecycle, false, false)

    assert {:ok, second_result} = UpstreamWebsocketSession.request(session, request.(session_a))
    assert_connection_metadata(second_result, first_lifecycle, true, false)

    assert {:ok, other_session_result} =
             UpstreamWebsocketSession.request(session, request.(session_b))

    refute other_session_result.upstream_websocket_connection.reused

    assert {:ok, absent_result} = UpstreamWebsocketSession.request(session, request.(%{}))
    refute absent_result.upstream_websocket_connection.reused

    assert FakeUpstream.websocket_connection_count(upstream) == 3

    assert [first_id, first_id, other_id, absent_id] =
             Enum.map(FakeUpstream.requests(upstream), & &1.websocket_connection_id)

    assert length(Enum.uniq([first_id, other_id, absent_id])) == 3
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "ordinary successful and request-terminal work keep one connection reusable" do
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_response("resp_ws_ordinary_success_before_terminal", 1),
          strict_websocket_turn(FakeUpstream.websocket_terminal_failure("invalid_request_error"),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}]
          ),
          strict_websocket_response("resp_ws_ordinary_success_after_terminal", 1)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = generation_request(FakeUpstream.url(upstream))

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert {:ok, %{terminal: "response.failed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert %{1 => 3} = generation_request_counts(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "an aging native websocket still reuses its physical connection" do
    upstream =
      start_upstream(
        FakeUpstream.strict_sequence([
          strict_websocket_response("resp_aging_native_first", 1),
          strict_websocket_response("resp_aging_native_next", 1)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = %{generation_request(FakeUpstream.url(upstream)) | message_mapper: &StreamProtocol.canonicalize_native_codex_responses_json_message/1}

    assert {:ok, %{terminal: "response.completed"}} = UpstreamWebsocketSession.request(session, request)
    lifecycle = lifecycle_state(session)

    :ok = WebsocketOwnerNodeHarness.set_upstream_connection_age(session, :timer.minutes(55))

    assert {:ok, %{terminal: "response.completed"} = result} = UpstreamWebsocketSession.request(session, request)
    assert_connection_metadata(result, lifecycle, true, false)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :findings116
  test "connection-limit fixture withholds its terminal and records one queued next send" do
    terminal_ref = make_ref()

    upstream =
      start_upstream(
        # provenance: synthetic_adversarial (response.failed envelope variants; #116 saw a type error terminal)
        FakeUpstream.strict_sequence([
          strict_websocket_response("resp_ws_limit_fixture_warmup", 1),
          strict_websocket_turn(
            FakeUpstream.websocket_connection_limit_terminal_barrier(
              shape: :nested,
              notify: self(),
              release_ref: terminal_ref
            ),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}]
          ),
          strict_websocket_response("resp_ws_limit_fixture_next", 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = generation_request(FakeUpstream.url(upstream), @held_timeouts)

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    terminal_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:fake_upstream_websocket_barrier, :before_terminal, websocket_pid, ^terminal_ref},
                   @message_detection_timeout_ms

    assert FakeUpstream.websocket_connection_alive?(upstream, 1)

    parent = self()

    next_task =
      Task.async(fn ->
        send(parent, :findings116_next_request_task_started)
        UpstreamWebsocketSession.request(session, request)
      end)

    assert_receive :findings116_next_request_task_started, @message_detection_timeout_ms
    send(websocket_pid, {:fake_upstream_release_websocket, terminal_ref})

    assert {:error, %{reason: {:retryable_first_event, %{code: "websocket_connection_limit_reached"}}}} =
             Task.await(terminal_task, @message_detection_timeout_ms)

    assert {:ok, %{terminal: "response.completed"}} = Task.await(next_task, @message_detection_timeout_ms)

    assert %{1 => 2, 2 => 1} = generation_request_counts(upstream)
    refute FakeUpstream.websocket_connection_alive?(upstream, 1)

    assert {:error, :not_found} =
             FakeUpstream.close_websocket_connection(upstream, 1,
               notify: self(),
               close_ref: make_ref()
             )

    assert :ok = FakeUpstream.verify!(upstream)
  end

  for terminal_shape <- [:top_level, :nested] do
    @tag :findings116
    @tag :strict_fake_upstream
    test "connection-limit terminal from #{terminal_shape} retires peer-open connection before next send" do
      terminal_ref = make_ref()

      upstream =
        start_upstream(
          # provenance: synthetic_adversarial (response.failed envelope variants; #116 saw a type error terminal)
          FakeUpstream.strict_sequence([
            strict_websocket_response(
              "resp_ws_limit_warmup_#{unquote(terminal_shape)}",
              1
            ),
            FakeUpstream.expect_request(
              method: "WEBSOCKET",
              path: "/backend-api/codex/responses",
              websocket_connection_ordinal: 1,
              json: [valid: true, equals: %{"type" => "response.create"}],
              respond:
                FakeUpstream.websocket_connection_limit_terminal_barrier(
                  shape: unquote(terminal_shape),
                  notify: self(),
                  release_ref: terminal_ref
                )
            ),
            strict_websocket_response("resp_ws_limit_next_#{unquote(terminal_shape)}", 2),
            strict_websocket_response(
              "resp_ws_limit_after_late_close_#{unquote(terminal_shape)}",
              2
            )
          ])
        )

      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)
      request = generation_request(FakeUpstream.url(upstream), @held_timeouts)

      assert {:ok, %{terminal: "response.completed"}} =
               UpstreamWebsocketSession.request(session, request)

      generation_one = lifecycle_state(session)
      old_socket = session_socket(session)
      terminal_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

      assert_receive {:fake_upstream_websocket_barrier, :before_terminal, websocket_pid, ^terminal_ref},
                     @message_detection_timeout_ms

      assert FakeUpstream.websocket_connection_alive?(upstream, 1)
      peer_monitor = Process.monitor(websocket_pid)

      previous_logger_level = Logger.level()
      Logger.configure(level: :info)
      on_exit(fn -> Logger.configure(level: previous_logger_level) end)

      {failure_result, retirement_log} =
        with_log([level: :info], fn ->
          send(websocket_pid, {:fake_upstream_release_websocket, terminal_ref})
          Task.await(terminal_task, @message_detection_timeout_ms)
        end)

      assert {:error,
              %{
                reason: {:retryable_first_event, %{code: "websocket_connection_limit_reached"}}
              } = failure} = failure_result

      assert retirement_log =~ "websocket connection retirement decision"
      assert retirement_log =~ "reason_code=websocket_connection_limit_reached"
      assert retirement_log =~ "lifecycle_id=#{generation_one.lifecycle_id}"
      assert retirement_log =~ "old_generation=#{generation_one.generation}"

      assert_connection_metadata(failure, generation_one, true, false)
      assert_disconnected_lifecycle(session, generation_one)

      assert_receive {:DOWN, ^peer_monitor, :process, ^websocket_pid, _reason},
                     @message_detection_timeout_ms

      refute FakeUpstream.websocket_connection_alive?(upstream, 1)

      assert {:ok, %{terminal: "response.completed"} = next_result} =
               UpstreamWebsocketSession.request(session, request)

      generation_two = %{generation_one | generation: generation_one.generation + 1}
      assert_connection_metadata(next_result, generation_two, false, false)
      assert lifecycle_state(session) == generation_two
      assert %{1 => 2, 2 => 1} = generation_request_counts(upstream)

      send(session, {:tcp_closed, old_socket})
      _late_close_processed = :sys.get_state(session)

      assert {:ok, %{terminal: "response.completed"} = reused_result} =
               UpstreamWebsocketSession.request(session, request)

      assert_connection_metadata(reused_result, generation_two, true, false)
      assert lifecycle_state(session) == generation_two
      assert %{1 => 2, 2 => 2} = generation_request_counts(upstream)
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  @tag :findings116
  test "connection-limit after rate-limit control retires connection and clears connection state" do
    rate_limits =
      CodexPooler.JSON.encode!(%{
        "type" => "codex.rate_limits",
        "rate_limits" => %{"primary" => %{"used_percent" => 42}}
      })

    limit = connection_limit_terminal(:top_level)

    upstream =
      start_upstream(
        # provenance: synthetic_adversarial (response.failed envelope variants; #116 saw a type error terminal)
        FakeUpstream.strict_sequence([
          strict_websocket_response("resp_ws_limit_after_control_warmup", 1),
          strict_websocket_turn(FakeUpstream.websocket_text_frames([rate_limits, limit]),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}]
          ),
          strict_websocket_response("resp_ws_limit_after_control_next", 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = ordinary_request(generation_request(FakeUpstream.url(upstream)))

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: receipt}} =
             UpstreamWebsocketSession.request(session, request)

    generation_one = lifecycle_state(session)
    binding = direct_admission_binding(generation_one, receipt)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               System.system_time(:millisecond) + 30_000,
               receipt
             )

    assert :pending_compact = UpstreamWebsocketSession.compaction_admission_phase(session)
    peer_pid = websocket_connection_pid(upstream, 1)
    peer_monitor = Process.monitor(peer_pid)

    assert {:error,
            %{
              reason: {:retryable_first_event, %{code: "websocket_connection_limit_reached"}}
            } = failure} = UpstreamWebsocketSession.request(session, request)

    assert_connection_metadata(failure, generation_one, true, false)

    assert status_state(:sys.get_status(session)) == %{
             lifecycle_id: generation_one.lifecycle_id,
             generation: generation_one.generation,
             connected?: false,
             reconnect_pending?: false,
             request_active?: false,
             keepalive_pending?: false,
             pong_pending?: false,
             admission_phase: :cleared
           }

    assert_receive {:DOWN, ^peer_monitor, :process, ^peer_pid, _reason}, @detection_timeout_ms

    assert {:ok, %{terminal: "response.completed"} = next_result} =
             UpstreamWebsocketSession.request(session, request)

    generation_two = %{generation_one | generation: generation_one.generation + 1}
    assert_connection_metadata(next_result, generation_two, false, false)
    assert %{1 => 2, 2 => 1} = generation_request_counts(upstream)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :findings116
  test "connection-limit after response.created retires connection without replaying visible work" do
    created =
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => "resp_ws_limit_visible"}
      })

    limit = connection_limit_terminal(:nested)

    upstream =
      start_upstream(
        # provenance: synthetic_adversarial (response.failed envelope variants; #116 saw a type error terminal)
        FakeUpstream.strict_sequence([
          strict_websocket_response("resp_ws_limit_visible_warmup", 1),
          strict_websocket_turn(FakeUpstream.websocket_text_frames([created, limit]),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}]
          ),
          strict_websocket_response("resp_ws_limit_visible_next", 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = generation_request(FakeUpstream.url(upstream))
    parent = self()

    visible_request = %{
      request
      | writer: fn frame -> send(parent, {:visible_limit_frame, frame}) end
    }

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    generation_one = lifecycle_state(session)
    peer_pid = websocket_connection_pid(upstream, 1)
    peer_monitor = Process.monitor(peer_pid)

    assert {:ok,
            %{
              terminal: "error",
              upstream_error_code: "websocket_connection_limit_reached"
            } = terminal_result} = UpstreamWebsocketSession.request(session, visible_request)

    assert_receive {:visible_limit_frame, ^created}, @detection_timeout_ms
    assert_receive {:visible_limit_frame, ^limit}, @detection_timeout_ms
    assert_connection_metadata(terminal_result, generation_one, true, false)
    assert_disconnected_lifecycle(session, generation_one)
    assert_receive {:DOWN, ^peer_monitor, :process, ^peer_pid, _reason}, @detection_timeout_ms

    assert %{1 => 2} = generation_request_counts(upstream)

    assert {:ok, %{terminal: "response.completed"} = next_result} =
             UpstreamWebsocketSession.request(session, request)

    generation_two = %{generation_one | generation: generation_one.generation + 1}
    assert_connection_metadata(next_result, generation_two, false, false)
    assert %{1 => 2, 2 => 1} = generation_request_counts(upstream)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "a preterminal peer close does not replay the accepted request" do
    upstream =
      start_upstream(
        # Strict finite scenario: the accepted request must not be replayed after
        # the reused connection closes without a terminal.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_characterized_initial",
            websocket_connection_ordinal: 1
          ),
          strict_websocket_turn(FakeUpstream.websocket_sse_then_close([]),
            websocket_connection_ordinal: 1
          )
        ])
      )

    request = websocket_request(FakeUpstream.url(upstream))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:ok, first_result} = UpstreamWebsocketSession.request(session, request)
    generation_one = %{initial_lifecycle | generation: 1}
    assert_connection_metadata(first_result, generation_one, false, false)

    assert {:error, second_result} = UpstreamWebsocketSession.request(session, request)
    assert second_result.reason == :upstream_websocket_closed_before_terminal
    assert second_result.transport_failure["upstream_committed"] == true
    assert_connection_metadata(second_result, generation_one, true, false)
    assert lifecycle_state(session).generation == generation_one.generation
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert length(FakeUpstream.requests(upstream)) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "controlled terminal-plus-close releases the terminal before the peer close" do
    release_ref = make_ref()

    terminal = %{
      "type" => "response.completed",
      "response" => %{"id" => "resp_ws_controlled_terminal", "status" => "completed"}
    }

    upstream =
      start_upstream(
        FakeUpstream.websocket_terminal_then_close_barrier(terminal,
          notify: self(),
          release_ref: release_ref
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    parent = self()
    request = websocket_request(FakeUpstream.url(upstream), @held_timeouts)

    request = %{
      request
      | writer: fn frame -> send(parent, {:controlled_terminal_frame, frame}) end
    }

    request_task =
      Task.async(fn ->
        UpstreamWebsocketSession.request(session, request)
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_terminal, barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    send(barrier_pid, {:fake_upstream_release_websocket, release_ref})

    assert_receive {:controlled_terminal_frame, frame}, @message_detection_timeout_ms
    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(frame)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             Task.await(request_task, @message_detection_timeout_ms)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, close_barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    send(close_barrier_pid, {:fake_upstream_release_websocket, release_ref})

    assert Process.alive?(session)
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert FakeUpstream.http_request_count(upstream) == 0
  end

  test "controlled close-without-terminal returns a bounded failure without stopping the session" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.websocket_close_without_terminal_barrier(
          notify: self(),
          release_ref: release_ref
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request_task =
      Task.async(fn ->
        UpstreamWebsocketSession.request(session, websocket_request(FakeUpstream.url(upstream), @held_timeouts))
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    send(barrier_pid, {:fake_upstream_release_websocket, release_ref})

    assert {:error,
            %{
              body: "",
              reason: :upstream_websocket_closed_before_terminal,
              transport_failure: %{
                "phase" => "upstream_close",
                "termination_source" => "peer_close_frame",
                "transport_signal" => "tcp_data",
                "connection_use" => "fresh",
                "connection_request_bucket" => "first",
                "connection_age_bucket" => "under_1m",
                "connection_idle_bucket" => "first_request",
                "websocket_buffer_bucket" => "empty",
                "websocket_fragment_open" => false,
                "last_upstream_event_type" => "none",
                "last_upstream_event_class" => "none",
                "terminal_candidate_seen" => false
              }
            }} = Task.await(request_task, @message_detection_timeout_ms)

    assert Process.alive?(session)
    assert lifecycle_state(session).generation == 1
    assert FakeUpstream.http_request_count(upstream) == 0
  end

  test "close after partial reasoning returns a complete metadata-only client retry observation" do
    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close([
          %{
            "type" => "response.reasoning_summary_text.delta",
            "delta" => "private reasoning fragment"
          }
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    handler_id = "t7-frame-query-count-#{System.unique_integer([:positive, :monotonic])}"
    parent = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, %{parent: parent, session: session} ->
          if self() == session do
            if String.contains?(metadata.query, ~s("allow_provider_credits")), do: send(parent, :t7_admission_sql_query), else: send(parent, :t7_frame_sql_query)
          end
        end,
        %{parent: parent, session: session}
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_client_retry_observation: ClientRetry.new_observation()
    }

    assert {:error,
            %{
              reason: :upstream_websocket_closed_before_terminal,
              native_client_retry_observation: observation
            }} = UpstreamWebsocketSession.request(session, request)

    assert {:ok, metadata} =
             ClientRetry.final_observation_metadata(observation)

    assert metadata["authority_complete"] == true
    assert metadata["partial_reasoning_seen"] == true
    assert metadata["output_item_done_count"] == 0
    assert metadata["terminal_seen"] == false
    assert metadata["terminal_candidate_seen"] == false
    refute inspect(metadata) =~ "private reasoning fragment"
    assert_received :t7_admission_sql_query
    refute_received :t7_frame_sql_query
  end

  test "close after an unknown response event returns the bounded reason authority was lost" do
    raw_event_type = "response.private_event_sentinel_deadbeef"

    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close([
          {raw_event_type, %{"type" => raw_event_type, "delta" => "private frame sentinel"}}
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_client_retry_observation: ClientRetry.new_observation()
    }

    assert {:error,
            %{
              reason: :upstream_websocket_closed_before_terminal,
              native_client_retry_observation: observation
            }} = UpstreamWebsocketSession.request(session, request)

    assert :ineligible = ClientRetry.final_observation_metadata(observation)

    assert {:ok, diagnostics} = ClientRetry.authority_loss_metadata(observation)
    assert diagnostics == %{"version" => 1, "authority_lost_reason" => "unknown_response_event"}
    refute inspect(diagnostics) =~ raw_event_type
    refute inspect(diagnostics) =~ "private frame sentinel"
  end

  test "peer close after an arbitrary nonterminal event records only bounded protocol buckets" do
    raw_event_type = "response.private_event_sentinel_deadbeef"
    raw_payload = "private-frame-sentinel-cafefeed"
    raw_close_reason = "private-close-sentinel-feedface"

    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close(
          [
            %{
              "type" => raw_event_type,
              "delta" => raw_payload
            }
          ],
          code: 1000,
          reason: raw_close_reason
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    {result, captured_log} =
      with_log(fn ->
        UpstreamWebsocketSession.request(
          session,
          websocket_request(FakeUpstream.url(upstream))
        )
      end)

    assert {:error, failure} = result

    assert Map.take(failure.transport_failure, [
             "last_upstream_event_type",
             "last_upstream_event_class",
             "terminal_candidate_seen"
           ]) == %{
             "last_upstream_event_type" => "response.unknown",
             "last_upstream_event_class" => "response_unknown_event",
             "terminal_candidate_seen" => false
           }

    refute Map.has_key?(failure.transport_failure, "terminal_candidate_type")
    refute Map.has_key?(failure.transport_failure, "terminal_candidate_class")
    refute Map.has_key?(failure.transport_failure, "terminal_candidate_rejection")

    for sentinel <- [raw_event_type, raw_payload, raw_close_reason] do
      refute inspect(failure.transport_failure) =~ sentinel
      refute captured_log =~ sentinel
    end
  end

  test "peer close after a rejected terminal candidate records the bounded rejection reason" do
    raw_status = "private-status-sentinel-deadbeef"
    raw_response_id = "private-response-sentinel-cafefeed"
    raw_close_reason = "private-close-sentinel-feedface"

    upstream =
      start_upstream(
        FakeUpstream.websocket_sse_then_close(
          [
            %{
              "type" => "response.done",
              "response" => %{
                "id" => raw_response_id,
                "status" => raw_status
              }
            }
          ],
          code: 1000,
          reason: raw_close_reason
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    {result, captured_log} =
      with_log(fn ->
        UpstreamWebsocketSession.request(
          session,
          websocket_request(FakeUpstream.url(upstream))
        )
      end)

    assert {:error, failure} = result

    assert Map.take(failure.transport_failure, [
             "last_upstream_event_type",
             "last_upstream_event_class",
             "terminal_candidate_seen",
             "terminal_candidate_type",
             "terminal_candidate_class",
             "terminal_candidate_rejection"
           ]) == %{
             "last_upstream_event_type" => "response.done",
             "last_upstream_event_class" => "terminal_success_candidate",
             "terminal_candidate_seen" => true,
             "terminal_candidate_type" => "response.done",
             "terminal_candidate_class" => "success",
             "terminal_candidate_rejection" => "invalid_response_status"
           }

    for sentinel <- [raw_status, raw_response_id, raw_close_reason] do
      refute inspect(failure.transport_failure) =~ sentinel
      refute captured_log =~ sentinel
    end
  end

  test "terminal handed back beside a coalesced transport error completes the turn" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.websocket_close_without_terminal_barrier(
          notify: self(),
          release_ref: release_ref
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    parent = self()
    request = websocket_request(FakeUpstream.url(upstream), @held_timeouts)
    request = %{request | writer: fn frame -> send(parent, {:coalesced_frame, frame}) end}

    request_task =
      Task.async(fn ->
        UpstreamWebsocketSession.request(session, request)
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    socket = session_socket(session)
    :ok = :gen_tcp.close(socket)

    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_ws_coalesced_terminal", "status" => "completed"}
      })

    send(session, {:tcp, socket, server_text_frame(terminal)})

    assert {:ok, %{terminal: "response.completed", status: 200, body: body}} =
             Task.await(request_task, @message_detection_timeout_ms)

    assert body =~ "resp_ws_coalesced_terminal"
    assert_receive {:coalesced_frame, frame}, @message_detection_timeout_ms
    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(frame)
    assert Process.alive?(session)

    send(barrier_pid, {:fake_upstream_release_websocket, release_ref})
  end

  test "frames handed back beside a coalesced transport error keep a truthful failure" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.websocket_close_without_terminal_barrier(
          notify: self(),
          release_ref: release_ref
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    parent = self()
    request = websocket_request(FakeUpstream.url(upstream), @held_timeouts)
    request = %{request | writer: fn frame -> send(parent, {:coalesced_delta_frame, frame}) end}

    request_task =
      Task.async(fn ->
        UpstreamWebsocketSession.request(session, request)
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    socket = session_socket(session)
    :ok = :gen_tcp.close(socket)

    delta =
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_text.delta",
        "delta" => "coalesced partial output"
      })

    send(session, {:tcp, socket, server_text_frame(delta)})

    assert {:error,
            %{
              body: body,
              reason: %Mint.TransportError{},
              transport_failure: %{"phase" => "receive", "terminal_seen" => false} = failure
            }} = Task.await(request_task, @message_detection_timeout_ms)

    assert body =~ "coalesced partial output"
    assert failure["termination_source"] == "mint_transport_error"
    assert failure["transport_signal"] == "tcp_data"
    assert failure["websocket_buffer_bucket"] == "empty"
    assert failure["websocket_fragment_open"] == false
    assert failure["text_frame_count"] == 1
    assert_receive {:coalesced_delta_frame, delta_frame}, @message_detection_timeout_ms
    assert delta_frame =~ "coalesced partial output"

    send(barrier_pid, {:fake_upstream_release_websocket, release_ref})
  end

  test "transport close during a fragmented websocket message records bounded decoder state" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        FakeUpstream.websocket_close_without_terminal_barrier(
          notify: self(),
          release_ref: release_ref
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request_task =
      Task.async(fn ->
        UpstreamWebsocketSession.request(session, websocket_request(FakeUpstream.url(upstream), @held_timeouts))
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref},
                   @message_detection_timeout_ms

    socket = session_socket(session)
    send(session, {:tcp, socket, <<0x01, 3, "abc", 0x80, 10, "def">>})
    send(session, {:tcp_closed, socket})

    assert {:error,
            %{
              reason: %Mint.TransportError{reason: :closed},
              transport_failure: %{
                "termination_source" => "mint_transport_error",
                "transport_signal" => "tcp_closed",
                "websocket_buffer_bucket" => "bytes_1_125",
                "websocket_fragment_open" => true
              }
            }} = Task.await(request_task, @message_detection_timeout_ms)

    send(barrier_pid, {:fake_upstream_release_websocket, release_ref})
  end

  test "reused failure records finite connection age ordinal and idle buckets" do
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_before_reused_close",
            websocket_connection_ordinal: 1
          ),
          strict_websocket_turn(
            FakeUpstream.websocket_sse_then_close([
              %{"type" => "response.created", "response" => %{"id" => "resp_ws_reused_close"}}
            ]),
            websocket_connection_ordinal: 1
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = websocket_request(FakeUpstream.url(upstream))

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, request)

    assert {:error, %{transport_failure: failure}} =
             UpstreamWebsocketSession.request(session, request)

    assert Map.take(failure, [
             "termination_source",
             "transport_signal",
             "connection_use",
             "connection_request_bucket",
             "connection_age_bucket",
             "connection_idle_bucket"
           ]) == %{
             "termination_source" => "peer_close_frame",
             "transport_signal" => "tcp_data",
             "connection_use" => "reused",
             "connection_request_bucket" => "requests_2_5",
             "connection_age_bucket" => "under_1m",
             "connection_idle_bucket" => "under_5s"
           }

    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "invalidation closes only the current connection and reconnects on the next explicit request" do
    upstream =
      start_upstream(
        # Strict finite scenario: the request after invalidation must open a
        # replacement connection, and the following request must reuse it.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_before_invalidation",
            websocket_connection_ordinal: 1
          ),
          strict_websocket_success("resp_ws_after_invalidation",
            websocket_connection_ordinal: 2
          ),
          strict_websocket_success("resp_ws_reused_after_invalidation",
            websocket_connection_ordinal: 2
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    monitor = Process.monitor(session)
    request = websocket_request(FakeUpstream.url(upstream))
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, first_result} = UpstreamWebsocketSession.request(session, request)
    generation_one = %{initial_lifecycle | generation: 1}
    assert_connection_metadata(first_result, generation_one, false, false)

    assert :ok = UpstreamWebsocketSession.invalidate_connection(session)
    assert Process.alive?(session)
    refute_received {:DOWN, ^monitor, :process, ^session, _reason}
    assert lifecycle_state(session) == generation_one

    assert {:ok, second_result} = UpstreamWebsocketSession.request(session, request)
    generation_two = %{initial_lifecycle | generation: 2}
    assert_connection_metadata(second_result, generation_two, false, true)
    assert lifecycle_state(session) == generation_two

    assert {:ok, third_result} = UpstreamWebsocketSession.request(session, request)
    assert_connection_metadata(third_result, generation_two, true, false)
    assert lifecycle_state(session) == generation_two

    assert [first_request, second_request, third_request] = FakeUpstream.requests(upstream)
    assert first_request.websocket_connection_id != second_request.websocket_connection_id
    assert second_request.websocket_connection_id == third_request.websocket_connection_id
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "invalidation without a current connection returns a bounded error and preserves lifecycle" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    initial_lifecycle = lifecycle_state(session)

    assert {:error, :upstream_websocket_not_connected} =
             UpstreamWebsocketSession.invalidate_connection(session)

    assert Process.alive?(session)
    assert lifecycle_state(session) == initial_lifecycle
  end

  test "two-sender owner harness releases every race input independently" do
    parent = self()
    controls = WebsocketOwnerNodeHarness.two_sender_controls()

    upstream =
      WebsocketOwnerNodeHarness.two_sender_upstream_boundary(self(), controls,
        nonterminal_frames: ["nonterminal"],
        terminal_frames: ["terminal"],
        task_result: {:ok, :task_result}
      )

    assert {:ok, upstream_pid} = upstream.start.()
    writer = fn frame -> send(parent, {:controlled_owner_frame, frame}) end
    send_task = Task.async(fn -> upstream.send.(upstream_pid, "request", writer) end)

    assert_receive {:websocket_owner_harness_controlled_barrier, :task_result, task_barrier, task_ref},
                   @message_detection_timeout_ms

    assert task_ref == controls.task_result

    assert_receive {:websocket_owner_harness_controlled_barrier, :nonterminal_frames, nonterminal_barrier, nonterminal_ref},
                   @message_detection_timeout_ms

    assert nonterminal_ref == controls.nonterminal_frames

    :ok =
      WebsocketOwnerNodeHarness.release_controlled(
        nonterminal_barrier,
        controls,
        :nonterminal_frames
      )

    assert_receive {:controlled_owner_frame, "nonterminal"}, @message_detection_timeout_ms

    assert_receive {:websocket_owner_harness_controlled_barrier, :terminal_frames, terminal_barrier, terminal_ref},
                   @message_detection_timeout_ms

    assert terminal_ref == controls.terminal_frames

    :ok =
      WebsocketOwnerNodeHarness.release_controlled(terminal_barrier, controls, :terminal_frames)

    assert_receive {:controlled_owner_frame, "terminal"}, @message_detection_timeout_ms

    :ok = WebsocketOwnerNodeHarness.release_controlled(task_barrier, controls, :task_result)
    assert Task.await(send_task, @detection_timeout_ms) == {:ok, :task_result}

    for {stage, expected} <- [
          downstream_send_result: :downstream_sent,
          invalidation_result: :invalidated
        ] do
      result_task =
        Task.async(fn ->
          WebsocketOwnerNodeHarness.controlled_result(parent, controls, stage, expected)
        end)

      assert_receive {:websocket_owner_harness_controlled_barrier, ^stage, barrier_pid, release_ref},
                     @message_detection_timeout_ms

      assert release_ref == Map.fetch!(controls, stage)
      :ok = WebsocketOwnerNodeHarness.release_controlled(barrier_pid, controls, stage)
      assert Task.await(result_task, @detection_timeout_ms) == expected
    end

    timer_target = self()

    timer_task =
      Task.async(fn ->
        WebsocketOwnerNodeHarness.controlled_timer_message(
          parent,
          timer_target,
          controls,
          {:controlled_timer, controls.timer_message}
        )
      end)

    assert_receive {:websocket_owner_harness_controlled_barrier, :timer_message, timer_barrier, timer_ref},
                   @message_detection_timeout_ms

    assert timer_ref == controls.timer_message
    :ok = WebsocketOwnerNodeHarness.release_controlled(timer_barrier, controls, :timer_message)
    assert_receive {:controlled_timer, ^timer_ref}, @message_detection_timeout_ms
    assert Task.await(timer_task, @detection_timeout_ms) == :ok

    upstream.close.(upstream_pid)
  end

  test "does not transparently replay an accepted request after a reused connection closes" do
    upstream =
      start_upstream(
        # Strict finite scenario: all three sends ride the first physical
        # connection and the interrupted request must not be replayed.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_generation_1",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}, required: ["input.0"]]
          ),
          strict_websocket_success("resp_ws_generation_1_reused",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}, required: ["input.0"]]
          ),
          strict_websocket_turn(FakeUpstream.websocket_sse_then_close([]),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create"}, required: ["input.0"]]
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    handoff = AgentV2ContractFixture.handoff!(:followup_task)

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | payload: CodexPooler.JSON.encode!(%{"type" => "response.create", "input" => [handoff]})
    }

    initial_lifecycle = lifecycle_state(session)

    assert {:ok, initial_result} = UpstreamWebsocketSession.request(session, request)

    generation_one = %{initial_lifecycle | generation: 1}
    assert lifecycle_state(session) == generation_one
    assert_connection_metadata(initial_result, generation_one, false, false)

    assert {:ok, reused_result} = UpstreamWebsocketSession.request(session, request)

    assert lifecycle_state(session) == generation_one
    assert_connection_metadata(reused_result, generation_one, true, false)

    assert {:error, interrupted_result} = UpstreamWebsocketSession.request(session, request)
    assert interrupted_result.reason == :upstream_websocket_closed_before_terminal
    assert interrupted_result.transport_failure["upstream_committed"] == true
    assert lifecycle_state(session).generation == 1

    assert [first_request, second_request, interrupted_request] =
             FakeUpstream.requests(upstream)

    assert first_request.websocket_connection_id == second_request.websocket_connection_id
    assert interrupted_request.websocket_connection_id == first_request.websocket_connection_id

    assert Enum.map([first_request, second_request, interrupted_request], fn
             captured -> captured.json["input"]
           end) == List.duplicate([handoff], 3)

    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "request_once uses an invocation-scoped lifecycle and reaches generation one" do
    upstream =
      start_upstream(
        # Strict finite scenario: each request_once invocation opens its own
        # physical connection.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_once_first", websocket_connection_ordinal: 1),
          strict_websocket_success("resp_ws_once_second", websocket_connection_ordinal: 2)
        ])
      )

    request = websocket_request(FakeUpstream.url(upstream))

    assert {{:ok, first_result}, first_trace} = request_once_lifecycle_trace(request)

    assert {{:ok, second_result}, second_trace} = request_once_lifecycle_trace(request)

    assert [%{generation: 0} = first_initial, %{generation: 1} = first_connected] =
             first_trace

    assert first_connected.lifecycle_id == first_initial.lifecycle_id
    assert_connection_metadata(first_result, first_connected, false, false)

    assert [%{generation: 0} = second_initial, %{generation: 1} = second_connected] =
             second_trace

    assert second_connected.lifecycle_id == second_initial.lifecycle_id
    assert_connection_metadata(second_result, second_connected, false, false)
    assert second_initial.lifecycle_id != first_initial.lifecycle_id
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "does not advance generation when TCP connection fails" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, %{body: "", reason: %Mint.TransportError{reason: :econnrefused}}} =
             UpstreamWebsocketSession.request(session, websocket_request(closed_tcp_url()))

    assert_disconnected_lifecycle(session, initial_lifecycle)
  end

  test "does not advance generation when FakeUpstream rejects the websocket upgrade" do
    upstream =
      start_upstream(
        FakeUpstream.websocket_upgrade_error(
          %{"error" => %{"code" => "upgrade_rejected"}},
          status: 403
        )
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, failure} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    assert %{body: "", reason: {:websocket_upgrade_failed, 403, _headers}} = failure
    refute Map.has_key?(failure, :upstream_websocket_connection)

    assert_disconnected_lifecycle(session, initial_lifecycle)
    assert FakeUpstream.websocket_connection_count(upstream) == 0
  end

  test "does not advance generation for a malformed HTTP upgrade response" do
    peer = start_raw_websocket_peer(upgrade_mode: :malformed_response)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, %{body: "", reason: %Mint.HTTPError{reason: :invalid_status_line}}} =
             UpstreamWebsocketSession.request(session, websocket_request(peer.url))

    assert_disconnected_lifecycle(session, initial_lifecycle)

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  @tag :fragmented_upgrade_boundary
  test "Mint rejects upgrade headers without a status line before response completion" do
    peer = start_raw_websocket_peer(upgrade_mode: :missing_status)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, %{body: "", reason: %Mint.HTTPError{reason: :invalid_status_line}}} =
             UpstreamWebsocketSession.request(session, websocket_request(peer.url))

    assert_disconnected_lifecycle(session, initial_lifecycle)

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  @tag :fragmented_upgrade_boundary
  test "Mint emits a split upgrade status before the terminal headers and done batch" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_status)
    uri = URI.parse(peer.url)

    {:ok, conn} =
      Mint.HTTP.connect(:http, uri.host, uri.port, protocols: [:http1], mode: :passive)

    on_exit(fn -> Mint.HTTP.close(conn) end)
    {:ok, conn, ref} = Mint.WebSocket.upgrade(:ws, conn, uri.path, [])

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :status, peer_pid},
                   @detection_timeout_ms

    assert {:ok, conn, [{:status, ^ref, 101}]} =
             Mint.WebSocket.recv(conn, 0, @detection_timeout_ms)

    send(peer_pid, :release_raw_upstream_websocket_upgrade)

    deadline = System.monotonic_time(:millisecond) + @detection_timeout_ms
    {conn, responses} = receive_mint_upgrade_until_done(conn, ref, deadline, [])
    assert [{:headers, ^ref, headers}, {:done, ^ref}] = responses
    assert {"upgrade", "websocket"} in headers

    {:ok, _conn} = Mint.HTTP.close(conn)
    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  test "an intact raw HTTP websocket upgrade establishes generation one" do
    peer = start_raw_websocket_peer(upgrade_mode: :valid)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:ok, result} =
             UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

    assert_connection_metadata(result, %{initial_lifecycle | generation: 1}, false, false)
    assert_receive {:upstream_websocket_frame, _frame}, @detection_timeout_ms

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  @tag :fragmented_upgrade_boundary
  test "retains a status 101 emitted in a Mint batch before the terminal headers batch" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_status)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)
    owner = self()

    # The test releases the held upgrade itself, so the connect deadline is not
    # the claim: held timeouts keep a stalled test from timing the upgrade out.
    request = %{raw_websocket_request(peer.url, owner) | timeouts: @held_timeouts}
    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :status, peer_pid},
                   @message_detection_timeout_ms

    assert_stack_eventually_in(session, ConnectionUpgrade, :await_upgrade, 5)
    send(peer_pid, :release_raw_upstream_websocket_upgrade)

    assert {:ok, result} = Task.await(request_task, @message_detection_timeout_ms)
    assert_connection_metadata(result, %{initial_lifecycle | generation: 1}, false, false)
    assert_receive {:upstream_websocket_frame, _frame}, @detection_timeout_ms

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  test "retains status across a partial header line before final upgrade headers" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_partial_headers)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    owner = self()

    request = %{raw_websocket_request(peer.url, owner) | timeouts: @held_timeouts}
    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :partial_headers, peer_pid},
                   @message_detection_timeout_ms

    send(peer_pid, :release_raw_upstream_websocket_upgrade)
    assert {:ok, _result} = Task.await(task, @message_detection_timeout_ms)
    assert_receive {:upstream_websocket_frame, _frame}, @detection_timeout_ms
  end

  @tag :fragmented_upgrade_boundary
  test "uses the completed final block when informational and final responses share one Mint batch" do
    peer =
      start_raw_websocket_peer(
        upgrade_mode: :informational_then_valid,
        upgrade_headers: [{"x-final-upgrade", "present"}]
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, _result} =
             UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

    state = :sys.get_state(session)
    assert {"x-final-upgrade", "present"} in state.headers
    refute Enum.any?(state.headers, fn {name, _value} -> name == "x-informational-sentinel" end)
  end

  test "retains a fragmented non-101 status for the terminal upgrade failure" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_forbidden)
    owner = self()

    request = %{raw_websocket_request(peer.url, owner) | timeouts: @held_timeouts}
    result_task = Task.async(fn -> UpstreamWebsocketSession.request_once(request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :forbidden_status, peer_pid},
                   @message_detection_timeout_ms

    send(peer_pid, :release_raw_upstream_websocket_upgrade)

    assert {:error, %{body: "", reason: {:websocket_upgrade_failed, 403, headers}}} =
             Task.await(result_task, @message_detection_timeout_ms)

    assert {"content-length", "0"} in headers
    refute_received {:raw_upstream_websocket_upgrade_payload, 1, _bytes}
  end

  test "caller death after the first upgrade fragment closes without sending payload" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_status)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    owner = self()

    # Held timeouts: only the caller's death, never the connect deadline, can
    # close the connection here.
    request = %{raw_websocket_request(peer.url, owner) | timeouts: @held_timeouts}
    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :status, peer_pid},
                   @message_detection_timeout_ms

    assert Task.shutdown(task, :brutal_kill) == nil
    send(peer_pid, :release_raw_upstream_websocket_upgrade)

    assert :closed =
             wait_for_raw_websocket_connection_closed(1, @message_detection_timeout_ms)

    refute_received {:raw_upstream_websocket_upgrade_payload, 1, _bytes}
  end

  # The upgrade deadline runs on a clock the test answers (the test-only
  # `:upgrade_clock` timeout), so the session reads an expired deadline exactly
  # when the terminal upgrade bytes already wait in its mailbox, however late
  # the test runs. The 80 ms real deadline it replaces started before the test
  # could suspend the session, so a late test lost the race (findings#206 row
  # 206-320).
  test "queued terminal upgrade data wins at an expired monotonic deadline" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_status)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    owner = self()
    clock = answered_upgrade_clock(owner)
    request = %{raw_websocket_request(peer.url, owner) | timeouts: Map.put(@held_timeouts, :upgrade_clock, clock)}
    deadline_ms = @held_timeouts.connect_timeout_ms

    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    # Deadline set, then the first receive's remaining time: nothing expired.
    assert answer_upgrade_clock(0) == session
    assert answer_upgrade_clock(0) == session

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :status, peer_pid},
                   @message_detection_timeout_ms

    # The session folded the status line and asks for the remaining time of its
    # next receive; it waits in the clock read until the test answers.
    assert_receive {:upgrade_clock_read, ^session, read_ref}, @message_detection_timeout_ms

    send(peer_pid, :release_raw_upstream_websocket_upgrade)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :terminal_queued},
                   @message_detection_timeout_ms

    assert await_socket_data_delivered(session, System.monotonic_time(:millisecond) + @message_detection_timeout_ms)

    send(session, {read_ref, deadline_ms + 1})

    assert {:ok, _result} = Task.await(task, @message_detection_timeout_ms)
    assert_receive {:upstream_websocket_frame, _frame}, @message_detection_timeout_ms
    refute_received {:upgrade_clock_read, _reader, _ref}
  end

  test "queued nonterminal upgrade data folds once and then respects the expired deadline" do
    peer = start_raw_websocket_peer(upgrade_mode: :split_nonterminal_headers)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      raw_websocket_request(peer.url, self())
      | timeouts: %{connect_timeout_ms: 80, receive_timeout_ms: 1_000}
    }

    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :status, peer_pid},
                   @detection_timeout_ms

    :erlang.suspend_process(session)

    try do
      send(peer_pid, :release_raw_upstream_websocket_upgrade)

      assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :nonterminal_queued},
                     @detection_timeout_ms

      await_test_timer(120)
    after
      :erlang.resume_process(session)
    end

    assert {:error, %{reason: :upstream_websocket_upgrade_timeout}} =
             Task.await(task, @detection_timeout_ms)

    refute_received {:raw_upstream_websocket_upgrade_payload, 1, _bytes}
  end

  test "nonterminal trickle fragments cannot extend the websocket upgrade deadline" do
    peer = start_raw_websocket_peer(upgrade_mode: :trickle_nonterminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      raw_websocket_request(peer.url, self())
      | timeouts: %{connect_timeout_ms: 120, receive_timeout_ms: 1_000}
    }

    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :trickle_status, peer_pid},
                   @detection_timeout_ms

    :erlang.suspend_process(session)

    try do
      release_raw_websocket_trickle(peer_pid, 10)
      await_test_timer(160)
    after
      :erlang.resume_process(session)
    end

    assert {:error, %{reason: :upstream_websocket_upgrade_timeout}} =
             Task.await(task, @detection_timeout_ms)

    refute_received {:raw_upstream_websocket_upgrade_payload, 1, _bytes}
  end

  test "does not advance generation when Mint rejects websocket creation after status 101" do
    peer = start_raw_websocket_peer(upgrade_mode: :invalid_accept)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, %{body: "", reason: :invalid_nonce}} =
             UpstreamWebsocketSession.request(session, websocket_request(peer.url))

    assert_disconnected_lifecycle(session, initial_lifecycle)

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  test "ambiguous close preserves the last successful generation without reconnect" do
    upstream =
      start_upstream(
        # Strict finite scenario: the ambiguous close must not trigger a
        # transparent reconnect send; only the later explicit request opens the
        # replacement connection.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_before_failed_reconnect",
            websocket_connection_ordinal: 1
          ),
          strict_websocket_turn(FakeUpstream.websocket_sse_then_close([]),
            websocket_connection_ordinal: 1
          ),
          strict_websocket_success("resp_ws_after_explicit_request",
            websocket_connection_ordinal: 2
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = websocket_request(FakeUpstream.url(upstream))
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    established_lifecycle = %{initial_lifecycle | generation: 1}
    assert lifecycle_state(session) == established_lifecycle

    assert {:error, failed_reconnect} = UpstreamWebsocketSession.request(session, request)

    assert %{body: "", reason: :upstream_websocket_closed_before_terminal} = failed_reconnect
    assert_connection_metadata(failed_reconnect, established_lifecycle, true, false)

    assert_disconnected_lifecycle(session, established_lifecycle)
    assert FakeUpstream.websocket_connection_count(upstream) == 1

    assert [initial_request, interrupted_request] = FakeUpstream.requests(upstream)
    assert initial_request.websocket_connection_id == interrupted_request.websocket_connection_id

    assert {:ok, recovered_result} = UpstreamWebsocketSession.request(session, request)

    recovered_lifecycle = %{initial_lifecycle | generation: 2}
    assert lifecycle_state(session) == recovered_lifecycle
    assert_connection_metadata(recovered_result, recovered_lifecycle, false, false)
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  test "failure after a successful initial send carries only safe connection metadata" do
    upstream = start_upstream(FakeUpstream.websocket_sse_then_close([]))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    initial_lifecycle = lifecycle_state(session)

    assert {:error, failure} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    assert %{
             body: "",
             reason: :upstream_websocket_closed_before_terminal,
             websocket_frame_headers: %{}
           } = failure

    established_lifecycle = %{initial_lifecycle | generation: 1}
    assert_connection_metadata(failure, established_lifecycle, false, false)
    refute inspect(failure.upstream_websocket_connection) =~ "pid"
    refute inspect(failure.upstream_websocket_connection) =~ "node"
    refute inspect(failure.upstream_websocket_connection) =~ "socket"
  end

  test "peer close exposes only bounded diagnostics and discards the raw reason immediately" do
    raw_reason = "peer-close-private-sentinel-deadbeefcafefeed"

    upstream =
      start_upstream(FakeUpstream.websocket_sse_then_close([], code: 1000, reason: raw_reason))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    {result, captured_log} =
      with_log(fn ->
        UpstreamWebsocketSession.request(
          session,
          websocket_request(FakeUpstream.url(upstream))
        )
      end)

    assert {:error, failure} = result
    assert failure.reason == :upstream_websocket_closed_before_terminal

    assert Map.take(failure.transport_failure, [
             "peer_close_code",
             "peer_close_reason_present",
             "peer_close_reason_bytes"
           ]) == %{
             "peer_close_code" => 1000,
             "peer_close_reason_present" => true,
             "peer_close_reason_bytes" => byte_size(raw_reason)
           }

    session_state = :sys.get_state(session)
    exception_text = Exception.format(:error, RuntimeError.exception(inspect(failure)), [])

    for surface <- [failure, session_state, exception_text, captured_log] do
      refute inspect(surface) =~ raw_reason
    end

    assert Enum.sort(Map.keys(failure.upstream_websocket_connection)) ==
             [:generation, :lifecycle_id, :reconnected, :reused]
  end

  test "reused request returns unavailable error when session process is gone" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    :ok = UpstreamWebsocketSession.close(session)

    request = %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: "https://example.com/backend-api/codex/responses",
      headers: [],
      payload: "{}",
      timeouts: @timeouts,
      writer: fn _text -> :ok end,
      message_mapper: nil
    }

    assert {:error, %{body: "", headers: [], reason: :upstream_websocket_session_unavailable}} =
             UpstreamWebsocketSession.request(session, request)
  end

  test "frame writer preserves websocket send failure reason and updated state" do
    ref = make_ref()
    updated_conn = {:updated_conn, make_ref()}

    state = %{
      conn: :original_conn,
      ref: ref,
      websocket: %Mint.WebSocket{},
      retained_field: :kept
    }

    stream_request_body = fn conn, request_ref, data ->
      assert conn == :original_conn
      assert request_ref == ref
      assert is_binary(data)

      {:error, updated_conn, :synthetic_write_failure}
    end

    assert {:error, :synthetic_write_failure, updated_state} =
             WebsocketFrameWriter.send_frame(
               state,
               {:pong, "codex-pooler"},
               stream_request_body
             )

    assert updated_state.conn == updated_conn
    assert %Mint.WebSocket{} = updated_state.websocket
    assert updated_state.retained_field == :kept
  end

  test "keeps queued GenServer calls while collecting upstream websocket frames" do
    parent = self()
    first_release_ref = make_ref()
    second_release_ref = make_ref()

    frames =
      Enum.map(
        [
          %{"type" => "response.created", "response" => %{"id" => "resp_ws_mailbox"}},
          %{"type" => "response.completed", "response" => %{"id" => "resp_ws_mailbox"}}
        ],
        &CodexPooler.JSON.encode!/1
      )

    # Strict finite scenario: the turn is held frame by frame so the processed
    # ack can be queued while frames are still being collected, and the ack is
    # the only other send on the same connection; the fake replies nothing to
    # it, so its consumption is observed through the ack's own barrier.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial (minimal created/completed pair; barriers schedule the queued call)
        FakeUpstream.strict_sequence([
          strict_websocket_turn(
            FakeUpstream.barrier_websocket_frames(frames,
              notify: parent,
              release_ref: first_release_ref
            ),
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"model" => "upstream-test-model"}]
          ),
          strict_websocket_turn(
            FakeUpstream.barrier_websocket_frames([],
              notify: parent,
              release_ref: second_release_ref
            ),
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.processed", "response_id" => "resp_ws_mailbox"}
            ]
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])

    request =
      %Request{
        provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
        url: FakeUpstream.url(upstream) <> "/backend-api/codex/responses",
        headers: [{"authorization", "Bearer synthetic-upstream-token"}],
        payload:
          CodexPooler.JSON.encode!(%{
            "model" => "upstream-test-model",
            "input" => [%{"type" => "message", "role" => "user", "content" => "sample"}],
            "stream" => true
          }),
        timeouts: @held_timeouts,
        writer: fn text -> send(parent, {:upstream_websocket_frame, text}) end,
        message_mapper: nil
      }

    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^first_release_ref}, @message_detection_timeout_ms

    # The fake's barrier notification races the session's own send path: the
    # server can announce the barrier while the client is still streaming the
    # request body, so a single stack snapshot flakes under CI load. Poll until
    # the session parks in await_sent_request instead.
    assert_stack_eventually_in(session, UpstreamWebsocketSession, :await_sent_request, 2)

    send_task =
      Task.async(fn ->
        UpstreamWebsocketSession.send_request_frame(
          session,
          CodexPooler.JSON.encode!(%{
            "type" => "response.processed",
            "response_id" => "resp_ws_mailbox"
          })
        )
      end)

    # response.created is pushed; the queued call stays queued while the turn
    # is still collecting frames. The frame's call has no bound of its own, so
    # a stalled test cannot see it give up (findings#206 row 206-321).
    assert :ok = FakeUpstream.release_frame(upstream, first_release_ref)
    assert_receive {:fake_upstream_frame_barrier, 1, _handler, ^first_release_ref}, @message_detection_timeout_ms
    assert_receive {:upstream_websocket_frame, _created}, @message_detection_timeout_ms
    refute Task.yield(send_task, 0)

    # response.completed is pushed and the turn settles before the queued call
    # is served.
    assert :ok = FakeUpstream.release_frame(upstream, first_release_ref)
    assert {:ok, %{terminal: "response.completed", status: 200}} = Task.await(request_task, @message_detection_timeout_ms)
    assert_receive {:fake_upstream_frame_barrier, 2, _handler, ^first_release_ref}, @message_detection_timeout_ms
    assert {:ok, :sent} = Task.await(send_task, @message_detection_timeout_ms)

    # The fake reads the ack only once the trailing barrier is released.
    refute_received {:fake_upstream_frame_barrier, 0, _handler, ^second_release_ref}
    assert :ok = FakeUpstream.release_frame(upstream, first_release_ref)
    assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^second_release_ref}, @message_detection_timeout_ms
    assert :ok = FakeUpstream.release_frame(upstream, second_release_ref)

    assert [turn_request, ack_request] = FakeUpstream.requests(upstream)
    assert turn_request.websocket_connection_id == ack_request.websocket_connection_id
    assert :ok = FakeUpstream.verify!(upstream)
  end

  # A request frame has no call bound of its own (findings#206 row 206-322), so
  # a session that stops while the frame waits in its mailbox must still end the
  # call at once instead of leaving the caller waiting.
  test "a queued request frame answers unavailable at once when the session stops" do
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    Process.unlink(session)
    session_monitor = Process.monitor(session)
    :ok = :sys.suspend(session)

    send_task =
      Task.async(fn ->
        UpstreamWebsocketSession.send_request_frame(
          session,
          CodexPooler.JSON.encode!(%{"type" => "response.processed", "response_id" => "resp_ws_stopped_session"})
        )
      end)

    assert_stack_eventually_in(send_task.pid, UpstreamWebsocketSession, :send_request_frame, 2, @message_detection_timeout_ms)
    assert_message_queue_eventually_nonempty(session)

    Process.exit(session, :kill)
    assert_receive {:DOWN, ^session_monitor, :process, ^session, :killed}, @message_detection_timeout_ms
    assert {:error, :upstream_websocket_session_unavailable} = Task.await(send_task, @message_detection_timeout_ms)
  end

  test "opens a new upstream websocket connection when bearer changes between turns" do
    upstream =
      start_upstream(
        # Strict finite scenario: the bearer change must open a second physical
        # connection carrying the new authorization header.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_success("resp_ws_old_token",
            websocket_connection_ordinal: 1,
            headers: [required: %{"authorization" => "Bearer old-upstream-token"}]
          ),
          strict_websocket_success("resp_ws_new_token",
            websocket_connection_ordinal: 2,
            headers: [required: %{"authorization" => "Bearer new-upstream-token"}]
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    parent = self()
    url = FakeUpstream.url(upstream) <> "/backend-api/codex/responses"
    initial_lifecycle = lifecycle_state(session)

    request = fn label, bearer, content ->
      %Request{
        provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
        url: url,
        headers: [{"authorization", "Bearer #{bearer}"}],
        payload:
          CodexPooler.JSON.encode!(%{
            "model" => "upstream-test-model",
            "input" => [%{"type" => "message", "role" => "user", "content" => content}],
            "stream" => true
          }),
        timeouts: @timeouts,
        writer: fn text -> send(parent, {:upstream_websocket_frame, label, text}) end,
        message_mapper: nil
      }
    end

    assert {:ok, old_key_result} =
             UpstreamWebsocketSession.request(
               session,
               request.(:old_token_turn, "old-upstream-token", "first turn")
             )

    assert_receive {:upstream_websocket_frame, :old_token_turn, old_frame}, @message_detection_timeout_ms
    assert %{"id" => "resp_ws_old_token"} = CodexPooler.JSON.decode!(old_frame)
    generation_one = %{initial_lifecycle | generation: 1}
    assert lifecycle_state(session) == generation_one
    assert_connection_metadata(old_key_result, generation_one, false, false)

    assert {:ok, new_key_result} =
             UpstreamWebsocketSession.request(
               session,
               request.(:new_token_turn, "new-upstream-token", "second turn")
             )

    assert_receive {:upstream_websocket_frame, :new_token_turn, new_frame}, @message_detection_timeout_ms
    assert %{"id" => "resp_ws_new_token"} = CodexPooler.JSON.decode!(new_frame)
    generation_two = %{initial_lifecycle | generation: 2}
    assert lifecycle_state(session) == generation_two
    assert_connection_metadata(new_key_result, generation_two, false, false)

    assert [first_request, second_request] = FakeUpstream.requests(upstream)
    assert first_request.websocket_connection_id != second_request.websocket_connection_id
    assert Map.new(first_request.headers)["authorization"] == "Bearer old-upstream-token"
    assert Map.new(second_request.headers)["authorization"] == "Bearer new-upstream-token"
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  for {close_arrival, response_mode} <- [
        {"coalesced with the terminal in one read", :terminal_then_coalesced_close},
        {"in a read of its own after the terminal", :terminal_then_delayed_close}
      ] do
    @response_mode response_mode

    test "answers an upstream close that arrives #{close_arrival} and reconnects for the next request" do
      peer =
        start_raw_websocket_peer(
          response_mode: @response_mode,
          upgrade_headers: [{"x-upgrade-witness", "present"}]
        )

      {:ok, session} = UpstreamWebsocketSession.start_link([])

      on_exit(fn -> UpstreamWebsocketSession.close(session) end)

      request = raw_websocket_request(peer.url, self())
      initial_lifecycle = lifecycle_state(session)

      {result, log} =
        with_info_log(fn ->
          result = UpstreamWebsocketSession.request(session, request)
          release_delayed_peer_close!(@response_mode)
          assert :closed = wait_for_raw_websocket_connection_closed(1, @message_detection_timeout_ms)
          assert_disconnected_lifecycle(session, %{initial_lifecycle | generation: 1})
          result
        end)

      assert {:ok, %{terminal: "response.completed", status: 200, headers: headers}} = result
      assert_coalesced_close_log(log, @response_mode, "terminal", initial_lifecycle)

      # The peer closed the same connection that carried the terminal, so the
      # success result still has to name the upgrade response it was read from.
      assert {"x-upgrade-witness", "present"} in headers

      established_lifecycle = %{initial_lifecycle | generation: 1}

      assert_disconnected_lifecycle(session, established_lifecycle)

      set_raw_websocket_peer_response_mode(peer, :terminal)

      assert {:ok, %{terminal: "response.completed", status: 200}} =
               UpstreamWebsocketSession.request(session, request)

      assert lifecycle_state(session) == %{initial_lifecycle | generation: 2}
      connection_count = raw_websocket_peer_connection_count(peer)
      cleanup = stop_raw_websocket_peer(peer)

      assert cleanup.alive_tasks == []
      assert cleanup.client_socket_count == 0
      assert connection_count == 2
    end
  end

  # The adjacent halt of the #251 shape: a retryable pre-visible first frame
  # (here a quota denial) fails the request with `upstream_terminal_event`, and
  # that failure keeps the connection for reuse, so a Close decoded behind it in
  # the same read must still close the connection (icoretech/codex-pooler-findings#203).
  for {close_arrival, response_mode} <- [
        {"coalesced with a retryable first frame in one read", :retryable_first_then_coalesced_close},
        {"in a read of its own after a retryable first frame", :retryable_first_then_delayed_close}
      ] do
    @response_mode response_mode

    test "answers an upstream close that arrives #{close_arrival} and reconnects for the next request" do
      peer = start_raw_websocket_peer(response_mode: @response_mode)
      {:ok, session} = UpstreamWebsocketSession.start_link([])

      on_exit(fn -> UpstreamWebsocketSession.close(session) end)

      request = raw_websocket_request(peer.url, self())
      initial_lifecycle = lifecycle_state(session)

      {result, log} =
        with_info_log(fn ->
          result = UpstreamWebsocketSession.request(session, request)
          release_delayed_peer_close!(@response_mode)
          assert :closed = wait_for_raw_websocket_connection_closed(1, @message_detection_timeout_ms)
          assert_disconnected_lifecycle(session, %{initial_lifecycle | generation: 1})
          result
        end)

      assert {:error, %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached"}}}} = result
      assert_coalesced_close_log(log, @response_mode, "retryable_first_frame", initial_lifecycle)
      refute log =~ "synthetic quota denial"

      refute_received {:upstream_websocket_frame, _frame}

      assert_disconnected_lifecycle(session, %{initial_lifecycle | generation: 1})

      set_raw_websocket_peer_response_mode(peer, :terminal)

      assert {:ok, %{terminal: "response.completed", status: 200}} =
               UpstreamWebsocketSession.request(session, request)

      assert lifecycle_state(session) == %{initial_lifecycle | generation: 2}
      connection_count = raw_websocket_peer_connection_count(peer)
      cleanup = stop_raw_websocket_peer(peer)

      assert cleanup.alive_tasks == []
      assert cleanup.client_socket_count == 0
      assert connection_count == 2
    end
  end

  for mode <- [:terminal_then_invalid_text, :terminal_then_invalid_text_then_close] do
    @tag trailing_mode: mode
    test "a trailing malformed text frame logs the actual close cause for #{mode}", %{trailing_mode: mode} do
      peer = start_raw_websocket_peer(response_mode: mode)
      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)
      request = raw_websocket_request(peer.url, self())

      {result, log} =
        with_info_log(fn ->
          result = UpstreamWebsocketSession.request(session, request)
          assert_disconnected_lifecycle(session, %{lifecycle_state(session) | generation: 1})
          result
        end)

      assert {:ok, %{terminal: "response.completed"}} = result
      assert log =~ "reason_code=frame_error"
      refute log =~ "reason_code=peer_close_frame"
      set_raw_websocket_peer_response_mode(peer, :terminal)
      assert {:ok, %{terminal: "response.completed"}} = UpstreamWebsocketSession.request(session, request)
      assert raw_websocket_peer_connection_count(peer) == 2
    end
  end

  test "pongs an upstream ping coalesced behind a retryable first frame and keeps the connection" do
    peer = start_raw_websocket_peer(response_mode: :retryable_first_then_coalesced_ping)
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:error, %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached"}}}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_control, :pong, 1, _ping_count, 14}, @message_detection_timeout_ms

    set_raw_websocket_peer_response_mode(peer, :terminal)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert raw_websocket_peer_connection_count(peer) == 1
  end

  test "pongs an upstream ping coalesced behind the terminal in one read" do
    peer = start_raw_websocket_peer(response_mode: :terminal_then_coalesced_ping)
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_control, :pong, 1, _ping_count, 14}, @message_detection_timeout_ms

    # A ping behind the terminal is answered without retiring the connection:
    # the next request still reuses it.
    set_raw_websocket_peer_response_mode(peer, :terminal)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert raw_websocket_peer_connection_count(peer) == 1
  end

  # The pong-liveness tests hold the real keepalive and pong-deadline timers
  # far beyond the detection budget and deliver each timer message themselves,
  # with the token the session armed (findings#206 row 206-193). Racing the real
  # timers made them fail about once in 110-140 runs: the next request could
  # start after a 120 ms deadline had fired, and a close observed within 150 ms
  # of a 35 ms deadline could miss its window under load. Each test still reads
  # the armed deadline's own timer and requires the configured pong timeout.
  @tag :upstream_websocket_pong_liveness
  test "opens a new upstream websocket connection after missing keepalive pong deadline" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    established_lifecycle = %{initial_lifecycle | generation: 1}
    assert lifecycle_state(session) == established_lifecycle
    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

    fire_pong_deadline!(session)
    assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)
    assert_disconnected_lifecycle(session, established_lifecycle)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert lifecycle_state(session) == %{initial_lifecycle | generation: 2}
    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 2
  end

  @tag :upstream_websocket_pong_liveness
  test "does not close outstanding keepalive before a longer pong timeout expires" do
    # The pong timeout is twice the keepalive interval: the deadline must be
    # the pong timeout, and the keepalive tick that comes due while the pong is
    # outstanding neither pings again nor closes the connection.
    with_held_keepalive(keepalive_interval_ms: @held_keepalive_interval_ms, keepalive_pong_timeout_ms: 2 * @held_keepalive_interval_ms)

    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    pong_token = assert_pong_deadline_armed!(session, 2 * @held_keepalive_interval_ms)

    fire_keepalive!(session)
    assert %{keepalive_pong_token: ^pong_token} = :sys.get_state(session)

    # The request answers after anything the peer saw before it on the same
    # connection, so a second ping would already have been reported.
    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    refute_received {:raw_upstream_websocket_control, :ping, 1, 2, _payload_bytes}
    refute_received {:raw_upstream_websocket_connection_closed, 1}
    assert raw_websocket_peer_connection_count(peer) == 1

    fire_pong_deadline!(session)
    assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 2
  end

  @tag :upstream_websocket_pong_liveness
  test "keeps upstream websocket connection reusable after exact keepalive pong" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer(pong_mode: :match_active_ping)
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    for ping_count <- 1..3 do
      fire_keepalive!(session)
      assert_receive {:raw_upstream_websocket_control, :ping, 1, ^ping_count, _payload_bytes}, @detection_timeout_ms
      await_pong_deadline_cleared!(session)
    end

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 1
  end

  @tag :upstream_websocket_pong_liveness
  test "opens a new upstream websocket connection after mismatched keepalive pong deadline" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer(pong_mode: :send_mismatched_pong)
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    pong_token = assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

    # The peer wrote its mismatched pong before this request's answer, so the
    # session has read it once the request returns; the deadline must survive.
    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert %{keepalive_pong_token: ^pong_token} = :sys.get_state(session)

    fire_pong_deadline!(session)
    assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 2
  end

  @tag :upstream_websocket_pong_liveness
  test "opens a new upstream websocket connection after stale old-payload keepalive pong deadline" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer(pong_mode: :match_active_ping)
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    await_pong_deadline_cleared!(session)

    set_raw_websocket_peer_pong_mode(peer, :send_first_ping_payload)

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 2, _payload_bytes}, @detection_timeout_ms
    pong_token = assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

    # The stale pong, the first ping's payload, precedes this request's answer.
    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert %{keepalive_pong_token: ^pong_token} = :sys.get_state(session)

    fire_pong_deadline!(session)
    assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 2
  end

  # Every close of a live upstream connection outside a request leaves one
  # bounded info line naming the cause, who closed, the close code and reason
  # class, the idle and connection ages, the connection's request count and
  # the lifecycle it retired; the next request's fresh connection carries the
  # same lifecycle at the next generation (findings#206 row 206-356). The
  # peer writes each close on the established connection itself, so no timer
  # decides when it arrives.
  for {reason_label, close_reason, expected_reason} <- [
        {"an allowlisted identifier", "idle-timeout", "idle-timeout"},
        {"free text", "going away now", :fingerprint},
        {"provider id", "resp_" <> String.duplicate("a", 40), :fingerprint},
        {"credential-like content", "sk-proj-synthetic-peer-content", :fingerprint},
        {"unknown peer content", "arbitrary_private_identifier", :fingerprint}
      ] do
    @close_reason close_reason
    @expected_reason expected_reason

    test "an idle peer Close with #{reason_label} as its reason logs one bounded close line" do
      peer = start_raw_websocket_peer()
      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)

      request = raw_websocket_request(peer.url, self())
      initial_lifecycle = lifecycle_state(session)

      assert {:ok, first_result} = UpstreamWebsocketSession.request(session, request)
      established_lifecycle = %{initial_lifecycle | generation: 1}
      assert_connection_metadata(first_result, established_lifecycle, false, false)

      log =
        close_idle_connection_from_peer!(peer, session, fn server_socket ->
          :ok = :gen_tcp.send(server_socket, raw_websocket_server_close_frame(4001, @close_reason))
        end)

      assert_disconnected_lifecycle(session, established_lifecycle)

      expected_reason =
        case @expected_reason do
          :fingerprint -> "sha256_" <> String.slice(Base.encode16(:crypto.hash(:sha256, @close_reason), case: :lower), 0, 12)
          reason -> reason
        end

      assert_single_close_line!(log,
        reason_code: "peer_close_frame",
        closed_by: "peer",
        close_code: "4001",
        close_reason: expected_reason,
        transport_reason: "none",
        connection_requests: "1",
        pong_pending: "false",
        ping_age_ms: "none",
        lifecycle: established_lifecycle
      )

      refute log =~ "going away now"
      refute log =~ "synthetic-upstream-token"

      assert {:ok, second_result} = UpstreamWebsocketSession.request(session, request)
      assert_connection_metadata(second_result, %{initial_lifecycle | generation: 2}, false, false)
      assert raw_websocket_peer_connection_count(peer) == 2
    end
  end

  test "an idle transport close without a Close frame logs transport_closed" do
    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)
    established_lifecycle = %{initial_lifecycle | generation: 1}

    log =
      close_idle_connection_from_peer!(peer, session, fn server_socket ->
        :ok = :gen_tcp.shutdown(server_socket, :write)
      end)

    assert_disconnected_lifecycle(session, established_lifecycle)

    assert_single_close_line!(log,
      reason_code: "transport_closed",
      closed_by: "peer",
      close_code: "none",
      close_reason: "none",
      transport_reason: "closed",
      connection_requests: "1",
      pong_pending: "false",
      ping_age_ms: "none",
      lifecycle: established_lifecycle
    )

    assert {:ok, second_result} = UpstreamWebsocketSession.request(session, request)
    assert_connection_metadata(second_result, %{initial_lifecycle | generation: 2}, false, false)
  end

  @tag :upstream_websocket_pong_liveness
  test "a missed idle pong deadline logs the Pooler's own close with the pending ping" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)
    established_lifecycle = %{initial_lifecycle | generation: 1}
    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

    {:closed, log} =
      with_info_log(fn ->
        fire_pong_deadline!(session)
        wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)
      end)

    assert_disconnected_lifecycle(session, established_lifecycle)

    assert_single_close_line!(log,
      reason_code: "pong_deadline",
      closed_by: "pooler",
      close_code: "none",
      close_reason: "none",
      transport_reason: "none",
      connection_requests: "1",
      pong_pending: "true",
      ping_age_ms: :integer,
      lifecycle: established_lifecycle
    )
  end

  test "a request under another reuse key logs the replaced connection with header names only" do
    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())
    initial_lifecycle = lifecycle_state(session)

    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)

    rotated = %{
      request
      | headers: [{"authorization", "Bearer rotated-upstream-token"}, {"session-id", "rotated-session-value"}]
    }

    {result, log} = with_info_log(fn -> UpstreamWebsocketSession.request(session, rotated) end)
    assert {:ok, second_result} = result
    assert_connection_metadata(second_result, %{initial_lifecycle | generation: 2}, false, false)

    assert_single_close_line!(log,
      reason_code: "request_key_changed",
      closed_by: "pooler",
      close_code: "none",
      close_reason: "none",
      transport_reason: "none",
      connection_requests: "1",
      pong_pending: "false",
      ping_age_ms: "none",
      lifecycle: %{initial_lifecycle | generation: 1}
    )

    assert log =~ "key_change=headers changed_headers=credential,session-id "
    refute log =~ "authorization"
    refute log =~ "synthetic-upstream-token"
    refute log =~ "rotated-upstream-token"
    refute log =~ "rotated-session-value"
  end

  test "an explicit invalidation logs the invalidated connection" do
    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())
    initial_lifecycle = lifecycle_state(session)
    assert {:ok, _result} = UpstreamWebsocketSession.request(session, request)

    {:ok, log} = with_info_log(fn -> UpstreamWebsocketSession.invalidate_connection(session) end)

    assert_single_close_line!(log,
      reason_code: "invalidated",
      closed_by: "pooler",
      close_code: "none",
      close_reason: "none",
      transport_reason: "none",
      connection_requests: "1",
      pong_pending: "false",
      ping_age_ms: "none",
      lifecycle: %{initial_lifecycle | generation: 1}
    )
  end

  test "a peer close inside a request is recorded on the request and logs no between-requests line" do
    peer = start_raw_websocket_peer(response_mode: :peer_close)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = raw_websocket_request(peer.url, self())

    {result, log} =
      with_info_log(fn ->
        result = UpstreamWebsocketSession.request(session, request)
        _state = :sys.get_state(session)
        result
      end)

    assert {:error, %{reason: :upstream_websocket_closed_before_terminal}} = result
    refute log =~ "closed between requests"
  end

  # A `previous_response_id` resolves only on the connection that produced
  # it, and the downstream client never sees the provider close an idle
  # connection (its 60-minute limit, a restart). The session tells its
  # subscriber when a connection that carried a request closes outside a
  # request, so the client's socket can be closed and the next request sent
  # whole (findings#270). Every signal is asserted with `assert_received`
  # after a reply or state read from the session, which the session sends
  # after the signal; every absence after the same kind of marker.
  describe "connection close subscriber" do
    test "only a pid given at start subscribes" do
      starts = [
        fn -> UpstreamWebsocketSession.start_link() end,
        fn -> UpstreamWebsocketSession.start_link([]) end,
        fn -> UpstreamWebsocketSession.start_link(connection_close_subscriber: nil) end,
        fn -> GenServer.start(UpstreamWebsocketSession, :new) end
      ]

      for start <- starts do
        {:ok, session} = start.()
        on_exit(fn -> UpstreamWebsocketSession.close(session) end)
        assert Enum.sort(Map.keys(:sys.get_state(session))) == [:generation, :lifecycle_id]
      end

      session = start_subscribed_session!()
      assert %{connection_close_subscriber: subscriber} = :sys.get_state(session)
      assert subscriber == self()
    end

    # `decode_error` has no session test: with mint_web_socket 1.0.6 and no
    # negotiated extension, `Mint.WebSocket.decode/2` reports bytes it cannot
    # decode in-band, which the session closes as `frame_error`, and never
    # returns an error of its own.
    test "every close cause but a reuse-key change ends the closed connection's anchors" do
      assert CloseDiagnostics.anchor_invalidating_causes() == [
               :peer_close_frame,
               :transport_closed,
               :transport_error,
               :ping_send_failed,
               :pong_send_failed,
               :send_failed,
               :pong_deadline,
               :decode_error,
               :frame_error,
               :invalidated
             ]

      for cause <- CloseDiagnostics.anchor_invalidating_causes() do
        assert CloseDiagnostics.anchor_invalidating_cause?(cause)
      end

      refute CloseDiagnostics.anchor_invalidating_cause?(:request_key_changed)
      refute CloseDiagnostics.anchor_invalidating_cause?(:request_caller_down)
      refute CloseDiagnostics.anchor_invalidating_cause?("peer_close_frame")
    end

    for close_code <- [1000, 1012] do
      @close_code close_code

      test "an idle peer Close #{close_code} signals peer_close_frame with the closed generation and its request count" do
        peer = start_raw_websocket_peer()
        session = start_subscribed_session!()
        request = raw_websocket_request(peer.url, self())
        lifecycle = lifecycle_state(session)

        assert {:ok, _first} = UpstreamWebsocketSession.request(session, request)
        assert {:ok, _second} = UpstreamWebsocketSession.request(session, request)

        log =
          close_idle_connection_from_peer!(peer, session, fn server_socket ->
            :ok = :gen_tcp.send(server_socket, raw_websocket_server_close_frame(@close_code))
          end)

        assert log =~ "reason_code=peer_close_frame closed_by=peer close_code=#{@close_code} "
        assert_close_signal!(session, lifecycle, 1, :peer_close_frame, 2)
        assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})
      end
    end

    test "an idle transport close signals transport_closed" do
      {session, peer, lifecycle} = subscribed_session_after_one_request!()

      log = close_idle_connection_from_peer!(peer, session, fn server_socket -> :ok = :gen_tcp.shutdown(server_socket, :write) end)

      assert log =~ "reason_code=transport_closed closed_by=peer close_code=none close_reason=none transport_reason=closed "
      assert_close_signal!(session, lifecycle, 1, :transport_closed, 1)
    end

    # The driver's own error message for the session's socket: a peer reset
    # reaches the session as a plain close unless its socket asks for
    # `show_econnreset`, so the error is delivered the way the driver would.
    test "an idle transport error signals transport_error" do
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()

      {_state, log} =
        with_info_log(fn ->
          send(session, {:tcp_error, session_socket(session), :econnreset})
          :sys.get_state(session)
        end)

      assert log =~ "reason_code=transport_error closed_by=transport close_code=none close_reason=none transport_reason=econnreset "
      assert_close_signal!(session, lifecycle, 1, :transport_error, 1)
    end

    test "a keepalive ping that cannot be written signals ping_send_failed" do
      with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()

      :ok = :gen_tcp.close(session_socket(session))
      {:ok, log} = with_info_log(fn -> fire_keepalive!(session) end)

      assert log =~ "reason_code=ping_send_failed closed_by=transport "
      assert_close_signal!(session, lifecycle, 1, :ping_send_failed, 1)
    end

    # A connection that still reads but can no longer write. The session's
    # socket turns passive first, so the peer's close answering the half-close
    # is never delivered ahead of the ping; the ping comes in the driver's
    # message shape and the session re-arms the socket to read it.
    test "a pong that cannot be written signals pong_send_failed" do
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()
      socket = session_socket(session)
      :ok = :inet.setopts(socket, active: false)
      :ok = :gen_tcp.shutdown(socket, :write)

      {_state, log} =
        with_info_log(fn ->
          send(session, {:tcp, socket, raw_websocket_server_ping_frame("unanswerable-ping")})
          :sys.get_state(session)
        end)

      assert log =~ "reason_code=pong_send_failed closed_by=transport "
      assert_close_signal!(session, lifecycle, 1, :pong_send_failed, 1)
    end

    test "a frame forwarded between requests that cannot be written signals send_failed" do
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()

      :ok = :gen_tcp.close(session_socket(session))
      {result, log} = with_info_log(fn -> UpstreamWebsocketSession.send_request_frame(session, ~s({"type":"response.processed"})) end)

      assert {:error, _reason} = result
      assert log =~ "reason_code=send_failed closed_by=transport "
      assert_close_signal!(session, lifecycle, 1, :send_failed, 1)
    end

    test "a missed idle pong deadline signals pong_deadline" do
      with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()

      fire_keepalive!(session)
      assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
      assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

      {_state, log} =
        with_info_log(fn ->
          fire_pong_deadline!(session)
          :sys.get_state(session)
        end)

      assert log =~ "reason_code=pong_deadline closed_by=pooler "
      assert_close_signal!(session, lifecycle, 1, :pong_deadline, 1)
    end

    test "an idle text frame that is not UTF-8 signals frame_error" do
      {session, peer, lifecycle} = subscribed_session_after_one_request!()

      log = close_idle_connection_from_peer!(peer, session, fn server_socket -> :ok = :gen_tcp.send(server_socket, <<0x81, 1, 0xFF>>) end)

      assert log =~ "reason_code=frame_error closed_by=pooler "
      assert_close_signal!(session, lifecycle, 1, :frame_error, 1)
    end

    test "an explicit invalidation signals invalidated before its reply" do
      {session, _peer, lifecycle} = subscribed_session_after_one_request!()

      {result, log} = with_info_log(fn -> UpstreamWebsocketSession.invalidate_connection(session) end)

      assert result == :ok
      assert log =~ "reason_code=invalidated closed_by=pooler "
      assert_close_signal!(session, lifecycle, 1, :invalidated, 1)
      assert %{reconnect_pending?: true, connection_close_subscriber: subscriber} = :sys.get_state(session)
      assert subscriber == self()
    end

    for {response_mode, halt, relays_terminal?} <- [
          {:terminal_then_coalesced_close, "terminal", true},
          {:retryable_first_then_coalesced_close, "retryable_first_frame", false}
        ] do
      @response_mode response_mode
      @halt halt
      @relays_terminal relays_terminal?

      test "a Close coalesced behind the #{halt} is signalled before the request returns" do
        peer = start_raw_websocket_peer(response_mode: @response_mode)
        session = start_subscribed_session!()
        request = raw_websocket_request(peer.url, self())
        lifecycle = lifecycle_state(session)

        {result, log} = with_info_log(fn -> UpstreamWebsocketSession.request(session, request) end)

        {:messages, messages} = Process.info(self(), :messages)
        signal_index = Enum.find_index(messages, &match?({:upstream_websocket_connection_closed, ^session, _signal}, &1))
        frame_index = Enum.find_index(messages, &match?({:upstream_websocket_frame, _text}, &1))
        assert is_integer(signal_index)

        if @relays_terminal do
          assert {:ok, %{terminal: "response.completed"}} = result
          assert is_integer(frame_index) and frame_index < signal_index
        else
          assert {:error, %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached"}}}} = result
          assert frame_index == nil
        end

        assert_close_signal!(session, lifecycle, 1, :peer_close_frame, 1)
        assert_coalesced_close_log(log, @response_mode, @halt, lifecycle)
        assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})
      end
    end

    # A trailing frame that retires the connection for another cause than a
    # Close goes through the ordinary close line, still inside the request.
    test "a malformed frame behind the terminal is signalled as frame_error before the request returns" do
      peer = start_raw_websocket_peer(response_mode: :terminal_then_invalid_text)
      session = start_subscribed_session!()
      lifecycle = lifecycle_state(session)

      {result, log} = with_info_log(fn -> UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self())) end)

      assert {:ok, %{terminal: "response.completed"}} = result
      {:messages, messages} = Process.info(self(), :messages)
      frame_index = Enum.find_index(messages, &match?({:upstream_websocket_frame, _text}, &1))
      signal_index = Enum.find_index(messages, &match?({:upstream_websocket_connection_closed, ^session, _signal}, &1))
      assert is_integer(frame_index) and is_integer(signal_index) and frame_index < signal_index

      assert_close_signal!(session, lifecycle, 1, :frame_error, 1)
      assert log =~ "reason_code=frame_error closed_by=pooler "
      assert_exchange_end_idle_ms!(log)
      assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})
    end

    test "a terminal decoded beside a transport error signals transport_error and logs one close line" do
      release_ref = make_ref()

      upstream =
        start_upstream(
          FakeUpstream.websocket_close_without_terminal_barrier(
            notify: self(),
            release_ref: release_ref
          )
        )

      session = start_subscribed_session!()
      lifecycle = lifecycle_state(session)
      parent = self()
      request = websocket_request(FakeUpstream.url(upstream), @held_timeouts)
      request = %{request | writer: fn frame -> send(parent, {:coalesced_frame, frame}) end}
      request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

      assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref}, @message_detection_timeout_ms
      on_exit(fn -> send(barrier_pid, {:fake_upstream_release_websocket, release_ref}) end)

      terminal =
        CodexPooler.JSON.encode!(%{
          "type" => "response.completed",
          "response" => %{"id" => "resp_ws_signal_beside_transport_error", "status" => "completed"}
        })

      {result, log} =
        with_info_log(fn ->
          socket = session_socket(session)
          :ok = :gen_tcp.close(socket)
          send(session, {:tcp, socket, server_text_frame(terminal)})
          result = Task.await(request_task, @message_detection_timeout_ms)
          _state = :sys.get_state(session)
          result
        end)

      assert {:ok, %{terminal: "response.completed", status: 200}} = result

      {:messages, messages} = Process.info(self(), :messages)
      frame_index = Enum.find_index(messages, &match?({:coalesced_frame, _frame}, &1))
      signal_index = Enum.find_index(messages, &match?({:upstream_websocket_connection_closed, ^session, _signal}, &1))
      assert is_integer(frame_index) and is_integer(signal_index) and frame_index < signal_index

      assert_close_signal!(session, lifecycle, 1, :transport_error, 1)
      assert length(String.split(log, "upstream websocket connection closed between requests")) == 2
      assert log =~ "reason_code=transport_error closed_by=transport close_code=none close_reason=none transport_reason=einval "
      assert log =~ " connection_requests=1 "
      assert log =~ " lifecycle_id=#{lifecycle.lifecycle_id} generation=1"
      assert_exchange_end_idle_ms!(log)
      refute log =~ "resp_ws_signal_beside_transport_error"
      assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})
    end

    # A retryable pre-visible first frame keeps its connection when nothing
    # else happens (its coalesced Close is drained like the terminal's), so a
    # transport error decoded beside it closes the connection after the
    # exchange, not inside it: one close line and the signal. The native
    # socket drops that signal (its task has no accepted terminal yet).
    test "a retryable first frame decoded beside a transport error signals transport_error and logs one close line" do
      release_ref = make_ref()

      upstream =
        start_upstream(
          FakeUpstream.websocket_close_without_terminal_barrier(
            notify: self(),
            release_ref: release_ref
          )
        )

      session = start_subscribed_session!()
      lifecycle = lifecycle_state(session)
      parent = self()
      request = websocket_request(FakeUpstream.url(upstream), @held_timeouts)
      request = %{request | writer: fn frame -> send(parent, {:relayed_frame, frame}) end}
      request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

      assert_receive {:fake_upstream_websocket_barrier, :before_close, barrier_pid, ^release_ref}, @message_detection_timeout_ms
      on_exit(fn -> send(barrier_pid, {:fake_upstream_release_websocket, release_ref}) end)

      first_frame =
        CodexPooler.JSON.encode!(%{
          "type" => "response.failed",
          "response" => %{
            "id" => "resp_ws_retryable_beside_transport_error",
            "status" => "failed",
            "error" => %{"code" => "usage_limit_reached", "message" => "synthetic quota denial"}
          }
        })

      {result, log} =
        with_info_log(fn ->
          socket = session_socket(session)
          :ok = :gen_tcp.close(socket)
          send(session, {:tcp, socket, raw_websocket_server_text_frame(first_frame)})
          result = Task.await(request_task, @message_detection_timeout_ms)
          _state = :sys.get_state(session)
          result
        end)

      assert {:error, %{reason: {:quota_exhausted_first_event, %{code: "usage_limit_reached"}}}} = result
      refute_received {:relayed_frame, _frame}
      assert_close_signal!(session, lifecycle, 1, :transport_error, 1)
      assert length(String.split(log, "upstream websocket connection closed between requests")) == 2
      assert log =~ "reason_code=transport_error closed_by=transport close_code=none close_reason=none transport_reason=einval "
      assert log =~ " connection_requests=1 "
      assert_exchange_end_idle_ms!(log)
      refute log =~ "synthetic quota denial"
      assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})
    end

    test "the subscriber is kept across a close and hears the next generation's close" do
      {session, peer, lifecycle} = subscribed_session_after_one_request!()

      _log = close_idle_connection_from_peer!(peer, session, fn server_socket -> :ok = :gen_tcp.send(server_socket, raw_websocket_server_close_frame(1000)) end)

      assert_close_signal!(session, lifecycle, 1, :peer_close_frame, 1)
      assert_subscribed_disconnected!(session, %{lifecycle | generation: 1})

      assert {:ok, second} = UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))
      assert_connection_metadata(second, %{lifecycle | generation: 2}, false, false)

      _log = close_idle_connection_from_peer!(peer, session, fn server_socket -> :ok = :gen_tcp.shutdown(server_socket, :write) end, 2)

      assert_close_signal!(session, lifecycle, 2, :transport_closed, 1)
      assert_subscribed_disconnected!(session, %{lifecycle | generation: 2})
    end

    test "a connection replaced for another reuse key signals nothing" do
      {session, peer, lifecycle} = subscribed_session_after_one_request!()
      rotated = %{raw_websocket_request(peer.url, self()) | headers: [{"authorization", "Bearer rotated-upstream-token"}]}

      {result, log} = with_info_log(fn -> UpstreamWebsocketSession.request(session, rotated) end)

      assert {:ok, second} = result
      assert_connection_metadata(second, %{lifecycle | generation: 2}, false, false)
      assert log =~ "reason_code=request_key_changed closed_by=pooler "
      refute_received {:upstream_websocket_connection_closed, _session, _signal}
    end

    test "a connection that carried no request signals nothing when it closes" do
      peer = start_raw_websocket_peer()
      session = start_subscribed_session!()
      request = raw_websocket_request(peer.url, self())

      # An anchored request meeting a fresh connection is refused before
      # anything is sent, so the connection it opened carries no request.
      assert {:ok, %{terminal: "error", upstream_error_code: "previous_response_not_found"}} =
               UpstreamWebsocketSession.request(session, %{request | connection_bound_continuation?: true})

      log =
        close_idle_connection_from_peer!(peer, session, fn server_socket ->
          :ok = :gen_tcp.send(server_socket, raw_websocket_server_close_frame(1000))
        end)

      refute_received {:raw_upstream_websocket_request, 1, _request_count}
      assert log =~ "reason_code=peer_close_frame closed_by=peer close_code=1000 "
      assert log =~ " connection_requests=0 "
      refute_received {:upstream_websocket_connection_closed, _session, _signal}
    end

    test "a peer Close inside a request signals nothing" do
      peer = start_raw_websocket_peer(response_mode: :peer_close)
      session = start_subscribed_session!()

      assert {:error, %{reason: :upstream_websocket_closed_before_terminal}} =
               UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))

      refute_received {:upstream_websocket_connection_closed, _session, _signal}
    end

    test "a receive timeout signals nothing" do
      peer = start_raw_websocket_peer(response_mode: :hold)
      session = start_subscribed_session!()
      request = %{raw_websocket_request(peer.url, self()) | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 100}}

      assert {:error, %{reason: :upstream_websocket_receive_timeout}} = UpstreamWebsocketSession.request(session, request)
      refute_received {:upstream_websocket_connection_closed, _session, _signal}
      assert %{reconnect_pending?: true} = :sys.get_state(session)
    end

    test "closing the session signals nothing" do
      {session, _peer, _lifecycle} = subscribed_session_after_one_request!()
      monitor = Process.monitor(session)

      assert :ok = UpstreamWebsocketSession.close(session)
      assert_receive {:DOWN, ^monitor, :process, ^session, :normal}, @message_detection_timeout_ms
      refute_received {:upstream_websocket_connection_closed, _session, _signal}
    end

    test "a subscriber that is gone leaves the session serving" do
      # Trapped, so a session tied to its subscriber fails the assertions below
      # instead of taking the test process down with it.
      Process.flag(:trap_exit, true)
      subscriber = spawn(fn -> receive do: (:never_sent -> :ok) end)
      peer = start_raw_websocket_peer()
      session = start_subscribed_session!(subscriber)
      request = raw_websocket_request(peer.url, self())
      lifecycle = lifecycle_state(session)

      subscriber_monitor = Process.monitor(subscriber)
      Process.exit(subscriber, :kill)
      assert_receive {:DOWN, ^subscriber_monitor, :process, ^subscriber, :killed}, @message_detection_timeout_ms

      assert {:ok, _first} = UpstreamWebsocketSession.request(session, request)

      _log =
        close_idle_connection_from_peer!(peer, session, fn server_socket ->
          :ok = :gen_tcp.send(server_socket, raw_websocket_server_close_frame(1000))
        end)

      assert {:ok, second} = UpstreamWebsocketSession.request(session, request)
      assert_connection_metadata(second, %{lifecycle | generation: 2}, false, false)
      assert Process.alive?(session)
      refute_received {:EXIT, ^session, _reason}
    end
  end

  for pong_mode <- [:ignore_ping, :match_active_ping] do
    test "in-flight keepalive cannot extend a silent response timeout with #{pong_mode}" do
      with_short_keepalive(keepalive_interval_ms: 25, keepalive_pong_timeout_ms: @held_pong_timeout_ms)

      peer = start_raw_websocket_peer(response_mode: :hold, pong_mode: unquote(pong_mode))
      session = start_supervised!(UpstreamWebsocketSession)
      task_supervisor = start_supervised!({Task.Supervisor, []})
      request = %{raw_websocket_request(peer.url, self()) | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 300}}
      request_task = Task.Supervisor.async_nolink(task_supervisor, fn -> UpstreamWebsocketSession.request(session, request) end)

      assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms
      assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @message_detection_timeout_ms

      result = Task.yield(request_task, @detection_timeout_ms) || Task.shutdown(request_task, :brutal_kill)

      assert {:ok, {:error, %{reason: :upstream_websocket_receive_timeout, transport_failure: %{"termination_source" => "pooler_receive_timeout"}}}} = result
      assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)
      refute Map.has_key?(:sys.get_state(session), :conn)
    end
  end

  @tag :upstream_websocket_pong_liveness
  test "active receive loop fails promptly when pong deadline fires during an in-flight request" do
    with_held_keepalive(keepalive_pong_timeout_ms: @held_pong_timeout_ms)

    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    # Held timeouts: the in-flight request can end only through the injected
    # pong deadline, which the reason below names, never through its own
    # receive timeout while the test is late to deliver the deadline.
    request = %{raw_websocket_request(peer.url, self()) | timeouts: @held_timeouts}

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    assert_receive {:upstream_websocket_frame, terminal_frame}, @detection_timeout_ms
    assert %{"id" => _id} = CodexPooler.JSON.decode!(terminal_frame)

    assert_receive {:raw_upstream_websocket_connection, 1}, @detection_timeout_ms

    fire_keepalive!(session)
    assert_receive {:raw_upstream_websocket_control, :ping, 1, 1, _payload_bytes}, @detection_timeout_ms
    pong_token = assert_pong_deadline_armed!(session, @held_pong_timeout_ms)

    set_raw_websocket_peer_response_mode(peer, :hold_after_created)
    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:upstream_websocket_frame, created_frame}, @detection_timeout_ms
    assert %{"type" => "response.created"} = CodexPooler.JSON.decode!(created_frame)

    # The request is in the session's receive loop; the idle-armed deadline
    # fires there and ends it, long before its held receive timeout could.
    send(session, {:upstream_websocket_pong_deadline, pong_token})
    result = Task.await(request_task, @message_detection_timeout_ms)

    assert {:error,
            %{
              body: body,
              reason: :upstream_websocket_pong_deadline,
              transport_failure: %{
                "termination_source" => "pooler_pong_deadline",
                "pre_visible_output" => false,
                "terminal_seen" => false,
                "text_frame_count" => 1
              }
            }} = result

    assert body =~ "response.created"
    assert Process.alive?(session)
    assert :closed = wait_for_raw_websocket_connection_closed(1, @detection_timeout_ms)

    set_raw_websocket_peer_response_mode(peer, :terminal)

    assert {:ok, %{terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    connection_count = raw_websocket_peer_connection_count(peer)
    cleanup = stop_raw_websocket_peer(peer)

    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
    assert connection_count == 2
  end

  for serving_mode <- ["full", "lite"] do
    @tag :compaction_pending
    test "a submitted native #{serving_mode} collector reports bounded pending wait without relaying output" do
      with_short_keepalive(compaction_pending_interval_ms: 25, keepalive_interval_ms: 60_000)
      peer = start_raw_websocket_peer(response_mode: :hold_after_compacting)
      session = start_supervised!({UpstreamWebsocketSession, []})
      parent = self()
      request_id = Ecto.UUID.generate()
      attempt_id = Ecto.UUID.generate()

      request =
        %{raw_websocket_request(peer.url, parent) | timeouts: @held_timeouts, writer: nil, payload: full_history_compaction_payload(), websocket_delivery_mode: :collect_full_history, effective_serving_mode: unquote(serving_mode), message_mapper: &StreamProtocol.canonicalize_native_codex_responses_json_message/1, native_codex_response_control: nil, request_id: request_id, attempt_id: attempt_id}
        |> Map.put(:compaction_pending_observer, fn pulse -> send(parent, {:compaction_pending, pulse}) end)

      task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
      assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms

      for sequence <- 1..3 do
        assert_receive {:compaction_pending, %{request_id: ^request_id, attempt_id: ^attempt_id, upstream_pid: ^session, sequence: ^sequence, remaining_ms: remaining_ms}}, @detection_timeout_ms
        assert remaining_ms > 0
        assert remaining_ms <= @held_timeouts.receive_timeout_ms
      end

      refute_received {:upstream_websocket_frame, _frame}
      assert Task.shutdown(task, :brutal_kill) == nil
      assert :closed = wait_for_raw_websocket_connection_closed(1, 200)
      _idle_after_cancel = :sys.get_state(session)
    end
  end

  for serving_mode <- [:full, :lite] do
    @tag :compaction_pending
    test "an admitted anchored #{serving_mode} collector keeps its capability until caller cancellation" do
      with_short_keepalive(compaction_pending_interval_ms: 25, keepalive_interval_ms: 60_000)
      peer = start_raw_websocket_peer()
      session = start_supervised!({UpstreamWebsocketSession, []})
      warmup = %{ordinary_request(raw_websocket_request(peer.url, self())) | effective_serving_mode: Atom.to_string(unquote(serving_mode)), writer: nil}
      assert {:ok, %{ordinary_success_result: receipt}} = UpstreamWebsocketSession.request(session, warmup)
      lifecycle = lifecycle_state(session)
      binding = %{direct_admission_binding(lifecycle, receipt) | serving_mode: unquote(serving_mode)}
      assert :ok = UpstreamWebsocketSession.arm_compact(session, binding, System.system_time(:millisecond) + 30_000, receipt)
      capability = reserve_and_start_direct(session, :compact, binding)
      set_raw_websocket_peer_response_mode(peer, :hold)
      request = %{compaction_pending_request(peer.url, self()) | payload: CodexPooler.JSON.encode!(%{"type" => "response.create", "previous_response_id" => "resp_raw_ws_1_1", "input" => [%{"type" => "compaction_trigger"}]}), websocket_delivery_mode: :collect_compaction, effective_serving_mode: Atom.to_string(unquote(serving_mode)), native_compaction_capability: capability, expected_connection_lifecycle: lifecycle}
      task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
      assert_receive {:raw_upstream_websocket_request, 1, 2}, @message_detection_timeout_ms
      assert_receive {:compaction_pending, pulse}, @detection_timeout_ms
      challenge = make_ref()
      probe_compaction_pending(session, pulse, challenge)
      assert_receive {:compaction_pending_ack, ^challenge, _, _, _, _, _}, @detection_timeout_ms
      assert Task.shutdown(task, :brutal_kill) == nil
      assert :closed = wait_for_raw_websocket_connection_closed(1, 200)
      assert :cleared = UpstreamWebsocketSession.compaction_admission_phase(session)
      late = make_ref()
      probe_compaction_pending(session, pulse, late)
      _after_cancel = :sys.get_state(session)
      refute_received {:compaction_pending_ack, ^late, _, _, _, _, _}
      assert raw_websocket_peer_connection_count(peer) == 1
    end
  end

  @tag :compaction_pending
  test "pending challenges reject foreign and duplicate capabilities and end with the collector terminal" do
    with_short_keepalive(compaction_pending_interval_ms: 100, keepalive_interval_ms: 60_000)
    peer = start_raw_websocket_peer(response_mode: :hold)
    session = start_supervised!({UpstreamWebsocketSession, []})
    request = compaction_pending_request(peer.url, self())
    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
    assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms
    assert_receive {:compaction_pending, pulse}, @detection_timeout_ms

    foreign = make_ref()
    duplicate = make_ref()
    valid = make_ref()
    probe_compaction_pending(session, %{pulse | token: make_ref()}, foreign)
    probe_compaction_pending(session, %{pulse | attempt_id: Ecto.UUID.generate()}, foreign)
    probe_compaction_pending(session, %{pulse | request_id: Ecto.UUID.generate()}, foreign)
    probe_compaction_pending(session, %{pulse | sequence: 0}, foreign)
    probe_compaction_pending(session, pulse, valid)
    probe_compaction_pending(session, pulse, duplicate)
    assert_receive {:compaction_pending_ack, ^valid, token, request_id, attempt_id, sequence, remaining_ms}, @detection_timeout_ms
    assert {token, request_id, attempt_id, sequence} == {pulse.token, pulse.request_id, pulse.attempt_id, pulse.sequence}
    assert remaining_ms > 0

    item = %{"type" => "compaction", "encrypted_content" => "opaque-pending-result"}

    frames = [
      %{"type" => "response.output_item.done", "item" => item},
      %{"type" => "response.completed", "response" => %{"id" => "resp_pending_complete", "status" => "completed", "output" => [item]}}
    ]

    [socket] = Agent.get(peer.state, &MapSet.to_list(&1.client_sockets))
    Enum.each(frames, fn frame -> assert :ok = :gen_tcp.send(socket, raw_websocket_server_text_frame(CodexPooler.JSON.encode!(frame))) end)
    assert {:ok, %{body: body, terminal: "response.completed"}} = Task.await(task, @detection_timeout_ms)
    assert {:ok, %{compaction_item: ^item}} = CompactionResultCollector.collect_websocket_body(body)
    refute String.contains?(body, "codex.compaction.pending")
    late = make_ref()
    probe_compaction_pending(session, pulse, late)
    _after_terminal = :sys.get_state(session)
    refute_received {:compaction_pending_ack, ^foreign, _, _, _, _, _}
    refute_received {:compaction_pending_ack, ^duplicate, _, _, _, _, _}
    refute_received {:compaction_pending_ack, ^late, _, _, _, _, _}
  end

  @tag :compaction_pending
  test "pending notifications and answered pings do not renew a silent collector deadline" do
    with_short_keepalive(compaction_pending_interval_ms: 25, keepalive_interval_ms: 25, keepalive_pong_timeout_ms: 60_000)
    peer = start_raw_websocket_peer(response_mode: :hold, pong_mode: :match_active_ping)
    session = start_supervised!({UpstreamWebsocketSession, []})
    request = %{compaction_pending_request(peer.url, self()) | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 500}}
    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
    assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms
    assert_receive {:compaction_pending, pulse}, @detection_timeout_ms
    challenge = make_ref()
    probe_compaction_pending(session, pulse, challenge)
    assert_receive {:compaction_pending_ack, ^challenge, _, _, _, _, remaining_ms}, @detection_timeout_ms
    assert remaining_ms <= 500
    assert {:error, %{reason: :upstream_websocket_receive_timeout, body: "", transport_failure: metadata}} = Task.await(task, @detection_timeout_ms)
    assert metadata["text_frame_count"] == 0
    late = make_ref()
    probe_compaction_pending(session, pulse, late)
    _expired = :sys.get_state(session)
    refute_received {:compaction_pending_ack, ^late, _, _, _, _, _}
  end

  @tag :compaction_pending
  test "a frozen receive loop cannot acknowledge queued pending challenges after its deadline" do
    with_short_keepalive(compaction_pending_interval_ms: 25, keepalive_interval_ms: 60_000)
    peer = start_raw_websocket_peer(response_mode: :hold)
    session = start_supervised!({UpstreamWebsocketSession, []})
    request = %{compaction_pending_request(peer.url, self()) | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 300}}
    task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
    assert_receive {:compaction_pending, pulse}, @detection_timeout_ms
    challenge = make_ref()
    assert :erlang.suspend_process(session)

    try do
      probe_compaction_pending(session, pulse, challenge)
      # This is the scenario's actual expired deadline, not a readiness sleep.
      Process.sleep(350)
      refute_received {:compaction_pending_ack, ^challenge, _, _, _, _, _}
    after
      :erlang.resume_process(session)
    end

    assert {:error, %{reason: :upstream_websocket_receive_timeout}} = Task.await(task, @detection_timeout_ms)
    _expired = :sys.get_state(session)
    refute_received {:compaction_pending_ack, ^challenge, _, _, _, _, _}
  end

  for excluded <- [:relay, :public, :translated, :nil_mapper, :missing_identity, :unsent] do
    @tag :compaction_pending
    test "pending controls are absent for #{excluded}" do
      with_short_keepalive(compaction_pending_interval_ms: 1, keepalive_interval_ms: 60_000)
      peer = start_raw_websocket_peer(response_mode: :hold)
      session = start_supervised!({UpstreamWebsocketSession, []})
      base = %{compaction_pending_request(peer.url, self()) | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 60}}

      request =
        case unquote(excluded) do
          :relay -> %{base | websocket_delivery_mode: :relay}
          :public -> %{base | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1}
          :missing_identity -> %{base | request_id: nil}
          :translated -> %{base | message_mapper: &StreamProtocol.canonicalize_codex_responses_json_message/1}
          :nil_mapper -> %{base | message_mapper: nil}
          :unsent -> %{base | payload_write_observer: fn -> :refused end}
        end

      assert {:error, result} = UpstreamWebsocketSession.request(session, request)
      expected = if unquote(excluded) == :unsent, do: :owner_unavailable, else: :upstream_websocket_receive_timeout
      assert result.reason == expected
      refute_received {:compaction_pending, _pulse}
    end
  end

  test "request caller exit closes the active upstream websocket before the receive timeout" do
    peer = start_raw_websocket_peer(response_mode: :hold)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request_id = Ecto.UUID.generate()
    attempt_id = Ecto.UUID.generate()
    request = %{raw_websocket_request(peer.url, self()) | timeouts: @held_timeouts, request_id: request_id, attempt_id: attempt_id}

    initial_lifecycle = lifecycle_state(session)
    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_connection, 1}, @message_detection_timeout_ms
    assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms

    {closed_lifecycle, log} =
      with_info_log(fn ->
        assert Task.shutdown(request_task, :brutal_kill) == nil
        assert :closed = wait_for_raw_websocket_connection_closed(1, 200)
        lifecycle_state(session)
      end)

    assert closed_lifecycle == %{initial_lifecycle | generation: 1}
    assert log =~ "upstream websocket request connection closed reason_code=request_caller_down closed_by=pooler close_completed=true"
    assert log =~ "request_id=#{request_id} attempt_id=#{attempt_id}"
    assert log =~ "lifecycle_id=#{initial_lifecycle.lifecycle_id} generation=1"
    assert log =~ "terminal_seen=false last_upstream_event_type=none last_upstream_event_class=none text_frame_count=0"
    assert length(String.split(log, "upstream websocket request connection closed")) == 2
    refute log =~ "synthetic-upstream-token"

    set_raw_websocket_peer_response_mode(peer, :terminal)

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert_receive {:raw_upstream_websocket_connection, 2}, @message_detection_timeout_ms

    generation_two = %{initial_lifecycle | generation: 2}
    assert_connection_metadata(result, generation_two, false, true)
    assert raw_websocket_peer_connection_count(peer) == 2
  end

  # A compaction reports `response.compaction.compacting` before its closed
  # item, so a drain or a cancelled task can find it in that phase; the close
  # line then names the compaction family, not `response.unknown`.
  test "request caller exit in a compaction's compacting phase names the compaction family in the close line" do
    peer = start_raw_websocket_peer(response_mode: :hold_after_compacting)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{raw_websocket_request(peer.url, self()) | timeouts: @held_timeouts, request_id: Ecto.UUID.generate(), attempt_id: Ecto.UUID.generate()}
    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
    assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms

    for type <- ~w(response.created response.in_progress response.output_item.added response.compaction.compacting) do
      assert_receive {:upstream_websocket_frame, frame}, @detection_timeout_ms
      assert %{"type" => ^type} = CodexPooler.JSON.decode!(frame)
    end

    {_lifecycle, log} =
      with_info_log(fn ->
        assert Task.shutdown(request_task, :brutal_kill) == nil
        assert :closed = wait_for_raw_websocket_connection_closed(1, 200)
        lifecycle_state(session)
      end)

    assert log =~ "upstream websocket request connection closed reason_code=request_caller_down closed_by=pooler close_completed=true"
    assert log =~ "terminal_seen=false last_upstream_event_type=response.compaction last_upstream_event_class=response_event text_frame_count=4"
    refute log =~ "response.unknown"
  end

  test "a caller that exits after the response terminal keeps the upstream reusable without a cancellation close" do
    peer = start_raw_websocket_peer()
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = %{raw_websocket_request(peer.url, self()) | timeouts: @held_timeouts}

    {result, log} =
      with_info_log(fn ->
        caller = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)
        caller_monitor = Process.monitor(caller.pid)
        assert {:ok, %{terminal: "response.completed"}} = Task.await(caller, @message_detection_timeout_ms)
        assert_receive {:DOWN, ^caller_monitor, :process, _pid, :normal}, @message_detection_timeout_ms
        UpstreamWebsocketSession.request(session, request)
      end)

    assert {:ok, %{upstream_websocket_connection: %{generation: 1, reused: true}}} = result
    assert raw_websocket_peer_connection_count(peer) == 1
    refute log =~ "upstream websocket request connection closed"
  end

  test "request caller exit during websocket upgrade closes before payload send and reconnects" do
    peer = start_raw_websocket_peer(upgrade_mode: :hold)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{raw_websocket_request(peer.url, self()) | timeouts: @held_timeouts}

    initial_lifecycle = lifecycle_state(session)
    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_connection, 1}, @message_detection_timeout_ms
    assert Task.shutdown(request_task, :brutal_kill) == nil

    assert :closed = wait_for_raw_websocket_connection_closed(1, 200)
    refute_received {:raw_upstream_websocket_upgrade_payload, 1, _bytes}

    canceled_state = :sys.get_state(session)
    assert lifecycle_from_state(canceled_state) == initial_lifecycle
    refute Map.has_key?(canceled_state, :conn)
    assert canceled_state.reconnect_pending?

    set_raw_websocket_peer_upgrade_mode(peer, :valid)

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert_receive {:raw_upstream_websocket_connection, 2}, @message_detection_timeout_ms
    assert_receive {:upstream_websocket_frame, _frame}, @message_detection_timeout_ms

    generation_one = %{initial_lifecycle | generation: 1}
    assert_connection_metadata(result, generation_one, false, true)
    assert raw_websocket_peer_connection_count(peer) == 2

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  test "request caller exit during TLS connect closes before the connect timeout" do
    peer = start_raw_websocket_peer(connection_mode: :hold_tcp, scheme: "https")
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      raw_websocket_request(peer.url, self())
      | timeouts: %{connect_timeout_ms: 5_000, receive_timeout_ms: 5_000}
    }

    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:raw_upstream_websocket_connection, 1}, @message_detection_timeout_ms
    assert_receive {:raw_upstream_tls_client_hello, 1, bytes} when bytes > 0, @message_detection_timeout_ms
    assert Task.shutdown(request_task, :brutal_kill) == nil

    assert :closed = wait_for_raw_websocket_connection_closed(1, 200)

    canceled_state = :sys.get_state(session)
    refute Map.has_key?(canceled_state, :conn)
    assert canceled_state.reconnect_pending?

    cleanup = stop_raw_websocket_peer(peer)
    assert cleanup.alive_tasks == []
    assert cleanup.client_socket_count == 0
  end

  test "receive timeout invalidates the websocket before the next request" do
    peer = start_raw_websocket_peer(response_mode: :hold)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{
      raw_websocket_request(peer.url, self())
      | timeouts: %{connect_timeout_ms: 1_000, receive_timeout_ms: 100}
    }

    initial_lifecycle = lifecycle_state(session)

    assert {:error,
            %{
              reason: :upstream_websocket_receive_timeout,
              transport_failure: %{
                "termination_source" => "pooler_receive_timeout",
                "pre_visible_output" => true,
                "terminal_seen" => false
              }
            }} = UpstreamWebsocketSession.request(session, request)

    assert_receive {:raw_upstream_websocket_connection, 1}, @message_detection_timeout_ms
    assert_receive {:raw_upstream_websocket_request, 1, 1}, @message_detection_timeout_ms
    assert :closed = wait_for_raw_websocket_connection_closed(1, 200)

    set_raw_websocket_peer_response_mode(peer, :terminal)

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert_receive {:raw_upstream_websocket_connection, 2}, @message_detection_timeout_ms

    generation_two = %{initial_lifecycle | generation: 2}
    assert_connection_metadata(result, generation_two, false, true)
    assert raw_websocket_peer_connection_count(peer) == 2
  end

  test "does not treat response.created as upstream websocket terminal success" do
    parent = self()
    release_ref = make_ref()

    frames =
      Enum.map(
        [
          %{"type" => "response.created", "response" => %{"id" => "resp_ws_created_only"}},
          %{"type" => "response.completed", "response" => %{"id" => "resp_ws_created_only"}}
        ],
        &CodexPooler.JSON.encode!/1
      )

    # response.completed stays behind a frame barrier until the test has seen
    # the turn still open after response.created; a 250 ms push interval let a
    # stalled test find the turn already completed (findings#206 row 206-291).
    upstream =
      start_upstream(FakeUpstream.barrier_websocket_frames(frames, notify: parent, release_ref: release_ref))

    {:ok, session} = UpstreamWebsocketSession.start_link([])

    request = %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: FakeUpstream.url(upstream) <> "/backend-api/codex/responses",
      headers: [{"authorization", "Bearer synthetic-upstream-token"}],
      payload:
        CodexPooler.JSON.encode!(%{
          "model" => "upstream-test-model",
          "input" => [%{"type" => "message", "role" => "user", "content" => "sample"}],
          "stream" => true
        }),
      timeouts: @held_timeouts,
      writer: fn text -> send(parent, {:upstream_websocket_frame, text}) end,
      message_mapper: nil
    }

    request_task = Task.async(fn -> UpstreamWebsocketSession.request(session, request) end)

    assert_receive {:fake_upstream_frame_barrier, 0, _handler, ^release_ref}, @message_detection_timeout_ms
    assert :ok = FakeUpstream.release_frame(upstream, release_ref)
    assert_receive {:fake_upstream_frame_barrier, 1, _handler, ^release_ref}, @message_detection_timeout_ms
    assert_receive {:upstream_websocket_frame, created_frame}, @message_detection_timeout_ms
    assert %{"type" => "response.created"} = CodexPooler.JSON.decode!(created_frame)
    refute Task.yield(request_task, 50)

    assert :ok = FakeUpstream.release_remaining_frames(upstream, release_ref)
    assert {:ok, %{terminal: "response.completed", status: 200}} = Task.await(request_task, @message_detection_timeout_ms)
    assert_receive {:upstream_websocket_frame, completed_frame}, @message_detection_timeout_ms
    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(completed_frame)
  end

  test "returns only bounded retained body while writing every upstream websocket frame" do
    parent = self()

    events =
      [
        %{"type" => "response.created", "response" => %{"id" => "resp_ws_bounded_body"}},
        %{
          "type" => "item/started",
          "item" => %{
            "type" => "sleep",
            "id" => "item_sleep_fixture",
            "duration_ms" => 25
          }
        }
      ] ++
        for index <- 1..240 do
          %{
            "type" => "response.output_text.delta",
            "sequence_number" => index,
            "delta" => String.duplicate("bounded-websocket-retained-body-sentinel", 16)
          }
        end ++
        [
          %{
            "type" => "response.completed",
            "response" => %{
              "id" => "resp_ws_bounded_body",
              "usage" => %{
                "input_tokens" => 1,
                "output_tokens" => 1,
                "total_tokens" => 2
              }
            }
          }
        ]

    upstream = start_upstream(FakeUpstream.sse_stream(events))
    {:ok, session} = UpstreamWebsocketSession.start_link([])

    request = %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: FakeUpstream.url(upstream) <> "/backend-api/codex/responses",
      headers: [{"authorization", "Bearer synthetic-upstream-token"}],
      payload:
        CodexPooler.JSON.encode!(%{
          "model" => "upstream-test-model",
          "input" => [%{"type" => "message", "role" => "user", "content" => "sample"}],
          "stream" => true
        }),
      timeouts: @timeouts,
      writer: fn text -> send(parent, {:upstream_websocket_frame, text}) end,
      message_mapper: nil
    }

    assert {:ok, %{body: retained_body, terminal: "response.completed", status: 200}} =
             UpstreamWebsocketSession.request(session, request)

    written_frames =
      1..length(events)
      |> Enum.map(fn _index ->
        assert_receive {:upstream_websocket_frame, frame}, @message_detection_timeout_ms
        frame
      end)

    assert Enum.map(written_frames, &CodexPooler.JSON.decode!/1) == events

    full_body =
      written_frames
      |> Enum.map(&["data: ", &1, "\n\n"])
      |> IO.iodata_to_binary()

    assert byte_size(retained_body) <= 65_536
    assert byte_size(retained_body) < byte_size(full_body)
    assert String.ends_with?(full_body, retained_body)
  end

  test "retains an early response identity after a large body suffix evicts its frame" do
    response_id = "response-identity-early"

    frames = [
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => response_id}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_text.delta",
        "delta" => String.duplicate("x", 70_000)
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })
    ]

    assert {:ok, %{body: body, response_id: ^response_id}} = request_websocket_frames(frames)
    refute String.contains?(body, response_id)
  end

  @tag :collect_compaction
  test "collects a compaction item that later frames push past the diagnostic retention bound" do
    encrypted_content = "opaque-compaction-result"

    item_frame =
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_item.done",
        "item" => %{"type" => "compaction", "encrypted_content" => encrypted_content}
      })

    # The compact result is authoritative for the collect delivery modes, so it
    # must survive however many frames follow it. 40 * 2 KiB clears the 64 KiB
    # diagnostic retention bound that used to evict the item above.
    filler_frames =
      for index <- 1..40 do
        CodexPooler.JSON.encode!(%{
          "type" => "response.output_text.delta",
          "sequence_number" => index,
          "delta" => String.duplicate("x", 2_048)
        })
      end

    terminal_frame =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_collect_past_retention", "status" => "completed"}
      })

    assert {:ok, %{body: body, terminal: "response.completed"}} =
             request_websocket_frames(
               [item_frame] ++ filler_frames ++ [terminal_frame],
               writer: nil,
               websocket_delivery_mode: :collect_full_history,
               effective_serving_mode: "full",
               payload: full_history_compaction_payload()
             )

    assert {:ok, %{compaction_item: %{"encrypted_content" => ^encrypted_content}}} =
             CompactionResultCollector.collect_websocket_body(body)

    assert byte_size(body) > 65_536
  end

  test "attributes a truncated retained body to its transport and route class" do
    attach_stream_buffer_telemetry()

    frames = [
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_item.done",
        "item" => %{"type" => "compaction", "encrypted_content" => "opaque-compaction-result"}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_text.delta",
        "delta" => String.duplicate("x", 70_000)
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })
    ]

    assert {:ok, _collected} =
             request_websocket_frames(frames,
               writer: nil,
               websocket_delivery_mode: :collect_full_history,
               effective_serving_mode: "full",
               payload: full_history_compaction_payload()
             )

    assert_receive {[:codex_pooler, :gateway, :stream_buffer, :truncated], %{count: 1},
                    %{
                      buffer: "retained_body",
                      transport: "websocket",
                      route_class: "proxy_compact"
                    }}

    assert {:ok, _relayed} = request_websocket_frames(frames)

    assert_receive {[:codex_pooler, :gateway, :stream_buffer, :truncated], %{count: 1},
                    %{
                      buffer: "retained_body",
                      transport: "websocket",
                      route_class: "proxy_websocket"
                    }}
  end

  test "captures nested identities from each allowlisted typed lifecycle or success frame" do
    Enum.each(
      [
        "response.created",
        "response.in_progress",
        "response.queued",
        "response.completed",
        "response.done"
      ],
      fn type ->
        response_id = "response-identity-#{type}"

        frames =
          [
            CodexPooler.JSON.encode!(%{
              "type" => type,
              "response" => %{"id" => "  #{response_id}  ", "status" => "completed"}
            })
          ]
          |> maybe_append_terminal_frame(type)

        assert {:ok, %{response_id: ^response_id}} = request_websocket_frames(frames)
      end
    )
  end

  test "propagates a response.done identity in the successful structured result" do
    response_id = "response-identity-done"

    frame =
      CodexPooler.JSON.encode!(%{
        "type" => "response.done",
        "response" => %{"id" => response_id, "status" => "completed"}
      })

    assert {:ok, %{response_id: ^response_id, terminal: "response.completed"}} =
             request_websocket_frames([frame])
  end

  test "ignores malformed, disallowed, repeated, and conflicting response identities" do
    first_response_id = "response-identity-first"

    frames = [
      ~s({"type":"response.created","id":"typed-top-level-id"}),
      ~s({"type":"response.metadata","response_id":"metadata-response-id"}),
      ~s({"response_id":"typeless-response-id"}),
      ~s({"type":"response.created","response":{"id":"   "}}),
      CodexPooler.JSON.encode!(%{"type" => "response.created", "response" => %{"id" => 1}}),
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => String.duplicate("x", 1_025)}
      }),
      ~s({"type":"response.created","response":{"id":"unterminated"),
      ~s(["not-an-object"]),
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => first_response_id}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.in_progress",
        "response" => %{"id" => first_response_id}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.queued",
        "response" => %{"id" => "response-identity-conflict"}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })
    ]

    assert {:ok, %{response_id: ^first_response_id}} = request_websocket_frames(frames)
  end

  test "captures a typeless whole-response id but omits identities from failures" do
    typeless_id = "response-identity-typeless"
    typeless_frame = CodexPooler.JSON.encode!(%{"id" => "  #{typeless_id}  "})

    assert {:ok, %{response_id: ^typeless_id, terminal: "response.completed"}} =
             request_websocket_frames([typeless_frame])

    created =
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => "response-identity-failure"}
      })

    upstream =
      start_upstream(FakeUpstream.websocket_sse_then_close([CodexPooler.JSON.decode!(created)]))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:error, failure} =
             UpstreamWebsocketSession.request(
               session,
               websocket_request(FakeUpstream.url(upstream))
             )

    refute Map.has_key?(failure, :response_id)
  end

  test "omits a captured identity from failed and incomplete terminal results" do
    Enum.each(
      [
        {"response.failed", "failed"},
        {"response.incomplete", "incomplete"}
      ],
      fn {type, status} ->
        frames = [
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{"id" => "response-identity-semantic-#{status}"}
          }),
          CodexPooler.JSON.encode!(%{
            "type" => type,
            "response" => %{"status" => status}
          })
        ]

        assert {:ok, result} = request_websocket_frames(frames)
        assert result.terminal == type
        refute Map.has_key?(result, :response_id)
      end
    )
  end

  test "captures the raw lifecycle identity when the mapped frame strips its response object" do
    response_id = "response-identity-raw"

    mapper = fn text ->
      case CodexPooler.JSON.decode!(text) do
        %{"type" => "response.created"} -> ~s({"type":"response.created"})
        _frame -> text
      end
    end

    frames = [
      CodexPooler.JSON.encode!(%{
        "type" => "response.created",
        "response" => %{"id" => response_id}
      }),
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })
    ]

    assert {:ok, %{body: body, response_id: ^response_id}} =
             request_websocket_frames(frames, message_mapper: mapper)

    refute String.contains?(body, response_id)
  end

  test "completes without a response identity when no valid identity was captured" do
    frame =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })

    assert {:ok, %{terminal: "response.completed"} = result} = request_websocket_frames([frame])
    refute Map.has_key?(result, :response_id)
  end

  test "non-101 websocket upgrade failure preserves the leaf reason and drops the body" do
    upstream =
      start_upstream(
        FakeUpstream.websocket_upgrade_error(
          %{
            "error" => %{
              "code" => "upgrade_rejected",
              "message" => "upgrade body sentinel"
            }
          },
          status: 403,
          headers: [{"x-upstream-status", "upgrade-denied-sentinel"}]
        )
      )

    parent = self()

    request = %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: FakeUpstream.url(upstream) <> "/backend-api/codex/responses",
      headers: [{"authorization", "Bearer synthetic-upstream-token"}],
      payload: "{}",
      timeouts: @timeouts,
      writer: fn frame -> send(parent, {:failed_upgrade_frame, frame}) end,
      message_mapper: nil,
      native_codex_response_control: %TurnSnapshot{models_etag: "upgrade-etag"}
    }

    result = UpstreamWebsocketSession.request_once(request)

    assert {:error,
            %{
              body: "",
              headers: [],
              reason: {:websocket_upgrade_failed, 403, reason_headers},
              websocket_frame_headers: %{}
            }} = result

    assert [
             {"date", _},
             {"content-length", _},
             {"vary", _},
             {"cache-control", _},
             {"x-upstream-status", "upgrade-denied-sentinel"},
             {"content-type", _}
           ] = reason_headers

    refute inspect({reason_headers, result}) =~ "upgrade body sentinel"
    refute_received {:failed_upgrade_frame, _frame}
  end

  @tag :continuation_generation_boundary
  test "marked continuation forwards unchanged on a reused connection" do
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = websocket_request(FakeUpstream.url(upstream))
    marked_request = %{request | connection_bound_continuation?: true}

    assert {:ok, _warmup} = UpstreamWebsocketSession.request(session, request)
    assert {:ok, result} = UpstreamWebsocketSession.request(session, marked_request)

    assert result.upstream_websocket_connection.reused
    refute result.upstream_websocket_connection.reconnected
    assert [warmup_request, continuation_request] = FakeUpstream.requests(upstream)
    assert continuation_request.body == marked_request.payload
    assert warmup_request.websocket_connection_id == continuation_request.websocket_connection_id
    assert :ok = FakeUpstream.verify!(upstream)
  end

  # Only a Lite continuation on a context whose last completed response on the
  # connection was served in Full is refused (findings#232 rows 232-210 and
  # 232-273): an unknown mode, the same mode, or a Full continuation after Lite
  # (a replay kept in Lite, then a Full turn) is sent.
  for {previous_mode, continuation_mode, sent?} <- [{nil, "lite", true}, {"lite", "lite", true}, {"full", "full", true}, {"lite", "full", true}, {"full", "lite", false}] do
    @tag :continuation_generation_boundary
    test "marked continuation in #{continuation_mode} after a #{previous_mode || "mode-less"} response on a reused connection is #{if sent?, do: "sent", else: "refused"}" do
      turns = if unquote(sent?), do: 2, else: 1

      upstream =
        start_upstream(
          # provenance: synthetic_adversarial
          FakeUpstream.strict_sequence(List.duplicate(strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1), turns))
        )

      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)

      request = websocket_request(FakeUpstream.url(upstream))
      assert {:ok, _first} = UpstreamWebsocketSession.request(session, %{request | effective_serving_mode: unquote(previous_mode)})
      assert {:ok, result} = UpstreamWebsocketSession.request(session, %{request | connection_bound_continuation?: true, effective_serving_mode: unquote(continuation_mode)})

      assert result.upstream_websocket_connection.reused
      assert length(FakeUpstream.requests(upstream)) == turns

      if unquote(sent?) do
        refute Map.has_key?(result, :transport_failure)
      else
        assert result.transport_failure["reason"] == "previous_response_serving_mode_mismatch"
        assert result.upstream_error_param == "previous_response_id"
      end

      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  @tag :collect_compaction
  test "full-history collection rejects an anchor on a fresh connection without send" do
    upstream = start_upstream(websocket_success_without_id())
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = websocket_request(FakeUpstream.url(upstream))

    request = %{
      request
      | payload:
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "previous_response_id" => "resp_old",
            "input" => [
              %{"type" => "message", "role" => "user", "content" => "synthetic"},
              %{"type" => "compaction_trigger"}
            ]
          }),
        writer: nil,
        websocket_delivery_mode: :collect_full_history,
        effective_serving_mode: "full"
    }

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert result.terminal == "error"
    assert FakeUpstream.count(upstream) == 0
  end

  @tag :collect_compaction
  test "fresh full-history collection opens one connection and keeps anchored collection fenced" do
    upstream = start_upstream(websocket_success_without_id())
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    request = websocket_request(FakeUpstream.url(upstream))

    request = %{
      request
      | payload:
          CodexPooler.JSON.encode!(%{
            "type" => "response.create",
            "input" => [
              %{"type" => "message", "role" => "user", "content" => "synthetic"},
              %{"type" => "compaction_trigger"}
            ]
          }),
        writer: nil,
        websocket_delivery_mode: :collect_full_history,
        effective_serving_mode: "full"
    }

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert result.terminal == "response.completed"
    assert FakeUpstream.count(upstream) == 1
    assert result.upstream_websocket_connection.reused == false
  end

  @tag :collect_compaction
  test "collect compaction retains frames without a writer on a reused matching-mode connection" do
    item =
      CodexPooler.JSON.encode!(%{
        "type" => "response.output_item.done",
        "item" => %{"type" => "compaction", "encrypted_content" => "opaque-compact"}
      })

    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"id" => "resp_collect_matching", "status" => "completed"}
      })

    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(FakeUpstream.websocket_text_frames([item, terminal]),
            websocket_connection_ordinal: 1
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = websocket_request(FakeUpstream.url(upstream))
    warmup = struct(request, effective_serving_mode: "full")

    collect =
      struct(request,
        writer: nil,
        websocket_delivery_mode: :collect_compaction,
        effective_serving_mode: "full"
      )

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, warmup)

    assert {:ok, result} = UpstreamWebsocketSession.request(session, collect)
    assert result.upstream_websocket_connection.reused
    assert result.body == "data: #{item}\n\ndata: #{terminal}\n\n"

    assert [warmup_request, collect_request] = FakeUpstream.requests(upstream)
    assert warmup_request.websocket_connection_id == collect_request.websocket_connection_id
    assert collect_request.body == collect.payload
    assert :ok = FakeUpstream.verify!(upstream)
  end

  for {failure_mode, phase, source} <- [
        {:transport_close, "receive", "mint_transport_error"},
        {:peer_close, "upstream_close", "peer_close_frame"},
        {:unexpected_binary, "unexpected_frame", "unexpected_binary_frame"}
      ] do
    @tag :compaction_connection_recovery
    test "client-authored full-history retry reconnects after collected #{failure_mode}" do
      peer = start_raw_websocket_peer()
      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)

      request = ordinary_request(raw_websocket_request(peer.url, self()))

      assert {:ok, %{terminal: "response.completed"}} =
               UpstreamWebsocketSession.request(session, request)

      Agent.update(peer.state, &%{&1 | response_mode: unquote(failure_mode)})

      payload = %{
        "type" => "response.create",
        "previous_response_id" => "resp_raw_ws_1_1",
        "input" => [
          %{"type" => "message", "role" => "user", "content" => "synthetic"},
          %{"type" => "compaction_trigger"}
        ]
      }

      collect = %{
        request
        | payload: CodexPooler.JSON.encode!(payload),
          writer: nil,
          websocket_delivery_mode: :collect_compaction
      }

      assert {:error, failure} = UpstreamWebsocketSession.request(session, collect)
      assert failure.transport_failure["phase"] == unquote(phase)
      assert failure.transport_failure["termination_source"] == unquote(source)
      assert failure.transport_failure["terminal_seen"] == false
      assert Agent.get(peer.state, & &1.connection_count) == 1
      assert_receive {:raw_upstream_websocket_request, 1, 2}, @detection_timeout_ms

      Agent.update(peer.state, &%{&1 | response_mode: :terminal})

      retry = %{
        collect
        | payload: payload |> Map.delete("previous_response_id") |> CodexPooler.JSON.encode!(),
          websocket_delivery_mode: :collect_full_history
      }

      assert {:ok, %{terminal: "response.completed"} = result} =
               UpstreamWebsocketSession.request(session, retry)

      refute result.upstream_websocket_connection.reused
      refute result.upstream_websocket_connection.reconnected
      assert Agent.get(peer.state, & &1.connection_count) == 2
      assert lifecycle_state(session).generation == 2
      assert_receive {:raw_upstream_websocket_request, 2, 1}, @detection_timeout_ms
      refute_receive {:raw_upstream_websocket_request, 1, 3}
      refute_receive {:raw_upstream_websocket_request, 2, 2}
    end
  end

  @tag :collect_compaction
  test "collect compaction rejects fresh mode-mismatched and invalidated connections without send or reconnect" do
    # Strict finite scenario: only the warmup reaches the upstream; every
    # guarded collection must send nothing and open no connection.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1)
        ])
      )

    request = websocket_request(FakeUpstream.url(upstream))

    {:ok, fresh_session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(fresh_session) end)
    fresh_lifecycle = lifecycle_state(fresh_session)

    fresh_collect =
      struct(request,
        writer: nil,
        websocket_delivery_mode: :collect_compaction,
        effective_serving_mode: "full"
      )

    assert_collect_guard_result(
      UpstreamWebsocketSession.request(fresh_session, fresh_collect),
      :fresh
    )

    assert FakeUpstream.requests(upstream) == []
    assert FakeUpstream.websocket_connection_count(upstream) == 0
    assert_disconnected_lifecycle(fresh_session, fresh_lifecycle)

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, _warmup} =
             UpstreamWebsocketSession.request(
               session,
               struct(request, effective_serving_mode: "full")
             )

    lite_collect =
      struct(request,
        writer: nil,
        websocket_delivery_mode: :collect_compaction,
        effective_serving_mode: "lite"
      )

    assert_collect_guard_result(
      UpstreamWebsocketSession.request(session, lite_collect),
      :reused
    )

    assert [_warmup_request] = FakeUpstream.requests(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1

    assert :ok = UpstreamWebsocketSession.invalidate_connection(session)

    assert_collect_guard_result(
      UpstreamWebsocketSession.request(session, fresh_collect),
      :reconnected
    )

    assert [_warmup_request] = FakeUpstream.requests(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :collect_compaction
  test "collect compaction does not reconnect after a preterminal close" do
    # Strict finite scenario: the collection rides the warmup connection and
    # the preterminal close must not be followed by a reconnect send.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(FakeUpstream.websocket_sse_then_close([]),
            websocket_connection_ordinal: 1
          )
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = websocket_request(FakeUpstream.url(upstream))

    assert {:ok, _warmup} =
             UpstreamWebsocketSession.request(
               session,
               struct(request, effective_serving_mode: "full")
             )

    collect =
      struct(request,
        writer: nil,
        websocket_delivery_mode: :collect_compaction,
        effective_serving_mode: "full"
      )

    assert {:error, %{reason: :upstream_websocket_closed_before_terminal}} =
             UpstreamWebsocketSession.request(session, collect)

    assert [_warmup_request, collect_request] = FakeUpstream.requests(upstream)
    assert collect_request.body == collect.payload
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :continuation_generation_boundary
  test "public marked continuation on a replacement key refuses before acquisition and leaves the producing connection intact" do
    # Strict finite scenario: the guarded continuation sends nothing, and the
    # later full request must open the replacement connection.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    warmup_request = %{websocket_request(FakeUpstream.url(upstream)) | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1}
    replacement_request = %{warmup_request | url: warmup_request.url <> "?scope=replacement"}

    assert {:ok, _warmup} = UpstreamWebsocketSession.request(session, warmup_request)

    assert_public_guard_terminal(
      session,
      %{replacement_request | connection_bound_continuation?: true},
      :replacement_guard,
      :fresh
    )

    assert [_warmup] = FakeUpstream.requests(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1

    assert {:ok, later_result} =
             UpstreamWebsocketSession.request(session, replacement_request)

    refute later_result.upstream_websocket_connection.reused
    assert [warmup, later_full_request] = FakeUpstream.requests(upstream)
    assert warmup.websocket_connection_id != later_full_request.websocket_connection_id
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :continuation_generation_boundary
  test "repeated public marked continuations after invalidation refuse before acquisition until an unanchored request" do
    # Strict finite scenario: the guarded continuation sends nothing after
    # invalidation, and the later request must open the reconnect connection.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = %{websocket_request(FakeUpstream.url(upstream)) | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1}
    assert {:ok, _warmup} = UpstreamWebsocketSession.request(session, request)
    assert :ok = UpstreamWebsocketSession.invalidate_connection(session)

    assert_public_guard_terminal(
      session,
      %{request | connection_bound_continuation?: true},
      :invalidation_guard,
      :reconnected
    )

    assert [_warmup] = FakeUpstream.requests(upstream)

    assert_public_guard_terminal(
      session,
      %{request | connection_bound_continuation?: true},
      :second_invalidation_guard,
      :reconnected
    )

    assert [_warmup] = FakeUpstream.requests(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert {:ok, %{generation: nil}} = UpstreamWebsocketSession.live_connection(session)

    assert {:ok, later_result} = UpstreamWebsocketSession.request(session, request)
    refute later_result.upstream_websocket_connection.reused
    assert later_result.upstream_websocket_connection.reconnected
    assert length(FakeUpstream.requests(upstream)) == 2
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :continuation_generation_boundary
  test "ambiguous marked continuation close requires a later explicit request" do
    # Strict finite scenario: the marked continuation rides the warmup
    # connection, its ambiguous close triggers no reconnect send, and only the
    # later explicit request opens the replacement connection.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1),
          strict_websocket_turn(FakeUpstream.websocket_sse_then_close([]),
            websocket_connection_ordinal: 1
          ),
          strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 2)
        ])
      )

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request = websocket_request(FakeUpstream.url(upstream))
    assert {:ok, _warmup} = UpstreamWebsocketSession.request(session, request)

    assert {:error, failure} =
             UpstreamWebsocketSession.request(
               session,
               %{request | connection_bound_continuation?: true}
             )

    assert failure.reason == :upstream_websocket_closed_before_terminal
    assert failure.transport_failure["upstream_committed"] == true

    assert [warmup, continuation] = FakeUpstream.requests(upstream)
    assert warmup.websocket_connection_id == continuation.websocket_connection_id

    assert {:ok, later_result} = UpstreamWebsocketSession.request(session, request)
    refute later_result.upstream_websocket_connection.reconnected

    assert [_warmup, continuation, later_full_request] = FakeUpstream.requests(upstream)
    assert later_full_request.websocket_connection_id != continuation.websocket_connection_id
    assert FakeUpstream.websocket_connection_count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :continuation_generation_boundary
  test "native fresh continuation acquires a replacement without sending and reuses it for explicit full retry" do
    init_ref = make_ref()

    # provenance: synthetic_adversarial
    mode = FakeUpstream.strict_sequence([strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1)])
    upstream = start_upstream(FakeUpstream.websocket_init_barrier(mode, notify: self(), release_ref: init_ref))

    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    parent = self()

    request = %{
      websocket_request(FakeUpstream.url(upstream))
      | native_codex_response_control: %TurnSnapshot{models_etag: "native-guard-etag"},
        writer: fn frame -> send(parent, {:native_guard_frame, frame}) end
    }

    assert {:ok, result} = UpstreamWebsocketSession.request(session, %{request | connection_bound_continuation?: true})
    assert result.upstream_error_code == "previous_response_not_found"
    assert result.transport_failure == expected_guard_metadata(:fresh)
    assert_receive {:native_guard_frame, metadata}, @message_detection_timeout_ms
    assert %{"type" => "codex.response.metadata"} = CodexPooler.JSON.decode!(metadata)
    terminal = native_retry_terminal()
    assert_receive {:native_guard_frame, ^terminal}, @message_detection_timeout_ms
    refute_received {:native_guard_frame, _extra_frame}
    assert_receive {:fake_upstream_websocket_barrier, :before_init, websocket_pid, ^init_ref}, @message_detection_timeout_ms
    on_exit(fn -> send(websocket_pid, {:fake_upstream_release_websocket, init_ref}) end)
    # The client accepts the upgrade before the server's WebSock init records
    # it. Keep that ordering deterministic and wait for the server's receipt.
    assert FakeUpstream.requests(upstream) == []
    assert FakeUpstream.websocket_connection_count(upstream) == 0
    assert {:ok, %{generation: generation}} = UpstreamWebsocketSession.live_connection(session)
    assert is_integer(generation)

    FakeUpstream.set_mode(upstream, mode)
    send(websocket_pid, {:fake_upstream_release_websocket, init_ref})
    assert_receive {:fake_upstream_websocket_initialized, ^websocket_pid, ^init_ref}, @message_detection_timeout_ms
    assert FakeUpstream.websocket_connection_count(upstream) == 1

    assert {:ok, result} = UpstreamWebsocketSession.request(session, request)
    assert result.upstream_websocket_connection.reused
    assert [_full_retry] = FakeUpstream.requests(upstream)
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :continuation_generation_boundary
  test "public request_once writes one refusal terminal without sending marked continuation bytes" do
    upstream = start_upstream(websocket_success_without_id())
    parent = self()

    request =
      FakeUpstream.url(upstream)
      |> websocket_request()
      |> Map.put(:message_mapper, &StreamProtocol.normalize_public_openai_responses_json_message/1)
      |> Map.put(:connection_bound_continuation?, true)
      |> Map.put(:writer, fn frame -> send(parent, {:guard_frame, :request_once_guard, frame}) end)

    assert_public_guard_result(
      UpstreamWebsocketSession.request_once(request),
      :request_once_guard,
      :fresh
    )

    # Synchronous admission refuses before acquisition, not merely before send.
    assert FakeUpstream.requests(upstream) == []
    assert FakeUpstream.websocket_connection_count(upstream) == 0
  end

  # What a request reports when the peer ends the connection under it: an orderly close, a reset or a broken pipe.
  @peer_ended_connection_reasons [:closed, :econnreset, :epipe]

  @tag :fake_upstream_lifecycle_regression
  test "owner shutdown keeps FakeUpstream state alive through websocket initialization" do
    parent = self()
    release_ref = make_ref()

    {owner, owner_monitor} =
      spawn_monitor(fn ->
        {:ok, upstream} =
          FakeUpstream.start_link(
            FakeUpstream.websocket_init_barrier(websocket_success_without_id(),
              notify: parent,
              release_ref: release_ref
            )
          )

        send(parent, {:fake_upstream_started, self(), upstream})

        receive do
          :stop_fake_upstream_owner -> exit(:shutdown)
        end
      end)

    # The owner is not linked to the test, so a failure before the stop below would leave the fake running.
    on_exit(fn ->
      if Process.alive?(owner), do: send(owner, :stop_fake_upstream_owner)
    end)

    assert_receive {:fake_upstream_started, ^owner, upstream}, @message_detection_timeout_ms
    supervisor_monitor = Process.monitor(upstream.supervisor)

    request_task =
      Task.async(fn ->
        request = websocket_request(FakeUpstream.url(upstream))

        UpstreamWebsocketSession.request_once(request)
      end)

    assert_receive {:fake_upstream_websocket_barrier, :before_init, websocket_pid, ^release_ref},
                   @message_detection_timeout_ms

    send(owner, :stop_fake_upstream_owner)
    assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :shutdown}, @message_detection_timeout_ms
    assert Process.alive?(upstream.pid)
    FakeUpstream.set_mode(upstream, websocket_success_without_id())
    send(websocket_pid, {:fake_upstream_release_websocket, release_ref})

    assert_receive {:fake_upstream_websocket_initialized, ^websocket_pid, ^release_ref}, @message_detection_timeout_ms
    assert_receive {:DOWN, ^supervisor_monitor, :process, _, :shutdown}, @message_detection_timeout_ms

    # Nothing orders the request task against the fake's shutdown, so its outcome depends on how far it got: it was
    # answered before the connection closed, or it decoded the close (a close frame in the same read as the upgrade
    # response is decoded behind the 101 and fails the request before its payload is written), or its reads lagged
    # behind the whole shutdown and the end of the connection reached it before a close frame it had read: before its
    # send (the send found it closed) or after it (the receive saw it). A node shared with other suites produced the
    # send-phase one (findings#303 row 303-7, Drone 1809).
    case Task.await(request_task, @message_detection_timeout_ms) do
      {:ok, %{terminal: "response.completed", status: 200}} -> :ok
      {:error, %{reason: :upstream_websocket_closed_before_terminal}} -> :ok
      {:error, %{reason: %Mint.TransportError{reason: reason}, transport_failure: %{"phase" => "send_payload", "termination_source" => "payload_send_error", "terminal_seen" => false, "text_frame_count" => 0}}} when reason in @peer_ended_connection_reasons -> :ok
      {:error, %{reason: %Mint.TransportError{reason: reason}, transport_failure: %{"phase" => "receive", "termination_source" => "mint_transport_error", "terminal_seen" => false, "text_frame_count" => 0}}} when reason in @peer_ended_connection_reasons -> :ok
    end
  end

  @tag :fake_upstream_lifecycle_regression
  test "top-level FakeUpstream server failure terminates its lifecycle without replacement" do
    parent = self()

    {owner, owner_monitor} =
      spawn_monitor(fn ->
        {:ok, upstream} = FakeUpstream.start_link(websocket_success_without_id())
        send(parent, {:fake_upstream_started, self(), upstream})

        receive do
          :stop_fake_upstream_owner -> FakeUpstream.stop(upstream)
        end
      end)

    on_exit(fn ->
      if Process.alive?(owner), do: send(owner, :stop_fake_upstream_owner)
    end)

    assert_receive {:fake_upstream_started, ^owner, upstream}, @message_detection_timeout_ms
    server_monitor = Process.monitor(upstream.server)
    supervisor_monitor = Process.monitor(upstream.supervisor)
    state_monitor = Process.monitor(upstream.pid)

    capture_log(fn ->
      Supervisor.stop(upstream.server, :synthetic_failure)

      assert_receive {:DOWN, ^server_monitor, :process, _, :synthetic_failure}, @message_detection_timeout_ms
      assert_receive {:DOWN, ^supervisor_monitor, :process, _, :shutdown}, @message_detection_timeout_ms
      assert_receive {:DOWN, ^state_monitor, :process, _, :shutdown}, @message_detection_timeout_ms
      assert_receive {:DOWN, ^owner_monitor, :process, ^owner, :shutdown}, @message_detection_timeout_ms
    end)

    assert {:error, %{body: "", reason: %Mint.TransportError{reason: :econnrefused}}} =
             UpstreamWebsocketSession.request_once(websocket_request(FakeUpstream.url(upstream)))
  end

  test "public owner repairs malformed failed envelopes before terminal classification" do
    for response <- [:absent, nil, "scalar", ["list"]] do
      terminal = %{"type" => "response.failed"}
      terminal = if response == :absent, do: terminal, else: Map.put(terminal, "response", response)
      upstream = start_upstream(FakeUpstream.strict_sequence([FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(terminal)])]))
      {:ok, session} = UpstreamWebsocketSession.start_link([])
      on_exit(fn -> UpstreamWebsocketSession.close(session) end)
      parent = self()
      label = make_ref()
      request = %{websocket_request(FakeUpstream.url(upstream)) | message_mapper: &StreamProtocol.normalize_public_openai_responses_json_message/1, writer: fn frame -> send(parent, {:malformed_failed_frame, label, frame}) end}
      assert {:ok, %{terminal: "response.failed"}} = UpstreamWebsocketSession.request(session, request)
      assert_receive {:malformed_failed_frame, ^label, frame}, @message_detection_timeout_ms
      assert %{"type" => "response.failed", "response" => %{"status" => "failed", "error" => %{"code" => "upstream_error", "type" => "server_error"}}} = CodexPooler.JSON.decode!(frame)
      refute_received {:malformed_failed_frame, ^label, _extra}
      assert Process.alive?(session)
      assert length(FakeUpstream.requests(upstream)) == 1
      assert :ok = FakeUpstream.verify!(upstream)
      IO.puts("MALFORMED_OWNER source_shape=#{if response == :absent, do: "absent", else: if(is_nil(response), do: "nil", else: if(is_binary(response), do: "scalar", else: "list"))} terminal=response.failed provider_requests=1 owner_alive=true")
      assert :ok = UpstreamWebsocketSession.close(session)
    end
  end

  defp assert_public_guard_terminal(session, request, label, connection_use) do
    parent = self()
    request = %{request | writer: fn frame -> send(parent, {:guard_frame, label, frame}) end}
    assert_public_guard_result(UpstreamWebsocketSession.request(session, request), label, connection_use)
  end

  defp assert_public_guard_result(result, label, connection_use) do
    assert {:ok, %{terminal: "error", upstream_error_code: "previous_response_not_found", transport_failure: transport_failure, upstream_websocket_connection: connection}} = result
    assert transport_failure == expected_guard_metadata(connection_use)
    refute connection.reused
    assert connection.reconnected == (connection_use == :reconnected)
    assert_receive {:guard_frame, ^label, terminal}, @message_detection_timeout_ms
    assert %{"type" => "error", "status" => 400, "error" => %{"type" => "invalid_request_error", "message" => "Invalid `previous_response_id`."} = error} = CodexPooler.JSON.decode!(terminal)
    refute Map.has_key?(error, "code")
    refute_received {:guard_frame, ^label, _extra_terminal}
  end

  for {connection_use, reason} <- [fresh: "previous_response_generation_mismatch", reconnected: "previous_response_generation_mismatch", reused: "previous_response_serving_mode_mismatch"] do
    defp expected_guard_metadata(unquote(connection_use)) do
      %{
        "connection_use" => unquote(Atom.to_string(connection_use)),
        "phase" => "send_payload",
        "pre_visible_output" => true,
        "reason" => unquote(reason),
        "reason_class" => unquote(reason),
        "termination_source" => "continuation_generation_guard",
        "terminal_seen" => false,
        "text_frame_count" => 0,
        "upstream_committed" => false
      }
    end
  end

  defp native_retry_terminal do
    CodexPooler.JSON.encode!(%{
      "type" => "error",
      "status" => 400,
      "error" => %{
        "type" => "invalid_request_error",
        "code" => "previous_response_not_found",
        "message" => "Previous response was not found. Retrying the full request."
      }
    })
  end

  defp assert_collect_guard_result(result, connection_use) do
    terminal = native_retry_terminal()

    assert {:ok,
            %{
              body: "data: " <> ^terminal <> "\n\n",
              terminal: "error",
              status: 200,
              upstream_error_code: "previous_response_not_found",
              upstream_error_param: "previous_response_id",
              transport_failure: transport_failure,
              upstream_websocket_connection: connection
            }} = result

    assert transport_failure ==
             expected_guard_metadata(connection_use)

    assert connection.reused == (connection_use == :reused)
    assert connection.reconnected == (connection_use == :reconnected)
  end

  defp websocket_success_without_id do
    FakeUpstream.websocket_text_frames([
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{"status" => "completed"}
      })
    ])
  end

  defp websocket_success(response_id) do
    FakeUpstream.json_response(%{"id" => response_id, "object" => "response"})
  end

  defp strict_websocket_response(response_id, connection_ordinal) do
    FakeUpstream.expect_request(
      method: "WEBSOCKET",
      path: "/backend-api/codex/responses",
      websocket_connection_ordinal: connection_ordinal,
      json: [valid: true, equals: %{"type" => "response.create"}],
      respond:
        FakeUpstream.websocket_text_frames([
          CodexPooler.JSON.encode!(%{"id" => response_id, "object" => "response"})
        ])
    )
  end

  defp strict_websocket_turn(respond, expectations \\ []) do
    FakeUpstream.expect_request(
      [method: "WEBSOCKET", path: "/backend-api/codex/responses", json: [valid: true]]
      |> Keyword.merge(expectations)
      |> Keyword.put(:respond, respond)
    )
  end

  defp strict_websocket_success(response_id, expectations \\ []) do
    strict_websocket_turn(
      FakeUpstream.websocket_text_frames([
        CodexPooler.JSON.encode!(%{"id" => response_id, "object" => "response"})
      ]),
      expectations
    )
  end

  defp request_websocket_frames(frames, request_opts \\ []) do
    upstream = start_upstream(FakeUpstream.websocket_text_frames(frames))
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    request =
      request_opts
      |> Enum.into(%{})
      |> then(&struct(websocket_request(FakeUpstream.url(upstream)), &1))

    UpstreamWebsocketSession.request(session, request)
  end

  defp assert_unsteered_native_lane_error!(delivery, surface) do
    error = %{"type" => "error", "status" => 400, "error" => %{"type" => "invalid_request_error", "code" => "unsupported_native_inflight_message", "message" => "synthetic ordinary request refusal"}}
    refused = FakeUpstream.websocket_sse_then_close([error], code: 1000, reason: "")
    warmup = if delivery == :collect_compaction, do: [strict_websocket_turn(websocket_success_without_id(), websocket_connection_ordinal: 1)], else: []
    # provenance: synthetic_adversarial
    upstream = start_upstream(FakeUpstream.strict_sequence(warmup ++ [strict_websocket_turn(refused, websocket_connection_ordinal: 1)]))
    session = start_supervised!(Supervisor.child_spec({UpstreamWebsocketSession, []}, restart: :temporary))
    monitor = Process.monitor(session)
    parent = self()
    request = %{websocket_request(FakeUpstream.url(upstream), @held_timeouts) | payload: CodexPooler.JSON.encode!(%{"type" => "response.create"})}

    if delivery == :collect_compaction do
      warmup_request = CodexPooler.ProviderCreditsDispatchSupport.wire_request!(%{request | effective_serving_mode: "full"})
      assert {:ok, %{terminal: "response.completed"}} = UpstreamWebsocketSession.request(session, warmup_request)
    end

    mapper =
      case surface do
        :public -> &StreamProtocol.normalize_public_openai_responses_json_message/1
        :native -> &StreamProtocol.canonicalize_native_codex_responses_json_message/1
        :unmapped -> nil
      end

    writer = if delivery == :relay, do: fn frame, discriminator -> send(parent, {:ordinary_refusal_frame, frame, discriminator.terminal}) end
    payload = if delivery == :collect_full_history, do: full_history_compaction_payload(), else: request.payload
    request = %{request | websocket_delivery_mode: delivery, effective_serving_mode: "full", message_mapper: mapper, writer: writer, payload: payload}
    request = CodexPooler.ProviderCreditsDispatchSupport.wire_request!(request)
    assert is_nil(request.native_response_steering)

    assert {:ok, %{terminal: "error", status: 200, upstream_error_code: "unsupported_native_inflight_message"} = result} = UpstreamWebsocketSession.request(session, request)
    assert result.provider_credits_admission.capacity_basis == :windowless_provider_permission
    assert result.body == "data: #{CodexPooler.JSON.encode!(error)}\n\n"
    refute Map.has_key?(result, :native_response_steering_finalized)

    if delivery == :relay do
      assert_receive {:ordinary_refusal_frame, frame, "error"}, @message_detection_timeout_ms
      assert CodexPooler.JSON.decode!(frame) == error
      refute_received {:ordinary_refusal_frame, _frame, _terminal}
    else
      refute_received {:ordinary_refusal_frame, _frame, _terminal}
    end

    assert Process.alive?(session)
    state = :sys.get_state(session)
    refute Map.has_key?(state, :conn)
    refute Map.has_key?(state, :native_response_steering_receive)
    assert FakeUpstream.physical_counts(upstream).websocket_generation == 1 + length(warmup)
    assert FakeUpstream.physical_counts(upstream).http_generation == 0
    assert FakeUpstream.websocket_steers(upstream) == []
    assert :ok = FakeUpstream.verify!(upstream)
    assert :ok = UpstreamWebsocketSession.close(session)
    assert_receive {:DOWN, ^monitor, :process, ^session, :normal}, @message_detection_timeout_ms
  end

  defp maybe_append_terminal_frame(frames, type)
       when type in ["response.completed", "response.done"],
       do: frames

  defp maybe_append_terminal_frame(frames, _type) do
    frames ++
      [
        CodexPooler.JSON.encode!(%{
          "type" => "response.completed",
          "response" => %{"status" => "completed"}
        })
      ]
  end

  defp websocket_request(base_url, timeouts \\ @timeouts) do
    url =
      if String.ends_with?(base_url, "/backend-api/codex/responses") do
        base_url
      else
        base_url <> "/backend-api/codex/responses"
      end

    %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: url,
      headers: [],
      payload: "{}",
      timeouts: timeouts,
      writer: fn _text -> :ok end,
      message_mapper: nil
    }
  end

  defp attach_stream_buffer_telemetry do
    handler_id = {__MODULE__, self(), System.unique_integer([:positive])}
    parent = self()

    :telemetry.attach(
      handler_id,
      [:codex_pooler, :gateway, :stream_buffer, :truncated],
      fn event, measurements, metadata, _config ->
        send(parent, {event, measurements, metadata})
      end,
      :ok
    )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  defp full_history_compaction_payload do
    CodexPooler.JSON.encode!(%{
      "type" => "response.create",
      "input" => [
        %{"type" => "message", "role" => "user", "content" => "synthetic"},
        %{"type" => "compaction_trigger"}
      ]
    })
  end

  defp generation_request(base_url, timeouts \\ @timeouts) do
    %{
      websocket_request(base_url, timeouts)
      | payload: CodexPooler.JSON.encode!(%{"type" => "response.create"})
    }
  end

  defp generation_request_counts(upstream) do
    upstream
    |> FakeUpstream.requests()
    |> Enum.filter(&match?(%{"type" => "response.create"}, &1.json))
    |> Enum.frequencies_by(& &1.websocket_connection_id)
  end

  defp connection_limit_terminal(:top_level) do
    CodexPooler.JSON.encode!(%{
      "type" => "error",
      "status" => 400,
      "code" => "websocket_connection_limit_reached"
    })
  end

  defp connection_limit_terminal(:nested) do
    CodexPooler.JSON.encode!(%{
      "type" => "error",
      "status" => 400,
      "error" => %{"code" => "websocket_connection_limit_reached"}
    })
  end

  defp websocket_connection_pid(upstream, connection_id) do
    upstream.pid
    |> :sys.get_state()
    |> Map.fetch!(:websocket_pids_by_connection)
    |> Map.fetch!(connection_id)
  end

  defp metadata_event(frame) do
    assert %{"type" => "codex.response.metadata", "headers" => headers} =
             CodexPooler.JSON.decode!(frame)

    headers
  end

  defp lifecycle_state(session) do
    session
    |> :sys.get_state()
    |> lifecycle_from_state()
  end

  defp ordinary_request(%Request{} = request) do
    payload =
      request.payload |> CodexPooler.JSON.decode!() |> Map.put_new("model", "upstream-test-model")

    %{
      request
      | payload: CodexPooler.JSON.encode!(payload),
        request_id: Ecto.UUID.generate(),
        attempt_id: Ecto.UUID.generate(),
        effective_serving_mode: "full"
    }
  end

  defp direct_admission_binding(lifecycle, ordinary_receipt) do
    %{
      direct_admission_binding(lifecycle)
      | previous_response_digest: ordinary_receipt.response_digest
    }
  end

  defp direct_admission_binding(%{lifecycle_id: lifecycle_id, generation: generation}) do
    %Binding{
      semantic_turn_key: :crypto.hash(:sha256, "semantic-turn"),
      window_digest: :crypto.hash(:sha256, "window"),
      context_digest: :crypto.hash(:sha256, "context"),
      window_number: 1,
      previous_response_digest: nil,
      serving_mode: :full,
      topology: %Direct{},
      lifecycle_id: lifecycle_id,
      generation: generation
    }
  end

  defp forwarded_handoff_probe(lifecycle, mode, observer) do
    child_spec = %{
      id: {ForwardedHandoffProbe, make_ref()},
      start: {ForwardedHandoffProbe, :start_link, [{lifecycle, mode, observer}]},
      restart: :temporary
    }

    owner = start_supervised!(child_spec)

    witness = %CodexPooler.Gateway.Transports.Websocket.ForwardedSendWitnessV1{
      version: 1,
      phase: :compact,
      binding: direct_admission_binding(lifecycle),
      control_ref: make_ref(),
      capability_digest: <<0::256>>,
      correlation_digest: <<1::256>>,
      downstream_epoch: 1,
      expires_at_ms: System.system_time(:millisecond) + 30_000,
      nonce: <<2::256>>,
      signature: <<3::256>>
    }

    ForwardedOwnerRequestHandoff.new(owner, witness)
  end

  defp status_state({:status, _pid, {:module, :gen_server}, [_pdict, _running, _parent, _debug, status]}) do
    status
    |> Keyword.get_values(:data)
    |> Enum.flat_map(& &1)
    |> Enum.find_value(fn
      {~c"State", state} -> state
      _entry -> nil
    end)
  end

  defp status_logged_events({:status, _pid, {:module, :gen_server}, [_pdict, _running, _parent, _debug, status]}) do
    status
    |> Keyword.get_values(:data)
    |> Enum.flat_map(& &1)
    |> Enum.find_value(fn
      {~c"Logged events", events} -> events
      _entry -> nil
    end)
  end

  defp private_marker(label) do
    "private-#{label}-#{System.unique_integer([:positive, :monotonic])}"
  end

  defp lifecycle_from_state(state) do
    lifecycle = Map.take(state, [:lifecycle_id, :generation])

    assert %{lifecycle_id: lifecycle_id, generation: generation} = lifecycle
    assert is_integer(generation) and generation >= 0
    assert {:ok, ^lifecycle_id} = Ecto.UUID.cast(lifecycle_id)
    refute Map.has_key?(state, :pid)
    refute Map.has_key?(state, :node)
    refute Map.has_key?(state, :socket)

    lifecycle
  end

  defp assert_disconnected_lifecycle(session, expected_lifecycle) do
    state = :sys.get_state(session)

    assert lifecycle_from_state(state) == expected_lifecycle
  end

  defp assert_connection_metadata(result, lifecycle, reused, reconnected) do
    assert Map.fetch!(result, :upstream_websocket_connection) == %{
             lifecycle_id: lifecycle.lifecycle_id,
             generation: lifecycle.generation,
             reused: reused,
             reconnected: reconnected
           }
  end

  defp closed_tcp_url do
    {:ok, socket} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(socket)
    :ok = :gen_tcp.close(socket)

    "http://127.0.0.1:#{port}"
  end

  defp session_socket(session) do
    Enum.find(Port.list(), fn port ->
      :erlang.port_info(port, :connected) == {:connected, session}
    end) || flunk("no socket port owned by the websocket session")
  end

  defp server_text_frame(payload) when is_binary(payload) and byte_size(payload) < 126 do
    <<0x81, byte_size(payload), payload::binary>>
  end

  defp request_once_lifecycle_trace(request) do
    parent = self()
    start_ref = make_ref()
    release_ref = make_ref()
    traced_mfa = {ConnectionUpgrade, :connect_state, 6}
    match_spec = [{:_, [], [{:return_trace}]}]

    {:module, ConnectionUpgrade} = Code.ensure_loaded(ConnectionUpgrade)
    :erlang.trace_pattern(traced_mfa, match_spec, [])

    task =
      Task.async(fn ->
        receive do
          {:start_request_once, ^start_ref} -> :ok
        end

        result = UpstreamWebsocketSession.request_once(request)
        send(parent, {:request_once_complete, self(), result})

        receive do
          {:release_request_once, ^release_ref} -> result
        end
      end)

    try do
      :erlang.trace(task.pid, true, [:call, {:tracer, parent}])
      send(task.pid, {:start_request_once, start_ref})

      result =
        receive do
          {:request_once_complete, pid, result} when pid == task.pid -> result
        after
          @detection_timeout_ms -> flunk("request_once did not complete")
        end

      delivered_ref = :erlang.trace_delivered(task.pid)

      assert_receive {:trace_delivered, pid, ^delivered_ref} when pid == task.pid,
                     @detection_timeout_ms

      trace = collect_lifecycle_trace(task.pid, [])
      send(task.pid, {:release_request_once, release_ref})
      assert Task.await(task, @detection_timeout_ms) == result

      {result, trace}
    after
      :erlang.trace_pattern(traced_mfa, false, [])

      if Process.alive?(task.pid) do
        :erlang.trace(task.pid, false, [:call])
        send(task.pid, {:release_request_once, release_ref})
        Task.shutdown(task, :brutal_kill)
      end
    end
  end

  defp collect_lifecycle_trace(pid, acc) do
    receive do
      {:trace, ^pid, :call, {ConnectionUpgrade, :connect_state, [state | _arguments]}} ->
        collect_lifecycle_trace(pid, [lifecycle_from_state(state) | acc])

      {:trace, ^pid, :return_from, {ConnectionUpgrade, :connect_state, 6}, {:ok, state}} ->
        collect_lifecycle_trace(pid, [lifecycle_from_state(state) | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp start_upstream(mode) do
    {:ok, upstream} = FakeUpstream.start_link(mode)
    on_exit(fn -> FakeUpstream.stop(upstream) end)
    upstream
  end

  defp with_held_keepalive(opts) do
    with_short_keepalive(Keyword.put_new(opts, :keepalive_interval_ms, @held_keepalive_interval_ms))
  end

  # Delivers the keepalive tick the session armed, as its timer would, and
  # waits until the session handled it.
  defp fire_keepalive!(session) do
    assert %{keepalive_token: token} = :sys.get_state(session)
    send(session, {:upstream_websocket_keepalive, token})
    _state = :sys.get_state(session)
    :ok
  end

  # The pong deadline armed by the last ping runs on the configured pong
  # timeout; returns its token.
  defp assert_pong_deadline_armed!(session, pong_timeout_ms) do
    assert %{keepalive_pong_ref: ref, keepalive_pong_token: token} = :sys.get_state(session)
    remaining_ms = Process.read_timer(ref)
    assert is_integer(remaining_ms)
    assert remaining_ms <= pong_timeout_ms and remaining_ms > pong_timeout_ms - @detection_timeout_ms
    token
  end

  defp fire_pong_deadline!(session) do
    assert %{keepalive_pong_token: token} = :sys.get_state(session)
    send(session, {:upstream_websocket_pong_deadline, token})
    :ok
  end

  defp await_pong_deadline_cleared!(session) do
    deadline_ms = System.monotonic_time(:millisecond) + @detection_timeout_ms
    await_pong_deadline_cleared!(session, deadline_ms)
  end

  defp await_pong_deadline_cleared!(session, deadline_ms) do
    state = :sys.get_state(session)

    cond do
      not Map.has_key?(state, :keepalive_pong_ref) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline_ms ->
        flunk("the matching pong never cleared the keepalive pong deadline")

      true ->
        Process.sleep(5)
        await_pong_deadline_cleared!(session, deadline_ms)
    end
  end

  defp with_short_keepalive(opts) do
    original_env = CodexPooler.TestAppEnv.restore_on_exit(UpstreamWebsocketSession)

    settings =
      Keyword.merge(
        [
          keepalive_interval_ms: Keyword.get(opts, :keepalive_interval_ms, 25),
          keepalive_pong_timeout_ms: Keyword.get(opts, :keepalive_pong_timeout_ms, 50)
        ],
        opts
      )

    Application.put_env(
      :codex_pooler,
      UpstreamWebsocketSession,
      Keyword.merge(original_env, settings)
    )
  end

  defp start_raw_websocket_peer(opts \\ []) do
    owner = self()
    supervisor = raw_websocket_peer_supervisor()

    {:ok, listen_socket} =
      :gen_tcp.listen(0, [:binary, active: false, packet: :raw, reuseaddr: true])

    {:ok, port} = :inet.port(listen_socket)

    state =
      start_supervised!(
        {Agent,
         fn ->
           %{
             listen_socket: listen_socket,
             accept_pid: nil,
             client_sockets: MapSet.new(),
             connection_count: 0,
             connection_pids: MapSet.new(),
             upgrade_mode: Keyword.get(opts, :upgrade_mode, :valid),
             connection_mode: Keyword.get(opts, :connection_mode, :websocket),
             pong_mode: Keyword.get(opts, :pong_mode, :ignore_ping),
             response_mode: Keyword.get(opts, :response_mode, :terminal),
             upgrade_headers: Keyword.get(opts, :upgrade_headers, []),
             stopped?: false
           }
         end}
      )

    peer = %{
      url: "#{Keyword.get(opts, :scheme, "http")}://127.0.0.1:#{port}/backend-api/codex/responses",
      state: state,
      supervisor: supervisor
    }

    {:ok, accept_pid} =
      Task.Supervisor.start_child(supervisor, fn ->
        raw_websocket_peer_accept_loop(peer, listen_socket, owner)
      end)

    Agent.update(state, &%{&1 | accept_pid: accept_pid})
    on_exit(fn -> stop_raw_websocket_peer(peer) end)

    peer
  end

  defp raw_websocket_peer_supervisor do
    name = :"raw_websocket_peer_#{System.unique_integer([:positive])}"
    start_supervised!({Task.Supervisor, name: name})
    name
  end

  defp with_info_log(fun) do
    previous_logger_level = Logger.level()
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: previous_logger_level) end)

    try do
      with_log([level: :info], fun)
    after
      Logger.configure(level: previous_logger_level)
    end
  end

  # The drain of a Close decoded behind a halting frame leaves exactly one
  # bounded line naming the halt, the close code and the connection it retired;
  # a Close read on its own goes through the idle path and names that cause
  # (icoretech/codex-pooler-findings#225).
  defp assert_coalesced_close_log(log, response_mode, halt, initial_lifecycle) do
    if response_mode in [:terminal_then_coalesced_close, :retryable_first_then_coalesced_close] do
      expected =
        "upstream websocket coalesced close drained reason_code=peer_close_frame halt=#{halt} " <>
          "close_code=1000 lifecycle_id=#{initial_lifecycle.lifecycle_id} generation=1"

      assert log =~ expected
      assert length(String.split(log, "coalesced close drained")) == 2
      # The drain's own line reports this close; the between-requests line is
      # for a Close read on its own (findings#206 row 206-356).
      refute log =~ "closed between requests"
      refute log =~ "synthetic-upstream-token"
    else
      assert log =~ "upstream websocket connection closed between requests reason_code=peer_close_frame closed_by=peer close_code=1000"
      assert log =~ "lifecycle_id=#{initial_lifecycle.lifecycle_id} generation=1"
      refute log =~ "coalesced close drained"
    end
  end

  defp compaction_pending_request(url, parent) do
    %{raw_websocket_request(url, parent) | writer: nil, timeouts: @held_timeouts, payload: full_history_compaction_payload(), websocket_delivery_mode: :collect_full_history, effective_serving_mode: "full", message_mapper: &StreamProtocol.canonicalize_native_codex_responses_json_message/1, native_codex_response_control: nil, request_id: Ecto.UUID.generate(), attempt_id: Ecto.UUID.generate(), compaction_pending_observer: fn pulse -> send(parent, {:compaction_pending, pulse}) end}
  end

  defp probe_compaction_pending(session, pulse, challenge) do
    send(session, {:compaction_pending_probe, self(), challenge, pulse.token, pulse.request_id, pulse.attempt_id, pulse.sequence})
  end

  defp raw_websocket_request(url, owner) do
    %Request{
      provider_credits_context: CodexPooler.ProviderCreditsDispatchSupport.context!(),
      url: url,
      headers: [{"authorization", "Bearer synthetic-upstream-token"}],
      payload:
        CodexPooler.JSON.encode!(%{
          "model" => "upstream-test-model",
          "input" => [%{"type" => "message", "role" => "user", "content" => "sample"}],
          "stream" => true
        }),
      timeouts: @timeouts,
      writer: fn text -> send(owner, {:upstream_websocket_frame, text}) end,
      message_mapper: nil
    }
  end

  defp raw_websocket_peer_accept_loop(
         %{state: state, supervisor: supervisor} = peer,
         socket,
         owner
       ) do
    case :gen_tcp.accept(socket, 100) do
      {:ok, client_socket} ->
        connection_id = raw_websocket_peer_track_connection(state, client_socket)
        send(owner, {:raw_upstream_websocket_connection, connection_id})

        {:ok, pid} =
          Task.Supervisor.start_child(supervisor, fn ->
            receive do
              {:raw_websocket_peer_socket_ready, ^client_socket} ->
                raw_websocket_peer_connection_loop(state, client_socket, connection_id, owner)
            end
          end)

        :ok = :gen_tcp.controlling_process(client_socket, pid)
        send(pid, {:raw_websocket_peer_socket_ready, client_socket})

        Agent.update(state, fn current ->
          %{current | connection_pids: MapSet.put(current.connection_pids, pid)}
        end)

        raw_websocket_peer_accept_loop(peer, socket, owner)

      {:error, :timeout} ->
        unless Agent.get(state, & &1.stopped?) do
          raw_websocket_peer_accept_loop(peer, socket, owner)
        end

      {:error, :closed} ->
        :ok
    end
  end

  defp raw_websocket_peer_track_connection(state, socket) do
    Agent.get_and_update(state, fn current ->
      connection_id = current.connection_count + 1

      updated = %{
        current
        | client_sockets: MapSet.put(current.client_sockets, socket),
          connection_count: connection_id
      }

      {connection_id, updated}
    end)
  end

  defp raw_websocket_peer_connection_loop(state, socket, connection_id, owner) do
    case Agent.get(state, & &1.connection_mode) do
      :hold_tcp ->
        case raw_tcp_peer_hold_connection(socket, connection_id, owner, false) do
          {:error, reason} -> send(owner, {:raw_upstream_websocket_error, connection_id, reason})
        end

      :websocket ->
        upgrade_mode = Agent.get(state, & &1.upgrade_mode)

        case raw_websocket_peer_upgrade(state, socket, upgrade_mode, connection_id, owner) do
          :ok -> raw_websocket_peer_frame_loop(state, socket, connection_id, owner, 0, nil, 0)
          {:error, reason} -> send(owner, {:raw_upstream_websocket_error, connection_id, reason})
        end
    end
  after
    safe_tcp_close(socket)

    if Process.alive?(state) do
      Agent.update(state, fn current ->
        %{
          current
          | client_sockets: MapSet.delete(current.client_sockets, socket),
            connection_pids: MapSet.delete(current.connection_pids, self())
        }
      end)
    end

    send(owner, {:raw_upstream_websocket_connection_closed, connection_id})
  end

  defp raw_websocket_peer_upgrade(state, socket, mode, connection_id, owner) do
    with {:ok, headers} <- raw_websocket_peer_read_headers(socket),
         {:ok, key} <- raw_websocket_peer_header(headers, "sec-websocket-key") do
      send_raw_websocket_upgrade(state, socket, key, mode, connection_id, owner)
    end
  end

  defp raw_tcp_peer_hold_connection(socket, connection_id, owner, client_hello_seen?) do
    :ok = :inet.setopts(socket, active: :once)

    receive do
      {:tcp, ^socket, data} ->
        unless client_hello_seen? do
          send(owner, {:raw_upstream_tls_client_hello, connection_id, byte_size(data)})
        end

        raw_tcp_peer_hold_connection(socket, connection_id, owner, true)

      {:tcp_closed, ^socket} ->
        {:error, :closed}

      {:tcp_error, ^socket, reason} ->
        {:error, reason}
    after
      5_000 -> {:error, :timeout}
    end
  end

  defp send_raw_websocket_upgrade(
         _state,
         socket,
         _key,
         :malformed_response,
         _connection_id,
         _owner
       ) do
    :gen_tcp.send(socket, "not-an-http-upgrade\r\n\r\n")
  end

  defp send_raw_websocket_upgrade(_state, socket, _key, :hold, connection_id, owner) do
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:error, :closed} ->
        {:error, :closed}

      {:error, reason} ->
        {:error, reason}

      {:ok, data} ->
        send(owner, {:raw_upstream_websocket_upgrade_payload, connection_id, byte_size(data)})
        {:error, :unexpected_upgrade_payload}
    end
  end

  defp send_raw_websocket_upgrade(state, socket, key, :missing_status, _connection_id, _owner) do
    send_raw_websocket_upgrade_headers(state, socket, key)
  end

  defp send_raw_websocket_upgrade(state, socket, key, :split_status, connection_id, owner) do
    :ok = :gen_tcp.send(socket, "HTTP/1.1 101 Switching Protocols\r\n")
    send(owner, {:raw_upstream_websocket_upgrade_fragment, connection_id, :status, self()})

    receive do
      :release_raw_upstream_websocket_upgrade ->
        result = send_raw_websocket_upgrade_headers(state, socket, key)
        send(owner, {:raw_upstream_websocket_upgrade_fragment, connection_id, :terminal_queued})
        result
    after
      @raw_peer_release_timeout_ms -> {:error, :upgrade_fragment_release_timeout}
    end
  end

  defp send_raw_websocket_upgrade(
         _state,
         socket,
         key,
         :split_partial_headers,
         connection_id,
         owner
       ) do
    :ok = :gen_tcp.send(socket, ["HTTP/1.1 101 Switching Protocols\r\n", "upgrade: web"])

    send(
      owner,
      {:raw_upstream_websocket_upgrade_fragment, connection_id, :partial_headers, self()}
    )

    receive do
      :release_raw_upstream_websocket_upgrade ->
        accept = websocket_accept(key)

        :gen_tcp.send(socket, [
          "socket\r\nconnection: Upgrade\r\nsec-websocket-accept: ",
          accept,
          "\r\n\r\n"
        ])
    after
      @raw_peer_release_timeout_ms -> {:error, :upgrade_fragment_release_timeout}
    end
  end

  defp send_raw_websocket_upgrade(
         state,
         socket,
         key,
         :informational_then_valid,
         _connection_id,
         _owner
       ) do
    final_headers = raw_websocket_upgrade_headers(state, key, websocket_accept(key))

    :gen_tcp.send(socket, [
      "HTTP/1.1 103 Early Hints\r\nx-informational-sentinel: excluded\r\n\r\n",
      "HTTP/1.1 101 Switching Protocols\r\n",
      final_headers
    ])
  end

  defp send_raw_websocket_upgrade(_state, socket, _key, :split_forbidden, connection_id, owner) do
    :ok = :gen_tcp.send(socket, "HTTP/1.1 403 Forbidden\r\n")

    send(
      owner,
      {:raw_upstream_websocket_upgrade_fragment, connection_id, :forbidden_status, self()}
    )

    receive do
      :release_raw_upstream_websocket_upgrade ->
        :gen_tcp.send(socket, "content-length: 0\r\n\r\n")
    after
      @raw_peer_release_timeout_ms -> {:error, :upgrade_fragment_release_timeout}
    end
  end

  defp send_raw_websocket_upgrade(
         _state,
         socket,
         _key,
         :split_nonterminal_headers,
         connection_id,
         owner
       ) do
    :ok = :gen_tcp.send(socket, "HTTP/1.1 101 Switching Protocols\r\n")
    send(owner, {:raw_upstream_websocket_upgrade_fragment, connection_id, :status, self()})

    receive do
      :release_raw_upstream_websocket_upgrade ->
        result = :gen_tcp.send(socket, "upgrade: web")

        send(
          owner,
          {:raw_upstream_websocket_upgrade_fragment, connection_id, :nonterminal_queued}
        )

        result
    after
      @raw_peer_release_timeout_ms -> {:error, :upgrade_fragment_release_timeout}
    end
  end

  defp send_raw_websocket_upgrade(
         _state,
         socket,
         _key,
         :trickle_nonterminal,
         connection_id,
         owner
       ) do
    :ok = :gen_tcp.send(socket, "HTTP/1.1 101 Switching Protocols\r\n")

    send(
      owner,
      {:raw_upstream_websocket_upgrade_fragment, connection_id, :trickle_status, self()}
    )

    send_raw_websocket_trickle(socket, owner, connection_id, [
      "x",
      "-",
      "t",
      "r",
      "i",
      "c",
      "k",
      "l",
      "e",
      ":"
    ])
  end

  defp send_raw_websocket_upgrade(state, socket, key, mode, _connection_id, _owner)
       when mode in [:valid, :invalid_accept] do
    accept = if mode == :valid, do: websocket_accept(key), else: "invalid-websocket-accept"

    :ok = :gen_tcp.send(socket, "HTTP/1.1 101 Switching Protocols\r\n")
    send_raw_websocket_upgrade_headers(state, socket, key, accept)
  end

  defp send_raw_websocket_trickle(_socket, _owner, _connection_id, []), do: :ok

  defp send_raw_websocket_trickle(socket, owner, connection_id, [fragment | rest]) do
    receive do
      :release_raw_upstream_websocket_trickle -> :ok
    end

    case :gen_tcp.send(socket, fragment) do
      :ok ->
        send(owner, {:raw_upstream_websocket_upgrade_fragment, connection_id, :trickle, self()})
        send_raw_websocket_trickle(socket, owner, connection_id, rest)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp send_raw_websocket_upgrade_headers(state, socket, key) do
    send_raw_websocket_upgrade_headers(state, socket, key, websocket_accept(key))
  end

  defp websocket_accept(key) do
    :sha
    |> :crypto.hash(key <> "258EAFA5-E914-47DA-95CA-C5AB0DC85B11")
    |> Base.encode64()
  end

  defp send_raw_websocket_upgrade_headers(state, socket, _key, accept) do
    :gen_tcp.send(socket, raw_websocket_upgrade_headers(state, nil, accept))
  end

  defp raw_websocket_upgrade_headers(state, _key, accept) do
    upgrade_headers =
      state
      |> Agent.get(& &1.upgrade_headers)
      |> Enum.map(fn {name, value} -> [name, ": ", value, "\r\n"] end)

    [
      "upgrade: websocket\r\n",
      "connection: Upgrade\r\n",
      "sec-websocket-accept: ",
      accept,
      "\r\n",
      upgrade_headers,
      "\r\n"
    ]
  end

  defp raw_websocket_peer_read_headers(socket, acc \\ "") do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(socket, 0, 1_000) do
        {:ok, data} -> raw_websocket_peer_read_headers(socket, acc <> data)
        {:error, reason} -> {:error, reason}
      end
    end
  end

  defp raw_websocket_peer_header(headers, name) do
    name = String.downcase(name)

    headers
    |> String.split("\r\n")
    |> Enum.find_value(&raw_websocket_peer_matching_header(&1, name))
    |> case do
      {:ok, value} -> {:ok, value}
      nil -> {:error, :missing_websocket_key}
    end
  end

  defp raw_websocket_peer_matching_header(line, name) do
    case String.split(line, ":", parts: 2) do
      [header_name, value] when header_name != "" ->
        if String.downcase(header_name) == name, do: {:ok, String.trim(value)}

      _line ->
        nil
    end
  end

  defp raw_websocket_peer_frame_loop(
         state,
         socket,
         connection_id,
         owner,
         request_count,
         first_ping_payload,
         ping_count
       ) do
    case raw_websocket_peer_recv_frame(socket) do
      {:ok, :text, _payload} ->
        request_count = request_count + 1
        send_raw_websocket_peer_response(state, socket, connection_id, request_count, owner)

        raw_websocket_peer_frame_loop(
          state,
          socket,
          connection_id,
          owner,
          request_count,
          first_ping_payload,
          ping_count
        )

      {:ok, :ping, payload} ->
        ping_count = ping_count + 1
        first_ping_payload = first_ping_payload || payload
        maybe_send_raw_websocket_peer_pong(state, socket, payload, first_ping_payload)

        send(
          owner,
          {:raw_upstream_websocket_control, :ping, connection_id, ping_count, byte_size(payload)}
        )

        raw_websocket_peer_frame_loop(
          state,
          socket,
          connection_id,
          owner,
          request_count,
          first_ping_payload,
          ping_count
        )

      {:ok, :pong, payload} ->
        send(
          owner,
          {:raw_upstream_websocket_control, :pong, connection_id, ping_count, byte_size(payload)}
        )

        raw_websocket_peer_frame_loop(
          state,
          socket,
          connection_id,
          owner,
          request_count,
          first_ping_payload,
          ping_count
        )

      {:ok, :close, _payload} ->
        :ok

      {:error, reason} when reason in [:closed, :einval] ->
        :ok

      {:error, reason} ->
        send(owner, {:raw_upstream_websocket_error, connection_id, reason})

      _other ->
        raw_websocket_peer_frame_loop(
          state,
          socket,
          connection_id,
          owner,
          request_count,
          first_ping_payload,
          ping_count
        )
    end
  end

  defp send_raw_websocket_peer_response(state, socket, connection_id, request_count, owner) do
    case Agent.get(state, & &1.response_mode) do
      :transport_close ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        :ok = :gen_tcp.close(socket)

      :peer_close ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        :ok = :gen_tcp.send(socket, raw_websocket_server_close_frame(1000))

      mode when mode in @raw_websocket_peer_terminal_then_control_modes ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        response = %{"id" => "resp_raw_ws_#{connection_id}_#{request_count}"}

        notify_delayed_peer_close(owner, mode)

        send_raw_websocket_peer_terminal_then_control(
          mode,
          socket,
          CodexPooler.JSON.encode!(response)
        )

      mode when mode in @raw_websocket_peer_retryable_first_then_control_modes ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})

        response = %{
          "type" => "response.failed",
          "response" => %{
            "id" => "resp_raw_ws_#{connection_id}_#{request_count}",
            "status" => "failed",
            "error" => %{"code" => "usage_limit_reached", "message" => "synthetic quota denial"}
          }
        }

        notify_delayed_peer_close(owner, mode)
        send_raw_websocket_peer_retryable_first_then_control(mode, socket, CodexPooler.JSON.encode!(response))

      :unexpected_binary ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        :ok = :gen_tcp.send(socket, <<0x82, 1, 0>>)

      :hold ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        :ok

      mode when mode in [:hold_after_created, :hold_after_compacting] ->
        send_raw_websocket_peer_held_frames(mode, socket, owner, connection_id, request_count)

      :terminal ->
        send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
        response = %{"id" => "resp_raw_ws_#{connection_id}_#{request_count}"}
        :gen_tcp.send(socket, raw_websocket_server_text_frame(CodexPooler.JSON.encode!(response)))
    end
  end

  # What a held peer writes before it stops answering: `response.created`
  # alone, or the measured compaction stream up to its compacting phase, which
  # also reports the request so a test can wait for it.
  defp send_raw_websocket_peer_held_frames(:hold_after_created, socket, _owner, connection_id, request_count) do
    response = %{
      "type" => "response.created",
      "response" => %{"id" => "resp_raw_ws_#{connection_id}_#{request_count}"}
    }

    :gen_tcp.send(socket, raw_websocket_server_text_frame(CodexPooler.JSON.encode!(response)))
  end

  defp send_raw_websocket_peer_held_frames(:hold_after_compacting, socket, owner, connection_id, request_count) do
    send(owner, {:raw_upstream_websocket_request, connection_id, request_count})
    frames = Enum.map(compacting_phase_events("resp_raw_ws_#{connection_id}_#{request_count}"), &raw_websocket_server_text_frame(CodexPooler.JSON.encode!(&1)))
    :ok = :gen_tcp.send(socket, frames)
  end

  # The three arms of the coalesced-frame probe: what the peer writes after the
  # terminal, and whether it shares the terminal's TCP segment
  # (icoretech/codex-pooler-findings#251).
  defp send_raw_websocket_peer_terminal_then_control(mode, socket, terminal) when mode in [:terminal_then_invalid_text, :terminal_then_invalid_text_then_close] do
    trailing = if mode == :terminal_then_invalid_text_then_close, do: raw_websocket_server_close_frame(1000), else: <<>>
    :ok = :gen_tcp.send(socket, [raw_websocket_server_text_frame(terminal), <<0x81, 1, 0xFF>>, trailing])
  end

  defp send_raw_websocket_peer_terminal_then_control(
         :terminal_then_coalesced_close,
         socket,
         terminal
       ) do
    # One `send`: the terminal frame and the peer Close leave in the same TCP
    # segment, so the session decodes both out of a single read and the Close
    # sits behind the terminal in one batch.
    :ok =
      :gen_tcp.send(socket, [
        raw_websocket_server_text_frame(terminal),
        raw_websocket_server_close_frame(1000)
      ])
  end

  defp send_raw_websocket_peer_terminal_then_control(
         :terminal_then_coalesced_ping,
         socket,
         terminal
       ) do
    # A control frame behind the terminal that is not a Close: the Pong is owed
    # and the connection stays reusable.
    :ok =
      :gen_tcp.send(socket, [
        raw_websocket_server_text_frame(terminal),
        raw_websocket_server_ping_frame("p2-ping-behind")
      ])
  end

  defp send_raw_websocket_peer_terminal_then_control(
         :terminal_then_delayed_close,
         socket,
         terminal
       ) do
    # The control arm: the same two frames, two reads. The session has always
    # answered this one, through its idle path.
    :ok = :gen_tcp.send(socket, raw_websocket_server_text_frame(terminal))
    await_delayed_peer_close_release!()
    :ok = :gen_tcp.send(socket, raw_websocket_server_close_frame(1000))
  end

  # The same three arms behind a retryable pre-visible first frame instead of a
  # terminal (icoretech/codex-pooler-findings#203).
  defp send_raw_websocket_peer_retryable_first_then_control(:retryable_first_then_coalesced_close, socket, frame) do
    :ok = :gen_tcp.send(socket, [raw_websocket_server_text_frame(frame), raw_websocket_server_close_frame(1000)])
  end

  defp send_raw_websocket_peer_retryable_first_then_control(:retryable_first_then_coalesced_ping, socket, frame) do
    :ok = :gen_tcp.send(socket, [raw_websocket_server_text_frame(frame), raw_websocket_server_ping_frame("p2-ping-behind")])
  end

  defp send_raw_websocket_peer_retryable_first_then_control(:retryable_first_then_delayed_close, socket, frame) do
    :ok = :gen_tcp.send(socket, raw_websocket_server_text_frame(frame))
    await_delayed_peer_close_release!()
    :ok = :gen_tcp.send(socket, raw_websocket_server_close_frame(1000))
  end

  defp notify_delayed_peer_close(owner, mode) when mode in [:terminal_then_delayed_close, :retryable_first_then_delayed_close],
    do: send(owner, {:raw_upstream_delayed_close, self()})

  defp notify_delayed_peer_close(_owner, _mode), do: :ok

  defp release_delayed_peer_close!(mode) when mode in [:terminal_then_delayed_close, :retryable_first_then_delayed_close] do
    assert_receive {:raw_upstream_delayed_close, peer}, @message_detection_timeout_ms
    send(peer, :release_delayed_peer_close)
  end

  defp release_delayed_peer_close!(_mode), do: :ok

  defp await_delayed_peer_close_release! do
    receive do
      :release_delayed_peer_close -> :ok
    after
      @raw_peer_release_timeout_ms -> raise "delayed peer Close was never released"
    end
  end

  defp maybe_send_raw_websocket_peer_pong(state, socket, payload, first_ping_payload) do
    case Agent.get(state, & &1.pong_mode) do
      :match_active_ping ->
        :ok = :gen_tcp.send(socket, raw_websocket_server_pong_frame(payload))

      :send_mismatched_pong ->
        :ok = :gen_tcp.send(socket, raw_websocket_server_pong_frame("mismatched-pong"))

      :send_first_ping_payload ->
        :ok = :gen_tcp.send(socket, raw_websocket_server_pong_frame(first_ping_payload))

      :ignore_ping ->
        :ok
    end
  end

  defp raw_websocket_peer_recv_frame(socket) do
    with {:ok, <<first, second>>} <- :gen_tcp.recv(socket, 2, @raw_peer_idle_timeout_ms),
         opcode <- Bitwise.band(first, 0x0F),
         masked? <- Bitwise.band(second, 0x80) == 0x80,
         {:ok, payload_length} <-
           raw_websocket_peer_payload_length(socket, Bitwise.band(second, 0x7F)),
         {:ok, mask} <- raw_websocket_peer_mask(socket, masked?),
         {:ok, payload} <- raw_websocket_peer_payload(socket, payload_length) do
      {:ok, raw_websocket_peer_opcode(opcode), raw_websocket_peer_unmask(payload, mask)}
    end
  end

  defp raw_websocket_peer_payload_length(_socket, length) when length < 126, do: {:ok, length}

  defp raw_websocket_peer_payload_length(socket, 126) do
    with {:ok, <<length::16>>} <- :gen_tcp.recv(socket, 2, 1_000), do: {:ok, length}
  end

  defp raw_websocket_peer_payload_length(socket, 127) do
    with {:ok, <<length::64>>} <- :gen_tcp.recv(socket, 8, 1_000), do: {:ok, length}
  end

  defp raw_websocket_peer_mask(socket, true), do: :gen_tcp.recv(socket, 4, 1_000)
  defp raw_websocket_peer_mask(_socket, false), do: {:ok, nil}

  defp raw_websocket_peer_payload(_socket, 0), do: {:ok, ""}
  defp raw_websocket_peer_payload(socket, length), do: :gen_tcp.recv(socket, length, 1_000)

  defp raw_websocket_peer_unmask(payload, nil), do: payload

  defp raw_websocket_peer_unmask(payload, mask) do
    mask
    |> :binary.copy(div(byte_size(payload) + 3, 4))
    |> binary_part(0, byte_size(payload))
    |> :crypto.exor(payload)
  end

  defp raw_websocket_peer_opcode(0x1), do: :text
  defp raw_websocket_peer_opcode(0x8), do: :close
  defp raw_websocket_peer_opcode(0x9), do: :ping
  defp raw_websocket_peer_opcode(0xA), do: :pong
  defp raw_websocket_peer_opcode(_opcode), do: :unknown

  # The provider's compaction stream as measured (gpt-6-luna) up to its
  # compacting phase, with a synthetic ciphertext of the announcement's
  # measured length (996 bytes); the closed item and the terminal never come.
  defp compacting_phase_events(response_id) do
    response = %{"id" => response_id, "status" => "in_progress", "output" => []}
    announced = %{"type" => "compaction", "id" => nil, "encrypted_content" => "gAAAAA-announced-" <> String.duplicate("a", 979)}

    [
      %{"type" => "response.created", "response" => response},
      %{"type" => "response.in_progress", "response" => response},
      %{"type" => "response.output_item.added", "output_index" => 0, "item" => announced},
      %{"type" => "response.compaction.compacting", "output_index" => 0}
    ]
  end

  defp raw_websocket_server_text_frame(payload) when byte_size(payload) < 126 do
    <<0x81, byte_size(payload), payload::binary>>
  end

  defp raw_websocket_server_text_frame(payload) when byte_size(payload) <= 65_535 do
    <<0x81, 126, byte_size(payload)::16, payload::binary>>
  end

  defp raw_websocket_server_text_frame(payload) do
    <<0x81, 127, byte_size(payload)::64, payload::binary>>
  end

  defp raw_websocket_server_pong_frame(payload) when byte_size(payload) < 126 do
    <<0x8A, byte_size(payload), payload::binary>>
  end

  defp raw_websocket_server_close_frame(code, reason) when is_integer(code) and byte_size(reason) <= 123 do
    <<0x88, byte_size(reason) + 2, code::16, reason::binary>>
  end

  # Runs `close` against the raw peer's socket of the one established
  # connection while the session is idle, and returns the info log captured
  # until the session has closed that connection and handled every message.
  defp close_idle_connection_from_peer!(peer, session, close, connection_id \\ 1) do
    assert [server_socket] = Agent.get(peer.state, &MapSet.to_list(&1.client_sockets))

    {:closed, log} =
      with_info_log(fn ->
        close.(server_socket)
        closed = wait_for_raw_websocket_connection_closed(connection_id, @message_detection_timeout_ms)
        _state = :sys.get_state(session)
        closed
      end)

    log
  end

  defp start_subscribed_session!(subscriber \\ self()) do
    {:ok, session} = UpstreamWebsocketSession.start_link(connection_close_subscriber: subscriber)
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)
    session
  end

  # A subscribed session whose first connection (generation 1) served one
  # request of the raw peer; returns the session's initial lifecycle.
  defp subscribed_session_after_one_request! do
    peer = start_raw_websocket_peer()
    session = start_subscribed_session!()
    lifecycle = lifecycle_state(session)

    assert {:ok, result} = UpstreamWebsocketSession.request(session, raw_websocket_request(peer.url, self()))
    assert_connection_metadata(result, %{lifecycle | generation: 1}, false, false)

    {session, peer, lifecycle}
  end

  # The subscriber's one message for a close. Callers read it after a reply or
  # a state read from the session, which the session sends after the signal.
  defp assert_close_signal!(session, lifecycle, generation, cause, connection_requests) do
    assert_received {:upstream_websocket_connection_closed, ^session, signal}

    assert signal == %{
             cause: cause,
             lifecycle_id: lifecycle.lifecycle_id,
             generation: generation,
             connection_requests: connection_requests
           }

    refute_received {:upstream_websocket_connection_closed, _session, _signal}
  end

  # A close at the end of the connection's first exchange: `idle_ms` counts
  # from that exchange's end, so it is a number no larger than the connection's
  # age. Counted from the exchange before it, as it used to be, the first
  # exchange's close read `idle_ms=none` (findings#270 row 270-55).
  defp assert_exchange_end_idle_ms!(log) do
    assert [_all, idle_ms, connection_age_ms] = Regex.run(~r/closed between requests .* idle_ms=(\d+) connection_age_ms=(\d+) /, log)
    assert String.to_integer(idle_ms) <= String.to_integer(connection_age_ms)
  end

  defp assert_subscribed_disconnected!(session, expected_lifecycle) do
    state = :sys.get_state(session)

    assert lifecycle_from_state(state) == expected_lifecycle
    assert state.connection_close_subscriber == self()
  end

  defp assert_single_close_line!(log, expected) do
    assert [_before, line_and_rest] = String.split(log, "upstream websocket connection closed between requests", parts: 2)
    refute line_and_rest =~ "upstream websocket connection closed between requests"
    [line | _rest] = String.split(line_and_rest, "\n", parts: 2)
    lifecycle = Keyword.fetch!(expected, :lifecycle)

    for key <- [:reason_code, :closed_by, :close_code, :close_reason, :transport_reason, :connection_requests, :pong_pending] do
      assert line =~ " #{key}=#{Keyword.fetch!(expected, key)} "
    end

    case Keyword.fetch!(expected, :ping_age_ms) do
      :integer -> assert line =~ ~r/ ping_age_ms=\d+ /
      value -> assert line =~ " ping_age_ms=#{value} "
    end

    assert line =~ ~r/ idle_ms=\d+ connection_age_ms=\d+ /
    assert line =~ " lifecycle_id=#{lifecycle.lifecycle_id} generation=#{lifecycle.generation}"
  end

  defp raw_websocket_server_close_frame(code) when is_integer(code) do
    <<0x88, 2, code::16>>
  end

  defp raw_websocket_server_ping_frame(payload) when byte_size(payload) < 126 do
    <<0x89, byte_size(payload), payload::binary>>
  end

  defp set_raw_websocket_peer_pong_mode(%{state: state}, mode) do
    Agent.update(state, &%{&1 | pong_mode: mode})
  end

  defp set_raw_websocket_peer_response_mode(%{state: state}, mode) do
    Agent.update(state, &%{&1 | response_mode: mode})
  end

  defp set_raw_websocket_peer_upgrade_mode(%{state: state}, mode) do
    Agent.update(state, &%{&1 | upgrade_mode: mode})
  end

  defp raw_websocket_peer_connection_count(%{state: state}) do
    Agent.get(state, & &1.connection_count)
  end

  defp wait_for_raw_websocket_connection_closed(connection_id, timeout_ms) do
    receive do
      {:raw_upstream_websocket_connection_closed, ^connection_id} -> :closed
    after
      timeout_ms -> :timeout
    end
  end

  defp receive_mint_upgrade_until_done(conn, ref, deadline, accumulated) do
    timeout_ms = max(deadline - System.monotonic_time(:millisecond), 0)
    assert {:ok, conn, responses} = Mint.WebSocket.recv(conn, 0, timeout_ms)
    accumulated = accumulated ++ responses

    if Enum.any?(responses, &match?({:done, ^ref}, &1)) do
      {conn, accumulated}
    else
      receive_mint_upgrade_until_done(conn, ref, deadline, accumulated)
    end
  end

  # A clock for the test-only `:upgrade_clock` timeout: every read asks the
  # test for the time and waits for its answer.
  defp answered_upgrade_clock(test_pid) do
    fn ->
      ref = make_ref()
      send(test_pid, {:upgrade_clock_read, self(), ref})

      receive do
        {^ref, now_ms} -> now_ms
      after
        @raw_peer_release_timeout_ms -> exit(:upgrade_clock_read_unanswered)
      end
    end
  end

  defp answer_upgrade_clock(now_ms) do
    assert_receive {:upgrade_clock_read, reader, ref}, @message_detection_timeout_ms
    send(reader, {ref, now_ms})
    reader
  end

  # The peer has written the bytes; nothing signals their delivery to the
  # session, so poll the session's upstream socket: after the session re-armed
  # it (`active: :once`) for the status line, it turns passive only when the
  # port has handed the next bytes to the session as a message.
  # (`Process.info(session, :messages)` did not list that message while the
  # session waited in the clock read, though its receive took it.)
  defp await_socket_data_delivered(session, deadline) do
    delivered? =
      Enum.any?(Port.list(), fn port ->
        Port.info(port, :connected) == {:connected, session} and :inet.getopts(port, [:active]) == {:ok, [active: false]}
      end)

    cond do
      delivered? ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
        after
          1 -> await_socket_data_delivered(session, deadline)
        end
    end
  end

  defp await_test_timer(timeout_ms) do
    timer_ref = make_ref()
    Process.send_after(self(), {:test_timer_elapsed, timer_ref}, timeout_ms)

    receive do
      {:test_timer_elapsed, ^timer_ref} -> :ok
    end
  end

  defp release_raw_websocket_trickle(_peer_pid, 0), do: :ok

  defp release_raw_websocket_trickle(peer_pid, remaining) do
    send(peer_pid, :release_raw_upstream_websocket_trickle)

    assert_receive {:raw_upstream_websocket_upgrade_fragment, 1, :trickle, ^peer_pid},
                   @detection_timeout_ms

    release_raw_websocket_trickle(peer_pid, remaining - 1)
  end

  defp stop_raw_websocket_peer(%{state: state}) do
    if Process.alive?(state) do
      snapshot =
        Agent.get_and_update(state, fn current ->
          safe_tcp_close(current.listen_socket)
          Enum.each(current.client_sockets, &safe_tcp_close/1)

          {%{
             accept_pid: current.accept_pid,
             connection_pids: MapSet.to_list(current.connection_pids)
           }, %{current | stopped?: true}}
        end)

      pids = [snapshot.accept_pid | snapshot.connection_pids] |> Enum.filter(&is_pid/1)
      Enum.each(pids, &wait_for_process_stop/1)

      %{
        alive_tasks: Enum.filter(pids, &Process.alive?/1),
        client_socket_count: Agent.get(state, &MapSet.size(&1.client_sockets))
      }
    else
      %{alive_tasks: [], client_socket_count: 0}
    end
  end

  # A suspended process still counts its mailbox; `Process.info(pid, :messages)`
  # can read empty for it.
  defp assert_message_queue_eventually_nonempty(pid) do
    deadline = System.monotonic_time(:millisecond) + @message_detection_timeout_ms
    assert_message_queue_eventually_nonempty(pid, deadline)
  end

  defp assert_message_queue_eventually_nonempty(pid, deadline) do
    {:message_queue_len, queued} = Process.info(pid, :message_queue_len)

    cond do
      queued > 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("expected a queued message in #{inspect(pid)}")

      true ->
        Process.sleep(10)
        assert_message_queue_eventually_nonempty(pid, deadline)
    end
  end

  defp wait_for_process_stop(pid) do
    if Process.alive?(pid) do
      ref = Process.monitor(pid)

      # Callers assert the peer's tasks are gone right after this wait, so it
      # is a detection budget (findings#206 row 206-298), not a grace period.
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        @message_detection_timeout_ms -> Process.demonitor(ref, [:flush])
      end
    end
  end

  defp safe_tcp_close(socket) when is_port(socket), do: :gen_tcp.close(socket)
  defp safe_tcp_close(_socket), do: :ok

  defp armed_direct_admission do
    peer = start_raw_websocket_peer(response_mode: :terminal)
    {:ok, session} = UpstreamWebsocketSession.start_link([])
    on_exit(fn -> UpstreamWebsocketSession.close(session) end)

    assert {:ok, %{terminal: "response.completed", ordinary_success_result: ordinary_receipt}} =
             UpstreamWebsocketSession.request(
               session,
               ordinary_request(raw_websocket_request(peer.url, self()))
             )

    lifecycle = UpstreamWebsocketSession.connection_lifecycle_snapshot(session)
    binding = direct_admission_binding(lifecycle, ordinary_receipt)

    assert :ok =
             UpstreamWebsocketSession.arm_compact(
               session,
               binding,
               System.system_time(:millisecond) + 30_000,
               ordinary_receipt
             )

    %{session: session, peer: peer, binding: binding, lifecycle: lifecycle}
  end

  defp reserve_and_start_direct(session, phase, binding) do
    assert {:ok, %Capability{} = capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               phase,
               binding,
               make_ref(),
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               System.system_time(:millisecond)
             )

    capability
  end

  # Runs a successful compact exchange and its confirmation, and returns the
  # binding the final phase reserves against.
  defp confirm_direct_compact(session, peer, binding, lifecycle) do
    control_ref = make_ref()

    assert {:ok, %Capability{} = capability} =
             UpstreamWebsocketSession.reserve_compaction(
               session,
               :compact,
               binding,
               control_ref,
               System.system_time(:millisecond)
             )

    assert :ok =
             UpstreamWebsocketSession.mark_compaction_accounting_started(
               session,
               capability,
               System.system_time(:millisecond)
             )

    assert {:ok, %{terminal: "response.completed"}} =
             UpstreamWebsocketSession.request(session, %{
               raw_websocket_request(peer.url, self())
               | native_compaction_capability: capability,
                 expected_connection_lifecycle: lifecycle
             })

    digest = :crypto.hash(:sha256, "synthetic-clear-reason-compaction-item")

    confirmation = %Confirmation{
      source_phase: :compact,
      source_control_ref: control_ref,
      binding: %{binding | compaction_item_digest: digest}
    }

    assert :ok =
             UpstreamWebsocketSession.acknowledge_compact_finalization(
               session,
               {:success, digest, confirmation, System.system_time(:millisecond) + 30_000}
             )

    assert :pending_final = UpstreamWebsocketSession.compaction_admission_phase(session)

    %{
      binding
      | window_digest: :crypto.hash(:sha256, "clear-reason-next-window"),
        context_digest: :crypto.hash(:sha256, "clear-reason-next-context"),
        window_number: binding.window_number + 1,
        compaction_item_digest: digest
    }
  end

  defp attach_direct_admission_clear_observer(lifecycle_id) do
    handler_id = "direct-admission-clear-reason-#{System.unique_integer([:positive])}"
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :gateway, :native_compaction, :lifecycle],
        &__MODULE__.forward_direct_admission_clear/4,
        %{test: self(), lifecycle_id: lifecycle_id}
      )
  end

  @doc false
  # A clear of an admission that an earlier clear already removed carries no
  # lifecycle id; the module is synchronous, so such a clear can only come from
  # the session under test and is forwarded too.
  def forward_direct_admission_clear(
        _event,
        _measurements,
        %{operation: :clear, native_lifecycle_id: observed, topology: :direct} = observation,
        %{test: test, lifecycle_id: lifecycle_id}
      )
      when observed in [lifecycle_id, nil],
      do: send(test, {:direct_admission_clear, observation.reason})

  def forward_direct_admission_clear(_event, _measurements, _observation, _config), do: :ok

  defp drain_direct_admission_clear_reasons(reasons \\ []) do
    receive do
      {:direct_admission_clear, reason} -> drain_direct_admission_clear_reasons([reason | reasons])
    after
      0 -> Enum.reverse(reasons)
    end
  end

  defp attach_native_compaction_observer do
    handler_id = "direct-native-compaction-#{System.unique_integer([:positive])}"
    test_pid = self()

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :gateway, :native_compaction, :authorization_transition],
        fn _event, _measurements, metadata, _config ->
          send(test_pid, {:native_event, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)

    fn -> drain_native_compaction_events(%{}) end
  end

  defp drain_native_compaction_events(counts) do
    receive do
      {:native_event, %{transition: transition, topology: :direct}} ->
        drain_native_compaction_events(Map.update(counts, transition, 1, &(&1 + 1)))
    after
      0 -> counts
    end
  end

  defp expected_native_compaction_counts do
    NativeCompactionAuthorizationObservation.transitions()
    |> Map.new(&{&1, 1})
  end

  defp stack_has_mfa?(stacktrace, module, function, arity) do
    Enum.any?(stacktrace, fn
      {^module, ^function, ^arity, _location} -> true
      _frame -> false
    end)
  end

  defp assert_stack_eventually_in(pid, module, function, arity, deadline_ms \\ @message_detection_timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + deadline_ms

    unless poll_stack_until(pid, module, function, arity, deadline) do
      flunk("expected #{inspect(module)}.#{function}/#{arity} on the stack of #{inspect(pid)}")
    end
  end

  defp poll_stack_until(pid, module, function, arity, deadline) do
    parked? =
      case Process.info(pid, :current_stacktrace) do
        {:current_stacktrace, stacktrace} -> stack_has_mfa?(stacktrace, module, function, arity)
        _dead -> false
      end

    cond do
      parked? ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        receive do
        after
          10 -> :ok
        end

        poll_stack_until(pid, module, function, arity, deadline)
    end
  end
end
