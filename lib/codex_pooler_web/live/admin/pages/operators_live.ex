defmodule CodexPoolerWeb.Admin.OperatorsLive do
  use CodexPoolerWeb, :admin_live_view

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.User
  alias CodexPooler.Pools
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.LiveUpdatesHooks
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.Admin.OperatorComponents
  alias CodexPoolerWeb.Admin.OperatorComponents.Dialogs
  alias CodexPoolerWeb.Admin.OperatorForm
  alias CodexPoolerWeb.DateTimeDisplay

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket
     |> assign(
       page_title: gettext("Operators"),
       operator_filters: OperatorForm.filter(),
       operator_filter_form: OperatorForm.filter_form(),
       operator_panel_views: %{},
       subscribed_operator_events?: false,
       creating_operator: false,
       create_form: OperatorForm.create_form(),
       editing_operator: nil,
       edit_form: nil,
       edit_lifecycle_base: nil,
       pool_options: [],
       pool_options_stale?: false,
       resetting_operator: nil,
       reset_operation: nil,
       reset_form: OperatorForm.reset_form(),
       password_dialog_receipt: nil,
       temporary_password_receipt: nil,
       totp_disable_operator: nil
     )
     |> maybe_subscribe_operator_events()
     |> NotificationCenterHooks.follow_viewer_visibility()
     |> assign_operator_management()
     |> operator_management_socket()}
  end

  @impl true
  def handle_event("create_operator", %{"operator" => operator_params}, socket) do
    attrs = OperatorForm.create_attrs(operator_params)

    case Accounts.create_operator(socket.assigns.current_scope, attrs, operator_metadata()) do
      {:ok, result} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Operator created"))
         |> assign(:creating_operator, true)
         |> assign(:create_form, OperatorForm.create_form())
         |> clear_editing()
         |> clear_resetting()
         |> assign(
           :temporary_password_receipt,
           OperatorForm.temporary_password_receipt(result, gettext("Operator created"))
         )
         |> reload_operators()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(changeset))
         |> assign(:creating_operator, true)
         |> assign(:create_form, OperatorForm.create_form_for_changeset(changeset, operator_params))}

      {:error, reason} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(reason))
         |> assign(:creating_operator, true)}
    end
  end

  def handle_event("open_create_operator", _params, socket) do
    if operator_management_denied?(socket) do
      {:noreply, put_flash(socket, :error, error_message(:operator_management_denied))}
    else
      {:noreply,
       socket
       |> assign(:creating_operator, true)
       |> assign(:create_form, OperatorForm.create_form())
       |> clear_editing()
       |> clear_resetting()
       |> assign(:temporary_password_receipt, nil)}
    end
  end

  def handle_event("cancel_create_operator", _params, socket) do
    {:noreply, close_create_dialog(socket)}
  end

  def handle_event("toggle_operator_pools_panel", %{"id" => operator_id}, socket) do
    {:noreply,
     update(socket, :operator_panel_views, fn panel_views ->
       case Map.get(panel_views, operator_id) do
         :pools -> Map.delete(panel_views, operator_id)
         _view -> Map.put(panel_views, operator_id, :pools)
       end
     end)}
  end

  def handle_event("filter_operators", %{"operator_filters" => filter_params}, socket) do
    filters = OperatorForm.filter(filter_params)

    {:noreply,
     socket
     |> assign(:operator_filters, filters)
     |> assign(:operator_filter_form, OperatorForm.filter_form(filters))
     |> reload_operators()}
  end

  def handle_event("clear_operator_query_filter", _params, socket) do
    filters = OperatorForm.filter(Map.put(socket.assigns.operator_filters, "query", ""))

    {:noreply,
     socket
     |> assign(:operator_filters, filters)
     |> assign(:operator_filter_form, OperatorForm.filter_form(filters))
     |> reload_operators()}
  end

  def handle_event("select_operator_status_filter", %{"status" => status}, socket) do
    filters = OperatorForm.filter(Map.put(socket.assigns.operator_filters, "status", status))

    {:noreply,
     socket
     |> assign(:operator_filters, filters)
     |> assign(:operator_filter_form, OperatorForm.filter_form(filters))
     |> reload_operators()}
  end

  def handle_event("edit_operator", %{"id" => operator_id}, socket) do
    case find_operator(socket, operator_id) do
      %User{} = operator ->
        {:noreply,
         socket
         |> close_create_dialog()
         |> assign(:editing_operator, operator)
         |> assign_stored_edit_form(operator)
         |> clear_resetting()
         |> assign(:temporary_password_receipt, nil)}

      nil ->
        {:noreply, put_flash(socket, :error, gettext("Operator was not found"))}
    end
  end

  def handle_event("cancel_edit", _params, socket) do
    {:noreply, clear_editing(socket)}
  end

  def handle_event("save_operator", %{"operator_edit" => operator_params}, socket) do
    operator_id = operator_params["id"]

    case Accounts.update_operator(
           socket.assigns.current_scope,
           operator_id,
           OperatorForm.edit_attrs(operator_params, editor_lifecycle_base(socket, operator_id)),
           operator_metadata()
         ) do
      {:ok, _operator} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Operator updated"))
         |> clear_editing()
         |> assign(:temporary_password_receipt, nil)
         |> reload_operators()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> put_flash(:error, error_message(changeset))
         |> assign(:edit_form, OperatorForm.edit_form_for_changeset(changeset, operator_params))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  def handle_event("deactivate_operator", %{"id" => operator_id}, socket) do
    case reject_self_operator_action(socket, operator_id) do
      :ok -> deactivate_operator(socket, operator_id)
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("reactivate_operator", %{"id" => operator_id}, socket) do
    case reject_self_operator_action(socket, operator_id) do
      :ok -> prepare_temporary_password_form(socket, operator_id, :reactivate)
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("reset_operator_password", %{"id" => operator_id}, socket) do
    case reject_self_operator_action(socket, operator_id) do
      :ok -> prepare_temporary_password_form(socket, operator_id, :reset)
      {:error, message} -> {:noreply, put_flash(socket, :error, message)}
    end
  end

  def handle_event("cancel_reset", _params, socket) do
    {:noreply, close_password_dialog(socket)}
  end

  def handle_event("save_temporary_password", %{"operator_reset" => operator_params}, socket) do
    with {:ok, _decision} <- Pools.require_capability(socket.assigns.current_scope, Pools.capability(:pool_manage)),
         {:ok, operator, operation} <- password_dialog_target(socket, operator_params) do
      save_temporary_password(socket, operator, operation, operator_params)
    else
      {:error, :invalid_operator} -> {:noreply, put_flash(socket, :error, error_message(:invalid_operator))}
      {:error, _reason} -> {:noreply, put_flash(socket, :error, error_message(:operator_management_denied))}
    end
  end

  def handle_event("disable_operator_totp", %{"id" => operator_id}, socket) do
    if self_operator_id?(operator_id, socket.assigns.current_scope) do
      {:noreply, put_flash(socket, :error, gettext("Use account settings for your own account"))}
    else
      open_totp_disable_dialog(socket, find_operator(socket, operator_id))
    end
  end

  def handle_event("cancel_disable_operator_totp", _params, socket) do
    {:noreply, assign(socket, :totp_disable_operator, nil)}
  end

  def handle_event("confirm_disable_operator_totp", _params, %{assigns: %{totp_disable_operator: %User{} = operator}} = socket) do
    socket = assign(socket, :totp_disable_operator, nil)

    case Accounts.disable_operator_totp(socket.assigns.current_scope, operator.id, operator_metadata()) do
      {:ok, _operator} ->
        {:noreply, socket |> put_flash(:info, gettext("TOTP turned off")) |> reload_operators()}

      {:error, reason} ->
        {:noreply, socket |> put_flash(:error, error_message(reason)) |> reload_operators()}
    end
  end

  # The second click of a double click finds the dialog already closed.
  def handle_event("confirm_disable_operator_totp", _params, socket), do: {:noreply, socket}

  defp open_totp_disable_dialog(socket, %User{totp_status: "active"} = operator) do
    {:noreply,
     socket
     |> close_create_dialog()
     |> clear_editing()
     |> clear_resetting()
     |> assign(:totp_disable_operator, operator)}
  end

  defp open_totp_disable_dialog(socket, %User{}), do: {:noreply, put_flash(socket, :error, error_message(:totp_not_enabled))}
  defp open_totp_disable_dialog(socket, nil), do: {:noreply, put_flash(socket, :error, error_message(:invalid_operator))}

  defp password_dialog_target(%{assigns: %{resetting_operator: %User{} = operator, reset_operation: operation}}, params)
       when operation in [:reset, :reactivate] and is_map(params) do
    if params["id"] == operator.id and params["operation"] == Atom.to_string(operation) do
      {:ok, operator, operation}
    else
      {:error, :invalid_operator}
    end
  end

  defp password_dialog_target(_socket, _params), do: {:error, :invalid_operator}

  defp save_temporary_password(socket, operator, operation, operator_params) do
    operation_fun =
      case operation do
        :reactivate -> &Accounts.reactivate_operator/4
        :reset -> &Accounts.reset_operator_password/4
      end

    case operation_fun.(
           socket.assigns.current_scope,
           operator.id,
           OperatorForm.password_attrs(operator_params),
           operator_metadata()
         ) do
      {:ok, result} ->
        {:noreply,
         socket
         |> put_flash(:info, OperatorForm.temporary_password_success(operation))
         |> clear_editing()
         |> assign(:resetting_operator, nil)
         |> assign(:reset_operation, nil)
         |> assign(:reset_form, OperatorForm.reset_form())
         |> assign(
           :password_dialog_receipt,
           OperatorForm.temporary_password_receipt(
             result,
             OperatorForm.temporary_password_success(operation)
           )
         )
         |> assign(:temporary_password_receipt, nil)
         |> reload_operators()}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, put_flash(socket, :error, error_message(changeset))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  defp deactivate_operator(socket, operator_id) do
    case Accounts.deactivate_operator(
           socket.assigns.current_scope,
           operator_id,
           %{},
           operator_metadata()
         ) do
      {:ok, _operator} ->
        {:noreply,
         socket
         |> put_flash(:info, gettext("Operator deactivated"))
         |> clear_editing()
         |> clear_resetting()
         |> assign(:temporary_password_receipt, nil)
         |> reload_operators()}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, error_message(reason))}
    end
  end

  @impl true
  def handle_info({:email, _email}, socket) do
    {:noreply, socket}
  end

  # Operator events are their own domain, so the shared gate never sees them.
  # A background reload that finds the viewer is no longer an owner shows the
  # page's owner-only notice without an error flash: the viewer did nothing
  # that failed (findings#206 row 206-410).
  def handle_info({CodexPooler.Accounts.OperatorEvents, _event}, socket) do
    LiveUpdatesHooks.unless_paused(socket, &reload_operators_in_background/1)
  end

  def handle_info(:live_updates_resumed, socket) do
    {:noreply, reload_operators_in_background(socket)}
  end

  # Operator management belongs to owners. When the viewer's own role changes
  # the page re-reads at once, even while live updates are paused, and a
  # demoted owner's create, edit and password dialogs close with the list; a
  # temporary password already shown stays (findings#206 row 206-329).
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket) do
    case assign_operator_management(socket) do
      {:ok, socket} ->
        {:noreply, socket}

      {:error, :operator_management_denied, socket} ->
        socket = socket |> assign(:totp_disable_operator, nil) |> clear_editing() |> close_reset_form()

        if is_nil(socket.assigns.temporary_password_receipt),
          do: {:noreply, close_create_dialog(socket)},
          else: {:noreply, socket}
    end
  end

  # The password dialog closes unless it already shows a temporary password.
  defp close_reset_form(%{assigns: %{password_dialog_receipt: nil}} = socket), do: clear_resetting(socket)
  defp close_reset_form(socket), do: socket

  @impl true
  def render(assigns) do
    assigns =
      assign(
        assigns,
        :datetime_preferences,
        DateTimeDisplay.preferences_for_user(assigns.current_scope.user)
      )

    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:operators}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <section id="admin-operators-live" class="grid min-w-0 gap-6">
        <AdminComponents.page_header
          id="operators-page-header"
          title={gettext("Operators")}
          description={gettext("The accounts that can sign in to this admin area, with their roles and assigned Pools.")}
        >
          <:actions>
            <AdminComponents.action_button
              :if={!@operator_management_denied?}
              id="operator-page-create-action"
              icon="hero-user-plus"
              label={gettext("Create operator")}
              phx-click="open_create_operator"
              size={:md}
              variant={:primary}
            />
          </:actions>
        </AdminComponents.page_header>

        <div
          :if={@operator_management_denied?}
          id="operator-management-denied"
          class="alert alert-warning items-start"
        >
          <.icon name="hero-lock-closed" class="size-5" />
          <div class="grid gap-1">
            <p class="font-semibold">{gettext("Only instance owners can manage operators.")}</p>
            <p class="text-sm">
              {gettext("Ask an instance owner to create, update, deactivate, or reset local operator accounts.")}
            </p>
          </div>
        </div>

        <Dialogs.operator_create_dialog
          :if={!@operator_management_denied?}
          creating_operator={@creating_operator}
          create_form={@create_form}
          temporary_password_receipt={@temporary_password_receipt}
          pool_options={@pool_options}
        />
        <Dialogs.operator_edit_dialog
          :if={!@operator_management_denied?}
          editing_operator={@editing_operator}
          edit_form={@edit_form}
          pool_options={@pool_options}
        />
        <Dialogs.operator_password_dialog
          :if={!@operator_management_denied?}
          resetting_operator={@resetting_operator}
          password_dialog_receipt={@password_dialog_receipt}
          reset_operation={@reset_operation}
          reset_form={@reset_form}
        />
        <Dialogs.operator_totp_disable_dialog
          :if={!@operator_management_denied? && @totp_disable_operator}
          operator={@totp_disable_operator}
        />
        <OperatorComponents.operator_cards
          :if={!@operator_management_denied?}
          filter_form={@operator_filter_form}
          operators={@operators}
          panel_views={@operator_panel_views}
          current_scope={@current_scope}
          active_operator_count={@active_operator_count}
          datetime_preferences={@datetime_preferences}
        />
      </section>
    </AdminComponents.admin_shell>
    """
  end

  defp reload_operators(socket) do
    case assign_operator_management(socket) do
      {:ok, socket} ->
        socket

      {:error, :operator_management_denied, socket} ->
        put_flash(socket, :error, error_message(:operator_management_denied))
    end
  end

  defp reload_operators_in_background(socket), do: socket |> assign_operator_management() |> operator_management_socket()

  defp operator_management_socket({:ok, socket}), do: socket
  defp operator_management_socket({:error, :operator_management_denied, socket}), do: socket

  defp maybe_subscribe_operator_events(socket) do
    if connected?(socket) and !socket.assigns.subscribed_operator_events? do
      :ok = Accounts.subscribe_operator_updates()
      assign(socket, :subscribed_operator_events?, true)
    else
      socket
    end
  end

  defp prepare_temporary_password_form(socket, operator_id, operation) do
    case find_operator(socket, operator_id) do
      %User{} = operator ->
        {:noreply,
         socket
         |> close_create_dialog()
         |> assign(:resetting_operator, operator)
         |> assign(:reset_operation, operation)
         |> assign(:reset_form, OperatorForm.reset_form(operator.id, operation))
         |> clear_editing()
         |> assign(:password_dialog_receipt, nil)
         |> assign(:temporary_password_receipt, nil)}

      nil ->
        {:noreply, put_flash(socket, :error, gettext("Operator was not found"))}
    end
  end

  defp reject_self_operator_action(socket, operator_id) do
    if self_operator_id?(operator_id, socket.assigns.current_scope) do
      {:error, gettext("Use account settings to change your own password.")}
    else
      :ok
    end
  end

  defp clear_editing(socket) do
    socket
    |> assign(editing_operator: nil, edit_form: nil, edit_lifecycle_base: nil)
    |> flush_stale_pool_options()
  end

  # The form as stored, and with it the email, name, role, Pools and password requirement the
  # editor works from. A form rebuilt from a rejected submission never replaces that snapshot.
  defp assign_stored_edit_form(socket, operator) do
    form = OperatorForm.edit_form(operator)
    assign(socket, edit_form: form, edit_lifecycle_base: OperatorForm.lifecycle_base(form))
  end

  defp editor_lifecycle_base(%{assigns: %{editing_operator: %{id: operator_id}, edit_lifecycle_base: base}}, operator_id), do: base
  defp editor_lifecycle_base(_socket, _operator_id), do: nil

  defp close_create_dialog(socket) do
    socket
    |> assign(
      creating_operator: false,
      create_form: OperatorForm.create_form(),
      temporary_password_receipt: nil
    )
    |> flush_stale_pool_options()
  end

  # Operator events must not rebuild :pool_options while a create/edit dialog
  # is open: the pool checkbox group is submit-only, so a re-render reverts
  # un-submitted ticks. Mark the options stale and refetch on dialog close.
  defp assign_pool_options(socket) do
    if socket.assigns.creating_operator or socket.assigns.editing_operator do
      assign(socket, :pool_options_stale?, true)
    else
      assign(socket,
        pool_options: management_pool_options(socket.assigns.current_scope),
        pool_options_stale?: false
      )
    end
  end

  defp flush_stale_pool_options(socket) do
    if socket.assigns.pool_options_stale? do
      assign(socket,
        pool_options: management_pool_options(socket.assigns.current_scope),
        pool_options_stale?: false
      )
    else
      socket
    end
  end

  defp clear_resetting(socket) do
    assign(socket,
      resetting_operator: nil,
      reset_operation: nil,
      reset_form: OperatorForm.reset_form(),
      password_dialog_receipt: nil
    )
  end

  defp close_password_dialog(socket), do: clear_resetting(socket)

  defp find_operator(socket, operator_id) do
    socket.assigns.current_scope
    |> Accounts.list_operators_for_management()
    |> case do
      {:ok, operators} -> Enum.find(operators, &(&1.id == operator_id))
      {:error, :operator_management_denied} -> nil
    end
  end

  defp assign_operator_management(socket) do
    case Accounts.list_operators_for_management(socket.assigns.current_scope) do
      {:ok, operators} ->
        entries =
          operators
          |> OperatorForm.filter_operators(socket.assigns.operator_filters)
          |> operator_card_entries(socket.assigns.current_scope)

        socket =
          socket
          |> assign(:operator_management_denied?, false)
          |> assign_pool_options()
          |> assign(:operator_count, length(operators))
          |> assign(:active_operator_count, OperatorForm.active_operator_count(operators))
          |> assign(:operators, entries)
          |> prune_operator_panel_views(entries)

        {:ok, socket}

      {:error, :operator_management_denied} ->
        socket =
          socket
          |> assign(:operator_management_denied?, true)
          |> assign(:pool_options, [])
          |> assign(:operator_count, 0)
          |> assign(:active_operator_count, 0)
          |> assign(:operators, [])
          |> assign(:operator_panel_views, %{})

        {:error, :operator_management_denied, socket}
    end
  end

  defp operator_card_entries(operators, current_scope) do
    pool_names_by_id =
      current_scope
      |> management_pool_options()
      |> Map.new(&{&1.id, &1.name})

    Enum.map(operators, fn operator ->
      lifecycle = Accounts.operator_lifecycle(operator)

      pool_names =
        lifecycle.assigned_pool_ids
        |> Enum.map(&Map.get(pool_names_by_id, &1))
        |> Enum.reject(&is_nil/1)
        |> Enum.sort_by(&String.downcase/1)

      %{operator: operator, role: lifecycle.role, pool_names: pool_names}
    end)
  end

  defp prune_operator_panel_views(socket, entries) do
    operator_ids = Enum.map(entries, & &1.operator.id)

    update(socket, :operator_panel_views, &Map.take(&1, operator_ids))
  end

  defp operator_management_denied?(socket), do: socket.assigns.operator_management_denied?

  defp management_pool_options(current_scope) do
    case Pools.list_pools_for_management(current_scope) do
      {:ok, pools} -> pools
      {:error, _reason} -> []
    end
  end

  defp self_operator_id?(operator_id, %{user: %{id: operator_id}}), do: true
  defp self_operator_id?(_operator_id, _current_scope), do: false

  defp error_message(:last_active_owner), do: gettext("At least one active instance owner must remain.")
  defp error_message(:last_active_admin), do: gettext("At least one active instance owner must remain.")
  defp error_message(:invalid_operator_role), do: gettext("Role must be instance owner or instance admin.")
  defp error_message(:invalid_pool_assignment), do: gettext("Assigned Pools were not valid.")
  defp error_message(:invalid_operator), do: gettext("Operator was not found")
  defp error_message(:self_operator_password_change), do: gettext("Use account settings to change your own password.")

  defp error_message(:totp_not_enabled), do: gettext("TOTP is already off for this operator.")

  defp error_message(:operator_management_denied),
    do: gettext("Only instance owners can manage operators.")

  defp error_message(%Ecto.Changeset{} = changeset) do
    changeset
    |> Ecto.Changeset.traverse_errors(&translate_error/1)
    |> Enum.flat_map(fn {field, messages} -> Enum.map(messages, &gettext("%{field} %{message}", field: operator_field_label(field), message: &1)) end)
    |> List.first()
    |> case do
      nil -> gettext("Operator was not saved")
      message -> message
    end
  end

  defp error_message(_reason), do: gettext("Operator action failed")

  defp operator_field_label(:email), do: gettext("email")
  defp operator_field_label(:display_name), do: gettext("display_name")
  defp operator_field_label(:password), do: gettext("password")
  defp operator_field_label(:password_change_required), do: gettext("password_change_required")
  defp operator_field_label(:role), do: gettext("role")
  defp operator_field_label(:pool_ids), do: gettext("pool_ids")
  defp operator_field_label(field), do: to_string(field)

  defp operator_metadata, do: %{}
end
