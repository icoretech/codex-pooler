defmodule CodexPooler.Admin.AlertNotificationQueryTest do
  use CodexPooler.DataCase, async: false

  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Admin.AlertNotificationQuery
  alias CodexPooler.Alerts
  alias CodexPooler.Alerts.Schemas.{AlertIncident, AlertIncidentReceipt, AlertIncidentTarget}
  alias CodexPooler.Repo

  test "load/1 returns visible notification metadata and full unread count" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    scope = Scope.for_user(owner)
    pool = pool_fixture(%{slug: unique_slug("owner"), name: "Owner Visible"})
    raw_prompt = "raw prompt #{unique_suffix()}"

    open =
      bell_incident_fixture(pool, %{
        severity: "critical",
        safe_evidence_snapshot: %{"prompt" => raw_prompt}
      })

    resolved = bell_incident_fixture(pool, %{state: "resolved", resolved_at: now()})
    targetless = alert_incident_fixture(pool: pool, dedupe_key: unique_dedupe("targetless"))

    page = AlertNotificationQuery.load(scope)
    row_ids = Enum.map(page.rows, & &1.id)

    assert open.id in row_ids
    refute resolved.id in row_ids
    refute targetless.id in row_ids
    assert page.unread_count == 1
    assert page.page_size == 50

    open_row = Enum.find(page.rows, &(&1.id == open.id))
    assert open_row.rule_kind == "pool_no_usable_assignments"
    assert open_row.severity == "critical"
    assert open_row.state == "open"
    assert open_row.unread?
    assert open_row.last_seen_at == open.last_seen_at
    assert [%{id: pool_id, name: "Owner Visible", slug: pool_slug}] = open_row.impacted_pools
    assert pool_id == pool.id
    assert pool_slug == pool.slug
    refute Map.has_key?(open_row, :safe_evidence_snapshot)
    refute Map.has_key?(open_row, :suppression_metadata)
    refute Map.has_key?(open_row, :dedupe_key)
    refute inspect(page) =~ raw_prompt
  end

  test "load/1 scopes impacted pools for assigned admins" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    owner_scope = Scope.for_user(owner)
    assigned_pool = pool_fixture(%{slug: unique_slug("assigned"), name: "Assigned Visible"})
    hidden_pool = pool_fixture(%{slug: unique_slug("hidden"), name: "Hidden Secret Pool"})

    %{user: admin} =
      operator_fixture(owner_scope, %{
        "email" => unique_user_email(),
        "role" => "instance_admin",
        "password_change_required" => "false"
      })

    operator_pool_assignment_fixture(admin, assigned_pool, created_by_user_id: owner.id)
    admin_scope = Scope.for_user(admin)

    mixed = multi_target_incident_fixture(assigned_pool, hidden_pool)
    hidden = bell_incident_fixture(hidden_pool, %{dedupe_key: unique_dedupe("hidden")})

    page = AlertNotificationQuery.load(admin_scope)
    row_ids = Enum.map(page.rows, & &1.id)

    assert mixed.id in row_ids
    refute hidden.id in row_ids
    assert page.unread_count == 1

    mixed_row = Enum.find(page.rows, &(&1.id == mixed.id))
    assert [%{id: assigned_pool_id, name: "Assigned Visible"}] = mixed_row.impacted_pools
    assert assigned_pool_id == assigned_pool.id
    refute inspect(page) =~ hidden_pool.id
    refute inspect(page) =~ hidden_pool.name
    refute inspect(page) =~ hidden_pool.slug
  end

  test "load/1 keeps a read or dismissed notification closed while its incident keeps matching" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    scope = Scope.for_user(owner)
    pool = pool_fixture(%{slug: unique_slug("receipts"), name: "Receipts Pool"})
    first_seen_at = DateTime.add(now(), -120, :second)

    incident =
      bell_incident_fixture(pool, %{first_seen_at: first_seen_at, last_seen_at: first_seen_at})

    assert %{rows: [%{id: incident_id, unread?: true}], unread_count: 1} =
             AlertNotificationQuery.load(scope)

    assert incident_id == incident.id
    assert {:ok, _receipt} = Alerts.mark_incident_notification_read(scope, incident.id)

    assert %{rows: [%{id: ^incident_id, unread?: false}], unread_count: 0} =
             AlertNotificationQuery.load(scope)

    keep_matching!(incident)

    assert %{rows: [%{id: ^incident_id, unread?: false}], unread_count: 0} =
             AlertNotificationQuery.load(scope)

    assert {:ok, _receipt} = Alerts.dismiss_incident_notification(scope, incident.id)
    keep_matching!(incident)
    assert %{rows: [], unread_count: 0} = AlertNotificationQuery.load(scope)
    assert {:ok, 0} = Alerts.dismiss_all_visible_incident_notifications(scope)
  end

  test "load/1 keeps a receipt written before the incident's latest match" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    scope = Scope.for_user(owner)
    pool = pool_fixture()
    opened_at = DateTime.add(now(), -3600, :second)
    receipt_at = DateTime.add(opened_at, 60, :second)
    read = bell_incident_fixture(pool, %{first_seen_at: opened_at, last_seen_at: now()})
    dismissed = bell_incident_fixture(pool, %{first_seen_at: opened_at, last_seen_at: now()})
    Repo.update_all(AlertIncidentTarget, set: [created_at: opened_at])

    for {incident, dismissed_at} <- [{read, nil}, {dismissed, receipt_at}] do
      Repo.insert!(%AlertIncidentReceipt{operator_id: owner.id, incident_id: incident.id, read_at: receipt_at, dismissed_at: dismissed_at, created_at: receipt_at, updated_at: receipt_at})
    end

    read_id = read.id
    assert %{rows: [%{id: ^read_id, unread?: false}], unread_count: 0} = AlertNotificationQuery.load(scope)
  end

  test "load/1 announces a lasting account incident again when it reaches another visible Pool" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    owner_scope = Scope.for_user(owner)
    %{user: admin} = operator_fixture(owner_scope, %{"email" => unique_user_email(), "role" => "instance_admin", "password_change_required" => "false"})
    first_pool = pool_fixture()
    second_pool = pool_fixture()
    operator_pool_assignment_fixture(admin, first_pool, created_by_user_id: owner.id)
    admin_scope = Scope.for_user(admin)
    %{identity: identity} = upstream_assignment_fixture(first_pool)
    [first_rule, first_twin] = for _ <- 1..2, do: alert_rule_fixture(first_pool)
    second_rule = alert_rule_fixture(second_pool)

    incident = match_account!(identity, first_rule)
    incident_id = incident.id
    assert {:ok, _receipt} = Alerts.dismiss_incident_notification(owner_scope, incident_id)
    assert {:ok, _receipt} = Alerts.dismiss_incident_notification(admin_scope, incident_id)

    # Another rule of a Pool already in the incident is nothing new.
    assert %{id: ^incident_id} = match_account!(identity, first_twin)
    assert %{rows: [], unread_count: 0} = AlertNotificationQuery.load(owner_scope)

    # The evaluation read its clock before the operator dismissed the notification.
    assert %{id: ^incident_id} = match_account!(identity, second_rule, DateTime.add(now(), -30, :second))
    assert %{rows: [%{id: ^incident_id, unread?: true, visible_impacted_pool_count: 2}], unread_count: 1} = AlertNotificationQuery.load(owner_scope)
    assert %{rows: [], unread_count: 0} = AlertNotificationQuery.load(admin_scope)

    assert {:ok, _receipt} = Alerts.mark_incident_notification_read(owner_scope, incident_id)
    assert %{rows: [%{id: ^incident_id, unread?: false}], unread_count: 0} = AlertNotificationQuery.load(owner_scope)
    assert {:ok, 1} = Alerts.dismiss_all_visible_incident_notifications(owner_scope)

    # A Pool whose condition comes and goes inside the same incident was already announced.
    assert {:ok, nil} = Alerts.clear_incident_condition(%{dedupe_key: incident.dedupe_key, rule_id: second_rule.id})
    assert %{id: ^incident_id} = match_account!(identity, second_rule)
    assert %{rows: [], unread_count: 0} = AlertNotificationQuery.load(owner_scope)
  end

  test "load/1 does not announce a Pool the account incident has already left" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    scope = Scope.for_user(owner)
    pool = pool_fixture()
    %{identity: identity} = upstream_assignment_fixture(pool)
    other_rule = alert_rule_fixture(pool_fixture())

    incident = match_account!(identity, alert_rule_fixture(pool))
    assert {:ok, _receipt} = Alerts.dismiss_incident_notification(scope, incident.id)
    match_account!(identity, other_rule)
    assert %{unread_count: 1} = AlertNotificationQuery.load(scope)

    assert {:ok, nil} = Alerts.clear_incident_condition(%{dedupe_key: incident.dedupe_key, rule_id: other_rule.id})
    assert %{rows: [], unread_count: 0} = AlertNotificationQuery.load(scope)
  end

  test "load/1 caps rows while unread_count covers all visible unread notifications" do
    %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
    scope = Scope.for_user(owner)
    pool = pool_fixture(%{slug: unique_slug("cap"), name: "Cap Pool"})

    for offset <- 1..55 do
      bell_incident_fixture(pool, %{
        severity: "info",
        last_seen_at: DateTime.add(timestamp(~U[2026-05-31 09:00:00Z]), offset, :second)
      })
    end

    page = AlertNotificationQuery.load(scope)

    assert length(page.rows) == 50
    assert page.page_size == 50
    assert page.unread_count == 55
  end

  defp keep_matching!(incident) do
    AlertIncident
    |> Repo.get!(incident.id)
    |> AlertIncident.changeset(%{last_seen_at: DateTime.add(now(), 60, :second), occurrence_count: incident.occurrence_count + 1})
    |> Repo.update!()
  end

  defp match_account!(identity, rule, matched_at \\ now()) do
    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: "alerts:v1:upstream_auth_state:#{identity.id}",
               scope_type: "upstream_identity",
               rule_kind: "upstream_auth_state",
               severity: "critical",
               upstream_identity_id: identity.id,
               matched_at: matched_at,
               targets: [%{rule_id: rule.id, pool_id: rule.pool_id}]
             })

    incident
  end

  defp bell_incident_fixture(pool, attrs) do
    attrs = Map.new(attrs)
    rule = alert_rule_fixture(pool, %{display_name: "Bell rule #{unique_suffix()}"})

    incident =
      attrs
      |> Map.put_new(:dedupe_key, unique_dedupe("bell"))
      |> Map.put(:pool, pool)
      |> alert_incident_fixture()

    alert_incident_target_fixture(incident, rule, pool, %{
      first_matched_at: Map.get(attrs, :first_seen_at, incident.first_seen_at),
      last_matched_at: Map.get(attrs, :last_seen_at, incident.last_seen_at)
    })

    incident
  end

  defp multi_target_incident_fixture(assigned_pool, hidden_pool) do
    assigned_rule =
      alert_rule_fixture(assigned_pool, %{display_name: "Assigned rule #{unique_suffix()}"})

    hidden_rule =
      alert_rule_fixture(hidden_pool, %{display_name: "Hidden rule #{unique_suffix()}"})

    incident = alert_incident_fixture(dedupe_key: unique_dedupe("mixed"), pool_id: nil, pool: nil)

    alert_incident_target_fixture(incident, assigned_rule, assigned_pool)
    alert_incident_target_fixture(incident, hidden_rule, hidden_pool)

    incident
  end

  defp unique_slug(prefix), do: "admin-alert-notifications-#{prefix}-#{unique_suffix()}"
  defp unique_dedupe(prefix), do: "admin:alert:notification:#{prefix}:#{unique_suffix()}"
  defp timestamp(value), do: %{value | microsecond: {0, 6}}
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
  defp unique_suffix, do: System.unique_integer([:positive])
end
