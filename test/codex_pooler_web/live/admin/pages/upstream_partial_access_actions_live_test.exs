defmodule CodexPoolerWeb.Admin.UpstreamPartialAccessActionsLiveTest do
  use CodexPoolerWeb.ConnCase, async: false

  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures
  import Phoenix.LiveViewTest

  alias CodexPooler.Accounts
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Assignments.PoolAssignments

  @manage_reason "You must have access to every Pool using this upstream to manage the account."
  @relink_reason "You must have access to every Pool using this upstream to relink the account."

  setup :register_and_log_in_user

  # The account serves two Pools and the admin holds one of them, so the server
  # refuses every change to the account itself.
  setup %{scope: owner_scope} do
    visible_pool = pool_fixture(%{name: "Held Pool"})
    hidden_pool = pool_fixture(%{name: "Other Pool"})
    %{user: admin, temporary_password: password} = operator_fixture(owner_scope, %{"password_change_required" => "false"})
    operator_pool_assignment_fixture(admin, visible_pool, created_by_user_id: owner_scope.user.id)
    {:ok, %{token: token}} = Accounts.login_user(%{"email" => admin.email, "password" => password})

    %{admin_conn: log_in_user(build_conn(), admin, token), visible_pool: visible_pool, hidden_pool: hidden_pool}
  end

  test "the account card disables the changes the admin may not make", %{admin_conn: conn, conn: owner_conn} = context do
    identity = shared_account(context, "active")
    recovering = shared_account(context, "refresh_failed")
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams")

    for action <- ~w(rename pause refresh) do
      assert has_element?(view, "##{action}-upstream-account-#{identity.id}[disabled][title='#{@manage_reason}']")
    end

    for action <- ~w(reactivate replace-auth-json) do
      assert has_element?(view, "##{action}-upstream-account-#{recovering.id}[disabled][title='#{@manage_reason}']")
    end

    assert has_element?(view, "#oauth-relink-upstream-account-#{recovering.id}[disabled][title='#{@relink_reason}']")

    # The bank stays readable, its changes do not.
    view |> element("#saved-reset-policy-upstream-account-#{identity.id}") |> render_click()
    assert has_element?(view, "#saved-reset-policy-submit[disabled][data-server-disabled='true'][title='#{@manage_reason}']")
    assert has_element?(view, "#saved-reset-redemption-action[disabled][title='#{@manage_reason}']")

    {:ok, owner_view, _html} = live(owner_conn, ~p"/admin/upstreams")
    refute has_element?(owner_view, "#replace-auth-json-upstream-account-#{recovering.id}[disabled]")
    refute has_element?(owner_view, "#oauth-relink-upstream-account-#{recovering.id}[disabled]")
    owner_view |> element("#pause-upstream-account-#{identity.id}") |> render_click()
    assert has_element?(owner_view, "#flash-info", "Upstream account paused")
  end

  test "the account page disables the changes the admin may not make", %{admin_conn: conn, conn: owner_conn} = context do
    identity = shared_account(context, "active")
    recovering = shared_account(context, "refresh_failed")
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams/#{identity.id}")

    for action <- ~w(rename pause refresh redeem-saved-reset) do
      assert has_element?(view, "#cockpit-#{action}-upstream-account-#{identity.id}[disabled][title='#{@manage_reason}']")
    end

    assert has_element?(view, "#cockpit-oauth-relink-upstream-account-#{identity.id}[disabled][title='#{@relink_reason}']")
    assert has_element?(view, "#saved-reset-policy-submit[disabled][data-server-disabled='true'][title='#{@manage_reason}']")

    {:ok, view, _html} = live(conn, ~p"/admin/upstreams/#{recovering.id}")

    for action <- ~w(reactivate replace-auth-json) do
      assert has_element?(view, "#cockpit-#{action}-upstream-account-#{recovering.id}[disabled][title='#{@manage_reason}']")
    end

    {:ok, owner_view, _html} = live(owner_conn, ~p"/admin/upstreams/#{identity.id}")
    refute has_element?(owner_view, "#cockpit-redeem-saved-reset-upstream-account-#{identity.id}[disabled]")
    refute has_element?(owner_view, "#saved-reset-policy-submit[disabled]")
    owner_view |> element("#cockpit-pause-upstream-account-#{identity.id}") |> render_click()
    assert has_element?(owner_view, "#flash-info", "Upstream account paused")
  end

  # Both accounts could be managed by an owner; the active one also has a reset to spend.
  defp shared_account(%{visible_pool: visible_pool, hidden_pool: hidden_pool}, status) do
    now = DateTime.utc_now()

    metadata = %{
      "access_token_expires_at" => now |> DateTime.add(2, :hour) |> DateTime.to_iso8601(),
      "token_refresh" => %{"status" => if(status == "active", do: "succeeded", else: "failed")},
      "saved_resets" => %{"status" => "reported", "available_count" => 1, "source" => "codex_usage_api", "observed_at" => DateTime.to_iso8601(now)}
    }

    %{identity: identity} = upstream_assignment_fixture(visible_pool, %{account_label: "Shared #{status}", identity_status: status, identity_metadata: metadata})
    {:ok, _assignment} = PoolAssignments.create_pool_assignment(hidden_pool, identity, %{status: "active"})
    {:ok, _secret} = Upstreams.store_encrypted_secret(identity, %{secret_kind: "access_token", plaintext: "synthetic-shared-access-token"})
    identity
  end
end
