defmodule CodexPoolerWeb.Admin.AlertsLiveIncidentPagingTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Alerts

  # Detection budget only: the green path ends on the first render that shows
  # the change.
  @update_detection_timeout_ms 15_000

  @pager "#alerts-incidents-pagination"
  @next "#alerts-incidents-pagination-next"
  @previous "#alerts-incidents-pagination-prev"

  setup :register_and_log_in_user

  setup do
    %{pool: pool_fixture()}
  end

  test "older incidents are on the next pages and the address names the page", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 101)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert shown_ids(view) == ids(incidents, 0..49)
    assert has_element?(view, @pager, "Page 1 of 3")
    assert has_element?(view, "#{@pager}-range", "1-50 of 101")
    assert has_element?(view, "#{@previous}[aria-disabled='true']")
    assert has_element?(view, "#alerts-incidents-list", "101 incidents")
    refute has_element?(view, "#alerts-incidents-list", "Recent alert incidents")

    view |> element(@next) |> render_click()
    assert_patch(view, ~p"/admin/alerts?page=2&tab=incidents")
    assert shown_ids(view) == ids(incidents, 50..99)

    view |> element(@next) |> render_click()
    assert_patch(view, ~p"/admin/alerts?page=3&tab=incidents")
    assert shown_ids(view) == ids(incidents, 100..100)
    assert has_element?(view, "#{@next}[aria-disabled='true']")

    view |> element(@previous) |> render_click()
    assert_patch(view, ~p"/admin/alerts?page=2&tab=incidents")

    view |> element(@previous) |> render_click()
    assert_patch(view, ~p"/admin/alerts?tab=incidents")
    assert shown_ids(view) == ids(incidents, 0..49)
  end

  test "a list that fits on one page has no pager", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 50)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents")

    assert shown_ids(view) == ids(incidents, 0..49)
    refute has_element?(view, @pager)
  end

  test "paging keeps the filters and choosing another filter starts on the first page", %{conn: conn, pool: pool} do
    warnings = incidents!(pool, 60, severity: "warning")
    criticals = incidents!(pool, 60, severity: "critical")

    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents&severity=warning")
    view |> element(@next) |> render_click()
    assert_patch(view, ~p"/admin/alerts?page=2&severity=warning&tab=incidents")
    assert shown_ids(view) == ids(warnings, 50..59)

    view |> element("#alerts-incident-severity-filter button[data-filter-value='critical']") |> render_click()
    assert_patch(view, ~p"/admin/alerts?severity=critical&tab=incidents")
    assert shown_ids(view) == ids(criticals, 0..49)

    view |> element(@next) |> render_click()
    assert_patch(view, ~p"/admin/alerts?page=2&severity=critical&tab=incidents")
    view |> element("#alerts-incident-pool-filter button[phx-value-pool-id='#{pool.id}']") |> render_click()
    assert_patch(view, ~p"/admin/alerts?#{%{"pool_id" => pool.id, "severity" => "critical", "tab" => "incidents"}}")

    view |> element(@next) |> render_click()
    assert_patch(view, ~p"/admin/alerts?#{%{"page" => 2, "pool_id" => pool.id, "severity" => "critical", "tab" => "incidents"}}")
    view |> element("#alerts-incidents-filter-form") |> render_submit()
    assert_patch(view, ~p"/admin/alerts?#{%{"pool_id" => pool.id, "severity" => "critical", "tab" => "incidents"}}")
  end

  test "a page past the end lands on the last page and keeps the filters", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 51)

    for page <- ["3", "99", "200000000000000000"] do
      assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/admin/alerts?#{%{"tab" => "incidents", "state" => "open", "page" => page}}")
      assert to == ~p"/admin/alerts?page=2&state=open&tab=incidents"

      {:ok, view, _html} = live(conn, to)
      assert shown_ids(view) == ids(incidents, 50..50)
    end

    assert {:error, {:live_redirect, %{to: to}}} = live(conn, ~p"/admin/alerts?tab=incidents&state=resolved&page=2")
    assert to == ~p"/admin/alerts?state=resolved&tab=incidents"
  end

  test "a page that is not a number shows the first page", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 51)

    for query <- ["page=abc", "page=0", "page=-2", "page=2x", "page[]=2"] do
      {:ok, view, _html} = live(conn, "/admin/alerts?tab=incidents&" <> query)
      assert shown_ids(view) == ids(incidents, 0..49)
    end
  end

  test "a page number does not move the other tabs", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=channels&page=9")
    assert has_element?(view, "#alerts-tab-channels[aria-selected='true']")
  end

  test "an incident opened from a notification is shown without a pager and leads back to the first page", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 51)
    oldest = List.last(incidents)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?#{%{"tab" => "incidents", "incident_id" => oldest.id}}")

    assert shown_ids(view) == [oldest.id]
    refute has_element?(view, @pager)

    view |> element("#alerts-incidents-show-all") |> render_click()
    assert_patch(view, ~p"/admin/alerts?tab=incidents")
    assert shown_ids(view) == ids(incidents, 0..49)
    assert has_element?(view, @pager)
  end

  test "an update refreshes the page being read and leaves it only when it is gone", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 52)
    [first, second] = Enum.take(incidents, -2)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents&state=open&page=2")
    assert shown_ids(view) == [first.id, second.id]

    assert {:ok, _resolved} = Alerts.clear_incident_condition(first.dedupe_key)
    await(view, fn -> shown_ids(view) == [second.id] end)
    assert has_element?(view, @pager, "Page 2 of 2")

    assert {:ok, _resolved} = Alerts.clear_incident_condition(second.dedupe_key)
    await(view, fn -> shown_ids(view) == ids(incidents, 0..49) end)
    assert_patch(view, ~p"/admin/alerts?state=open&tab=incidents")
    refute has_element?(view, @pager)
  end

  test "resolving the only incident of the last page confirms it and shows the page before", %{conn: conn, pool: pool} do
    incidents = incidents!(pool, 51)
    last = List.last(incidents)
    {:ok, view, _html} = live(conn, ~p"/admin/alerts?tab=incidents&state=open&page=2")

    view |> element("#alert-incident-resolve-#{last.id}") |> render_click()

    assert_patch(view, ~p"/admin/alerts?state=open&tab=incidents")
    assert has_element?(view, "#flash-info", "Alert incident resolved")
    assert shown_ids(view) == ids(incidents, 0..49)
  end

  # Newest first, one second apart, the way the list orders them.
  defp incidents!(pool, count, attrs \\ []) do
    rule = alert_rule_fixture(pool)
    observed_at = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    for index <- 1..count do
      incident = alert_incident_fixture([pool: pool, last_seen_at: DateTime.add(observed_at, -index)] ++ attrs)
      alert_incident_target_fixture(incident, rule, pool)
      incident
    end
  end

  defp ids(incidents, range), do: incidents |> Enum.slice(range) |> Enum.map(& &1.id)

  defp shown_ids(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("[data-role='alert-incident-row']")
    |> LazyHTML.attribute("id")
    |> Enum.map(&String.replace_prefix(&1, "alert-incident-", ""))
  end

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
