defmodule CodexPooler.Accounting.RequestLifecycle do
  @moduledoc """
  Request admission, attempt settlement, and ledger lifecycle APIs.

  The context stores metadata-only request information. Caller payloads may be
  used for token estimates, but raw prompt/output bodies are never persisted.
  """

  import Ecto.Query

  alias CodexPooler.Accounting.NativeContentFilterRetry
  alias CodexPooler.Gateway.Runtime.Finalization.ExpiredOwnerGenerationCleanup
  alias CodexPooler.Upstreams.Lifecycle.CredentialFencing

  alias CodexPooler.Accounting.{
    Attempt,
    ClientRetry,
    LedgerEntry,
    Metadata,
    ModelObservation,
    PreAttemptRelease,
    PricingResolution,
    Request,
    RequestLogFacts,
    RequestReplayEntitlement,
    Rollups
  }

  alias CodexPooler.Accounting.RequestLifecycle.{
    AbsentInstanceRecovery,
    IdentitySnapshot,
    LedgerEntries,
    Recovery,
    ReferenceLocks,
    Reservation
  }

  alias CodexPooler.Catalog.Model
  alias CodexPooler.Events
  alias CodexPooler.Gateway.Persistence.RuntimeCleanup
  alias CodexPooler.Platform.ExecutionIdentity
  alias CodexPooler.Platform.ExecutionTerminalProofs
  alias CodexPooler.Platform.ForwardedGenerationEnds
  alias CodexPooler.Platform.InstancePresence
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment

  @usage_pending "usage_pending"
  @usage_known "usage_known"
  @usage_unknown "usage_unknown"
  @usage_not_applicable "not_applicable"
  @dispatchable_request_statuses ~w(accepted in_progress)
  @retryable_attempt_statuses ~w(queued in_progress)
  @type auth :: CodexPooler.Access.auth_context()
  @type model_ref :: Model.t() | Ecto.UUID.t() | String.t() | nil
  @type accounting_error :: Metadata.accounting_error()
  @type request_result_row :: %{required(:request) => Request.t(), optional(atom()) => term()}
  @type request_result :: {:ok, request_result_row()} | {:error, accounting_error()}
  @type finalization_disposition :: :inserted | :replaced | :reused

  @type internal_request_result_row :: %{
          required(:request) => Request.t(),
          required(:finalization_disposition) => finalization_disposition(),
          optional(atom()) => term()
        }

  @type internal_request_result ::
          {:ok, internal_request_result_row()} | {:error, accounting_error()}

  @spec reserve(auth(), model_ref(), map(), map()) :: request_result()
  def reserve(auth, model_or_id, payload, opts \\ %{})

  # Reason: public boundary accepts multiple model lookup outcomes.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def reserve(%{pool: _pool, api_key: _api_key} = auth, model_or_id, payload, opts)
      when is_map(payload) do
    case normalize_model(model_or_id) do
      %Model{} = model ->
        auth
        |> Reservation.reserve_for_model(model, payload, opts)
        |> tap_request_log_event("request_reserved")

      nil ->
        {:error, Metadata.accounting_error(:model_not_found, "model was not found")}

      {:error, _reason} = error ->
        error
    end
  end

  def reserve(_auth, _model_or_id, _payload, _opts),
    do: {:error, Metadata.accounting_error(:invalid_request, "authenticated pool and api key are required")}

  @spec claim_websocket_turn(auth(), model_ref(), map()) :: request_result()
  def claim_websocket_turn(%{pool: _pool, api_key: _api_key} = auth, model_or_id, opts) do
    case normalize_model(model_or_id) do
      %Model{} = model -> Reservation.claim_websocket_turn(auth, model, opts)
      nil -> {:error, Metadata.accounting_error(:model_not_found, "model was not found")}
      {:error, _reason} = error -> error
    end
  end

  def claim_websocket_turn(_auth, _model_or_id, _opts),
    do: {:error, Metadata.accounting_error(:invalid_request, "authenticated pool and api key are required")}

  @spec release_websocket_turn_claim(Request.t()) :: {:ok, :released | :kept} | {:error, term()}
  defdelegate release_websocket_turn_claim(request), to: Reservation

  @spec claim_client_retry_successor(auth(), model_ref(), map(), map()) ::
          {:ok, CodexPooler.Accounting.ClientRetry.SuccessorClaim.t()} | {:error, atom() | map()}
  def claim_client_retry_successor(
        %{pool: _pool, api_key: _api_key} = auth,
        model_or_id,
        payload,
        opts
      )
      when is_map(payload) and is_map(opts) do
    case normalize_model(model_or_id) do
      %Model{} = model -> Reservation.claim_client_retry_successor(auth, model, payload, opts)
      nil -> {:error, :authorization_changed}
      {:error, _reason} -> {:error, :authorization_changed}
    end
  end

  def claim_client_retry_successor(_auth, _model_or_id, _payload, _opts),
    do: {:error, :authorization_changed}

  @spec claim_compaction_retry_successor(auth(), model_ref(), map(), map()) ::
          {:ok, CodexPooler.Accounting.ClientRetry.SuccessorClaim.t()} | {:error, atom() | map()}
  def claim_compaction_retry_successor(%{pool: _, api_key: _} = auth, model_or_id, payload, opts)
      when is_map(payload) and is_map(opts) do
    case normalize_model(model_or_id) do
      %Model{} = model -> Reservation.claim_compaction_retry_successor(auth, model, payload, opts)
      _invalid -> {:error, :authorization_changed}
    end
  end

  def claim_compaction_retry_successor(_auth, _model_or_id, _payload, _opts),
    do: {:error, :authorization_changed}

  @spec record_denied_request(auth(), model_ref(), map()) :: request_result()
  def record_denied_request(auth, model_or_id, opts \\ %{})

  # Reason: denied requests still need complete metadata normalization.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  def record_denied_request(%{pool: _pool, api_key: _api_key} = auth, model_or_id, opts) do
    Reservation.record_denied_request(auth, model_or_id, opts)
    |> tap_request_log_event("request_rejected")
  end

  def record_denied_request(_auth, _model_or_id, _opts),
    do: {:error, Metadata.accounting_error(:invalid_request, "authenticated pool and api key are required")}

  @spec recover_stale_reservations(DateTime.t(), keyword()) :: {:ok, Recovery.summary()} | {:error, Recovery.failures(), Recovery.summary()}
  def recover_stale_reservations(now \\ DateTime.utc_now(), opts \\ []) do
    Recovery.recover_stale_reservations(DateTime.truncate(now, :microsecond), opts)
  end

  @spec recover_absent_instance_attempts(DateTime.t(), keyword()) ::
          {:ok, AbsentInstanceRecovery.summary()}
          | {:error, term(), AbsentInstanceRecovery.summary()}
  def recover_absent_instance_attempts(now \\ DateTime.utc_now(), opts \\ []) do
    AbsentInstanceRecovery.recover_absent_instance_attempts(
      DateTime.truncate(now, :microsecond),
      opts
    )
  end

  @spec recover_dead_execution_attempts(DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term(), map()}
  def recover_dead_execution_attempts(now \\ DateTime.utc_now(), opts \\ []),
    do: __MODULE__.DeadExecutionRecovery.recover(DateTime.truncate(now, :microsecond), opts)

  @spec recover_admission_executions(DateTime.t(), keyword()) ::
          {:ok, map()} | {:error, term(), map()}
  def recover_admission_executions(now \\ DateTime.utc_now(), opts \\ []),
    do: __MODULE__.AdmissionExecutionRecovery.recover(DateTime.truncate(now, :microsecond), opts)

  @spec create_attempt(Request.t(), PoolUpstreamAssignment.t(), map()) ::
          {:ok, Attempt.t()} | {:error, Ecto.Changeset.t() | accounting_error()}
  def create_attempt(%Request{} = request, %PoolUpstreamAssignment{} = assignment, attrs \\ %{}) do
    timestamp = now(attrs)

    Repo.transaction(fn ->
      request =
        Repo.one!(
          from locked_request in Request,
            where: locked_request.id == ^request.id,
            lock: "FOR UPDATE"
        )

      ensure_request_dispatchable!(request)
      ensure_no_request_replay!(request.id)
      insert_attempt!(request, assignment, attrs, timestamp)
    end)
    |> unwrap_transaction()
  end

  @spec create_client_retry_dispatch_attempt(
          Request.t(),
          PoolUpstreamAssignment.t(),
          ClientRetry.DispatchAuthority.t(),
          map()
        ) :: {:ok, Attempt.t()} | {:error, Ecto.Changeset.t() | accounting_error()}
  def create_client_retry_dispatch_attempt(request, assignment, authority, attrs \\ %{})

  def create_client_retry_dispatch_attempt(
        %Request{} = request,
        %PoolUpstreamAssignment{} = assignment,
        %ClientRetry.DispatchAuthority{} = authority,
        attrs
      ) do
    timestamp = now(attrs)

    Repo.transaction(fn ->
      request =
        Repo.one!(
          from locked_request in Request,
            where: locked_request.id == ^request.id,
            lock: "FOR UPDATE"
        )

      ensure_request_dispatchable!(request)

      case ClientRetry.validate_dispatch_authority(request, authority) do
        :ok ->
          :ok

        {:error, :invalid_client_retry_dispatch_authority} ->
          Repo.rollback(
            Metadata.accounting_error(
              :invalid_client_retry_dispatch_authority,
              "client retry dispatch authority is invalid"
            )
          )
      end

      ensure_no_request_replay!(request.id)

      if Repo.exists?(from attempt in Attempt, where: attempt.request_id == ^request.id) do
        Repo.rollback(
          Metadata.accounting_error(
            :client_retry_dispatch_claimed,
            "client retry dispatch attempt was already claimed"
          )
        )
      end

      insert_attempt!(request, assignment, Map.put(attrs, :replay_generation, 0), timestamp)
    end)
    |> unwrap_transaction()
  end

  def create_client_retry_dispatch_attempt(_request, _assignment, _authority, _attrs),
    do:
      {:error,
       Metadata.accounting_error(
         :invalid_client_retry_dispatch_authority,
         "client retry dispatch authority is invalid"
       )}

  @spec record_retryable_attempt_failure(Attempt.t(), map()) ::
          {:ok, Attempt.t()} | {:error, Ecto.Changeset.t() | accounting_error()}
  @doc """
  Records the upstream transport an attempt actually used when it differs from
  the request's downstream transport (an HTTP turn bridged over an upstream
  websocket). The request keeps the downstream protocol.
  """
  @spec mark_attempt_upstream_transport(Attempt.t(), String.t()) ::
          {:ok, Attempt.t()} | {:error, Ecto.Changeset.t()}
  def mark_attempt_upstream_transport(%Attempt{} = attempt, transport)
      when is_binary(transport) do
    attempt
    |> Ecto.Changeset.change(%{transport: transport})
    |> Repo.update()
  end

  def record_retryable_attempt_failure(%Attempt{} = attempt, attrs \\ %{}) do
    timestamp = now(attrs)

    Repo.transaction(fn ->
      request_snapshot = Repo.get!(Request, attempt.request_id)
      :ok = lock_replay_prefix(request_snapshot)

      request =
        Repo.one!(
          from locked_request in Request,
            where: locked_request.id == ^attempt.request_id,
            lock: "FOR UPDATE"
        )

      ensure_request_dispatchable!(request)

      attempt =
        Repo.one!(
          from locked_attempt in Attempt,
            where: locked_attempt.id == ^attempt.id,
            lock: "FOR UPDATE"
        )

      replay_entitlement =
        Repo.one(
          from replay in RequestReplayEntitlement,
            where: replay.request_id == ^request.id,
            lock: "FOR UPDATE"
        )

      if replay_finalization_authority(attempt, replay_entitlement, attrs) == :stale_generation do
        %{
          request: Repo.reload!(request),
          attempt: Repo.reload!(attempt),
          finalization_disposition: :reused,
          stale_generation?: true
        }
      else
        ensure_attempt_retryable!(attempt)
        run_before_finalize!(attrs)
        persist_retryable_attempt_failure(attempt, attrs, timestamp)
      end
    end)
    |> unwrap_transaction()
  end

  defp persist_retryable_attempt_failure(attempt, attrs, timestamp) do
    usage = normalize_final_usage(Map.get(attrs, :usage, %{}), "failed")

    attempt
    |> Ecto.Changeset.change(%{
      status: Map.get(attrs, :attempt_status, "retryable_failed"),
      completed_at: timestamp,
      upstream_status_code: Map.get(attrs, :response_status_code),
      retryable: true,
      network_error_code: blank_to_nil(Map.get(attrs, :last_error_code)),
      error_message: blank_to_nil(Map.get(attrs, :error_message)),
      latency_ms: Map.get(attrs, :latency_ms),
      usage_status: Map.get(attrs, :usage_status, @usage_unknown),
      served_model: usage.served_model,
      model_observation: usage.model_observation,
      response_metadata:
        attrs
        |> Map.get(:attempt_metadata, %{})
        |> Metadata.sanitize_metadata()
        |> ExpiredOwnerGenerationCleanup.preserve(attempt)
        |> keep_downstream_delivery_receipt(attempt.id)
    })
    |> Repo.update()
    |> case do
      {:ok, attempt} ->
        RequestLogFacts.record_attempt_written!(attempt)
        attempt

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  @doc false
  @spec with_current_replay_generation(Request.t(), Attempt.t(), (-> result)) ::
          {:ok, result} | {:error, :stale_generation}
        when result: term()
  def with_current_replay_generation(%Request{} = request, %Attempt{} = attempt, callback)
      when is_function(callback, 0) do
    Repo.transaction(fn ->
      request = Repo.get!(Request, request.id)

      {_request, attempt, _reservation, _settlement, entitlement} =
        lock_finalization_rows(request, attempt)

      if replay_finalization_authority(attempt, entitlement, %{}) == :stale_generation do
        Repo.rollback(:stale_generation)
      else
        callback.()
      end
    end)
    |> unwrap_transaction()
  end

  @doc false
  @spec with_current_lifecycle_generation(Request.t(), Attempt.t(), (-> result)) ::
          {:ok, result} | {:error, :stale_generation}
        when result: term()
  def with_current_lifecycle_generation(%Request{} = request, %Attempt{} = attempt, callback)
      when is_function(callback, 0) do
    Repo.transaction(fn ->
      request = Repo.get!(Request, request.id)

      {_request, attempt, _reservation, entitlement} =
        lock_lifecycle_rows(request, attempt)

      if replay_finalization_authority(attempt, entitlement, %{}) == :stale_generation do
        Repo.rollback(:stale_generation)
      else
        callback.()
      end
    end)
    |> unwrap_transaction()
  end

  defp ensure_request_dispatchable!(%Request{status: status, completed_at: nil})
       when status in @dispatchable_request_statuses,
       do: :ok

  defp ensure_request_dispatchable!(%Request{}) do
    Repo.rollback(
      Metadata.accounting_error(
        :request_already_finalized,
        "request lifecycle completed before another upstream attempt could start"
      )
    )
  end

  defp ensure_no_request_replay!(request_id) do
    if Repo.exists?(from replay in RequestReplayEntitlement, where: replay.request_id == ^request_id) do
      Repo.rollback(
        Metadata.accounting_error(
          :request_replay_required,
          "request replay attempt requires one-shot replay authorization"
        )
      )
    end

    :ok
  end

  defp ensure_attempt_retryable!(%Attempt{status: status, completed_at: nil})
       when status in @retryable_attempt_statuses,
       do: :ok

  defp ensure_attempt_retryable!(%Attempt{}) do
    Repo.rollback(
      Metadata.accounting_error(
        :attempt_already_finalized,
        "upstream attempt completed before retryable failure could be recorded"
      )
    )
  end

  @spec finalize_reserved_request_failure(Request.t(), map()) :: request_result()
  def finalize_reserved_request_failure(%Request{} = request, attrs \\ %{}) do
    caller_owned_transaction? = Repo.in_transaction?()
    request_status = Map.get(attrs, :request_status, Map.get(attrs, :status, "failed"))
    last_error_code = blank_to_nil(Map.get(attrs, :last_error_code))
    usage_status = Map.get(attrs, :usage_status, @usage_not_applicable)

    # A release written after a terminal attempt (`released_after_attempt:`)
    # is not a pre-attempt release: it carries that attempt's id, no phase
    # key, and never enters the pre-attempt series (findings#221).
    released_after_attempt =
      case Map.get(attrs, :released_after_attempt) do
        %Attempt{} = attempt -> attempt
        _other -> nil
      end

    pre_attempt_phase =
      if released_after_attempt,
        do: nil,
        else: PreAttemptRelease.phase(Map.get(attrs, :pre_attempt_phase))

    Repo.transaction(fn ->
      # A `:before_commit` callback writes the request's turn inside this
      # transaction (see `run_before_commit!/2`), so the codex session, the
      # API key reader lock and the turn are locked first, in the canonical
      # order `finalize_request_with_disposition/3` takes: without them the
      # turn write would follow the request lock below and invert it.
      if before_commit?(attrs), do: :ok = lock_replay_prefix(request)

      request =
        Repo.one!(
          from locked_request in Request,
            where: locked_request.id == ^request.id,
            lock: "FOR UPDATE"
        )

      # A request that already completed keeps its outcome and failure reason:
      # a second reservation-failure finalization (a drain racing a task
      # exception, an interruption racing a rejection) must not rewrite a
      # terminal row or re-count its release (findings#221).
      ensure_request_dispatchable!(request)

      timestamp = ClientRetry.completion_timestamp(request, now(attrs))

      request =
        request
        |> Ecto.Changeset.change(%{
          status: request_status,
          usage_status: usage_status,
          completed_at: timestamp,
          response_status_code: Map.get(attrs, :response_status_code),
          last_error_code: last_error_code
        })
        |> Repo.update!()

      reservation =
        Repo.get_by!(
          LedgerEntry,
          source_event_id: LedgerEntries.reservation_source_event_id(request.id)
        )

      {release, release_status} =
        request
        |> LedgerEntries.reservation_failure_release_attrs(
          reservation,
          usage_status,
          last_error_code,
          pre_attempt_phase,
          timestamp,
          released_after_attempt
        )
        |> LedgerEntries.create_or_get_with_status!()

      %{
        request: request,
        attempt: released_after_attempt,
        release: release,
        release_status: release_status
      }
      |> run_before_commit!(attrs)
    end)
    |> unwrap_transaction()
    |> attach_pre_attempt_release_marker(pre_attempt_phase, last_error_code)
    |> emit_pre_attempt_release_after_commit(caller_owned_transaction?)
    |> strip_release_status()
    |> tap_request_finalized_events_unless_stale()
  end

  # Counted only for the write that created the release, and counted apart
  # from every settlement of a dispatched attempt: a pre-attempt abandonment
  # that used to surface only as a six-hour backstop row is a live series
  # here. An immutable release that already existed is not a second
  # abandonment.
  #
  # A nested transaction has released only a savepoint. It hands the marker to
  # its owner, while the outermost call emits only after its transaction has
  # returned successfully. This is the same commit boundary used by stream
  # interruption outcomes and prevents a later turn failure from counting a
  # release row the shared transaction rolls back.
  defp attach_pre_attempt_release_marker(result, nil, _last_error_code), do: result

  defp attach_pre_attempt_release_marker(
         {:ok, %{request: request, release_status: :inserted} = value},
         pre_attempt_phase,
         last_error_code
       ) do
    marker = PreAttemptRelease.marker(pre_attempt_phase, request.transport, last_error_code)
    {:ok, Map.put(value, :after_commit_markers, [marker])}
  end

  defp attach_pre_attempt_release_marker(result, _pre_attempt_phase, _last_error_code), do: result

  defp emit_pre_attempt_release_after_commit(
         {:ok, %{after_commit_markers: markers} = value},
         false
       ) do
    Enum.each(markers, &PreAttemptRelease.emit_marker/1)
    {:ok, Map.delete(value, :after_commit_markers)}
  end

  defp emit_pre_attempt_release_after_commit(result, _caller_owned_transaction?), do: result

  defp strip_release_status({:ok, %{} = value}), do: {:ok, Map.delete(value, :release_status)}
  defp strip_release_status(result), do: result

  defp tap_request_finalized_events_unless_stale({:ok, %{stale_generation?: true}} = result),
    do: result

  defp tap_request_finalized_events_unless_stale(result), do: tap_request_finalized_events(result)

  @spec finalize_request(Request.t(), Attempt.t(), map()) :: request_result()
  def finalize_request(%Request{} = request, %Attempt{} = attempt, attrs \\ %{}) do
    request
    |> finalize_request_with_disposition(attempt, attrs)
    |> strip_finalization_disposition()
  end

  @doc false
  @spec recover_dead_execution(Request.t(), Attempt.t(), DateTime.t(), keyword()) ::
          {:ok, :recovered | :noop} | {:error, term()}
  def recover_dead_execution(request, candidate, timestamp, opts \\ []) do
    recover_execution(request, candidate, timestamp, :terminal, opts)
  end

  @doc false
  @spec recover_absent_execution(Request.t(), Attempt.t(), DateTime.t(), keyword()) ::
          {:ok, :recovered | :noop} | {:error, term()}
  def recover_absent_execution(request, candidate, timestamp, opts) do
    recover_execution(request, candidate, timestamp, :absent, opts)
  end

  @doc false
  @spec recover_restarted_http_execution(Request.t(), Attempt.t(), DateTime.t()) ::
          {:ok, :recovered | :noop} | {:error, term()}
  def recover_restarted_http_execution(request, attempt, timestamp) do
    recover_execution(request, attempt, timestamp, :restarted_http, [])
  end

  @doc false
  @spec execution_recovery_authority(Attempt.t()) :: :terminal | :absent | nil
  def execution_recovery_authority(%Attempt{replay_generation: 0} = attempt) do
    cond do
      ExecutionTerminalProofs.terminal?(attempt) -> :terminal
      ExecutionTerminalProofs.valid_identity?(attempt) and execution_recovery_authorized?(attempt, :absent, []) -> :absent
      true -> nil
    end
  end

  def execution_recovery_authority(%Attempt{}), do: nil

  defp recover_execution(request, candidate, timestamp, authority, opts) do
    with {:ok, candidate} <- ExpiredOwnerGenerationCleanup.observe_pending(candidate) do
      recover_observed_execution(request, candidate, timestamp, authority, opts)
    end
  end

  defp recover_observed_execution(request, candidate, timestamp, authority, opts) do
    Repo.transaction(
      fn ->
        if Keyword.get(opts, :skip_locked, false), do: Repo.query!("SET LOCAL lock_timeout = '1ms'", [])

        {request, attempt, _reservation, settlement, entitlement} =
          lock_finalization_rows(request, candidate)

        latest_id =
          Repo.one(
            from a in Attempt,
              where: a.request_id == ^request.id,
              order_by: [desc: a.attempt_number],
              limit: 1,
              select: a.id
          )

        if recoverable_execution?(request, attempt, candidate, latest_id, settlement, entitlement) and
             execution_recovery_authorized?(attempt, authority, opts) do
          finalize_dead_execution(request, attempt, timestamp, authority)
        else
          :noop
        end
      end,
      Keyword.take(opts, [:timeout, :deadline, :checkout_retries])
    )
  end

  defp recoverable_execution?(request, attempt, candidate, latest_id, settlement, entitlement) do
    request.status in @dispatchable_request_statuses and
      attempt.status in @retryable_attempt_statuses and latest_id == candidate.id and
      same_execution?(attempt, candidate) and
      is_nil(settlement) and is_nil(entitlement)
  end

  defp execution_recovery_authorized?(attempt, :terminal, opts),
    do: ExecutionTerminalProofs.terminal?(attempt, opts)

  defp execution_recovery_authorized?(attempt, :restarted_http, opts) do
    now = InstancePresence.database_now()
    owner = InstancePresence.Identity.owner(attempt.owner_instance_id, attempt.owner_instance_boot_id)

    attempt.transport == "http_sse" and ExecutionTerminalProofs.valid_identity?(attempt) and
      InstancePresence.observer_fresh?(now, opts) and
      InstancePresence.slot_restarted_after?(owner, attempt.started_at, now) and
      ExecutionIdentity.status(attempt) != :alive
  end

  defp execution_recovery_authorized?(attempt, :absent, opts) do
    presence_now = InstancePresence.database_now()

    owner =
      InstancePresence.Identity.owner(attempt.owner_instance_id, attempt.owner_instance_boot_id)

    InstancePresence.observer_fresh?(presence_now, opts) and
      InstancePresence.absent?(owner, presence_now, opts) and
      absent_execution_dead?(attempt, owner)
  end

  # Stale presence is candidate evidence, never proof: the owner may be alive
  # with failing heartbeat writes (findings#214). Exact death comes from a
  # reachable owner node reporting the execution gone, or, without BEAM
  # connectivity to the owner (the production worker topology, findings#207),
  # from a successor publishing under the same node name or exclusive slot, or
  # from the session owner that served a forwarded attempt recording that the
  # generation ended where the executor could no longer settle it as a
  # success (findings#290): a replaced pod comes back under no name or slot
  # of its predecessor. A reachable owner reporting the execution alive
  # vetoes all three.
  defp absent_execution_dead?(attempt, owner) do
    case ExecutionIdentity.status(attempt) do
      :dead -> true
      :alive -> false
      :unknown -> InstancePresence.superseded?(owner) or ForwardedGenerationEnds.ended?(attempt)
    end
  end

  defp same_execution?(attempt, candidate) do
    attempt.replay_generation == 0 and candidate.replay_generation == 0 and
      Map.take(attempt, [
        :owner_execution_id,
        :owner_instance_id,
        :owner_instance_boot_id,
        :owner_process_id
      ]) ==
        Map.take(candidate, [
          :owner_execution_id,
          :owner_instance_id,
          :owner_instance_boot_id,
          :owner_process_id
        ])
  end

  defp finalize_dead_execution(request, attempt, timestamp, authority) do
    case ExpiredOwnerGenerationCleanup.read(attempt) do
      {:ok, %{"phase" => "ended"} = witness} ->
        if ExpiredOwnerGenerationCleanup.matches_request?(witness, request),
          do: finalize_dead_execution_with_code(request, attempt, timestamp, "owner_unavailable"),
          else: :noop

      :none ->
        code = if authority in [:absent, :restarted_http], do: "absent_instance_recovered", else: "dead_execution_recovered"
        finalize_dead_execution_with_code(request, attempt, timestamp, code)

      _unconfirmed ->
        :noop
    end
  end

  defp finalize_dead_execution_with_code(request, attempt, timestamp, code) do
    case finalize_request(request, attempt, %{
           request_status: "failed",
           attempt_status: "failed",
           response_status_code: 499,
           last_error_code: code,
           error_message: "request execution ended before settlement",
           usage: %{status: "usage_unknown", source: code},
           now: timestamp
         }) do
      {:ok, _result} ->
        RuntimeCleanup.recover_stale_request_turn(request.id, attempt.id,
          now: timestamp,
          error_code: code
        )

        :recovered

      {:error, reason} ->
        Repo.rollback(reason)
    end
  end

  @doc false
  @spec finalize_request_with_disposition(Request.t(), Attempt.t(), map()) ::
          internal_request_result()
  def finalize_request_with_disposition(
        %Request{} = request,
        %Attempt{} = attempt,
        attrs \\ %{}
      ) do
    finalize_request_transaction(request, attempt, attrs, false)
  end

  @doc false
  @spec reconcile_request_with_disposition(Request.t(), Attempt.t(), map()) :: internal_request_result()
  def reconcile_request_with_disposition(%Request{} = request, %Attempt{} = attempt, attrs) do
    finalize_request_transaction(request, attempt, attrs, true)
  end

  defp finalize_request_transaction(original_request, original_attempt, attrs, reconcile?) do
    request = original_request
    attempt = original_attempt
    request_status = Map.get(attrs, :request_status, Map.get(attrs, :status, "succeeded"))

    attempt_status =
      Map.get(attrs, :attempt_status, request_status_to_attempt_status(request_status))

    usage = normalize_final_usage(Map.get(attrs, :usage, %{}), request_status)
    response_status_code = Map.get(attrs, :response_status_code)
    retry_count = Map.get(attrs, :retry_count, request.retry_count || 0)
    last_error_code = blank_to_nil(Map.get(attrs, :last_error_code))
    error_message = blank_to_nil(Map.get(attrs, :error_message))

    finalization = %{
      attempt_status: attempt_status,
      request_status: request_status,
      response_status_code: response_status_code,
      retry_count: retry_count,
      last_error_code: last_error_code,
      error_message: error_message,
      timestamp: nil
    }

    Repo.transaction(fn ->
      {request, attempt, reservation, existing_settlement, replay_entitlement} =
        lock_finalization_rows(request, attempt)

      timestamp =
        if replay_entitlement,
          do: replay_db_now(),
          else: ClientRetry.completion_timestamp(request, now(attrs))

      finalization =
        %{finalization | timestamp: timestamp}
        |> ExpiredOwnerGenerationCleanup.finalization(request, attempt)

      replay_entitlement =
        reconciliation_authority(original_request, original_attempt, request, attempt, replay_entitlement, attrs, reconcile?)

      if replay_entitlement == :stale_generation do
        # A stale generation writes nothing, so its `:before_commit` callback
        # never runs either: the current generation owns the turn.
        %{
          request: Repo.reload!(request),
          attempt: Repo.reload!(attempt),
          finalization_disposition: :reused,
          stale_generation?: true
        }
      else
        attempt = persist_delivery_failure(attempt, attrs, reconcile?)
        finalization = effective_finalization(request, attempt, finalization)

        request
        |> finalize_current_generation(
          attempt,
          reservation,
          existing_settlement,
          replay_entitlement,
          usage,
          attrs,
          finalization
        )
        |> run_before_commit!(attrs)
      end
    end)
    |> unwrap_transaction()
    |> tap_request_finalized_events_unless_stale()
  end

  defp finalize_current_generation(
         request,
         attempt,
         reservation,
         existing_settlement,
         replay_entitlement,
         usage,
         attrs,
         finalization
       ) do
    timestamp = finalization.timestamp

    case finalization_action(existing_settlement, usage) do
      {:reuse, settlement} ->
        release =
          Repo.get_by!(
            LedgerEntry,
            source_event_id: LedgerEntries.release_source_event_id(request.id)
          )

        {request, attempt} = reconcile_outcome(request, attempt, settlement, finalization)
        close_replay_entitlement(replay_entitlement, timestamp, attrs)

        %{
          request: request,
          attempt: attempt,
          settlement: settlement,
          release: release,
          finalization_disposition: :reused
        }

      action ->
        run_before_finalize!(attrs)
        previous_request = request
        attempt = persist_final_attempt(attempt, usage, attrs, finalization)
        RequestLogFacts.record_attempt_written!(attempt)

        pricing =
          PricingResolution.lookup_for_settlement(
            request,
            attempt,
            reservation,
            usage,
            attrs,
            timestamp
          )

        {pricing, settled_cost} = PricingResolution.settlement_cost(pricing, usage)
        request = persist_final_request(request, usage, pricing, finalization, replay_entitlement)

        settlement_state =
          build_settlement_context(reservation, usage, pricing, settled_cost, finalization)

        %{settlement: settlement, release: release, status: settlement_status} =
          persist_settlement_entries(
            request,
            attempt,
            reservation,
            settlement_state,
            previous_request,
            settlement_to_replace(action)
          )

        record_settlement_fact!(settlement, settlement_status)
        close_replay_entitlement(replay_entitlement, timestamp, attrs)

        %{
          request: request,
          attempt: attempt,
          settlement: settlement,
          release: release,
          finalization_disposition: finalization_disposition(settlement_status)
        }
    end
  end

  # Reconciliation is authority for the original admitted work, not new dispatch.
  # In particular, revoking a key or closing its consumed replay does not erase it.
  defp reconciliation_authority(original_request, original_attempt, request, attempt, entitlement, attrs, reconcile?) do
    matching? = matching_admitted_attempt?(original_request, original_attempt, request, attempt)

    cond do
      not matching? -> :stale_generation
      reconcile? and newer_attempt?(attempt) -> :stale_generation
      reconcile? and matching_consumed_replay?(attempt, entitlement) -> entitlement
      true -> replay_finalization_authority(attempt, entitlement, attrs)
    end
  end

  defp matching_admitted_attempt?(original_request, original_attempt, request, attempt) do
    original_request.id == attempt.request_id and original_attempt.request_id == request.id and
      original_attempt.replay_generation == attempt.replay_generation and
      original_request.pool_id == request.pool_id and matching_admitted_key?(original_request, request)
  end

  defp matching_admitted_key?(%Request{api_key_id: key_id}, %Request{api_key_id: key_id}), do: true

  defp matching_admitted_key?(%Request{api_key_id: key_id}, %Request{api_key_id: nil, request_metadata: %{"api_key" => %{"id" => key_id}}}) when is_binary(key_id),
    do: match?({:ok, ^key_id}, Ecto.UUID.cast(key_id))

  defp matching_admitted_key?(_original_request, _request), do: false

  defp newer_attempt?(attempt),
    do: Repo.exists?(from row in Attempt, where: row.request_id == ^attempt.request_id and row.attempt_number > ^attempt.attempt_number)

  defp matching_consumed_replay?(attempt, %RequestReplayEntitlement{} = entitlement),
    do: attempt.replay_generation == entitlement.replay_generation and entitlement.status == "consumed" and entitlement.replay_attempt_id == attempt.id

  defp matching_consumed_replay?(_attempt, nil), do: false

  @delivery_failure_codes ~w(client_disconnected owner_drained owner_crashed owner_forward_timeout downstream_delivery_timeout stream_interrupted owner_unavailable downstream_stream_error stream_idle_timeout upstream_stream_error)

  defp delivery_failure(%{status: status, response_status_code: response_status_code, error_code: code})
       when status in ["failed", "cancelled"] and code in @delivery_failure_codes and is_integer(response_status_code) and response_status_code >= 100 and response_status_code <= 599,
       do: %{"status" => status, "response_status_code" => response_status_code, "error_code" => code}

  defp delivery_failure(_attrs), do: nil

  defp delivered_success?(attempt),
    do: match?(%{"outcome" => "delivered", "terminal_class" => "response.completed"}, attempt.response_metadata["downstream_delivery"])

  defp persist_delivery_failure(attempt, attrs, true) do
    case {delivered_success?(attempt), delivery_failure(Map.get(attrs, :delivery_failure))} do
      {false, %{} = witness} ->
        attempt |> Ecto.Changeset.change(response_metadata: Map.put(attempt.response_metadata || %{}, "delivery_failure", witness)) |> Repo.update!()

      _other ->
        attempt
    end
  end

  defp persist_delivery_failure(attempt, _attrs, false), do: attempt

  defp effective_finalization(request, attempt, finalization) do
    cond do
      delivered_success?(attempt) and request.status == "succeeded" ->
        recorded_finalization(request, attempt, finalization)

      request.status in ["failed", "cancelled"] ->
        recorded_finalization(request, attempt, finalization)

      is_map(attempt.response_metadata["delivery_failure"]) ->
        witness = attempt.response_metadata["delivery_failure"]
        %{finalization | request_status: witness["status"], attempt_status: witness["status"], last_error_code: witness["error_code"], response_status_code: witness["response_status_code"], error_message: nil, timestamp: request.completed_at || finalization.timestamp}

      true ->
        finalization
    end
  end

  defp recorded_finalization(request, attempt, finalization),
    do: %{finalization | request_status: request.status, attempt_status: attempt.status, last_error_code: request.last_error_code, error_message: attempt.error_message, response_status_code: request.response_status_code, retry_count: request.retry_count, timestamp: request.completed_at || finalization.timestamp}

  defp reconcile_outcome(request, attempt, settlement, finalization) do
    # Reusing a charge does not authorize an ordinary late caller to change delivery.
    # Only the bounded witness written by the reconciliation boundary does that.
    if is_map(attempt.response_metadata["delivery_failure"]) and request.status != finalization.request_status do
      previous_request = request
      request = request |> Ecto.Changeset.change(status: finalization.request_status, last_error_code: finalization.last_error_code, response_status_code: finalization.response_status_code) |> Repo.update!()
      attempt = attempt |> Ecto.Changeset.change(status: finalization.attempt_status, network_error_code: finalization.last_error_code, error_message: finalization.error_message, retryable: false) |> Repo.update!()
      RequestLogFacts.record_attempt_written!(attempt)
      Rollups.reconcile_outcome!(previous_request, request, settlement)
      {request, attempt}
    else
      {request, attempt}
    end
  end

  @doc false
  @spec record_delivery_receipt(map(), map(), map()) :: internal_request_result() | {:ok, map()}
  def record_delivery_receipt(context, receipt, attrs) do
    Repo.transaction(fn ->
      original_request = Repo.get!(Request, Map.fetch!(context, :request_id))
      original_attempt = Repo.get!(Attempt, Map.fetch!(context, :attempt_id))
      {request, attempt, _reservation, settlement, entitlement} = lock_finalization_rows(original_request, original_attempt)
      original_attempt = %{original_attempt | replay_generation: Map.fetch!(context, :replay_generation)}
      authority = reconciliation_authority(original_request, original_attempt, request, attempt, entitlement, %{}, true)

      cond do
        not receipt_session_matches?(request, context) ->
          %{request: request, attempt: attempt, finalization_disposition: :reused, stale_generation?: true}

        authority != :stale_generation ->
          attempt = persist_authoritative_receipt(attempt, receipt, context)
          reconcile_recorded_receipt(request, attempt, settlement, attrs)

        matching_admitted_attempt?(original_request, original_attempt, request, attempt) and armed_original_receipt?(request, attempt, entitlement, settlement, context) ->
          # Arming fences finalization, not the original socket's diagnostic receipt.
          # Never retain an outcome witness or invoke a finalization callback here.
          attempt = persist_authoritative_receipt(attempt, receipt, %{})
          %{request: request, attempt: attempt, finalization_disposition: :reused}

        true ->
          %{request: request, attempt: attempt, finalization_disposition: :reused, stale_generation?: true}
      end
    end)
    |> unwrap_transaction()
  end

  defp armed_original_receipt?(
         %Request{id: request_id, api_key_id: key_id, pool_id: pool_id, status: "in_progress", completed_at: nil},
         %Attempt{id: attempt_id, request_id: request_id, replay_generation: 0, status: "retryable_failed"} = attempt,
         %RequestReplayEntitlement{request_id: request_id, codex_turn_id: turn_id, api_key_id: key_id, pool_id: pool_id, eligible_attempt_id: attempt_id, status: "armed", replay_generation: 1, replay_attempt_id: nil, closed_at: nil},
         nil,
         %{codex_session_id: session_id}
       )
       when is_binary(session_id) do
    not newer_attempt?(attempt) and
      Repo.exists?(from turn in CodexPooler.Gateway.Persistence.CodexTurn, where: turn.id == ^turn_id and turn.request_id == ^request_id and turn.codex_session_id == ^session_id and turn.status == "in_progress" and is_nil(turn.completed_at))
  end

  defp armed_original_receipt?(_request, _attempt, _entitlement, _settlement, _context), do: false

  defp persist_authoritative_receipt(attempt, receipt, context) do
    # A terminal positively written first wins over a later connection close.
    receipt = if delivered_success?(attempt), do: attempt.response_metadata["downstream_delivery"], else: receipt

    attempt
    |> Ecto.Changeset.change(response_metadata: Map.put(attempt.response_metadata || %{}, "downstream_delivery", receipt))
    |> Repo.update!()
    |> persist_delivery_failure(context, true)
  end

  defp reconcile_recorded_receipt(request, attempt, nil, _attrs),
    do: %{request: request, attempt: attempt, finalization_disposition: :reused}

  defp reconcile_recorded_receipt(request, attempt, _settlement, attrs) do
    {:ok, result} = reconcile_request_with_disposition(request, attempt, attrs)
    result
  end

  defp receipt_session_matches?(request, %{codex_session_id: session_id}) when is_binary(session_id) do
    Repo.exists?(from turn in CodexPooler.Gateway.Persistence.CodexTurn, where: turn.request_id == ^request.id and turn.codex_session_id == ^session_id)
  end

  defp receipt_session_matches?(_request, _context), do: true

  defp replay_finalization_authority(attempt, nil, _attrs) do
    if attempt.replay_generation == 0, do: nil, else: :stale_generation
  end

  defp replay_finalization_authority(attempt, entitlement, attrs) do
    cond do
      consumed_replay_attempt?(attempt, entitlement) ->
        entitlement

      closing_armed_replay_attempt?(attempt, entitlement, attrs) ->
        entitlement

      true ->
        :stale_generation
    end
  end

  defp consumed_replay_attempt?(attempt, entitlement) do
    attempt.replay_generation == entitlement.replay_generation and
      entitlement.status == "consumed" and entitlement.replay_attempt_id == attempt.id and
      is_nil(entitlement.closed_at)
  end

  defp closing_armed_replay_attempt?(attempt, entitlement, attrs) do
    Map.get(attrs, :replay_entitlement_close_status) in ["expired", "revoked"] and
      attempt.replay_generation == 0 and entitlement.status == "armed" and
      entitlement.eligible_attempt_id == attempt.id and is_nil(entitlement.closed_at)
  end

  defp lock_replay_prefix(request) do
    session_id =
      Repo.one(
        from turn in CodexPooler.Gateway.Persistence.CodexTurn,
          where: turn.request_id == ^request.id,
          select: turn.codex_session_id
      )

    if is_nil(session_id), do: :ok, else: lock_replay_session_prefix(request, session_id)
  end

  defp lock_replay_session_prefix(request, session_id) do
    _session =
      Repo.one!(
        from session in CodexPooler.Gateway.Persistence.CodexSession,
          where: session.id == ^session_id,
          lock: "FOR UPDATE"
      )

    # Reader lock: finalization never writes the `api_keys` row, and interruption
    # and replay transactions reach this prefix after taking the reader lock, so
    # a writer lock here would upgrade theirs inside one transaction.
    _api_key =
      CodexPooler.Access.lock_api_key_for_read(request.api_key_id) ||
        raise(Ecto.NoResultsError, queryable: CodexPooler.Access.APIKey)

    _turn =
      Repo.one!(
        from turn in CodexPooler.Gateway.Persistence.CodexTurn,
          where: turn.request_id == ^request.id,
          lock: "FOR UPDATE"
      )

    :ok
  end

  defp replay_db_now do
    Repo.one!(
      from request in Request,
        limit: 1,
        select: type(fragment("request_replay_db_now()"), :utc_datetime_usec)
    )
  end

  @doc """
  Revokes the request's armed replay entitlement without touching the
  request, attempt or turn, for callers that finalize those rows themselves
  (a task exception or an interruption whose reservation is already released,
  a post-attempt release). The entitlement must be armed for `attempt`
  (its eligible attempt); anything else is left alone. Must run inside the
  caller's transaction, after the request locks the caller already holds;
  the entitlement row lock is taken last, as every replay transaction does.
  `terminal_at` is clamped above `armed_at`, which the replay module stamps
  from the database clock, so a lagging application clock cannot fail the
  lifecycle tuple inside a finalization (findings#221).
  """
  @spec revoke_armed_replay_entitlement!(Ecto.UUID.t(), Attempt.t() | nil, DateTime.t()) ::
          :revoked | :noop
  def revoke_armed_replay_entitlement!(request_id, attempt, %DateTime{} = timestamp)
      when is_binary(request_id) do
    unless Repo.in_transaction?() do
      raise ArgumentError, "revoke_armed_replay_entitlement!/3 must run inside a transaction"
    end

    query =
      from replay in RequestReplayEntitlement,
        where: replay.request_id == ^request_id and replay.status == "armed",
        lock: "FOR UPDATE"

    query =
      case attempt do
        %Attempt{id: id} -> from replay in query, where: replay.eligible_attempt_id == ^id
        _none -> query
      end

    query
    |> Repo.one()
    |> case do
      %RequestReplayEntitlement{armed_at: %DateTime{} = armed_at} = entitlement ->
        terminal_at =
          if DateTime.compare(timestamp, armed_at) == :gt,
            do: timestamp,
            else: DateTime.add(armed_at, 1, :microsecond)

        :ok =
          close_replay_entitlement(entitlement, terminal_at, %{
            replay_entitlement_close_status: "revoked"
          })

        :revoked

      nil ->
        :noop
    end
  end

  defp close_replay_entitlement(nil, _timestamp, _attrs), do: :ok
  defp close_replay_entitlement(%RequestReplayEntitlement{closed_at: %DateTime{}}, _timestamp, _attrs), do: :ok

  defp close_replay_entitlement(%RequestReplayEntitlement{} = entitlement, timestamp, attrs) do
    closed_at =
      case entitlement.last_liveness_at || entitlement.started_at || entitlement.consumed_at do
        %DateTime{} = state_at ->
          if DateTime.compare(timestamp, state_at) == :gt,
            do: timestamp,
            else: DateTime.add(state_at, 1, :microsecond)

        _state_at ->
          timestamp
      end

    close_attrs =
      case Map.get(attrs, :replay_entitlement_close_status) do
        status when status in ["expired", "revoked"] ->
          %{
            status: status,
            terminal_at: timestamp,
            closed_at: DateTime.add(timestamp, 1, :microsecond)
          }

        _status ->
          %{closed_at: closed_at}
      end

    entitlement
    |> RequestReplayEntitlement.changeset(close_attrs)
    |> Repo.update!()

    :ok
  end

  defp lock_lifecycle_rows(%Request{} = request, %Attempt{} = attempt) do
    :ok = lock_replay_prefix(request)

    request =
      Repo.one!(
        from locked_request in Request,
          where: locked_request.id == ^request.id,
          lock: "FOR UPDATE"
      )

    attempt =
      Repo.one!(
        from locked_attempt in Attempt,
          where: locked_attempt.id == ^attempt.id,
          lock: "FOR UPDATE"
      )

    entitlement =
      Repo.one(
        from replay in RequestReplayEntitlement,
          where: replay.request_id == ^request.id,
          lock: "FOR UPDATE"
      )

    reservation_source_event_id = LedgerEntries.reservation_source_event_id(request.id)

    reservation_query =
      from entry in LedgerEntry,
        where: entry.source_event_id == ^reservation_source_event_id

    ledger_entries =
      Repo.all(
        from entry in LedgerEntry,
          where:
            entry.request_id == ^request.id and
              (entry.source_event_id == ^reservation_source_event_id or
                 (entry.entry_kind == "settlement" and entry.amount_status == "recorded")),
          lock: "FOR UPDATE"
      )

    reservation =
      Enum.find(ledger_entries, &(&1.source_event_id == reservation_source_event_id)) ||
        raise Ecto.NoResultsError, queryable: reservation_query

    {request, attempt, reservation, entitlement}
  end

  defp lock_finalization_rows(%Request{} = request, %Attempt{} = attempt) do
    :ok = lock_replay_prefix(request)

    request =
      Repo.one!(
        from locked_request in Request,
          where: locked_request.id == ^request.id,
          lock: "FOR UPDATE"
      )

    attempt =
      Repo.one!(
        from locked_attempt in Attempt,
          where: locked_attempt.id == ^attempt.id,
          lock: "FOR UPDATE"
      )

    latest_attempt =
      Repo.one!(
        from row in Attempt,
          where: row.request_id == ^request.id,
          order_by: [desc: row.attempt_number],
          limit: 1,
          lock: "FOR UPDATE"
      )

    entitlement =
      Repo.one(
        from replay in RequestReplayEntitlement,
          where: replay.request_id == ^request.id,
          lock: "FOR UPDATE"
      )

    reservation_source_event_id = LedgerEntries.reservation_source_event_id(request.id)

    reservation_query =
      from entry in LedgerEntry,
        where: entry.source_event_id == ^reservation_source_event_id

    ledger_entries =
      Repo.all(
        from entry in LedgerEntry,
          where:
            entry.request_id == ^request.id and
              (entry.source_event_id == ^reservation_source_event_id or
                 (entry.entry_kind == "settlement" and entry.amount_status == "recorded")),
          lock: "FOR UPDATE"
      )

    reservation =
      Enum.find(ledger_entries, &(&1.source_event_id == reservation_source_event_id)) ||
        raise Ecto.NoResultsError, queryable: reservation_query

    existing_settlement =
      Enum.find(
        ledger_entries,
        &(&1.entry_kind == "settlement" and &1.amount_status == "recorded")
      )

    attempt = if latest_attempt.id == attempt.id, do: latest_attempt, else: attempt
    {request, attempt, reservation, existing_settlement, entitlement}
  end

  defp finalization_action(nil, _usage), do: :insert

  defp finalization_action(%LedgerEntry{usage_status: @usage_known} = settlement, _usage),
    do: {:reuse, settlement}

  defp finalization_action(%LedgerEntry{} = settlement, %{status: @usage_known}),
    do: {:replace, settlement}

  defp finalization_action(%LedgerEntry{} = settlement, _usage), do: {:reuse, settlement}

  defp run_before_finalize!(attrs) do
    case Map.get(attrs, :before_finalize) do
      nil ->
        :ok

      callback when is_function(callback, 0) ->
        case callback.() do
          :ok -> :ok
          {:ok, _value} -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  # `:before_commit` receives the finalized result as the settlement
  # transaction's last write, so whatever it writes commits or rolls back
  # with the request, attempt and ledger rows. The gateway completes the
  # request's codex turn here: completed in a later transaction of its own,
  # the turn stayed in progress after the request was already terminal, and a
  # resend arriving between the two commits was refused as an active
  # predecessor or collided with the turn on its semantic digest
  # (findings#288). An exception or `{:error, reason}` rolls the whole
  # settlement back and leaves the request in progress for recovery.
  #
  # Lock order: the callback runs after the transaction locked the codex
  # session, the API key (reader lock) and the turn (`lock_replay_prefix/1`),
  # then the request and the rows settled under it (attempts, replay
  # entitlement, ledger), in that canonical order. The turn completion
  # re-locks only the session and turn already held, and adds the session's
  # active owner lease last, where every session-first transaction (replay,
  # client retry, owner binding) takes it.
  defp run_before_commit!(result, attrs) do
    case Map.get(attrs, :before_commit) do
      nil ->
        result

      callback when is_function(callback, 1) ->
        case callback.(result) do
          :ok -> result
          {:ok, _value} -> result
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp before_commit?(attrs), do: is_function(Map.get(attrs, :before_commit), 1)

  defp settlement_to_replace({:replace, settlement}), do: settlement
  defp settlement_to_replace(:insert), do: nil

  defp persist_final_attempt(attempt, usage, attrs, finalization) do
    attempt_attrs =
      if Map.get(attrs, :preserve_replay_attempt, false) do
        %{}
      else
        %{
          status: finalization.attempt_status,
          completed_at: finalization.timestamp,
          upstream_status_code: Map.get(attrs, :upstream_status_code, finalization.response_status_code),
          retryable: Map.get(attrs, :retryable, false),
          network_error_code: finalization.last_error_code,
          error_message: finalization.error_message,
          latency_ms: Map.get(attrs, :latency_ms),
          usage_status: usage.status,
          served_model: usage.served_model,
          model_observation: usage.model_observation,
          response_metadata:
            attrs
            |> Map.get(:attempt_metadata, %{})
            |> Metadata.sanitize_metadata()
            |> ExpiredOwnerGenerationCleanup.preserve(attempt)
            |> keep_downstream_delivery_receipt(attempt.id)
        }
      end

    attempt_attrs =
      if attempt.status in ["failed", "cancelled"] and finalization.attempt_status == attempt.status do
        Map.merge(attempt_attrs, Map.take(attempt, [:status, :completed_at, :upstream_status_code, :retryable, :network_error_code, :error_message, :latency_ms]))
      else
        attempt_attrs
      end

    attempt =
      attempt
      |> Ecto.Changeset.change(attempt_attrs)
      |> Repo.update!()

    attempt
  end

  # A websocket socket merges its delivery receipt into the attempt row with its
  # own statement (`Gateway.Websocket.DeliveryReceipt.persist/2`), normally
  # after the gateway finalized the attempt. A socket that closes while its
  # turn is still settling can record it first; the finalization then used to
  # replace the whole metadata map and drop the receipt, and the resend
  # admission that reads it refused the released client's identical resend
  # (findings#232, measured with the released client: one forwarding-on run
  # of five). The row is locked and its recorded receipt kept, so either order
  # ends with the receipt; a receipt the finalization itself carries wins.
  @downstream_delivery_key "downstream_delivery"

  defp keep_downstream_delivery_receipt(metadata, attempt_id) when is_binary(attempt_id) do
    recorded =
      Repo.one(
        from(a in Attempt,
          where: a.id == ^attempt_id,
          lock: "FOR UPDATE",
          select: a.response_metadata
        )
      )

    case recorded do
      %{} = recorded -> Map.merge(Map.take(recorded, [@downstream_delivery_key, "downstream_interruption", "delivery_failure"]), metadata)
      _none -> metadata
    end
  end

  defp keep_downstream_delivery_receipt(metadata, _attempt_id), do: metadata

  defp persist_final_request(request, usage, pricing, finalization, replay_entitlement) do
    request_attrs =
      %{
        status: finalization.request_status,
        usage_status: usage.status,
        completed_at: finalization.timestamp,
        response_status_code: finalization.response_status_code,
        retry_count: finalization.retry_count,
        last_error_code: finalization.last_error_code
      }
      |> maybe_merge_finalized_identity_snapshot(request, pricing, replay_entitlement)

    request
    |> Ecto.Changeset.change(request_attrs)
    |> Repo.update!()
  end

  defp maybe_merge_finalized_identity_snapshot(
         attrs,
         _request,
         _pricing,
         %RequestReplayEntitlement{}
       ),
       do: attrs

  defp maybe_merge_finalized_identity_snapshot(attrs, request, pricing, nil),
    do: Map.merge(attrs, IdentitySnapshot.finalized_request_snapshot_attrs(request, pricing))

  defp build_settlement_context(reservation, usage, pricing, settled_cost, finalization) do
    usage = fill_unknown_usage_from_reservation(usage, reservation, finalization.timestamp)

    %{
      pricing: pricing,
      usage: usage,
      timestamp: finalization.timestamp,
      settlement_context: %{
        response_status_code: finalization.response_status_code,
        retry_count: finalization.retry_count,
        settled_cost: settled_cost
      }
    }
  end

  defp persist_settlement_entries(
         request,
         attempt,
         reservation,
         state,
         previous_request,
         previous_settlement
       ) do
    settlement_attrs =
      LedgerEntries.settlement_attrs(request, attempt, reservation, %{
        usage: state.usage,
        pricing: state.pricing,
        context: state.settlement_context,
        timestamp: state.timestamp
      })

    {settlement, settlement_status} =
      case previous_settlement do
        %LedgerEntry{} = existing ->
          {LedgerEntries.replace_settlement!(existing, settlement_attrs), :replaced}

        nil ->
          LedgerEntries.create_or_get_with_status!(settlement_attrs)
      end

    release =
      request
      |> LedgerEntries.release_attrs(attempt, reservation, %{
        usage: state.usage,
        pricing: state.pricing,
        timestamp: state.timestamp
      })
      |> LedgerEntries.create_or_get!()

    case settlement_status do
      :inserted -> Rollups.accumulate!(request, settlement)
      :replaced -> Rollups.replace!(previous_request, previous_settlement, request, settlement)
      :existing -> :ok
    end

    %{settlement: settlement, release: release, status: settlement_status}
  end

  defp record_settlement_fact!(settlement, :replaced),
    do: RequestLogFacts.replace_settlement_written!(settlement)

  defp record_settlement_fact!(settlement, _status),
    do: RequestLogFacts.record_settlement_written!(settlement)

  defp finalization_disposition(:inserted), do: :inserted
  defp finalization_disposition(:replaced), do: :replaced
  defp finalization_disposition(:existing), do: :reused

  defp strip_finalization_disposition({:ok, result}),
    do: {:ok, Map.delete(result, :finalization_disposition)}

  defp strip_finalization_disposition({:error, _reason} = error), do: error

  defp tap_request_log_event({:ok, %{request: request}} = result, reason) do
    Events.broadcast_request_logs(request.pool_id, reason, %{
      request_id: request.id,
      status: request.status
    })

    result
  end

  defp tap_request_log_event(result, _reason), do: result

  defp tap_request_finalized_events({:ok, %{request: request}} = result) do
    Events.broadcast_request_logs(request.pool_id, "request_finalized", %{
      request_id: request.id,
      status: request.status
    })

    Events.broadcast_usage_after_commit(request.pool_id, "usage_updated", %{
      request_id: request.id,
      status: request.status,
      usage_status: request.usage_status
    })

    result
  end

  defp tap_request_finalized_events(result), do: result

  defp attr(map, key) when is_atom(key),
    do: Map.get(map, key) || Map.get(map, Atom.to_string(key))

  # Reason: usage finalization accepts atom and string payload shapes.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp normalize_final_usage(usage, request_status) do
    status =
      attr(usage, :status) ||
        if(request_status == "succeeded", do: @usage_pending, else: @usage_unknown)

    input_tokens = get_int(usage, [:input_tokens, "input_tokens"])
    cached_input_tokens = optional_usage_counter(usage, :cached_input_tokens)
    cache_write_tokens = optional_usage_counter(usage, :cache_write_tokens)
    output_tokens = get_int(usage, [:output_tokens, "output_tokens"])
    reasoning_tokens = get_int(usage, [:reasoning_tokens, "reasoning_tokens"]) || 0

    total_tokens =
      get_int(usage, [:total_tokens, "total_tokens"]) ||
        (input_tokens || 0) + (output_tokens || 0)

    valid_usage? =
      status != @usage_known or
        valid_reported_usage?(
          input_tokens,
          cached_input_tokens,
          cache_write_tokens,
          output_tokens,
          reasoning_tokens,
          total_tokens
        )

    normalized_status =
      if status in [@usage_known, @usage_pending, @usage_unknown, @usage_not_applicable] and
           valid_usage?,
         do: status,
         else: @usage_unknown

    %{
      status: normalized_status,
      input_tokens: input_tokens || 0,
      cached_input_tokens: reported_counter_value(cached_input_tokens),
      cache_write_tokens: reported_counter_value(cache_write_tokens),
      output_tokens: output_tokens || 0,
      reasoning_tokens: reasoning_tokens,
      total_tokens: total_tokens,
      source:
        if(valid_usage?,
          do: attr(usage, :source) || default_usage_source(normalized_status),
          else: "invalid_usage_tokens"
        ),
      service_tier: attr(usage, :service_tier),
      served_model: Metadata.bounded_model_identifier(attr(usage, :served_model)),
      model_observation: ModelObservation.normalize(attr(usage, :model_observation), Metadata.bounded_model_identifier(attr(usage, :served_model))),
      recorded_at: attr(usage, :recorded_at) || now()
    }
  end

  defp optional_usage_counter(usage, key) do
    case Map.fetch(usage, key) do
      {:ok, value} ->
        normalize_reported_counter(value)

      :error ->
        case Map.fetch(usage, Atom.to_string(key)) do
          {:ok, value} -> normalize_reported_counter(value)
          :error -> :unreported
        end
    end
  end

  defp normalize_reported_counter(value) when is_integer(value) and value >= 0, do: {:ok, value}
  defp normalize_reported_counter(_value), do: :invalid

  defp reported_counter_value({:ok, value}), do: value
  defp reported_counter_value(_unreported_or_invalid), do: nil

  defp valid_reported_usage?(
         input_tokens,
         cached_input_tokens,
         cache_write_tokens,
         output_tokens,
         reasoning_tokens,
         total_tokens
       ) do
    with true <- nonnegative_integer?(input_tokens),
         true <- valid_optional_counter?(cached_input_tokens),
         true <- valid_optional_counter?(cache_write_tokens),
         true <- nonnegative_integer?(output_tokens),
         true <- reasoning_tokens <= output_tokens,
         true <- nonnegative_integer?(total_tokens),
         {:ok, reads} <- optional_counter_for_sum(cached_input_tokens),
         {:ok, writes} <- optional_counter_for_sum(cache_write_tokens) do
      reads + writes <= input_tokens
    else
      _invalid -> false
    end
  end

  defp nonnegative_integer?(value), do: is_integer(value) and value >= 0
  defp valid_optional_counter?(:unreported), do: true
  defp valid_optional_counter?({:ok, _value}), do: true
  defp valid_optional_counter?(:invalid), do: false
  defp optional_counter_for_sum(:unreported), do: {:ok, 0}
  defp optional_counter_for_sum({:ok, value}), do: {:ok, value}

  # A settlement whose usage does not apply belongs to a refusal the Pooler
  # answered before anything was sent upstream: there is no provider work to
  # estimate, so it keeps no tokens instead of the reservation's.
  defp fill_unknown_usage_from_reservation(
         %{status: status} = usage,
         _reservation,
         _timestamp
       )
       when status in [@usage_known, @usage_not_applicable],
       do: usage

  defp fill_unknown_usage_from_reservation(usage, reservation, _timestamp) do
    %{
      usage
      | input_tokens: reservation.input_tokens || 0,
        cached_input_tokens: reservation.cached_input_tokens || 0,
        output_tokens: reservation.output_tokens || 0,
        reasoning_tokens: reservation.reasoning_tokens || 0,
        total_tokens: reservation.total_tokens || 0
    }
  end

  defp normalize_model(%Model{} = model), do: model
  defp normalize_model(id) when is_binary(id), do: Repo.get(Model, id)
  defp normalize_model(_id), do: nil

  defp attempt_model(_request, %{model: %Model{} = model}), do: model

  defp attempt_model(%Request{model_id: model_id}, _attrs) when is_binary(model_id),
    do: Repo.get(Model, model_id)

  defp attempt_model(_request, _attrs), do: nil

  defp insert_attempt!(request, assignment, attrs, timestamp) do
    request = Metadata.clear_downstream_interruption!(request)
    model = attempt_model(request, attrs)
    pricing_snapshot = attempt_pricing_snapshot(request, model, attrs)
    {owner_instance_id, owner_instance_boot_id} = attempt_owner(attrs)

    execution =
      if Map.has_key?(attrs, :owner_instance_id),
        do: %{owner_process_id: nil, owner_execution_id: nil},
        else: ExecutionIdentity.local()

    attempt_number =
      Repo.aggregate(from(a in Attempt, where: a.request_id == ^request.id), :count, :id) + 1

    attempt_changes = %Attempt{
      id: Map.get(attrs, :id),
      request_id: request.id,
      attempt_number: attempt_number,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: assignment.upstream_identity_id,
      pricing_snapshot_id: pricing_snapshot && pricing_snapshot.id,
      model_id: request.model_id,
      upstream_model_id: (model && model.upstream_model_id) || request.requested_model,
      transport: request.transport,
      owner_instance_id: owner_instance_id,
      owner_instance_boot_id: owner_instance_boot_id,
      owner_process_id: execution.owner_process_id,
      owner_execution_id: execution.owner_execution_id,
      status: Map.get(attrs, :status, "in_progress"),
      started_at: timestamp,
      retryable: Map.get(attrs, :retryable, false),
      usage_status: Map.get(attrs, :usage_status, @usage_pending),
      response_metadata: Metadata.sanitize_metadata(Map.get(attrs, :response_metadata, %{})),
      replay_generation: Map.get(attrs, :replay_generation, 0)
    }

    %{identity: identity} = ReferenceLocks.lock_and_validate!(assignment.upstream_identity_id, assignment.id)
    ensure_upstream_not_deleting!(identity)

    ensure_content_filter_dispatch!(request, assignment, identity, model, attrs)

    case Repo.insert(attempt_changes,
           on_conflict: {:replace, [:id]},
           conflict_target: :id,
           returning: true
         ) do
      {:ok, attempt} ->
        if callback = Map.get(attrs, :admitted_attempt_bind), do: callback.(attempt)
        IdentitySnapshot.persist_request_identity_snapshot(request, assignment, attrs)
        RequestLogFacts.record_attempt_written!(attempt)
        attempt

      {:error, changeset} ->
        Repo.rollback(changeset)
    end
  end

  defp ensure_upstream_not_deleting!(%{metadata: %{"permanent_deletion_requested_at" => _}}),
    do: Repo.rollback(Metadata.accounting_error(:upstream_account_deleting, "upstream account is being deleted"))

  defp ensure_upstream_not_deleting!(_identity), do: :ok

  defp ensure_content_filter_dispatch!(request, assignment, identity, model, attrs) do
    scope = %{
      assignment_id: assignment.id,
      identity_id: identity.id,
      credential_epoch: CredentialFencing.credential_epoch(identity),
      serving_mode: get_in(attrs, [:response_metadata, "routing", "model_serving_mode"]),
      effective_model: request.request_metadata["effective_model"] || (model && model.exposed_model_id),
      upstream_model: model && model.upstream_model_id
    }

    unless NativeContentFilterRetry.dispatch_allowed?(request, scope), do: Repo.rollback(Metadata.accounting_error(:invalid_content_filter_retry_binding, "content-filter retry binding changed"))
  end

  # The dispatching instance owns this attempt until it settles. Recording it
  # here, before any upstream byte arrives, is what lets another replica recover
  # the row when this instance never comes back. The owner is the node name and
  # the VM incarnation together, because a container that restarts in place
  # comes back under the same node name; the pair is taken or overridden
  # atomically so an attempt never mixes one instance's name with another's
  # incarnation.
  defp attempt_owner(attrs) do
    case Map.fetch(attrs, :owner_instance_id) do
      {:ok, owner_instance_id} ->
        {owner_instance_id, Map.get(attrs, :owner_instance_boot_id)}

      :error ->
        owner = InstancePresence.local_identity()
        {owner.node_name, owner.boot_id}
    end
  end

  defp attempt_pricing_snapshot(_request, _model, %{pricing_snapshot: pricing_snapshot}),
    do: pricing_snapshot

  defp attempt_pricing_snapshot(%Request{} = request, model, _attrs),
    do: PricingResolution.latest_snapshot_for_request(request, model)

  defp request_status_to_attempt_status("succeeded"), do: "succeeded"
  defp request_status_to_attempt_status("cancelled"), do: "cancelled"
  defp request_status_to_attempt_status(_status), do: "failed"
  defp default_usage_source(@usage_known), do: "upstream_usage"
  defp default_usage_source(@usage_pending), do: "usage_pending"
  defp default_usage_source(_status), do: "usage_unknown"
  defp blank?(value), do: is_nil(value) or String.trim(to_string(value)) == ""
  defp blank_to_nil(value), do: if(blank?(value), do: nil, else: value)

  defp now(opts \\ %{}),
    do:
      (attr(opts, :now) || DateTime.utc_now())
      |> DateTime.truncate(:microsecond)

  defp get_int(map, keys),
    do: keys |> Enum.find_value(fn key -> Map.get(map, key) end) |> int_value()

  defp int_value(nil), do: nil
  defp int_value(%Decimal{} = value), do: decimal_to_integer(value)
  defp int_value(value) when is_integer(value), do: value

  defp int_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {i, _} -> i
      :error -> nil
    end
  end

  defp int_value(_value), do: nil

  defp decimal_to_integer(%Decimal{} = value),
    do: value |> Decimal.round(0) |> Decimal.to_integer()

  defp unwrap_transaction({:ok, value}), do: {:ok, value}
  defp unwrap_transaction({:error, value}), do: {:error, value}
end
