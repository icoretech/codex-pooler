defmodule CodexPoolerWeb.Admin.JobsLiveFiltersTest do
  use CodexPoolerWeb.ConnCase, async: false

  import Ecto.Query
  import Phoenix.LiveViewTest

  alias CodexPooler.Jobs.CatalogSyncWorker
  alias CodexPooler.Jobs.RuntimeStateCleanupWorker
  alias CodexPooler.Repo

  setup :register_and_log_in_user

  describe "target filter" do
    setup do
      pool_id = Ecto.UUID.generate()
      %{pool_id: pool_id, pool_job: insert_job(CatalogSyncWorker, %{"pool_id" => pool_id}), system_job: insert_job(RuntimeStateCleanupWorker, %{})}
    end

    test "a kind chosen first stays chosen until its id is entered", %{conn: conn, pool_id: pool_id, pool_job: pool_job, system_job: system_job} do
      {:ok, view, _html} = live(conn, ~p"/admin/jobs")

      choose_target_kind(view, "pool")

      assert has_element?(view, "#job-target-kind-filter [data-role='target-kind-filter-trigger']", "Pool")
      assert has_element?(view, "#job-filter-form details[open] #filters_target_id")
      assert has_element?(view, "#job-filter-errors", "Target id is required for the selected target kind")
      assert has_element?(view, "#job-#{system_job.id}")

      enter_target_id(view, pool_id)

      assert has_element?(view, "#job-#{pool_job.id}")
      refute has_element?(view, "#job-#{system_job.id}")
      refute has_element?(view, "#job-filter-errors")
    end

    test "an id entered first waits for its kind", %{conn: conn, pool_id: pool_id, pool_job: pool_job, system_job: system_job} do
      {:ok, view, _html} = live(conn, ~p"/admin/jobs")

      enter_target_id(view, pool_id)

      assert has_element?(view, "#filters_target_id[value='#{pool_id}']")
      assert has_element?(view, "#job-filter-errors", "Target kind is required when target id is present")

      choose_target_kind(view, "pool")

      assert has_element?(view, "#job-#{pool_job.id}")
      refute has_element?(view, "#job-#{system_job.id}")
    end

    test "an unfinished id keeps the kind", %{conn: conn, pool_id: pool_id, system_job: system_job} do
      {:ok, view, _html} = live(conn, ~p"/admin/jobs")

      choose_target_kind(view, "pool")
      enter_target_id(view, String.slice(pool_id, 0, 8))

      assert has_element?(view, "#filters_target_kind[value='pool']")

      enter_target_id(view, pool_id)

      refute has_element?(view, "#job-#{system_job.id}")
      assert has_element?(view, "#filters_target_id[phx-debounce]")
    end

    test "another kind replaces the one whose id does not fit it", %{conn: conn, pool_id: pool_id, pool_job: pool_job, system_job: system_job} do
      {:ok, view, _html} = live(conn, ~p"/admin/jobs?target_kind=pool&target_id=#{pool_id}")

      choose_target_kind(view, "system")

      assert has_element?(view, "#filters_target_kind[value='system']")
      assert has_element?(view, "#job-#{system_job.id}")
      refute has_element?(view, "#job-#{pool_job.id}")
    end
  end

  for {filter, value} <- [{"state", "completed"}, {"attention", "healthy_context"}] do
    test "choosing #{filter} #{value} lists completed jobs while they are hidden", %{conn: conn} do
      completed_job = insert_job(RuntimeStateCleanupWorker, %{})
      Repo.update_all(from(job in Oban.Job, where: job.id == ^completed_job.id), set: [state: "completed", completed_at: DateTime.utc_now()])

      {:ok, view, _html} = live(conn, ~p"/admin/jobs")
      refute has_element?(view, "#job-#{completed_job.id}")

      view |> element("#job-#{unquote(filter)}-filter [data-#{unquote(filter)}='#{unquote(value)}']") |> render_click()

      assert has_element?(view, "#filters_#{unquote(filter)}[value='#{unquote(value)}']")
      assert has_element?(view, "#filters_show_completed[value='true']")
      assert has_element?(view, "#job-#{completed_job.id}")
    end
  end

  defp choose_target_kind(view, kind) do
    view |> element("#job-target-kind-filter [data-target-kind='#{kind}']") |> render_click()
  end

  defp enter_target_id(view, id) do
    view |> form("#job-filter-form", filters: %{target_id: id}) |> render_change()
  end

  defp insert_job(worker, args) do
    {:ok, job} = args |> worker.new() |> Oban.insert()
    job
  end
end
