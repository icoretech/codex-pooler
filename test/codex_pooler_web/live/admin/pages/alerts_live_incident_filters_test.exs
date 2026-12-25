defmodule CodexPoolerWeb.Admin.AlertsLiveIncidentFiltersTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  setup do
    pool = pool_fixture()
    rule = alert_rule_fixture(pool)

    [critical, warning] =
      for severity <- ["critical", "warning"] do
        incident = alert_incident_fixture(pool: pool, severity: severity)
        alert_incident_target_fixture(incident, rule, pool)
        incident
      end

    %{critical: critical, warning: warning}
  end

  # A bookmark can name a rule or channel that was deleted since. The list then
  # stays empty instead of showing incidents the address did not ask for, so the
  # page must not say that it ignored the filter.
  test "a filter that is not available says why the list is empty and leads to the incidents", %{conn: conn, critical: critical, warning: warning} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?#{%{"tab" => "incidents", "rule_id" => Ecto.UUID.generate()}}")

    assert has_element?(view, "#alerts-incidents-empty-state")
    assert has_element?(view, "#alerts-incidents-filter-errors", "No incidents are shown because a filter is not available")
    assert has_element?(view, "#alerts-incidents-filter-error-rule_id", "Rule filter is not available")

    view |> element("#alerts-incidents-show-all") |> render_click()

    assert_patch(view, ~p"/admin/alerts?tab=incidents")
    refute has_element?(view, "#alerts-incidents-filter-errors")
    assert has_element?(view, "#alert-incident-#{critical.id}")
    assert has_element?(view, "#alert-incident-#{warning.id}")
  end

  test "an incident opened from the bell says it is shown alone and leads back to the others", %{conn: conn, critical: critical, warning: warning} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?#{%{"tab" => "incidents", "incident_id" => critical.id}}")

    assert has_element?(view, "#alert-incident-#{critical.id}")
    refute has_element?(view, "#alert-incident-#{warning.id}")

    view |> element("#alerts-incidents-show-all") |> render_click()

    assert_patch(view, ~p"/admin/alerts?tab=incidents")
    refute has_element?(view, "#alerts-incidents-show-all")
    assert has_element?(view, "#alert-incident-#{critical.id}")
    assert has_element?(view, "#alert-incident-#{warning.id}")
  end

  test "choosing a filter while one incident is shown filters all incidents", %{conn: conn, critical: critical, warning: warning} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?#{%{"tab" => "incidents", "incident_id" => critical.id}}")

    view |> element("#alerts-incident-severity-filter button[data-filter-value='warning']") |> render_click()

    assert_patch(view, ~p"/admin/alerts?severity=warning&tab=incidents")
    refute has_element?(view, "#alert-incident-#{critical.id}")
    assert has_element?(view, "#alert-incident-#{warning.id}")
  end
end
