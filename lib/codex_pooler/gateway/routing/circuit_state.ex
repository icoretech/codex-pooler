defmodule CodexPooler.Gateway.Routing.CircuitState do
  @moduledoc false

  import Ecto.Query

  require Logger

  alias CodexPooler.Access.APIKey
  alias CodexPooler.Accounting.RequestLifecycle.ReferenceLocks
  alias CodexPooler.Catalog.Model
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Persistence.RoutingCircuitState
  alias CodexPooler.Gateway.Persistence.StatusVocabulary.Circuit, as: CircuitStatus
  alias CodexPooler.Gateway.Routing.{CircuitHealth, CircuitTelemetry}
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment

  @closed_status CircuitStatus.closed_status()
  @open_status CircuitStatus.open_status()
  @half_open_status CircuitStatus.half_open_status()
  @attempt_probe_key "routing_circuit_probe"

  @type auth :: CodexPooler.Access.auth_context()
  @type probe_receipt :: %{required(:state_id) => Ecto.UUID.t(), required(:generation) => Ecto.UUID.t(), required(:admission_id) => Ecto.UUID.t()}
  @type admission :: :probe | :normal | :none | {:probe, probe_receipt()}
  @type admission_result :: %{
          required(:admission) => admission(),
          required(:state) => RoutingCircuitState.t() | nil
        }
  @type failure_context :: %{
          required(:admission) => admission(),
          required(:now) => DateTime.t(),
          required(:settings) => OperationalSettings.t()
        }
  @type eligibility_snapshot :: %{
          required(:eligible?) => boolean(),
          required(:requires_lock?) => boolean(),
          required(:status) => String.t() | nil,
          required(:state) => RoutingCircuitState.t() | nil
        }

  defguardp valid_admission(admission)
            when admission in [:probe, :normal, :none] or
                   (is_tuple(admission) and tuple_size(admission) == 2 and elem(admission, 0) == :probe and is_map(elem(admission, 1)))

  @spec completion_admission(RoutingCircuitState.t() | nil) :: admission()
  def completion_admission(%RoutingCircuitState{probe_receipt: %{} = receipt}), do: {:probe, receipt}
  def completion_admission(_state), do: :probe

  @spec eligible?(auth(), Model.t(), PoolUpstreamAssignment.t(), String.t()) :: boolean()
  def eligible?(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class
      ) do
    now = now()
    settings = OperationalSettings.current()

    not CircuitHealth.blocked?(latest(auth, model, assignment, route_class), settings, now)
  end

  @spec eligibility_snapshots(auth(), Model.t(), [term()], String.t()) :: %{
          optional(Ecto.UUID.t()) => eligibility_snapshot()
        }
  def eligibility_snapshots(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        candidates,
        route_class
      )
      when is_list(candidates) and is_binary(route_class) and route_class != "" do
    assignment_ids =
      candidates
      |> Enum.map(fn {assignment, _identity} -> assignment.id end)
      |> Enum.filter(&is_binary/1)
      |> Enum.uniq()

    states = latest_by_assignment(auth, model, assignment_ids, route_class)
    settings = OperationalSettings.current()
    now = now()

    Map.new(assignment_ids, fn assignment_id ->
      state = Map.get(states, assignment_id)
      {assignment_id, snapshot_for_state(state, settings, now)}
    end)
  end

  def eligibility_snapshots(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        candidates,
        _route_class
      )
      when is_list(candidates) do
    candidates
    |> Enum.map(fn {assignment, _identity} -> assignment.id end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
    |> Map.new(&{&1, default_snapshot()})
  end

  @spec begin_attempt(auth(), Model.t(), PoolUpstreamAssignment.t(), String.t()) ::
          {:ok, admission_result()} | {:error, term()}
  def begin_attempt(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class
      )
      when is_binary(route_class) and route_class != "" do
    begin_attempt(auth, model, assignment, route_class, nil)
  end

  def begin_attempt(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        _route_class
      ),
      do: {:error, :invalid_route_class}

  @spec begin_attempt(
          auth(),
          Model.t(),
          PoolUpstreamAssignment.t(),
          String.t(),
          eligibility_snapshot() | boolean() | nil
        ) ::
          {:ok, admission_result()} | {:error, term()}
  def begin_attempt(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class,
        snapshot
      )
      when is_binary(route_class) and route_class != "" do
    snapshot = normalize_snapshot(snapshot)

    case snapshot do
      %{eligible?: false, status: @half_open_status} ->
        {:error, :routing_circuit_probe_in_flight}

      %{eligible?: false} ->
        {:error, :routing_circuit_open}

      _snapshot ->
        begin_attempt_with_snapshot(auth, model, assignment, route_class, snapshot)
    end
  end

  def begin_attempt(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        _route_class,
        _snapshot
      ),
      do: {:error, :invalid_route_class}

  @spec record_success(auth(), Model.t(), PoolUpstreamAssignment.t(), String.t()) ::
          {:ok, :ok | RoutingCircuitState.t()} | {:error, term()}
  def record_success(auth, model, assignment, route_class),
    do: record_success(auth, model, assignment, route_class, :none)

  @spec record_success(
          auth(),
          Model.t(),
          PoolUpstreamAssignment.t(),
          String.t(),
          admission()
        ) :: {:ok, :ok | RoutingCircuitState.t()} | {:error, term()}
  def record_success(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class,
        admission
      )
      when is_binary(route_class) and route_class != "" and
             valid_admission(admission) do
    now = now()
    settings = OperationalSettings.current()

    Repo.transaction(fn ->
      auth
      |> latest_for_update(model, assignment, route_class)
      |> complete_success(admission, settings, now)
    end)
    |> unwrap_transaction()
    |> emit_committed_transition()
  end

  def record_success(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        route_class,
        _admission
      )
      when not is_binary(route_class) or route_class == "",
      do: {:error, :invalid_route_class}

  def record_success(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        _route_class,
        _admission
      ),
      do: {:error, :invalid_circuit_admission}

  @spec record_failure(auth(), Model.t(), PoolUpstreamAssignment.t(), String.t(), term()) ::
          {:ok, RoutingCircuitState.t() | :skipped} | {:error, term()}
  def record_failure(auth, model, assignment, route_class, reason_code),
    do: record_failure(auth, model, assignment, route_class, reason_code, :none)

  @spec record_failure(
          auth(),
          Model.t(),
          PoolUpstreamAssignment.t(),
          String.t(),
          term(),
          admission()
        ) :: {:ok, RoutingCircuitState.t() | :skipped} | {:error, term()}
  def record_failure(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class,
        reason_code,
        admission
      )
      when is_binary(route_class) and route_class != "" and
             valid_admission(admission) do
    reason_code = sanitize_reason_code(reason_code)

    failure_context = %{
      admission: admission,
      now: now(),
      settings: OperationalSettings.current()
    }

    run_failure_transaction(
      auth,
      model,
      assignment,
      route_class,
      reason_code,
      failure_context,
      _retry_left = 1
    )
  end

  def record_failure(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        route_class,
        _reason_code,
        _admission
      )
      when not is_binary(route_class) or route_class == "",
      do: {:error, :invalid_route_class}

  def record_failure(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        _route_class,
        _reason_code,
        _admission
      ),
      do: {:error, :invalid_circuit_admission}

  # Same degrade/retry policy as the BridgeRing side-effect writers: a
  # reference-lock rollback (missing or reassigned pair) and a residual
  # deadlock after the assignment holder is drained must skip the circuit
  # write instead of failing the turn's finalization path; other errors keep
  # their existing plumbing.
  defp run_failure_transaction(
         auth,
         model,
         assignment,
         route_class,
         reason_code,
         failure_context,
         retry_left
       ) do
    Repo.transaction(fn -> locked_failure(auth, model, assignment, route_class, reason_code, failure_context) end)
    |> unwrap_transaction()
    |> degrade_reference_skip(assignment)
    |> emit_committed_transition()
  rescue
    error in Postgrex.Error ->
      cond do
        deadlock?(error) and retry_left > 0 ->
          case ReferenceLocks.await_assignment_lock_release(assignment.id) do
            :ok ->
              run_failure_transaction(
                auth,
                model,
                assignment,
                route_class,
                reason_code,
                failure_context,
                retry_left - 1
              )

            {:error, reason} ->
              degrade_reference_skip({:error, reason}, assignment)
          end

        deadlock?(error) ->
          log_skipped_circuit_write(assignment, "routing_side_effect_deadlock")
          {:ok, :skipped}

        true ->
          reraise error, __STACKTRACE__
      end
  end

  defp locked_failure(auth, model, assignment, route_class, reason_code, failure_context) do
    state = latest_for_update(auth, model, assignment, route_class)

    if owns_admission?(state, failure_context.admission) do
      attrs =
        failure_attrs(
          auth,
          model,
          assignment,
          route_class,
          reason_code,
          state,
          %{failure_context | admission: admission_kind(failure_context.admission)}
        )
        |> consume_receipt(state, failure_context.admission)

      case state do
        %RoutingCircuitState{} = state ->
          updated =
            state
            |> RoutingCircuitState.changeset(attrs)
            |> persist_or_rollback(:update)

          {updated, transition(state, updated, reason_code: reason_code)}

        nil ->
          # The first-failure insert references the assignment and identity
          # rows through FK checks whose implicit lock order inverts the
          # canonical identity-first order used by credential fencing; take
          # the canonical reference locks before inserting.
          ReferenceLocks.lock_and_validate!(assignment.upstream_identity_id, assignment.id)

          updated =
            %RoutingCircuitState{}
            |> RoutingCircuitState.changeset(Map.put(attrs, :created_at, failure_context.now))
            |> persist_or_rollback(:insert)

          {updated, transition(nil, updated, reason_code: reason_code)}
      end
    else
      {state, nil}
    end
  end

  defp degrade_reference_skip({:error, %{code: code}}, assignment)
       when code in [
              :upstream_identity_not_found,
              :pool_upstream_assignment_not_found,
              :upstream_reference_mismatch
            ] do
    log_skipped_circuit_write(assignment, Atom.to_string(code))
    {:ok, :skipped}
  end

  defp degrade_reference_skip(result, _assignment), do: result

  defp deadlock?(%Postgrex.Error{postgres: %{code: :deadlock_detected}}), do: true
  defp deadlock?(%Postgrex.Error{}), do: false

  defp log_skipped_circuit_write(assignment, code) do
    Logger.warning(
      "routing side effect skipped side_effect=circuit_failure code=#{code} " <>
        "pool_upstream_assignment_id=#{assignment.id} " <>
        "upstream_identity_id=#{assignment.upstream_identity_id}"
    )
  end

  @spec record_neutral_completion(auth(), Model.t(), PoolUpstreamAssignment.t(), String.t()) ::
          {:ok, :ok | RoutingCircuitState.t()} | {:error, term()}
  def record_neutral_completion(auth, model, assignment, route_class),
    do: record_neutral_completion(auth, model, assignment, route_class, :none)

  @spec record_neutral_completion(
          auth(),
          Model.t(),
          PoolUpstreamAssignment.t(),
          String.t(),
          admission()
        ) :: {:ok, :ok | RoutingCircuitState.t()} | {:error, term()}
  def record_neutral_completion(
        %{pool: %Pool{}, api_key: %APIKey{}} = auth,
        %Model{} = model,
        %PoolUpstreamAssignment{} = assignment,
        route_class,
        admission
      )
      when is_binary(route_class) and route_class != "" and
             valid_admission(admission) do
    now = now()

    Repo.transaction(fn ->
      auth
      |> latest_for_update(model, assignment, route_class)
      |> complete_neutral(admission, now)
    end)
    |> unwrap_transaction()
    |> emit_committed_transition()
  end

  def record_neutral_completion(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        route_class,
        _admission
      )
      when not is_binary(route_class) or route_class == "",
      do: {:error, :invalid_route_class}

  def record_neutral_completion(
        %{pool: %Pool{}, api_key: %APIKey{}},
        %Model{},
        %PoolUpstreamAssignment{},
        _route_class,
        _admission
      ),
      do: {:error, :invalid_circuit_admission}

  @doc """
  Adds the probe slot `state` claimed to the metadata of the attempt that uses
  it. An interruption settles the request from its rows after the process that
  held the admission is gone, so the open attempt is the only place left to
  read the receipt from.
  """
  @spec put_attempt_probe(map(), RoutingCircuitState.t()) :: map()
  def put_attempt_probe(metadata, %RoutingCircuitState{probe_receipt: %{state_id: state_id, generation: generation, admission_id: admission_id}}),
    do: Map.put(metadata, @attempt_probe_key, %{"state_id" => state_id, "generation" => generation, "admission_id" => admission_id})

  def put_attempt_probe(metadata, %RoutingCircuitState{}), do: metadata

  @doc "Drops the receipt from metadata that outlives the attempt's admission."
  @spec drop_attempt_probe(map()) :: map()
  def drop_attempt_probe(metadata), do: Map.delete(metadata, @attempt_probe_key)

  @doc """
  Completes the probe recorded by `put_attempt_probe/2` neutrally. A receipt
  that was already consumed, or belongs to an earlier probe generation, no
  longer owns a slot and writes nothing. A neutral completion never changes the
  circuit's status, so there is no transition to emit; jobs settle expired
  owners through here, and their metrics are not scraped.
  """
  @spec release_attempt_probe(map() | nil) :: {:ok, :none | :ok | RoutingCircuitState.t()} | {:error, term()}
  def release_attempt_probe(%{@attempt_probe_key => %{"state_id" => state_id, "generation" => generation, "admission_id" => admission_id}}) do
    now = now()

    Repo.transaction(fn ->
      {released, nil} =
        from(state in RoutingCircuitState, where: state.id == ^state_id, lock: "FOR UPDATE")
        |> Repo.one()
        |> complete_neutral({:probe, %{state_id: state_id, generation: generation, admission_id: admission_id}}, now)

      released
    end)
  end

  def release_attempt_probe(_metadata), do: {:ok, :none}

  defp complete_success(nil, _admission, _settings, _now), do: {:ok, nil}

  defp complete_success(state, admission, settings, now) do
    if owns_admission?(state, admission) do
      attrs = success_attrs(state, admission_kind(admission), settings, now) |> consume_receipt(state, admission)
      updated = state |> RoutingCircuitState.changeset(attrs) |> persist_or_rollback(:update)
      {updated, transition(state, updated, reason_code: nil)}
    else
      {state, nil}
    end
  end

  defp complete_neutral(nil, _admission, _now), do: {:ok, nil}

  defp complete_neutral(state, admission, now) do
    if owns_admission?(state, admission) and admission_kind(admission) == :probe and
         (state.status == @half_open_status or is_tuple(admission)) do
      attrs =
        %{metadata: CircuitHealth.probe_metadata(state, max(CircuitHealth.probe_in_flight_count(state) - 1, 0)), updated_at: now}
        |> consume_receipt(state, admission)

      updated = state |> RoutingCircuitState.changeset(attrs) |> persist_or_rollback(:update)
      {updated, transition(state, updated, reason_code: nil)}
    else
      {state, nil}
    end
  end

  defp begin_attempt_with_snapshot(
         _auth,
         _model,
         _assignment,
         _route_class,
         %{requires_lock?: false} = snapshot
       ),
       do: {:ok, %{admission: snapshot_admission(snapshot), state: snapshot.state}}

  defp begin_attempt_with_snapshot(auth, model, assignment, route_class, _snapshot) do
    now = now()
    settings = OperationalSettings.current()

    Repo.transaction(fn ->
      state = latest_for_update(auth, model, assignment, route_class)
      {updated, admission} = begin_state(state, settings, now)
      {%{admission: admission, state: updated}, transition(state, updated, reason_code: nil)}
    end)
    |> unwrap_transaction()
    |> emit_committed_transition()
  end

  defp begin_state(
         %RoutingCircuitState{status: @open_status, next_probe_at: %DateTime{} = next_probe_at} =
           state,
         _settings,
         now
       ) do
    if DateTime.compare(next_probe_at, now) == :gt do
      Repo.rollback(:routing_circuit_open)
    else
      generation = Ecto.UUID.generate()
      token = Ecto.UUID.generate()

      state
      |> RoutingCircuitState.changeset(%{
        status: @half_open_status,
        half_opened_at: now,
        success_count: 0,
        metadata: CircuitHealth.probe_metadata(state, 1),
        probe_generation: generation,
        probe_admission_ids: [token],
        updated_at: now
      })
      |> persist_or_rollback(:update)
      |> then(&{with_probe_receipt(&1, token), :probe})
    end
  end

  defp begin_state(%RoutingCircuitState{status: @open_status}, _settings, _now),
    do: Repo.rollback(:routing_circuit_open)

  defp begin_state(%RoutingCircuitState{status: @half_open_status} = state, settings, now) do
    stale? = CircuitHealth.probe_stale?(state, settings, now)
    in_flight = if stale?, do: 0, else: CircuitHealth.probe_in_flight_count(state)

    if in_flight >= settings.circuit_half_open_probe_limit do
      Repo.rollback(:routing_circuit_probe_in_flight)
    else
      token = Ecto.UUID.generate()
      generation = if stale? or is_nil(state.probe_generation), do: Ecto.UUID.generate(), else: state.probe_generation
      tokens = if stale?, do: [], else: state.probe_admission_ids

      attrs = %{
        metadata: CircuitHealth.probe_metadata(state, in_flight + 1),
        probe_generation: generation,
        probe_admission_ids: [token | tokens],
        updated_at: now
      }

      attrs =
        if stale? do
          Map.put(attrs, :half_opened_at, now)
        else
          attrs
        end

      state
      |> RoutingCircuitState.changeset(attrs)
      |> persist_or_rollback(:update)
      |> then(&{with_probe_receipt(&1, token), :probe})
    end
  end

  defp begin_state(%RoutingCircuitState{} = state, _settings, _now), do: {state, :normal}
  defp begin_state(nil, _settings, _now), do: {nil, :none}

  defp with_probe_receipt(state, token),
    do: %{state | probe_receipt: %{state_id: state.id, generation: state.probe_generation, admission_id: token}}

  defp owns_admission?(%RoutingCircuitState{} = state, {:probe, %{state_id: id, generation: generation, admission_id: token}}),
    do: state.id == id and is_binary(generation) and state.probe_generation == generation and token in state.probe_admission_ids

  defp owns_admission?(_state, {:probe, _receipt}), do: false
  defp owns_admission?(%RoutingCircuitState{probe_generation: generation}, :probe), do: is_nil(generation)
  defp owns_admission?(_state, _admission), do: true

  defp admission_kind({:probe, _receipt}), do: :probe
  defp admission_kind(admission), do: admission

  defp consume_receipt(attrs, %RoutingCircuitState{} = state, {:probe, %{admission_id: token}}),
    do: Map.put(attrs, :probe_admission_ids, List.delete(state.probe_admission_ids, token))

  defp consume_receipt(attrs, _state, _admission), do: attrs

  defp success_attrs(
         %RoutingCircuitState{status: @half_open_status} = state,
         admission,
         settings,
         now
       ) do
    success_count = state.success_count + 1
    probe_count = probe_count_after_completion(state, admission)
    closed? = success_count >= settings.circuit_success_threshold

    metadata =
      state
      |> CircuitHealth.probe_metadata(probe_count)
      |> then(fn metadata ->
        if closed? do
          CircuitHealth.clear_saved_reset_recovery(metadata)
        else
          CircuitHealth.preserve_saved_reset_recovery(state, metadata)
        end
      end)

    attrs = %{
      success_count: success_count,
      last_success_at: now,
      metadata: metadata,
      updated_at: now
    }

    if closed? do
      Map.merge(attrs, %{
        status: @closed_status,
        reason_code: nil,
        failure_count: 0,
        closed_at: now,
        next_probe_at: nil
      })
    else
      attrs
    end
  end

  defp success_attrs(%RoutingCircuitState{} = state, admission, _settings, now) do
    metadata =
      state
      |> CircuitHealth.probe_metadata(probe_count_after_completion(state, admission))
      |> CircuitHealth.clear_saved_reset_recovery()

    %{
      status: @closed_status,
      reason_code: nil,
      failure_count: 0,
      success_count: state.success_count + 1,
      closed_at: now,
      next_probe_at: nil,
      last_success_at: now,
      metadata: metadata,
      updated_at: now
    }
  end

  defp failure_attrs(auth, model, assignment, route_class, reason_code, state, failure_context) do
    %{admission: admission, now: now, settings: settings} = failure_context
    failure_count = failure_count(state)
    status = status_after_failure(state, admission, failure_count, settings)
    open? = status == @open_status
    half_open? = status == @half_open_status

    metadata =
      state
      |> CircuitHealth.probe_metadata(probe_count_after_completion(state, admission))
      |> saved_reset_recovery_after_failure(state, admission, status)

    %{
      pool_id: auth.pool.id,
      api_key_id: nil,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: assignment.upstream_identity_id,
      model_identifier: model.exposed_model_id,
      route_class: route_class,
      status: status,
      reason_code: reason_code,
      failure_count: failure_count,
      success_count: 0,
      opened_at:
        cond do
          open? -> now
          half_open? -> state_value(state, :opened_at)
          true -> nil
        end,
      half_opened_at: if(half_open?, do: state_value(state, :half_opened_at)),
      closed_at: if(status == @closed_status, do: now),
      next_probe_at:
        cond do
          open? -> DateTime.add(now, settings.circuit_open_seconds, :second)
          half_open? -> state_value(state, :next_probe_at)
          true -> nil
        end,
      last_failure_at: now,
      metadata: metadata,
      updated_at: now
    }
  end

  defp saved_reset_recovery_after_failure(metadata, nil, _admission, _status),
    do: CircuitHealth.put_saved_reset_recovery(nil, false, metadata)

  defp saved_reset_recovery_after_failure(
         metadata,
         %RoutingCircuitState{status: @closed_status} = state,
         _admission,
         @open_status
       ),
       do: CircuitHealth.put_saved_reset_recovery(state, false, metadata)

  defp saved_reset_recovery_after_failure(
         metadata,
         %RoutingCircuitState{status: @half_open_status} = state,
         :probe,
         _status
       ),
       do: CircuitHealth.put_saved_reset_recovery(state, true, metadata)

  defp saved_reset_recovery_after_failure(metadata, %RoutingCircuitState{} = state, _, _),
    do: CircuitHealth.preserve_saved_reset_recovery(state, metadata)

  defp failure_count(nil), do: 1
  defp failure_count(state), do: state.failure_count + 1

  defp probe_count_after_completion(nil, _admission), do: 0

  defp probe_count_after_completion(state, :probe),
    do: max(CircuitHealth.probe_in_flight_count(state) - 1, 0)

  defp probe_count_after_completion(state, admission) when admission in [:normal, :none],
    do: CircuitHealth.probe_in_flight_count(state)

  defp status_after_failure(
         %RoutingCircuitState{status: @half_open_status} = state,
         admission,
         _failure_count,
         _settings
       )
       when admission in [:normal, :none] do
    if CircuitHealth.probe_in_flight_count(state) > 0, do: @half_open_status, else: @open_status
  end

  defp status_after_failure(state, _admission, failure_count, settings) do
    if open_after_failure?(state, failure_count, settings), do: @open_status, else: @closed_status
  end

  defp state_value(%RoutingCircuitState{} = state, field), do: Map.get(state, field)
  defp state_value(nil, _field), do: nil

  defp open_after_failure?(state, failure_count, settings) do
    failure_count >= settings.circuit_failure_threshold or
      match?(%RoutingCircuitState{status: status} when status in [@open_status, @half_open_status], state)
  end

  defp latest(auth, model, assignment, route_class) do
    Repo.one(query(auth, model, assignment, route_class))
  end

  defp latest_by_assignment(_auth, _model, [], _route_class), do: %{}

  defp latest_by_assignment(auth, model, assignment_ids, route_class) do
    Repo.all(
      from state in RoutingCircuitState,
        where:
          state.pool_id == ^auth.pool.id and
            is_nil(state.api_key_id) and
            state.pool_upstream_assignment_id in ^assignment_ids and
            state.model_identifier == ^model.exposed_model_id and
            state.route_class == ^route_class,
        distinct: state.pool_upstream_assignment_id,
        order_by: [
          asc: state.pool_upstream_assignment_id,
          desc: state.updated_at,
          desc: state.created_at
        ]
    )
    |> Map.new(&{&1.pool_upstream_assignment_id, &1})
  end

  defp latest_for_update(auth, model, assignment, route_class) do
    auth
    |> query(model, assignment, route_class)
    |> lock("FOR UPDATE")
    |> Repo.one()
  end

  defp query(auth, model, assignment, route_class) do
    from state in RoutingCircuitState,
      where:
        state.pool_id == ^auth.pool.id and
          is_nil(state.api_key_id) and
          state.pool_upstream_assignment_id == ^assignment.id and
          state.model_identifier == ^model.exposed_model_id and
          state.route_class == ^route_class,
      order_by: [desc: state.updated_at, desc: state.created_at],
      limit: 1
  end

  defp snapshot_for_state(%RoutingCircuitState{} = state, settings, now) do
    %{
      eligible?: eligible_state?(state, settings, now),
      requires_lock?: active_state?(state),
      status: state.status,
      state: state
    }
  end

  defp snapshot_for_state(_state, _settings, _now), do: default_snapshot()

  defp default_snapshot do
    %{eligible?: true, requires_lock?: false, status: nil, state: nil}
  end

  defp normalize_snapshot(%{eligible?: eligible?} = snapshot) when is_boolean(eligible?) do
    Map.merge(default_snapshot(), snapshot)
  end

  defp normalize_snapshot(value) when is_boolean(value) do
    %{default_snapshot() | eligible?: value, requires_lock?: not value}
  end

  defp normalize_snapshot(_snapshot), do: nil

  defp snapshot_admission(%{status: nil, state: nil}), do: :none
  defp snapshot_admission(_snapshot), do: :normal

  defp active_state?(%RoutingCircuitState{status: status}),
    do: status in [@open_status, @half_open_status]

  defp eligible_state?(state, settings, now),
    do: not CircuitHealth.blocked?(state, settings, now)

  defp sanitize_reason_code(code) when is_binary(code), do: String.slice(code, 0, 80)
  defp sanitize_reason_code(code), do: code |> to_string() |> String.slice(0, 80)

  defp transition(previous, %RoutingCircuitState{} = current, opts) do
    from_status = previous_status(previous)

    if current.status == from_status do
      nil
    else
      {from_status, current.status, current, opts}
    end
  end

  defp transition(_previous, _current, _opts), do: nil

  defp previous_status(%RoutingCircuitState{status: status}), do: status
  defp previous_status(_state), do: @closed_status

  defp emit_committed_transition({:ok, {value, nil}}), do: {:ok, value}

  defp emit_committed_transition({:ok, {value, {from_status, to_status, %RoutingCircuitState{} = state, opts}}}) do
    CircuitTelemetry.emit_transition(from_status, to_status, state, opts)
    {:ok, value}
  end

  defp emit_committed_transition(result), do: result

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)

  defp unwrap_transaction({:ok, value}), do: {:ok, value}
  defp unwrap_transaction({:error, reason}), do: {:error, reason}

  defp persist_or_rollback(changeset, :insert) do
    case Repo.insert(changeset) do
      {:ok, state} -> state
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp persist_or_rollback(changeset, :update) do
    case Repo.update(changeset) do
      {:ok, state} -> state
      {:error, reason} -> Repo.rollback(reason)
    end
  end
end
