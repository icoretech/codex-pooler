defmodule CodexPooler.Accounting.RequestLifecycle.Recovery do
  @moduledoc false

  import Ecto.Query

  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request, RequestLogFacts}
  alias CodexPooler.Accounting.PreAttemptRelease
  alias CodexPooler.Accounting.RequestLifecycle
  alias CodexPooler.Accounting.RequestLifecycle.TurnClaimRelease
  alias CodexPooler.Gateway.Persistence.RuntimeCleanup
  alias CodexPooler.Gateway.Routing.CircuitState
  alias CodexPooler.Gateway.Runtime.Finalization.ExpiredOwnerGenerationCleanup
  alias CodexPooler.Repo

  @stale_after_seconds 6 * 60 * 60
  @request_statuses ~w(accepted in_progress)
  @attempt_statuses ~w(queued in_progress retryable_failed failed cancelled)
  @terminal_request_statuses ~w(succeeded failed rejected cancelled)
  @open_attempt_statuses ~w(queued in_progress)
  @recovery_code "stale_reservation_recovered"
  @turn_claim_recovery_code "stale_websocket_turn_claim_recovered"
  @terminal_attempt_recovery_code "terminal_request_attempt_recovered"
  @recovery_source "stale_reservation_recovery"

  @type summary :: %{
          required(:stale_reservations_released) => non_neg_integer(),
          required(:stale_reservations_settled) => non_neg_integer(),
          required(:stale_turn_claims_recovered) => non_neg_integer(),
          required(:stale_terminal_attempts_recovered) => non_neg_integer()
        }
  @type failures :: {:stale_reservation_candidates_failed, [{Ecto.UUID.t(), term()}]}

  # The rows are independent and read oldest first, so a row that fails on every
  # pass would otherwise keep all rows behind it, of any Pool, from ever being
  # recovered. Each failure is reported with its request id after the whole pass.
  @spec recover_stale_reservations(DateTime.t(), keyword()) :: {:ok, summary()} | {:error, failures(), summary()}
  def recover_stale_reservations(now, opts \\ []) do
    cutoff =
      DateTime.add(now, -Keyword.get(opts, :stale_after_seconds, @stale_after_seconds), :second)

    limit = Keyword.get(opts, :limit, 100)

    {summary, failures} =
      {initial_summary(), []}
      |> recover_each(stale_turn_claims(cutoff, limit), &recover_turn_claim(&1, now))
      |> recover_each(stale_requests(now, cutoff, limit), &recover_request(&1, now))
      |> recover_each(stale_terminal_attempts(cutoff, limit), &recover_terminal_attempt(&1, now))

    if failures == [],
      do: {:ok, summary},
      else: {:error, {:stale_reservation_candidates_failed, Enum.reverse(failures)}, summary}
  end

  defp recover_each(accumulator, candidates, recover) do
    Enum.reduce(candidates, accumulator, fn {request, _attempt} = candidate, {summary, failures} ->
      case recover.(candidate) do
        {:ok, :noop} -> {summary, failures}
        {:ok, recovered} -> {Map.update!(summary, recovered, &(&1 + 1)), failures}
        {:error, reason} -> {summary, [{request.id, reason} | failures]}
      end
    end)
  end

  defp stale_turn_claims(cutoff, limit) do
    Repo.all(
      from request in Request,
        left_join: reservation in LedgerEntry,
        on:
          reservation.request_id == request.id and reservation.entry_kind == "reservation" and
            reservation.amount_status == "recorded",
        where:
          request.status == "accepted" and request.transport == "websocket" and
            request.admitted_at <= ^cutoff and is_nil(reservation.id),
        order_by: [asc: request.admitted_at, asc: request.id],
        limit: ^limit,
        select: {request, nil}
    )
  end

  defp recover_turn_claim({%Request{id: request_id}, nil}, now) do
    Repo.transaction(fn ->
      request =
        Repo.one!(
          from locked_request in Request,
            where: locked_request.id == ^request_id,
            lock: "FOR UPDATE"
        )

      # The claim is given up with the row (findings#206 row 206-421): a
      # recovered claim-only row keeps its history under a fresh correlation
      # id, because `stale_websocket_turn_claim_recovered` is no verdict the
      # resend policy admits, and the row used to fence every resend of its
      # request for good. A row that holds more than its claim keeps it.
      if stale_turn_claim?(request) do
        TurnClaimRelease.close!(
          request,
          %{
            status: "failed",
            usage_status: "not_applicable",
            completed_at: now,
            response_status_code: 499,
            last_error_code: @turn_claim_recovery_code
          },
          :stale_claim_recovered
        )

        :stale_turn_claims_recovered
      else
        :noop
      end
    end)
  end

  defp stale_turn_claim?(%Request{id: request_id, status: "accepted", transport: "websocket"}) do
    not Repo.exists?(
      from entry in LedgerEntry,
        where:
          entry.request_id == ^request_id and entry.entry_kind == "reservation" and
            entry.amount_status == "recorded"
    )
  end

  defp stale_turn_claim?(%Request{}), do: false

  defp stale_requests(now, cutoff, limit) do
    Repo.all(
      from request in Request,
        join: reservation in LedgerEntry,
        on:
          reservation.request_id == request.id and reservation.entry_kind == "reservation" and
            reservation.amount_status == "recorded",
        left_join: release in LedgerEntry,
        on: release.request_id == request.id and release.entry_kind == "release",
        left_join: replay in CodexPooler.Accounting.RequestReplayEntitlement,
        on: replay.request_id == request.id,
        where:
          request.status in ^@request_statuses and request.admitted_at <= ^cutoff and
            is_nil(release.id) and is_nil(replay.id),
        order_by: [asc: request.admitted_at, asc: request.id],
        limit: ^limit,
        select: request
    )
    # The attempt this sweep would settle is also the attempt the liveness
    # guard has to judge: its own incarnation owns the work, not whichever
    # incarnation currently holds its session (findings#253). It is read once
    # here and carried to the settlement.
    |> Enum.map(&{&1, latest_attempt(&1.id)})
    |> Enum.reject(fn {request, attempt} ->
      RuntimeCleanup.active_runtime_request?(request, attempt, now, [])
    end)
  end

  defp recover_request({request, nil}, now) do
    with {:ok, _result} <- release_undispatched_request(request, now), do: {:ok, :stale_reservations_released}
  end

  defp recover_request({request, %Attempt{} = attempt}, now) do
    with {:ok, _result} <- settle_dispatched_request(request, attempt, now), do: {:ok, :stale_reservations_settled}
  end

  defp latest_attempt(request_id) do
    Repo.one(
      from attempt in Attempt,
        where: attempt.request_id == ^request_id and attempt.status in ^@attempt_statuses,
        order_by: [desc: attempt.attempt_number],
        limit: 1
    )
  end

  defp stale_terminal_attempts(cutoff, limit) do
    Repo.all(
      from attempt in Attempt,
        join: request in Request,
        on: request.id == attempt.request_id,
        where:
          request.status in ^@terminal_request_statuses and
            attempt.status in @open_attempt_statuses and attempt.started_at <= ^cutoff,
        order_by: [asc: attempt.started_at, asc: attempt.id],
        limit: ^limit,
        select: {request, attempt}
    )
  end

  defp recover_terminal_attempt({%Request{id: request_id}, %Attempt{id: attempt_id}}, now) do
    Repo.transaction(fn ->
      request =
        Repo.one(
          from locked_request in Request,
            where: locked_request.id == ^request_id,
            lock: "FOR UPDATE"
        )

      attempt =
        Repo.one(
          from locked_attempt in Attempt,
            where: locked_attempt.id == ^attempt_id,
            lock: "FOR UPDATE"
        )

      if terminal_request_with_open_attempt?(request, attempt) do
        # A half-open probe this attempt claimed went stale hours before the
        # cutoff and is no longer its to release; only its receipt is dropped.
        attempt =
          attempt
          |> Ecto.Changeset.change(%{
            status: "failed",
            completed_at: now,
            retryable: false,
            network_error_code: @terminal_attempt_recovery_code,
            error_message: "open attempt recovered after request lifecycle had already completed",
            usage_status: "usage_unknown",
            response_metadata: CircuitState.drop_attempt_probe(attempt.response_metadata || %{})
          })
          |> Repo.update!()

        RequestLogFacts.record_attempt_written!(attempt)
        :stale_terminal_attempts_recovered
      else
        :noop
      end
    end)
  end

  defp terminal_request_with_open_attempt?(
         %Request{status: request_status},
         %Attempt{status: attempt_status}
       ) do
    request_status in @terminal_request_statuses and attempt_status in @open_attempt_statuses
  end

  defp terminal_request_with_open_attempt?(_request, _attempt), do: false

  # Both recovery branches write the same `@recovery_code`, so the error code
  # alone has never separated a reservation abandoned before any attempt from
  # one settled after a dispatched attempt; telling them apart meant joining
  # `attempts`. The phase records that separation on the release itself, and
  # names this branch for what it is: nothing live ever reached the turn.
  defp release_undispatched_request(%Request{} = request, now) do
    RequestLifecycle.finalize_reserved_request_failure(request, %{
      request_status: "failed",
      response_status_code: 499,
      last_error_code: @recovery_code,
      usage_status: "not_applicable",
      pre_attempt_phase: PreAttemptRelease.stale_sweep(),
      now: now,
      before_commit: recover_stale_turn(request, nil, now)
    })
  end

  defp settle_dispatched_request(%Request{} = request, %Attempt{} = attempt, now) do
    ExpiredOwnerGenerationCleanup.with_stale_backstop_authority(request, attempt, fn ->
      RequestLifecycle.finalize_request(request, attempt, %{
        request_status: "failed",
        attempt_status: "failed",
        response_status_code: 499,
        last_error_code: @recovery_code,
        error_message: "stale reservation recovered after request lifecycle was abandoned",
        usage: %{status: "usage_unknown", source: @recovery_source},
        now: now,
        before_commit: recover_stale_turn(request, attempt, now)
      })
    end)
  end

  # The request's turn is interrupted inside the settlement's own transaction
  # (`RequestLifecycle`'s `:before_commit`), so no reader sees the request
  # recovered while its turn is still open (findings#288).
  defp recover_stale_turn(%Request{id: request_id}, attempt, now) when is_binary(request_id) do
    fn _settled ->
      RuntimeCleanup.recover_stale_request_turn(request_id, attempt_id(attempt),
        now: now,
        error_code: @recovery_code
      )
    end
  end

  defp attempt_id(%Attempt{id: attempt_id}) when is_binary(attempt_id), do: attempt_id
  defp attempt_id(_attempt), do: nil

  defp initial_summary do
    %{
      stale_reservations_released: 0,
      stale_reservations_settled: 0,
      stale_turn_claims_recovered: 0,
      stale_terminal_attempts_recovered: 0
    }
  end
end
