defmodule CodexPoolerWeb.Admin.UpstreamRelinkLinkTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.AccountsFixtures, only: [operator_fixture: 2, valid_user_password: 0]
  import CodexPooler.PoolerFixtures

  alias CodexPooler.{Accounts, Pools}
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Schemas.{OAuthFlow, PoolUpstreamAssignment}

  setup :register_and_log_in_user

  test "a signed-out operator follows the recovery link through login and explicitly starts the flow", %{user: user} do
    %{identity: identity} = upstream_assignment_fixture(pool_fixture(), %{identity_status: "reauth_required", account_label: "Sample recovery"})
    path = ~p"/admin/upstreams/#{identity.id}?action=relink"
    anonymous = get(build_conn(), path)
    assert redirected_to(anonymous) == ~p"/login"
    assert get_session(anonymous, :user_return_to) == path
    refute Repo.get_by(OAuthFlow, upstream_identity_id: identity.id)

    authenticated = anonymous |> recycle() |> post(~p"/login", %{"user" => %{"email" => user.email, "password" => valid_user_password()}})
    assert redirected_to(authenticated) == path
    {:ok, view, _html} = authenticated |> recycle() |> live(path)
    assert has_element?(view, "#oauth-relink-dialog[phx-hook='OAuthRelinkDialog'][aria-labelledby='oauth-relink-dialog-title'][data-return-focus='cockpit-oauth-relink-upstream-account-#{identity.id}']")
    assert has_element?(view, "#oauth-relink-dialog-title[autofocus]", "Relink Sample recovery")
    assert has_element?(view, "#oauth-relink-dialog-panel[phx-hook='Phoenix.FocusWrap']")
    assert has_element?(view, "#oauth-relink-cancel[data-role='dialog-dismiss'][phx-click='cancel_oauth_relink']")
    assert has_element?(view, "#oauth-relink-browser-start")
    assert has_element?(view, "#oauth-relink-device-start")
    refute Repo.get_by(OAuthFlow, upstream_identity_id: identity.id)

    view |> element("#oauth-relink-browser-start") |> render_click()
    assert has_element?(view, "#oauth-relink-authorization-url")
    assert %OAuthFlow{purpose: "relink", flow_kind: "browser", status: "pending"} = Repo.get_by!(OAuthFlow, upstream_identity_id: identity.id)
  end

  test "a recovered account ignores a stale link and a recovered open chooser cannot start a flow", %{conn: conn} do
    %{identity: identity} = upstream_assignment_fixture(pool_fixture(), %{identity_status: "reauth_required"})
    path = ~p"/admin/upstreams/#{identity.id}?action=relink"
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#oauth-relink-dialog")
    Repo.update!(Ecto.Changeset.change(identity, status: "active"))
    view |> element("#oauth-relink-browser-start") |> render_click()
    refute has_element?(view, "#oauth-relink-dialog")
    {:ok, stale, _html} = live(conn, path)
    refute has_element?(stale, "#oauth-relink-dialog")
    assert has_element?(stale, "#flash-info", "This account no longer requires reauthentication.")
    refute Repo.get_by(OAuthFlow, upstream_identity_id: identity.id)
  end

  test "shared-account recovery requires access to every served Pool, including after landing", %{scope: scope} do
    first = pool_fixture()
    second = pool_fixture()
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(first, %{identity_status: "reauth_required"})

    assign_to_pool!(assignment, second)

    %{user: operator} = operator_fixture(scope, %{"role" => "instance_admin", "password_change_required" => "false"})
    {:ok, %{token: token}} = Accounts.login_user(%{"email" => operator.email, "password" => valid_user_password()})
    conn = build_conn() |> log_in_user(operator, token)
    path = ~p"/admin/upstreams/#{identity.id}?action=relink"
    assert {:error, {:redirect, %{to: "/admin/upstreams"}}} = live(conn, path)

    operator_pool_assignment_fixture(operator, first, created_by_user_id: scope.user.id)
    {:ok, partial, _html} = live(conn, path)
    refute has_element?(partial, "#oauth-relink-dialog")
    refute has_element?(partial, "#upstream-cockpit-reconciliation-recovery")
    {:ok, list, _html} = live(conn, ~p"/admin/upstreams")
    refute has_element?(list, "#upstream-account-#{identity.id}-reconciliation-recovery")

    operator_pool_assignment_fixture(operator, second, created_by_user_id: scope.user.id)
    {:ok, view, _html} = live(conn, path)
    assert has_element?(view, "#oauth-relink-dialog")
    assert {:ok, _operator} = Accounts.update_operator(scope, operator, %{"pool_ids" => [first.id]})
    render_async(view)
    assert has_element?(view, "#flash-info", "Your Pool access changed")
    refute has_element?(view, "#oauth-relink-dialog")
    render_click(view, "start_oauth_relink_browser")
    refute Repo.get_by(OAuthFlow, upstream_identity_id: identity.id)
  end

  test "an owner cannot relink a shared account while one of its Pools is disabled", %{conn: conn, scope: scope} do
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool_fixture(), %{identity_status: "reauth_required"})
    second = pool_fixture()
    assign_to_pool!(assignment, second)
    assert {:ok, _pool} = Pools.update_pool(scope, second, %{status: "disabled"})

    {:ok, view, _html} = live(conn, ~p"/admin/upstreams/#{identity.id}?action=relink")
    refute has_element?(view, "#oauth-relink-dialog")
    refute has_element?(view, "#upstream-cockpit-reconciliation-recovery")
    refute Repo.get_by(OAuthFlow, upstream_identity_id: identity.id)
  end

  defp assign_to_pool!(assignment, pool) do
    %PoolUpstreamAssignment{}
    |> PoolUpstreamAssignment.changeset(%{pool_id: pool.id, assignment_label: "Second assignment", metadata: %{}, upstream_identity_id: assignment.upstream_identity_id, status: assignment.status, health_status: assignment.health_status, eligibility_status: assignment.eligibility_status, created_at: assignment.created_at, updated_at: assignment.updated_at})
    |> Repo.insert!()
  end
end
