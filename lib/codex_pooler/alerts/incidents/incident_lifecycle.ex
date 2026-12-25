defmodule CodexPooler.Alerts.Incidents.IncidentLifecycle do
  @moduledoc false

  import Ecto.Query

  alias CodexPooler.Alerts.Incidents.IncidentMatchInput
  alias CodexPooler.Alerts.Incidents.NotificationEvents

  alias CodexPooler.Alerts.Schemas.{
    AlertIncident,
    AlertIncidentTarget,
    AlertRule
  }

  alias CodexPooler.Alerts.Incidents.OnceOnlyIncidentLifecycle
  alias CodexPooler.Alerts.StatusVocabulary.Incident, as: IncidentStatus
  alias CodexPooler.Repo

  @unresolved_states [IncidentStatus.open_state(), IncidentStatus.acknowledged_state()]

  @type match_attrs :: IncidentMatchInput.match_attrs()
  @type clear_attrs :: IncidentMatchInput.clear_attrs()
  @type lifecycle_error :: IncidentMatchInput.lifecycle_error()
  @type record_result ::
          {:ok, AlertIncident.t()} | {:error, Ecto.Changeset.t() | lifecycle_error()}
  @type record_once_payload :: OnceOnlyIncidentLifecycle.record_once_payload()
  @type record_once_result :: OnceOnlyIncidentLifecycle.record_once_result()
  @type clear_result ::
          {:ok, AlertIncident.t() | nil} | {:error, Ecto.Changeset.t() | lifecycle_error()}

  @spec record_incident_match(match_attrs() | map()) :: record_result()
  def record_incident_match(attrs) when is_map(attrs) do
    with {:ok, match} <- IncidentMatchInput.normalize_match(attrs) do
      match
      |> record_incident_match_transaction()
      |> unwrap_transaction()
      |> maybe_broadcast_incident_invalidation()
    end
  end

  def record_incident_match(_attrs),
    do:
      {:error,
       IncidentMatchInput.lifecycle_error(
         :invalid_request,
         "incident match attributes must be a map"
       )}

  @spec record_incident_once(match_attrs() | map()) :: record_once_result()
  defdelegate record_incident_once(attrs), to: OnceOnlyIncidentLifecycle

  @spec clear_incident_condition(clear_attrs() | map() | String.t()) :: clear_result()
  def clear_incident_condition(dedupe_key) when is_binary(dedupe_key) do
    clear_incident_condition(%{dedupe_key: dedupe_key})
  end

  def clear_incident_condition(attrs) when is_map(attrs) do
    with {:ok, clear} <- IncidentMatchInput.normalize_clear(attrs) do
      clear
      |> clear_incident_condition_transaction()
      |> unwrap_transaction()
      |> maybe_broadcast_incident_invalidation()
    end
  end

  def clear_incident_condition(_attrs),
    do:
      {:error,
       IncidentMatchInput.lifecycle_error(
         :invalid_request,
         "incident clear attributes must be a map"
       )}

  @orphan_batch_limit 100
  @orphan_resolved_reason "no_rule_target"
  @disabled_rule_batch_limit 20

  @doc """
  Resolves unresolved incidents that no rule can clear any more.

  Every match writes its incident together with at least one target, and only
  a resolution resolves targets, so an unresolved incident without an
  unresolved target has lost all of them to a cascade: its rules, or the Pools
  of its targets, were deleted. No evaluation produces its dedupe key's clear
  again, so such an incident would stay open forever (findings#260 row 260-31).
  Each one is re-checked under its row lock, because a concurrent match inserts
  targets while holding that lock.

  A disabled rule is not evaluated either. Disabling one retires its targets, but
  a rule disabled by a release that did not do so still holds them, so each pass
  first retires the targets of a bounded number of disabled rules the same way.
  Only the incidents without any target are returned.
  """
  @spec resolve_orphaned_incidents(DateTime.t()) :: {:ok, [AlertIncident.t()]} | {:error, Ecto.Changeset.t()}
  def resolve_orphaned_incidents(%DateTime{} = timestamp) do
    retired = retire_disabled_rule_targets(timestamp)

    with {:ok, resolved} <- resolve_targetless_incidents(timestamp),
         :ok <- retired,
         do: {:ok, resolved}
  end

  # One transaction per rule keeps the locks short and the finished rules
  # committed; a rule that fails does not hold back the others.
  defp retire_disabled_rule_targets(timestamp) do
    Repo.all(
      from rule in AlertRule,
        as: :rule,
        where: rule.state == ^AlertRule.disabled_state(),
        where:
          exists(
            from target in AlertIncidentTarget,
              join: incident in AlertIncident,
              on: incident.id == target.incident_id,
              where: target.rule_id == parent_as(:rule).id and is_nil(target.resolved_at) and incident.state in ^@unresolved_states,
              select: 1
          ),
        order_by: [asc: rule.id],
        limit: @disabled_rule_batch_limit,
        select: rule.id
    )
    |> Enum.map(&retire_disabled_rule_targets(&1, timestamp))
    |> Enum.find(:ok, &(&1 != :ok))
  end

  defp retire_disabled_rule_targets(rule_id, timestamp) do
    with {:ok, :ok} <- Repo.transact(fn -> retire_disabled_rule_targets_in_transaction(rule_id, timestamp) end), do: :ok
  end

  defp retire_disabled_rule_targets_in_transaction(rule_id, timestamp) do
    # The rule may have been enabled again since it was listed.
    query = from rule in AlertRule, where: rule.id == ^rule_id and rule.state == ^AlertRule.disabled_state(), lock: "FOR UPDATE SKIP LOCKED", select: rule.id
    if Repo.one(query), do: retire_rule_targets(rule_id, timestamp)
    {:ok, :ok}
  end

  defp resolve_targetless_incidents(timestamp) do
    Repo.transaction(fn ->
      candidate_ids =
        Repo.all(
          from incident in orphaned_incidents_query(),
            order_by: [asc: incident.first_seen_at, asc: incident.id],
            limit: @orphan_batch_limit,
            lock: "FOR UPDATE SKIP LOCKED",
            select: incident.id
        )

      Repo.all(from incident in orphaned_incidents_query(), where: incident.id in ^candidate_ids)
      |> Enum.map(&resolve_orphaned_incident(&1, timestamp))
    end)
    |> case do
      {:ok, resolved} ->
        Enum.each(resolved, &NotificationEvents.broadcast_incident_invalidation/1)
        {:ok, resolved}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:error, changeset}
    end
  end

  defp orphaned_incidents_query do
    from incident in AlertIncident,
      as: :incident,
      where: incident.state in ^@unresolved_states,
      where:
        not exists(
          from target in AlertIncidentTarget,
            where: target.incident_id == parent_as(:incident).id and is_nil(target.resolved_at),
            select: 1
        )
  end

  @doc """
  Retires the old condition's targets while the caller holds the rule row lock.
  Evaluation takes that lock and rechecks its rule snapshot before recording
  each candidate, so an earlier write finishes before this retirement and a
  later stale candidate cannot recreate targets. Incident locks precede target
  writes on both paths.
  """
  @spec retire_rule_targets(Ecto.UUID.t(), DateTime.t()) :: :ok
  def retire_rule_targets(rule_id, timestamp) do
    {:ok, :ok} =
      NotificationEvents.invalidate_after_cascade({:rule, rule_id}, fn ->
        retire_locked_rule_targets(rule_id, timestamp)
        {:ok, :ok}
      end)

    :ok
  end

  defp retire_locked_rule_targets(rule_id, timestamp) do
    incidents =
      Repo.all(
        from incident in AlertIncident,
          as: :incident,
          where: incident.state in ^@unresolved_states,
          where: exists(from target in AlertIncidentTarget, where: target.incident_id == parent_as(:incident).id and target.rule_id == ^rule_id and is_nil(target.resolved_at), select: 1),
          order_by: [asc: incident.id],
          lock: "FOR UPDATE"
      )

    Enum.each(incidents, fn incident ->
      Repo.delete_all(from target in AlertIncidentTarget, where: target.incident_id == ^incident.id and target.rule_id == ^rule_id and is_nil(target.resolved_at))

      unless active_target?(incident.id) do
        resolve_incident(incident, timestamp)
      end
    end)

    :ok
  end

  defp active_target?(incident_id) do
    Repo.exists?(from target in AlertIncidentTarget, join: rule in AlertRule, on: rule.id == target.rule_id, where: target.incident_id == ^incident_id and is_nil(target.resolved_at) and rule.state == "active")
  end

  defp resolve_orphaned_incident(%AlertIncident{} = incident, timestamp) do
    incident
    |> AlertIncident.changeset(%{
      state: AlertIncident.resolved_state(),
      resolved_at: timestamp,
      suppression_metadata: Map.put(incident.suppression_metadata || %{}, "resolved_reason", @orphan_resolved_reason),
      updated_at: timestamp
    })
    |> Repo.update()
    |> case do
      {:ok, incident} -> incident
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp record_incident_match_transaction(match) do
    Repo.transaction(fn -> record_incident_match_in_transaction(match) end)
  end

  defp record_incident_match_in_transaction(match) do
    # A row lock cannot serialize two rules that both find no incident yet, and the slower insert would then lose its match to the unique key.
    Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [match.dedupe_key])

    match.dedupe_key
    |> unresolved_incident_for_update()
    |> record_match(match)
    |> rollback_on_error()
  end

  defp clear_incident_condition_transaction(clear) do
    Repo.transaction(fn -> clear_incident_condition_in_transaction(clear) end)
  end

  defp clear_incident_condition_in_transaction(clear) do
    case unresolved_incident_for_update(clear.dedupe_key) do
      %AlertIncident{} = incident -> clear_incident(incident, Map.get(clear, :rule_id), clear.cleared_at)
      nil -> nil
    end
  end

  # An evaluator clear speaks for one rule only. Incidents aggregate the targets of every rule
  # sharing a dedupe key, so a rule whose own condition no longer holds retires just its targets;
  # the incident resolves once no active rule still owns an unresolved target. A clear without a
  # rule (manual or whole-condition callers) resolves the incident outright.
  defp clear_incident(incident, nil, timestamp), do: resolve_incident(incident, timestamp)

  defp clear_incident(incident, rule_id, timestamp) do
    {retired, _rows} =
      AlertIncidentTarget
      |> where([target], target.incident_id == ^incident.id and target.rule_id == ^rule_id and is_nil(target.resolved_at))
      |> Repo.update_all(set: [resolved_at: timestamp, updated_at: timestamp])

    cond do
      active_target?(incident.id) -> nil
      retired > 0 or not unresolved_target?(incident.id) -> resolve_incident(incident, timestamp)
      true -> nil
    end
  end

  defp unresolved_target?(incident_id) do
    Repo.exists?(from target in AlertIncidentTarget, where: target.incident_id == ^incident_id and is_nil(target.resolved_at))
  end

  defp rollback_on_error({:ok, result}), do: result
  defp rollback_on_error({:error, reason}), do: Repo.rollback(reason)

  defp record_match(nil, match) do
    with {:ok, incident} <- insert_incident(match),
         {:ok, _targets} <- upsert_targets(incident, match.targets, match.matched_at) do
      {:ok, Repo.get!(AlertIncident, incident.id)}
    end
  end

  defp record_match(%AlertIncident{} = incident, match) do
    attrs = %{
      last_seen_at: match.matched_at,
      occurrence_count: incident.occurrence_count + 1,
      safe_evidence_snapshot: match.safe_evidence_snapshot,
      suppression_metadata: match.suppression_metadata,
      updated_at: match.matched_at
    }

    with {:ok, incident} <- incident |> AlertIncident.changeset(attrs) |> Repo.update(),
         {:ok, _targets} <- upsert_targets(incident, match.targets, match.matched_at) do
      {:ok, incident}
    end
  end

  defp insert_incident(match) do
    %AlertIncident{}
    |> AlertIncident.changeset(%{
      dedupe_key: match.dedupe_key,
      scope_type: match.scope_type,
      rule_kind: match.rule_kind,
      severity: match.severity,
      state: AlertIncident.open_state(),
      pool_id: match.pool_id,
      upstream_identity_id: match.upstream_identity_id,
      occurrence_count: 1,
      first_seen_at: match.matched_at,
      last_seen_at: match.matched_at,
      safe_evidence_snapshot: match.safe_evidence_snapshot,
      suppression_metadata: match.suppression_metadata,
      created_at: match.matched_at,
      updated_at: match.matched_at
    })
    |> Repo.insert()
  end

  defp upsert_targets(%AlertIncident{} = incident, targets, timestamp) do
    Enum.reduce_while(targets, {:ok, []}, fn target, {:ok, acc} ->
      case upsert_target(incident, target, timestamp) do
        {:ok, target_row} -> {:cont, {:ok, [target_row | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp upsert_target(%AlertIncident{} = incident, target, timestamp) do
    case target_for_update(incident.id, target.rule_id, target.pool_id) do
      %AlertIncidentTarget{} = existing ->
        existing
        |> AlertIncidentTarget.changeset(%{
          last_matched_at: timestamp,
          resolved_at: nil,
          metadata: target.metadata,
          updated_at: timestamp
        })
        |> Repo.update()

      nil ->
        %AlertIncidentTarget{}
        |> AlertIncidentTarget.changeset(%{
          incident_id: incident.id,
          rule_id: target.rule_id,
          pool_id: target.pool_id,
          first_matched_at: timestamp,
          last_matched_at: timestamp,
          metadata: target.metadata,
          # An evaluation carries the time it started. Notifications ask when the Pool
          # joined the incident, which can follow a receipt written meanwhile.
          created_at: DateTime.utc_now(),
          updated_at: timestamp
        })
        |> Repo.insert()
    end
  end

  defp resolve_incident(%AlertIncident{} = incident, timestamp) do
    {_, _rows} =
      AlertIncidentTarget
      |> where([target], target.incident_id == ^incident.id and is_nil(target.resolved_at))
      |> Repo.update_all(set: [resolved_at: timestamp, updated_at: timestamp])

    incident
    |> AlertIncident.changeset(%{
      state: AlertIncident.resolved_state(),
      resolved_at: timestamp,
      updated_at: timestamp
    })
    |> Repo.update()
    |> case do
      {:ok, incident} -> incident
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp unresolved_incident_for_update(dedupe_key) do
    Repo.one(
      from incident in AlertIncident,
        where: incident.dedupe_key == ^dedupe_key and incident.state in ^@unresolved_states,
        order_by: [asc: incident.first_seen_at, asc: incident.id],
        limit: 1,
        lock: "FOR UPDATE"
    )
  end

  defp target_for_update(incident_id, rule_id, pool_id) do
    Repo.one(
      from target in AlertIncidentTarget,
        where:
          target.incident_id == ^incident_id and target.rule_id == ^rule_id and
            target.pool_id == ^pool_id,
        limit: 1,
        lock: "FOR UPDATE"
    )
  end

  defp unwrap_transaction({:ok, value}), do: {:ok, value}
  defp unwrap_transaction({:error, reason}), do: {:error, reason}

  defp maybe_broadcast_incident_invalidation({:ok, %AlertIncident{} = incident} = result) do
    _ = NotificationEvents.broadcast_incident_invalidation(incident)
    result
  end

  defp maybe_broadcast_incident_invalidation(result), do: result
end
