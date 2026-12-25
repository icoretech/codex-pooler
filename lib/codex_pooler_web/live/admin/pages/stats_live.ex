defmodule CodexPoolerWeb.Admin.StatsLive do
  use CodexPoolerWeb, :admin_live_view

  alias CodexPooler.Admin.Stats
  alias CodexPooler.Events
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.LiveUpdatesHooks
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.Admin.PoolEventSubscriptions
  alias CodexPoolerWeb.Admin.PoolFilterComponents
  alias CodexPoolerWeb.Admin.StatsPresentation
  alias CodexPoolerWeb.Admin.StatsPresentation.Charts, as: StatsCharts

  @stats_reload_debounce_ms 1_000
  @stats_event_topics ~w(request_logs usage upstreams job_status model_sync)
  @reload_telemetry_event [:codex_pooler, :admin, :stats_live, :reload]
  @dashboard_build_telemetry_event [:codex_pooler, :admin, :stats, :dashboard, :build]
  @telemetry_windows ~w(1h 5h 24h 7d)

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     assign(socket,
       page_title: gettext("Stats"),
       dashboard: nil,
       dashboard_loading?: true,
       filter_form: to_form(%{"pool_id" => "", "window" => "24h"}, as: :filters),
       filter_error: nil,
       pool_filter_options: [],
       leaderboard_sort: :tokens,
       subscribed_pool_ids: MapSet.new(),
       current_params: %{},
       stats_reload_timer: nil,
       stats_dashboard_generation: 0,
       stats_dashboard_running?: false,
       stats_dashboard_rerun?: false,
       stats_dashboard_reason: :explicit,
       stats_dashboard_pending_reason: nil,
       stats_dashboard_preparation: nil
     )
     |> NotificationCenterHooks.follow_viewer_visibility()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    canonical_params = canonical_stats_params(params)

    socket =
      if canonical_params != socket.assigns.current_params or
           socket.assigns.stats_dashboard_generation == 0 do
        request_stats_dashboard(socket, canonical_params)
      else
        socket
      end

    {:noreply, canonicalize_stats_url(socket, params, canonical_params)}
  end

  @impl true
  def handle_event("filter", %{"filters" => filter_params}, socket) do
    {:noreply, push_patch(socket, to: stats_path(socket, filter_params))}
  end

  def handle_event("select_pool_filter", %{"pool-id" => pool_id}, socket) do
    params = socket.assigns.filter_form.params |> Map.put("pool_id", pool_id)

    {:noreply, push_patch(socket, to: stats_path(socket, params))}
  end

  def handle_event("select_window_filter", %{"window" => window}, socket) do
    params = socket.assigns.filter_form.params |> Map.put("window", window)

    {:noreply, push_patch(socket, to: stats_path(socket, params))}
  end

  def handle_event("set_leaderboard_sort", %{"sort" => sort}, socket)
      when sort in ~w(tokens cost) do
    {:noreply, assign(socket, :leaderboard_sort, String.to_existing_atom(sort))}
  end

  def handle_event("set_leaderboard_sort", _params, socket), do: {:noreply, socket}

  def handle_event("retry_stats", _params, socket) do
    {:noreply, request_stats_dashboard(socket, socket.assigns.current_params)}
  end

  @impl true
  def handle_info({Events, %{pool_id: pool_id, topics: topics}}, socket) do
    if stats_event?(topics) and MapSet.member?(socket.assigns.subscribed_pool_ids, pool_id) do
      {:noreply, schedule_stats_reload(socket)}
    else
      {:noreply, socket}
    end
  end

  # The timer that sent this has already fired, so the assign must stop naming
  # it before anything else: holding while it still answers `is_reference/1`
  # leaves every later debounce coalescing onto a timer that never arrives.
  def handle_info(:reload_stats_dashboard, socket) do
    socket = assign(socket, :stats_reload_timer, nil)

    if LiveUpdatesHooks.paused?(socket) do
      {:noreply, LiveUpdatesHooks.hold(socket)}
    else
      reload_stats_dashboard(socket)
    end
  end

  # Resuming replays the held events first, and a relevant one arms a fresh
  # debounce on its way past. Cancelling it here is what keeps a resume to a
  # single rebuild instead of this one plus the one the replay just scheduled.
  def handle_info(:live_updates_resumed, socket) do
    socket
    |> cancel_stats_reload_timer()
    |> reload_stats_dashboard()
  end

  # A role change or a Pool granted or revoked changes which Pools the figures
  # may cover. The dashboard built from the old set goes at once, instead of
  # staying on screen until the new one is ready, and is rebuilt for the Pools
  # the viewer sees now (findings#206 row 206-329).
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket) do
    {:noreply,
     socket
     |> assign(:dashboard, nil)
     |> request_stats_dashboard(socket.assigns.current_params)}
  end

  defp reload_stats_dashboard(socket) do
    notify_stats_reload(:executed, socket.assigns.current_params)

    {:noreply, request_stats_dashboard(socket, socket.assigns.current_params, :automatic)}
  end

  @impl true
  def handle_async({:stats_dashboard, generation, reason}, {:ok, result}, socket) do
    socket = assign(socket, :stats_dashboard_running?, false)

    cond do
      generation != socket.assigns.stats_dashboard_generation ->
        {:noreply, maybe_start_pending_stats_dashboard(socket)}

      reason == :automatic and LiveUpdatesHooks.paused?(socket) ->
        {:noreply, hold_stats_dashboard(socket)}

      true ->
        {:noreply, apply_stats_dashboard_result(socket, result)}
    end
  end

  def handle_async({:stats_dashboard, generation, reason}, {:exit, _reason}, socket) do
    handle_async({:stats_dashboard, generation, reason}, {:ok, {:error, %{code: :load_failed, message: "statistics could not be loaded"}}}, socket)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:stats}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <section
        id="admin-stats"
        class="grid w-full min-w-0 gap-4 lg:gap-5"
        aria-busy={to_string(@dashboard_loading?)}
      >
        <div class="grid min-w-0 gap-3 xl:grid-cols-[minmax(0,1fr)_minmax(24rem,34rem)] xl:items-end">
          <AdminComponents.page_header
            id="stats-page-header"
            title={gettext("Usage")}
            description={gettext("Tokens, spend, latency, and cache activity for the Pools and window you pick.")}
          />

          <AdminComponents.filter_form
            id="stats-filter-form"
            for={@filter_form}
            phx-submit="filter"
            compact
          >
            <PoolFilterComponents.pool_filter_dropdown
              id="stats-pool-filter-control"
              label={gettext("Scope")}
              hidden_id="stats-pool-filter"
              selected_value={@filter_form.params["pool_id"] || ""}
              selected={stats_pool_filter_selected(@pool_filter_options)}
              options={@pool_filter_options}
            />
            <div class="grid gap-2">
              <input
                type="hidden"
                id="stats-time-filter"
                name="filters[window]"
                value={@filter_form.params["window"] || "24h"}
              />
              <details
                id="stats-time-filter-control"
                class="dropdown w-full"
                phx-click-away={JS.remove_attribute("open", to: "#stats-time-filter-control")}
              >
                <summary
                  data-role="window-filter-trigger"
                  aria-label={gettext("Range")}
                  class="select flex min-h-10 w-full cursor-pointer items-center gap-2 pr-8 text-left text-sm font-normal"
                >
                  <.icon name="hero-clock" class="size-4 shrink-0 text-base-content/60" />
                  <span class="truncate">{selected_window_filter_label(@filter_form)}</span>
                </summary>
                <ul
                  data-role="window-filter-menu"
                  class="menu dropdown-content z-[60] mt-1 max-h-80 w-full flex-nowrap overflow-y-auto rounded-box border border-base-300 bg-base-100 p-1 !transition-none ![scale:100%] shadow-xl"
                >
                  <li :for={{label, window} <- window_options()}>
                    <button
                      type="button"
                      phx-click="select_window_filter"
                      phx-value-window={window}
                      data-role="window-filter-option"
                      data-window={window}
                      class={[
                        "flex items-center gap-2 text-sm",
                        window == (@filter_form.params["window"] || "24h") && "active"
                      ]}
                      aria-current={window == (@filter_form.params["window"] || "24h") && "true"}
                    >
                      <.icon name="hero-clock" class="size-4 shrink-0" />
                      <span>{label}</span>
                    </button>
                  </li>
                </ul>
              </details>
            </div>
          </AdminComponents.filter_form>
        </div>

        <div :if={@filter_error} id="stats-filter-error" class="alert alert-warning items-start">
          <.icon name="hero-exclamation-triangle" class="size-5" />
          <div>
            <p class="font-semibold">{stats_error_title(@filter_error)}</p>
            <p class="text-sm">{stats_error_message(@filter_error, @dashboard)}</p>
          </div>
          <button :if={load_failed?(@filter_error)} id="stats-retry" type="button" phx-click="retry_stats" class="btn btn-sm sm:ml-auto">
            {gettext("Retry")}
          </button>
        </div>

        <%= if @dashboard do %>
          <StatsPresentation.kpi_strip id="stats-kpis" dashboard={@dashboard} />

          <StatsCharts.traffic_charts
            requests={@dashboard.charts.requests}
            tokens={@dashboard.charts.tokens}
            costs={@dashboard.charts.settled_cost}
            model_usage={@dashboard.charts.model_usage}
          />

          <section class="grid min-w-0 gap-4 2xl:grid-cols-2">
            <StatsPresentation.top_api_keys_table
              rows={@dashboard.tables.top_api_keys}
              sort={@leaderboard_sort}
              window_label={selected_window_filter_label(@filter_form)}
            />
            <StatsPresentation.upstream_traffic_distribution
              rows={@dashboard.tables.upstreams}
              scope_label={stats_scope_label(@dashboard)}
              window_label={selected_window_filter_label(@filter_form)}
            />
          </section>
        <% else %>
          <AdminComponents.empty_state
            id={if @dashboard_loading?, do: "stats-dashboard-loading", else: "stats-dashboard-error"}
            title={if @dashboard_loading?, do: gettext("Loading stats"), else: gettext("Stats are not available")}
            description={stats_placeholder_description(@dashboard_loading?, @filter_error)}
            icon={if @dashboard_loading?, do: "hero-arrow-path", else: "hero-chart-bar"}
            loading?={@dashboard_loading?}
          />
        <% end %>
      </section>
    </AdminComponents.admin_shell>
    """
  end

  defp request_stats_dashboard(socket, params, reason \\ :explicit) do
    filters = stats_filters(params)
    generation = socket.assigns.stats_dashboard_generation + 1
    reset_dashboard? = params != socket.assigns.current_params
    running? = socket.assigns.stats_dashboard_running?
    reason = stats_dashboard_request_reason(socket, reason)

    case prepare_dashboard_with_telemetry(socket.assigns.current_scope, filters) do
      {:ok, preparation} ->
        socket
        |> assign(
          current_params: params,
          stats_dashboard_generation: generation,
          stats_dashboard_reason: if(running?, do: socket.assigns.stats_dashboard_reason, else: reason),
          stats_dashboard_pending_reason: if(running?, do: reason, else: nil),
          stats_dashboard_preparation: preparation,
          dashboard: if(reset_dashboard?, do: nil, else: socket.assigns.dashboard),
          dashboard_loading?: true,
          filter_form: stats_filter_form(preparation.filters),
          filter_error: nil,
          pool_filter_options: pool_filter_options(preparation.filters)
        )
        |> cancel_stats_reload_timer()
        |> reconcile_pool_subscriptions(preparation.pool_ids)
        |> maybe_start_stats_dashboard(generation)

      {:error, error} ->
        socket
        |> assign(
          current_params: params,
          stats_dashboard_generation: generation,
          stats_dashboard_preparation: nil,
          stats_dashboard_rerun?: false,
          dashboard: nil,
          dashboard_loading?: false,
          filter_form: stats_filter_form(filters),
          filter_error: error,
          pool_filter_options: []
        )
        |> cancel_stats_reload_timer()
        |> reconcile_pool_subscriptions([])
    end
  end

  defp prepare_dashboard_with_telemetry(scope, filters) do
    started_at = System.monotonic_time()
    result = Stats.prepare_dashboard(scope, filters)

    case result do
      {:ok, _preparation} ->
        result

      {:error, _error} ->
        emit_dashboard_build_telemetry(
          result,
          filters,
          System.monotonic_time() - started_at
        )

        result
    end
  end

  defp build_prepared_dashboard_with_telemetry(preparation) do
    started_at = System.monotonic_time()
    result = Stats.build_prepared_dashboard(preparation)
    duration = System.monotonic_time() - started_at

    emit_dashboard_build_telemetry(result, preparation.filters, duration)

    result
  end

  defp maybe_start_stats_dashboard(socket, generation) do
    cond do
      not connected?(socket) ->
        socket

      socket.assigns.stats_dashboard_running? ->
        assign(socket, :stats_dashboard_rerun?, true)

      true ->
        start_stats_dashboard(socket, generation)
    end
  end

  defp start_stats_dashboard(socket, generation) do
    preparation = socket.assigns.stats_dashboard_preparation
    locale = Gettext.get_locale()

    socket
    |> assign(stats_dashboard_running?: true, stats_dashboard_rerun?: false)
    |> start_async({:stats_dashboard, generation, socket.assigns.stats_dashboard_reason}, fn ->
      Gettext.with_locale(locale, fn -> build_prepared_dashboard_with_telemetry(preparation) end)
    end)
  end

  defp maybe_start_pending_stats_dashboard(socket) do
    if socket.assigns.stats_dashboard_rerun? and
         not is_nil(socket.assigns.stats_dashboard_preparation) do
      reason = socket.assigns.stats_dashboard_pending_reason || socket.assigns.stats_dashboard_reason
      socket = assign(socket, stats_dashboard_reason: reason, stats_dashboard_pending_reason: nil)

      if reason == :automatic and LiveUpdatesHooks.paused?(socket) do
        hold_stats_dashboard(socket)
      else
        start_stats_dashboard(socket, socket.assigns.stats_dashboard_generation)
      end
    else
      socket
    end
  end

  defp stats_dashboard_request_reason(socket, reason) do
    if socket.assigns.stats_dashboard_pending_reason == :explicit, do: :explicit, else: reason
  end

  defp hold_stats_dashboard(socket) do
    socket
    |> assign(dashboard_loading?: false, stats_dashboard_rerun?: false)
    |> LiveUpdatesHooks.hold()
  end

  defp apply_stats_dashboard_result(socket, {:ok, dashboard}) do
    assign(socket,
      dashboard: dashboard,
      dashboard_loading?: false,
      filter_error: nil,
      stats_dashboard_rerun?: false
    )
  end

  # The figures still on screen belong to the filters in force, because a request
  # for other ones clears them first, so a failed rebuild leaves them there.
  defp apply_stats_dashboard_result(socket, {:error, error}) do
    assign(socket,
      dashboard_loading?: false,
      filter_error: error,
      stats_dashboard_rerun?: false
    )
  end

  defp reconcile_pool_subscriptions(socket, pool_ids) do
    if connected?(socket) do
      {socket, stale_pool_ids} =
        PoolEventSubscriptions.reconcile(socket, MapSet.new(pool_ids))

      socket
      |> PoolEventSubscriptions.maybe_cancel_timer_on_stale(
        stale_pool_ids,
        &cancel_stats_reload_timer/1
      )
    else
      socket
    end
  end

  defp schedule_stats_reload(socket) do
    if is_reference(socket.assigns[:stats_reload_timer]) do
      notify_stats_reload(:coalesced, socket.assigns.current_params)
      socket
    else
      schedule_new_stats_reload(socket)
    end
  end

  defp schedule_new_stats_reload(socket) do
    timer = Process.send_after(self(), :reload_stats_dashboard, @stats_reload_debounce_ms)
    notify_stats_reload(:scheduled, socket.assigns.current_params)
    assign(socket, :stats_reload_timer, timer)
  end

  defp cancel_stats_reload_timer(socket) do
    if is_reference(socket.assigns[:stats_reload_timer]) do
      Process.cancel_timer(socket.assigns.stats_reload_timer, async: false, info: false)
      notify_stats_reload(:cancelled, socket.assigns.current_params)
    end

    assign(socket, :stats_reload_timer, nil)
  end

  defp stats_event?(topics) when is_list(topics),
    do: Enum.any?(topics, &(&1 in @stats_event_topics))

  defp stats_event?(_topics), do: false

  defp notify_stats_reload(stage, params) do
    filters = stats_filters(params || %{})

    :telemetry.execute(
      @reload_telemetry_event,
      %{count: 1},
      %{stage: stage, window: telemetry_window(filters), scope: telemetry_scope(filters)}
    )
  end

  defp emit_dashboard_build_telemetry({:ok, _dashboard}, filters, duration) do
    :telemetry.execute(
      @dashboard_build_telemetry_event,
      %{count: 1, duration: duration},
      %{outcome: :ok, window: telemetry_window(filters), scope: telemetry_scope(filters)}
    )
  end

  defp emit_dashboard_build_telemetry({:error, error}, filters, duration) do
    :telemetry.execute(
      @dashboard_build_telemetry_event,
      %{count: 1, duration: duration},
      %{
        outcome: :error,
        window: telemetry_window(filters),
        scope: telemetry_scope(filters),
        error_code: telemetry_error_code(error)
      }
    )
  end

  defp telemetry_window(%{"window" => window}), do: telemetry_window(window)
  defp telemetry_window(%{window: window}), do: telemetry_window(window)
  defp telemetry_window(window) when window in @telemetry_windows, do: window
  defp telemetry_window(_window), do: "unknown"

  defp telemetry_scope(%{"pool_id" => pool_id}), do: telemetry_scope(pool_id)
  defp telemetry_scope(%{pool_id: pool_id}), do: telemetry_scope(pool_id)
  defp telemetry_scope(nil), do: "all_visible_pools"
  defp telemetry_scope(pool_id) when is_binary(pool_id) and pool_id != "", do: "selected_pool"
  defp telemetry_scope(_pool_id), do: "unknown"

  defp telemetry_error_code(%{code: code}), do: code

  defp stats_filters(params) do
    params = canonical_stats_params(params)

    %{
      "pool_id" => Map.get(params, "pool_id"),
      "window" => normalize_window(Map.get(params, "window"))
    }
    |> maybe_put_as_of(parse_as_of(Map.get(params, "as_of")))
  end

  defp maybe_put_as_of(filters, %DateTime{} = as_of), do: Map.put(filters, "as_of", as_of)
  defp maybe_put_as_of(filters, _as_of), do: filters

  defp parse_as_of(%DateTime{} = as_of), do: DateTime.truncate(as_of, :microsecond)

  defp parse_as_of(as_of) when is_binary(as_of) do
    case DateTime.from_iso8601(as_of) do
      {:ok, parsed, _offset} -> DateTime.truncate(parsed, :microsecond)
      {:error, _reason} -> nil
    end
  end

  defp parse_as_of(_as_of), do: nil

  defp stats_filter_form(filters) do
    filters
    |> filter_form_values()
    |> to_form(as: :filters)
  end

  defp filter_form_values(filters) do
    %{
      "pool_id" => Map.get(filters, :pool_id) || Map.get(filters, "pool_id") || "",
      "window" => Map.get(filters, :window) || Map.get(filters, "window") || "24h"
    }
  end

  defp canonical_stats_params(params) when is_map(params) do
    %{}
    |> maybe_put_param("pool_id", normalize_pool_id(Map.get(params, "pool_id")))
    |> maybe_put_window(normalize_window(Map.get(params, "window")))
    |> maybe_put_as_of_param(parse_as_of(Map.get(params, "as_of")))
  end

  defp canonical_stats_params(_params), do: %{}

  defp maybe_put_param(params, _key, nil), do: params
  defp maybe_put_param(params, key, value), do: Map.put(params, key, value)

  defp maybe_put_window(params, "24h"), do: params
  defp maybe_put_window(params, window), do: Map.put(params, "window", window)

  defp maybe_put_as_of_param(params, %DateTime{} = as_of) do
    Map.put(params, "as_of", serialize_as_of(as_of))
  end

  defp maybe_put_as_of_param(params, _as_of), do: params

  defp serialize_as_of(as_of) do
    as_of
    |> DateTime.truncate(:microsecond)
    |> Map.update!(:microsecond, fn {microsecond, _precision} -> {microsecond, 6} end)
    |> DateTime.to_iso8601()
  end

  defp normalize_pool_id(pool_id) when is_binary(pool_id), do: blank_to_nil(pool_id)
  defp normalize_pool_id(_pool_id), do: nil

  defp stats_path(socket, filter_params) do
    params =
      filter_params
      |> Map.new()
      |> preserve_current_as_of(socket.assigns.current_params)
      |> canonical_stats_params()

    ~p"/admin/stats?#{params}"
  end

  defp preserve_current_as_of(params, %{"as_of" => as_of}) do
    Map.put(params, "as_of", as_of)
  end

  defp preserve_current_as_of(params, _current_params), do: params

  defp canonicalize_stats_url(socket, params, canonical_params) do
    if connected?(socket) and params != canonical_params do
      push_patch(socket, to: ~p"/admin/stats?#{canonical_params}", replace: true)
    else
      socket
    end
  end

  defp pool_filter_options(%{pool_options: pool_options}) do
    case pool_options do
      [] -> []
      _pool_options -> PoolFilterComponents.pool_filter_options(pool_options)
    end
  end

  defp stats_pool_filter_selected([]) do
    %{
      label: gettext("No assigned Pools"),
      value: "",
      icon: "hero-server-stack",
      icon_class: "text-base-content/60",
      strategy_label: nil,
      status: nil,
      status_label: nil
    }
  end

  defp stats_pool_filter_selected(_options), do: nil

  defp stats_scope_label(%{selected_pool: %{name: name}}) when is_binary(name) and name != "",
    do: name

  defp stats_scope_label(_dashboard), do: gettext("all visible pools")

  defp window_options do
    [
      {ngettext("Last %{count} hour", "Last %{count} hours", 1), "1h"},
      {ngettext("Last %{count} hour", "Last %{count} hours", 5), "5h"},
      {ngettext("Last %{count} hour", "Last %{count} hours", 24), "24h"},
      {ngettext("Last %{count} day", "Last %{count} days", 7), "7d"}
    ]
  end

  defp selected_window_filter_label(filter_form) do
    selected_window = filter_form.params["window"] || "24h"

    window_options()
    |> Enum.find_value(ngettext("Last %{count} hour", "Last %{count} hours", 24), fn {label, window} ->
      if window == selected_window, do: label
    end)
  end

  defp load_failed?(%{code: :load_failed}), do: true
  defp load_failed?(_error), do: false

  defp stats_error_title(%{code: :load_failed}), do: gettext("Usage is temporarily unavailable")
  defp stats_error_title(_error), do: gettext("Filters were not applied")

  defp stats_error_message(%{code: :load_failed}, nil), do: gettext("Try again shortly.")
  defp stats_error_message(%{code: :load_failed}, _dashboard), do: gettext("Showing the last known usage.")
  defp stats_error_message(%{code: :unauthorized}, _dashboard), do: gettext("admin statistics require an authenticated operator")
  defp stats_error_message(%{code: :pool_not_found}, _dashboard), do: gettext("pool filter is not available")
  defp stats_error_message(%{code: :invalid_window}, _dashboard), do: gettext("window must be one of 1h, 5h, 24h, or 7d")
  defp stats_error_message(_error, _dashboard), do: gettext("statistics could not be loaded")

  defp stats_placeholder_description(true, _error), do: gettext("Building the dashboard for the Pools and window you picked.")
  defp stats_placeholder_description(false, %{code: :load_failed}), do: gettext("statistics could not be loaded")
  defp stats_placeholder_description(false, _error), do: gettext("Change filters or sign in with an operator account that can manage pools.")

  defp normalize_window(window) when window in ["1h", "5h", "24h", "7d"], do: window
  defp normalize_window(_window), do: "24h"

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
