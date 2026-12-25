defmodule CodexPooler.Alerts.Incidents.IncidentNotifications do
  @moduledoc false

  import Ecto.Query

  alias CodexPooler.Accounting
  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Alerts.AuditLog, as: AlertAudit
  alias CodexPooler.Alerts.Authorization
  alias CodexPooler.Alerts.ChannelManagement
  alias CodexPooler.Alerts.Incidents.NotificationEvents

  alias CodexPooler.Alerts.Schemas.{
    AlertIncident,
    AlertIncidentReceipt,
    AlertIncidentTarget,
    AlertRuleChannel
  }

  alias CodexPooler.Alerts.StatusVocabulary.Rule, as: RuleStatus
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo

  @saved_reset_first_seen_rule_kind RuleStatus.saved_reset_first_seen_rule_kind()

  @type access_error :: Authorization.access_error()
  @type incident_ref :: AlertIncident.t() | %{required(:id) => Ecto.UUID.t()} | Ecto.UUID.t()
  @type pool_target :: %{
          id: Ecto.UUID.t(),
          slug: String.t(),
          name: String.t()
        }
  @type incident_projection :: %{
          id: Ecto.UUID.t(),
          dedupe_key: String.t(),
          scope_type: String.t(),
          rule_kind: String.t(),
          severity: String.t(),
          state: String.t(),
          pool_id: Ecto.UUID.t() | nil,
          upstream_identity_id: Ecto.UUID.t() | nil,
          occurrence_count: non_neg_integer(),
          first_seen_at: DateTime.t(),
          last_seen_at: DateTime.t(),
          acknowledged_at: DateTime.t() | nil,
          resolved_at: DateTime.t() | nil,
          safe_evidence_snapshot: map(),
          suppression_metadata: map(),
          impacted_pools: [pool_target()],
          visible_impacted_pool_count: non_neg_integer(),
          hidden_impacted_pool_count: non_neg_integer(),
          total_impacted_pool_count: non_neg_integer(),
          created_at: DateTime.t(),
          updated_at: DateTime.t()
        }
  @type incident_page :: %{incidents: [incident_projection()], total_count: non_neg_integer(), relationship_pool_ids: [Ecto.UUID.t()]}
  @type incident_result ::
          {:ok, incident_projection()} | {:error, Ecto.Changeset.t() | access_error()}
  @type notification_receipt_result ::
          {:ok, AlertIncidentReceipt.t()} | {:error, Ecto.Changeset.t() | access_error()}

  @spec list_incidents(term(), keyword()) ::
          {:ok, [incident_projection()]} | {:error, access_error()}
  def list_incidents(scope, opts \\ [])

  def list_incidents(%Scope{} = scope, opts) when is_list(opts) do
    with {:ok, query, pool_ids, _relationship_pool_ids} <- filtered_incident_query(scope, opts) do
      {:ok, load_incident_window(query, pool_ids, opts)}
    end
  end

  def list_incidents(_scope, _opts),
    do: {:error, Authorization.access_error(:invalid_request, "user scope is required")}

  @spec list_incident_page(term(), keyword()) :: {:ok, incident_page()} | {:error, access_error()}
  def list_incident_page(scope, opts \\ [])

  def list_incident_page(%Scope{} = scope, opts) when is_list(opts) do
    with {:ok, query, pool_ids, relationship_pool_ids} <- filtered_incident_query(scope, opts) do
      total_count = query |> exclude(:order_by) |> Repo.aggregate(:count)
      {:ok, %{incidents: load_incident_window(query, pool_ids, opts), total_count: total_count, relationship_pool_ids: relationship_pool_ids}}
    end
  end

  def list_incident_page(_scope, _opts),
    do: {:error, Authorization.access_error(:invalid_request, "user scope is required")}

  defp load_incident_window(query, pool_ids, opts) do
    query
    |> limit(^Keyword.get(opts, :limit, 50))
    |> offset(^Keyword.get(opts, :offset, 0))
    |> Repo.all()
    |> incident_projections(pool_ids)
  end

  defp filtered_incident_query(scope, opts) do
    with :ok <- validate_incident_options(opts),
         {:ok, pool_ids} <- Authorization.authorized_pool_filter(scope, Keyword.get(opts, :pool_id)),
         {:ok, relationship_pool_ids} <- relationship_pool_ids(scope, pool_ids, opts) do
      query =
        incident_query(pool_ids, opts)
        |> maybe_filter_incident_id(Keyword.get(opts, :incident_id))
        |> maybe_filter_incident_severity(Keyword.get(opts, :severity))
        |> maybe_filter_incident_rule(relationship_pool_ids, Keyword.get(opts, :rule_id))
        |> maybe_filter_incident_channel(scope, relationship_pool_ids, Keyword.get(opts, :channel_id))

      {:ok, query, pool_ids, relationship_pool_ids}
    end
  end

  defp validate_incident_options(opts) do
    limit = Keyword.get(opts, :limit, 50)
    offset = Keyword.get(opts, :offset, 0)

    if is_integer(limit) and limit in 1..500 and is_integer(offset) and offset >= 0 and
         Keyword.get(opts, :state) in [nil | AlertIncident.states()] and
         Keyword.get(opts, :severity) in [nil | AlertIncident.severities()] and
         Enum.all?([:incident_id, :rule_id, :channel_id], &valid_optional_uuid?(Keyword.get(opts, &1))) do
      :ok
    else
      {:error, Authorization.access_error(:invalid_request, "incident filters or window are invalid")}
    end
  end

  defp valid_optional_uuid?(nil), do: true
  defp valid_optional_uuid?(value), do: match?({:ok, _uuid}, Ecto.UUID.cast(value))

  defp relationship_pool_ids(scope, pool_ids, opts) do
    if is_nil(Keyword.get(opts, :pool_id)) do
      {:ok, pool_ids}
    else
      with {:ok, manageable_pool_ids} <- Authorization.authorized_pool_filter(scope, nil) do
        # Historical relationships include manageable root Pools from every visible
        # incident, before severity/link filters and paging, as well as target Pools.
        root_pool_ids =
          incident_query(pool_ids, opts)
          |> exclude(:order_by)
          |> where([incident], incident.pool_id in ^manageable_pool_ids)
          |> select([incident], incident.pool_id)
          |> distinct(true)
          |> Repo.all()

        {:ok, Enum.uniq(pool_ids ++ root_pool_ids)}
      end
    end
  end

  defp maybe_filter_incident_severity(query, nil), do: query
  defp maybe_filter_incident_severity(query, severity), do: where(query, [incident], incident.severity == ^severity)

  defp maybe_filter_incident_id(query, nil), do: query
  defp maybe_filter_incident_id(query, incident_id), do: where(query, [incident], incident.id == ^incident_id)

  defp maybe_filter_incident_rule(query, _pool_ids, nil), do: query

  defp maybe_filter_incident_rule(query, pool_ids, rule_id) do
    where(query, [incident], exists(from target in AlertIncidentTarget, where: target.incident_id == parent_as(:incident).id and target.pool_id in ^pool_ids and target.rule_id == ^rule_id, select: 1))
  end

  defp maybe_filter_incident_channel(query, _scope, _pool_ids, nil), do: query

  defp maybe_filter_incident_channel(query, scope, pool_ids, channel_id) do
    {:ok, channels} = ChannelManagement.list_channels(scope)
    visible_channel_ids = Enum.map(channels, & &1.id)

    where(query, [incident], exists(from target in AlertIncidentTarget, join: link in AlertRuleChannel, on: link.alert_rule_id == target.rule_id, where: target.incident_id == parent_as(:incident).id and target.pool_id in ^pool_ids and link.alert_channel_id == ^channel_id and link.alert_channel_id in ^visible_channel_ids, select: 1))
  end

  @spec acknowledge_incident(term(), AlertIncident.t() | Ecto.UUID.t()) :: incident_result()
  def acknowledge_incident(scope, incident_or_id),
    do: transition_incident(scope, incident_or_id, :acknowledge)

  @spec resolve_incident(term(), AlertIncident.t() | Ecto.UUID.t()) :: incident_result()
  def resolve_incident(scope, incident_or_id),
    do: transition_incident(scope, incident_or_id, :resolve)

  @spec mark_incident_notification_read(term(), incident_ref()) :: notification_receipt_result()
  def mark_incident_notification_read(scope, incident_or_id) do
    scope
    |> upsert_incident_notification_receipt(incident_or_id, :read)
    |> maybe_broadcast_operator_notification_invalidation(scope)
  end

  @spec dismiss_incident_notification(term(), incident_ref()) :: notification_receipt_result()
  def dismiss_incident_notification(scope, incident_or_id) do
    scope
    |> upsert_incident_notification_receipt(incident_or_id, :dismiss)
    |> maybe_broadcast_operator_notification_invalidation(scope)
  end

  @spec dismiss_all_visible_incident_notifications(term()) ::
          {:ok, non_neg_integer()} | {:error, Ecto.Changeset.t() | access_error()}
  def dismiss_all_visible_incident_notifications(%Scope{} = scope) do
    with {:ok, operator_id} <- Authorization.scope_user_id(scope),
         {:ok, pool_ids} <- Authorization.authorized_pool_filter(scope, nil) do
      timestamp = now()

      Repo.transaction(fn ->
        dismiss_all_visible_incident_notifications_in_transaction(
          operator_id,
          pool_ids,
          timestamp
        )
      end)
      |> maybe_broadcast_operator_notification_invalidation(scope)
    end
  end

  def dismiss_all_visible_incident_notifications(_scope),
    do: {:error, Authorization.access_error(:invalid_request, "user scope is required")}

  @doc """
  The notifications an operator has not dismissed, among the open and
  acknowledged incidents of `pool_ids`, with the bindings `:incident` and
  `:receipt`. `where_incident_notification_unread/2` narrows it to the unread ones.

  A receipt lasts as long as its incident: a condition that keeps matching only
  moves `last_seen_at`, and one that returns after the incident resolved opens
  another incident, which has no receipt. The one thing announced again is an
  account incident that reaches a Pool of `pool_ids` it had not reached when the
  receipt was written. A saved reset is announced once for the account, so another
  Pool adds nothing to it. An incident keeps the severity it opened with.
  """
  @spec visible_incident_notifications_query(Ecto.UUID.t(), [Ecto.UUID.t()]) :: Ecto.Query.t()
  def visible_incident_notifications_query(operator_id, pool_ids) do
    from incident in bell_eligible_incidents_query_for_pool_ids(pool_ids),
      left_join: receipt in AlertIncidentReceipt,
      as: :receipt,
      on: receipt.operator_id == ^operator_id and receipt.incident_id == incident.id,
      where: is_nil(receipt.dismissed_at) or exists(pools_reached_since(:dismissed_at, pool_ids))
  end

  @spec where_incident_notification_unread(Ecto.Query.t(), [Ecto.UUID.t()]) :: Ecto.Query.t()
  def where_incident_notification_unread(query, pool_ids),
    do: from([receipt: receipt] in query, where: is_nil(receipt.read_at) or exists(pools_reached_since(:read_at, pool_ids)))

  defp pools_reached_since(receipt_field, pool_ids) do
    from target in AlertIncidentTarget,
      as: :target,
      where: parent_as(:incident).rule_kind != ^@saved_reset_first_seen_rule_kind,
      where: target.incident_id == parent_as(:incident).id and target.pool_id in ^pool_ids and is_nil(target.resolved_at),
      where: target.created_at > field(parent_as(:receipt), ^receipt_field),
      where:
        not exists(
          from earlier in AlertIncidentTarget,
            where: earlier.incident_id == parent_as(:target).incident_id and earlier.pool_id == parent_as(:target).pool_id,
            where: earlier.created_at <= field(parent_as(:receipt), ^receipt_field),
            select: 1
        ),
      select: 1
  end

  @spec safe_projected_metadata_for_admin(map()) :: map()
  def safe_projected_metadata_for_admin(metadata), do: safe_projected_metadata(metadata)

  defp incident_query(pool_ids, opts) do
    state = Keyword.get(opts, :state)

    from(incident in AlertIncident, as: :incident)
    |> maybe_filter_incident_state(state)
    |> where(
      [incident],
      incident.pool_id in ^pool_ids or
        exists(
          from target in AlertIncidentTarget,
            where: target.incident_id == parent_as(:incident).id and target.pool_id in ^pool_ids,
            select: 1
        )
    )
    |> order_by([incident], desc: incident.last_seen_at, desc: incident.id)
  end

  defp bell_eligible_incidents_query_for_pool_ids(pool_ids) do
    from(incident in AlertIncident, as: :incident)
    |> where([incident], incident.state in ["open", "acknowledged"])
    |> where(
      [incident],
      exists(
        from target in AlertIncidentTarget,
          where: target.incident_id == parent_as(:incident).id and target.pool_id in ^pool_ids,
          select: 1
      )
    )
  end

  defp maybe_filter_incident_state(query, nil), do: query

  defp maybe_filter_incident_state(query, state),
    do: from(incident in query, where: incident.state == ^state)

  defp transition_incident(%Scope{} = scope, incident_or_id, action) do
    with {:ok, incident_id} <- incident_id(incident_or_id),
         {:ok, pool_ids} <- Authorization.authorized_pool_filter(scope, nil) do
      update_incident_transition(scope, incident_id, pool_ids, action)
    else
      {:error, :alert_incident_id_required} -> {:error, incident_not_found_error()}
      {:error, _reason} = error -> error
    end
  end

  defp transition_incident(_scope, _incident_or_id, _action),
    do: {:error, Authorization.access_error(:invalid_request, "user scope is required")}

  defp upsert_incident_notification_receipt(%Scope{} = scope, incident_or_id, action) do
    with {:ok, operator_id} <- Authorization.scope_user_id(scope),
         %AlertIncident{} = incident <- load_incident(incident_or_id),
         {:ok, pool_ids} <- Authorization.authorized_pool_filter(scope, nil),
         true <- bell_eligible_incident?(incident, pool_ids) do
      timestamp = now()
      attrs = receipt_attrs(operator_id, incident.id, action, timestamp)

      %AlertIncidentReceipt{}
      |> AlertIncidentReceipt.changeset(attrs)
      |> Repo.insert(
        on_conflict: [set: receipt_conflict_set(action, timestamp)],
        conflict_target: [:operator_id, :incident_id],
        returning: true
      )
    else
      nil -> {:error, incident_not_found_error()}
      false -> {:error, incident_not_found_error()}
      {:error, _reason} = error -> error
    end
  end

  defp upsert_incident_notification_receipt(_scope, _incident_or_id, _action),
    do: {:error, Authorization.access_error(:invalid_request, "user scope is required")}

  defp dismiss_all_visible_incident_notifications_in_transaction(operator_id, pool_ids, timestamp) do
    incident_ids =
      Repo.all(
        from incident in visible_incident_notifications_query(operator_id, pool_ids),
          # Two windows of one operator lock the receipts in the same order.
          order_by: incident.id,
          select: incident.id
      )

    Enum.reduce_while(incident_ids, 0, fn incident_id, count ->
      attrs = receipt_attrs(operator_id, incident_id, :dismiss, timestamp)

      result =
        %AlertIncidentReceipt{}
        |> AlertIncidentReceipt.changeset(attrs)
        |> Repo.insert(
          on_conflict: [set: receipt_conflict_set(:dismiss, timestamp)],
          conflict_target: [:operator_id, :incident_id],
          returning: true
        )

      case result do
        {:ok, _receipt} -> {:cont, count + 1}
        {:error, reason} -> {:halt, Repo.rollback(reason)}
      end
    end)
  end

  defp receipt_attrs(operator_id, incident_id, :read, timestamp) do
    %{
      operator_id: operator_id,
      incident_id: incident_id,
      read_at: timestamp,
      created_at: timestamp,
      updated_at: timestamp
    }
  end

  defp receipt_attrs(operator_id, incident_id, :dismiss, timestamp) do
    %{
      operator_id: operator_id,
      incident_id: incident_id,
      read_at: timestamp,
      dismissed_at: timestamp,
      created_at: timestamp,
      updated_at: timestamp
    }
  end

  defp receipt_conflict_set(:read, timestamp), do: [read_at: timestamp, updated_at: timestamp]

  defp receipt_conflict_set(:dismiss, timestamp),
    do: [read_at: timestamp, dismissed_at: timestamp, updated_at: timestamp]

  defp load_incident(incident_or_id) do
    with {:ok, incident_id} <- incident_id(incident_or_id),
         {:ok, incident_id} <- Ecto.UUID.cast(incident_id) do
      Repo.get(AlertIncident, incident_id)
    else
      _invalid -> nil
    end
  end

  defp bell_eligible_incident?(%AlertIncident{id: incident_id, state: state}, pool_ids)
       when state in ["open", "acknowledged"] do
    Repo.exists?(
      from target in AlertIncidentTarget,
        where: target.incident_id == ^incident_id and target.pool_id in ^pool_ids
    )
  end

  defp bell_eligible_incident?(%AlertIncident{}, _pool_ids), do: false

  defp incident_not_found_error,
    do: Authorization.access_error(:incident_not_found, "alert incident was not found")

  defp update_incident_transition(scope, incident_id, pool_ids, action) do
    attrs = incident_transition_attrs(action, now())

    case Repo.transaction(fn ->
           update_incident_transition_in_transaction(incident_id, attrs, pool_ids, action)
         end) do
      {:ok, {projection, previous_incident}} ->
        {:ok, projection}
        |> AlertAudit.audit_incident_transition(scope, previous_incident, action)
        |> maybe_broadcast_incident_projection_invalidation()

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp update_incident_transition_in_transaction(incident_id, attrs, pool_ids, action) do
    incident =
      Repo.one(
        from incident in AlertIncident,
          where: incident.id == ^incident_id,
          lock: "FOR UPDATE"
      )

    cond do
      is_nil(incident) ->
        Repo.rollback(incident_not_found_error())

      not incident_visible?(incident, pool_ids) ->
        Repo.rollback(incident_not_found_error())

      not valid_transition?(incident.state, action) ->
        Repo.rollback(invalid_transition_error())

      true ->
        case incident |> AlertIncident.changeset(attrs) |> Repo.update() do
          {:ok, updated_incident} -> {incident_projection(updated_incident, pool_ids), incident}
          {:error, reason} -> Repo.rollback(reason)
        end
    end
  end

  defp valid_transition?("open", :acknowledge), do: true
  defp valid_transition?(state, :resolve) when state in ["open", "acknowledged"], do: true
  defp valid_transition?(_state, _action), do: false

  defp invalid_transition_error,
    do: Authorization.access_error(:invalid_transition, "alert incident transition is invalid")

  defp incident_transition_attrs(:acknowledge, timestamp),
    do: %{state: "acknowledged", acknowledged_at: timestamp, updated_at: timestamp}

  defp incident_transition_attrs(:resolve, timestamp),
    do: %{state: "resolved", resolved_at: timestamp, updated_at: timestamp}

  defp incident_visible?(%AlertIncident{pool_id: pool_id}, pool_ids) when is_binary(pool_id),
    do: pool_id in pool_ids

  defp incident_visible?(%AlertIncident{id: incident_id}, pool_ids) do
    Repo.exists?(
      from target in AlertIncidentTarget,
        where: target.incident_id == ^incident_id and target.pool_id in ^pool_ids
    )
  end

  defp incident_projections([], _pool_ids), do: []

  defp incident_projections(incidents, pool_ids) do
    targets = incidents |> Enum.map(& &1.id) |> incident_pool_targets() |> Enum.group_by(& &1.incident_id)
    Enum.map(incidents, &incident_projection(&1, pool_ids, Map.get(targets, &1.id, [])))
  end

  defp incident_projection(%AlertIncident{} = incident, pool_ids) do
    incident_projection(incident, pool_ids, incident_pool_targets([incident.id]))
  end

  defp incident_projection(%AlertIncident{} = incident, pool_ids, targets) do
    pool_targets = Enum.uniq_by(targets, & &1.pool_id)
    visible_targets = Enum.filter(pool_targets, &(&1.pool_id in pool_ids))
    total_count = length(pool_targets)
    visible_count = length(visible_targets)

    %{
      id: incident.id,
      dedupe_key: incident.dedupe_key,
      scope_type: incident.scope_type,
      rule_kind: incident.rule_kind,
      severity: incident.severity,
      state: incident.state,
      pool_id: incident.pool_id,
      upstream_identity_id: incident.upstream_identity_id,
      occurrence_count: incident.occurrence_count,
      first_seen_at: incident.first_seen_at,
      last_seen_at: incident.last_seen_at,
      acknowledged_at: incident.acknowledged_at,
      resolved_at: incident.resolved_at,
      safe_evidence_snapshot: incident.safe_evidence_snapshot || %{},
      suppression_metadata: incident.suppression_metadata || %{},
      impacted_pools: Enum.map(visible_targets, &pool_target_projection/1),
      visible_impacted_pool_count: visible_count,
      hidden_impacted_pool_count: max(total_count - visible_count, 0),
      total_impacted_pool_count: total_count,
      created_at: incident.created_at,
      updated_at: incident.updated_at
    }
  end

  defp incident_pool_targets(incident_ids) do
    Repo.all(
      from target in AlertIncidentTarget,
        join: pool in Pool,
        on: pool.id == target.pool_id,
        where: target.incident_id in ^incident_ids,
        order_by: [asc: pool.created_at, asc: pool.id],
        select: %{incident_id: target.incident_id, pool_id: pool.id, pool_slug: pool.slug, pool_name: pool.name}
    )
  end

  defp pool_target_projection(target),
    do: %{id: target.pool_id, slug: target.pool_slug, name: target.pool_name}

  defp maybe_broadcast_operator_notification_invalidation(
         {:ok, _value} = result,
         %Scope{user: %{id: operator_id}}
       )
       when is_binary(operator_id) do
    _ = NotificationEvents.broadcast_operator_invalidation(operator_id)
    result
  end

  defp maybe_broadcast_operator_notification_invalidation(result, _scope), do: result

  defp maybe_broadcast_incident_projection_invalidation({:ok, %{id: incident_id}} = result)
       when is_binary(incident_id) do
    _ = NotificationEvents.broadcast_incident_invalidation(incident_id)
    result
  end

  defp maybe_broadcast_incident_projection_invalidation(result), do: result

  defp safe_projected_metadata(%{} = metadata), do: Accounting.sanitize_metadata(metadata)
  defp safe_projected_metadata(_metadata), do: %{}

  defp incident_id(%AlertIncident{id: id}) when is_binary(id), do: {:ok, id}
  defp incident_id(%{id: id}) when is_binary(id), do: {:ok, id}
  defp incident_id(id) when is_binary(id), do: {:ok, id}
  defp incident_id(_incident_or_id), do: {:error, :alert_incident_id_required}

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
