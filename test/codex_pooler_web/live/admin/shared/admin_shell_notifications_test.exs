defmodule CodexPoolerWeb.Admin.AdminShellNotificationsTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Alerts
  alias CodexPooler.Alerts.Schemas.AlertIncident
  alias CodexPooler.Alerts.Schemas.AlertIncidentReceipt
  alias CodexPooler.Pools
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Assignments.PoolAssignments
  alias CodexPoolerWeb.Admin.AlertIncidentsReadModel
  alias CodexPoolerWeb.Admin.Components

  setup :register_and_log_in_user

  test "renders the empty notification shell on shared admin pages", %{conn: conn} do
    for path <- [~p"/admin/upstreams", ~p"/admin/settings"] do
      {:ok, view, html} = live(conn, path)

      assert_single_notification_shell(html)
      assert has_element?(view, "#admin-notifications-button[role='button']")
      assert has_element?(view, "#admin-notifications-popover[aria-label='Admin notifications']")

      assert has_element?(view, "#admin-notifications-list.max-h-96.overflow-y-auto")
      assert has_element?(view, "#admin-notifications-list", "No active notifications")

      assert has_element?(view, "#admin-notifications-summary", "No unread alerts")

      assert has_element?(
               view,
               "#admin-notifications-list [data-role='admin-notifications-empty-icon'] .hero-check-circle"
             )

      refute has_element?(view, "#admin-notifications-badge")
      refute has_element?(view, "#admin-notifications-dismiss-all")
      refute has_element?(view, "[data-role='admin-notification-row']")
    end
  end

  test "Chinese shell translates empty notifications and connection accessibility", %{conn: conn} do
    {:ok, view, html} = live(put_locale(conn, "zh-CN"), ~p"/admin/settings")

    assert has_element?(view, "#admin-notifications-list", "无活跃通知")
    assert has_element?(view, "#admin-notifications-summary", "无未读告警")
    assert has_element?(view, "#admin-notifications-button[aria-label='通知：无未读通知']")
    assert has_element?(view, "#admin-websocket-state-button[aria-label='实时更新：正在同步']")
    assert has_element?(view, "#admin-live-updates-toggle[aria-label='暂停实时更新']")

    labels =
      html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#topbar-connection-indicator")
      |> LazyHTML.attribute("data-ws-labels")
      |> List.first()
      |> Jason.decode!()

    assert labels["connectingLabel"] == "实时更新：正在同步"
    assert labels["heartbeatHealthy"] == "心跳正常 · %{milliseconds}ms"
    assert labels["retriesOther"] == "%{retries} 次重试失败"
  end

  test "Chinese unread labels preserve the capped badge rather than the plural count", %{scope: scope} do
    Gettext.put_locale("zh_CN")

    document =
      render_component(&Components.admin_shell/1,
        flash: %{},
        current_scope: scope,
        active_nav: :settings,
        alert_notification_center: %{badge_count: 105, badge_label: "99+", rows: [], has_rows?: false},
        inner_block: [%{inner_block: fn _, _ -> "" end}]
      )
      |> LazyHTML.from_fragment()

    assert document |> LazyHTML.query("#admin-notifications-badge[aria-label='99+ 条未读通知']") |> LazyHTML.text() =~ "99+"
    assert document |> LazyHTML.query("#admin-notifications-button[aria-label='通知：99+ 条未读']") |> Enum.count() == 1
    assert document |> LazyHTML.query("#admin-notifications-summary") |> LazyHTML.text() == "99+ 条未读"
  end

  test "renders populated notification rows from the shared shell assign on two pages", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: unique_slug("shell"), name: "Shell Visible"})

    raw_snapshot = "raw prompt body #{unique_suffix()}"

    critical =
      shell_incident_fixture(pool, %{
        severity: "critical",
        last_seen_at: timestamp(~U[2026-05-31 14:30:00Z]),
        safe_evidence_snapshot: %{"prompt" => raw_snapshot}
      })

    acknowledged =
      shell_incident_fixture(pool, %{
        severity: "warning",
        state: "acknowledged",
        acknowledged_at: timestamp(~U[2026-05-31 14:10:00Z]),
        last_seen_at: timestamp(~U[2026-05-31 14:20:00Z])
      })

    for path <- [~p"/admin/upstreams", ~p"/admin/settings"] do
      {:ok, view, html} = live(conn, path)

      assert_single_notification_shell(html)
      assert has_element?(view, "#admin-notifications-badge", "2")
      assert has_element?(view, "#admin-notifications-dismiss-all", "Dismiss all")
      assert has_element?(view, "#admin-notifications-list.max-h-96.overflow-y-auto")

      assert_notification_row(view, critical,
        severity: "critical",
        state: "open",
        title: "No usable assignments",
        pool: "Shell Visible",
        last_seen: "2026-05-31 14:30:00 UTC"
      )

      assert_notification_row(view, acknowledged,
        severity: "warning",
        state: "acknowledged",
        title: "No usable assignments",
        pool: "Shell Visible",
        last_seen: "2026-05-31 14:20:00 UTC"
      )

      assert has_element?(
               view,
               "#admin-notification-row-#{critical.id}[data-alert-anchor-id='alert-incident-#{critical.id}']"
             )

      assert has_element?(
               view,
               "#admin-notification-row-#{critical.id} [data-role='admin-notification-unread-indicator'][aria-label='Unread']"
             )

      refute html =~ raw_snapshot
    end
  end

  test "notification rows use the stripe row structure", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: unique_slug("layout"), name: "Layout Visible"})

    incident =
      shell_incident_fixture(pool, %{severity: "warning", dedupe_key: unique_dedupe("layout")})

    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")

    row_selector = "#admin-notification-row-#{incident.id}"

    assert has_element?(view, "#{row_selector}[data-severity='warning']")
    assert has_element?(view, "#{row_selector} [data-role='admin-notification-stripe']")
    assert has_element?(view, "#{row_selector} [data-role='admin-notification-meta']")
    assert has_element?(view, "#{row_selector} [data-role='admin-notification-actions']")

    # Severity is stripe + aria-label only; no chip text inside the row.
    refute has_element?(view, "#{row_selector} [data-role='admin-notification-severity']")
    refute has_element?(view, "#{row_selector}", "Impacted Pools")

    assert has_element?(
             view,
             "#admin-notification-open-#{incident.id}[aria-label='View incident']"
           )

    refute has_element?(view, "#admin-notification-open-#{incident.id}", "View incident")

    assert has_element?(
             view,
             "#admin-notification-dismiss-#{incident.id}[aria-label='Dismiss notification']"
           )

    refute has_element?(view, "#admin-notification-dismiss-#{incident.id}", "Dismiss")
  end

  test "caps the badge label at 99 plus while the scroll list stays bounded", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: unique_slug("cap"), name: "Cap Visible"})

    for offset <- 1..105 do
      shell_incident_fixture(pool, %{
        severity: "info",
        dedupe_key: "alert:shell:cap:#{unique_suffix()}:#{offset}",
        last_seen_at: DateTime.add(timestamp(~U[2026-05-31 09:00:00Z]), offset, :second)
      })
    end

    {:ok, view, html} = live(conn, ~p"/admin/settings")

    assert_single_notification_shell(html)
    assert has_element?(view, "#admin-notifications-badge", "99+")
    assert has_element?(view, "#admin-notifications-dismiss-all")
    assert has_element?(view, "#admin-notifications-list.max-h-96.overflow-y-auto")
    assert count_occurrences(html, ~s(data-role="admin-notification-row")) == 50
  end

  test "primary notification action marks read and navigates to the anchored alert incident", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: unique_slug("open"), name: "Open Visible"})
    incident = shell_incident_fixture(pool, %{dedupe_key: unique_dedupe("primary")})

    {:ok, view, _html} = live(conn, ~p"/admin/settings")

    assert has_element?(
             view,
             "#admin-notification-open-#{incident.id}[aria-label='View incident']"
           )

    view
    |> element("#admin-notification-open-#{incident.id}")
    |> render_click()

    assert_redirect(view, "/admin/alerts?incident_id=#{incident.id}&tab=incidents#alert-incident-#{incident.id}")

    receipt =
      Repo.get_by!(AlertIncidentReceipt, operator_id: scope.user.id, incident_id: incident.id)

    assert receipt.read_at
    refute receipt.dismissed_at
    assert Repo.get!(AlertIncident, incident.id).state == incident.state

    {:ok, alerts_view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")
    assert has_element?(alerts_view, "#alerts-tab-incidents[aria-selected='true']")
    assert has_element?(alerts_view, "#alert-incident-#{incident.id}")
  end

  test "the reauthentication notification links to the affected account for operators who manage its Pools", %{conn: conn, scope: scope} do
    pool = pool_fixture()
    other_pool = pool_fixture()
    %{identity: identity} = upstream_assignment_fixture(pool, %{identity_status: "reauth_required", account_label: "Shared example account"})
    %{identity: second} = upstream_assignment_fixture(pool, %{identity_status: "reauth_required", account_label: "Local example account"})
    assert {:ok, _assignment} = PoolAssignments.create_pool_assignment(other_pool, identity)
    auth_attrs = %{upstream_identity: identity, rule_kind: "upstream_auth_state"}

    reauth = shell_incident_fixture(pool, Map.put(auth_attrs, :safe_evidence_snapshot, %{"reason_code" => "reauth_required", "target_state" => "reauth_required"}))
    other_reauth = shell_incident_fixture(pool, %{upstream_identity: second, rule_kind: "upstream_auth_state", safe_evidence_snapshot: %{"reason_code" => "reauth_required"}})
    refresh = shell_incident_fixture(pool, Map.put(auth_attrs, :safe_evidence_snapshot, %{"reason_code" => "refresh_failed", "target_state" => "refresh_failed"}))
    aggregate = shell_incident_fixture(pool, %{rule_kind: "pool_all_assignments_in_state", safe_evidence_snapshot: %{"target_state" => "reauth_required"}})

    {:ok, owner_view, _html} = live(conn, ~p"/admin/settings")
    assert has_element?(owner_view, "#admin-notification-relink-#{reauth.id}[href='/admin/upstreams/#{identity.id}?action=relink']", "Relink Shared example account")
    assert has_element?(owner_view, "#admin-notification-relink-#{other_reauth.id}[href='/admin/upstreams/#{second.id}?action=relink']", "Relink Local example account")
    assert has_element?(owner_view, "#admin-notification-open-#{reauth.id}")
    refute has_element?(owner_view, "#admin-notification-relink-#{refresh.id}")
    refute has_element?(owner_view, "#admin-notification-relink-#{aggregate.id}")

    %{user: admin, temporary_password: password} = operator_fixture(scope, %{"email" => unique_user_email(), "role" => "instance_admin", "password_change_required" => "false"})
    operator_pool_assignment_fixture(admin, pool, created_by_user_id: scope.user.id)
    assert {:ok, %{token: token}} = Accounts.login_user(%{"email" => admin.email, "password" => password})
    {:ok, admin_view, _html} = live(log_in_user(build_conn(), admin, token), ~p"/admin/settings")
    assert has_element?(admin_view, "#admin-notification-open-#{reauth.id}")
    refute has_element?(admin_view, "#admin-notification-relink-#{reauth.id}")
    refute has_element?(admin_view, "#admin-notification-row-#{reauth.id}", identity.account_label)
    assert has_element?(admin_view, "#admin-notification-relink-#{other_reauth.id}", "Relink Local example account")

    Repo.update!(Ecto.Changeset.change(second, status: "active"))
    {:ok, fresh_view, _html} = live(conn, ~p"/admin/settings")
    assert has_element?(fresh_view, "#admin-notification-open-#{other_reauth.id}")
    refute has_element?(fresh_view, "#admin-notification-relink-#{other_reauth.id}")
    assert has_element?(fresh_view, "#admin-notification-relink-#{reauth.id}")
  end

  test "primary notification action reveals an incident beyond the newest 50 incidents", %{conn: conn, scope: scope} do
    pool = pool_fixture()
    observed_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)
    incident = shell_incident_fixture(pool, %{severity: "critical", last_seen_at: DateTime.add(observed_at, -60)})

    for _ <- 1..50 do
      alert_incident_fixture(pool: pool, state: "resolved", last_seen_at: observed_at, resolved_at: observed_at)
    end

    page = AlertIncidentsReadModel.load(scope, %{"tab" => "incidents"})
    assert page.total_count == 51
    assert length(page.incidents) == 50
    refute Enum.any?(page.incidents, &(&1.id == incident.id))

    {:ok, view, _html} = live(conn, ~p"/admin/settings")
    assert has_element?(view, "#admin-notification-open-#{incident.id}")
    result = view |> element("#admin-notification-open-#{incident.id}") |> render_click()

    receipt = Repo.get_by!(AlertIncidentReceipt, operator_id: scope.user.id, incident_id: incident.id)
    assert receipt.read_at
    refute receipt.dismissed_at
    assert Repo.get!(AlertIncident, incident.id).state == incident.state

    {:ok, alerts_view, _html} = follow_redirect(result, conn)
    assert has_element?(alerts_view, "#alerts-tab-incidents[aria-selected='true']")
    assert has_element?(alerts_view, "#alert-incident-#{incident.id}")
  end

  test "inline mark-read and dismiss refresh same-operator open tabs", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: unique_slug("inline"), name: "Inline Visible"})
    incident = shell_incident_fixture(pool, %{dedupe_key: unique_dedupe("inline")})

    {:ok, first_view, _html} = live(conn, ~p"/admin/settings")
    {:ok, second_view, _html} = live(conn, ~p"/admin/upstreams")

    assert has_element?(
             first_view,
             "#admin-notification-mark-read-#{incident.id}[aria-label='Mark read']"
           )

    assert has_element?(
             second_view,
             "#admin-notification-row-#{incident.id} [data-role='admin-notification-unread-indicator']"
           )

    first_view
    |> element("#admin-notification-mark-read-#{incident.id}")
    |> render_click()

    _ = :sys.get_state(second_view.pid)
    refute has_element?(first_view, "#admin-notification-mark-read-#{incident.id}")
    refute has_element?(second_view, "#admin-notification-mark-read-#{incident.id}")
    assert has_element?(first_view, "#admin-notification-row-#{incident.id}")
    assert has_element?(second_view, "#admin-notification-row-#{incident.id}")

    first_view
    |> element("#admin-notification-dismiss-#{incident.id}")
    |> render_click()

    _ = :sys.get_state(second_view.pid)
    refute has_element?(first_view, "#admin-notification-row-#{incident.id}")
    refute has_element?(second_view, "#admin-notification-row-#{incident.id}")
    assert Repo.get!(AlertIncident, incident.id).state == incident.state
  end

  test "a dismissed notification stays away while the condition lasts and returns with the next incident", %{conn: conn} do
    pool = pool_fixture()
    rule = alert_rule_fixture(pool)
    dedupe_key = unique_dedupe("lasting")
    {:ok, view, _html} = live(conn, ~p"/admin/settings")

    incident = record_match!(rule, dedupe_key)
    assert has_element?(view, "#admin-notifications-badge", "1")
    view |> element("#admin-notification-mark-read-#{incident.id}") |> render_click()
    refute has_element?(view, "#admin-notifications-badge")

    assert record_match!(rule, dedupe_key).id == incident.id
    assert has_element?(view, "#admin-notification-row-#{incident.id}")
    refute has_element?(view, "#admin-notification-mark-read-#{incident.id}")
    refute has_element?(view, "#admin-notifications-badge")

    view |> element("#admin-notification-dismiss-#{incident.id}") |> render_click()
    assert record_match!(rule, dedupe_key).id == incident.id
    refute has_element?(view, "[data-role='admin-notification-row']")
    refute has_element?(view, "#admin-notifications-dismiss-all")
    assert has_element?(view, "#admin-notifications-summary", "No unread alerts")

    {:ok, reloaded, _html} = live(conn, ~p"/admin/settings")
    refute has_element?(reloaded, "[data-role='admin-notification-row']")

    assert {:ok, %{state: "resolved"}} = Alerts.clear_incident_condition(dedupe_key)
    returned = record_match!(rule, dedupe_key)
    refute returned.id == incident.id
    assert has_element?(view, "#admin-notification-mark-read-#{returned.id}")
    assert has_element?(view, "#admin-notifications-badge", "1")

    view |> element("#admin-notifications-dismiss-all") |> render_click()
    assert record_match!(rule, dedupe_key).id == returned.id
    refute has_element?(view, "[data-role='admin-notification-row']")
    refute has_element?(view, "#admin-notifications-badge")
  end

  test "hidden, unknown, and malformed notification actions fail without navigation or receipts", %{scope: scope} do
    visible_pool = pool_fixture()
    hidden_pool = pool_fixture()
    visible = shell_incident_fixture(visible_pool, %{})
    hidden = shell_incident_fixture(hidden_pool, %{})

    %{user: admin, temporary_password: password} = operator_fixture(scope, %{"email" => unique_user_email(), "role" => "instance_admin", "password_change_required" => "false"})
    operator_pool_assignment_fixture(admin, visible_pool, created_by_user_id: scope.user.id)
    assert {:ok, %{token: token}} = Accounts.login_user(%{"email" => admin.email, "password" => password})
    {:ok, view, _html} = live(log_in_user(build_conn(), admin, token), ~p"/admin/settings")

    for incident_id <- [hidden.id, Ecto.UUID.generate(), "invalid", "", [], %{}, nil],
        action <- ["open_alert_notification_incident", "mark_alert_notification_read", "dismiss_alert_notification"] do
      render_click(view, action, %{"id" => incident_id})
      refute_redirected(view)
      assert has_element?(view, "#flash-error", "Notification could not be updated")
      assert has_element?(view, "#admin-notification-row-#{visible.id}")
      refute has_element?(view, "#admin-notification-row-#{hidden.id}")
      assert Repo.aggregate(AlertIncidentReceipt, :count) == 0
    end
  end

  @tag slow: "mounts independent operator notification surfaces and verifies dismiss-all ownership across two pools"
  test "dismiss all is server-scoped and independent per operator", %{
    conn: owner_conn,
    scope: scope
  } do
    {:ok, assigned_pool} =
      Pools.create_pool(scope, %{slug: unique_slug("assigned"), name: "Assigned Visible"})

    {:ok, hidden_pool} =
      Pools.create_pool(scope, %{slug: unique_slug("hidden"), name: "Hidden Visible"})

    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => unique_user_email(),
        "role" => "instance_admin",
        "password_change_required" => "false"
      })

    operator_pool_assignment_fixture(admin, assigned_pool, created_by_user_id: scope.user.id)
    admin_scope = Scope.for_user(admin)

    shared_incident =
      shell_incident_fixture(assigned_pool, %{dedupe_key: unique_dedupe("shared")})

    hidden_incident = shell_incident_fixture(hidden_pool, %{dedupe_key: unique_dedupe("hidden")})

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    admin_conn = log_in_user(build_conn(), admin, token)
    {:ok, owner_view, _html} = live(owner_conn, ~p"/admin/settings")
    {:ok, admin_view, _html} = live(admin_conn, ~p"/admin/settings")

    assert has_element?(owner_view, "#admin-notification-row-#{shared_incident.id}")
    assert has_element?(owner_view, "#admin-notification-row-#{hidden_incident.id}")
    assert has_element?(admin_view, "#admin-notification-row-#{shared_incident.id}")
    refute has_element?(admin_view, "#admin-notification-row-#{hidden_incident.id}")

    owner_view
    |> element("#admin-notifications-dismiss-all")
    |> render_click()

    refute has_element?(owner_view, "#admin-notification-row-#{shared_incident.id}")
    refute has_element?(owner_view, "#admin-notification-row-#{hidden_incident.id}")
    assert has_element?(admin_view, "#admin-notification-row-#{shared_incident.id}")

    refute Repo.get_by(AlertIncidentReceipt,
             operator_id: admin.id,
             incident_id: shared_incident.id
           )

    assert Repo.get!(AlertIncident, shared_incident.id).state == shared_incident.state
    assert Repo.get!(AlertIncident, hidden_incident.id).state == hidden_incident.state

    render_click(admin_view, "dismiss_alert_notification", %{"id" => hidden_incident.id})

    refute Repo.get_by(AlertIncidentReceipt,
             operator_id: admin.id,
             incident_id: hidden_incident.id
           )

    assert has_element?(admin_view, "#admin-notification-row-#{shared_incident.id}")
    assert Alerts.dismiss_all_visible_incident_notifications(admin_scope) == {:ok, 1}
  end

  defp record_match!(rule, dedupe_key) do
    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: dedupe_key,
               scope_type: "pool",
               rule_kind: rule.rule_kind,
               severity: "critical",
               pool_id: rule.pool_id,
               matched_at: DateTime.utc_now(),
               targets: [%{rule_id: rule.id, pool_id: rule.pool_id}]
             })

    incident
  end

  defp assert_notification_row(view, incident, opts) do
    row_selector = "#admin-notification-row-#{incident.id}"

    assert has_element?(view, row_selector, Keyword.fetch!(opts, :title))

    assert has_element?(
             view,
             "#{row_selector}[data-severity='#{Keyword.fetch!(opts, :severity)}']"
           )

    assert has_element?(
             view,
             "#{row_selector} [data-role='admin-notification-meta']",
             Keyword.fetch!(opts, :state)
           )

    assert has_element?(
             view,
             "#{row_selector} [data-role='admin-notification-meta']",
             Keyword.fetch!(opts, :pool)
           )

    assert has_element?(view, "#{row_selector} [title='#{Keyword.fetch!(opts, :last_seen)}']")
  end

  defp assert_single_notification_shell(html) do
    assert count_occurrences(html, ~s(id="admin-notifications-button")) == 1
    assert count_occurrences(html, ~s(id="admin-notifications-popover")) == 1
    assert count_occurrences(html, ~s(id="admin-notifications-list")) == 1
  end

  defp shell_incident_fixture(pool, attrs) do
    attrs = Map.new(attrs)
    rule = alert_rule_fixture(pool, %{display_name: "Shell rule #{unique_suffix()}"})

    incident =
      attrs
      |> Map.put_new(:dedupe_key, "alert:shell:#{unique_suffix()}")
      |> Map.put(:pool, pool)
      |> alert_incident_fixture()

    alert_incident_target_fixture(incident, rule, pool, %{
      first_matched_at: Map.get(attrs, :first_seen_at, incident.first_seen_at),
      last_matched_at: Map.get(attrs, :last_seen_at, incident.last_seen_at)
    })

    incident
  end

  defp count_occurrences(value, pattern) do
    value
    |> String.split(pattern)
    |> length()
    |> Kernel.-(1)
  end

  defp timestamp(value), do: %{value | microsecond: {0, 6}}
  defp unique_slug(prefix), do: "admin-shell-notifications-#{prefix}-#{unique_suffix()}"
  defp unique_dedupe(prefix), do: "alert:shell:#{prefix}:#{unique_suffix()}"
  defp unique_suffix, do: System.unique_integer([:positive])
end
