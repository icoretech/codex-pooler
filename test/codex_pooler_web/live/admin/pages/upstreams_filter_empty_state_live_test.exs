defmodule CodexPoolerWeb.Admin.UpstreamsFilterEmptyStateLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  setup :register_and_log_in_user

  test "a filter without a match says so and leads back to every account", %{conn: conn} do
    %{identity: identity} = upstream_assignment_fixture(pool_fixture(), %{account_label: "Reachable account"})
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")

    view |> element("#upstream-filter-form") |> render_change(%{"filters" => %{"query" => "no such account", "status" => ""}})
    view |> element("#upstream-status-filter [data-status='paused']") |> render_click()

    refute has_element?(view, "#upstream-account-#{identity.id}")
    assert has_element?(view, "#upstream-account-empty-state", "No upstream accounts match the current filters.")
    refute has_element?(view, "#upstream-account-empty-state", "Import upstream auth.json")

    view |> element("#upstream-empty-clear-filters") |> render_click()

    assert_patch(view, ~p"/admin/upstreams")
    assert has_element?(view, "#upstream-account-#{identity.id}", "Reachable account")
    refute has_element?(view, "#upstream-account-empty-state")
  end
end
