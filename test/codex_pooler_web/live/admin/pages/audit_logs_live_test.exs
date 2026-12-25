defmodule CodexPoolerWeb.Admin.AuditLogsLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Access
  alias CodexPooler.Access.APIKeys.Deletion, as: KeyDeletion
  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.User
  alias CodexPooler.Alerts
  alias CodexPooler.Audit
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.InstanceSettings
  alias CodexPooler.InstanceSettings.Settings
  alias CodexPooler.Pools
  alias CodexPooler.Pools.Deletion, as: PoolDeletion
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo

  setup :register_and_log_in_user

  test "renders redacted operator audit rows and filters by action and outcome", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-page", name: "Audit Page"})
    {:ok, sorted_pool} = Pools.create_pool(scope, %{slug: "alpha-audit", name: "Alpha Audit"})
    hidden_pool = pool_fixture(%{slug: "hidden-audit", name: "Hidden Audit", status: "disabled"})

    assert {:ok, _settings} =
             Pools.update_routing_settings(scope, pool, %{"routing_strategy" => "quota_first"})

    assert %{items: [pool_routing_event]} =
             Audit.list_events(pool, filters: [action: "pool.routing_update"])

    assert {:ok, _settings} =
             Pools.update_routing_settings(scope, sorted_pool, %{
               "routing_strategy" => "least_recent_success"
             })

    assert {:ok, hidden_event} =
             Audit.record_system_event(%{
               pool_id: hidden_pool.id,
               action: "pool.update",
               target_type: "pool",
               target_id: hidden_pool.id,
               details: %{"hidden" => "should-not-render"}
             })

    sensitive_marker = "audit-page-secret-do-not-render"

    assert {:ok, operator_event} =
             Audit.record_user_event(user, %{
               action: "operator.update",
               target_type: "user",
               target_id: user.id,
               correlation_id: "operator-correlation",
               details: %{"safe" => "visible"}
             })

    request_id = Ecto.UUID.generate()

    assert {:error, :runtime_events_not_recorded} =
             Audit.record_system_event(%{
               pool_id: pool.id,
               action: "request.finalized",
               target_type: "request",
               target_id: request_id,
               outcome: "failure",
               correlation_id: "request-correlation",
               details: %{
                 "status" => "failed",
                 "authorization" => "Bearer #{sensitive_marker}"
               }
             })

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    assert has_element?(view, "#admin-audit-logs-live")
    assert has_element?(view, "#audit-log-filter-form")
    refute has_element?(view, "#audit-log-filter-submit")
    refute has_element?(view, "#audit-log-filter-reset")
    assert has_element?(view, "#filters_pool_id[type='hidden']")
    assert has_element?(view, "#audit-log-pool-filter")
    refute has_element?(view, "#audit-log-filter-form label[for='audit-log-pool-filter']")
    assert has_element?(view, "#audit-log-pool-filter [aria-label='Pool']")

    assert has_element?(
             view,
             "#audit-log-pool-filter [data-role='pool-filter-trigger']",
             "All Pools"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter [data-role='pool-filter-trigger'] [data-role='pool-filter-icon'].text-base-content\\/60"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{pool.id}']",
             "Audit Page"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{pool.id}']",
             "Quota first"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{pool.id}'] [data-role='pool-filter-icon'].text-success"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{hidden_pool.id}']",
             "Hidden Audit"
           )

    assert has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{hidden_pool.id}'] [data-role='pool-filter-icon'].text-warning"
           )

    html = render(view)
    all_pools_position = html =~ "All Pools"
    alpha_position = html =~ "Alpha Audit"
    audit_position = html =~ "Audit Page"
    hidden_position = html =~ "Hidden Audit"

    assert all_pools_position
    assert alpha_position
    assert audit_position
    assert hidden_position
    assert :binary.match(html, "All Pools") < :binary.match(html, "Alpha Audit")
    assert :binary.match(html, "Alpha Audit") < :binary.match(html, "Audit Page")

    refute has_element?(
             view,
             "#audit-log-pool-filter button[data-pool-id='#{pool.id}']",
             "audit-page"
           )

    assert has_element?(view, "#filters_outcome[type='hidden']")
    assert has_element?(view, "#audit-log-outcome-filter")
    refute has_element?(view, "#audit-log-filter-form label[for='audit-log-outcome-filter']")
    assert has_element?(view, "#audit-log-outcome-filter [aria-label='Outcome']")

    assert has_element?(
             view,
             "#audit-log-outcome-filter [data-role='outcome-filter-trigger']",
             "Any outcome"
           )

    assert has_element?(
             view,
             "#audit-log-outcome-filter [data-role='outcome-filter-trigger-icon'] .hero-squares-2x2"
           )

    assert has_element?(
             view,
             "#audit-log-outcome-filter [data-role='outcome-filter-menu'] button[data-outcome='success']",
             "Success"
           )

    assert has_element?(
             view,
             "#audit-log-outcome-filter button[data-outcome='success'] [data-role='outcome-filter-icon'].text-success"
           )

    assert has_element?(
             view,
             "#audit-log-outcome-filter [data-role='outcome-filter-menu'] button[data-outcome='failure']",
             "Failure"
           )

    assert has_element?(
             view,
             "#audit-log-outcome-filter button[data-outcome='failure'] [data-role='outcome-filter-icon'].text-error"
           )

    refute has_element?(view, "#audit-log-outcome-filter button[data-outcome='denied']")
    assert has_element?(view, "#filters_actor_type")
    refute has_element?(view, "#audit-log-filter-form-advanced label[for='filters_actor_type']")
    assert has_element?(view, "#filters_actor")
    refute has_element?(view, "#audit-log-filter-form-advanced label[for='filters_actor']")
    assert has_element?(view, "#filters_actor[aria-label='Actor']")
    assert has_element?(view, "#filters_actor-filter .input", "Actor")
    assert has_element?(view, "#filters_actor[placeholder='email or id']")
    assert has_element?(view, "#filters_action[type='hidden']")
    refute has_element?(view, "#audit-log-filter-form label[for='audit-log-action-filter']")
    assert has_element?(view, "#audit-log-action-filter [aria-label='Event']")
    assert has_element?(view, "#audit-log-action-filter")

    assert has_element?(
             view,
             "#audit-log-action-filter [data-role='action-filter-trigger']",
             "Any event"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter [data-role='action-filter-trigger-icon'] .hero-squares-2x2"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter [data-role='action-filter-menu'] button[data-action='operator.update']",
             "Operator account updated"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter button[data-action='operator.update'] [data-role='action-filter-icon'].text-info"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter button[data-action='upstream_account.import'] [data-role='action-filter-icon'].text-primary .hero-cloud-arrow-up"
           )

    assert has_element?(view, "#filters_target")
    refute has_element?(view, "#audit-log-filter-form-advanced label[for='filters_target']")
    assert has_element?(view, "#filters_target[aria-label='Target']")
    assert has_element?(view, "#filters_target-filter .input", "Target")
    assert has_element?(view, "#filters_target[placeholder='user or id']")
    refute has_element?(view, "#filters_request")
    assert has_element?(view, "#filters_date_from[type='hidden'][name='filters[date_from]']")
    assert has_element?(view, "#filters_date_to[type='hidden'][name='filters[date_to]']")
    refute has_element?(view, "input#filters_date_from[type='date']")
    refute has_element?(view, "input#filters_date_to[type='date']")
    assert has_element?(view, "#filters_date_from-picker[phx-hook='CallyDatePicker']")
    assert has_element?(view, "#filters_date_to-picker[phx-hook='CallyDatePicker']")
    refute has_element?(view, "#filters_date_from-picker > label[for='filters_date_from-button']")
    refute has_element?(view, "#filters_date_to-picker > label[for='filters_date_to-button']")

    assert has_element?(
             view,
             "#audit-log-filter-form-advanced #filters_date_from-picker button .label",
             "Date from"
           )

    assert has_element?(
             view,
             "#audit-log-filter-form-advanced #filters_date_to-picker button .label",
             "Date to"
           )

    assert has_element?(
             view,
             ~s|#audit-log-filter-form-advanced > div[class*="auto-fit"][class*="minmax(10rem,1fr)"]|
           )

    # The count moved to the pager when the list stopped being capped at one
    # page; the caption stays for assistive tech only.
    refute has_element?(view, "#audit-log-page-size")
    assert has_element?(view, "#audit-log-pagination [data-role='pagination-range']")
    assert has_element?(view, "#audit-event-details-drawer-root")
    assert has_element?(view, "#audit-event-details-drawer")
    refute has_element?(view, "#audit-event-details-title")
    assert has_element?(view, "#admin-audit-logs")
    refute has_element?(view, "#audit-logs-table")
    refute has_element?(view, "#admin-audit-logs table")
    refute has_element?(view, "#mobile-audit-logs-table")
    assert has_element?(view, "#admin-audit-logs [data-role='audit-day-break']")

    assert has_element?(
             view,
             "#audit-log-row-#{operator_event.id}[data-role='audit-prose-event']"
           )

    assert has_element?(
             view,
             "#audit-log-row-#{pool_routing_event.id}",
             "updated the routing of the Pool"
           )

    assert has_element?(view, "#audit-log-row-#{pool_routing_event.id}", "Audit Page")
    refute has_element?(view, "#mobile-audit-log-row-#{operator_event.id}")
    assert has_element?(view, "#audit-log-row-#{hidden_event.id}", "updated the Pool")
    refute has_element?(view, "#admin-audit-logs a[href='/admin/operators']")

    assert has_element?(
             view,
             "#audit-log-row-#{operator_event.id} [data-role='audit-prose-actor']",
             user.email
           )

    assert has_element?(
             view,
             "#audit-log-row-#{operator_event.id} [data-role='audit-prose-target']",
             "Operator account"
           )

    assert has_element?(
             view,
             "#audit-log-row-#{operator_event.id} " <>
               "button[data-role='audit-prose-target'][phx-value-target='#{user.id}']"
           )

    html = render(view)
    assert html =~ "Operator account updated"
    assert html =~ user.email
    refute html =~ "Safe visible"
    refute html =~ "Request finished"
    refute html =~ "should-not-render"
    refute html =~ "Pool Audit Page"
    refute html =~ "Instance-wide"
    refute html =~ ">Failed<"
    refute html =~ "request #{String.slice(request_id, 0, 8)}"
    refute html =~ ~s(/admin/request-logs?pool_id=#{pool.id}&amp;request_id=#{request_id})
    refute html =~ sensitive_marker
    refute html =~ Enum.join(["Authorization", ": ", "Bearer"])

    view
    |> element("#audit-log-pool-filter button[data-pool-id='#{pool.id}']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?pool_id=#{pool.id}")
    assert has_element?(view, "#filters_pool_id[value='#{pool.id}']")

    assert has_element?(
             view,
             "#audit-log-pool-filter [data-role='pool-filter-trigger']",
             "Audit Page"
           )

    view
    |> element("#audit-log-pool-filter button[data-pool-id='']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs")

    assert has_element?(
             view,
             "#audit-log-pool-filter [data-role='pool-filter-trigger']",
             "All Pools"
           )

    view
    |> element("#audit-log-pool-filter button[data-pool-id='#{hidden_pool.id}']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?pool_id=#{hidden_pool.id}")
    assert has_element?(view, "#filters_pool_id[value='#{hidden_pool.id}']")

    assert has_element?(
             view,
             "#audit-log-pool-filter [data-role='pool-filter-trigger']",
             "Hidden Audit"
           )

    assert has_element?(view, "#audit-log-row-#{hidden_event.id}", "updated the Pool")
    assert has_element?(view, "#audit-log-row-#{hidden_event.id}", "Hidden Audit")

    view
    |> element("#audit-log-pool-filter button[data-pool-id='']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs")

    view
    |> element("#audit-log-outcome-filter button[data-outcome='success']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?outcome=success")
    assert has_element?(view, "#filters_outcome[value='success']")

    assert has_element?(
             view,
             "#audit-log-outcome-filter [data-role='outcome-filter-trigger']",
             "Success"
           )

    view
    |> element("#audit-log-outcome-filter button[data-outcome='']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs")

    view
    |> element("#audit-log-time-#{operator_event.id}")
    |> render_click()

    assert has_element?(view, "#audit-event-details-title", "Operator account updated")

    view
    |> element("#audit-event-details-close")
    |> render_click()

    refute has_element?(view, "#audit-event-details-title")

    view
    |> element("#audit-log-time-#{operator_event.id}")
    |> render_click()

    assert has_element?(view, "#audit-event-details-title", "Operator account updated")
    assert has_element?(view, "#audit-event-details-sidebar[role='dialog']")
    assert has_element?(view, "#audit-event-details-title", "Operator account updated")
    assert has_element?(view, "#audit-event-detail-summary", "Success")
    refute has_element?(view, "#audit-event-detail-summary", request_id)
    refute has_element?(view, "#audit-event-detail-summary", "Audit Page")
    assert has_element?(view, "#audit-event-detail-metadata", "Safe")
    assert has_element?(view, "#audit-event-detail-metadata", "visible")
    refute render(view) =~ sensitive_marker

    view
    |> element("#audit-event-details-close")
    |> render_click()

    refute has_element?(view, "#audit-event-details-title")

    view
    |> element("#audit-log-filter-form")
    |> render_submit(%{"filters" => %{"pool_id" => pool.id, "outcome" => "failure"}})

    refute render(view) =~ "Request finished"
    refute has_element?(view, "#audit-log-row-#{operator_event.id}")

    view
    |> element("#audit-log-filter-form")
    |> render_submit(%{
      "filters" => %{
        "pool_id" => "",
        "outcome" => "",
        "actor_type" => "",
        "actor" => "",
        "action" => "operator.update",
        "target" => "",
        "date_from" => "",
        "date_to" => ""
      }
    })

    assert has_element?(view, "#audit-log-row-#{operator_event.id}")
    assert render(view) =~ "Operator account updated"
    refute render(view) =~ "Request finished"

    view
    |> element("#audit-log-action-filter button[data-action='auth.login']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?action=auth.login")
    assert has_element?(view, "#filters_action[value='auth.login']")

    assert has_element?(
             view,
             "#audit-log-action-filter [data-role='action-filter-trigger']",
             "Operator signed in"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter [data-role='action-filter-trigger-icon'].text-success"
           )
  end

  test "renders table and drawer timestamps with operator datetime preferences", %{
    conn: conn,
    user: user
  } do
    set_datetime_preferences!(user, datetime_format: "short", timezone: "Europe/Rome")

    assert {:ok, event} =
             Audit.record_user_event(user, %{
               action: "operator.update",
               target_type: "user",
               target_id: user.id,
               details: %{"safe" => "timezone visible"}
             })

    {1, _rows} =
      from(audit in AuditEvent, where: audit.id == ^event.id)
      |> Repo.update_all(set: [occurred_at: ~U[2026-05-27 13:45:06Z]])

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs?target=#{user.id}")

    assert %{datetime_format: "short", timezone: "Europe/Rome"} =
             :sys.get_state(view.pid).socket.assigns.datetime_preferences

    assert has_element?(view, "#admin-audit-logs [data-role='audit-day-break']", "2026-05-27")
    assert has_element?(view, "#audit-log-time-#{event.id}", "15:45")
    refute has_element?(view, "#audit-log-time-#{event.id}", "2026-05-27")
    refute has_element?(view, "#mobile-audit-log-time-#{event.id}")

    view
    |> element("#audit-log-time-#{event.id}")
    |> render_click()

    assert has_element?(view, "#audit-event-details-sidebar", "2026-05-27 15:45")
    refute render(view) =~ "13:45:06 UTC"
  end

  test "invalid filters render validation feedback and keep safe default results", %{conn: conn} do
    {:ok, view, _html} =
      live(
        conn,
        ~p"/admin/audit-logs?outcome=denied&actor_type=robot&action=request.finalized&date_from=not-a-date"
      )

    assert has_element?(view, "#audit-log-filter-errors", "Outcome filter is not supported")
    assert has_element?(view, "#audit-log-filter-errors", "Actor type filter is not supported")
    assert has_element?(view, "#audit-log-filter-errors", "Action filter is not supported")
    assert has_element?(view, "#audit-log-filter-errors", "Date from must be a valid date")
    assert has_element?(view, "li[id^='audit-log-row-'][data-role='audit-prose-event']")
  end

  test "instance settings audit rows and drawer keep metrics and smtp secrets redacted", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    Repo.delete_all(Settings)
    InstanceSettings.reset_cache_for_test()

    on_exit(fn ->
      InstanceSettings.reset_cache_for_test()
    end)

    metrics_token = "audit-metrics-token-#{System.unique_integer([:positive])}"
    smtp_password = "audit-smtp-password-#{System.unique_integer([:positive])}"

    attrs =
      %{
        "smtp" => %{
          "enabled" => true,
          "host" => "smtp.example.com",
          "username" => "mailer",
          "from" => "sender@example.com"
        },
        :current_scope => scope
      }
      |> InstanceSettings.put_metrics_bearer_token(metrics_token)
      |> InstanceSettings.put_smtp_password(smtp_password)

    assert {:ok, updated} =
             InstanceSettings.update_system_settings(InstanceSettings.ensure_singleton!(), attrs)

    event =
      Repo.one!(
        from audit in AuditEvent,
          where: audit.action == "instance_settings.update" and audit.actor_user_id == ^user.id,
          order_by: [desc: audit.occurred_at, desc: audit.id],
          limit: 1
      )

    {:ok, view, html} = live(conn, ~p"/admin/audit-logs")

    assert has_element?(view, "#audit-log-row-#{event.id}", "updated the instance settings")
    refute html =~ metrics_token
    refute html =~ smtp_password

    view
    |> element("#audit-log-time-#{event.id}")
    |> render_click()

    drawer_html = render(view)

    assert has_element?(view, "#audit-event-details-title", "Instance settings updated")
    assert has_element?(view, "#audit-event-detail-metadata", "Credential changes")

    assert has_element?(
             view,
             "#audit-event-detail-metadata",
             updated.metrics.bearer_token_fingerprint
           )

    assert has_element?(view, "#audit-event-detail-metadata", "configured")
    refute drawer_html =~ metrics_token
    refute drawer_html =~ smtp_password
  end

  test "alert audit rows render labels and sanitized channel details", %{
    conn: conn,
    scope: scope
  } do
    raw_endpoint = "https://hooks.example.com/audit/path-secret?token=query-secret"
    signing_secret = "whsec_ui_audit_hidden"

    assert {:ok, channel} =
             Alerts.create_channel(scope, %{
               channel_type: "webhook",
               display_name: "Audit UI webhook",
               state: "active",
               endpoint_url: raw_endpoint,
               webhook_signing_secret: signing_secret,
               metadata: %{"authorization" => "Bearer audit-ui-token"}
             })

    event =
      Repo.one!(
        from audit in AuditEvent,
          where: audit.action == "alert_channel.create" and audit.target_id == ^channel.id,
          order_by: [desc: audit.occurred_at, desc: audit.id],
          limit: 1
      )

    {:ok, view, html} = live(conn, ~p"/admin/audit-logs")

    assert has_element?(view, "#audit-log-row-#{event.id}", "created the alert channel")

    assert has_element?(
             view,
             "#audit-log-action-filter button[data-action='alert_channel.create']",
             "Alert channel created"
           )

    assert has_element?(
             view,
             "#audit-log-action-filter button[data-action='alert_channel.create'] [data-role='action-filter-icon'].text-warning .hero-bell-alert"
           )

    refute html =~ raw_endpoint
    refute html =~ "path-secret"
    refute html =~ "query-secret"
    refute html =~ signing_secret
    refute html =~ "Bearer audit-ui-token"

    view
    |> element("#audit-log-time-#{event.id}")
    |> render_click()

    drawer_html = render(view)

    assert has_element?(view, "#audit-event-details-title", "Alert channel created")
    assert has_element?(view, "#audit-event-detail-summary", "alert_channel")
    assert has_element?(view, "#audit-event-detail-metadata", "Endpoint host")
    assert has_element?(view, "#audit-event-detail-metadata", "hooks.example.com")
    assert has_element?(view, "#audit-event-detail-metadata", "Webhook signing secret configured")
    refute drawer_html =~ raw_endpoint
    refute drawer_html =~ "path-secret"
    refute drawer_html =~ "query-secret"
    refute drawer_html =~ signing_secret
    refute drawer_html =~ "Bearer audit-ui-token"
  end

  test "scoped admins see only currently assigned pool audit rows and never nilified deleted-pool history",
       %{scope: scope} do
    {:ok, assigned_pool} =
      Pools.create_pool(scope, %{slug: "audit-scope-assigned", name: "Audit Scope Assigned"})

    {:ok, hidden_pool} =
      Pools.create_pool(scope, %{slug: "audit-scope-hidden", name: "Audit Scope Hidden"})

    {:ok, delete_pool} =
      Pools.create_pool(scope, %{slug: "audit-scope-delete", name: "Audit Scope Delete"})

    assert {:ok, assigned_event} =
             Audit.record_system_event(%{
               pool_id: assigned_pool.id,
               action: "pool.update",
               target_type: "pool",
               target_id: assigned_pool.id,
               details: %{"safe" => "assigned"}
             })

    assert {:ok, hidden_event} =
             Audit.record_system_event(%{
               pool_id: hidden_pool.id,
               action: "pool.update",
               target_type: "pool",
               target_id: hidden_pool.id,
               details: %{"safe" => "hidden"}
             })

    assert {:ok, global_event} =
             Audit.record_user_event(scope.user, %{
               action: "operator.update",
               target_type: "user",
               target_id: scope.user.id,
               details: %{"safe" => "global"}
             })

    %{conn: admin_conn} =
      assigned_admin_conn(scope, assigned_pool, "audit-scope-admin@example.com")

    {:ok, view, _html} = live(admin_conn, ~p"/admin/audit-logs")

    assert has_element?(view, "#audit-log-row-#{assigned_event.id}", "updated the Pool")
    refute has_element?(view, "#audit-log-row-#{hidden_event.id}")
    refute has_element?(view, "#audit-log-row-#{global_event.id}")
    assert has_element?(view, "#audit-log-pool-filter button[data-pool-id='#{assigned_pool.id}']")
    refute has_element?(view, "#audit-log-pool-filter button[data-pool-id='#{hidden_pool.id}']")

    {:ok, hidden_filter_view, _html} =
      live(admin_conn, ~p"/admin/audit-logs?pool_id=#{hidden_pool.id}&target=#{hidden_pool.id}")

    assert has_element?(
             hidden_filter_view,
             "#audit-log-filter-errors",
             "Pool filter did not match an available Pool"
           )

    refute has_element?(hidden_filter_view, "#audit-log-row-#{hidden_event.id}")

    assert {:ok, archived_pool} = Pools.change_pool_status(scope, assigned_pool, "archived")

    {:ok, revoked_admin_view, _html} = live(admin_conn, ~p"/admin/audit-logs")
    refute has_element?(revoked_admin_view, "#audit-log-row-#{assigned_event.id}")

    refute has_element?(
             revoked_admin_view,
             "#audit-log-pool-filter button[data-pool-id='#{archived_pool.id}']"
           )

    assert {:ok, archived_delete_pool} = Pools.change_pool_status(scope, delete_pool, "archived")

    assert {:ok, _deleted_pool} =
             Pools.delete_archived_pool(scope, archived_delete_pool, archived_delete_pool.slug)

    nilified_event =
      Repo.one!(
        from audit in AuditEvent,
          where: audit.action == "pool.delete" and audit.target_id == ^delete_pool.id,
          order_by: [desc: audit.occurred_at, desc: audit.id],
          limit: 1
      )

    assert is_nil(nilified_event.pool_id)

    {:ok, deleted_filter_view, _html} =
      live(admin_conn, ~p"/admin/audit-logs?target=#{delete_pool.id}")

    refute has_element?(deleted_filter_view, "#audit-log-row-#{nilified_event.id}")

    {:ok, owner_view, _html} =
      live(
        build_conn() |> log_in_user(scope.user, session_token(scope.user)),
        ~p"/admin/audit-logs?target=#{delete_pool.id}"
      )

    assert has_element?(owner_view, "#audit-log-row-#{nilified_event.id}", "deleted the Pool")
  end

  defp set_datetime_preferences!(user, attrs) do
    {1, _rows} =
      from(operator in User, where: operator.id == ^user.id)
      |> Repo.update_all(set: attrs)

    :ok
  end

  defp assigned_admin_conn(scope, pool, email) do
    %{user: admin, temporary_password: temporary_password} =
      operator_fixture(scope, %{
        "email" => email,
        "password_change_required" => "false"
      })

    operator_pool_assignment_fixture(admin, pool, created_by_user_id: scope.user.id)

    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => admin.email, "password" => temporary_password})

    %{conn: log_in_user(build_conn(), admin, token), user: admin}
  end

  test "pages through audit events, preserving filters and pinning the window", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-paging", name: "Audit Paging"})

    events =
      for index <- 1..51 do
        assert {:ok, event} =
                 Audit.record_system_event(%{
                   pool_id: pool.id,
                   action: "pool.update",
                   target_type: "pool",
                   target_id: pool.id,
                   details: %{"seq" => index}
                 })

        event
      end

    [oldest | _rest] = events

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs?pool_id=#{pool.id}")

    # Creating the Pool is itself an audited event, so the total is 51 plus
    # whatever the fixtures wrote — the page count is the assertion, not a
    # hand-counted row total.
    assert has_element?(view, "#audit-log-pagination", "Page 1 of 2")
    assert has_element?(view, "#audit-log-pagination-prev.btn-disabled")
    refute has_element?(view, "#audit-log-row-#{oldest.id}")

    view |> element("#audit-log-pagination-next") |> render_click()

    assert has_element?(view, "#audit-log-pagination", "Page 2 of 2")
    assert has_element?(view, "#audit-log-row-#{oldest.id}")
    assert has_element?(view, "#audit-log-pagination-next.btn-disabled")

    # Stepping back onto page one drops the pin: nothing behind it to hold still.
    view |> element("#audit-log-pagination-prev") |> render_click()

    assert has_element?(view, "#audit-log-pagination", "Page 1 of 2")
    refute has_element?(view, "#audit-log-row-#{oldest.id}")
  end

  test "a page past the end of the audit result set lands on the last page with rows", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-range", name: "Audit Range"})

    assert {:ok, event} =
             Audit.record_system_event(%{
               pool_id: pool.id,
               action: "pool.update",
               target_type: "pool",
               target_id: pool.id,
               details: %{"only" => true}
             })

    assert {:error, {:live_redirect, %{to: corrected}}} =
             live(conn, ~p"/admin/audit-logs?pool_id=#{pool.id}&page=99")

    refute corrected =~ "page="

    {:ok, view, _html} = live(conn, corrected)

    assert has_element?(view, "#audit-log-row-#{event.id}")
    assert has_element?(view, "#audit-log-pagination")
  end

  test "an out-of-range audit page number is clamped instead of raising", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-clamp", name: "Audit Clamp"})

    assert {:ok, event} =
             Audit.record_system_event(%{
               pool_id: pool.id,
               action: "pool.update",
               target_type: "pool",
               target_id: pool.id,
               details: %{"only" => true}
             })

    assert {:error, {:live_redirect, %{to: corrected}}} =
             live(conn, ~p"/admin/audit-logs?pool_id=#{pool.id}&page=200000000000000000")

    {:ok, view, _html} = live(conn, corrected)

    assert has_element?(view, "#audit-log-row-#{event.id}")
  end

  test "an unpinned page number never hides the rows between it and the head", %{
    conn: conn,
    scope: scope
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-unpinned", name: "Audit Unpinned"})

    events =
      for index <- 1..120 do
        assert {:ok, event} =
                 Audit.record_system_event(%{
                   pool_id: pool.id,
                   action: "pool.update",
                   target_type: "pool",
                   target_id: pool.id,
                   details: %{"seq" => index}
                 })

        event
      end

    # Pinning this page in place would bound the list at the head of page two
    # and then apply the same offset again, landing on rows 101+ and reporting
    # "Page 2 of 2" — with everything between silently absent from both pages.
    assert {:error, {:live_redirect, %{to: corrected}}} =
             live(conn, ~p"/admin/audit-logs?pool_id=#{pool.id}&page=2")

    refute corrected =~ "page="
    refute corrected =~ "as_of"

    {:ok, view, _html} = live(conn, corrected)

    assert has_element?(view, "#audit-log-pagination", "Page 1 of 3")

    # Walking forward from the live first page reaches every record, because
    # each link carries the window it was counted from.
    seen =
      Enum.reduce(1..3, MapSet.new(), fn page, seen ->
        if page > 1, do: view |> element("#audit-log-pagination-next") |> render_click()

        Enum.reduce(events, seen, fn event, acc ->
          if has_element?(view, "#audit-log-row-#{event.id}"),
            do: MapSet.put(acc, event.id),
            else: acc
        end)
      end)

    missing = Enum.reject(events, &MapSet.member?(seen, &1.id))

    assert missing == [],
           "#{length(missing)} audit events were reachable on no page at all"
  end

  test "provider credits policy audit entries expose safe changes and filterable entities", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "audit-provider-credits", name: "Audit Provider Credits"})
    %{identity: identity} = upstream_assignment_fixture(pool, %{account_label: "Audited credit account"})
    sensitive_marker = "audit-provider-credit-secret-do-not-render"
    action = "upstream_account.provider_credits_policy_update"

    assert {:ok, event} =
             Audit.record_user_event(user, %{
               pool_id: pool.id,
               action: action,
               target_type: "upstream_identity",
               target_id: identity.id,
               details: %{
                 "label" => identity.account_label,
                 "previous_allow_provider_credits" => true,
                 "allow_provider_credits" => false,
                 "access_token" => sensitive_marker
               }
             })

    {:ok, view, html} = live(conn, ~p"/admin/audit-logs")
    row = "#audit-log-row-#{event.id}"

    assert has_element?(view, "#{row} [data-role='audit-prose-actor']", user.email)
    assert has_element?(view, "#{row} [data-role='audit-prose-named-target']", identity.account_label)
    assert has_element?(view, "#{row} [data-role='audit-prose-pool']", pool.name)
    refute html =~ sensitive_marker

    view
    |> element("#audit-log-action-filter button[data-action='#{action}']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?action=#{action}")
    assert has_element?(view, "#filters_action[value='#{action}']")
    assert render(view) |> LazyHTML.from_fragment() |> LazyHTML.query("[id^='audit-log-row-']") |> Enum.count() == 1
    assert has_element?(view, row)

    view |> element("#{row} [data-role='audit-prose-actor']") |> render_click()
    assert_patch(view)
    assert has_element?(view, "#filters_actor[value='#{user.email}']")

    view |> element("#{row} [data-role='audit-prose-pool']") |> render_click()
    assert_patch(view)
    assert has_element?(view, "#filters_pool_id[value='#{pool.id}']")
    assert has_element?(view, row)

    view |> element("#audit-log-time-#{event.id}") |> render_click()
    assert has_element?(view, "#audit-event-details-sidebar[role='dialog']")
    assert has_element?(view, "#audit-event-detail-summary", action)

    drawer_html = view |> element("#audit-event-details-sidebar") |> render()

    detail_values =
      drawer_html
      |> LazyHTML.from_fragment()
      |> LazyHTML.query("#audit-event-detail-metadata dl > div")
      |> Map.new(fn detail ->
        label = detail |> LazyHTML.query("dt") |> LazyHTML.text() |> String.trim()
        value = detail |> LazyHTML.query("dd") |> LazyHTML.text() |> String.trim()
        {label, value}
      end)

    assert detail_values["Previous allow provider credits"] == "true"
    assert detail_values["Allow provider credits"] == "false"
    refute drawer_html =~ sensitive_marker
  end

  test "API key, alert rule and alert channel events name their target", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "named-targets", name: "Named Targets"})
    {:ok, %{api_key: api_key}} = Access.create_api_key(scope, pool, %{display_name: "Night build"})
    {:deleting, _api_key} = KeyDeletion.schedule(scope, api_key)
    {:ok, _rule} = Alerts.create_rule(scope, %{pool_id: pool.id, scope_type: "pool", rule_kind: "pool_no_usable_assignments", display_name: "Empty Pool", severity: "critical", cooldown_minutes: 30})
    {:ok, _channel} = Alerts.create_channel(scope, %{channel_type: "email", display_name: "On call", state: "active", email_to: "on-call@example.com"})

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    for {action, name} <- [
          {"api_key.create", "Night build"},
          {"api_key.revoke", "Night build"},
          {"api_key.delete_requested", "Night build"},
          {"alert_rule.create", "Empty Pool"},
          {"alert_channel.create", "On call"}
        ] do
      event = Repo.one!(from audit in AuditEvent, where: audit.action == ^action)
      assert has_element?(view, "#audit-log-row-#{event.id} [data-role='audit-prose-named-target']", name), "#{action} must name #{name}"
    end
  end

  test "the details call the id of a Pool its target, not a request", %{conn: conn, scope: scope} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "target-id", name: "Target Id"})
    event = Repo.one!(from audit in AuditEvent, where: audit.action == "pool.create" and audit.target_id == ^pool.id)

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")
    view |> element("#audit-log-time-#{event.id}") |> render_click()

    assert has_element?(view, "#audit-event-detail-summary dt", "Target id")
    assert has_element?(view, "#audit-event-detail-summary dd", pool.id)
    refute has_element?(view, "#audit-event-detail-summary dt", "Request")
  end

  test "the details link to the operators only for an owner, who can open them", %{conn: conn, scope: scope, user: user} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "operator-link", name: "Operator Link"})
    event = Repo.one!(from audit in AuditEvent, where: audit.action == "pool.create" and audit.target_id == ^pool.id)
    assert event.actor_user_id == user.id
    %{conn: admin_conn} = assigned_admin_conn(scope, pool, "audit-operator-link@example.com")

    for {viewer_conn, linked?} <- [{conn, true}, {admin_conn, false}] do
      {:ok, view, _html} = live(viewer_conn, ~p"/admin/audit-logs")
      view |> element("#audit-log-time-#{event.id}") |> render_click()
      assert has_element?(view, "#audit-event-detail-links a[href='/admin/operators']") == linked?
    end
  end

  test "the request to delete a Pool keeps naming it once the Pool is gone", %{conn: conn, scope: scope, user: user} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "gone-pool", name: "Gone Pool"})
    {:ok, archived} = Pools.change_pool_status(scope, pool, "archived")
    {:deleting, _pool} = PoolDeletion.schedule(user, archived)
    Repo.delete!(Repo.get!(Pool, pool.id))

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    event = Repo.one!(from audit in AuditEvent, where: audit.action == "pool.delete_requested")
    assert has_element?(view, "#audit-log-row-#{event.id} [data-role='audit-prose-pool']", "Gone Pool")
  end

  test "prose entities drive the page filters", %{conn: conn, scope: scope, user: user} do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "prose-pool", name: "Prose Pool"})

    assert {:ok, _settings} =
             Pools.update_routing_settings(scope, pool, %{"routing_strategy" => "quota_first"})

    assert %{items: [pool_event]} =
             Audit.list_events(pool, filters: [action: "pool.routing_update"])

    assert {:ok, operator_event} =
             Audit.record_user_event(user, %{
               action: "operator.update",
               target_type: "user",
               target_id: user.id,
               details: %{}
             })

    assert {:ok, failed_event} =
             Audit.record_user_event(user, %{
               action: "upstream_account.refresh_enqueue",
               target_type: "upstream_identity",
               target_id: Ecto.UUID.generate(),
               outcome: "failure",
               details: %{"label" => "codex-prose", "reason" => "reauth required"}
             })

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    assert has_element?(view, "#audit-log-row-#{failed_event.id}", "codex-prose")
    assert has_element?(view, "#audit-log-row-#{failed_event.id}", "reauth required")

    view
    |> element("#audit-log-row-#{operator_event.id} [data-role='audit-prose-actor']")
    |> render_click()

    assert_patch(view)
    assert has_element?(view, "#audit-log-filter-form input[value='#{user.email}']")

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    view
    |> element("#audit-log-row-#{pool_event.id} [data-role='audit-prose-pool']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?pool_id=#{pool.id}")
    assert has_element?(view, "#filters_pool_id[value='#{pool.id}']")

    view
    |> element("#audit-log-row-#{pool_event.id} [data-role='audit-prose-family']")
    |> render_click()

    assert_patch(view)
    assert has_element?(view, "#filters_action[value='pool.routing_update']")

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    view
    |> element("#audit-log-row-#{failed_event.id} [data-role='audit-prose-failure']")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?outcome=failure")
    assert has_element?(view, "#filters_outcome[value='failure']")
    assert has_element?(view, "#audit-log-row-#{failed_event.id}")
    refute has_element?(view, "#audit-log-row-#{operator_event.id}")
  end

  test "derived detail clauses enrich the prose without a schema change", %{
    conn: conn,
    scope: scope,
    user: user
  } do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "clause-pool", name: "Clause Pool"})

    assert {:ok, role_kept_event} =
             Audit.record_user_event(user, %{
               action: "operator.update",
               target_type: "user",
               target_id: user.id,
               details: %{"previous_role" => nil, "role" => "instance_admin"}
             })

    assert {:ok, role_change_event} =
             Audit.record_user_event(user, %{
               action: "operator.update",
               target_type: "user",
               target_id: user.id,
               details: %{"previous_role" => "instance_admin", "role" => "instance_owner"}
             })

    assert {:ok, invite_event} =
             Audit.record_user_event(user, %{
               action: "invite.create",
               pool_id: pool.id,
               target_type: "invite",
               target_id: Ecto.UUID.generate(),
               details: %{"invited_email" => "guest@example.com"}
             })

    assert {:ok, status_event} =
             Audit.record_user_event(user, %{
               action: "pool.status_update",
               pool_id: pool.id,
               target_type: "pool",
               target_id: pool.id,
               details: %{"status" => "paused"}
             })

    assert {:ok, keyed_event} =
             Audit.record_user_event(user, %{
               action: "api_key.create",
               pool_id: pool.id,
               target_type: "api_key",
               target_id: Ecto.UUID.generate(),
               details: %{"label" => "clause-key"}
             })

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    # A role move reads with the Operators-page label; an update that kept the
    # role (previous nil) stays silent.
    assert has_element?(
             view,
             "#audit-log-row-#{role_change_event.id} [data-role='audit-prose-role-tail']",
             "Instance owner"
           )

    refute has_element?(
             view,
             "#audit-log-row-#{role_kept_event.id} [data-role='audit-prose-role-tail']"
           )

    assert has_element?(
             view,
             "#audit-log-row-#{invite_event.id} [data-role='audit-prose-invited-email']",
             "guest@example.com"
           )

    assert has_element?(
             view,
             "#audit-log-row-#{status_event.id} [data-role='audit-prose-detail-tail']",
             "paused"
           )

    # A labeled record belonging to a Pool says so, and the Pool still acts on
    # the page filter.
    assert has_element?(
             view,
             "#audit-log-row-#{keyed_event.id} [data-role='audit-prose-in-pool']",
             "Clause Pool"
           )

    view
    |> element("#audit-log-row-#{keyed_event.id} [data-role='audit-prose-in-pool'] button")
    |> render_click()

    assert_patch(view, ~p"/admin/audit-logs?pool_id=#{pool.id}")
    assert has_element?(view, "#filters_pool_id[value='#{pool.id}']")

    # The trailing chevron opens the same drawer as the timestamp.
    view
    |> element("#audit-log-details-#{keyed_event.id}")
    |> render_click()

    assert has_element?(view, "#audit-event-details-close")
    assert has_element?(view, "#audit-event-detail-metadata", "clause-key")
  end

  defp session_token(user) do
    assert {:ok, %{token: token}} =
             Accounts.login_user(%{"email" => user.email, "password" => valid_user_password()})

    token
  end
end
