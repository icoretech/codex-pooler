defmodule CodexPoolerWeb.Admin.PoolsLiveEditorTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Access
  alias CodexPooler.Access.APIKey
  alias CodexPooler.Pools
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo

  setup :register_and_log_in_user

  # An API key cannot be without a Pool, so taking the tick off a key of this Pool used to be
  # answered with "Pool updated" and a tick that came back.
  test "a key of the edited Pool cannot be unticked and a key of another Pool says that it moves", %{conn: conn, scope: scope} do
    pool = pool!(scope, "Keys here")
    other = pool!(scope, "Keys elsewhere")
    %{api_key: own_key} = active_api_key_fixture(pool)
    %{api_key: other_key} = active_api_key_fixture(other)
    {:ok, view, _html} = live(conn, ~p"/admin/pools")

    view |> element("#edit-pool-#{pool.id}") |> render_click()
    view |> form("#pool-edit-form") |> put_submitter("#pool-edit-dialog-tab-api-keys") |> render_submit()

    own_box = "#pool-edit-api-key-options input[type='checkbox'][value='#{own_key.id}']"
    other_box = "#pool-edit-api-key-options input[type='checkbox'][value='#{other_key.id}']"
    assert has_element?(view, own_box <> "[checked][disabled]")
    assert has_element?(view, other_box <> ":not([checked]):not([disabled])")
    assert has_element?(view, "#pool-edit-dialog-header", "Ticking a key moves it here from the Pool it is in.")

    # The key keeps its tick when the operator goes to another step and back.
    view |> form("#pool-edit-form") |> put_submitter("#pool-edit-dialog-tab-details") |> render_submit()
    view |> form("#pool-edit-form") |> put_submitter("#pool-edit-dialog-tab-api-keys") |> render_submit()
    assert has_element?(view, own_box <> "[checked][disabled]")

    view |> form("#pool-edit-form") |> render_submit(%{"pool_edit" => %{"api_key_ids" => ["", own_key.id, other_key.id]}})
    assert Enum.sort(Access.api_key_ids_for_pool(pool)) == Enum.sort([own_key.id, other_key.id])
    assert Repo.get!(APIKey, other_key.id).pool_id == pool.id
    assert has_element?(view, other_box <> "[checked][disabled]")
    await_traffic(view)
  end

  # The editor stayed open on a Pool it cannot edit until the page noticed and closed it with
  # "Your Pool access changed", which nobody had changed.
  test "saving a Pool as disabled or archived closes the editor", %{conn: conn, scope: scope} do
    for {path, status} <- [{"/admin/pools", "disabled"}, {"/admin/pools", "archived"}, {"/admin/upstreams", "disabled"}] do
      pool = pool!(scope, "Closing #{status}")
      {:ok, view, _html} = live(conn, "#{path}?edit_pool_id=#{pool.id}&step=details")
      view |> form("#pool-edit-form", pool_edit: %{status: status}) |> render_submit()

      assert Repo.get!(Pool, pool.id).status == status
      assert_patch(view, path)
      assert has_element?(view, "#flash-info", "Pool updated")
      refute render(view) =~ "Your Pool access changed"
      refute has_element?(view, "#pool-edit-dialog")
      if path == "/admin/pools", do: await_traffic(view), else: render_async(view)
    end
  end

  defp pool!(scope, name) do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "#{name |> String.downcase() |> String.replace(" ", "-")}-#{System.unique_integer([:positive])}", name: name})
    pool
  end

  # The traffic read holds a sandbox connection; a test must not end while it runs.
  defp await_traffic(view) do
    render_async(view, 5_000)
    if :sys.get_state(view.pid).socket.assigns.pool_traffic_running?, do: await_traffic(view), else: :ok
  end
end
