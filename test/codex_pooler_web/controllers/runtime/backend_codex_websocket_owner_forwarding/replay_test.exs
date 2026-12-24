defmodule CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwarding.ReplayTest do
  use CodexPoolerWeb.ConnCase, async: false

  @moduletag capture_log: true

  import Ecto.Query

  import CodexPoolerWeb.Runtime.BackendCodexTestSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketSupport
  import CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport

  alias CodexPooler.Access
  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.Attempt
  alias CodexPooler.Accounting.LedgerEntry
  alias CodexPooler.Accounting.Request
  alias CodexPooler.Accounting.RequestClientRetryLink
  alias CodexPooler.Accounting.RequestReplayEntitlement
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Persistence.BridgeOwnerLease
  alias CodexPooler.Gateway.Persistence.CodexSession
  alias CodexPooler.Gateway.Persistence.CodexTurn
  alias CodexPooler.Gateway.Runtime.Service
  alias CodexPooler.Gateway.Transports.ProviderCreditsAdmission
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession.TerminalDiscriminator
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerSession
  alias CodexPooler.Gateway.Transports.WebsocketOwnerNodeHarness
  alias CodexPooler.Gateway.Websocket, as: Gateway
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams
  alias CodexPoolerWeb.CodexResponsesSocket
  alias CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport.ReplayRemoteNodeClient
  alias CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport.TurnBudgetNodeClient
  alias CodexPoolerWeb.Runtime.WebsocketCleanupFence
  alias CodexPoolerWeb.WebsocketConnectionLogger
  alias Ecto.Adapters.SQL.Sandbox

  @blocking_owner_receive_timeout_ms 5_000
  @handoff_detection_timeout_ms 15_000
  # Owner handoff timers for tests that send the deadline messages themselves;
  # well beyond @handoff_detection_timeout_ms so no real deadline races them.
  @signal_driven_handoff_soft_timeout_ms 30_000
  @signal_driven_handoff_absolute_timeout_ms 60_000

  setup do
    CodexPooler.TestAppEnv.restore_on_exit(:websocket_owner_forwarding_enabled)
    Application.put_env(:codex_pooler, :websocket_owner_forwarding_enabled, true)

    on_exit(fn ->
      TurnBudgetNodeClient.reset()
      ReplayRemoteNodeClient.reset()
    end)
  end

  @tag :replay_matrix
  @tag :replay_topology
  @tag :findings116
  test "remote owner forwarding replays one pre-visible disconnect into one completed lifecycle" do
    release_ref = make_ref()

    upstream =
      start_upstream(
        # Strict finite scenario: the first connection closes before any
        # terminal, the replay must be the only other send and must arrive on a
        # replacement connection.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}
            ],
            respond:
              FakeUpstream.websocket_close_without_terminal_barrier(
                notify: self(),
                release_ref: release_ref,
                code: 1001,
                reason: "synthetic remote replay disconnect"
              )
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 2,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}
            ],
            respond:
              FakeUpstream.websocket_text_frames([
                CodexPooler.JSON.encode!(%{
                  "type" => "response.completed",
                  "response" => %{
                    "id" => "resp_remote_replay_complete",
                    "status" => "completed",
                    "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
                  }
                })
              ])
          )
        ])
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = Ecto.UUID.generate()
    {:ok, state} = owner_socket(auth, "ws-remote-replay", turn_state)
    {:ok, owner_pid} = WebsocketOwnerSession.lookup(state.codex_session.id)
    remote_node = :"codex_pooler@remote-replay.example"
    ReplayRemoteNodeClient.configure(remote_node, self())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    session =
      state.codex_session
      |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
      |> Repo.update!()

    active_owner_lease(session.id)
    |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
    |> Repo.update!()

    :sys.replace_state(owner_pid, fn owner_state ->
      %{owner_state | owner_instance_id: Atom.to_string(remote_node)}
    end)

    node_client_options = [node_client: ReplayRemoteNodeClient]

    remote_state =
      state
      |> remote_owner_state(remote_node, node_client_options)
      |> Map.put(:codex_session, session)

    thread_id = Ecto.UUID.generate()

    payload =
      websocket_input_payload(
        setup,
        [
          %{
            "type" => "function_call_output",
            "call_id" => "call_remote_replay",
            "output" => "synthetic remote replay output"
          }
        ],
        %{
          "client_metadata" => %{
            "x-codex-turn-metadata" =>
              CodexPooler.JSON.encode!(%{
                "session_id" => thread_id,
                "thread_id" => thread_id,
                "turn_id" => "remote-replay-turn",
                "request_kind" => "turn"
              })
          }
        }
      )

    assert {:ok, remote_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, remote_state)

    remote_state = receive_native_response_steering_prepared!(remote_state)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, upstream_pid, ^release_ref},
                   @handoff_detection_timeout_ms

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_reconnect_control_v2}

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_prepare_next_replay_descriptor}

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_submit_request_v9}
    assert %{active_turn: %{descriptor: %{replay_generation: 0}}} = :sys.get_state(owner_pid)

    assert Gateway.detach_websocket_owner_downstream(
             session,
             remote_state.websocket_owner_lease_token,
             remote_state.websocket_owner_downstream,
             remote_state.opts
           ) in [:suspended, :ok]

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_cancel_downstream}

    assert %{active_turn: nil, suspended_replay: %{provisional_status: :armed}} =
             :sys.get_state(owner_pid)

    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})
    assert {:ok, remote_state} = receive_socket_done(remote_state)
    assert MapSet.size(remote_state.tasks) == 0

    assert [request] = request_logs(setup.pool.id)
    assert [initial_attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert initial_attempt.replay_generation == 0
    assert initial_attempt.status == "retryable_failed"

    assert %RequestReplayEntitlement{status: "armed", closed_at: nil} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request.id)

    {:ok, replay_state} =
      owner_socket(auth, "ws-remote-replay-retry", turn_state, websocket_owner_forwarder_opts: node_client_options)

    assert {:ok, replay_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, replay_state)

    replay_state = receive_native_response_steering_prepared!(replay_state)

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_reconnect_control_v2}
    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_reconnect_control_v2}
    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_consume_replay_reserve}
    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_validate_replay_reserve}
    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_reconnect_control_v2}

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_prepare_next_replay_descriptor}

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_submit_request_v9}

    assert {:push, {:text, replay_frame}, replay_state} = receive_owner_socket_push(replay_state)
    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(replay_frame)
    assert {:ok, replay_state} = receive_owner_socket_complete(replay_state)
    assert {:ok, replay_state} = receive_socket_done(replay_state)

    assert [%Request{id: request_id}] = request_logs(setup.pool.id)
    assert request_id == request.id

    assert [attempt_n, attempt_n_plus_one] =
             Repo.all(
               from(a in Attempt,
                 where: a.request_id == ^request.id,
                 order_by: [asc: a.attempt_number]
               )
             )

    assert {attempt_n.replay_generation, attempt_n_plus_one.replay_generation} == {0, 1}
    assert attempt_n_plus_one.status == "succeeded"
    assert FakeUpstream.count(upstream) == 2

    assert %RequestReplayEntitlement{status: "consumed", closed_at: %DateTime{}} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request.id)

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^request.id and entry.entry_kind == "reservation"
             ),
             :count
           ) == 1

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^request.id and entry.entry_kind == "settlement"
             ),
             :count
           ) == 1

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where: entry.request_id == ^request.id and entry.entry_kind == "release"
             ),
             :count
           ) == 1

    assert [%CodexTurn{status: "succeeded", final_attempt_id: final_attempt_id}] =
             Repo.all(from(turn in CodexTurn, where: turn.request_id == ^request.id))

    assert final_attempt_id == attempt_n_plus_one.id
    assert :ok = FakeUpstream.verify!(upstream)
    assert :ok = CodexResponsesSocket.terminate(:closed, replay_state)
    assert Process.alive?(owner_pid)
  end

  @tag :replay_matrix
  @tag :replay_topology
  @tag :stream_cut_resend
  test "remote owner forwarding persists a lifecycle-only stream cut and admits the byte-identical resend" do
    tool_output_request = [
      valid: true,
      equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}
    ]

    upstream =
      start_upstream(
        # Strict finite scenario: the first connection delivers only lifecycle
        # frames and then drops without a terminal or a close frame; the
        # byte-identical resend is the only other send and must arrive on a
        # replacement connection.
        # provenance: observed findings issue 124 (lifecycle frames, transport close; resend reply synthetic)
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: tool_output_request,
            respond:
              FakeUpstream.websocket_text_frames_then_abrupt_close([
                CodexPooler.JSON.encode!(%{
                  "type" => "response.created",
                  "response" => %{"id" => "resp_remote_stream_cut", "status" => "in_progress"}
                }),
                CodexPooler.JSON.encode!(%{
                  "type" => "response.in_progress",
                  "response" => %{"id" => "resp_remote_stream_cut", "status" => "in_progress"}
                })
              ])
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 2,
            json: tool_output_request,
            respond:
              FakeUpstream.websocket_text_frames([
                CodexPooler.JSON.encode!(%{
                  "type" => "response.completed",
                  "response" => %{
                    "id" => "resp_remote_stream_cut_resend",
                    "status" => "completed",
                    "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
                  }
                })
              ])
          )
        ])
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = Ecto.UUID.generate()
    {:ok, state} = owner_socket(auth, "ws-remote-stream-cut", turn_state)
    {:ok, owner_pid} = WebsocketOwnerSession.lookup(state.codex_session.id)
    remote_node = :"codex_pooler@remote-stream-cut.example"
    ReplayRemoteNodeClient.configure(remote_node, self())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    session =
      state.codex_session
      |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
      |> Repo.update!()

    active_owner_lease(session.id)
    |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
    |> Repo.update!()

    :sys.replace_state(owner_pid, fn owner_state ->
      %{owner_state | owner_instance_id: Atom.to_string(remote_node)}
    end)

    node_client_options = [node_client: ReplayRemoteNodeClient]

    remote_state =
      state
      |> remote_owner_state(remote_node, node_client_options)
      |> Map.put(:codex_session, session)

    thread_id = Ecto.UUID.generate()

    payload =
      websocket_input_payload(
        setup,
        [
          %{
            "type" => "function_call_output",
            "call_id" => "call_remote_stream_cut",
            "output" => "synthetic remote stream cut output sentinel"
          }
        ],
        %{
          "client_metadata" => %{
            "x-codex-turn-metadata" =>
              CodexPooler.JSON.encode!(%{
                "session_id" => thread_id,
                "thread_id" => thread_id,
                "turn_id" => "remote-stream-cut-turn",
                "request_kind" => "turn"
              })
          }
        }
      )

    assert {:ok, remote_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, remote_state)

    remote_state = receive_native_response_steering_prepared!(remote_state)

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_submit_request_v9},
                   @handoff_detection_timeout_ms

    {remote_state, seen_types, error_frame} = receive_owner_frames_until_error(remote_state, [])
    assert ["response.created", "response.in_progress"] = seen_types
    assert %{"type" => "error", "status" => 502} = error_frame

    # The owner-relayed error is the turn's only terminal on the wire: the
    # finishing response task settles without authoring a second error frame.
    assert {remote_state, []} = collect_native_turn_frames!(remote_state)
    assert MapSet.size(remote_state.tasks) == 0

    assert [failed] = request_logs(setup.pool.id)
    assert String.starts_with?(failed.correlation_id, "codex-request:")
    assert {failed.status, failed.last_error_code} == {"failed", "upstream_stream_error"}
    assert [failed_attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^failed.id))

    # The remote owner materialized the request through the owner request
    # callbacks; the observation it carried is persisted on the attempt.
    assert failed_attempt.response_metadata["native_client_retry_observation"] == %{
             "version" => 1,
             "authority_complete" => true,
             "output_item_done_count" => 0,
             "output_item_done_count_saturated" => false,
             "partial_reasoning_seen" => false,
             "first_visible_at" => nil,
             "terminal_seen" => false,
             "terminal_candidate_seen" => false
           }

    assert %{
             "termination_source" => "mint_transport_error",
             "reason" => "closed",
             "terminal_seen" => false
           } = failed_attempt.response_metadata["transport_failure"]

    assert :ok = CodexResponsesSocket.terminate(:closed, remote_state)

    {:ok, retry_state} =
      owner_socket(auth, "ws-remote-stream-cut-retry", turn_state, websocket_owner_forwarder_opts: node_client_options)

    {retry_state, log} =
      with_info_log(fn ->
        assert {:ok, retry_state} =
                 CodexResponsesSocket.handle_in({payload, [opcode: :text]}, retry_state)

        retry_state = receive_native_response_steering_prepared!(retry_state)

        assert_receive {:replay_remote_owner_call, ^remote_node, :remote_submit_request_v9},
                       @handoff_detection_timeout_ms

        assert {:push, {:text, completed_frame}, retry_state} =
                 receive_owner_socket_push(retry_state)

        assert %{
                 "type" => "response.completed",
                 "response" => %{"id" => "resp_remote_stream_cut_resend"}
               } = CodexPooler.JSON.decode!(completed_frame)

        assert {:ok, retry_state} = receive_owner_socket_complete(retry_state)
        assert {:ok, retry_state} = receive_socket_done(retry_state)
        retry_state
      end)

    assert log =~ "websocket client resend admitted stage=websocket_turn_claim"
    assert log =~ "predecessor_shape=identical_resend"
    refute log =~ "websocket replay rejection"
    refute log =~ "sentinel"

    failed_id = failed.id
    assert [%Request{id: ^failed_id}, resend] = request_logs(setup.pool.id)
    assert String.starts_with?(resend.correlation_id, "codex-request-retry:")
    assert resend.request_metadata["client_resend"]["predecessor_request_id"] == failed_id

    {resend, _attempt, _turn, _settlement, _fact} =
      await_forwarding_persistence!(resend.id, session.id, "succeeded")

    assert resend.status == "succeeded"
    assert FakeUpstream.count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
    assert :ok = CodexResponsesSocket.terminate(:closed, retry_state)
  end

  @tag :replay_matrix
  @tag :replay_race
  @tag :replay_topology
  @tag :replay_cleanup
  @tag slow: "boots a real BEAM peer and verifies websocket replay through a non-owner proxy"
  test "real peer owner replays one pre-visible disconnect through the non-owner proxy" do
    ensure_test_distribution_started!()
    assert :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> assert :ok = Sandbox.mode(Repo, :manual) end)

    release_ref = make_ref()

    upstream =
      start_upstream(
        # Strict finite scenario: the real peer owner's first connection closes
        # before any terminal, the replay is the only other send on a
        # replacement connection, and the duplicate retry sends nothing.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}
            ],
            respond:
              FakeUpstream.websocket_close_without_terminal_barrier(
                notify: self(),
                release_ref: release_ref,
                code: 1001,
                reason: "synthetic real peer replay disconnect"
              )
          ),
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 2,
            json: [
              valid: true,
              equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}
            ],
            respond:
              FakeUpstream.websocket_text_frames([
                CodexPooler.JSON.encode!(%{
                  "type" => "response.completed",
                  "response" => %{
                    "id" => "resp_real_peer_replay_complete",
                    "status" => "completed",
                    "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
                  }
                })
              ])
          )
        ])
      )

    setup = gateway_setup(upstream)
    register_unboxed_pool_cleanup!(setup)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    remote_node = start_bridge_peer!(:current, setup.identity, repo: :real)
    turn_state = Ecto.UUID.generate()
    session_header = "real-peer-replay-#{System.unique_integer([:positive])}"
    {session, owner_pid} = start_remote_bridge_owner!(auth, session_header, remote_node, :real)
    assert node(owner_pid) == remote_node
    assert {:error, :owner_unavailable} = WebsocketOwnerSession.lookup(session.id)

    assert {:ok, ^owner_pid} =
             :erpc.call(remote_node, WebsocketOwnerSession, :lookup, [session.id])

    assert node(:erpc.call(remote_node, :erlang, :map_get, [:upstream_pid, :sys.get_state(owner_pid)])) ==
             remote_node

    forwarder_opts = [
      node_client: WebsocketOwnerForwarder.ERPCNodeClient,
      app_node_names: [Atom.to_string(remote_node)]
    ]

    {:ok, state} =
      owner_socket(auth, "ws-real-peer-replay", turn_state,
        session_header: session_header,
        session_header_source: "x-session-id",
        websocket_owner_forwarder_opts: forwarder_opts
      )

    thread_id = Ecto.UUID.generate()

    payload =
      websocket_input_payload(
        setup,
        [
          %{
            "type" => "function_call_output",
            "call_id" => "call_real_peer_replay",
            "output" => "synthetic real peer replay output"
          }
        ],
        %{
          "client_metadata" => %{
            "x-codex-turn-metadata" =>
              CodexPooler.JSON.encode!(%{
                "session_id" => thread_id,
                "thread_id" => thread_id,
                "turn_id" => "real-peer-replay-turn",
                "request_kind" => "turn"
              })
          }
        }
      )

    assert {:ok, state} = CodexResponsesSocket.handle_in({payload, [opcode: :text]}, state)

    state = receive_native_response_steering_prepared!(state)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, upstream_pid, ^release_ref},
                   @handoff_detection_timeout_ms

    remote_owner_state = :erpc.call(remote_node, :sys, :get_state, [owner_pid])
    assert remote_owner_state.codex_session_id == session.id
    assert remote_owner_state.owner_instance_id == Atom.to_string(remote_node)
    assert remote_owner_state.active_turn.descriptor.replay_generation == 0

    assert Gateway.detach_websocket_owner_downstream(
             session,
             state.websocket_owner_lease_token,
             state.websocket_owner_downstream,
             state.opts
           ) in [:suspended, :ok]

    assert %{active_turn: nil, suspended_replay: %{provisional_status: :armed}} =
             :erpc.call(remote_node, :sys, :get_state, [owner_pid])

    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})
    assert {:ok, state} = receive_socket_done(state)
    assert MapSet.size(state.tasks) == 0

    assert [request] = request_logs(setup.pool.id)
    assert [initial_attempt] = Repo.all(from(a in Attempt, where: a.request_id == ^request.id))
    assert initial_attempt.replay_generation == 0
    assert initial_attempt.status == "retryable_failed"

    {:ok, replay_state} =
      owner_socket(auth, "ws-real-peer-replay-retry", turn_state,
        session_header: session_header,
        session_header_source: "x-session-id",
        websocket_owner_forwarder_opts: forwarder_opts
      )

    assert {:ok, replay_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, replay_state)

    assert {:push, {:text, replay_frame}, replay_state} =
             receive_owner_socket_push(replay_state)

    assert %{"type" => "response.completed"} = CodexPooler.JSON.decode!(replay_frame)
    assert {:ok, replay_state} = receive_owner_socket_complete(replay_state)
    assert {:ok, replay_state} = receive_socket_done(replay_state)

    assert [attempt_n, attempt_n_plus_one] =
             Repo.all(
               from(a in Attempt,
                 where: a.request_id == ^request.id,
                 order_by: [asc: a.attempt_number]
               )
             )

    assert {attempt_n.replay_generation, attempt_n_plus_one.replay_generation} == {0, 1}
    assert attempt_n_plus_one.status == "succeeded"
    assert FakeUpstream.count(upstream) == 2

    assert Repo.aggregate(from(r in Request, where: r.id == ^request.id), :count) == 1
    assert Repo.aggregate(from(t in CodexTurn, where: t.request_id == ^request.id), :count) == 1

    for kind <- ["reservation", "settlement", "release"] do
      assert Repo.aggregate(
               from(entry in LedgerEntry,
                 where: entry.request_id == ^request.id and entry.entry_kind == ^kind
               ),
               :count
             ) == 1
    end

    assert [%CodexTurn{status: "succeeded", final_attempt_id: final_attempt_id}] =
             Repo.all(from(turn in CodexTurn, where: turn.request_id == ^request.id))

    assert final_attempt_id == attempt_n_plus_one.id

    assert %RequestReplayEntitlement{status: "consumed", closed_at: %DateTime{}} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request.id)

    {:ok, duplicate_state} =
      owner_socket(auth, "ws-real-peer-replay-duplicate", turn_state,
        session_header: session_header,
        session_header_source: "x-session-id",
        websocket_owner_forwarder_opts: forwarder_opts
      )

    assert {:ok, duplicate_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, duplicate_state)

    assert {:push, {:text, duplicate_frame}, duplicate_state} =
             receive_socket_done(duplicate_state)

    assert CodexPooler.JSON.decode!(duplicate_frame)["error"]["code"] == "duplicate_turn"
    assert FakeUpstream.count(upstream) == 2
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count) == 2
    assert :ok = FakeUpstream.verify!(upstream)

    assert :ok = CodexResponsesSocket.terminate(:closed, duplicate_state)
    assert :ok = CodexResponsesSocket.terminate(:closed, replay_state)
    assert :ok = CodexResponsesSocket.terminate(:closed, state)
    stop_remote_owner!(remote_node, session.id, owner_pid)
  end

  @tag :client_retry_owner_race
  @tag slow: "boots a real peer owner and races two proxy sockets against one durable retry claim"
  test "two proxy downstreams race one client retry through the real peer owner" do
    ensure_test_distribution_started!()
    assert :ok = Sandbox.mode(Repo, :auto)
    on_exit(fn -> assert :ok = Sandbox.mode(Repo, :manual) end)

    release_ref = make_ref()

    terminal =
      CodexPooler.JSON.encode!(%{
        "type" => "response.completed",
        "response" => %{
          "id" => "resp_client_retry_owner_race",
          "status" => "completed",
          "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
        }
      })

    upstream =
      start_upstream(
        FakeUpstream.websocket_terminal_then_close_barrier(
          terminal,
          notify: self(),
          release_ref: release_ref
        )
      )

    setup = gateway_setup(upstream)
    register_unboxed_pool_cleanup!(setup)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    remote_node = start_bridge_peer!(:current, setup.identity, repo: :real)
    session_header = "client-retry-owner-race-#{System.unique_integer([:positive])}"
    {session, owner_pid} = start_remote_bridge_owner!(auth, session_header, remote_node, :real)

    forwarder_opts = [
      node_client: WebsocketOwnerForwarder.ERPCNodeClient,
      app_node_names: [Atom.to_string(remote_node)]
    ]

    turn_state = Ecto.UUID.generate()

    {:ok, first_state} =
      owner_socket(auth, "client-retry-owner-a", turn_state,
        session_header: session_header,
        session_header_source: "x-session-id",
        websocket_owner_forwarder_opts: forwarder_opts
      )

    {:ok, second_state} =
      owner_socket(auth, "client-retry-owner-b", turn_state,
        session_header: session_header,
        session_header_source: "x-session-id",
        websocket_owner_forwarder_opts: forwarder_opts
      )

    thread_id = Ecto.UUID.generate()

    payload =
      websocket_input_payload(
        setup,
        [
          %{
            "type" => "message",
            "role" => "user",
            "content" => [%{"type" => "input_text", "text" => "synthetic retry input"}]
          }
        ],
        %{
          "client_metadata" => %{
            "x-codex-turn-metadata" =>
              CodexPooler.JSON.encode!(%{
                "session_id" => thread_id,
                "thread_id" => thread_id,
                "turn_id" => "client-retry-owner-race",
                "request_kind" => "turn"
              })
          }
        }
      )

    options =
      Gateway.websocket_owner_response_options(
        first_state.opts,
        first_state.codex_session,
        first_state.websocket_owner_lease_token,
        first_state.websocket_owner_downstream
      )
      |> RequestOptions.capture_api_key_runtime_epoch(auth)

    {:ok, prepared} = Service.prepare_websocket_response(payload, options, fn _frame -> :ok end)
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    {:ok, %{request: predecessor}} =
      Accounting.claim_websocket_turn(auth, setup.model, %{
        endpoint: "/backend-api/codex/responses",
        correlation_id: Ecto.UUID.generate(),
        native_client_retry_witness: prepared.native_client_retry_witness
      })

    assert predecessor.native_client_retry_version == 1
    assert predecessor.native_client_retry_digest == prepared.replay_claim_digest

    predecessor_turn =
      Repo.insert!(%CodexTurn{
        codex_session_id: session.id,
        request_id: predecessor.id,
        turn_sequence: 1,
        transport_kind: "websocket",
        semantic_turn_digest: prepared.semantic_turn_key,
        status: "failed",
        error_code: "upstream_stream_error",
        first_visible_output_at: now,
        completed_at: now,
        started_at: now,
        created_at: now,
        updated_at: now
      })

    predecessor_attempt =
      CodexPooler.PoolerFixtures.attempt_fixture(predecessor, setup.assignment, %{
        status: "failed",
        completed_at: now,
        network_error_code: "upstream_stream_error",
        usage_status: "usage_unknown",
        transport: "websocket",
        replay_generation: 0,
        response_metadata: %{
          "transport_failure" => %{
            "phase" => "receive",
            "termination_source" => "peer_close_frame",
            "transport_signal" => "tcp_closed"
          },
          "native_client_retry_observation" => %{
            "version" => 1,
            "authority_complete" => true,
            "output_item_done_count" => 0,
            "output_item_done_count_saturated" => false,
            "partial_reasoning_seen" => true,
            "first_visible_at" => DateTime.to_iso8601(now),
            "terminal_seen" => false,
            "terminal_candidate_seen" => false
          }
        }
      })

    Repo.update!(
      Ecto.Changeset.change(predecessor,
        status: "failed",
        usage_status: "usage_unknown",
        completed_at: now,
        last_error_code: "upstream_stream_error"
      )
    )

    Repo.update!(Ecto.Changeset.change(predecessor_turn, final_attempt_id: predecessor_attempt.id))

    assert {:ok, current_state} =
             CodexResponsesSocket.handle_in({payload, [opcode: :text]}, second_state)

    current_state = receive_native_response_steering_prepared!(current_state)

    assert_receive {:fake_upstream_websocket_barrier, :before_terminal, upstream_pid, ^release_ref},
                   @handoff_detection_timeout_ms

    loser_result = CodexResponsesSocket.handle_in({payload, [opcode: :text]}, first_state)

    assert {:push, {:text, loser_error}, _loser_state} = loser_result

    assert CodexPooler.JSON.decode!(loser_error)["error"]["code"] in [
             "duplicate_turn",
             "owner_busy"
           ]

    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})
    assert {:push, {:text, _frame}, current_state} = receive_owner_socket_push(current_state)
    assert {:ok, current_state} = receive_owner_socket_complete(current_state)
    assert {:ok, _current_state} = receive_socket_done(current_state)

    assert Repo.aggregate(RequestClientRetryLink, :count) == 1

    successor_id = Repo.one!(from l in RequestClientRetryLink, select: l.successor_request_id)
    assert Repo.aggregate(from(a in Attempt, where: a.request_id == ^successor_id), :count) == 1
    assert FakeUpstream.websocket_connection_count(upstream) == 1
    assert node(owner_pid) == remote_node

    {successor, _attempt, _turn, _settlement, _fact} =
      await_forwarding_persistence!(successor_id, session.id, "succeeded")

    assert successor.id == successor_id

    assert Repo.aggregate(
             from(entry in LedgerEntry,
               where:
                 entry.request_id == ^successor_id and entry.entry_kind == "settlement" and
                   entry.amount_status == "recorded"
             ),
             :count
           ) == 1
  end

  @tag :replay_active_reattach
  @tag :replay_matrix
  @tag :replay_topology
  test "healthy active owner rejects an exact retry without attachment mutation" do
    release_ref = make_ref()
    upstream_boundary = terminal_blocking_owner_upstream_boundary(self(), release_ref, "resp_owner_active_reconnect")
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-ws-owner-active-reconnect"

    {:ok, first_state} =
      owner_socket(auth, "ws-owner-active-reconnect-first", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    first_payload =
      websocket_payload(setup, "first owner active reconnect turn", %{
        "request_id" => "ws-owner-active-reconnect-first",
        "client_metadata" => %{
          "turn_id" => "ws-owner-active-reconnect-first",
          "x-codex-turn-metadata" =>
            CodexPooler.JSON.encode!(%{
              "turn_id" => "ws-owner-active-reconnect-first",
              "request_kind" => "turn"
            })
        }
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    {first_state, owner_worker_pid} = assert_blocking_owner_upstream_received!(first_state, release_ref)
    assert MapSet.size(first_state.tasks) == 1
    [response_task_pid] = MapSet.to_list(first_state.tasks)

    {:ok, second_state} = owner_socket(auth, "ws-owner-active-reconnect-second", turn_state)
    assert second_state.websocket_owner_downstream.epoch == 2
    assert second_state.websocket_owner_active_turn_reconnect? == true

    assert %{active_turn: %{descriptor: %{kind: :native} = active_descriptor}} =
             :sys.get_state(second_state.websocket_owner_pid)

    assert active_descriptor.semantic_turn_key ==
             :crypto.hash(
               :sha256,
               second_state.codex_session.id <> <<0>> <> "ws-owner-active-reconnect-first"
             )

    try do
      assert [in_progress_request] = request_logs(setup.pool.id)
      assert_native_turn_correlation!(in_progress_request.correlation_id)
      assert in_progress_request.status == "in_progress"

      {replay_result, replay_log} =
        with_info_log(fn ->
          CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, second_state)
        end)

      assert {:push, {:text, duplicate_error}, ^second_state} = replay_result
      assert CodexPooler.JSON.decode!(duplicate_error)["error"]["code"] == "duplicate_turn"

      assert event_count(replay_log, WebsocketConnectionLogger.reconnect_disposition_message()) ==
               1

      assert replay_log =~ "reconnect_disposition=identity_rejected"

      assert second_state.websocket_owner_active_turn_reconnect? == true
      assert MapSet.size(second_state.tasks) == 0
      assert length(request_logs(setup.pool.id)) == 1

      assert length(request_logs(setup.pool.id)) == 1
    after
      {:ok, owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)
      Sandbox.allow(Repo, self(), owner_pid)
      send(owner_worker_pid, {:blocking_owner_upstream_release, release_ref})

      assert {:push, {:text, terminal_frame}, first_state} =
               receive_owner_socket_push(first_state)

      assert CodexPooler.JSON.decode!(terminal_frame)["type"] == "response.completed"
      assert {:ok, first_state} = receive_owner_socket_complete(first_state)
      first_state = receive_receiver_delivery_gap_result(response_task_pid, first_state)

      assert {:ok, first_state} =
               acknowledge_response_task_delivery_if_pending(first_state, response_task_pid)

      assert_response_task_stopped!(first_state, response_task_pid)
      assert :ok = CodexResponsesSocket.terminate(:closed, first_state)
      assert :ok = CodexResponsesSocket.terminate(:closed, second_state)
      await_owner_cleanup!(first_state.codex_session.id)
    end
  end

  @tag :replay_protocol_v2
  @tag :replay_topology
  test "router upgrade carries typed RequestOptions through V2 healthy duplicate" do
    upstream =
      start_upstream(
        FakeUpstream.websocket_text_frames([
          CodexPooler.JSON.encode!(%{
            "type" => "response.created",
            "response" => %{"id" => "resp_router_v2"}
          })
        ])
      )

    setup = gateway_setup(upstream)
    port = start_public_endpoint!()
    turn_state = "router-v2-typed-options"

    payload =
      websocket_payload(setup, "router typed options", %{
        "request_id" => "router-v2-typed-options",
        "client_metadata" => %{
          "turn_id" => "router-v2-typed-options",
          "x-codex-turn-metadata" =>
            CodexPooler.JSON.encode!(%{
              "turn_id" => "router-v2-typed-options",
              "request_kind" => "turn"
            })
        }
      })

    sockets_before_first = WebsocketCleanupFence.listener_sockets()
    {first_conn, first_ws, first_ref} = public_websocket_connect!(port, setup, turn_state)
    first_socket = WebsocketCleanupFence.await_new_listener_socket!(sockets_before_first)
    {first_conn, first_ws} = public_websocket_send_text!(first_conn, first_ws, first_ref, payload)
    _ = public_websocket_receive_text!(first_conn, first_ws, first_ref)

    sockets_before_retry = WebsocketCleanupFence.listener_sockets()
    {retry_conn, retry_ws, retry_ref} = public_websocket_connect!(port, setup, turn_state)
    retry_socket = WebsocketCleanupFence.await_new_listener_socket!(sockets_before_retry)
    {retry_conn, retry_ws} = public_websocket_send_text!(retry_conn, retry_ws, retry_ref, payload)

    {_retry_conn, _retry_ws, error} =
      public_websocket_receive_text!(retry_conn, retry_ws, retry_ref)

    assert CodexPooler.JSON.decode!(error)["error"]["code"] == "duplicate_turn"

    {_result, cleanup_log} =
      ExUnit.CaptureLog.with_log([level: :warning], fn ->
        Mint.HTTP.close(first_conn)
        Mint.HTTP.close(retry_conn)

        # A raw client close starts asynchronous server-side detach. Keep the
        # session owner alive until both exact sockets have finished using it.
        WebsocketCleanupFence.await_listener_socket_cleanup!(first_socket)
        WebsocketCleanupFence.await_listener_socket_cleanup!(retry_socket)

        session = Repo.one!(from session in CodexSession, where: session.pool_id == ^setup.pool.id)

        case WebsocketOwnerSession.lookup(session.id) do
          {:ok, owner_pid} -> stop_retirable_owner!(owner_pid)
          {:error, :owner_unavailable} -> :ok
        end
      end)

    refute cleanup_log =~ "websocket owner lifecycle recovery failed"
    refute cleanup_log =~ "websocket owner detach failed"
    assert cleanup_log |> WebsocketCleanupFence.without_deferred_cleanup() |> String.trim() == ""
  end

  @tag :replay_race
  @tag :replay_topology
  @tag :findings116
  test "active owner reconnect rejects ambiguous frames while prewarm remains local and neutral" do
    for route <- [:direct, :proxy] do
      assert_active_reconnect_frame_matrix(route)
    end
  end

  @tag :findings116
  test "pending replacement prewarm stays local and preserves the handoff in both topologies" do
    for route <- [:direct, :proxy] do
      assert_pending_replacement_prewarm_neutral(route)
    end
  end

  @tag :findings116
  test "cancelled owner reconnect admits one edited replacement only after fenced readiness" do
    upstream_boundary = reconnect_handoff_owner_upstream_boundary(self())
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-ws-owner-edited-replacement"

    {:ok, first_state} =
      owner_socket(auth, "ws-owner-edited-replacement-a", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    first_payload =
      websocket_payload(setup, "edited replacement predecessor", %{
        "request_id" => "ws-owner-edited-replacement-a",
        "client_metadata" => %{"turn_id" => "ws-owner-edited-replacement-a"}
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    first_state = receive_native_response_steering_prepared!(first_state)

    assert_receive {:controller_handoff_predecessor_started, first_worker_pid},
                   @blocking_owner_receive_timeout_ms

    {:ok, owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)
    owner_upstream_pid = :sys.get_state(owner_pid).upstream_pid

    assert :ok =
             WebsocketOwnerSession.detach_downstream(
               owner_pid,
               first_state.websocket_owner_downstream
             )

    assert %{
             active_turn: %{
               descriptor: %{kind: :native},
               canceled_result: _canceled_result
             }
           } = :sys.get_state(owner_pid)

    {:ok, replacement_state} =
      owner_socket(auth, "ws-owner-edited-replacement-b", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    cancelled_equal_payload =
      websocket_payload(setup, "cancelled equal predecessor replay", %{
        "request_id" => "ws-owner-edited-replacement-a",
        "client_metadata" => %{"turn_id" => "ws-owner-edited-replacement-a"}
      })

    {cancelled_equal_result, cancelled_equal_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in(
          {cancelled_equal_payload, [opcode: :text]},
          replacement_state
        )
      end)

    assert {:push, {:text, cancelled_equal_error}, ^replacement_state} =
             cancelled_equal_result

    assert CodexPooler.JSON.decode!(cancelled_equal_error)["error"]["code"] == "owner_busy"

    assert event_count(
             cancelled_equal_log,
             WebsocketConnectionLogger.reconnect_disposition_message()
           ) == 1

    assert cancelled_equal_log =~ "reconnect_disposition=owner_busy"
    assert length(request_logs(setup.pool.id)) == 1

    replacement_payload =
      websocket_payload(setup, "edited replacement successor", %{
        "request_id" => "ws-owner-edited-replacement-b",
        "client_metadata" => %{"turn_id" => "ws-owner-edited-replacement-b"}
      })

    assert {:ok, pending_state} =
             CodexResponsesSocket.handle_in(
               {replacement_payload, [opcode: :text]},
               replacement_state
             )

    assert is_map(pending_state.websocket_owner_pending_handoff)
    assert MapSet.size(pending_state.tasks) == 0
    assert length(request_logs(setup.pool.id)) == 1

    assert {:ok, ^pending_state} =
             CodexResponsesSocket.handle_in(
               {replacement_payload, [opcode: :text]},
               pending_state
             )

    third_payload =
      websocket_payload(setup, "third pending replacement", %{
        "request_id" => "ws-owner-edited-replacement-d",
        "client_metadata" => %{"turn_id" => "ws-owner-edited-replacement-d"}
      })

    {third_result, third_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in(
          {third_payload, [opcode: :text]},
          pending_state
        )
      end)

    assert {:push, {:text, third_error}, ^pending_state} = third_result

    assert CodexPooler.JSON.decode!(third_error)["error"]["code"] == "owner_busy"
    assert event_count(third_log, WebsocketConnectionLogger.reconnect_disposition_message()) == 1
    assert third_log =~ "reconnect_disposition=owner_busy"
    assert length(request_logs(setup.pool.id)) == 1

    # The predecessor upstream never finishes cancelling, so readiness can only
    # come from the owner's soft handoff timeout (1 s by default and not
    # configurable through the socket). Fire that timer now; the fencing under
    # test is the pending state asserted above, not the wait for the timer.
    owner_pending = :sys.get_state(owner_pid).pending_handoff
    assert %{status: :waiting, control_ref: control_ref, soft_token: soft_token} = owner_pending
    send(owner_pid, {:websocket_owner_handoff_soft_timeout, control_ref, soft_token})

    assert_receive {:websocket_owner_handoff_ready, _, _, _, _, _} = ready,
                   @handoff_detection_timeout_ms

    assert {:ok, admitted_state} = CodexResponsesSocket.handle_info(ready, pending_state)
    assert admitted_state.websocket_owner_pending_handoff == nil
    assert MapSet.size(admitted_state.tasks) == 1

    admitted_state = receive_native_response_steering_prepared!(admitted_state)

    assert_receive {:controller_handoff_replacement_started, 2},
                   @handoff_detection_timeout_ms

    assert length(request_logs(setup.pool.id)) == 2

    assert {:ok, admitted_state} = receive_owner_socket_complete(admitted_state)
    assert {:ok, admitted_state} = receive_socket_done(admitted_state)

    assert [predecessor, replacement] = request_logs(setup.pool.id)
    assert predecessor.last_error_code == "client_disconnected"
    assert replacement.status == "succeeded"
    assert predecessor.correlation_id != replacement.correlation_id

    following_payload =
      websocket_payload(setup, "following replacement turn", %{
        "request_id" => "ws-owner-edited-replacement-c",
        "client_metadata" => %{"turn_id" => "ws-owner-edited-replacement-c"}
      })

    assert {:ok, following_state} =
             CodexResponsesSocket.handle_in(
               {following_payload, [opcode: :text]},
               admitted_state
             )

    following_state = receive_native_response_steering_prepared!(following_state)

    assert_receive {:controller_handoff_replacement_started, 3},
                   @handoff_detection_timeout_ms

    assert {:ok, following_state} = receive_owner_socket_complete(following_state)
    assert {:ok, following_state} = receive_socket_done(following_state)

    assert [_predecessor, _replacement, following] = request_logs(setup.pool.id)
    assert following.status == "succeeded"

    assert {:ok, ^owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)
    assert :sys.get_state(owner_pid).upstream_pid == owner_upstream_pid
    refute inspect(request_logs(setup.pool.id)) =~ "previous_response_generation_mismatch"

    assert Repo.aggregate(
             from(attempt in Attempt,
               join: request in Request,
               on: request.id == attempt.request_id,
               where: request.pool_id == ^setup.pool.id
             ),
             :count
           ) ==
             3

    assert Repo.aggregate(
             from(turn in CodexTurn,
               where: turn.codex_session_id == ^first_state.codex_session.id
             ),
             :count
           ) == 3

    refute Process.alive?(first_worker_pid)
    CodexResponsesSocket.terminate(:closed, first_state)
    CodexResponsesSocket.terminate(:closed, following_state)
  end

  @tag :findings116
  test "pending edited replacement socket close cancels once without replacement rows or leaks" do
    private_sentinel = "REPLAY_PRIVATE_PENDING_CLOSE_SENTINEL"
    upstream_boundary = reconnect_handoff_owner_upstream_boundary(self())
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-ws-owner-pending-close"

    {:ok, first_state} =
      owner_socket(auth, "ws-owner-pending-close-a", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    first_payload =
      websocket_payload(setup, "pending close predecessor", %{
        "request_id" => "ws-owner-pending-close-a",
        "client_metadata" => %{"turn_id" => "ws-owner-pending-close-a"}
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    first_state = receive_native_response_steering_prepared!(first_state)

    assert_receive {:controller_handoff_predecessor_started, predecessor_pid},
                   @blocking_owner_receive_timeout_ms

    {:ok, owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)

    assert :ok =
             WebsocketOwnerSession.detach_downstream(
               owner_pid,
               first_state.websocket_owner_downstream
             )

    parent = self()

    socket_pid =
      spawn(fn ->
        receive do
          :start ->
            {:ok, state} =
              owner_socket(auth, "ws-owner-pending-close-b", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

            receive do
              {:frame, payload} ->
                {:ok, pending_state} =
                  CodexResponsesSocket.handle_in({payload, [opcode: :text]}, state)

                pending = pending_state.websocket_owner_pending_handoff
                capability_pid = pending.prepared.provenance.capability.server
                send(parent, {:pending_close_socket_ready, self(), capability_pid})

                receive do
                  :terminate ->
                    :ok = CodexResponsesSocket.terminate(:closed, pending_state)
                end
            end
        end
      end)

    Sandbox.allow(Repo, self(), socket_pid)
    socket_monitor = Process.monitor(socket_pid)
    send(socket_pid, :start)

    replacement_payload =
      websocket_payload(setup, private_sentinel, %{
        "request_id" => "ws-owner-pending-close-b",
        "client_metadata" => %{"turn_id" => "ws-owner-pending-close-b"}
      })

    classification_log =
      capture_info_log(fn ->
        send(socket_pid, {:frame, replacement_payload})

        assert_receive {:pending_close_socket_ready, ^socket_pid, capability_pid},
                       @handoff_detection_timeout_ms

        Process.put(:pending_close_capability_pid, capability_pid)
      end)

    capability_pid = Process.delete(:pending_close_capability_pid)
    capability_monitor = Process.monitor(capability_pid)
    owner_pending = :sys.get_state(owner_pid).pending_handoff

    assert length(request_logs(setup.pool.id)) == 1

    assert event_count(
             classification_log,
             WebsocketConnectionLogger.reconnect_disposition_message()
           ) == 1

    assert classification_log =~ "reconnect_disposition=replacement_handoff"
    refute classification_log =~ private_sentinel

    close_log =
      capture_info_log(fn ->
        send(socket_pid, :terminate)

        assert_receive {:DOWN, ^socket_monitor, :process, ^socket_pid, :normal},
                       @handoff_detection_timeout_ms
      end)

    assert_receive {:DOWN, ^capability_monitor, :process, ^capability_pid, :normal},
                   @handoff_detection_timeout_ms

    assert event_count(close_log, WebsocketConnectionLogger.handoff_outcome_message()) == 1
    assert close_log =~ "handoff_outcome=socket_closed"
    refute close_log =~ private_sentinel
    assert %{pending_handoff: nil} = :sys.get_state(owner_pid)

    send(
      owner_pid,
      {:websocket_owner_handoff_soft_timeout, owner_pending.control_ref, owner_pending.soft_token}
    )

    send(
      owner_pid,
      {:websocket_owner_handoff_absolute_timeout, owner_pending.control_ref, owner_pending.absolute_token}
    )

    send(
      socket_pid,
      {:websocket_owner_handoff_ready, "stale", 99, self(), socket_pid, make_ref()}
    )

    assert %{pending_handoff: nil} = :sys.get_state(owner_pid)

    assert [predecessor] = request_logs(setup.pool.id)

    assert Repo.aggregate(
             from(attempt in Attempt, where: attempt.request_id == ^predecessor.id),
             :count
           ) == 1

    assert Repo.aggregate(
             from(turn in CodexTurn, where: turn.request_id == ^predecessor.id),
             :count
           ) == 1

    assert Enum.all?(
             Repo.all(from(entry in LedgerEntry, where: entry.pool_id == ^setup.pool.id)),
             fn entry ->
               entry.request_id == predecessor.id
             end
           )

    refute Process.alive?(predecessor_pid)
    CodexResponsesSocket.terminate(:closed, first_state)
  end

  test "stuck edited replacement times out once without replacement rows" do
    private_sentinel = "REPLAY_PRIVATE_TIMEOUT_SENTINEL"
    upstream_boundary = reconnect_handoff_owner_upstream_boundary(self())
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-ws-owner-handoff-timeout"

    # The test drives both handoff deadlines with explicit token messages. The
    # owner's own timers stay far beyond every detection budget so a real
    # deadline cannot fail the handoff while the predecessor is still settling
    # after the soft timeout, which takes well over 100 ms under load.
    {:ok, first_state} =
      owner_socket(auth, "ws-owner-handoff-timeout-a", turn_state,
        websocket_owner_forwarder_opts: [
          upstream: upstream_boundary,
          handoff_soft_timeout_ms: @signal_driven_handoff_soft_timeout_ms,
          handoff_absolute_timeout_ms: @signal_driven_handoff_absolute_timeout_ms
        ]
      )

    first_payload =
      websocket_payload(setup, "timeout predecessor", %{
        "request_id" => "ws-owner-handoff-timeout-a",
        "client_metadata" => %{"turn_id" => "ws-owner-handoff-timeout-a"}
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    first_state = receive_native_response_steering_prepared!(first_state)

    assert_receive {:controller_handoff_predecessor_started, _predecessor_pid},
                   @blocking_owner_receive_timeout_ms

    {:ok, owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)

    assert :ok =
             WebsocketOwnerSession.detach_downstream(
               owner_pid,
               first_state.websocket_owner_downstream
             )

    {:ok, replacement_state} =
      owner_socket(auth, "ws-owner-handoff-timeout-b", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    replacement_payload =
      websocket_payload(setup, private_sentinel, %{
        "request_id" => "ws-owner-handoff-timeout-b",
        "client_metadata" => %{"turn_id" => "ws-owner-handoff-timeout-b"}
      })

    owner_monitor = Process.monitor(owner_pid)
    assert {:ok, ^owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)
    assert Process.alive?(owner_pid)

    assert {:ok, pending_state} =
             CodexResponsesSocket.handle_in(
               {replacement_payload, [opcode: :text]},
               replacement_state
             )

    owner_pending = :sys.get_state(owner_pid).pending_handoff
    soft_timeout_sent_at = System.monotonic_time(:millisecond)

    send(
      owner_pid,
      {:websocket_owner_handoff_soft_timeout, owner_pending.control_ref, owner_pending.soft_token}
    )

    assert length(request_logs(setup.pool.id)) == 1
    assert_receive {:websocket_owner_handoff_ready, _, _, _, _, _}, @handoff_detection_timeout_ms

    CodexPooler.TestDiagnostics.puts("handoff soft_timeout_to_ready_ms=#{System.monotonic_time(:millisecond) - soft_timeout_sent_at}")

    owner_pending = :sys.get_state(owner_pid).pending_handoff

    send(
      owner_pid,
      {:websocket_owner_handoff_absolute_timeout, owner_pending.control_ref, owner_pending.absolute_token}
    )

    {timeout_result, timeout_log} =
      with_info_log(fn ->
        assert_receive {:websocket_owner_handoff_failed, _, _, _, _, _, :owner_forward_timeout} =
                         failed,
                       @handoff_detection_timeout_ms

        CodexResponsesSocket.handle_info(failed, pending_state)
      end)

    assert {:push, {:text, timeout_error}, timeout_state} = timeout_result
    assert CodexPooler.JSON.decode!(timeout_error)["error"]["code"] == "owner_forward_timeout"
    assert timeout_state.websocket_owner_pending_handoff == nil
    assert event_count(timeout_log, WebsocketConnectionLogger.handoff_outcome_message()) == 1
    assert timeout_log =~ "handoff_outcome=timeout"
    refute timeout_log =~ private_sentinel
    assert length(request_logs(setup.pool.id)) == 1

    assert_receive {:DOWN, ^owner_monitor, :process, ^owner_pid, :normal},
                   @handoff_detection_timeout_ms

    assert {:error, :owner_unavailable} =
             WebsocketOwnerSession.lookup(timeout_state.codex_session.id)
  end

  @tag :replay_matrix
  @tag :replay_race
  test "a pre-visible tool continuation disconnect arms its replay before the released client's first retry" do
    assert_previsible_disconnect_replays_retry(fn thread_id, model ->
      %{
        "type" => "response.create",
        "model" => model,
        "client_metadata" => %{
          "x-codex-turn-metadata" =>
            CodexPooler.JSON.encode!(%{
              "session_id" => thread_id,
              "thread_id" => thread_id,
              "turn_id" => "previsible-retry-tool-continuation",
              "request_kind" => "turn"
            })
        },
        "input" => [
          %{
            "type" => "function_call_output",
            "call_id" => "call_previsible_retry",
            "output" => "synthetic previsible retry output"
          }
        ],
        "stream" => true,
        "generate" => true
      }
    end)
  end

  @tag :replay_matrix
  @tag :replay_race
  test "a pre-visible post-compaction final disconnect arms its replay before the released client's first retry" do
    assert_previsible_disconnect_replays_retry(fn thread_id, model ->
      %{
        "type" => "response.create",
        "model" => model,
        "client_metadata" => %{
          "x-codex-turn-metadata" =>
            CodexPooler.JSON.encode!(%{
              "session_id" => thread_id,
              "thread_id" => thread_id,
              "turn_id" => "previsible-retry-compact-final",
              "request_kind" => "turn"
            })
        },
        "input" => [
          %{"type" => "compaction", "encrypted_content" => "synthetic-previsible-retry-compaction"}
        ],
        "stream" => true,
        "generate" => true
      }
    end)
  end

  # The released Codex client sends every turn after the first on a socket as an
  # anchored delta; after a reconnect it resends that turn as full history
  # without the anchor (measured with the released client, findings#232 row
  # 232-160). The armed replay must recognise that resend as the same request.
  @tag :replay_matrix
  @tag :replay_race
  test "the released client's full-history resend of a pre-visible incremental turn redeems its replay" do
    :full_history |> incremental_previsible_scenario() |> assert_incremental_replay_redeemed!()
  end

  # The released client sends a tool continuation the moment the previous
  # response completes, while the socket still tracks that turn's response task,
  # so the frame is queued and started when the task retires. That dequeue used
  # to skip the owner's replay preflight: the turn ran without its replay binding,
  # a cut before any output settled it `client_disconnected` with no entitlement,
  # and the resend was never a replay (findings#232 row 232-181, measured with
  # the released Codex client at a 0 ms gap between the two turns).
  @tag :replay_matrix
  @tag :replay_race
  test "a pre-visible incremental turn sent the moment the previous turn completes still arms the replay its resend redeems" do
    :full_history |> incremental_previsible_scenario(:immediate) |> assert_incremental_replay_redeemed!()
  end

  defp assert_incremental_replay_redeemed!(%{setup: setup, upstream: upstream, request_id: request_id, retry_result: retry_result, armed: armed}) do
    assert {armed, retry_result["type"], get_in(retry_result, ["error", "code"])} ==
             {:armed, "response.completed", nil}

    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
    assert %Request{status: "succeeded"} = Repo.get!(Request, request_id)

    assert [%Attempt{replay_generation: 0, status: "retryable_failed"}, %Attempt{replay_generation: 1, status: "succeeded"}] =
             Repo.all(from(a in Attempt, where: a.request_id == ^request_id, order_by: [asc: a.attempt_number]))

    assert %RequestReplayEntitlement{status: "consumed"} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request_id)

    assert Repo.all(from(l in LedgerEntry, where: l.request_id == ^request_id, select: l.entry_kind)) |> Enum.frequencies() ==
             %{"reservation" => 1, "settlement" => 1, "release" => 1}

    assert length(request_logs(setup.pool.id)) == 2
    assert FakeUpstream.count(upstream) == 3

    replayed = upstream |> FakeUpstream.requests() |> List.last() |> Map.fetch!(:json)
    refute Map.has_key?(replayed, "previous_response_id")
    assert :ok = FakeUpstream.verify!(upstream)
  end

  @tag :replay_matrix
  @tag :replay_race
  test "a full-history resend whose trailing items differ from the armed incremental turn stays a duplicate" do
    %{setup: setup, upstream: upstream, request_id: request_id, retry_result: retry_result, armed: armed} =
      incremental_previsible_scenario(:altered_tail)

    assert {armed, retry_result["type"], get_in(retry_result, ["error", "code"])} ==
             {:armed, "error", "duplicate_turn"}

    assert %RequestReplayEntitlement{status: "armed"} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request_id)

    assert length(request_logs(setup.pool.id)) == 2
    assert FakeUpstream.count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
  end

  # `response.created` and `response.in_progress` show the client nothing: the
  # released client maps the first to a bare Created event and ignores the
  # second. A cut after only those frames is still pre-visible, so the owner
  # arms the replay and the byte-identical resend is served (findings#232 row
  # 232-161).
  @tag :replay_matrix
  @tag :replay_race
  test "a disconnect after only response.created and response.in_progress still arms the replay the identical resend redeems" do
    release_ref = make_ref()
    created = %{"type" => "response.created", "response" => %{"id" => "resp_lifecycle_cut", "status" => "in_progress", "output" => []}}
    in_progress = %{"type" => "response.in_progress", "response" => %{"id" => "resp_lifecycle_cut", "status" => "in_progress", "output" => []}}

    upstream =
      start_upstream(
        # provenance: observed findings#232 row 232-161 (released Codex client cut after response.created/in_progress)
        FakeUpstream.strict_sequence([
          strict_native_request(
            1,
            FakeUpstream.barrier_websocket_frames(
              [CodexPooler.JSON.encode!(created), CodexPooler.JSON.encode!(in_progress)],
              notify: self(),
              release_ref: release_ref
            )
          ),
          strict_native_request(2, FakeUpstream.websocket_text_frames([completed_frame("resp_lifecycle_cut_replayed")]))
        ])
      )

    setup = gateway_setup(upstream)
    _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
    turn_state = Ecto.UUID.generate()
    thread_id = Ecto.UUID.generate()
    raw_payload = CodexPooler.JSON.encode!(native_turn_payload(thread_id, setup.model.exposed_model_id, "lifecycle-cut-turn", 100, [synthetic_user_item("lifecycle cut")]))
    port = start_public_endpoint!()

    {conn, websocket, ref} = public_websocket_connect!(port, setup, turn_state)
    {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, raw_payload)

    for ordinal <- [0, 1] do
      assert_receive {:fake_upstream_frame_barrier, ^ordinal, _handler, ^release_ref}, @handoff_detection_timeout_ms
      assert :ok = FakeUpstream.release_frame(upstream, release_ref)
    end

    assert_receive {:fake_upstream_frame_barrier, 2, _handler, ^release_ref}, @handoff_detection_timeout_ms
    {conn, websocket, first} = public_websocket_receive_text!(conn, websocket, ref)
    {conn, _websocket, second} = public_websocket_receive_text!(conn, websocket, ref)

    assert Enum.map([first, second], &CodexPooler.JSON.decode!(&1)["type"]) == ["response.created", "response.in_progress"]
    assert [%Request{id: request_id, status: "in_progress"}] = request_logs(setup.pool.id)
    visible_before_cut = Repo.get_by!(CodexTurn, request_id: request_id).first_visible_output_at

    retry_deadline_ms = System.monotonic_time(:millisecond) + released_client_stream_retry_ms()
    _result = Mint.HTTP.close(conn)
    armed_before_retry = await_replay_armed(request_id, retry_deadline_ms)

    {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)
    {retry_conn, retry_websocket} = public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, raw_payload)
    {retry_conn, retry_websocket, retry_result} = receive_until_terminal!(retry_conn, retry_websocket, retry_ref)

    assert {armed_before_retry, retry_result["type"], get_in(retry_result, ["error", "code"])} ==
             {:armed, "response.completed", nil}

    assert is_nil(visible_before_cut)
    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
    assert [%Request{id: ^request_id, status: "succeeded"}] = request_logs(setup.pool.id)

    assert [%Attempt{replay_generation: 0, status: "retryable_failed"}, %Attempt{replay_generation: 1, status: "succeeded"}] =
             pool_attempts(setup.pool.id)

    assert %RequestReplayEntitlement{status: "consumed"} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request_id)

    assert pool_ledger_entries(setup.pool.id) |> Enum.map(& &1.entry_kind) |> Enum.frequencies() ==
             %{"reservation" => 1, "settlement" => 1, "release" => 1}

    assert FakeUpstream.count(upstream) == 2
    _released = FakeUpstream.release_remaining_frames(upstream, release_ref)
    assert :ok = FakeUpstream.verify!(upstream)
    _result = Mint.HTTP.close(retry_conn)
    _websocket = retry_websocket
  end

  # A turn whose provider refusal went out as the final wrapped 400 is never
  # served again; its resend used to be refused `409 duplicate_turn`, and the
  # released client's in-band compaction, which resends a refused compaction
  # frame five more times, ended showing that duplicate refusal instead of the
  # provider's (findings#254 row 254-100, released Codex client). The resend now gets
  # the same refusal back, without a dispatch, a reservation or a request row.
  for {label, provider_status, provider_error} <- [
        {"codeless 404", 404, %{"type" => "invalid_request_error", "message" => "Refused 'private-refusal-sentinel'."}},
        {"validation 400", 400,
         %{
           "type" => "invalid_request_error",
           "code" => "unsupported_value",
           "param" => "reasoning.effort",
           "message" => "Unsupported value: 'private-refusal-sentinel'. Supported values are: 'low', 'medium' and 'high'."
         }}
      ] do
    @tag :replay_matrix
    @tag provider_status: provider_status, provider_error: provider_error
    test "the resend of a turn that ended in a final #{label} provider refusal gets that refusal again, never a dispatch", %{
      provider_status: provider_status,
      provider_error: provider_error
    } do
      refusal = CodexPooler.JSON.encode!(%{"type" => "error", "status" => provider_status, "error" => provider_error})

      upstream =
        start_upstream(
          # provenance: observed findings#254 row 254-100 (released Codex client in-band compaction refused by the provider, resent five times)
          FakeUpstream.strict_sequence([strict_native_request(1, FakeUpstream.websocket_text_frames([refusal]))])
        )

      setup = gateway_setup(upstream)
      _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
      turn_state = Ecto.UUID.generate()
      raw_payload = CodexPooler.JSON.encode!(native_turn_payload(Ecto.UUID.generate(), setup.model.exposed_model_id, "refused-turn", 100, [synthetic_user_item("refused turn")]))
      port = start_public_endpoint!()

      {conn, websocket, ref} = public_websocket_connect!(port, setup, turn_state)
      {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, raw_payload)
      {conn, _websocket, original} = receive_until_terminal!(conn, websocket, ref)
      _result = Mint.HTTP.close(conn)

      assert %{"type" => "error", "status" => 400, "error" => %{"code" => _code, "message" => _message}} = original
      refute CodexPooler.JSON.encode!(original) =~ "private-refusal-sentinel"
      assert [%Request{id: request_id}] = request_logs(setup.pool.id)
      assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)

      resends =
        for _resend <- 1..2 do
          {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)
          {retry_conn, retry_websocket} = public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, raw_payload)
          {retry_conn, _retry_websocket, resend} = receive_until_terminal!(retry_conn, retry_websocket, retry_ref)
          _result = Mint.HTTP.close(retry_conn)
          resend
        end

      assert resends == [original, original]
      assert [%Request{id: ^request_id, status: "failed"}] = request_logs(setup.pool.id)
      assert [%Attempt{status: "failed"}] = pool_attempts(setup.pool.id)
      assert pool_ledger_entries(setup.pool.id) |> Enum.map(& &1.entry_kind) |> Enum.frequencies() == %{"reservation" => 1, "settlement" => 1, "release" => 1}
      assert FakeUpstream.count(upstream) == 1
      assert :ok = FakeUpstream.verify!(upstream)
    end
  end

  # A request replayed under its entitlement takes no further attempt, so a
  # replay whose credentials the provider rejects ends as that failure instead
  # of refreshing the token for a retry that could not be recorded.
  for rejection <- [:handshake, :first_event] do
    @tag :replay_matrix
    @tag :replay_topology
    @tag rejection: rejection
    test "a replay whose credentials the provider rejects on the #{rejection} settles as failed", %{rejection: rejection} do
      assert_rejected_replay_settles!(rejection)
    end
  end

  # In production a pre-visible cut during a database connection-checkout stall
  # settled `client_disconnected` post-visible and every resend was refused: the
  # closing socket read the owner lease from the database before it asked the
  # owner to arm the replay, and while that read waited the provider's first
  # output reached the owner, which committed it as visible for a client that
  # was already gone (findings#232 row 232-202). The early arm call now goes to
  # the owner without a database read, so the owner suspends the turn before it
  # can relay that output; here a shared-connection holder stands in for the
  # stall and the output is released while it holds.
  @tag :replay_matrix
  @tag :replay_race
  @tag slow: "holds the shared sandbox connection for 300 ms to stand in for a production connection-checkout stall"
  test "a pre-visible cut during a database stall arms the replay before the provider's first output commits visibility" do
    %{
      setup: setup,
      upstream: upstream,
      release_ref: stalled_release_ref,
      request_id: request_id,
      armed: armed,
      visible_before_retry: visible_before_retry,
      retry_result: retry_result
    } = stalled_previsible_cut(300)

    assert {armed, visible_before_retry, retry_result["type"], get_in(retry_result, ["error", "code"])} == {:armed, nil, "response.completed", nil}
    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
    assert [%Request{id: ^request_id, status: "succeeded"}] = request_logs(setup.pool.id)

    assert [%Attempt{replay_generation: 0, status: "retryable_failed"}, %Attempt{replay_generation: 1, status: "succeeded"}] =
             pool_attempts(setup.pool.id)

    assert %RequestReplayEntitlement{status: "consumed"} = Repo.get_by!(RequestReplayEntitlement, request_id: request_id)
    assert FakeUpstream.count(upstream) == 2
    _released = FakeUpstream.release_remaining_frames(upstream, stalled_release_ref)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  # A connection-checkout stall long enough for the pool to drop the queued
  # checkout makes the early arm's transaction raise. The owner arms inside its
  # own call, so that failure must come back as a failed suspension, which keeps
  # the turn attached for the socket's ordinary detach after its drain, not as an
  # exception that stops the owner and every turn it holds. The test sandbox no
  # longer drops a queued checkout below 10 s (`queue_target: 5_000`), so the
  # owner's first arm runs the real `RequestReplay.arm/1` against a test-owned
  # Repo instance whose only connection this test holds and whose queue drops a
  # waiter after a few milliseconds: the same `DBConnection.ConnectionError` a
  # production pool raises. The provider's output stays held, so the ordinary
  # detach arms on the sandbox and the resend is served as the turn's successor.
  @tag :replay_matrix
  @tag :replay_race
  test "a replay arm that cannot check out a database connection fails the suspension without stopping the owner" do
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        cut = open_previsible_cut!(held_output?: false)
        unavailable_repo = hold_unavailable_repo!()
        codex_session_id = Repo.get_by!(CodexTurn, request_id: cut.request_id).codex_session_id
        {:ok, owner_pid} = WebsocketOwnerSession.lookup(codex_session_id)
        owner_monitor = Process.monitor(owner_pid)
        fail_first_replay_arm!(owner_pid, unavailable_repo.repo)

        _result = Mint.HTTP.close(cut.conn)
        assert_receive {:unavailable_replay_arm, first_arm}, @handoff_detection_timeout_ms
        release_unavailable_repo!(unavailable_repo)

        # The failed early arm kept the turn attached, so the socket's ordinary
        # detach after its drain arms the replay, later than a released client's
        # first resend would come.
        scenario = finish_previsible_cut!(cut, @handoff_detection_timeout_ms)
        refute_received {:DOWN, ^owner_monitor, :process, _pid, _reason}
        send(self(), {:unavailable_arm_scenario, first_arm, Process.alive?(owner_pid), scenario})
      end)

    assert_received {:unavailable_arm_scenario, first_arm, owner_alive?, scenario}
    %{setup: setup, upstream: upstream, release_ref: release_ref, request_id: request_id} = scenario
    assert {first_arm, owner_alive?} == {{:error, :database_unavailable}, true}
    refute log =~ "WebsocketOwnerSession.Registry"
    refute log =~ "phase=terminate reason=process_exit"

    assert {scenario.armed, scenario.visible_before_retry, scenario.retry_result["type"]} == {:armed, nil, "response.completed"}
    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
    assert [%Request{id: ^request_id, status: "succeeded"}] = request_logs(setup.pool.id)

    assert [%Attempt{replay_generation: 0, status: "retryable_failed"}, %Attempt{replay_generation: 1, status: "succeeded"}] =
             pool_attempts(setup.pool.id)

    assert %RequestReplayEntitlement{status: "consumed"} = Repo.get_by!(RequestReplayEntitlement, request_id: request_id)
    assert FakeUpstream.count(upstream) == 2
    _released = FakeUpstream.release_remaining_frames(upstream, release_ref)
    assert :ok = FakeUpstream.verify!(upstream)
  end

  # A second instance of the Repo, outside the sandbox, with one connection that
  # a test task holds and a queue that drops a waiter after a few milliseconds.
  defp hold_unavailable_repo! do
    CodexPooler.UnavailableRepo.hold!(:unavailable_replay_arm_repo)
  end

  defp release_unavailable_repo!(%{holder: holder, release_ref: release_ref}) do
    send(holder.pid, {:release_unavailable_repo, release_ref})
    assert Task.await(holder, @handoff_detection_timeout_ms) == :released
  end

  # Only the owner's first arm, the socket's early one, runs against the
  # unavailable Repo; later arms reach the sandbox as usual.
  defp fail_first_replay_arm!(owner_pid, repo) do
    test_pid = self()
    first_arm = :atomics.new(1, [])

    arm = fn input ->
      if :atomics.compare_exchange(first_arm, 1, 0, 1) == :ok do
        previous = Repo.put_dynamic_repo(repo)

        try do
          result = Accounting.arm_request_replay(input)
          send(test_pid, {:unavailable_replay_arm, result})
          result
        after
          Repo.put_dynamic_repo(previous)
        end
      else
        Accounting.arm_request_replay(input)
      end
    end

    :sys.replace_state(owner_pid, fn owner_state ->
      %{owner_state | callbacks: %{owner_state.callbacks | replay_suspender: arm}}
    end)

    :ok
  end

  defp stalled_previsible_cut(stall_ms) do
    cut = open_previsible_cut!()
    test_pid = self()

    stall =
      Task.async(fn ->
        send(test_pid, :database_stall_started)
        Repo.query!("SELECT pg_sleep($1::float / 1000)", [stall_ms])
      end)

    assert_receive :database_stall_started
    Process.sleep(30)
    _result = Mint.HTTP.close(cut.conn)
    Process.sleep(150)
    assert :ok = FakeUpstream.release_frame(cut.upstream, cut.release_ref)
    _stalled = Task.await(stall)

    finish_previsible_cut!(cut)
  end

  defp assert_rejected_replay_settles!(rejection) do
    # The entries after the rejection are what a refresh and its retry would take.
    refresh = FakeUpstream.expect_request(method: "POST", path: "/oauth/token", respond: FakeUpstream.json_response(%{"access_token" => "synthetic-refreshed-token"}, 200))
    retry = FakeUpstream.expect_request(method: "WEBSOCKET", respond: FakeUpstream.websocket_text_frames([completed_frame("resp_rejected_replay_retried")]))
    cut = open_previsible_cut!(held_output?: false, replay_requests: [rejected_replay_request(rejection), refresh, retry])
    {:ok, _secret} = Upstreams.store_encrypted_secret(cut.setup.identity, %{secret_kind: "refresh_token", plaintext: "synthetic-refresh-token"})
    _result = Mint.HTTP.close(cut.conn)
    %{armed: armed, request_id: request_id, retry_result: result, setup: setup} = finish_previsible_cut!(cut, @handoff_detection_timeout_ms)

    assert armed == :armed
    assert_rejected_replay_answer!(rejection, result)
    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + 3_000)
    assert [%Request{id: ^request_id, status: "failed"}] = request_logs(setup.pool.id)
    assert [%Attempt{replay_generation: 0}, %Attempt{replay_generation: 1, status: "failed"}] = pool_attempts(setup.pool.id)
    assert pool_ledger_entries(setup.pool.id) |> Enum.map(& &1.entry_kind) |> Enum.frequencies() == %{"reservation" => 1, "settlement" => 1, "release" => 1}
    assert Enum.map(FakeUpstream.requests(cut.upstream), & &1.method) |> Enum.count(&(&1 == "POST")) == 0
  end

  defp rejected_replay_request(:handshake),
    do: FakeUpstream.expect_request(method: "GET", respond: FakeUpstream.websocket_upgrade_error(%{"error" => %{"code" => "invalid_api_key"}}, status: 401, headers: [{"x-openai-authorization-error", "invalid_api_key"}]))

  defp rejected_replay_request(:first_event),
    do: strict_native_request(2, FakeUpstream.websocket_text_frames([CodexPooler.JSON.encode!(%{"type" => "response.failed", "response" => %{"status" => "failed", "error" => %{"code" => "invalid_api_key", "message" => "synthetic rejection"}}})]))

  defp assert_rejected_replay_answer!(:handshake, result), do: assert(%{"type" => "error", "status" => 502, "error" => %{"code" => "upstream_request_failed"}} = result)
  defp assert_rejected_replay_answer!(:first_event, result), do: assert(%{"type" => "response.failed", "response" => %{"error" => %{"code" => "invalid_api_key"}}} = result)

  # Barrier 2 holds the provider's first output item, or, without it, the
  # silent tail of the stream: a tail barrier is acknowledged when the test
  # releases it, whether or not the predecessor's upstream connection is still
  # open by then.
  defp open_previsible_cut!(opts \\ []) do
    release_ref = make_ref()
    created = %{"type" => "response.created", "response" => %{"id" => "resp_stalled_cut", "status" => "in_progress", "output" => []}}
    in_progress = %{"type" => "response.in_progress", "response" => %{"id" => "resp_stalled_cut", "status" => "in_progress", "output" => []}}

    output_added = %{
      "type" => "response.output_item.added",
      "output_index" => 0,
      "item" => %{"type" => "message", "id" => "msg_stalled_cut", "role" => "assistant", "status" => "in_progress", "content" => []}
    }

    held_frames = if Keyword.get(opts, :held_output?, true), do: [output_added], else: []

    upstream =
      start_upstream(
        # provenance: observed findings#232 row 232-202 (released Codex client, production, pre-visible cut during a connection-checkout stall)
        FakeUpstream.strict_sequence([
          strict_native_request(
            1,
            FakeUpstream.barrier_websocket_frames(
              Enum.map([created, in_progress | held_frames], &CodexPooler.JSON.encode!/1),
              notify: self(),
              release_ref: release_ref
            )
          )
          | Keyword.get(opts, :replay_requests, [strict_native_request(2, FakeUpstream.websocket_text_frames([completed_frame("resp_stalled_cut_replayed")]))])
        ])
      )

    setup = gateway_setup(upstream)
    _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
    turn_state = Ecto.UUID.generate()
    thread_id = Ecto.UUID.generate()
    raw_payload = CodexPooler.JSON.encode!(native_turn_payload(thread_id, setup.model.exposed_model_id, "stalled-cut-turn", 100, [synthetic_user_item("stalled cut")]))
    port = start_public_endpoint!()

    {conn, websocket, ref} = public_websocket_connect!(port, setup, turn_state)
    {conn, websocket} = public_websocket_send_text!(conn, websocket, ref, raw_payload)

    for ordinal <- [0, 1] do
      assert_receive {:fake_upstream_frame_barrier, ^ordinal, _handler, ^release_ref}, @handoff_detection_timeout_ms
      assert :ok = FakeUpstream.release_frame(upstream, release_ref)
    end

    assert_receive {:fake_upstream_frame_barrier, 2, _handler, ^release_ref}, @handoff_detection_timeout_ms
    {conn, websocket, first} = public_websocket_receive_text!(conn, websocket, ref)
    {conn, _websocket, second} = public_websocket_receive_text!(conn, websocket, ref)
    assert Enum.map([first, second], &CodexPooler.JSON.decode!(&1)["type"]) == ["response.created", "response.in_progress"]
    assert [%Request{id: request_id, status: "in_progress"}] = request_logs(setup.pool.id)

    %{
      setup: setup,
      upstream: upstream,
      release_ref: release_ref,
      request_id: request_id,
      conn: conn,
      port: port,
      turn_state: turn_state,
      raw_payload: raw_payload
    }
  end

  defp finish_previsible_cut!(%{setup: setup, upstream: upstream, release_ref: release_ref, request_id: request_id, port: port, turn_state: turn_state, raw_payload: raw_payload}, arm_budget_ms \\ released_client_stream_retry_ms()) do
    armed = await_replay_armed(request_id, System.monotonic_time(:millisecond) + arm_budget_ms)
    visible_before_retry = Repo.get_by!(CodexTurn, request_id: request_id).first_visible_output_at

    {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)
    {retry_conn, retry_websocket} = public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, raw_payload)
    {retry_conn, _retry_websocket, retry_result} = receive_until_terminal!(retry_conn, retry_websocket, retry_ref)
    _result = Mint.HTTP.close(retry_conn)

    %{
      setup: setup,
      upstream: upstream,
      release_ref: release_ref,
      request_id: request_id,
      armed: armed,
      visible_before_retry: visible_before_retry,
      retry_result: retry_result
    }
  end

  # Cut within milliseconds of the frame (measured with the released client at a
  # 0 ms cut: 30 of 32 runs had their first resend refused, 1 of 20 failed the
  # turn over to HTTPS), the socket starts closing before the owner has accepted
  # anything of the turn, so no replay can be armed. The task used to go on and
  # dispatch it for the gone client during the socket's 250 ms drain, and the
  # resend, about 200 ms after the cut, met the owner busy with it (`409
  # duplicate_turn`). The owner now detaches and fences that downstream when the
  # socket starts closing: the task's submission is refused `client_disconnected`
  # before any dispatch, and the resend is served as the turn's one successor
  # (findings#232 rows 232-171 and 232-175).
  @tag :replay_matrix
  @tag :replay_race
  test "a turn cut before the owner accepted it never reaches the provider and its resend is served" do
    upstream =
      start_upstream(
        # provenance: observed findings#232 rows 232-171/232-175 (released Codex client, cut 0 ms after the frame, owner forwarding on)
        FakeUpstream.strict_sequence([strict_native_request(1, FakeUpstream.websocket_text_frames([completed_frame("resp_unaccepted_cut")]))])
      )

    setup = gateway_setup(upstream)
    _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = Ecto.UUID.generate()
    raw_payload = CodexPooler.JSON.encode!(native_turn_payload(Ecto.UUID.generate(), setup.model.exposed_model_id, "unaccepted-cut-turn", 100, [synthetic_user_item("unaccepted cut")]))
    test_pid = self()
    port = start_public_endpoint!()

    {:ok, state} = owner_socket(auth, "ws-unaccepted-cut", turn_state)

    assert {:ok, state} = CodexResponsesSocket.handle_in({raw_payload, [opcode: :text]}, state)
    [task_pid] = MapSet.to_list(state.tasks)

    assert_receive {:native_response_steering_prepare, ^task_pid, _ref, context, _callbacks} = preparation,
                   @handoff_detection_timeout_ms

    owner_pid = state.websocket_owner_pid
    downstream = Map.take(state.websocket_owner_downstream, [:pid, :epoch, :correlation_id])
    request_id = context.reserved.request.id
    attempt_id = context.attempt.id
    task_monitor = Process.monitor(task_pid)

    # The original dispatcher has finished reservation and attempt creation and
    # is waiting only for this socket's preparation acknowledgement. Hold that
    # exact producer outside any SQL work, process its real preparation, then
    # cut before it can submit to the owner. Holding the earlier readiness
    # callback left preparation unpumped during terminate and tested a stalled
    # live claim instead of the owner's before-accept disconnect fence.
    resend_task =
      Task.async(fn ->
        true = :erlang.suspend_process(task_pid)
        send(test_pid, {:unaccepted_cut_task_held, self()})

        try do
          receive do
            :unaccepted_cut_socket_closing ->
              assert :detached = await_owner_downstream_detached(owner_pid, downstream, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
          after
            @handoff_detection_timeout_ms -> raise "unaccepted cut socket did not start closing"
          end
        after
          :erlang.resume_process(task_pid)
        end

        Process.sleep(released_client_stream_retry_ms())
        {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)

        try do
          {retry_conn, retry_websocket} = public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, raw_payload)
          {_retry_conn, _retry_websocket, retry_result} = receive_until_terminal!(retry_conn, retry_websocket, retry_ref)
          retry_result
        after
          Mint.HTTP.close(retry_conn)
        end
      end)

    resend_pid = resend_task.pid
    resend_monitor = Process.monitor(resend_pid)
    assert_receive {:unaccepted_cut_task_held, ^resend_pid}, @handoff_detection_timeout_ms
    assert {:ok, state} = CodexResponsesSocket.handle_info(preparation, state)
    assert [%Request{id: ^request_id, status: "in_progress"}] = request_logs(setup.pool.id)
    assert [%Attempt{id: ^attempt_id, status: "in_progress", replay_generation: 0}] = Repo.all(from(a in Attempt, where: a.request_id == ^request_id))
    assert %{active_turn: nil} = :sys.get_state(owner_pid)
    assert FakeUpstream.count(upstream) == 0

    send(resend_pid, :unaccepted_cut_socket_closing)
    assert :ok = CodexResponsesSocket.terminate(:closed, state)
    assert_receive {:DOWN, ^task_monitor, :process, ^task_pid, _reason}, @handoff_detection_timeout_ms
    retry_result = Task.await(resend_task, @handoff_detection_timeout_ms)
    assert_receive {:DOWN, ^resend_monitor, :process, ^resend_pid, :normal}, @handoff_detection_timeout_ms

    assert {retry_result["type"], get_in(retry_result, ["error", "code"])} == {"response.completed", nil}

    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)
    assert %Request{status: "failed", last_error_code: "client_disconnected", response_status_code: 499} = cancelled = Repo.get!(Request, request_id)
    assert cancelled.correlation_id == context.reserved.request.correlation_id
    refute Map.has_key?(cancelled.request_metadata, "released_turn_claim")
    assert %CodexTurn{status: "interrupted", final_attempt_id: ^attempt_id, first_visible_output_at: nil} = Repo.get_by!(CodexTurn, request_id: request_id)
    assert [%Attempt{id: ^attempt_id, replay_generation: 0, status: "failed", network_error_code: "client_disconnected"}] = Repo.all(from(a in Attempt, where: a.request_id == ^request_id))

    assert [%Request{id: ^request_id}, %Request{id: successor_id, status: "succeeded"} = successor] = request_logs(setup.pool.id)
    assert Map.take(successor, [:pool_id, :api_key_id, :model_id]) == Map.take(cancelled, [:pool_id, :api_key_id, :model_id])
    refute successor.correlation_id == cancelled.correlation_id
    assert Repo.all(from(link in RequestClientRetryLink, where: link.predecessor_request_id == ^request_id, select: link.successor_request_id)) == [successor_id]
    assert Repo.get_by(RequestReplayEntitlement, request_id: request_id) == nil

    for id <- [request_id, successor_id] do
      assert Repo.all(from(l in LedgerEntry, where: l.request_id == ^id and l.amount_status == "recorded", select: l.entry_kind)) |> Enum.frequencies() ==
               %{"reservation" => 1, "settlement" => 1, "release" => 1}
    end

    # Nothing of the cut turn reached the provider: its one dispatch is the resend.
    assert FakeUpstream.count(upstream) == 1
    assert :ok = FakeUpstream.verify!(upstream)
  end

  defp await_owner_downstream_detached(owner_pid, downstream, deadline_ms) do
    cond do
      match?(%{downstream: nil, closed_downstream: ^downstream}, :sys.get_state(owner_pid)) -> :detached
      System.monotonic_time(:millisecond) >= deadline_ms -> :attached
      true -> Process.sleep(2) && await_owner_downstream_detached(owner_pid, downstream, deadline_ms)
    end
  end

  defmodule PrevisibleArmUnsupportedNodeClient do
    @moduledoc false
    # An owner node from a release that predates
    # `remote_detach_previsible_downstream_v1`: the call fails as `undef` there.
    @behaviour CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder.NodeClient

    alias CodexPoolerWeb.Runtime.BackendCodexWebsocketOwnerForwardingSupport.ReplayRemoteNodeClient

    @impl true
    defdelegate connected_app_nodes, to: ReplayRemoteNodeClient

    @impl true
    defdelegate app_node?(node), to: ReplayRemoteNodeClient

    @impl true
    def call_owner(node, _module, :remote_detach_previsible_downstream_v1 = function, args, timeout),
      do: ReplayRemoteNodeClient.call_owner(node, __MODULE__, function, args, timeout)

    def call_owner(node, module, function, args, timeout),
      do: ReplayRemoteNodeClient.call_owner(node, module, function, args, timeout)

    def remote_detach_previsible_downstream_v1(_codex_session_id, _downstream),
      do: raise(UndefinedFunctionError, module: CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder, function: :remote_detach_previsible_downstream_v1, arity: 2)
  end

  @tag :replay_matrix
  @tag :replay_topology
  test "a closing socket arms a remote owner's pre-visible replay before its drain and skips the late detach" do
    remote_node = :"codex_pooler@remote-previsible-arm.example"

    calls = assert_remote_previsible_terminate(remote_node, ReplayRemoteNodeClient)

    assert calls == [:remote_detach_previsible_downstream_v1]
  end

  @tag :replay_matrix
  @tag :replay_topology
  test "an owner node without the pre-visible arm call keeps the ordinary detach after the drain" do
    remote_node = :"codex_pooler@remote-previsible-arm-legacy.example"

    calls = assert_remote_previsible_terminate(remote_node, PrevisibleArmUnsupportedNodeClient)

    assert calls == [:remote_detach_previsible_downstream_v1, :remote_cancel_downstream]
  end

  defp assert_remote_previsible_terminate(remote_node, node_client) do
    release_ref = make_ref()

    upstream =
      start_upstream(
        # Strict finite scenario: the only send is held pre-visibly until the
        # owner suspends it; nothing is replayed in this socket-side check.
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          FakeUpstream.expect_request(
            method: "WEBSOCKET",
            websocket_connection_ordinal: 1,
            json: [valid: true, equals: %{"type" => "response.create", "input.0.type" => "function_call_output"}],
            respond:
              FakeUpstream.websocket_close_without_terminal_barrier(
                notify: self(),
                release_ref: release_ref,
                code: 1001,
                reason: "synthetic remote pre-visible downstream loss"
              )
          )
        ])
      )

    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    {:ok, state} = owner_socket(auth, "ws-remote-previsible-arm", Ecto.UUID.generate())
    {:ok, owner_pid} = WebsocketOwnerSession.lookup(state.codex_session.id)
    ReplayRemoteNodeClient.configure(remote_node, self())
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    session =
      state.codex_session
      |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
      |> Repo.update!()

    active_owner_lease(session.id)
    |> Ecto.Changeset.change(owner_instance_id: Atom.to_string(remote_node), updated_at: now)
    |> Repo.update!()

    :sys.replace_state(owner_pid, fn owner_state ->
      %{owner_state | owner_instance_id: Atom.to_string(remote_node)}
    end)

    remote_state =
      state
      |> remote_owner_state(remote_node, node_client: node_client)
      |> Map.put(:codex_session, session)

    thread_id = Ecto.UUID.generate()

    payload =
      websocket_input_payload(
        setup,
        [%{"type" => "function_call_output", "call_id" => "call_remote_previsible_arm", "output" => "synthetic remote output"}],
        %{
          "client_metadata" => %{
            "x-codex-turn-metadata" =>
              CodexPooler.JSON.encode!(%{
                "session_id" => thread_id,
                "thread_id" => thread_id,
                "turn_id" => "remote-previsible-arm-turn",
                "request_kind" => "turn"
              })
          }
        }
      )

    assert {:ok, remote_state} = CodexResponsesSocket.handle_in({payload, [opcode: :text]}, remote_state)

    remote_state = receive_native_response_steering_prepared!(remote_state)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, upstream_pid, ^release_ref},
                   @handoff_detection_timeout_ms

    assert_receive {:replay_remote_owner_call, ^remote_node, :remote_submit_request_v9}
    flush_remote_owner_calls(remote_node)
    assert %{active_turn: %{descriptor: %{replay_generation: 0}}} = :sys.get_state(owner_pid)

    assert :ok = CodexResponsesSocket.terminate(:closed, remote_state)

    calls =
      remote_node
      |> flush_remote_owner_calls()
      |> Enum.filter(&(&1 in [:remote_detach_previsible_downstream_v1, :remote_cancel_downstream]))

    assert %{active_turn: nil, suspended_replay: %{provisional_status: :armed}} = :sys.get_state(owner_pid)
    assert [%Request{id: request_id}] = request_logs(setup.pool.id)

    assert %RequestReplayEntitlement{status: "armed"} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request_id)

    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})
    assert :ok = FakeUpstream.verify!(upstream)
    calls
  end

  defp flush_remote_owner_calls(remote_node, calls \\ []) do
    receive do
      {:replay_remote_owner_call, ^remote_node, function} -> flush_remote_owner_calls(remote_node, [function | calls])
    after
      0 -> Enum.reverse(calls)
    end
  end

  # The released Codex client (`stream_max_retries` = 1 in the smoke
  # lane, 5 by default) resends a native websocket request whose stream
  # disconnected before any output after about 200 ms, on a new socket. The
  # replay entitlement must already be armed then: a resend that meets the
  # predecessor still attached to its closing socket is refused
  # `409 duplicate_turn` at the owner handoff, the client finishes the turn
  # over HTTP as a new request, and the armed entitlement expires unredeemed
  # (findings#232, row 232-100). The closing socket used to arm only after its
  # 250 ms pre-cleanup response-task drain.
  @released_client_stream_retry_ms 200

  defp released_client_stream_retry_ms, do: @released_client_stream_retry_ms

  defp assert_previsible_disconnect_replays_retry(payload_builder) do
    release_ref = make_ref()

    # Strict finite scenario: the first send is held pre-visibly on the first
    # upstream connection until the owner arms the replay; the byte-identical
    # retry is the only other send and lands on a replacement connection.
    upstream =
      start_upstream(
        # provenance: synthetic_adversarial
        FakeUpstream.strict_sequence([
          strict_native_request(
            1,
            FakeUpstream.websocket_close_without_terminal_barrier(
              notify: self(),
              release_ref: release_ref,
              code: 1001,
              reason: "synthetic pre-visible downstream loss"
            )
          ),
          strict_native_request(
            2,
            FakeUpstream.websocket_text_frames([
              CodexPooler.JSON.encode!(%{
                "type" => "response.completed",
                "response" => %{
                  "id" => "resp_previsible_retry_completed",
                  "status" => "completed",
                  "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
                }
              })
            ])
          )
        ])
      )

    setup = gateway_setup(upstream)
    _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
    turn_state = Ecto.UUID.generate()
    raw_payload = CodexPooler.JSON.encode!(payload_builder.(Ecto.UUID.generate(), setup.model.exposed_model_id))
    port = start_public_endpoint!()

    {conn, websocket, ref} = public_websocket_connect!(port, setup, turn_state)
    {conn, _websocket} = public_websocket_send_text!(conn, websocket, ref, raw_payload)

    assert_receive {:fake_upstream_websocket_barrier, :before_close, upstream_pid, ^release_ref},
                   @handoff_detection_timeout_ms

    assert [%Request{id: request_id, status: "in_progress"}] = request_logs(setup.pool.id)

    retry_deadline_ms = System.monotonic_time(:millisecond) + @released_client_stream_retry_ms
    _result = Mint.HTTP.close(conn)
    armed_before_retry = await_replay_armed(request_id, retry_deadline_ms)
    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})

    {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)

    {retry_conn, retry_websocket} =
      public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, raw_payload)

    {retry_conn, _retry_websocket, retry_frame} =
      public_websocket_receive_text!(retry_conn, retry_websocket, retry_ref)

    retry_result = CodexPooler.JSON.decode!(retry_frame)

    assert {armed_before_retry, retry_result["type"], get_in(retry_result, ["error", "code"])} ==
             {:armed, "response.completed", nil}

    assert_request_settled!(request_id, System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms)

    assert [%Request{id: ^request_id, status: "succeeded"}] = request_logs(setup.pool.id)

    assert [%Attempt{replay_generation: 0, status: "retryable_failed"}, %Attempt{replay_generation: 1, status: "succeeded"}] =
             pool_attempts(setup.pool.id)

    assert %RequestReplayEntitlement{status: "consumed"} =
             Repo.get_by!(RequestReplayEntitlement, request_id: request_id)

    assert pool_ledger_entries(setup.pool.id) |> Enum.map(& &1.entry_kind) |> Enum.frequencies() ==
             %{"reservation" => 1, "settlement" => 1, "release" => 1}

    assert FakeUpstream.count(upstream) == 2
    assert :ok = FakeUpstream.verify!(upstream)
    _result = Mint.HTTP.close(retry_conn)
  end

  # Turn A completes on the first socket, turn B goes out as the released
  # client's anchored delta and is cut before any output, and the retry on a
  # new socket is the full-history form of turn B (or, as the control, that
  # form with its own trailing item changed).
  defp settle_incremental_predecessor!(state, :immediate, _pool_id), do: state

  defp settle_incremental_predecessor!(state, :after_settlement, pool_id) do
    state = drain_incremental_socket_tasks!(state)
    assert [%Request{id: settled_id, status: "succeeded"}] = request_logs(pool_id)
    assert Repo.aggregate(from(entry in LedgerEntry, where: entry.request_id == ^settled_id and entry.entry_kind == "settlement" and entry.amount_status == "recorded"), :count) == 1
    state
  end

  defp incremental_previsible_scenario(resend_shape, turn_gap \\ :after_settlement)
       when resend_shape in [:full_history, :altered_tail] and turn_gap in [:after_settlement, :immediate] do
    release_ref = make_ref()

    replay =
      if resend_shape == :full_history,
        do: [strict_native_request(2, FakeUpstream.websocket_text_frames([completed_frame("resp_incremental_turn_b")]))],
        else: []

    upstream =
      start_upstream(
        # provenance: observed findings#232 row 232-160 (released Codex client incremental turn and its full-history resend)
        FakeUpstream.strict_sequence(
          [
            strict_native_request(1, FakeUpstream.websocket_text_frames([completed_frame("resp_incremental_turn_a", [synthetic_assistant_item()])])),
            strict_native_request(
              1,
              FakeUpstream.websocket_close_without_terminal_barrier(
                notify: self(),
                release_ref: release_ref,
                code: 1001,
                reason: "synthetic pre-visible downstream loss"
              )
            )
          ] ++ replay
        )
      )

    setup = gateway_setup(upstream)
    _revision = set_model_serving_mode!(model_serving_scope(), setup, "lite")
    turn_state = Ecto.UUID.generate()
    thread_id = Ecto.UUID.generate()
    model = setup.model.exposed_model_id
    history_a = [synthetic_developer_item(), synthetic_user_item("turn a")]
    user_b = synthetic_user_item("turn b")

    turn_a = native_turn_payload(thread_id, model, "incremental-turn-a", 100, history_a)

    turn_b =
      thread_id
      |> native_turn_payload(model, "incremental-turn-b", 200, [user_b])
      |> Map.put("previous_response_id", "resp_incremental_turn_a")

    resend_tail = if resend_shape == :full_history, do: user_b, else: synthetic_user_item("another turn b")

    resend =
      native_turn_payload(thread_id, model, "incremental-turn-b", 300, history_a ++ [synthetic_assistant_item(), resend_tail])

    port = start_public_endpoint!()
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    {:ok, state} = CodexResponsesSocket.init(%{auth: auth, opts: %{request_id: turn_state, accepted_turn_state: turn_state, client_ip: "127.0.0.1"}})
    Process.put(:incremental_replay_socket_state, state)

    {request_id, upstream_pid} =
      try do
        assert {:ok, state} = CodexResponsesSocket.handle_in({CodexPooler.JSON.encode!(turn_a), [opcode: :text]}, state)
        Process.put(:incremental_replay_socket_state, state)
        assert {:push, {:text, completed_a}, state} = receive_owner_socket_push(state)
        assert CodexPooler.JSON.decode!(completed_a)["type"] == "response.completed"

        # Drive the actual socket callbacks. Keeping completion messages pending
        # makes the immediate arm deterministically queue; draining them makes
        # the after-settlement arm dispatch with no tracked task.
        state = settle_incremental_predecessor!(state, turn_gap, setup.pool.id)

        Process.put(:incremental_replay_socket_state, state)
        assert MapSet.size(state.tasks) == if(turn_gap == :after_settlement, do: 0, else: 1)
        assert :queue.is_empty(state.queued_response_payloads)

        assert {:ok, state} = CodexResponsesSocket.handle_in({CodexPooler.JSON.encode!(turn_b), [opcode: :text]}, state)
        Process.put(:incremental_replay_socket_state, state)
        assert :queue.len(state.queued_response_payloads) == if(turn_gap == :immediate, do: 1, else: 0)
        {state, upstream_pid} = pump_incremental_socket_until_barrier!(state, release_ref)
        Process.put(:incremental_replay_socket_state, state)
        assert [%Request{status: "succeeded"}, %Request{id: request_id, status: "in_progress"}] = request_logs(setup.pool.id)
        {request_id, upstream_pid}
      after
        if state = Process.delete(:incremental_replay_socket_state), do: CodexResponsesSocket.terminate(:closed, state)
      end

    retry_deadline_ms = System.monotonic_time(:millisecond) + @released_client_stream_retry_ms
    armed = await_replay_armed(request_id, retry_deadline_ms)
    send(upstream_pid, {:fake_upstream_release_websocket, release_ref})

    {retry_conn, retry_websocket, retry_ref} = public_websocket_connect!(port, setup, turn_state)

    {retry_conn, retry_websocket} =
      public_websocket_send_text!(retry_conn, retry_websocket, retry_ref, CodexPooler.JSON.encode!(resend))

    {retry_conn, _retry_websocket, retry_result} = receive_until_terminal!(retry_conn, retry_websocket, retry_ref)
    _result = Mint.HTTP.close(retry_conn)

    %{setup: setup, upstream: upstream, request_id: request_id, retry_result: retry_result, armed: armed}
  end

  @incremental_socket_messages [
    :native_response_steering_prepare,
    :codex_response_chunk,
    :websocket_owner_frame,
    :websocket_owner_output_commit_probe,
    :websocket_owner_cleanup_witness,
    :websocket_response_activity,
    :codex_response_done,
    :websocket_response_delivery_complete,
    :direct_request_cleanup
  ]

  defp drain_incremental_socket_tasks!(state) do
    if MapSet.size(state.tasks) == 0 do
      state
    else
      receive do
        message when is_tuple(message) and elem(message, 0) in @incremental_socket_messages ->
          message |> handle_incremental_socket_message!(state) |> drain_incremental_socket_tasks!()
      after
        @handoff_detection_timeout_ms -> flunk("the first turn's socket task never retired")
      end
    end
  end

  defp pump_incremental_socket_until_barrier!(state, release_ref) do
    receive do
      {:fake_upstream_websocket_barrier, :before_close, upstream_pid, ^release_ref} ->
        {state, upstream_pid}

      message when is_tuple(message) and elem(message, 0) in @incremental_socket_messages ->
        pump_incremental_socket_until_barrier!(handle_incremental_socket_message!(message, state), release_ref)
    after
      @handoff_detection_timeout_ms -> flunk("the incremental turn never reached the upstream barrier")
    end
  end

  defp handle_incremental_socket_message!(message, state) do
    assert {:ok, state} = CodexResponsesSocket.handle_info(message, state)
    Process.put(:incremental_replay_socket_state, state)
    state
  end

  defp native_turn_payload(thread_id, model, turn_id, start_ms, input) do
    %{
      "type" => "response.create",
      "model" => model,
      "instructions" => "synthetic base instructions",
      "stream" => true,
      "store" => false,
      "client_metadata" => %{
        "session_id" => thread_id,
        "thread_id" => thread_id,
        "turn_id" => turn_id,
        "x-codex-window-id" => thread_id <> ":0",
        "x-codex-turn-metadata" => CodexPooler.JSON.encode!(%{"session_id" => thread_id, "thread_id" => thread_id, "turn_id" => turn_id, "request_kind" => "turn"}),
        "x-codex-ws-stream-request-start-ms" => start_ms
      },
      "input" => input
    }
  end

  defp synthetic_developer_item,
    do: %{"type" => "message", "role" => "developer", "content" => [%{"type" => "input_text", "text" => "synthetic developer context"}]}

  defp synthetic_user_item(text),
    do: %{"type" => "message", "role" => "user", "content" => [%{"type" => "input_text", "text" => "synthetic " <> text}]}

  defp synthetic_assistant_item,
    do: %{"type" => "message", "role" => "assistant", "content" => [%{"type" => "output_text", "text" => "synthetic answer a"}]}

  defp completed_frame(response_id, output \\ []) do
    CodexPooler.JSON.encode!(%{
      "type" => "response.completed",
      "response" => %{
        "id" => response_id,
        "status" => "completed",
        "output" => output,
        "usage" => %{"input_tokens" => 3, "output_tokens" => 2, "total_tokens" => 5}
      }
    })
  end

  defp receive_until_terminal!(conn, websocket, ref) do
    {conn, websocket, text} = public_websocket_receive_text!(conn, websocket, ref)
    frame = CodexPooler.JSON.decode!(text)

    if frame["type"] in ["response.completed", "response.failed", "response.incomplete", "error"],
      do: {conn, websocket, frame},
      else: receive_until_terminal!(conn, websocket, ref)
  end

  # The retry goes out at the released client's delay whether or not the
  # entitlement is armed, like the client does.
  defp await_replay_armed(request_id, deadline_ms) do
    case Repo.get_by(RequestReplayEntitlement, request_id: request_id) do
      %RequestReplayEntitlement{status: "armed"} ->
        :armed

      entitlement ->
        if System.monotonic_time(:millisecond) >= deadline_ms do
          {:not_armed, entitlement && entitlement.status}
        else
          Process.sleep(5)
          await_replay_armed(request_id, deadline_ms)
        end
    end
  end

  defp assert_request_settled!(request_id, deadline_ms) do
    case Repo.get!(Request, request_id) do
      %Request{status: "in_progress"} ->
        if System.monotonic_time(:millisecond) >= deadline_ms,
          do: flunk("replayed request did not settle"),
          else: Process.sleep(10)

        assert_request_settled!(request_id, deadline_ms)

      %Request{} ->
        :ok
    end
  end

  defp receive_owner_frames_until_error(state, seen_types) do
    assert {:push, {:text, frame}, state} = receive_owner_socket_push(state)

    case CodexPooler.JSON.decode!(frame) do
      %{"type" => "error"} = error -> {state, Enum.reverse(seen_types), error}
      %{"type" => type} -> receive_owner_frames_until_error(state, [type | seen_types])
    end
  end

  defp stop_remote_owner!(remote_node, codex_session_id, owner_pid) do
    owner_monitor = Process.monitor(owner_pid)

    assert :ok =
             :erpc.call(
               remote_node,
               WebsocketOwnerNodeHarness,
               :stop_owner,
               [codex_session_id, @handoff_detection_timeout_ms],
               @handoff_detection_timeout_ms
             )

    assert_receive {:DOWN, ^owner_monitor, :process, ^owner_pid, _reason},
                   @handoff_detection_timeout_ms

    assert_remote_owner_unregistered!(remote_node, codex_session_id)
    assert Repo.get_by!(BridgeOwnerLease, codex_session_id: codex_session_id).status == "released"
  end

  # `Registry.lookup/2` reads the registry table without checking liveness, and the registry
  # drops the entry only when it processes the owner's exit signal, which arrives independently
  # of the monitor that just fired. One sample straight after `:DOWN` asserts a state that is
  # only about to be true, so poll within the detection budget and name it: an owner that really
  # stays registered still fails here.
  defp assert_remote_owner_unregistered!(remote_node, codex_session_id) do
    deadline = System.monotonic_time(:millisecond) + @handoff_detection_timeout_ms
    await_remote_owner_unregistered!(remote_node, codex_session_id, deadline, 1)
  end

  defp await_remote_owner_unregistered!(remote_node, codex_session_id, deadline, samples) do
    cond do
      :erpc.call(remote_node, WebsocketOwnerNodeHarness, :owner_absent?, [codex_session_id]) ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "the stopped owner was still registered on #{remote_node} after the " <>
            "#{@handoff_detection_timeout_ms}ms detection budget (#{samples} samples)"
        )

      true ->
        receive do
        after
          10 ->
            await_remote_owner_unregistered!(remote_node, codex_session_id, deadline, samples + 1)
        end
    end
  end

  defp assert_active_reconnect_frame_matrix(route) when route in [:direct, :proxy] do
    private_sentinel = "REPLAY_ACTIVE_MATRIX_PRIVATE_SENTINEL"
    release_ref = make_ref()
    upstream_boundary = blocking_owner_upstream_boundary(self(), release_ref)
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-active-matrix-#{route}"

    {:ok, first_state} =
      owner_socket(auth, "ws-active-matrix-#{route}-a", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    first_payload =
      websocket_payload(setup, "active matrix predecessor", %{
        "request_id" => "ws-active-matrix-#{route}-a",
        "client_metadata" => %{"turn_id" => "ws-active-matrix-#{route}-a"}
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    {_first_state, worker_pid} = assert_blocking_owner_upstream_received!(first_state, release_ref)
    {:ok, reconnect_state} = owner_socket(auth, "ws-active-matrix-#{route}-b", turn_state)

    reconnect_state = maybe_proxy_owner_state(reconnect_state, route)
    owner_pid = reconnect_state.websocket_owner_pid
    before_owner = :sys.get_state(owner_pid)

    prewarm =
      CodexPooler.JSON.encode!(%{"generate" => false, "model" => setup.model.exposed_model_id})

    {prewarm_result, prewarm_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in({prewarm, [opcode: :text]}, reconnect_state)
      end)

    assert {:ok, prewarm_state} = prewarm_result
    assert prewarm_log == ""
    assert length(request_logs(setup.pool.id)) == 1
    assert :sys.get_state(owner_pid).active_turn.descriptor == before_owner.active_turn.descriptor
    assert :sys.get_state(owner_pid).pending_handoff == before_owner.pending_handoff

    assert {:push, {:text, created}, prewarm_state} =
             receive_native_collect_socket_push(prewarm_state)

    assert CodexPooler.JSON.decode!(created)["type"] == "response.created"

    assert {:push, {:text, completed}, prewarm_state} =
             receive_native_collect_socket_push(prewarm_state)

    assert CodexPooler.JSON.decode!(completed)["type"] == "response.completed"
    assert {:ok, prewarm_state} = receive_socket_done(prewarm_state)

    missing = websocket_payload(setup, private_sentinel)

    {missing_result, missing_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in({missing, [opcode: :text]}, prewarm_state)
      end)

    assert {:push, {:text, missing_error}, ^prewarm_state} = missing_result
    assert CodexPooler.JSON.decode!(missing_error)["error"]["code"] == "owner_busy"

    assert event_count(missing_log, WebsocketConnectionLogger.reconnect_disposition_message()) ==
             1

    assert event_count(missing_log, WebsocketConnectionLogger.replay_rejection_message()) == 1

    assert missing_log =~ "reconnect_disposition=owner_busy"
    assert missing_log =~ "rejection_stage=owner_preflight"
    assert missing_log =~ "reason_code=owner_busy"
    refute missing_log =~ private_sentinel

    different =
      websocket_payload(setup, private_sentinel, %{
        "request_id" => "ws-active-matrix-#{route}-different",
        "client_metadata" => %{"turn_id" => "ws-active-matrix-#{route}-different"}
      })

    {different_result, different_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in({different, [opcode: :text]}, prewarm_state)
      end)

    assert {:push, {:text, different_error}, ^prewarm_state} = different_result

    assert CodexPooler.JSON.decode!(different_error)["error"]["code"] == "owner_busy"

    assert event_count(different_log, WebsocketConnectionLogger.reconnect_disposition_message()) ==
             1

    assert different_log =~ "reconnect_disposition=owner_busy"
    refute different_log =~ private_sentinel
    refute Map.has_key?(:sys.get_state(owner_pid).active_turn, :canceled_result)

    malformed =
      websocket_payload(setup, private_sentinel, %{
        "request_id" => "fallback-must-not-win",
        "client_metadata" => %{"turn_id" => "invalid/identity"}
      })

    {malformed_result, malformed_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in({malformed, [opcode: :text]}, prewarm_state)
      end)

    assert {:push, {:text, malformed_error}, ^prewarm_state} = malformed_result

    assert %{"status" => 400, "error" => %{"code" => "invalid_request", "param" => param}} =
             CodexPooler.JSON.decode!(malformed_error)

    assert param == "client_metadata.turn_id"

    assert event_count(malformed_log, WebsocketConnectionLogger.reconnect_disposition_message()) ==
             1

    assert malformed_log =~ "reconnect_disposition=identity_rejected"
    refute malformed_log =~ private_sentinel

    processed =
      CodexPooler.JSON.encode!(%{
        "type" => "response.processed",
        "response_id" => "resp_active_matrix"
      })

    assert {:push, {:text, processed_error}, ^prewarm_state} =
             CodexResponsesSocket.handle_in({processed, [opcode: :text]}, prewarm_state)

    assert CodexPooler.JSON.decode!(processed_error)["error"]["code"] == "owner_busy"

    public_opts =
      reconnect_state.opts
      |> RequestOptions.for_websocket()
      |> RequestOptions.put_openai_compatibility(public_openai_responses_stream: true)

    public_state = %{prewarm_state | opts: public_opts}

    public_payload =
      CodexPooler.JSON.encode!(%{
        "type" => "response.create",
        "model" => setup.model.exposed_model_id,
        "input" => private_sentinel
      })

    assert {:push, {:text, public_error}, ^public_state} =
             CodexResponsesSocket.handle_in({public_payload, [opcode: :text]}, public_state)

    assert CodexPooler.JSON.decode!(public_error)["error"]["code"] == "owner_busy"
    assert length(request_logs(setup.pool.id)) == 1

    send(worker_pid, {:blocking_owner_upstream_release, release_ref})
    assert {:ok, prewarm_state} = receive_owner_socket_complete(prewarm_state)
    assert {:ok, prewarm_state} = receive_socket_done(prewarm_state)
    assert :ok = CodexResponsesSocket.terminate(:closed, prewarm_state)
  end

  defp assert_pending_replacement_prewarm_neutral(route) when route in [:direct, :proxy] do
    upstream_boundary = reconnect_handoff_owner_upstream_boundary(self())
    upstream = start_upstream(FakeUpstream.json_response(%{"unexpected" => true}))
    setup = gateway_setup(upstream)
    {:ok, auth} = Access.authenticate_authorization_header(setup.authorization)
    turn_state = "stable-pending-prewarm-#{route}"

    {:ok, first_state} =
      owner_socket(auth, "ws-pending-prewarm-#{route}-a", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    first_payload =
      websocket_payload(setup, "pending prewarm predecessor", %{
        "request_id" => "ws-pending-prewarm-#{route}-a",
        "client_metadata" => %{"turn_id" => "ws-pending-prewarm-#{route}-a"}
      })

    assert {:ok, first_state} =
             CodexResponsesSocket.handle_in({first_payload, [opcode: :text]}, first_state)

    first_state = receive_native_response_steering_prepared!(first_state)

    assert_receive {:controller_handoff_predecessor_started, _pid},
                   @blocking_owner_receive_timeout_ms

    {:ok, owner_pid} = WebsocketOwnerSession.lookup(first_state.codex_session.id)

    assert :ok =
             WebsocketOwnerSession.detach_downstream(
               owner_pid,
               first_state.websocket_owner_downstream
             )

    {:ok, replacement_state} =
      owner_socket(auth, "ws-pending-prewarm-#{route}-b", turn_state, websocket_owner_forwarder_opts: [upstream: upstream_boundary])

    replacement_state = maybe_proxy_owner_state(replacement_state, route)

    replacement_payload =
      websocket_payload(setup, "pending prewarm replacement", %{
        "request_id" => "ws-pending-prewarm-#{route}-b",
        "client_metadata" => %{"turn_id" => "ws-pending-prewarm-#{route}-b"}
      })

    assert {:ok, pending_state} =
             CodexResponsesSocket.handle_in(
               {replacement_payload, [opcode: :text]},
               replacement_state
             )

    pending_before = pending_state.websocket_owner_pending_handoff
    owner_pending_before = :sys.get_state(owner_pid).pending_handoff

    prewarm =
      CodexPooler.JSON.encode!(%{"generate" => false, "model" => setup.model.exposed_model_id})

    {prewarm_result, prewarm_log} =
      with_info_log(fn ->
        CodexResponsesSocket.handle_in({prewarm, [opcode: :text]}, pending_state)
      end)

    assert {:ok, prewarm_state} = prewarm_result
    assert prewarm_log == ""
    assert prewarm_state.websocket_owner_pending_handoff == pending_before

    assert :sys.get_state(owner_pid).pending_handoff.control_ref ==
             owner_pending_before.control_ref

    assert length(request_logs(setup.pool.id)) == 1

    assert {:push, {:text, created}, prewarm_state} =
             receive_native_collect_socket_push(prewarm_state)

    assert CodexPooler.JSON.decode!(created)["type"] == "response.created"

    assert {:push, {:text, completed}, prewarm_state} =
             receive_native_collect_socket_push(prewarm_state)

    assert CodexPooler.JSON.decode!(completed)["type"] == "response.completed"
    assert {:ok, prewarm_state} = receive_socket_done(prewarm_state)
    assert prewarm_state.websocket_owner_pending_handoff == pending_before
    assert length(request_logs(setup.pool.id)) == 1
    CodexResponsesSocket.terminate(:closed, prewarm_state)
    CodexResponsesSocket.terminate(:closed, first_state)
  end

  defp event_count(log, message) when is_binary(log) and is_binary(message) do
    log
    |> String.split(message)
    |> length()
    |> Kernel.-(1)
  end

  defp reconnect_handoff_owner_upstream_boundary(test_pid) do
    counter = :counters.new(1, [:atomics])

    %{
      start: fn -> Agent.start_link(fn -> :ready end) end,
      send: fn _upstream_pid, request, writer ->
        {:ok, receipt} = ProviderCreditsAdmission.admit(request.provider_credits_context)
        :ok = :counters.add(counter, 1, 1)
        count = :counters.get(counter, 1)

        if count == 1 do
          Process.flag(:trap_exit, true)
          send(test_pid, {:controller_handoff_predecessor_started, self()})

          receive do
            {:EXIT, _from, :shutdown} ->
              receive do
                :controller_handoff_never -> :ok
              end
          end
        else
          send(test_pid, {:controller_handoff_replacement_started, count})
          terminal = CodexPooler.JSON.encode!(%{"type" => "response.completed", "response" => %{"id" => "resp_synthetic_handoff_#{count}", "status" => "completed", "output" => []}})
          writer.(terminal, TerminalDiscriminator.classify(terminal))
          {:ok, %{body: "event: response.completed\ndata: #{terminal}\n\n", terminal: "response.completed", status: 200, headers: [], websocket_frame_headers: %{}, provider_credits_admission: receipt}}
        end
      end,
      invalidate: fn _upstream_pid -> :ok end,
      close: fn upstream_pid -> Agent.stop(upstream_pid) end
    }
  end
end
