defmodule CodexPoolerWeb.Admin.PoolsLive do
  use CodexPoolerWeb, :admin_live_view

  alias CodexPooler.Admin.{PoolTrafficGate, PoolWorkflow}
  alias CodexPooler.Catalog
  alias CodexPooler.Events
  alias CodexPooler.Gateway.Routing.CandidateEligibility
  alias CodexPooler.Pools
  alias CodexPooler.Pools.Routing, as: PoolRouting
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.LiveUpdatesHooks
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.Admin.PoolEventSubscriptions
  alias CodexPoolerWeb.Admin.PoolForm
  alias CodexPoolerWeb.Admin.PoolListComponents
  alias CodexPoolerWeb.Admin.PoolsReadModel
  alias CodexPoolerWeb.Admin.PoolWizardComponents

  @pool_event_topics ["model_sync", "pools", "upstreams", "usage"]
  @pool_traffic_refresh_delay_ms 1_000
  @pool_traffic_load_cooldown_ms 1_000
  @pool_traffic_fallback_refresh_ms 60_000
  @edit_pool_id_param "edit_pool_id"
  @pool_editor_step_param "step"

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: gettext("Pools"),
       pools: [],
       can_manage_pools?: false,
       creating_pool: false,
       editing_pool: nil,
       pool_editor_mode: nil,
       deleting_pool: nil,
       delete_form_version: 0,
       create_form: PoolForm.create_form(),
       edit_form: nil,
       edit_base: nil,
       model_serving_form: nil,
       model_serving_snapshot: nil,
       model_serving_models: [],
       model_serving_status: :idle,
       model_serving_dirty?: false,
       model_serving_sync_pending?: false,
       model_serving_pending_attrs: nil,
       model_serving_load_token: nil,
       delete_form: PoolForm.delete_form(),
       pool_wizard_step: "details",
       pool_filters: PoolForm.filter(),
       pool_filter_form: PoolForm.filter_form(),
       pool_filters_loaded?: false,
       pool_compat_panels: %{},
       pool_metrics: PoolsReadModel.empty_metrics(),
       data_load_warnings: [],
       subscribed_pool_events?: false,
       pool_traffic_dirty?: false,
       pool_traffic_refresh_timer: nil,
       pool_traffic_refresh_token: nil,
       traffic_pool_ids: [],
       pool_traffic_viewport_ids: MapSet.new(),
       pool_traffic_usage: nil,
       pool_traffic_loading?: true,
       pool_traffic_running?: false,
       pool_traffic_rerun?: false,
       pool_traffic_reason: :explicit,
       pool_traffic_pending_reason: nil,
       pool_traffic_cooldown_timer: nil,
       pool_traffic_cooldown_token: nil
     )
     |> NotificationCenterHooks.follow_viewer_visibility()
     |> maybe_start_connected_refresh()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    socket =
      socket
      |> apply_pool_filters(PoolForm.filter(params))
      |> apply_pool_editor_permalink(params)
      |> canonicalize_pool_url(params)

    {:noreply, socket}
  end

  @impl true
  def handle_event("open_create_pool", _params, socket) do
    case ensure_can_manage_pools(socket) do
      :ok ->
        {:noreply,
         socket
         |> assign(:creating_pool, true)
         |> assign(:create_form, PoolForm.create_form())
         |> assign(:pool_wizard_step, "details")
         |> clear_editing()
         |> clear_deleting()
         |> defer_pool_traffic_refresh()}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> close_create_dialog()}
    end
  end

  def handle_event("cancel_create", _params, socket) do
    {:noreply, socket |> close_create_dialog() |> flush_deferred_pool_traffic_refresh()}
  end

  def handle_event("create_pool", %{"wizard_step" => step, "pool" => attrs}, socket) when is_map(attrs) do
    with :ok <- ensure_can_manage_pools(socket),
         true <- socket.assigns.creating_pool do
      socket = assign(socket, :create_form, PoolForm.create_form(attrs))
      handle_event("pool_wizard_step", %{"step" => step}, socket)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("create_pool", %{"wizard_step" => _step}, socket), do: {:noreply, socket}

  def handle_event("create_pool", %{"pool" => pool_params}, socket) do
    with :ok <- ensure_can_manage_pools(socket),
         {:ok, _pool} <-
           PoolWorkflow.create_pool_with_related_settings(
             socket.assigns.current_scope,
             pool_params
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Pool created"))
       |> clear_pool_traffic_refresh()
       |> close_create_dialog()
       |> load_structural()
       |> start_pool_traffic_load()}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(changeset))
         |> assign(:creating_pool, true)
         |> assign(
           :create_form,
           PoolForm.create_form(pool_params, PoolForm.changeset_errors(changeset))
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> assign(:creating_pool, true)
         |> assign(:create_form, PoolForm.create_form(pool_params))}
    end
  end

  def handle_event("edit_pool", %{"id" => pool_id}, socket) do
    case editable_pool(socket, pool_id) do
      {:ok, pool} ->
        {:noreply,
         push_patch(socket,
           to: pool_path(socket.assigns.pool_filters, pool, "details")
         )}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("edit_pool_models", %{"id" => pool_id}, socket) do
    case find_pool(socket, pool_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Pool was not found"))}

      pool ->
        case ensure_can_operate_pool(socket, pool) do
          :ok ->
            {:noreply,
             socket
             |> close_create_dialog()
             |> assign(:editing_pool, pool)
             |> assign(:pool_editor_mode, :models)
             |> assign_stored_edit_form(pool)
             |> assign(:pool_wizard_step, "models")
             |> clear_deleting()
             |> begin_model_serving_load(pool)
             |> defer_pool_traffic_refresh()}

          {:error, reason} ->
            {:noreply, put_flash(socket, :error, error_message(reason))}
        end
    end
  end

  def handle_event("pool_wizard_step", %{"step" => step}, socket) do
    mode =
      cond do
        socket.assigns.creating_pool -> :create
        socket.assigns.pool_editor_mode == :models -> :models
        true -> :edit
      end

    step = PoolWizardComponents.normalize_step(step, mode)

    if mode == :edit && socket.assigns.editing_pool do
      {:noreply,
       push_patch(socket,
         to: pool_path(socket.assigns.pool_filters, socket.assigns.editing_pool, step)
       )}
    else
      {:noreply, assign(socket, :pool_wizard_step, step)}
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    permalink_editor? = socket.assigns.pool_editor_mode == :edit
    socket = socket |> clear_editing() |> flush_deferred_pool_traffic_refresh()

    if permalink_editor? do
      {:noreply, push_patch(socket, to: pool_path(socket.assigns.pool_filters))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save_pool", %{"wizard_step" => step, "pool_edit" => attrs}, socket) when is_map(attrs) do
    with :ok <- ensure_can_manage_pools(socket),
         %{id: pool_id} = pool <- socket.assigns.editing_pool do
      form = PoolForm.edit_form(pool, Map.put(attrs, "id", pool_id))
      socket = assign(socket, :edit_form, form)
      handle_event("pool_wizard_step", %{"step" => step}, socket)
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("save_pool", %{"wizard_step" => _step}, socket), do: {:noreply, socket}

  def handle_event("save_pool", %{"pool_edit" => pool_params}, socket) do
    pool_id = pool_params["id"]

    with :ok <- ensure_can_manage_pools(socket),
         {:ok, pool} <-
           PoolWorkflow.update_pool_with_related_settings(
             socket.assigns.current_scope,
             pool_id,
             pool_params,
             edit_base: editor_base(socket, pool_id)
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Pool updated"))
       |> clear_pool_traffic_refresh()
       |> show_saved_pool(pool)
       |> load_structural()
       |> start_pool_traffic_load()}
    else
      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(changeset))
         |> assign(
           :edit_form,
           PoolForm.edit_form(
             socket.assigns.editing_pool,
             pool_params,
             PoolForm.changeset_errors(changeset)
           )
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> assign(:edit_form, PoolForm.edit_form(socket.assigns.editing_pool, pool_params))}
    end
  end

  def handle_event(
        "validate_pool_model_serving",
        %{"pool_model_serving" => attrs},
        socket
      ) do
    if socket.assigns.editing_pool && socket.assigns.model_serving_snapshot do
      {:noreply,
       socket
       |> assign(
         :model_serving_form,
         PoolForm.model_serving_form(
           socket.assigns.model_serving_snapshot,
           socket.assigns.model_serving_models,
           attrs
         )
       )
       |> assign(model_serving_dirty?: true, model_serving_pending_attrs: attrs)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("save_pool_model_serving", %{"pool_model_serving" => attrs}, socket) do
    submission = PoolForm.model_serving_submission(attrs)
    pool = socket.assigns.editing_pool

    with %{} <- pool,
         :ok <- ensure_can_operate_pool(socket, pool),
         {:ok, _result} <-
           Pools.update_model_serving_modes(
             socket.assigns.current_scope,
             pool,
             submission.rows,
             submission.revision
           ) do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Model serving modes updated"))
       |> clear_pool_traffic_refresh()
       |> assign(pool_wizard_step: "models", model_serving_dirty?: false)
       |> begin_model_serving_load(pool, reset?: false)}
    else
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Pool was not found"))}

      {:error, reason} ->
        socket = put_flash(socket, :error, error_message(reason))

        if match?(%{code: :stale_revision}, reason) do
          {:noreply,
           socket
           |> assign(pool_wizard_step: "models", model_serving_dirty?: true)
           |> begin_model_serving_load(pool, reset?: false, pending_attrs: attrs)}
        else
          socket = reproject_model_serving_error(socket, attrs)

          {:noreply,
           assign(socket,
             pool_wizard_step: "models",
             model_serving_status: model_serving_error_status(reason),
             model_serving_dirty?: true,
             model_serving_pending_attrs: attrs
           )}
        end
    end
  end

  def handle_event("toggle_pool_compat_panel", %{"pool-id" => pool_id, "flag" => flag}, socket) do
    with {:ok, _label} <- compat_flag_label(flag),
         {:ok, _pool_row} <- fetch_pool_row(socket, pool_id) do
      panels =
        case Map.get(socket.assigns.pool_compat_panels, pool_id) do
          ^flag -> Map.delete(socket.assigns.pool_compat_panels, pool_id)
          _other -> Map.put(socket.assigns.pool_compat_panels, pool_id, flag)
        end

      {:noreply, assign(socket, :pool_compat_panels, panels)}
    else
      {:error, _reason} -> {:noreply, socket}
    end
  end

  def handle_event("toggle_pool_compat_flag", %{"pool-id" => pool_id, "flag" => flag}, socket) do
    with {:ok, flag_label} <- compat_flag_label(flag),
         :ok <- ensure_can_manage_pools(socket),
         {:ok, pool_row} <- fetch_pool_row(socket, pool_id),
         enabled? = pool_row.compat_flags[String.to_existing_atom(flag)] != true,
         {:ok, _settings} <-
           PoolRouting.update_routing_settings(
             socket.assigns.current_scope,
             pool_row.pool,
             %{flag => enabled?}
           ) do
      state_label = if enabled?, do: gettext("enabled"), else: gettext("disabled")

      {:noreply,
       socket
       |> put_flash(:info, gettext("%{flag} %{state} on %{pool}", flag: flag_label, state: state_label, pool: pool_row.pool.name))
       |> load_structural()}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> load_structural()}
    end
  end

  def handle_event("delete_pool", %{"id" => pool_id}, socket) do
    case find_pool(socket, pool_id) do
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Pool was not found"))}

      pool ->
        {:noreply,
         socket
         |> close_create_dialog()
         |> clear_editing()
         |> assign(:deleting_pool, pool)
         |> assign(:delete_form, PoolForm.delete_form(pool))
         |> update(:delete_form_version, &(&1 + 1))
         |> defer_pool_traffic_refresh()}
    end
  end

  def handle_event("cancel_delete", _params, socket) do
    {:noreply, socket |> clear_deleting() |> flush_deferred_pool_traffic_refresh()}
  end

  def handle_event("confirm_delete_pool", %{"pool_delete" => pool_params}, socket) do
    pool_id = pool_params["id"]
    confirmation_slug = pool_params["confirmation_slug"]

    with :ok <- ensure_can_manage_pools(socket),
         {status, _pool} when status in [:ok, :deleting] <-
           Pools.delete_archived_pool(socket.assigns.current_scope, pool_id, confirmation_slug) do
      # A Pool with a large history is deleted by a background job; its card shows it as
      # deleting until the job removes it (findings#206 row 206-550).
      message =
        if status == :ok,
          do: gettext("Pool deleted"),
          else: gettext("Pool deletion started. The Pool disappears once its request history has been removed.")

      {:noreply,
       socket
       |> put_flash(:info, message)
       |> clear_pool_traffic_refresh()
       |> clear_deleting()
       |> load_structural()
       |> start_pool_traffic_load()}
    else
      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> assign(:delete_form, PoolForm.delete_form(socket.assigns.deleting_pool))
         |> update(:delete_form_version, &(&1 + 1))}
    end
  end

  # A disabled or archived Pool is restored to active from its card; the
  # editor opens only active Pools (findings#206 row 206-318). The status
  # change is owner-only, audited, and invalidates the notification centers
  # inside `Pools.change_pool_status/3`. The Pool is re-read first, so a card
  # that is behind another owner's reactivation changes nothing.
  def handle_event("reactivate_pool", %{"id" => pool_id}, socket) do
    with :ok <- ensure_can_manage_pools(socket),
         %{} = listed_pool <- find_pool(socket, pool_id),
         :ok <- ensure_inactive_pool(Pools.get_pool(listed_pool.id)),
         {:ok, _pool} <- Pools.change_pool_status(socket.assigns.current_scope, listed_pool.id, "active") do
      {:noreply,
       socket
       |> put_flash(:info, gettext("Pool reactivated"))
       |> clear_pool_traffic_refresh()
       |> load_structural()
       |> start_pool_traffic_load()}
    else
      nil ->
        {:noreply, put_flash(socket, :error, gettext("Pool was not found"))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> load_structural()}
    end
  end

  def handle_event("filter_pools", %{"pool_filters" => filter_params}, socket) do
    filters = PoolForm.filter(filter_params)

    {:noreply,
     push_patch(socket,
       to: pool_path(filters, current_permalink_editor(socket), socket.assigns.pool_wizard_step),
       replace: true
     )}
  end

  def handle_event("clear_pool_query_filter", _params, socket) do
    filters = PoolForm.filter(Map.put(socket.assigns.pool_filters, "query", ""))

    {:noreply,
     push_patch(socket,
       to: pool_path(filters, current_permalink_editor(socket), socket.assigns.pool_wizard_step),
       replace: true
     )}
  end

  def handle_event("select_pool_status_filter", %{"status" => status}, socket) do
    filters = PoolForm.filter(Map.put(socket.assigns.pool_filters, "status", status))

    {:noreply,
     push_patch(socket,
       to: pool_path(filters, current_permalink_editor(socket), socket.assigns.pool_wizard_step)
     )}
  end

  def handle_event("select_pool_traffic_window_filter", %{"window" => window}, socket) do
    filters = PoolForm.filter(Map.put(socket.assigns.pool_filters, "traffic_window", window))

    {:noreply,
     push_patch(socket,
       to: pool_path(filters, current_permalink_editor(socket), socket.assigns.pool_wizard_step)
     )}
  end

  def handle_event(
        "set_pool_traffic_visibility",
        %{"pool_id" => pool_id, "visible" => visible} = params,
        socket
      )
      when map_size(params) == 2 and is_binary(pool_id) and is_boolean(visible) do
    if rendered_pool_id?(socket, pool_id) do
      previous_eligible_ids = eligible_pool_traffic_ids(socket)

      socket =
        socket
        |> update_pool_traffic_visibility(pool_id, visible)
        |> prune_pool_traffic_state()
        |> apply_pool_traffic()
        |> reconcile_pool_histogram_states(:loading)

      if eligible_pool_traffic_ids(socket) == previous_eligible_ids do
        {:noreply, socket}
      else
        {:noreply, start_pool_traffic_load(socket)}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("set_pool_traffic_visibility", _params, socket), do: {:noreply, socket}

  @impl true
  def handle_info({Events, %{pool_id: pool_id, topics: topics}}, socket) do
    case pool_event_kind(topics, pool_id) do
      :model_sync -> {:noreply, reload_model_serving_or_defer(socket, pool_id)}
      :lifecycle -> {:noreply, reload_pools_or_defer(socket, :automatic)}
      :usage -> {:noreply, schedule_pool_traffic_refresh(socket)}
      :ignore -> {:noreply, socket}
    end
  end

  def handle_info({:refresh_pool_traffic, refresh_token}, socket) do
    cond do
      socket.assigns.pool_traffic_refresh_token != refresh_token ->
        {:noreply, socket}

      # A debounce armed before the operator paused must not redraw the panel
      # they paused to read.
      LiveUpdatesHooks.paused?(socket) ->
        {:noreply, socket |> clear_pool_traffic_refresh() |> LiveUpdatesHooks.hold()}

      true ->
        {:noreply, socket |> clear_pool_traffic_refresh() |> start_pool_traffic_load(:automatic)}
    end
  end

  def handle_info({:pool_traffic_cooldown_elapsed, cooldown_token}, socket) do
    if socket.assigns.pool_traffic_cooldown_token == cooldown_token do
      socket =
        assign(socket,
          pool_traffic_cooldown_timer: nil,
          pool_traffic_cooldown_token: nil
        )

      if socket.assigns.pool_traffic_rerun? do
        {:noreply, start_pool_traffic_load(socket, socket.assigns.pool_traffic_pending_reason || :automatic)}
      else
        {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # Gateway usage events remain the fast path. This conservative fallback lets
  # rolling-window rows age out, and retries a failed async read, even when the
  # instance is otherwise quiet. It keeps ticking while paused so resume can
  # catch up immediately, but the refresh itself stays behind the global gate.
  def handle_info(:fallback_refresh_pool_traffic, socket) do
    schedule_pool_traffic_fallback_refresh()
    LiveUpdatesHooks.unless_paused(socket, &start_pool_traffic_load(&1, :automatic))
  end

  # Cancelling the timer, not clearing the refresh: a replayed usage event has
  # just armed the traffic debounce and leaving its token alive lets it fire a
  # second async load behind this one, but `pool_traffic_dirty?` is not part of
  # that — it is how a lifecycle event deferred behind an open dialog is
  # remembered until the dialog closes. Clearing it here dropped the structural
  # reload that deferral was protecting.
  def handle_info(:live_updates_resumed, socket) do
    {:noreply, socket |> cancel_pool_traffic_refresh_timer() |> start_pool_traffic_load(:automatic)}
  end

  # The viewer's role or visible Pools changed while the page is open: a
  # demoted owner loses the owner controls and the Pools it no longer sees, a
  # newly assigned admin gets the new Pool's card (findings#206 row 206-325).
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket) do
    {:noreply, follow_viewer_visibility_change(socket)}
  end

  def handle_info(_message, socket), do: {:noreply, socket}

  @impl true
  def handle_async(
        {:pool_model_serving, load_token, pool_id},
        {:ok, {:ok, data}},
        socket
      ) do
    if socket.assigns.model_serving_load_token == load_token and
         match?(%{id: ^pool_id}, socket.assigns.editing_pool) do
      {:noreply, apply_model_serving_load(socket, data)}
    else
      {:noreply, socket}
    end
  end

  def handle_async(
        {:pool_model_serving, load_token, pool_id},
        result,
        socket
      )
      when result in [{:ok, {:error, :load_failed}}, {:exit, :normal}] do
    if socket.assigns.model_serving_load_token == load_token and
         match?(%{id: ^pool_id}, socket.assigns.editing_pool) do
      {:noreply, model_serving_load_error(socket)}
    else
      {:noreply, socket}
    end
  end

  def handle_async({:pool_model_serving, load_token, pool_id}, {:exit, _reason}, socket) do
    if socket.assigns.model_serving_load_token == load_token and
         match?(%{id: ^pool_id}, socket.assigns.editing_pool) do
      {:noreply, model_serving_load_error(socket)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_async(:pool_traffic, {:ok, {:ok, traffic, cooldown_ms}}, socket) do
    complete_pool_traffic(socket, cooldown_ms, fn socket ->
      if traffic.traffic_window == current_traffic_window(socket) do
        eligible_ids = eligible_pool_traffic_ids(socket)
        active_result_ids = MapSet.intersection(traffic.eligible_pool_ids, eligible_ids)
        usage = filter_pool_traffic_histograms(traffic.usage, active_result_ids)

        socket
        |> assign(pool_traffic_usage: usage, pool_traffic_loading?: false)
        |> apply_pool_traffic()
        |> reconcile_pool_histogram_states(:loading)
      else
        # A newer window request keeps its own reason behind this cooldown.
        queue_pool_traffic_load(socket, socket.assigns.pool_traffic_reason)
      end
    end)
  end

  def handle_async(:pool_traffic, {:ok, {:busy, retry_after_ms}}, socket) do
    complete_pool_traffic(socket, retry_after_ms, &queue_pool_traffic_load(&1, &1.assigns.pool_traffic_reason))
  end

  def handle_async(:pool_traffic, {:ok, {:error, :stale_owner}}, socket) do
    complete_pool_traffic(socket, @pool_traffic_load_cooldown_ms, &queue_pool_traffic_load(&1, &1.assigns.pool_traffic_reason))
  end

  def handle_async(:pool_traffic, {:ok, {:error, :gate_unavailable}}, socket) do
    complete_pool_traffic(socket, @pool_traffic_load_cooldown_ms, &pool_traffic_load_error/1)
  end

  def handle_async(:pool_traffic, {:exit, _reason}, socket) do
    complete_pool_traffic(socket, @pool_traffic_load_cooldown_ms, &pool_traffic_load_error/1)
  end

  defp complete_pool_traffic(socket, cooldown_ms, apply_result) do
    socket = socket |> assign(:pool_traffic_running?, false) |> schedule_pool_traffic_load_cooldown(cooldown_ms)

    if socket.assigns.pool_traffic_reason == :automatic and LiveUpdatesHooks.paused?(socket) do
      {:noreply, socket |> assign(:pool_traffic_loading?, false) |> LiveUpdatesHooks.hold()}
    else
      {:noreply, apply_result.(socket)}
    end
  end

  defp pool_event_kind(topics, pool_id) when is_list(topics) and is_binary(pool_id) do
    case Events.validate_topics(topics) do
      {:ok, topics} ->
        cond do
          "model_sync" in topics -> :model_sync
          Enum.any?(topics, &(&1 in ["pools", "upstreams"])) -> :lifecycle
          "usage" in topics -> :usage
          true -> :ignore
        end

      {:error, :invalid_topics} ->
        :ignore
    end
  end

  defp pool_event_kind(_topics, _pool_id), do: :ignore

  @impl true
  def render(assigns) do
    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:pools}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <section id="admin-pools-live" class="grid min-w-0 gap-6">
        <AdminComponents.page_header
          id="pool-page-header"
          title={gettext("Pools")}
          description={gettext("A Pool groups upstream accounts behind shared API keys, routing, and serving modes.")}
        >
          <:actions>
            <AdminComponents.action_button
              :if={@can_manage_pools?}
              id="pools-page-create-action"
              icon="hero-plus"
              label={gettext("Create Pool")}
              phx-click="open_create_pool"
              size={:md}
              variant={:primary}
            />
          </:actions>
        </AdminComponents.page_header>

        <div
          :for={warning <- @data_load_warnings}
          id={"pool-data-load-warning-#{warning.id}"}
          class="alert alert-warning items-start"
        >
          <.icon name="hero-exclamation-triangle" class="size-5" />
          <div class="grid gap-1">
            <p class="font-semibold">{warning.title}</p>
            <p class="text-sm">{warning.message}</p>
          </div>
        </div>

        <AdminComponents.metric_strip id="pool-metrics" compact_mobile>
          <AdminComponents.metric_card
            id="pool-metric-total"
            icon="hero-server-stack"
            label={gettext("Total pools")}
            value={@pool_metrics.total_count}
            compact_mobile
          />
          <AdminComponents.metric_card
            id="pool-metric-upstreams"
            icon="hero-cloud-arrow-up"
            label={gettext("Upstream accounts")}
            value={@pool_metrics.upstream_count}
            tone={:primary}
            compact_mobile
          />
          <AdminComponents.metric_card
            id="pool-metric-api-keys"
            icon="hero-key"
            label={gettext("API keys")}
            value={@pool_metrics.api_key_count}
            compact_mobile
          />
          <AdminComponents.metric_card
            id="pool-metric-requests"
            icon="hero-arrow-path"
            label={gettext("Requests %{window}", window: @pool_metrics.traffic_window_label)}
            value={
              pool_traffic_metric_value(
                @pool_traffic_loading?,
                PoolsReadModel.format_metric_integer(@pool_metrics.request_count)
              )
            }
            compact_mobile
          />
          <AdminComponents.metric_card
            id="pool-metric-tokens-per-sec"
            icon="hero-bolt"
            label={gettext("TPS %{window}", window: @pool_metrics.traffic_window_label)}
            value={
              pool_traffic_metric_value(
                @pool_traffic_loading?,
                PoolsReadModel.format_metric_rate(@pool_metrics.tokens_per_second)
              )
            }
            tone={:primary}
            compact_mobile
          />
        </AdminComponents.metric_strip>

        <PoolWizardComponents.pool_wizard
          :if={@can_manage_pools? && @creating_pool}
          mode={:create}
          form={@create_form}
          current_step={@pool_wizard_step}
          upstream_options={@upstream_identity_options}
          api_key_options={@api_key_options}
          model_serving_form={nil}
          model_serving_status={:idle}
          model_serving_dirty?={false}
          model_serving_sync_pending?={false}
        />

        <PoolWizardComponents.pool_wizard
          :if={@editing_pool}
          mode={@pool_editor_mode || :edit}
          form={@edit_form}
          current_step={@pool_wizard_step}
          upstream_options={PoolForm.edit_upstream_identity_options(@editing_pool, @upstream_identity_options)}
          api_key_options={@api_key_options}
          own_api_key_ids={PoolForm.own_api_key_ids(@edit_base)}
          model_serving_form={@model_serving_form}
          model_serving_status={@model_serving_status}
          model_serving_dirty?={@model_serving_dirty?}
          model_serving_sync_pending?={@model_serving_sync_pending?}
        />

        <PoolListComponents.pool_inventory
          deleting_pool={@deleting_pool}
          delete_form={@delete_form}
          delete_form_version={@delete_form_version}
          pool_filter_form={@pool_filter_form}
          pools={@pools}
          can_manage_pools?={@can_manage_pools?}
          can_operate_pools?={@can_operate_pools?}
          compat_panel_views={@pool_compat_panels}
        />
      </section>
    </AdminComponents.admin_shell>
    """
  end

  defp load_structural(socket) do
    page_state =
      PoolsReadModel.load_structural(
        socket.assigns.current_scope,
        socket.assigns.pool_filters
      )

    socket
    |> assign(page_state)
    |> maybe_subscribe_pool_events(page_state.pools)
    |> prune_pool_traffic_state()
    |> apply_pool_traffic()
    |> reconcile_pool_histogram_states(:loading)
  end

  defp apply_pool_filters(socket, filters) do
    initial_transition? = not socket.assigns.pool_filters_loaded?
    previous_filters = pool_filter_tuple(socket.assigns.pool_filters)
    next_filters = pool_filter_tuple(filters)

    socket =
      socket
      |> assign(:pool_filters, filters)
      |> assign(:pool_filter_form, PoolForm.filter_form(filters))
      |> assign(:pool_filters_loaded?, true)

    cond do
      initial_transition? ->
        socket
        |> load_structural()
        |> start_pool_traffic_load()

      next_filters == previous_filters ->
        socket

      elem(next_filters, 2) != elem(previous_filters, 2) ->
        socket
        |> assign(pool_traffic_usage: nil, pool_traffic_loading?: true)
        |> load_structural()
        |> start_pool_traffic_load()

      true ->
        load_structural(socket)
    end
  end

  defp pool_filter_tuple(filters) do
    {Map.fetch!(filters, "query"), Map.fetch!(filters, "status"), Map.fetch!(filters, "traffic_window")}
  end

  # The traffic aggregate is the expensive read; running it on this process
  # would queue clicks and dialog opens behind it. One task at a time, followed
  # by a PostgreSQL-shared operator gate: extra requests in either phase
  # coalesce into a single re-run that reads the latest eligible set.
  defp start_pool_traffic_load(socket, reason \\ :explicit) do
    reason = pool_traffic_request_reason(socket, reason)

    cond do
      not connected?(socket) ->
        socket

      reason == :automatic and LiveUpdatesHooks.paused?(socket) ->
        socket
        |> assign(pool_traffic_rerun?: false, pool_traffic_pending_reason: nil)
        |> LiveUpdatesHooks.hold()

      socket.assigns.pool_traffic_running? ->
        queue_pool_traffic_load(socket, reason)

      is_reference(socket.assigns.pool_traffic_cooldown_timer) ->
        queue_pool_traffic_load(socket, reason)

      true ->
        begin_pool_traffic_load(socket, reason)
    end
  end

  defp begin_pool_traffic_load(socket, reason) do
    pool_ids = socket.assigns.traffic_pool_ids
    eligible_pool_ids = eligible_pool_traffic_ids(socket)
    traffic_window = current_traffic_window(socket)
    current_scope = socket.assigns.current_scope
    owner_token = Ecto.UUID.generate()
    locale = Gettext.get_locale()

    socket
    |> assign(pool_traffic_running?: true, pool_traffic_rerun?: false, pool_traffic_reason: reason, pool_traffic_pending_reason: nil)
    |> reconcile_pool_histogram_states(:loading)
    |> start_async(:pool_traffic, fn ->
      Gettext.with_locale(locale, fn ->
        load_pool_traffic(
          current_scope,
          owner_token,
          pool_ids,
          eligible_pool_ids,
          traffic_window
        )
      end)
    end)
  end

  defp queue_pool_traffic_load(socket, reason) do
    assign(socket, pool_traffic_rerun?: true, pool_traffic_pending_reason: pool_traffic_request_reason(socket, reason))
  end

  defp pool_traffic_request_reason(socket, reason) do
    if socket.assigns.pool_traffic_pending_reason == :explicit, do: :explicit, else: reason
  end

  defp load_pool_traffic(current_scope, owner_token, pool_ids, eligible_pool_ids, traffic_window) do
    PoolTrafficGate.run(current_scope, owner_token, fn ->
      pool_ids
      |> PoolsReadModel.traffic_metrics(MapSet.to_list(eligible_pool_ids), traffic_window)
      |> Map.put(:eligible_pool_ids, eligible_pool_ids)
    end)
  end

  defp schedule_pool_traffic_load_cooldown(socket, cooldown_ms)
       when is_integer(cooldown_ms) and cooldown_ms > 0 do
    case socket.assigns.pool_traffic_cooldown_timer do
      timer_ref when is_reference(timer_ref) ->
        socket

      nil ->
        cooldown_token = make_ref()

        timer_ref =
          Process.send_after(
            self(),
            {:pool_traffic_cooldown_elapsed, cooldown_token},
            cooldown_ms
          )

        assign(socket,
          pool_traffic_cooldown_timer: timer_ref,
          pool_traffic_cooldown_token: cooldown_token
        )
    end
  end

  defp pool_traffic_load_error(socket) do
    if socket.assigns.pool_traffic_rerun? do
      socket
    else
      # Without merged usage the structural zeros are placeholders, not data:
      # keep the loading affordance instead of presenting them as settled.
      socket
      |> assign(:pool_traffic_loading?, is_nil(socket.assigns.pool_traffic_usage))
      |> reconcile_pool_histogram_states(:error)
    end
  end

  defp maybe_start_connected_refresh(socket) do
    if connected?(socket) do
      schedule_pool_traffic_fallback_refresh()
    end

    socket
  end

  defp schedule_pool_traffic_fallback_refresh do
    Process.send_after(
      self(),
      :fallback_refresh_pool_traffic,
      @pool_traffic_fallback_refresh_ms
    )
  end

  defp apply_pool_traffic(socket) do
    case socket.assigns.pool_traffic_usage do
      nil ->
        socket

      usage_by_pool_id ->
        {pools, pool_metrics} =
          PoolsReadModel.merge_traffic(
            socket.assigns.pools,
            socket.assigns.pool_metrics,
            usage_by_pool_id,
            socket.assigns.traffic_pool_ids
          )

        assign(socket, pools: pools, pool_metrics: pool_metrics)
    end
  end

  defp reconcile_pool_histogram_states(socket, missing_state) do
    assign(
      socket,
      :pools,
      PoolsReadModel.reconcile_histogram_states(
        socket.assigns.pools,
        eligible_pool_traffic_ids(socket),
        missing_state
      )
    )
  end

  defp update_pool_traffic_visibility(socket, pool_id, visible) do
    assign(
      socket,
      :pool_traffic_viewport_ids,
      update_pool_id_set(socket.assigns.pool_traffic_viewport_ids, pool_id, visible)
    )
  end

  defp update_pool_id_set(pool_ids, pool_id, true), do: MapSet.put(pool_ids, pool_id)
  defp update_pool_id_set(pool_ids, pool_id, false), do: MapSet.delete(pool_ids, pool_id)

  defp eligible_pool_traffic_ids(socket) do
    socket.assigns.pool_traffic_viewport_ids
    |> MapSet.intersection(rendered_pool_ids(socket))
  end

  defp rendered_pool_ids(socket) do
    socket.assigns.pools
    |> Enum.map(& &1.pool.id)
    |> MapSet.new()
  end

  defp rendered_pool_id?(socket, pool_id), do: MapSet.member?(rendered_pool_ids(socket), pool_id)

  defp prune_pool_traffic_state(socket) do
    rendered_ids = rendered_pool_ids(socket)

    socket =
      assign(socket,
        pool_traffic_viewport_ids: MapSet.intersection(socket.assigns.pool_traffic_viewport_ids, rendered_ids)
      )

    eligible_ids = eligible_pool_traffic_ids(socket)

    update(socket, :pool_traffic_usage, fn
      nil -> nil
      usage -> filter_pool_traffic_histograms(usage, eligible_ids)
    end)
  end

  defp filter_pool_traffic_histograms(usage, eligible_ids) do
    Map.update!(usage, :histogram_by_pool_id, fn histograms ->
      Map.filter(histograms, fn {pool_id, _histogram} ->
        MapSet.member?(eligible_ids, pool_id)
      end)
    end)
  end

  defp current_traffic_window(socket),
    do: Map.get(socket.assigns.pool_filters, "traffic_window", "24h")

  defp apply_pool_editor_permalink(socket, %{@edit_pool_id_param => pool_id} = params)
       when is_binary(pool_id) do
    step =
      params
      |> Map.get(@pool_editor_step_param, "details")
      |> PoolWizardComponents.normalize_step(:edit)

    case editable_pool(socket, pool_id) do
      {:ok, pool} ->
        open_pool_editor(socket, pool, step)

      {:error, _reason} ->
        clear_invalid_pool_editor_permalink(socket)
    end
  end

  defp apply_pool_editor_permalink(socket, _params) do
    if socket.assigns.pool_editor_mode == :edit do
      socket
      |> clear_editing()
      |> flush_deferred_pool_traffic_refresh()
    else
      socket
    end
  end

  defp open_pool_editor(socket, pool, step) do
    if match?(%{id: pool_id} when pool_id == pool.id, socket.assigns.editing_pool) &&
         socket.assigns.pool_editor_mode == :edit do
      assign(socket, :pool_wizard_step, step)
    else
      socket
      |> close_create_dialog()
      |> assign(:editing_pool, pool)
      |> assign(:pool_editor_mode, :edit)
      |> assign_stored_edit_form(pool)
      |> assign(:pool_wizard_step, step)
      |> clear_deleting()
      |> maybe_begin_model_serving_load(pool)
      |> defer_pool_traffic_refresh()
    end
  end

  defp maybe_begin_model_serving_load(socket, pool) do
    if connected?(socket), do: begin_model_serving_load(socket, pool), else: socket
  end

  defp clear_invalid_pool_editor_permalink(socket) do
    if socket.assigns.pool_editor_mode == :edit do
      socket
      |> clear_editing()
      |> flush_deferred_pool_traffic_refresh()
    else
      socket
    end
  end

  defp editable_pool(socket, pool_id) do
    with {:ok, pools} <- Pools.list_pools_for_management(socket.assigns.current_scope),
         %{} = pool <- Enum.find(pools, &(&1.id == pool_id)),
         {:ok, _decision} <-
           Pools.require_capability(
             socket.assigns.current_scope,
             Pools.capability(:pool_manage),
             pool_id: pool.id
           ) do
      {:ok, pool}
    else
      nil -> {:error, %{message: "Pool was not found"}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp canonicalize_pool_url(socket, params) do
    canonical_params =
      canonical_pool_params(
        socket.assigns.pool_filters,
        current_permalink_editor(socket),
        socket.assigns.pool_wizard_step
      )

    if connected?(socket) && params != canonical_params do
      push_patch(socket,
        to:
          pool_path(
            socket.assigns.pool_filters,
            current_permalink_editor(socket),
            socket.assigns.pool_wizard_step
          ),
        replace: true
      )
    else
      socket
    end
  end

  defp pool_path(filters, editing_pool \\ nil, step \\ "details") do
    params = canonical_pool_params(filters, editing_pool, step)
    ~p"/admin/pools?#{params}"
  end

  defp canonical_pool_params(filters, %{id: pool_id}, step) when is_binary(pool_id) do
    filters
    |> PoolForm.query_params()
    |> Map.put(@edit_pool_id_param, pool_id)
    |> Map.put(@pool_editor_step_param, PoolWizardComponents.normalize_step(step, :edit))
  end

  defp canonical_pool_params(filters, _editing_pool, _step),
    do: PoolForm.query_params(filters)

  defp current_permalink_editor(socket) do
    if socket.assigns.pool_editor_mode == :edit, do: socket.assigns.editing_pool
  end

  defp maybe_subscribe_pool_events(socket, pool_rows) do
    pool_rows
    |> Enum.map(& &1.pool.id)
    |> MapSet.new()
    |> then(fn target_pool_ids ->
      {socket, _stale_pool_ids} =
        PoolEventSubscriptions.reconcile(socket, target_pool_ids, @pool_event_topics)

      socket
    end)
  end

  defp ensure_can_manage_pools(socket) do
    if Pools.can_manage_pools?(socket.assigns.current_scope) do
      :ok
    else
      {:error, %{message: "Pool management is not available for this session"}}
    end
  end

  defp ensure_inactive_pool(%{status: status}) when status in ["disabled", "archived"], do: :ok
  defp ensure_inactive_pool(%{status: "active"}), do: {:error, %{message: "Pool is already active"}}
  defp ensure_inactive_pool(nil), do: {:error, %{message: "Pool was not found"}}

  defp ensure_can_operate_pool(socket, pool) do
    case Pools.require_capability(
           socket.assigns.current_scope,
           Pools.capability(:pool_operate),
           pool_id: pool.id
         ) do
      {:ok, _decision} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp find_pool(socket, pool_id) when is_binary(pool_id) do
    socket.assigns.pools
    |> Enum.find(&(&1.pool.id == pool_id))
    |> case do
      nil -> nil
      pool_row -> pool_row.pool
    end
  end

  defp find_pool(_socket, _pool_id), do: nil

  defp compat_flag_labels do
    %{
      "v1_compatibility_enabled" => gettext("/v1 compatibility"),
      "allow_image_generation" => gettext("Allow Image Generation"),
      "allow_audio_transcription" => gettext("Allow Audio Transcription")
    }
  end

  defp compat_flag_label(flag) do
    case Map.fetch(compat_flag_labels(), flag) do
      {:ok, label} -> {:ok, label}
      :error -> {:error, %{message: "unsupported pool option"}}
    end
  end

  defp fetch_pool_row(socket, pool_id) when is_binary(pool_id) do
    socket.assigns.pools
    |> Enum.find(&(&1.pool.id == pool_id))
    |> case do
      nil -> {:error, %{message: "Pool was not found"}}
      pool_row -> {:ok, pool_row}
    end
  end

  defp fetch_pool_row(_socket, _pool_id), do: {:error, %{message: "Pool was not found"}}

  defp close_create_dialog(socket) do
    assign(socket,
      creating_pool: false,
      create_form: PoolForm.create_form()
    )
  end

  # The form as stored, and with it the snapshot the editor works from. A draft form
  # rebuilt from submitted values never replaces that snapshot.
  defp assign_stored_edit_form(socket, pool) do
    form = PoolForm.edit_form(pool)
    assign(socket, edit_form: form, edit_base: PoolForm.edit_base(form))
  end

  # The editor opens only an active Pool, so it closes on one that was just disabled or archived.
  defp show_saved_pool(socket, %{status: "active"} = pool), do: socket |> assign(:editing_pool, pool) |> assign_stored_edit_form(pool)
  defp show_saved_pool(socket, _pool), do: socket |> clear_editing() |> push_patch(to: pool_path(socket.assigns.pool_filters))

  defp editor_base(%{assigns: %{editing_pool: %{id: pool_id}, edit_base: base}}, pool_id), do: base
  defp editor_base(_socket, _pool_id), do: nil

  defp clear_editing(socket) do
    assign(socket,
      editing_pool: nil,
      pool_editor_mode: nil,
      edit_form: nil,
      edit_base: nil,
      model_serving_form: nil,
      model_serving_snapshot: nil,
      model_serving_models: [],
      model_serving_status: :idle,
      model_serving_dirty?: false,
      model_serving_sync_pending?: false,
      model_serving_pending_attrs: nil,
      model_serving_load_token: nil
    )
  end

  defp clear_deleting(socket),
    do: assign(socket, deleting_pool: nil, delete_form: PoolForm.delete_form())

  # Lifecycle events must not rebuild the option assigns while a pool dialog
  # is open: the create/edit checkbox selections live only in the client DOM
  # (submit-only forms), so a re-render reverts un-submitted ticks. Mark the
  # page stale instead and let the dialog-close flush reload it.
  defp reload_pools_or_defer(socket, reason \\ :explicit) do
    if pool_dialog_open?(socket) do
      socket
      |> assign(:pool_traffic_dirty?, true)
      |> cancel_pool_traffic_refresh_timer()
    else
      socket
      |> load_structural()
      |> start_pool_traffic_load(reason)
    end
  end

  # The structure is re-read at once, even behind an open dialog, so no card
  # of a Pool the viewer can no longer see stays on screen; only a create,
  # edit or delete dialog the viewer may still use (an owner's) defers it like
  # a lifecycle event, and an owner sees every Pool whatever its assignments.
  # A dialog the viewer lost closes first.
  defp follow_viewer_visibility_change(socket) do
    socket = close_dialogs_the_viewer_lost(socket)

    if owner_dialog_open?(socket) do
      reload_pools_or_defer(socket)
    else
      socket
      |> clear_pool_traffic_refresh()
      |> load_structural()
      |> start_pool_traffic_load()
    end
  end

  defp close_dialogs_the_viewer_lost(socket) do
    before = dialog_state(socket)

    socket =
      if Pools.can_manage_pools?(socket.assigns.current_scope),
        do: socket,
        else: socket |> close_create_dialog() |> clear_deleting()

    socket = close_pool_editor_the_viewer_lost(socket)

    if dialog_state(socket) == before, do: socket, else: put_flash(socket, :info, "Your Pool access changed")
  end

  defp close_pool_editor_the_viewer_lost(%{assigns: %{pool_editor_mode: :edit, editing_pool: %{id: pool_id}}} = socket) do
    case editable_pool(socket, pool_id) do
      {:ok, _pool} -> socket
      {:error, _reason} -> socket |> clear_editing() |> push_patch(to: pool_path(socket.assigns.pool_filters))
    end
  end

  defp close_pool_editor_the_viewer_lost(%{assigns: %{pool_editor_mode: :models, editing_pool: %{} = pool}} = socket) do
    case ensure_can_operate_pool(socket, pool) do
      :ok -> socket
      {:error, _reason} -> clear_editing(socket)
    end
  end

  defp close_pool_editor_the_viewer_lost(socket), do: socket

  defp dialog_state(socket) do
    {socket.assigns.creating_pool, socket.assigns.pool_editor_mode, socket.assigns.deleting_pool}
  end

  defp owner_dialog_open?(socket) do
    socket.assigns.creating_pool or socket.assigns.pool_editor_mode == :edit or
      not is_nil(socket.assigns.deleting_pool)
  end

  defp reload_model_serving_or_defer(socket, pool_id) do
    socket = reload_pools_or_defer(socket, :automatic)

    case socket.assigns.editing_pool do
      %{id: ^pool_id} = pool ->
        if socket.assigns.model_serving_dirty? do
          assign(socket,
            model_serving_status: :stale,
            model_serving_sync_pending?: true,
            model_serving_load_token: nil
          )
        else
          begin_model_serving_load(socket, pool, reset?: false)
        end

      _other_pool_or_closed ->
        socket
    end
  end

  defp begin_model_serving_load(socket, pool, opts \\ []) do
    reset? = Keyword.get(opts, :reset?, true)
    pending_attrs = Keyword.get(opts, :pending_attrs)
    load_token = make_ref()
    scope = socket.assigns.current_scope
    locale = Gettext.get_locale()

    socket =
      socket
      |> assign(
        model_serving_status: :loading,
        model_serving_sync_pending?: false,
        model_serving_pending_attrs: pending_attrs,
        model_serving_load_token: load_token
      )
      |> start_async({:pool_model_serving, load_token, pool.id}, fn ->
        Gettext.with_locale(locale, fn -> load_model_serving_data(scope, pool) end)
      end)

    if reset? do
      assign(socket,
        model_serving_form: nil,
        model_serving_snapshot: nil,
        model_serving_models: [],
        model_serving_dirty?: false
      )
    else
      socket
    end
  end

  defp load_model_serving_data(scope, pool) do
    case Pools.model_serving_modes_snapshot(scope, pool) do
      {:ok, snapshot} ->
        hydration = CandidateEligibility.hydrate_model_visibility(pool)

        models =
          for model <- hydration.visible_models,
              {:ok, candidates} <- [CandidateEligibility.routable_candidates(hydration, model)] do
            source_ids = Enum.map(candidates, fn {assignment, _identity} -> assignment.id end)
            {model, source_ids}
          end

        catalog_state = Catalog.catalog_read_state(pool)

        {:ok, %{snapshot: snapshot, models: models, catalog_state: catalog_state}}

      {:error, _reason} ->
        {:error, :load_failed}
    end
  end

  defp apply_model_serving_load(socket, data) do
    pending_attrs = socket.assigns.model_serving_pending_attrs

    form =
      case pending_attrs do
        attrs when is_map(attrs) ->
          attrs = Map.put(attrs, "revision", data.snapshot.revision)
          PoolForm.model_serving_form(data.snapshot, data.models, attrs)

        nil ->
          PoolForm.model_serving_form(data.snapshot, data.models)
      end

    pending? = is_map(pending_attrs)

    assign(socket,
      model_serving_form: form,
      model_serving_snapshot: data.snapshot,
      model_serving_models: data.models,
      model_serving_status: if(pending?, do: :stale, else: model_serving_status(data.catalog_state, form.rows)),
      model_serving_dirty?: pending?,
      model_serving_sync_pending?: pending?,
      model_serving_pending_attrs: if(pending?, do: Map.put(pending_attrs, "revision", data.snapshot.revision)),
      model_serving_load_token: nil
    )
  end

  defp model_serving_load_error(socket) do
    assign(socket,
      model_serving_form: nil,
      model_serving_snapshot: nil,
      model_serving_models: [],
      model_serving_status: :error,
      model_serving_dirty?: false,
      model_serving_sync_pending?: false,
      model_serving_pending_attrs: nil,
      model_serving_load_token: nil
    )
  end

  defp reproject_model_serving_error(socket, attrs) do
    if socket.assigns.model_serving_snapshot do
      assign(
        socket,
        :model_serving_form,
        PoolForm.model_serving_form(
          socket.assigns.model_serving_snapshot,
          socket.assigns.model_serving_models,
          attrs
        )
      )
    else
      socket
    end
  end

  defp model_serving_status(%{status: :failed}, _rows), do: :error
  defp model_serving_status(_catalog_state, []), do: :empty

  defp model_serving_status(%{status: status}, _rows)
       when status in [:stale, :syncing, :unavailable],
       do: :stale

  defp model_serving_status(_catalog_state, _rows), do: :ready

  defp model_serving_error_status(_reason), do: :error

  defp schedule_pool_traffic_refresh(socket) do
    socket = assign(socket, :pool_traffic_dirty?, true)

    if pool_dialog_open?(socket) do
      cancel_pool_traffic_refresh_timer(socket)
    else
      case socket.assigns.pool_traffic_refresh_timer do
        timer_ref when is_reference(timer_ref) ->
          socket

        nil ->
          refresh_token = make_ref()

          timer_ref =
            Process.send_after(
              self(),
              {:refresh_pool_traffic, refresh_token},
              @pool_traffic_refresh_delay_ms
            )

          assign(socket,
            pool_traffic_refresh_timer: timer_ref,
            pool_traffic_refresh_token: refresh_token
          )
      end
    end
  end

  defp defer_pool_traffic_refresh(socket) do
    if socket.assigns.pool_traffic_dirty? do
      cancel_pool_traffic_refresh_timer(socket)
    else
      socket
    end
  end

  defp flush_deferred_pool_traffic_refresh(socket) do
    if socket.assigns.pool_traffic_dirty? and not pool_dialog_open?(socket) do
      socket
      |> clear_pool_traffic_refresh()
      |> load_structural()
      |> start_pool_traffic_load()
    else
      socket
    end
  end

  defp clear_pool_traffic_refresh(socket) do
    socket
    |> cancel_pool_traffic_refresh_timer()
    |> assign(
      pool_traffic_dirty?: false,
      pool_traffic_refresh_timer: nil,
      pool_traffic_refresh_token: nil
    )
  end

  defp cancel_pool_traffic_refresh_timer(socket) do
    if is_reference(socket.assigns.pool_traffic_refresh_timer) do
      Process.cancel_timer(socket.assigns.pool_traffic_refresh_timer, async: false, info: false)
    end

    assign(socket, pool_traffic_refresh_timer: nil, pool_traffic_refresh_token: nil)
  end

  defp pool_traffic_metric_value(true = _loading?, _value), do: "…"
  defp pool_traffic_metric_value(false = _loading?, value), do: value

  defp pool_dialog_open?(socket) do
    socket.assigns.creating_pool or not is_nil(socket.assigns.editing_pool) or
      not is_nil(socket.assigns.deleting_pool)
  end

  defp error_message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&CodexPoolerWeb.CoreComponents.translate_error/1)
    |> Enum.flat_map(fn {field, messages} -> Enum.map(messages, &gettext("%{field} %{message}", field: pool_error_field(field), message: &1)) end)
    |> List.first()
    |> case do
      nil -> gettext("Pool action failed")
      message -> message
    end
  end

  defp error_message(%{code: :pool_not_found}), do: gettext("pool was not found")
  defp error_message(%{code: :pool_not_archived}), do: gettext("pool must be archived before deletion")
  defp error_message(%{code: :pool_deletion_in_progress}), do: gettext("the Pool is being deleted")
  defp error_message(%{code: :confirmation_mismatch}), do: gettext("confirmation slug did not match pool slug")
  defp error_message(%{code: :invalid_status}), do: gettext("status must be active, disabled, or archived")
  defp error_message(%{code: :invalid_model}), do: gettext("model identifier is invalid")
  defp error_message(%{code: :invalid_mode}), do: gettext("model serving mode is invalid")
  defp error_message(%{code: :duplicate_model}), do: gettext("model identifier was submitted more than once")
  defp error_message(%{code: :unknown_model}), do: gettext("model identifier is not available for this Pool")
  defp error_message(%{code: :stale_revision}), do: gettext("model serving modes changed since they were loaded")
  defp error_message(%{code: :audit_failed}), do: gettext("model serving mode audit could not be recorded")
  defp error_message(%{code: :event_failed}), do: gettext("model serving mode event could not be emitted")
  defp error_message(%{code: :transaction_conflict}), do: gettext("model serving modes could not be saved because of a database conflict")
  defp error_message(%{code: :invalid_assignment_selection}), do: gettext("selected assignments are not available for this Pool")
  defp error_message(%{code: :upstream_identity_not_found}), do: gettext("upstream identity was not found")
  defp error_message(%{code: :pool_upstream_assignment_not_found}), do: gettext("pool assignment was not found")
  defp error_message(%{code: :upstream_account_deleting}), do: gettext("upstream account is being deleted")

  defp error_message(%{message: message}) when is_binary(message), do: pool_error_message(message)
  defp error_message(_reason), do: gettext("Pool action failed")

  defp pool_error_field(:name), do: gettext("name")
  defp pool_error_field(:slug), do: gettext("slug")
  defp pool_error_field(:status), do: gettext("status")
  defp pool_error_field(:bridge_ring_size), do: gettext("Bridge ring size")
  defp pool_error_field(:routing_strategy), do: gettext("Routing strategy")
  defp pool_error_field(:v1_compatibility_enabled), do: gettext("/v1 compatibility")
  defp pool_error_field(:allow_image_generation), do: gettext("Allow Image Generation")
  defp pool_error_field(:allow_audio_transcription), do: gettext("Allow Audio Transcription")
  defp pool_error_field(:pool_id), do: gettext("Pool")
  defp pool_error_field(:upstream_identity_id), do: gettext("Upstream account")
  defp pool_error_field(:weight), do: gettext("Weight")
  defp pool_error_field(:priority), do: gettext("Priority")
  defp pool_error_field(field), do: to_string(field)

  defp pool_error_message("Pool was not found"), do: gettext("Pool was not found")
  defp pool_error_message("Pool management is not available for this session"), do: gettext("Pool management is not available for this session")
  defp pool_error_message("Pool is already active"), do: gettext("Pool is already active")
  defp pool_error_message("unsupported pool option"), do: gettext("unsupported pool option")
  defp pool_error_message("name can't be blank"), do: gettext("name can't be blank")
  defp pool_error_message("only node admins can perform this capability"), do: gettext("only node admins can perform this capability")
  defp pool_error_message("the actor role cannot perform this capability in the requested scope"), do: gettext("the actor role cannot perform this capability in the requested scope")
  defp pool_error_message("user scope is required"), do: gettext("user scope is required")
  defp pool_error_message("this capability requires a Pool scope"), do: gettext("this capability requires a Pool scope")
  defp pool_error_message("only the instance owner can perform this global capability"), do: gettext("only the instance owner can perform this global capability")
  defp pool_error_message("assigned-pool admin capabilities require a Pool scope"), do: gettext("assigned-pool admin capabilities require a Pool scope")
  defp pool_error_message("the assigned-pool admin cannot access the requested Pool"), do: gettext("the assigned-pool admin cannot access the requested Pool")
  defp pool_error_message("model serving rows and revision are required"), do: gettext("model serving rows and revision are required")
  defp pool_error_message("model serving rows are invalid"), do: gettext("model serving rows are invalid")
  defp pool_error_message("selected API keys are not available"), do: gettext("selected API keys are not available")
  defp pool_error_message("unsupported pool assignment selection mode"), do: gettext("unsupported pool assignment selection mode")
  defp pool_error_message(message), do: message
end
