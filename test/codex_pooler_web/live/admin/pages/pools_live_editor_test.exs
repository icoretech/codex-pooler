defmodule CodexPoolerWeb.Admin.PoolsLiveEditorTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import CodexPooler.PoolerFixtures

  alias CodexPooler.Access
  alias CodexPooler.Access.APIKey
  alias CodexPooler.Catalog.SyncRun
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

  # Both fields can sit on a step that is not shown, where the browser refuses the submit and has
  # no place for its message: the button looked dead.
  test "a value that cannot be saved is refused at its field on the step that shows it", %{conn: conn, scope: scope} do
    pool = pool!(scope, "Refused values")
    {:ok, view, _html} = live(conn, ~p"/admin/pools")

    for {mode, prefix} <- [{"create", "pool"}, {"edit", "pool_edit"}] do
      if mode == "create",
        do: view |> element("#pools-page-create-action") |> render_click(),
        else: view |> element("#edit-pool-#{pool.id}") |> render_click()

      assert has_element?(view, "#pool-#{mode}-form[novalidate]")

      view |> form("#pool-#{mode}-form", %{prefix => %{"name" => " "}}) |> put_submitter("#pool-#{mode}-dialog-tab-routing") |> render_submit()
      view |> form("#pool-#{mode}-form") |> render_submit()
      assert has_element?(view, "#pool-#{mode}-dialog-tab-details[aria-selected='true']")
      assert has_element?(view, "#pool-#{mode}-dialog-section-details", "can't be blank")

      for {ring_size, message} <- [{"", "can't be blank"}, {"0", "must be greater than or equal to 1"}] do
        view
        |> form("#pool-#{mode}-form", %{prefix => %{"name" => "Refused values two", "bridge_ring_size" => ring_size}})
        |> put_submitter("#pool-#{mode}-dialog-tab-upstreams")
        |> render_submit()

        view |> form("#pool-#{mode}-form") |> render_submit()
        assert has_element?(view, "#pool-#{mode}-dialog-tab-routing[aria-selected='true']")
        assert has_element?(view, "##{prefix}_bridge_ring_size_error", message)
        assert has_element?(view, "##{prefix}_bridge_ring_size[aria-invalid='true']")
      end

      view |> element("#pool-#{mode}-cancel") |> render_click()
    end

    refute Repo.get_by(Pool, name: "Refused values two")
    await_traffic(view)

    # The same editor on the Upstreams page.
    {:ok, view, _html} = live(conn, ~p"/admin/upstreams?edit_pool_id=#{pool.id}&step=upstreams")
    view |> form("#pool-edit-form", pool_edit: %{name: " "}) |> render_submit()
    assert has_element?(view, "#pool-edit-dialog-tab-details[aria-selected='true']")
    assert has_element?(view, "#pool-edit-dialog-section-details", "can't be blank")
    render_async(view)
  end

  # The slug is made from the name, and nothing was left of such a name: "slug can't be blank",
  # about a field the dialog does not have.
  test "a name without Latin letters or digits creates a Pool", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/admin/pools")

    for name <- ["生产", "!!!"] do
      view |> element("#pools-page-create-action") |> render_click()
      view |> form("#pool-create-form", pool: %{name: name}) |> render_submit()

      assert %Pool{slug: slug} = Repo.get_by(Pool, name: name)
      assert slug =~ ~r/^pool-[a-z0-9]+$/
      refute has_element?(view, "#pool-create-dialog")
    end

    await_traffic(view)
  end

  test "a name that is taken is refused at the Name field", %{conn: conn, scope: scope} do
    {:ok, _pool} = Pools.create_pool(scope, %{slug: "taken-name", name: "Taken Name"})
    {:ok, view, _html} = live(conn, ~p"/admin/pools")

    view |> element("#pools-page-create-action") |> render_click()
    view |> form("#pool-create-form", pool: %{name: "taken name!"}) |> put_submitter("#pool-create-dialog-tab-routing") |> render_submit()
    html = view |> form("#pool-create-form") |> render_submit()

    assert has_element?(view, "#pool-create-dialog-tab-details[aria-selected='true']")
    assert has_element?(view, "#pool-create-dialog-section-details", "gives the slug taken-name, which another Pool already has")
    refute html =~ "slug has already been taken"
    await_traffic(view)
  end

  test "a running model sync is not reported as an old catalog", %{conn: conn, scope: scope} do
    pool = pool!(scope, "Syncing models")
    %{assignment: assignment} = upstream_assignment_fixture(pool)
    model_fixture(pool, %{exposed_model_id: "gpt-syncing", metadata: %{"source_assignment_ids" => [assignment.id]}})
    sync_run!(pool, "succeeded")
    sync_run!(pool, "running")

    {:ok, view, _html} = live(conn, ~p"/admin/pools")
    view |> element("#edit-pool-#{pool.id}") |> render_click()
    view |> form("#pool-edit-form") |> put_submitter("#pool-edit-dialog-tab-models") |> render_submit()
    render_async(view)

    assert has_element?(view, "[data-role='pool-model-serving-row']")
    refute has_element?(view, "#pool-model-serving-panel", "may be stale")
    refute has_element?(view, "#pool-model-serving-panel", "older than the expected refresh window")
    assert has_element?(view, "#pool-model-serving-state-syncing", "Model sync is running")
    await_traffic(view)
  end

  test "the editor does not read each linked account again on every step", %{conn: conn, scope: scope} do
    counts =
      for size <- [1, 6] do
        pool = pool!(scope, "Linked accounts #{size}")
        for index <- 1..size, do: upstream_assignment_fixture(pool, %{account_label: "Linked #{size} #{index}"})
        {:ok, view, _html} = live(conn, ~p"/admin/pools")
        await_traffic(view)
        view |> element("#edit-pool-#{pool.id}") |> render_click()
        render_async(view)

        count = count_queries(view.pid, "upstream_identities", fn -> view |> form("#pool-edit-form") |> put_submitter("#pool-edit-dialog-tab-upstreams") |> render_submit() end)
        for index <- 1..size, do: assert(has_element?(view, "#pool-edit-upstream-assignment-options", "Linked #{size} #{index}"))
        count
      end

    assert [one, one] = counts
  end

  defp pool!(scope, name) do
    {:ok, pool} = Pools.create_pool(scope, %{slug: "#{name |> String.downcase() |> String.replace(" ", "-")}-#{System.unique_integer([:positive])}", name: name})
    pool
  end

  defp sync_run!(pool, status) do
    now = DateTime.utc_now()
    finished_at = if status != "running", do: now

    %SyncRun{}
    |> SyncRun.changeset(%{pool_id: pool.id, trigger_kind: "manual", status: status, started_at: now, finished_at: finished_at, discovered_model_count: 0, upserted_model_count: 0, stale_marked_count: 0, stats: %{}})
    |> Repo.insert!()
  end

  defp count_queries(pid, source, fun) do
    parent = self()
    handler = {__MODULE__, make_ref()}
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == pid and to_string(metadata[:source]) == source, do: send(parent, {handler, :query})
        end,
        nil
      )

    fun.()
    :telemetry.detach(handler)
    drain(handler, 0)
  end

  defp drain(handler, count) do
    receive do
      {^handler, :query} -> drain(handler, count + 1)
    after
      0 -> count
    end
  end

  # The traffic read holds a sandbox connection; a test must not end while it runs.
  defp await_traffic(view) do
    render_async(view, 5_000)
    if :sys.get_state(view.pid).socket.assigns.pool_traffic_running?, do: await_traffic(view), else: :ok
  end
end
