defmodule CodexPoolerWeb.Admin.PoolsLiveInventoryTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Accounts
  alias CodexPooler.Pools
  alias CodexPooler.Upstreams.Assignments.PoolAssignments

  setup :register_and_log_in_user

  # A search or a status without a match told an owner to create the first Pool, and an admin to
  # ask for a Pool it already had.
  test "filters that hide every Pool say so and can be cleared", %{conn: conn, scope: scope} do
    pool = pool!(scope, "Hidden by filters")
    %{user: admin, temporary_password: password} = operator_fixture(scope, %{"password_change_required" => "false"})
    operator_pool_assignment_fixture(admin, pool, created_by_user_id: scope.user.id)
    {:ok, %{token: token}} = Accounts.login_user(%{"email" => admin.email, "password" => password})

    for viewer <- [conn, log_in_user(build_conn(), admin, token)], filter <- ["query=nothing", "status=archived"] do
      {:ok, view, _html} = live(viewer, "/admin/pools?#{filter}&traffic_window=7d")

      assert has_element?(view, "#pool-empty-state", "No Pools match the current filters.")
      refute has_element?(view, "#pool-empty-state", "Create the first Pool")
      refute has_element?(view, "#pool-empty-state", "No assigned Pools")
      refute has_element?(view, "#pool-empty-create-action")

      view |> element("#pool-empty-clear-filters") |> render_click()
      assert_patch(view, "/admin/pools?traffic_window=7d")
      assert has_element?(view, "#pool-row-#{pool.id}")
      await_traffic(view)
    end
  end

  # Zeros and $0.00 looked like the traffic of a quiet Pool until the figures were there.
  test "a card shows no traffic figures before they are read", %{conn: conn, scope: scope} do
    pool = pool!(scope, "Figures pending")
    {:ok, view, html} = live(conn, ~p"/admin/pools")
    page = LazyHTML.from_document(html)
    figure = fn id -> page |> LazyHTML.query("#pool-row-#{pool.id}-#{id}") |> LazyHTML.text() |> String.split() |> Enum.join(" ") end

    assert figure.("request-throughput") == "… / …"
    assert figure.("settled-cost") == "…"
    assert figure.("traffic-histogram-total") == "… tokens / … requests"

    await_traffic(view)
    assert has_element?(view, "#pool-row-#{pool.id}-request-throughput", "0 / 0")
    assert has_element?(view, "#pool-row-#{pool.id}-settled-cost", "$0.00")
  end

  test "an account shared by two Pools counts once in the page total", %{conn: conn, scope: scope} do
    [first, second] = for name <- ["Shared one", "Shared two"], do: pool!(scope, name)
    %{identity: shared} = upstream_assignment_fixture(first)
    {:ok, _assignment} = PoolAssignments.create_pool_assignment(second, shared, %{assignment_label: "Shared"})
    upstream_assignment_fixture(second)
    {:ok, view, _html} = live(conn, ~p"/admin/pools")

    assert view |> element("#pool-row-#{first.id}-upstream-account-count") |> render() =~ ~r/>\s*1\s*</
    assert view |> element("#pool-row-#{second.id}-upstream-account-count") |> render() =~ ~r/>\s*2\s*</
    assert view |> element("#pool-metric-upstreams") |> render() =~ ~r/>\s*2\s*</
    await_traffic(view)
  end

  defp pool!(scope, name) do
    {:ok, pool} = Pools.create_pool(scope, %{slug: name |> String.downcase() |> String.replace(" ", "-"), name: name})
    pool
  end

  # The traffic read holds a sandbox connection; a test must not end while it runs.
  defp await_traffic(view) do
    render_async(view, 5_000)
    if :sys.get_state(view.pid).socket.assigns.pool_traffic_running?, do: await_traffic(view), else: :ok
  end
end
