defmodule CodexPooler.Gateway.Runtime.Finalization.InterruptionTaskExceptionTest do
  use CodexPooler.DataCase, async: false

  import CodexPooler.AccountingTestSupport

  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.{Attempt, ClientRetry, LedgerEntry, PreAttemptRelease, Request}
  alias CodexPooler.Accounting.RequestLifecycle.FailedPredecessorResend
  alias CodexPooler.Gateway.Payloads.{RequestOptions, WebsocketTurnIdentity}
  alias CodexPooler.Gateway.Persistence.{BridgeDemotion, CodexSession, CodexTurn}
  alias CodexPooler.Gateway.Persistence.{RoutingCircuitState, SessionContinuity}
  alias CodexPooler.Gateway.Routing.CircuitState
  alias CodexPooler.Gateway.Runtime.Finalization.Interruption
  alias CodexPooler.Gateway.Websocket, as: Gateway

  @reason "owner_task_exception"

  test "a task exception fails its own request, attempt, and turn without touching health or the session" do
    fixture = fixture()
    session_before = Repo.reload!(fixture.session)

    assert_task_exception_finalized(fixture.receipt)

    assert %Request{
             status: "failed",
             usage_status: "usage_unknown",
             response_status_code: 500,
             last_error_code: @reason,
             completed_at: %DateTime{}
           } = Repo.get!(Request, fixture.request.id)

    assert %Attempt{
             status: "failed",
             network_error_code: @reason,
             usage_status: "usage_unknown",
             completed_at: %DateTime{}
           } = Repo.get!(Attempt, fixture.attempt.id)

    assert %CodexTurn{
             status: "failed",
             error_code: @reason,
             final_attempt_id: final_attempt_id,
             completed_at: %DateTime{}
           } = Repo.get!(CodexTurn, fixture.turn.id)

    assert final_attempt_id == fixture.attempt.id

    assert Enum.sort(
             Repo.all(
               from e in LedgerEntry,
                 where: e.request_id == ^fixture.request.id,
                 select: e.entry_kind
             )
           ) == ["release", "reservation", "settlement"]

    # Health neutral and lease neutral: no circuit, no demotion, and the
    # session row (status, lease token, expiry) is exactly as before.
    assert Repo.all(BridgeDemotion) == []
    assert Repo.all(RoutingCircuitState) == []
    session_after = Repo.reload!(fixture.session)

    assert Map.take(session_after, [:status, :owner_lease_token, :owner_lease_expires_at]) ==
             Map.take(session_before, [:status, :owner_lease_token, :owner_lease_expires_at])

    # Idempotent: a second finalization changes nothing.
    request_after = Repo.get!(Request, fixture.request.id)
    assert_task_exception_finalized(fixture.receipt)
    assert Repo.get!(Request, fixture.request.id) == request_after

    assert Repo.aggregate(
             from(e in LedgerEntry, where: e.request_id == ^fixture.request.id),
             :count
           ) ==
             3
  end

  # The probe is the one health fact such a settlement writes: left claimed, it
  # blocks the assignment for this model until it goes stale.
  test "a task exception releases the half-open probe its attempt claimed without judging the route" do
    fixture = fixture()
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    circuit =
      Repo.insert!(%RoutingCircuitState{
        pool_id: fixture.request.pool_id,
        pool_upstream_assignment_id: fixture.setup.assignment.id,
        upstream_identity_id: fixture.setup.assignment.upstream_identity_id,
        model_identifier: fixture.setup.model.exposed_model_id,
        route_class: "proxy_websocket",
        status: "half_open",
        reason_code: "test_probe",
        failure_count: 1,
        success_count: 0,
        opened_at: DateTime.add(now, -120, :second),
        half_opened_at: now,
        metadata: %{"probe_in_flight_count" => 0},
        created_at: now,
        updated_at: now
      })

    assert {:ok, %{admission: :probe, state: state}} = CircuitState.begin_attempt(fixture.setup.auth, fixture.setup.model, fixture.setup.assignment, "proxy_websocket")
    update!(Attempt, fixture.attempt.id, response_metadata: CircuitState.put_attempt_probe(%{}, state))
    assert %{metadata: %{"probe_in_flight_count" => 1}} = Repo.reload!(circuit)

    assert_task_exception_finalized(fixture.receipt)

    assert %{status: "half_open", failure_count: 1, success_count: 0, probe_admission_ids: [], metadata: %{"probe_in_flight_count" => 0}} = Repo.reload!(circuit)
    refute Map.has_key?(Repo.get!(Attempt, fixture.attempt.id).response_metadata, "routing_circuit_probe")
    assert Repo.all(BridgeDemotion) == []
  end

  test "a task exception after a retryable attempt still settles its reservation" do
    fixture = fixture()

    assert {:ok, _attempt} =
             Accounting.record_retryable_attempt_failure(fixture.attempt, %{
               last_error_code: "upstream_stream_error",
               response_status_code: 502
             })

    attempt_before = Repo.reload!(fixture.attempt)
    assert_task_exception_finalized(fixture.receipt)
    assert Repo.reload!(fixture.attempt) == attempt_before

    assert Enum.sort(
             Repo.all(
               from e in LedgerEntry,
                 where: e.request_id == ^fixture.request.id,
                 select: e.entry_kind
             )
           ) == ["release", "reservation", "settlement"]

    assert_task_exception_finalized(fixture.receipt)

    assert Repo.aggregate(
             from(e in LedgerEntry, where: e.request_id == ^fixture.request.id),
             :count
           ) == 3
  end

  test "a receipt that does not match the request is a no-op" do
    fixture = fixture()

    for receipt <- [
          %{fixture.receipt | api_key_id: Ecto.UUID.generate()},
          %{fixture.receipt | correlation_id: Ecto.UUID.generate()},
          %{fixture.receipt | request_id: Ecto.UUID.generate()}
        ] do
      assert :ok = Interruption.finalize_task_exception_request(receipt, @reason)
    end

    assert Repo.get!(Request, fixture.request.id).status == "in_progress"
    assert Repo.get!(Attempt, fixture.attempt.id).status == "in_progress"
    assert Repo.get!(CodexTurn, fixture.turn.id).status == "in_progress"
  end

  test "a delayed task exception cannot settle another attempt or replay generation" do
    fixture = fixture()
    before = snapshot(fixture)

    for receipt <- [
          %{fixture.receipt | attempt_id: Ecto.UUID.generate()},
          %{fixture.receipt | replay_generation: fixture.attempt.replay_generation + 1},
          Map.drop(fixture.receipt, [:attempt_id, :replay_generation])
        ] do
      assert :ok = Interruption.finalize_task_exception_request(receipt, @reason)
      assert snapshot(fixture) == before
      assert Accounting.reservation_outstanding?(fixture.request)
    end
  end

  test "a request without an attempt yet fails through the reservation path" do
    fixture = fixture()
    Repo.delete!(fixture.attempt)

    assert_task_exception_finalized(fixture.receipt)

    assert %Request{status: "failed", last_error_code: @reason, usage_status: "usage_unknown"} =
             Repo.get!(Request, fixture.request.id)

    assert %CodexTurn{status: "failed", error_code: @reason, final_attempt_id: nil} =
             Repo.get!(CodexTurn, fixture.turn.id)

    # Its own boundary, not the interruption one: nothing outside the turn
    # went away, the process carrying it toward dispatch died inside the
    # pre-attempt window (icoretech/codex-pooler-findings#187).
    assert [%LedgerEntry{entry_kind: "release", attempt_id: nil} = release] =
             Repo.all(
               from e in LedgerEntry,
                 where: e.request_id == ^fixture.request.id and e.entry_kind == "release"
             )

    assert release.details["release_reason"] == @reason

    assert release.details[PreAttemptRelease.detail_key()] == PreAttemptRelease.task_exception()
  end

  test "the byte-identical resend is admitted as one successor after a task exception" do
    fixture = fixture()
    assert_task_exception_finalized(fixture.receipt)

    assert {:ok, %ClientRetry.SuccessorClaim{request: successor}} = claim(fixture)
    assert successor.id != fixture.request.id
    assert ClientRetry.reserved_successor_claim?(successor.correlation_id)

    assert Repo.aggregate(
             from(t in CodexTurn, where: t.codex_session_id == ^fixture.session.id),
             :count
           ) == 2

    # The successor is the one retry; the predecessor cannot be claimed twice.
    assert {:error, _reason} = claim(fixture)
  end

  test "the byte-identical resend is admitted once after exact execution recovery" do
    parent = self()

    pid =
      start_supervised!(
        {Task,
         fn ->
           fixture = fixture(:request)
           send(parent, {:execution_fixture, fixture})

           receive do
             :finish -> :ok
           end
         end}
      )

    monitor = Process.monitor(pid)
    assert_receive {:execution_fixture, fixture}, 15_000
    send(pid, :finish)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}, 15_000

    CodexPooler.ExecutionProofSupport.publish_terminal!(fixture.attempt)

    assert {:ok, :recovered} =
             Accounting.RequestLifecycle.recover_dead_execution(
               fixture.request,
               fixture.attempt,
               DateTime.utc_now()
             )

    scope = %{
      pool_id: fixture.request.pool_id,
      api_key_id: fixture.request.api_key_id,
      model_id: fixture.request.model_id,
      endpoint: fixture.request.endpoint
    }

    for attrs <- [
          [owner_execution_id: nil],
          [owner_process_id: nil],
          [owner_instance_boot_id: nil],
          [replay_generation: 1]
        ] do
      before = snapshot(fixture)
      update!(Attempt, fixture.attempt.id, attrs)
      assert {:error, :terminal_predecessor} = claim(fixture)

      assert {:error, :terminal_predecessor} =
               FailedPredecessorResend.resolve(
                 fixture.request.correlation_id,
                 scope
               )

      restore!(before)
    end

    assert {:ok, %{predecessor_shape: :task_exception}} =
             FailedPredecessorResend.resolve(
               fixture.request.correlation_id,
               scope
             )

    assert {:ok, %ClientRetry.SuccessorClaim{request: successor}} = claim(fixture)
    assert successor.id != fixture.request.id
    assert {:error, _} = claim(fixture)
  end

  test "only the exact task-exception shape admits a successor" do
    fixture = fixture()
    assert_task_exception_finalized(fixture.receipt)

    for mutate <- [
          fn -> update!(Request, fixture.request.id, response_status_code: 499) end,
          fn -> update!(Request, fixture.request.id, last_error_code: "client_disconnected") end,
          fn -> update!(CodexTurn, fixture.turn.id, error_code: "client_disconnected") end,
          fn -> update!(CodexTurn, fixture.turn.id, final_attempt_id: nil) end,
          fn -> update!(Attempt, fixture.attempt.id, status: "in_progress") end,
          fn -> update!(Attempt, fixture.attempt.id, replay_generation: 1) end
        ] do
      snapshot = snapshot(fixture)
      mutate.()
      assert {:error, _reason} = claim(fixture)
      restore!(snapshot)
    end

    assert {:ok, %ClientRetry.SuccessorClaim{}} = claim(fixture)
  end

  defp fixture(claim_kind \\ :turn) do
    setup = accounting_setup()

    {:ok, session} =
      Gateway.start_codex_session(setup.auth, %{
        accepted_turn_state: "task-exception-#{System.unique_integer([:positive])}"
      })

    payload = %{
      "model" => setup.model.exposed_model_id,
      "input" => [],
      "client_metadata" => %{"turn_id" => "task-exception-turn"}
    }

    {:ok, identity} = WebsocketTurnIdentity.resolve(payload, session.id)

    claim =
      if claim_kind == :request,
        do: WebsocketTurnIdentity.request_claim_key(identity.semantic_turn_key, payload),
        else: identity.turn_claim_key

    replay_claim_digest = :crypto.strong_rand_bytes(32)

    witness =
      ClientRetry.original_witness!(replay_claim_digest, setup.api_key.runtime_revocation_epoch)

    {:ok, %{request: claimed}} =
      Accounting.claim_websocket_turn(setup.auth, setup.model, %{
        endpoint: "/backend-api/codex/responses",
        correlation_id: claim,
        native_client_retry_witness: witness
      })

    {:ok, reserved} =
      Accounting.reserve(setup.auth, setup.model, payload, %{
        endpoint: "/backend-api/codex/responses",
        transport: "websocket",
        correlation_id: claim,
        turn_claim: claimed
      })

    {:ok, attempt} = Accounting.create_attempt(reserved.request, setup.assignment)

    options =
      RequestOptions.for_websocket(%{request_id: claim})
      |> RequestOptions.put_continuity(semantic_turn_key: identity.semantic_turn_key)

    {:ok, turn} = SessionContinuity.start_codex_turn(session, reserved.request, options)
    :ok = SessionContinuity.mark_codex_turn_visible(reserved.request)

    receipt = %{
      session_id: session.id,
      request_id: reserved.request.id,
      correlation_id: claim,
      api_key_id: setup.api_key.id,
      owner_binding: nil,
      attempt_id: attempt.id,
      replay_generation: attempt.replay_generation
    }

    session = Repo.get!(CodexSession, session.id)

    %{
      setup: setup,
      session: session,
      request: reserved.request,
      attempt: attempt,
      turn: turn,
      payload: payload,
      receipt: receipt,
      # The successor claim carries the owner-idle validation the gateway
      # performs against the live owner before claiming.
      opts: %{
        endpoint: "/backend-api/codex/responses",
        requested_model: setup.model.exposed_model_id,
        runtime_revocation_epoch: setup.api_key.runtime_revocation_epoch,
        codex_session: session,
        semantic_turn_digest: identity.semantic_turn_key,
        original_request_claim: claim,
        replay_claim_digest: replay_claim_digest,
        owner_idle_validated?: true,
        owner_lease_token: session.owner_lease_token,
        owner_instance_id: session.owner_instance_id
      }
    }
  end

  defp claim(fixture) do
    Accounting.claim_client_retry_successor(
      fixture.setup.auth,
      fixture.setup.model,
      fixture.payload,
      fixture.opts
    )
  end

  defp assert_task_exception_finalized(receipt) do
    case Interruption.finalize_task_exception_request(receipt, @reason) do
      :ok -> :ok
      {:ok, %{after_commit_markers: markers}} -> assert(markers != [])
    end
  end

  defp update!(schema, id, attrs),
    do: schema |> Repo.get!(id) |> Ecto.Changeset.change(attrs) |> Repo.update!()

  defp snapshot(fixture) do
    %{
      request: Repo.get!(Request, fixture.request.id),
      attempt: Repo.get!(Attempt, fixture.attempt.id),
      turn: Repo.get!(CodexTurn, fixture.turn.id)
    }
  end

  defp restore!(snapshot) do
    for %schema{id: id} = row <- [snapshot.request, snapshot.attempt, snapshot.turn] do
      fields = schema.__schema__(:fields) -- [:id]

      schema
      |> Repo.get!(id)
      |> Ecto.Changeset.change(Map.take(row, fields))
      |> Repo.update!()
    end

    :ok
  end
end
