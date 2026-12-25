defmodule CodexPoolerWeb.Admin.AlertsLive do
  use CodexPoolerWeb, :admin_live_view

  alias CodexPooler.Alerts
  alias CodexPooler.Alerts.Schemas.AlertChannel
  alias CodexPooler.Alerts.Schemas.AlertRule
  alias CodexPooler.Mailer
  alias CodexPoolerWeb.Admin.AlertChannelForm
  alias CodexPoolerWeb.Admin.AlertIncidentsReadModel
  alias CodexPoolerWeb.Admin.AlertRuleForm
  alias CodexPoolerWeb.Admin.AlertsPageComponents
  alias CodexPoolerWeb.Admin.AlertsPageComponents.{Channels, Incidents, Rules}
  alias CodexPoolerWeb.Admin.AlertsPageComponents.Dialogs, as: AlertsDialogs
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.LiveUpdatesHooks
  alias CodexPoolerWeb.Admin.LogPagination
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.DateTimeDisplay

  @default_tab "rules"
  @tabs ~w(rules channels incidents)

  @impl true
  def mount(_params, _session, socket) do
    socket =
      socket
      |> assign(
        page_title: gettext("Alerts"),
        selected_tab: @default_tab,
        current_params: %{},
        rule_form_mode: :create,
        channel_form_mode: :create,
        editing_rule: nil,
        editing_channel: nil,
        deleting_rule: nil,
        deleting_channel: nil,
        rule_form: AlertRuleForm.create_form([]),
        rule_delete_form: AlertRuleForm.delete_form(nil),
        channel_form: AlertChannelForm.create_form(),
        channel_delete_form: AlertChannelForm.delete_form(nil)
      )
      |> assign_alert_state()
      |> reset_rule_form()
      |> reset_channel_form()
      |> NotificationCenterHooks.follow_viewer_visibility()
      |> NotificationCenterHooks.follow_incidents()

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply,
     socket
     |> assign(selected_tab: normalize_tab(params["tab"]), current_params: params)
     |> assign_alert_state(params)}
  end

  @impl true
  def handle_event("filter_incidents", params, socket),
    do: {:noreply, filter_incidents(socket, params)}

  def handle_event("select_incident_pool_filter", params, socket),
    do: {:noreply, select_incident_pool_filter(socket, params)}

  def handle_event("select_incident_filter", params, socket),
    do: {:noreply, select_incident_filter(socket, params)}

  def handle_event("acknowledge_incident", params, socket),
    do: {:noreply, acknowledge_incident(socket, params)}

  def handle_event("resolve_incident", params, socket),
    do: {:noreply, resolve_incident(socket, params)}

  def handle_event("open_edit_rule", params, socket),
    do: {:noreply, open_edit_rule(socket, params)}

  def handle_event("cancel_rule_form", _params, socket), do: {:noreply, cancel_rule_form(socket)}

  def handle_event("change_rule_form", params, socket),
    do: {:noreply, change_rule_form(socket, params)}

  def handle_event("save_rule", params, socket), do: {:noreply, save_rule_event(socket, params)}

  def handle_event("disable_rule", params, socket), do: {:noreply, disable_rule(socket, params)}

  def handle_event("open_delete_rule", params, socket),
    do: {:noreply, open_delete_rule(socket, params)}

  def handle_event("cancel_delete_rule", _params, socket),
    do: {:noreply, cancel_delete_rule(socket)}

  def handle_event("confirm_delete_rule", params, socket),
    do: {:noreply, confirm_delete_rule(socket, params)}

  def handle_event("open_edit_channel", params, socket),
    do: {:noreply, open_edit_channel(socket, params)}

  def handle_event("cancel_channel_form", _params, socket),
    do: {:noreply, cancel_channel_form(socket)}

  def handle_event("change_channel_form", params, socket),
    do: {:noreply, change_channel_form(socket, params)}

  def handle_event("save_channel", params, socket),
    do: {:noreply, save_channel_event(socket, params)}

  def handle_event("disable_channel", params, socket),
    do: {:noreply, disable_channel(socket, params)}

  def handle_event("open_delete_channel", params, socket),
    do: {:noreply, open_delete_channel(socket, params)}

  def handle_event("cancel_delete_channel", _params, socket),
    do: {:noreply, cancel_delete_channel(socket)}

  def handle_event("confirm_delete_channel", params, socket),
    do: {:noreply, confirm_delete_channel(socket, params)}

  # A role change or a Pool granted or revoked changes which Pools, rules,
  # channels and incidents this page may show. It re-reads them at once and
  # closes a rule or channel editor or delete dialog on one the viewer can no
  # longer see; a new rule's form moves off a Pool the viewer lost
  # (findings#206 row 206-410). An incident filter on a Pool, rule or channel
  # the viewer lost leaves the address bar too, so the URL keeps naming what the
  # page shows instead of an error for a filter the operator did not change
  # (206-416).
  @impl true
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket) do
    previous_filter_values = socket.assigns.incident_filter_values
    socket = socket |> assign_alert_state() |> drop_lost_incident_filters(previous_filter_values)
    %{rules: rules, channels: channels} = socket.assigns
    lost_rule? = &(match?(%AlertRule{}, &1) and is_nil(find_visible_rule(rules, &1.id)))
    lost_channel? = &(match?(%{id: _id}, &1) and is_nil(find_visible_channel(channels, &1.id)))

    {socket, closed?} =
      {socket, false}
      |> close_if(lost_rule?.(socket.assigns.editing_rule), &cancel_rule_form/1)
      |> close_if(lost_rule?.(socket.assigns.deleting_rule), &cancel_delete_rule/1)
      |> close_if(lost_channel?.(socket.assigns.editing_channel), &cancel_channel_form/1)
      |> close_if(lost_channel?.(socket.assigns.deleting_channel), &cancel_delete_channel/1)

    socket = if new_rule_on_lost_pool?(socket), do: reset_rule_form(socket), else: socket
    {:noreply, if(closed?, do: put_flash(socket, :info, gettext("Your Pool access changed")), else: socket)}
  end

  # The notification center of this page updates as incidents open, repeat and
  # resolve, so the incident list next to it does too. The other tabs show no
  # incidents and read them when the tab opens.
  def handle_info({NotificationCenterHooks, :incidents_changed}, %{assigns: %{selected_tab: "incidents"}} = socket),
    do: LiveUpdatesHooks.unless_paused(socket, &assign_alert_state/1)

  def handle_info({NotificationCenterHooks, :incidents_changed}, socket), do: {:noreply, socket}
  def handle_info(:live_updates_resumed, socket), do: {:noreply, assign_alert_state(socket)}

  defp close_if({socket, _closed?}, true, close), do: {close.(socket), true}
  defp close_if({socket, closed?}, false, _close), do: {socket, closed?}

  # The filter values hold only what the page accepted, so a value set before
  # the change and blank after it names something the viewer can no longer see.
  # The page counted incidents of the lost filter, so the list starts over.
  defp drop_lost_incident_filters(socket, previous_filter_values) do
    lost = for {key, value} <- previous_filter_values, value != "", socket.assigns.incident_filter_values[key] == "", do: key

    if lost == [] do
      socket
    else
      push_patch(socket, to: ~p"/admin/alerts?#{Map.drop(socket.assigns.current_params, ["page" | lost])}")
    end
  end

  defp new_rule_on_lost_pool?(%{assigns: %{rule_form_mode: :create, rule_form: form, pool_lookup: pool_lookup}}),
    do: not Map.has_key?(pool_lookup, form.params["pool_id"])

  defp new_rule_on_lost_pool?(_socket), do: false

  @impl true
  def render(assigns) do
    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:alerts}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <section id="admin-alerts-live" class="grid min-w-0 gap-6">
        <AdminComponents.page_header
          id="alerts-page-header"
          title={gettext("Alerts")}
          description={gettext("Rules that watch Pools and upstream accounts, delivering incidents by email or signed webhook.")}
        />

        <section id="alerts-workspace" class="grid gap-4">
          <AlertsPageComponents.workspace_header selected_tab={@selected_tab} />

          <Rules.rules_section
            selected_tab={@selected_tab}
            manageable_pools={@manageable_pools}
            rules={@rules}
            pool_lookup={@pool_lookup}
            rule_form_mode={@rule_form_mode}
            rule_form={@rule_form}
            channels={@channels}
          />

          <Channels.channels_section
            selected_tab={@selected_tab}
            channels={@channels}
            channel_form_mode={@channel_form_mode}
            channel_form={@channel_form}
            editing_channel={@editing_channel}
            mailer_configured?={@mailer_configured?}
          />

          <Incidents.incidents_section
            selected_tab={@selected_tab}
            incident_filter_form={@incident_filter_form}
            incident_filter_values={@incident_filter_values}
            incident_pool_filter_options={@incident_pool_filter_options}
            incident_severity_filter_options={@incident_severity_filter_options}
            incident_state_filter_options={@incident_state_filter_options}
            incident_rule_filter_options={@incident_rule_filter_options}
            incident_channel_filter_options={@incident_channel_filter_options}
            incident_filter_errors={@incident_filter_errors}
            incidents={@incidents}
            incident_total_count={@incident_total_count}
            incident_page_size={@incident_page_size}
            incident_page={@incident_page}
            datetime_preferences={DateTimeDisplay.preferences_for_user(@current_scope.user)}
          />
        </section>
        <AlertsDialogs.rule_delete_dialog rule={@deleting_rule} form={@rule_delete_form} />

        <AlertsDialogs.channel_delete_dialog
          channel={@deleting_channel}
          form={@channel_delete_form}
        />
      </section>
    </AdminComponents.admin_shell>
    """
  end

  defp filter_incidents(socket, %{"filters" => filter_params}) do
    push_patch(socket,
      to: ~p"/admin/alerts?#{AlertIncidentsReadModel.query_params(filter_params)}"
    )
  end

  # A filter applies to all incidents, so choosing one leaves the single incident
  # a notification opened.
  defp select_incident_pool_filter(socket, %{"pool-id" => pool_id}) do
    params = Map.merge(socket.assigns.incident_filter_values, %{"pool_id" => pool_id, "incident_id" => ""})

    push_patch(socket, to: ~p"/admin/alerts?#{AlertIncidentsReadModel.query_params(params)}")
  end

  defp select_incident_filter(socket, %{"field" => field, "filter-value" => value})
       when field in ~w(severity state rule_id channel_id) do
    params = Map.merge(socket.assigns.incident_filter_values, %{field => value, "incident_id" => ""})

    push_patch(socket, to: ~p"/admin/alerts?#{AlertIncidentsReadModel.query_params(params)}")
  end

  defp acknowledge_incident(socket, %{"id" => incident_id}) do
    case Alerts.acknowledge_incident(socket.assigns.current_scope, incident_id) do
      {:ok, _incident} ->
        socket
        |> assign_alert_state()
        |> put_flash(:info, gettext("Alert incident acknowledged"))

      {:error, _reason} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert incident could not be acknowledged"))
    end
  end

  defp resolve_incident(socket, %{"id" => incident_id}) do
    case Alerts.resolve_incident(socket.assigns.current_scope, incident_id) do
      {:ok, _incident} ->
        socket
        |> assign_alert_state()
        |> put_flash(:info, gettext("Alert incident resolved"))

      {:error, _reason} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert incident could not be resolved"))
    end
  end

  defp open_edit_rule(socket, %{"id" => rule_id}) do
    case find_visible_rule(socket.assigns.rules, rule_id) do
      %AlertRule{} = rule ->
        assign(socket,
          rule_form_mode: :edit,
          editing_rule: rule,
          deleting_rule: nil,
          rule_delete_form: AlertRuleForm.delete_form(nil),
          rule_form: AlertRuleForm.edit_form(rule, %{}, channel_ids: Map.get(socket.assigns.rule_channel_ids, rule.id, []))
        )

      nil ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule was not found"))
    end
  end

  defp cancel_rule_form(socket) do
    socket
    |> assign(rule_form_mode: :create, editing_rule: nil)
    |> reset_rule_form()
  end

  defp change_rule_form(socket, %{"alert_rule" => params}) do
    assign(socket, :rule_form, rule_form(socket, params))
  end

  defp save_rule_event(socket, %{"alert_rule" => params}) do
    mode = socket.assigns.rule_form_mode

    attrs =
      AlertRuleForm.normalize_submit(params, mode: mode, default_severity: editing_rule_severity(socket))

    case save_rule(mode, socket.assigns.current_scope, socket.assigns.editing_rule, attrs) do
      {:ok, _rule} ->
        socket
        |> assign(rule_form_mode: :create, editing_rule: nil)
        |> assign_alert_state()
        |> reset_rule_form()
        |> put_flash(:info, success_message(mode))

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(
          socket,
          :rule_form,
          rule_form(socket, params, AlertRuleForm.changeset_errors(changeset))
        )

      {:error, %{code: code}} ->
        socket
        |> refresh_after_stale_update(code)
        |> assign(:rule_form, rule_form(socket, params, access_errors(code)))
        |> put_flash(:error, access_error_message(code))
    end
  end

  defp disable_rule(socket, %{"id" => rule_id}) do
    opts = disable_revision_opts(socket.assigns.editing_rule, rule_id)

    case Alerts.update_rule(socket.assigns.current_scope, rule_id, %{state: AlertRule.disabled_state()}, opts) do
      {:ok, rule} ->
        socket
        |> assign_alert_state()
        |> refresh_disabled_rule_editor(rule)
        |> put_flash(:info, gettext("Alert rule disabled"))

      {:error, %{code: :stale_update}} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule changed. Reopen it before disabling"))

      {:error, _reason} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule could not be disabled"))
    end
  end

  defp refresh_disabled_rule_editor(%{assigns: %{editing_rule: %{id: id}}} = socket, %{id: id} = rule) do
    params = Map.put(socket.assigns.rule_form.params, "state", rule.state)
    assign(socket, editing_rule: rule, rule_form: AlertRuleForm.edit_form(rule, params))
  end

  defp refresh_disabled_rule_editor(socket, _rule), do: socket

  defp open_delete_rule(socket, %{"id" => rule_id}) do
    case find_visible_rule(socket.assigns.rules, rule_id) do
      %AlertRule{} = rule ->
        assign(socket, deleting_rule: rule, rule_delete_form: AlertRuleForm.delete_form(rule))

      nil ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule was not found"))
    end
  end

  defp cancel_delete_rule(socket) do
    assign(socket, deleting_rule: nil, rule_delete_form: AlertRuleForm.delete_form(nil))
  end

  defp confirm_delete_rule(socket, %{"alert_rule_delete" => %{"id" => rule_id}}) do
    case Alerts.delete_rule(socket.assigns.current_scope, rule_id, expected_updated_at: socket.assigns.deleting_rule && socket.assigns.deleting_rule.updated_at) do
      {:ok, _rule} ->
        socket
        |> assign(deleting_rule: nil, rule_delete_form: AlertRuleForm.delete_form(nil))
        |> assign_alert_state()
        |> close_deleted_rule_editor(rule_id)
        |> put_flash(:info, gettext("Alert rule deleted"))

      {:error, %{code: :stale_update}} ->
        socket
        |> assign(deleting_rule: nil, rule_delete_form: AlertRuleForm.delete_form(nil))
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule changed before it could be deleted. Reopen the dialog to review the latest values"))

      {:error, _reason} ->
        socket
        |> assign(deleting_rule: nil, rule_delete_form: AlertRuleForm.delete_form(nil))
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert rule could not be deleted"))
    end
  end

  # An open editor saves to the rule it was opened on, so deleting another rule
  # must not blank its form.
  defp close_deleted_rule_editor(%{assigns: %{rule_form_mode: :edit, editing_rule: %AlertRule{id: id}}} = socket, deleted_id) when id != deleted_id, do: socket
  defp close_deleted_rule_editor(socket, _deleted_id), do: cancel_rule_form(socket)

  defp open_edit_channel(socket, %{"id" => channel_id}) do
    case find_visible_channel(socket.assigns.channels, channel_id) do
      %{} = channel ->
        assign(socket,
          channel_form_mode: :edit,
          editing_channel: channel,
          deleting_channel: nil,
          channel_delete_form: AlertChannelForm.delete_form(nil),
          channel_form: AlertChannelForm.edit_form(channel)
        )

      nil ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel was not found"))
    end
  end

  defp cancel_channel_form(socket) do
    socket
    |> assign(channel_form_mode: :create, editing_channel: nil)
    |> reset_channel_form()
  end

  defp change_channel_form(socket, %{"alert_channel" => params}) do
    assign(socket, :channel_form, channel_form(socket, params))
  end

  defp save_channel_event(socket, %{"alert_channel" => params}) do
    mode = socket.assigns.channel_form_mode
    attrs = AlertChannelForm.normalize_submit(params, mode)

    case save_channel(mode, socket.assigns.current_scope, socket.assigns.editing_channel, attrs) do
      {:ok, _channel} ->
        socket
        |> assign(channel_form_mode: :create, editing_channel: nil)
        |> assign_alert_state()
        |> reset_channel_form()
        |> put_flash(:info, channel_success_message(mode))

      {:error, %Ecto.Changeset{} = changeset} ->
        assign(
          socket,
          :channel_form,
          channel_form(socket, params, AlertChannelForm.changeset_errors(changeset))
        )

      {:error, %{code: code}} ->
        socket
        |> refresh_after_stale_update(code)
        |> assign(:channel_form, channel_form(socket, params, channel_access_errors(code)))
        |> put_flash(:error, channel_access_error_message(code))
    end
  end

  defp disable_channel(socket, %{"id" => channel_id}) do
    opts = disable_revision_opts(socket.assigns.editing_channel, channel_id)

    case Alerts.update_channel(socket.assigns.current_scope, channel_id, %{state: AlertChannel.disabled_state()}, opts) do
      {:ok, channel} ->
        socket
        |> assign_alert_state()
        |> refresh_disabled_channel_editor(channel)
        |> put_flash(:info, gettext("Alert channel disabled"))

      {:error, %{code: :stale_update}} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel changed. Reopen it before disabling"))

      {:error, _reason} ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel could not be disabled"))
    end
  end

  defp disable_revision_opts(%{id: id, updated_at: updated_at}, id), do: [expected_updated_at: updated_at]
  defp disable_revision_opts(_editor, _id), do: []

  defp refresh_disabled_channel_editor(%{assigns: %{editing_channel: %{id: id}}} = socket, %{id: id} = channel) do
    params = Map.put(socket.assigns.channel_form.params, "state", channel.state)
    assign(socket, editing_channel: channel, channel_form: AlertChannelForm.edit_form(channel, params))
  end

  defp refresh_disabled_channel_editor(socket, _channel), do: socket

  defp open_delete_channel(socket, %{"id" => channel_id}) do
    case find_visible_channel(socket.assigns.channels, channel_id) do
      %{} = channel ->
        assign(socket,
          deleting_channel: channel,
          channel_delete_form: AlertChannelForm.delete_form(channel)
        )

      nil ->
        socket
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel was not found"))
    end
  end

  defp cancel_delete_channel(socket) do
    assign(socket,
      deleting_channel: nil,
      channel_delete_form: AlertChannelForm.delete_form(nil)
    )
  end

  defp confirm_delete_channel(socket, %{"alert_channel_delete" => %{"id" => channel_id}}) do
    case Alerts.delete_channel(socket.assigns.current_scope, channel_id, expected_updated_at: socket.assigns.deleting_channel && socket.assigns.deleting_channel.updated_at) do
      {:ok, _channel} ->
        socket
        |> assign(deleting_channel: nil, channel_delete_form: AlertChannelForm.delete_form(nil))
        |> assign_alert_state()
        |> close_deleted_channel_editor(channel_id)
        |> put_flash(:info, gettext("Alert channel deleted"))

      {:error, %{code: :stale_update}} ->
        socket
        |> assign(deleting_channel: nil, channel_delete_form: AlertChannelForm.delete_form(nil))
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel changed before it could be deleted. Reopen the dialog to review the latest values"))

      {:error, _reason} ->
        socket
        |> assign(deleting_channel: nil, channel_delete_form: AlertChannelForm.delete_form(nil))
        |> assign_alert_state()
        |> put_flash(:error, gettext("Alert channel could not be deleted"))
    end
  end

  defp close_deleted_channel_editor(%{assigns: %{channel_form_mode: :edit, editing_channel: %{id: id}}} = socket, deleted_id) when id != deleted_id, do: socket
  defp close_deleted_channel_editor(socket, _deleted_id), do: cancel_channel_form(socket)

  defp assign_alert_state(socket) do
    assign_alert_state(socket, socket.assigns.current_params)
  end

  defp assign_alert_state(socket, params) do
    scope = socket.assigns.current_scope
    state = AlertIncidentsReadModel.load(scope, params || %{})

    assign(socket,
      manageable_pools: state.manageable_pools,
      pool_lookup: state.pool_lookup,
      rules: state.rules,
      rule_channel_ids: state.rule_channel_ids,
      channels: state.channels,
      mailer_configured?: Mailer.configured?(),
      incidents: state.incidents,
      incident_filter_form: state.filter_form,
      incident_filter_values: state.filter_values,
      incident_filter_errors: state.filter_errors,
      incident_pool_filter_options: state.pool_filter_options,
      incident_severity_filter_options: state.severity_filter_options,
      incident_state_filter_options: state.state_filter_options,
      incident_rule_filter_options: state.rule_filter_options,
      incident_channel_filter_options: state.channel_filter_options,
      incident_total_count: state.total_count,
      incident_page_size: state.page_size,
      incident_page: state.page
    )
    |> leave_page_past_the_end(state)
  end

  # A page past the end is empty while older incidents exist: a bookmark names
  # one, and so does the last page once its incidents no longer match the filter.
  # A filter error empties the list for another reason and keeps the address.
  defp leave_page_past_the_end(%{assigns: %{selected_tab: "incidents"}} = socket, %{filter_errors: []} = state) do
    last_page = LogPagination.last_page(%{total: state.total_count, limit: state.page_size})

    if state.page > last_page,
      do: push_patch(socket, to: ~p"/admin/alerts?#{AlertIncidentsReadModel.page_params(state.filter_values, last_page)}"),
      else: socket
  end

  defp leave_page_past_the_end(socket, _state), do: socket

  defp reset_rule_form(socket) do
    assign(socket, :rule_form, AlertRuleForm.create_form(socket.assigns.manageable_pools))
  end

  defp reset_channel_form(socket) do
    assign(socket, :channel_form, AlertChannelForm.create_form())
  end

  defp rule_form(socket, params), do: rule_form(socket, params, [])

  defp rule_form(
         %{assigns: %{rule_form_mode: :edit, editing_rule: %AlertRule{} = rule}},
         params,
         errors
       ) do
    AlertRuleForm.edit_form(rule, params, errors: errors)
  end

  defp rule_form(socket, params, errors) do
    AlertRuleForm.create_form(socket.assigns.manageable_pools, params, errors: errors)
  end

  defp save_rule(:edit, scope, %AlertRule{} = rule, attrs),
    do: Alerts.update_rule(scope, rule, drop_unchanged_state(attrs, rule), expected_updated_at: rule.updated_at)

  defp save_rule(_mode, scope, _rule, attrs), do: Alerts.create_rule(scope, attrs)

  defp editing_rule_severity(%{
         assigns: %{rule_form_mode: :edit, editing_rule: %AlertRule{} = rule}
       }),
       do: rule.severity

  defp editing_rule_severity(_socket), do: nil

  defp channel_form(socket, params), do: channel_form(socket, params, [])

  defp channel_form(
         %{assigns: %{channel_form_mode: :edit, editing_channel: channel}},
         params,
         errors
       )
       when is_map(channel) do
    AlertChannelForm.edit_form(channel, params, errors: errors)
  end

  defp channel_form(_socket, params, errors) do
    AlertChannelForm.create_form(params, errors: errors)
  end

  defp save_channel(:edit, scope, %{id: channel_id} = channel, attrs),
    do: Alerts.update_channel(scope, channel_id, drop_unchanged_state(attrs, channel), expected_updated_at: channel.updated_at)

  defp save_channel(_mode, scope, _channel, attrs), do: Alerts.create_channel(scope, attrs)

  defp drop_unchanged_state(%{"state" => state} = attrs, %{state: state}), do: Map.delete(attrs, "state")
  defp drop_unchanged_state(attrs, _entity), do: attrs

  defp refresh_after_stale_update(socket, code) when code in [:stale_update, :channel_not_found], do: assign_alert_state(socket)
  defp refresh_after_stale_update(socket, _code), do: socket

  defp success_message(:edit), do: gettext("Alert rule updated")
  defp success_message(_mode), do: gettext("Alert rule created")

  defp channel_success_message(:edit), do: gettext("Alert channel updated")
  defp channel_success_message(_mode), do: gettext("Alert channel created")

  defp find_visible_rule(rules, rule_id), do: Enum.find(rules, &(&1.id == rule_id))

  defp find_visible_channel(channels, channel_id), do: Enum.find(channels, &(&1.id == channel_id))

  defp normalize_tab(tab) when tab in @tabs, do: tab
  defp normalize_tab(_tab), do: @default_tab

  defp access_errors(:capability_denied), do: [pool_id: {"Pool is not available", []}]
  defp access_errors(:rule_not_found), do: [pool_id: {"Rule is not available", []}]
  defp access_errors(:stale_update), do: [display_name: {"Rule changed since you opened it. Reopen it to review the latest values", []}]

  defp access_errors(:channel_not_found),
    do: [display_name: {"Delivery channel is not available", []}]

  defp access_errors(_code), do: [display_name: {"Rule could not be saved", []}]

  defp access_error_message(:capability_denied), do: gettext("Pool is not available for this operator")
  defp access_error_message(:rule_not_found), do: gettext("Alert rule was not found")
  defp access_error_message(:channel_not_found), do: gettext("Delivery channel was not found")
  defp access_error_message(:stale_update), do: gettext("Alert rule changed. Reopen it before saving")
  defp access_error_message(_code), do: gettext("Alert rule could not be saved")

  defp channel_access_errors(:channel_not_found),
    do: [display_name: {"Channel is not available", []}]

  defp channel_access_errors(:stale_update), do: [display_name: {"Channel changed since you opened it. Reopen it to review the latest values", []}]

  defp channel_access_errors(_code), do: [display_name: {"Channel could not be saved", []}]

  defp channel_access_error_message(:channel_not_found), do: gettext("Alert channel was not found")
  defp channel_access_error_message(:stale_update), do: gettext("Alert channel changed. Reopen it before saving")
  defp channel_access_error_message(_code), do: gettext("Alert channel could not be saved")
end
