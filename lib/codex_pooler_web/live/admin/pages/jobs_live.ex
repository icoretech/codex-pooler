defmodule CodexPoolerWeb.Admin.JobsLive do
  use CodexPoolerWeb, :admin_live_view

  import CodexPoolerWeb.Admin.JobsPresentation, only: [worker_cards: 2]

  alias CodexPooler.Events
  alias CodexPooler.Jobs
  alias CodexPooler.Pools
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.JobFilterForm
  alias CodexPoolerWeb.Admin.JobsPageComponents.DetailDrawer
  alias CodexPoolerWeb.Admin.JobsPageComponents.Explorer
  alias CodexPoolerWeb.Admin.JobsPageComponents.Filters
  alias CodexPoolerWeb.Admin.JobsPageComponents.WorkerCards
  alias CodexPoolerWeb.Admin.JobsReadModel
  alias CodexPoolerWeb.Admin.LiveUpdatesHooks
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.Admin.PoolEventSubscriptions
  alias CodexPoolerWeb.DateTimeDisplay

  @jobs_reload_debounce_ms 1_000
  @jobs_fallback_refresh_ms 5_000
  @worker_failure_marker_limit 3
  @worker_failure_job_id_param "failure_job_id"

  @impl true
  def mount(_params, _session, socket) do
    empty_page_state = JobsReadModel.load(nil)

    socket =
      socket
      |> assign(
        page_title: gettext("Jobs"),
        owner_authorized?: Pools.owner?(socket.assigns.current_scope),
        jobs_reload_timer: nil,
        jobs_page_loaded?: false,
        subscribed_pool_ids: MapSet.new()
      )
      |> assign(
        :datetime_preferences,
        DateTimeDisplay.preferences_for_user(socket.assigns.current_scope.user)
      )
      |> assign_page_state(empty_page_state, %{})
      |> assign(:jobs_page_loaded?, false)
      |> NotificationCenterHooks.follow_viewer_visibility()

    if socket.assigns.owner_authorized? do
      {:ok, maybe_start_connected_refresh(socket)}
    else
      {:ok, socket}
    end
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      if selection_only_params_change?(socket, params) do
        assign_selection_state(socket, params)
      else
        load_jobs_page(socket, params)
      end
      |> maybe_patch_jobs_params(params)

    {:noreply, socket}
  end

  @impl true
  def handle_event("filter", %{"filters" => filter_params}, socket) do
    {:noreply, patch_filters(socket, filter_params)}
  end

  # Completed jobs are hidden by default, so a filter that asks for them shows
  # them as well.
  def handle_event("select_attention_filter", %{"attention" => "healthy_context" = attention}, socket) do
    {:noreply, patch_filters(socket, %{"attention" => attention, "show_completed" => "true"})}
  end

  def handle_event("select_attention_filter", %{"attention" => attention}, socket) do
    {:noreply, patch_filter(socket, "attention", attention)}
  end

  def handle_event("select_state_filter", %{"state" => "completed" = state}, socket) do
    {:noreply, patch_filters(socket, %{"state" => state, "show_completed" => "true"})}
  end

  def handle_event("select_state_filter", %{"state" => state}, socket) do
    {:noreply, patch_filter(socket, "state", state)}
  end

  def handle_event("select_worker_filter", %{"worker" => worker}, socket) do
    {:noreply, patch_filter(socket, "worker", worker)}
  end

  def handle_event("select_target_kind_filter", %{"target-kind" => target_kind}, socket) do
    socket =
      if target_kind == "" do
        patch_filters(socket, %{"target_kind" => "", "target_id" => ""})
      else
        patch_filter(socket, "target_kind", target_kind)
      end

    {:noreply, socket}
  end

  def handle_event("select_show_completed_filter", %{"show-completed" => show_completed}, socket) do
    {:noreply, patch_filter(socket, "show_completed", show_completed)}
  end

  def handle_event("open_job", %{"job-id" => job_id}, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/admin/jobs?#{JobFilterForm.open_job_query_params(socket.assigns.current_params, job_id)}"
     )}
  end

  def handle_event("close_job", _params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/admin/jobs?#{JobFilterForm.close_job_query_params(socket.assigns.current_params)}"
     )}
  end

  def handle_event("toggle_worker_failure", %{"job-id" => job_id}, socket) do
    failure_job_id = normalized_positive_integer(job_id)

    {:noreply,
     push_patch(socket,
       to: ~p"/admin/jobs?#{toggle_worker_failure_query_params(socket.assigns.current_params, socket.assigns.selected_worker_failure_job_id, failure_job_id)}"
     )}
  end

  def handle_event("close_worker_failure", _params, socket) do
    {:noreply,
     push_patch(socket,
       to: ~p"/admin/jobs?#{close_worker_failure_query_params(socket.assigns.current_params)}"
     )}
  end

  def handle_event("enqueue_worker_group", %{"id" => worker_group}, socket) do
    if socket.assigns.owner_authorized? do
      case Jobs.enqueue_worker_group_now(worker_group) do
        {:ok, result} ->
          {level, message} = enqueue_worker_group_flash(socket, worker_group, result)

          {:noreply,
           socket
           |> put_flash(level, message)
           |> refresh_jobs()}

        {:error, reason} ->
          {:noreply, put_flash(socket, :error, enqueue_worker_group_error(socket, worker_group, reason))}
      end
    else
      {:noreply, put_flash(socket, :error, gettext("System jobs require owner access"))}
    end
  end

  @impl true
  def handle_info({Events, %{pool_id: pool_id, topics: topics}}, socket) do
    if job_status_event?(topics) and MapSet.member?(socket.assigns.subscribed_pool_ids, pool_id) do
      {:noreply, schedule_jobs_reload(socket)}
    else
      {:noreply, socket}
    end
  end

  # The debounce timer has fired by the time this arrives. Clearing the assign
  # first keeps a hold from latching it: a stale reference makes every later
  # `schedule_jobs_reload/1` coalesce onto a timer that will never send.
  def handle_info(:refresh_jobs, socket) do
    socket
    |> assign(:jobs_reload_timer, nil)
    |> LiveUpdatesHooks.unless_paused(&refresh_jobs/1)
  end

  # The fallback keeps ticking so the page is current the moment it resumes,
  # but it must not redraw the table while the operator is reading it.
  def handle_info(:fallback_refresh_jobs, socket) do
    schedule_fallback_refresh()
    LiveUpdatesHooks.unless_paused(socket, &refresh_jobs/1)
  end

  # Jobs belong to owners. A viewer who lost or gained the owner role reloads
  # the page, which mounts it again with the role it has now; any other change
  # of the viewer's Pools does not change what an owner sees here (findings#206
  # row 206-329).
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket) do
    if Pools.owner?(socket.assigns.current_scope) == socket.assigns.owner_authorized? do
      {:noreply, socket}
    else
      {:noreply, push_navigate(socket, to: ~p"/admin/jobs?#{socket.assigns[:current_params] || %{}}")}
    end
  end

  def handle_info(:live_updates_resumed, socket) do
    {:noreply, refresh_jobs(socket)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:jobs}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <div id="job-detail-drawer-root" class="drawer drawer-end">
        <input
          id="job-detail-drawer"
          type="checkbox"
          class="drawer-toggle"
          checked={@selected_job != nil}
        />

        <div class="drawer-content min-w-0">
          <section id="admin-jobs-page" class="grid min-w-0 gap-6">
            <AdminComponents.page_header
              id="admin-jobs-page-header"
              title={gettext("System Jobs")}
              description={gettext("Background jobs across the instance: queued, running, retrying, or done.")}
            />

            <AdminComponents.empty_state
              :if={!@owner_authorized?}
              id="admin-jobs-owner-denied"
              title={gettext("System jobs require owner access")}
              description={gettext("Only instance owners can inspect global background job state.")}
              icon="hero-lock-closed"
            />

            <div
              :if={@owner_authorized?}
              id="admin-jobs-worker-grid"
              class="admin-jobs-worker-grid"
            >
              <WorkerCards.job_worker_card
                :for={card <- @worker_cards}
                card={card}
                current_params={@current_params}
                datetime_preferences={@datetime_preferences}
                selected_failure_job_id={@selected_worker_failure_job_id}
              />
            </div>

            <Filters.job_filters
              :if={@owner_authorized?}
              filter_form={@filter_form}
              filters={@filters}
              filter_options={@filter_options}
              filter_errors={@filter_errors}
            />

            <Explorer.jobs_explorer
              :if={@owner_authorized?}
              explorer={@explorer}
              current_params={@current_params}
              datetime_preferences={@datetime_preferences}
            />
          </section>
        </div>

        <DetailDrawer.job_detail_drawer
          selected_job={@selected_job}
          datetime_preferences={@datetime_preferences}
        />
      </div>
    </AdminComponents.admin_shell>
    """
  end

  defp maybe_patch_jobs_params(socket, requested_params) do
    params = socket.assigns.current_params

    params =
      if socket.assigns.filters.job_id && is_nil(socket.assigns.selected_job), do: Map.delete(params, "job_id"), else: params

    params =
      if is_nil(socket.assigns.selected_worker_failure_job_id),
        do: Map.delete(params, @worker_failure_job_id_param),
        else: params

    if socket.assigns.owner_authorized? and params != requested_params do
      push_patch(socket, to: ~p"/admin/jobs?#{params}", replace: true)
    else
      socket
    end
  end

  defp patch_filter(socket, field, value) do
    patch_filters(socket, %{field => value})
  end

  defp patch_filters(socket, updates) do
    params =
      socket.assigns.form_values
      |> Map.merge(updates)
      |> Map.delete("page")
      |> JobFilterForm.query_params()
      |> maybe_put_worker_failure_job_id(socket.assigns.selected_worker_failure_job_id)

    push_patch(socket, to: ~p"/admin/jobs?#{params}")
  end

  defp maybe_start_connected_refresh(socket) do
    if socket.assigns.owner_authorized? and connected?(socket) do
      schedule_fallback_refresh()
      reconcile_pool_subscriptions(socket)
    else
      socket
    end
  end

  defp refresh_jobs(socket) do
    if socket.assigns.owner_authorized? do
      socket
      |> cancel_jobs_reload_timer()
      |> assign(:jobs_reload_timer, nil)
      |> load_jobs_page(socket.assigns.current_params)
      |> maybe_patch_jobs_params(socket.assigns.current_params)
      |> reconcile_pool_subscriptions()
    else
      socket
    end
  end

  defp load_jobs_page(socket, params) do
    params = jobs_params(socket, params)
    {page_state, params} = load_valid_jobs_page(socket.assigns.current_scope, params)
    assign_page_state(socket, page_state, params)
  end

  defp load_valid_jobs_page(scope, params) do
    page_state =
      JobsReadModel.load(scope,
        params: params,
        include_overview: false,
        resolved_failure_resolution: resolved_failure_resolution(params),
        unresolved_failure_limit: @worker_failure_marker_limit
      )

    %{total: total, limit: limit} = page_state.explorer
    last_page = max(div(total + limit - 1, limit), 1)

    if page_state.filters.page > last_page do
      params = if last_page == 1, do: Map.delete(params, "page"), else: Map.put(params, "page", to_string(last_page))
      load_valid_jobs_page(scope, params)
    else
      {page_state, params}
    end
  end

  defp resolved_failure_resolution(params) do
    cond do
      params["show_completed"] == "true" ->
        :full

      normalized_positive_integer(params[@worker_failure_job_id_param]) ->
        :full

      true ->
        :exact
    end
  end

  defp assign_page_state(socket, page_state, params) do
    worker_cards =
      worker_cards(page_state.worker_jobs_by_group, socket.assigns.datetime_preferences)

    selected_worker_failure_job_id = selected_worker_failure_job_id(params, worker_cards)

    assign(socket,
      current_params: params,
      overview: page_state.overview,
      explorer: page_state.explorer,
      filters: page_state.filters,
      form_values: page_state.form_values,
      filter_options: page_state.filter_options,
      filter_form: JobFilterForm.filter_form(page_state.form_values, page_state.filter_warnings),
      filter_warnings: page_state.filter_warnings,
      filter_errors: page_state.filter_warnings,
      selected_job: page_state.selected_job,
      selected_worker_failure_job_id: selected_worker_failure_job_id,
      jobs: page_state.explorer.items,
      worker_cards: worker_cards,
      jobs_page_loaded?: true
    )
  end

  defp enqueue_worker_group_flash(socket, worker_group, %{
         inserted: inserted,
         conflicts: conflicts,
         errors: errors
       }) do
    title = worker_group_title(socket, worker_group)
    inserted_count = length(inserted)
    conflicts_count = length(conflicts)
    errors_count = length(errors)

    cond do
      errors_count > 0 ->
        {:error,
         ngettext(
           "%{title} enqueue partially failed: %{count} queued, %{conflicts} already queued, %{errors} failed",
           "%{title} enqueue partially failed: %{count} queued, %{conflicts} already queued, %{errors} failed",
           inserted_count,
           title: title,
           conflicts: conflicts_count,
           errors: errors_count
         )}

      inserted_count == 1 and conflicts_count == 0 ->
        {:info, gettext("%{title} queued", title: title)}

      inserted_count == 0 and conflicts_count > 0 ->
        {:info, gettext("%{title} already queued", title: title)}

      inserted_count == 0 and conflicts_count == 0 ->
        {:info, enqueue_worker_group_empty_message(socket, worker_group)}

      true ->
        {:info,
         ngettext(
           "%{title} enqueue requested: %{count} queued, %{conflicts} already queued",
           "%{title} enqueue requested: %{count} queued, %{conflicts} already queued",
           inserted_count,
           title: title,
           conflicts: conflicts_count
         )}
    end
  end

  defp enqueue_worker_group_flash(socket, worker_group, %{conflict?: true}) do
    {:info, gettext("%{title} already queued", title: worker_group_title(socket, worker_group))}
  end

  defp enqueue_worker_group_flash(socket, worker_group, %Oban.Job{}) do
    {:info, gettext("%{title} queued", title: worker_group_title(socket, worker_group))}
  end

  defp enqueue_worker_group_empty_message(socket, worker_group) do
    title = worker_group_title(socket, worker_group)

    case worker_group_key(worker_group) do
      "catalog_sync" -> gettext("%{title} has no active pools to sync", title: title)
      "account_reconciliation" -> gettext("%{title} has no active assignments to reconcile", title: title)
      "alert_evaluation" -> gettext("%{title} has no active alert rules to evaluate", title: title)
      _worker_group -> gettext("%{title} has no work to enqueue", title: title)
    end
  end

  defp enqueue_worker_group_error(socket, worker_group, :worker_group_requires_target) do
    gettext("%{title} requires a target", title: worker_group_title(socket, worker_group))
  end

  defp enqueue_worker_group_error(_socket, _worker_group, :unknown_worker_group) do
    gettext("Unknown worker group")
  end

  defp enqueue_worker_group_error(socket, worker_group, _reason) do
    gettext("%{title} could not be queued", title: worker_group_title(socket, worker_group))
  end

  defp worker_group_title(socket, worker_group) do
    worker_group_id = worker_group_id(worker_group)
    worker_group_key = String.replace(worker_group_id, "-", "_")

    Enum.find_value(
      socket.assigns.worker_cards,
      fallback_worker_group_title(worker_group),
      fn card ->
        if card.id == worker_group_id or Atom.to_string(card.key) == worker_group_key do
          card.title
        end
      end
    )
  end

  defp worker_group_id(worker_group) when is_atom(worker_group) do
    worker_group
    |> Atom.to_string()
    |> worker_group_id()
  end

  defp worker_group_id(worker_group) when is_binary(worker_group) do
    String.replace(worker_group, "_", "-")
  end

  defp worker_group_key(worker_group) do
    worker_group
    |> to_string()
    |> String.replace("-", "_")
  end

  defp fallback_worker_group_title(worker_group) do
    worker_group
    |> to_string()
    |> String.replace("-", "_")
    |> String.split("_", trim: true)
    |> Enum.map_join(" ", &String.capitalize/1)
  end

  defp selection_only_params_change?(socket, params) do
    socket.assigns.owner_authorized? and socket.assigns.jobs_page_loaded? and
      projection_query_params(params) == projection_query_params(socket.assigns.current_params)
  end

  defp projection_query_params(params) do
    params
    |> JobFilterForm.query_params()
    |> Map.delete("job_id")
  end

  defp assign_selection_state(socket, params) do
    {filters, form_values, filter_warnings} = JobFilterForm.parse_filters(params)

    assign(socket,
      current_params: params,
      filters: filters,
      form_values: form_values,
      filter_form: JobFilterForm.filter_form(form_values, filter_warnings),
      filter_warnings: filter_warnings,
      filter_errors: filter_warnings,
      selected_job: selected_job(filters.job_id, socket.assigns.explorer.items),
      selected_worker_failure_job_id: selected_worker_failure_job_id(params, socket.assigns.worker_cards)
    )
  end

  defp selected_job(nil, _items), do: nil
  defp selected_job(job_id, items), do: Enum.find(items, &(&1.id == job_id))

  defp selected_worker_failure_job_id(params, worker_cards) do
    params
    |> Map.get(@worker_failure_job_id_param)
    |> normalized_positive_integer()
    |> case do
      nil -> nil
      job_id -> if visible_worker_failure_marker?(worker_cards, job_id), do: job_id
    end
  end

  defp visible_worker_failure_marker?(worker_cards, job_id) do
    Enum.any?(worker_cards, fn card ->
      Enum.any?(card.visible_failure_markers, &(&1.id == job_id))
    end)
  end

  defp toggle_worker_failure_query_params(
         params,
         selected_failure_job_id,
         selected_failure_job_id
       ) do
    close_worker_failure_query_params(params)
  end

  defp toggle_worker_failure_query_params(params, _selected_failure_job_id, failure_job_id) do
    params
    |> JobFilterForm.query_params()
    |> maybe_put_worker_failure_job_id(failure_job_id)
  end

  defp close_worker_failure_query_params(params) do
    params
    |> JobFilterForm.query_params()
    |> Map.delete(@worker_failure_job_id_param)
  end

  defp maybe_put_worker_failure_job_id(params, nil), do: params

  defp maybe_put_worker_failure_job_id(params, job_id),
    do: Map.put(params, @worker_failure_job_id_param, Integer.to_string(job_id))

  defp normalized_positive_integer(value) when is_integer(value) and value > 0, do: value

  defp normalized_positive_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {integer, ""} when integer > 0 -> integer
      _invalid -> nil
    end
  end

  defp normalized_positive_integer(_value), do: nil

  defp jobs_params(socket, params) do
    if socket.assigns.owner_authorized?, do: params, else: %{}
  end

  defp reconcile_pool_subscriptions(socket) do
    if socket.assigns.owner_authorized? and connected?(socket) do
      socket.assigns.current_scope
      |> Pools.list_visible_pools()
      |> PoolEventSubscriptions.pool_id_set()
      |> then(fn target_pool_ids ->
        {socket, _stale_pool_ids} = PoolEventSubscriptions.reconcile(socket, target_pool_ids)
        socket
      end)
    else
      socket
    end
  end

  defp schedule_jobs_reload(socket) do
    if is_reference(socket.assigns.jobs_reload_timer) do
      socket
    else
      timer = Process.send_after(self(), :refresh_jobs, @jobs_reload_debounce_ms)
      assign(socket, :jobs_reload_timer, timer)
    end
  end

  defp cancel_jobs_reload_timer(socket) do
    if is_reference(socket.assigns.jobs_reload_timer) do
      Process.cancel_timer(socket.assigns.jobs_reload_timer, async: false, info: false)
    end

    socket
  end

  defp schedule_fallback_refresh do
    Process.send_after(self(), :fallback_refresh_jobs, @jobs_fallback_refresh_ms)
    :ok
  end

  defp job_status_event?(topics) when is_list(topics), do: "job_status" in topics
  defp job_status_event?(_topics), do: false
end
