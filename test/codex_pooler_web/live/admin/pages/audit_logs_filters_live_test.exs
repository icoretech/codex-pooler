defmodule CodexPoolerWeb.Admin.AuditLogsFiltersLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.AccountsFixtures
  import Ecto.Query
  import Phoenix.LiveViewTest

  alias CodexPooler.Audit
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Repo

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

  test "clicking an operator shows the events about that operator", %{conn: conn, scope: scope, user: owner} do
    %{user: operator} = operator_fixture(scope, %{"email" => unique_user_email()})
    # Not every event about an operator records the email it is shown under.
    password_change = audit_event!(operator, %{action: "auth.password_change", target_type: "user", target_id: operator.id})
    created = Repo.one!(from event in AuditEvent, where: event.action == "operator.create" and event.target_id == ^operator.id)
    other = audit_event!(owner, %{action: "operator.update", target_type: "user", target_id: owner.id, details: %{email: owner.email}})
    signed_in = audit_event!(operator, %{action: "auth.login", target_type: "session", details: %{email: operator.email}})

    {:ok, view, _html} = live(conn, ~p"/admin/audit-logs")
    view |> element("#audit-log-row-#{created.id} [data-role='audit-prose-target']", operator.email) |> render_click()

    assert_patch(view)
    assert has_element?(view, "#filters_target[value='#{operator.email}']")
    assert has_element?(view, "#audit-log-row-#{created.id}")
    assert has_element?(view, "#audit-log-row-#{password_change.id}")
    refute has_element?(view, "#audit-log-row-#{other.id}")
    refute has_element?(view, "#audit-log-row-#{signed_in.id}")
  end

  defp audit_event!(user, attrs) do
    {:ok, event} = Audit.record_user_event(user, Map.merge(%{action: "pool.update", target_id: Ecto.UUID.generate(), details: %{}}, attrs))
    event
  end
end
