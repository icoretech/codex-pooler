defmodule CodexPoolerWeb.Admin.AlertsLiveIncidentUpdatesTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Alerts

  # Detection budget only: the green path ends on the first render that shows
  # the change.
  @update_detection_timeout_ms 15_000

  setup :register_and_log_in_user

  setup do
    pool = pool_fixture()
    %{rule: alert_rule_fixture(pool), pool: pool}
  end

  test "the open incident list shows an incident when it opens and when it resolves", %{conn: conn, pool: pool, rule: rule} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")
    assert has_element?(view, "#alerts-incidents-empty-state")

    incident = record_incident!(pool, rule)
    assert_eventually(view, "#alert-incident-resolve-#{incident.id}")

    assert {:ok, _resolved} = Alerts.clear_incident_condition(incident.dedupe_key)
    assert_eventually(view, "#alert-incident-#{incident.id}-actions-resolved")
  end

  test "an update keeps the filters of the address bar", %{conn: conn, pool: pool, rule: rule} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents&state=resolved")
    shown = record_incident!(pool, rule)
    assert {:ok, _resolved} = Alerts.clear_incident_condition(shown.dedupe_key)
    open = record_incident!(pool, rule)

    assert_eventually(view, "#alert-incident-#{shown.id}")
    refute has_element?(view, "#alert-incident-#{open.id}")
  end

  test "paused live updates hold the incident list until they are resumed", %{conn: conn, pool: pool, rule: rule} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")
    render_hook(view, "set_live_updates", %{"paused" => true})

    incident = record_incident!(pool, rule)
    await(view, fn -> :sys.get_state(view.pid).socket.assigns.live_updates_page_held? end)
    refute has_element?(view, "#alert-incident-#{incident.id}")

    render_hook(view, "set_live_updates", %{"paused" => false})
    assert_eventually(view, "#alert-incident-#{incident.id}")
  end

  defp record_incident!(pool, rule) do
    assert {:ok, incident} =
             Alerts.record_incident_match(%{
               dedupe_key: "alerts:v1:list-update:#{System.unique_integer([:positive])}",
               scope_type: "pool",
               rule_kind: rule.rule_kind,
               severity: "critical",
               pool_id: pool.id,
               matched_at: DateTime.utc_now(),
               targets: [%{rule_id: rule.id, pool_id: pool.id}]
             })

    incident
  end

  defp assert_eventually(view, selector), do: await(view, fn -> has_element?(view, selector) end)

  defp await(view, predicate, deadline \\ System.monotonic_time(:millisecond) + @update_detection_timeout_ms) do
    cond do
      predicate.() ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk("the incident list was not updated: #{view |> element("#alerts-incidents-section") |> render()}")

      true ->
        receive do
        after
          10 -> await(view, predicate, deadline)
        end
    end
  end
end
