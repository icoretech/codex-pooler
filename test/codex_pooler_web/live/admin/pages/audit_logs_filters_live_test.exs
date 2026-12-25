defmodule CodexPoolerWeb.Admin.AuditLogsFiltersLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias CodexPooler.Audit

  setup :register_and_log_in_user

  # The form has no submit button and two text inputs, so a browser never
  # submits it: a typed value and a picked date only arrive as a change.
  test "advanced filters apply as they change", %{conn: conn, user: user} do
    matching = audit_event!(user, %{target_type: "invite", occurred_at: ~U[2026-05-10 12:00:00.000000Z]})
    other = audit_event!(user, %{target_type: "pool", occurred_at: ~U[2026-05-20 12:00:00.000000Z]})
    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")

    view |> form("#audit-log-filter-form", filters: %{target: "invite"}) |> render_change()
    assert_patch(view, ~p"/admin/audit-logs?target=invite")
    assert has_element?(view, "#audit-log-row-#{matching.id}")
    refute has_element?(view, "#audit-log-row-#{other.id}")

    view |> form("#audit-log-filter-form", filters: %{target: "", actor: "nobody@example.com"}) |> render_change()
    assert_patch(view, ~p"/admin/audit-logs?actor=nobody%40example.com")
    refute has_element?(view, "#audit-log-row-#{matching.id}")

    view |> form("#audit-log-filter-form", filters: %{actor: "", actor_type: "system"}) |> render_change()
    assert_patch(view, ~p"/admin/audit-logs?actor_type=system")
    refute has_element?(view, "#audit-log-row-#{matching.id}")

    view |> element("#audit-log-filter-form") |> render_change(%{"filters" => %{"actor_type" => "", "date_from" => "2026-05-09", "date_to" => "2026-05-11"}})
    assert_patch(view, ~p"/admin/audit-logs?date_from=2026-05-09&date_to=2026-05-11")
    assert has_element?(view, "#audit-log-row-#{matching.id}")
    refute has_element?(view, "#audit-log-row-#{other.id}")

    # A typed value waits for a pause instead of searching at every key.
    for field <- ~w(actor target), do: assert(has_element?(view, "#filters_#{field}[phx-debounce]"))
  end

  defp audit_event!(user, attrs) do
    {:ok, event} = Audit.record_user_event(user, Map.merge(%{action: "pool.update", target_id: Ecto.UUID.generate(), details: %{}}, attrs))
    event
  end
end
