defmodule CodexPoolerWeb.Admin.SettingsLive do
  use CodexPoolerWeb, :admin_live_view

  alias CodexPooler.Accounts
  alias CodexPooler.Accounts.{Scope, TOTPSetup}
  alias CodexPooler.InstanceSettings
  alias CodexPooler.MCP
  alias CodexPooler.Pools
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.NotificationCenterHooks
  alias CodexPoolerWeb.Admin.SettingsPageComponents
  alias CodexPoolerWeb.DateTimeDisplay
  alias CodexPoolerWeb.UserAuth

  @default_tab "appearance"
  @tab_ids ~w(appearance account security)

  defp settings_tabs do
    [
      %{id: "appearance", label: gettext("Appearance"), description: gettext("Theme and display defaults")},
      %{id: "account", label: gettext("Account"), description: gettext("Identity details")},
      %{id: "security", label: gettext("Security"), description: gettext("Password and second factor")}
    ]
  end

  @impl true
  def mount(_params, session, socket) do
    user = socket.assigns.current_scope.user

    socket =
      assign(socket,
        page_title: gettext("Settings"),
        selected_tab: @default_tab,
        settings_tabs: settings_tabs(),
        current_user_token: session["user_token"],
        account_form: account_form(user),
        datetime_format_options: DateTimeDisplay.format_options(),
        timezone_options: DateTimeDisplay.timezone_options(),
        password_form: password_form(),
        totp_enabled?: Accounts.totp_enabled?(user),
        totp_setup: nil,
        totp_form: totp_form(),
        mcp_created_secret: nil,
        mcp_delete_key: nil,
        mcp_delete_form: mcp_delete_form(nil)
      )

    {:ok,
     socket
     |> assign_datetime_preferences()
     |> assign_browser_sessions()
     |> assign_mcp_panel()
     |> NotificationCenterHooks.follow_viewer_visibility()}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    {:noreply, assign(socket, :selected_tab, normalize_tab(params["tab"]))}
  end

  @impl true
  def handle_event("save_account", %{"user" => user_params}, socket) do
    case Accounts.update_current_operator_profile(
           socket.assigns.current_scope.user,
           user_params,
           %{}
         ) do
      {:ok, user} ->
        {:noreply,
         socket
         |> assign(:current_scope, Scope.for_user(user))
         |> assign(:account_form, account_form(user))
         |> assign_datetime_preferences()
         |> assign_mcp_panel()
         |> put_flash(:info, gettext("Account settings updated"))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :account_form, to_form(changeset, as: :user))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Account settings could not be updated"))}
    end
  end

  def handle_event("toggle_operator_mcp", %{"mcp_account" => params}, socket) do
    enabled? = truthy_param?(params["enabled"])

    case MCP.set_operator_mcp_enabled(socket.assigns.current_scope.user, enabled?) do
      {:ok, _settings} ->
        message =
          if enabled?, do: gettext("MCP enabled for this operator"), else: gettext("MCP disabled for this operator")

        {:noreply,
         socket
         |> assign_mcp_panel()
         |> put_flash(:info, message)}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("MCP account setting could not be updated"))}
    end
  end

  def handle_event("create_mcp_key", %{"mcp_key" => params}, socket) do
    case MCP.create_operator_token(socket.assigns.current_scope.user, params) do
      {:ok, %{key: key, raw_token: raw_token}} ->
        {:noreply,
         socket
         |> assign_mcp_panel()
         |> assign(:mcp_created_secret, %{key: key, raw_token: raw_token})
         |> put_flash(:info, gettext("MCP key created. Copy the token now."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply, assign(socket, :mcp_key_form, to_form(changeset, as: :mcp_key))}
    end
  end

  def handle_event("close_mcp_created_token", _params, socket) do
    {:noreply, assign(socket, :mcp_created_secret, nil)}
  end

  def handle_event("rename_mcp_key", %{"mcp_key" => %{"id" => key_id} = params}, socket) do
    case MCP.update_operator_token(socket.assigns.current_scope.user, key_id, params) do
      {:ok, _key} ->
        {:noreply,
         socket
         |> assign_mcp_panel()
         |> put_flash(:info, gettext("MCP key label updated"))}

      {:error, %Ecto.Changeset{}} ->
        {:noreply, put_flash(socket, :error, gettext("MCP key label could not be updated"))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign_mcp_panel()
         |> put_flash(:error, gettext("MCP key was not found"))}
    end
  end

  def handle_event("open_delete_mcp_key", %{"id" => key_id}, socket) do
    case MCP.get_operator_token(socket.assigns.current_scope.user, key_id) do
      {:ok, key} ->
        {:noreply,
         socket
         |> assign(:mcp_delete_key, key)
         |> assign(:mcp_delete_form, mcp_delete_form(key))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign_mcp_panel()
         |> put_flash(:error, gettext("MCP key was not found"))}
    end
  end

  def handle_event("cancel_delete_mcp_key", _params, socket) do
    {:noreply, socket |> assign(:mcp_delete_key, nil) |> assign(:mcp_delete_form, mcp_delete_form(nil))}
  end

  def handle_event("confirm_delete_mcp_key", %{"mcp_key_delete" => %{"id" => key_id}}, socket) do
    case MCP.delete_operator_token(socket.assigns.current_scope.user, key_id) do
      {:ok, _key} ->
        {:noreply,
         socket
         |> assign(:mcp_delete_key, nil)
         |> assign(:mcp_delete_form, mcp_delete_form(nil))
         |> assign_mcp_panel()
         |> put_flash(:info, gettext("MCP key deleted"))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:mcp_delete_key, nil)
         |> assign(:mcp_delete_form, mcp_delete_form(nil))
         |> assign_mcp_panel()
         |> put_flash(:error, gettext("MCP key was not found"))}
    end
  end

  # Nothing is stored yet, so leaving the page now changes nothing for the next sign-in.
  def handle_event("start_totp_setup", _params, socket) do
    cond do
      socket.assigns.totp_setup ->
        {:noreply, socket}

      Accounts.totp_enabled?(socket.assigns.current_scope.user) ->
        {:noreply,
         socket
         |> assign(:totp_enabled?, true)
         |> put_flash(:info, gettext("TOTP is already enabled"))}

      true ->
        {:noreply, assign(socket, totp_enabled?: false, totp_setup: Accounts.new_totp_setup(), totp_form: totp_form())}
    end
  end

  def handle_event("confirm_totp_setup", params, %{assigns: %{totp_setup: %TOTPSetup{secret: secret} = setup}} = socket) when is_binary(secret) do
    %{current_scope: %{user: user}, current_user_token: session_token} = socket.assigns

    case Accounts.confirm_totp_setup(user, setup, params["totp_code"], session_token) do
      {:ok, confirmed} ->
        {:noreply,
         socket
         |> assign(totp_enabled?: true, totp_setup: confirmed, totp_form: totp_form())
         |> put_flash(:info, gettext("TOTP enabled"))}

      {:error, :invalid_totp_code} ->
        error = gettext("This code is not valid. Enter the one your app shows now.")
        {:noreply, assign(socket, :totp_form, totp_form(totp_code: {error, []}))}

      {:error, :totp_already_enabled} ->
        {:noreply,
         socket
         |> assign(totp_enabled?: true, totp_setup: nil, totp_form: totp_form())
         |> put_flash(:error, gettext("TOTP was already turned on in another window. Delete the entry you just added to your app."))}

      {:error, :invalid_session} ->
        {:noreply, redirect(socket, to: ~p"/login")}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("TOTP setup failed"))}
    end
  end

  def handle_event("confirm_totp_setup", _params, socket), do: {:noreply, socket}

  # A cancel that crosses an accepted code must not discard the recovery codes unseen.
  def handle_event("cancel_totp_setup", _params, %{assigns: %{totp_setup: %TOTPSetup{secret: nil}}} = socket), do: {:noreply, socket}

  def handle_event("cancel_totp_setup", _params, socket) do
    {:noreply, assign(socket, totp_setup: nil, totp_form: totp_form())}
  end

  def handle_event("close_totp_recovery_codes", _params, socket) do
    {:noreply, assign(socket, :totp_setup, nil)}
  end

  def handle_event("save_password", %{"user" => user_params}, socket) do
    with :ok <- validate_password_confirmation(user_params),
         {:ok, user} <-
           Accounts.change_current_user_password(
             socket.assigns.current_scope.user,
             user_params,
             %{},
             socket.assigns.current_user_token
           ) do
      UserAuth.disconnect_user_sessions(user.id,
        except_live_socket_id: UserAuth.live_socket_id_for_token(socket.assigns.current_user_token)
      )

      {:noreply,
       socket
       |> assign(:current_scope, Scope.for_user(user))
       |> assign(:password_form, password_form())
       |> assign_browser_sessions()
       |> put_flash(:info, gettext("Password updated"))}
    else
      {:error, :password_confirmation_mismatch} ->
        {:noreply,
         socket
         |> assign(:password_form, password_form())
         |> put_flash(:error, gettext("Passwords do not match."))}

      {:error, :invalid_current_password} ->
        {:noreply,
         socket
         |> assign(:password_form, password_form())
         |> put_flash(:error, gettext("Current password is incorrect."))}

      {:error, %Ecto.Changeset{} = changeset} ->
        {:noreply,
         socket
         |> assign(:password_form, password_form())
         |> put_flash(:error, changeset_error(changeset))}

      {:error, _reason} ->
        {:noreply,
         socket
         |> assign(:password_form, password_form())
         |> put_flash(:error, gettext("Password could not be updated"))}
    end
  end

  def handle_event("logout_other_sessions", _params, socket) do
    user = socket.assigns.current_scope.user
    current_token = socket.assigns.current_user_token

    case Accounts.revoke_other_user_sessions(user, current_token, %{}) do
      {:ok, count} when count > 0 ->
        UserAuth.disconnect_user_sessions(user.id,
          except_live_socket_id: UserAuth.live_socket_id_for_token(current_token)
        )

        {:noreply,
         socket
         |> assign_browser_sessions()
         |> put_flash(:info, gettext("Other sessions signed out"))}

      {:ok, _count} ->
        {:noreply,
         socket
         |> assign_browser_sessions()
         |> put_flash(:info, gettext("No other sessions to sign out"))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Other sessions could not be signed out"))}
    end
  end

  def handle_event("logout_session", %{"id" => session_id}, socket) do
    user = socket.assigns.current_scope.user
    current_token = socket.assigns.current_user_token

    case Accounts.revoke_user_session(user, session_id, current_token, %{}) do
      {:ok, %{current?: true, revoked_count: count}} when count > 0 ->
        UserAuth.disconnect_user_session(user.id, session_id)

        {:noreply,
         socket
         |> put_flash(:info, gettext("Browser session signed out"))
         |> redirect(to: ~p"/login")}

      {:ok, %{current?: false, revoked_count: count}} when count > 0 ->
        UserAuth.disconnect_user_session(user.id, session_id)

        {:noreply,
         socket
         |> assign_browser_sessions()
         |> put_flash(:info, gettext("Browser session signed out"))}

      {:ok, _result} ->
        {:noreply,
         socket
         |> assign_browser_sessions()
         |> put_flash(:info, gettext("Browser session was already signed out"))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Browser session could not be signed out"))}
    end
  end

  # These settings are the viewer's own and do not depend on its role or
  # Pools; only the shell's owner-only navigation does, and it follows the
  # scope the notification center re-read before sending this (findings#206
  # row 206-410).
  @impl true
  def handle_info({NotificationCenterHooks, :viewer_visibility_changed}, socket), do: {:noreply, socket}

  @impl true
  def render(assigns) do
    ~H"""
    <AdminComponents.admin_shell
      flash={@flash}
      current_scope={@current_scope}
      locale={@locale}
      locale_preference={@locale_preference}
      active_nav={:settings}
      alert_notification_center={@alert_notification_center}
      openai_status_aggregate={@openai_status_aggregate}
    >
      <section id="admin-settings-live" class="grid min-w-0 gap-6">
        <AdminComponents.page_header
          id="settings-page-header"
          title={gettext("Settings")}
          description={gettext("Your operator account: profile, password, two-factor, and browser sessions.")}
        />

        <section id="settings-workspace" class="grid gap-4">
          <SettingsPageComponents.tab_picker tabs={@settings_tabs} selected_tab={@selected_tab} />

          <SettingsPageComponents.appearance_panel :if={@selected_tab == "appearance"} locale={@locale} locale_preference={@locale_preference} current_scope={@current_scope} />

          <SettingsPageComponents.account_panel
            :if={@selected_tab == "account"}
            account_form={@account_form}
            datetime_preferences={@datetime_preferences}
            datetime_format_options={@datetime_format_options}
            timezone_options={@timezone_options}
            owner?={Pools.owner?(@current_scope)}
            mcp_global_enabled?={@mcp_global_enabled?}
            mcp_account_enabled?={@mcp_account_enabled?}
            mcp_toggle_form={@mcp_toggle_form}
            mcp_key_form={@mcp_key_form}
            mcp_keys={@mcp_keys}
            mcp_rename_forms={@mcp_rename_forms}
            mcp_created_secret={@mcp_created_secret}
            mcp_delete_key={@mcp_delete_key}
            mcp_delete_form={@mcp_delete_form}
          />

          <SettingsPageComponents.security_panel
            :if={@selected_tab == "security"}
            current_scope={@current_scope}
            datetime_preferences={@datetime_preferences}
            totp_enabled?={@totp_enabled?}
            totp_setup={@totp_setup}
            totp_form={@totp_form}
            password_form={@password_form}
            browser_sessions={@browser_sessions}
          />
        </section>
      </section>
    </AdminComponents.admin_shell>
    """
  end

  defp account_form(user), do: to_form(Accounts.change_operator(user), as: :user)
  defp password_form, do: to_form(%{}, as: :user)

  # The field has no form prefix, so its submitted name is the one the logger filters.
  # What was typed never comes back: the form keeps an error, not the code.
  defp totp_form(errors \\ []), do: to_form(%{"totp_code" => ""}, errors: errors)

  defp mcp_key_form, do: to_form(%{"label" => ""}, as: :mcp_key)
  defp mcp_delete_form(nil), do: to_form(%{"id" => ""}, as: :mcp_key_delete)
  defp mcp_delete_form(key), do: to_form(%{"id" => key.id}, as: :mcp_key_delete)

  defp mcp_toggle_form(enabled?) do
    to_form(%{"enabled" => enabled?}, as: :mcp_account)
  end

  defp mcp_rename_forms(keys) do
    Map.new(keys, fn key ->
      {key.id, to_form(%{"id" => key.id, "label" => key.label}, as: :mcp_key)}
    end)
  end

  defp assign_datetime_preferences(socket) do
    assign(
      socket,
      :datetime_preferences,
      DateTimeDisplay.preferences_for_user(socket.assigns.current_scope.user)
    )
  end

  defp assign_mcp_panel(socket) do
    user = socket.assigns.current_scope.user
    {:ok, keys} = MCP.list_operator_tokens(user)
    account_enabled? = MCP.operator_mcp_enabled?(user)

    assign(socket,
      mcp_global_enabled?: InstanceSettings.current().mcp.enabled,
      mcp_account_enabled?: account_enabled?,
      mcp_toggle_form: mcp_toggle_form(account_enabled?),
      mcp_key_form: mcp_key_form(),
      mcp_keys: keys,
      mcp_rename_forms: mcp_rename_forms(keys)
    )
  end

  defp truthy_param?(value) when value in [true, "true", "on", "1", 1], do: true
  defp truthy_param?(_value), do: false

  defp assign_browser_sessions(socket) do
    assign(
      socket,
      :browser_sessions,
      Accounts.list_user_sessions(
        socket.assigns.current_scope.user,
        socket.assigns.current_user_token
      )
    )
  end

  defp normalize_tab(tab) when tab in @tab_ids, do: tab
  defp normalize_tab(_tab), do: @default_tab

  defp validate_password_confirmation(%{
         "new_password" => password,
         "new_password_confirmation" => password
       })
       when password not in [nil, ""] do
    :ok
  end

  defp validate_password_confirmation(%{
         "new_password" => password,
         "new_password_confirmation" => confirmation
       })
       when password != confirmation or confirmation in [nil, ""] do
    {:error, :password_confirmation_mismatch}
  end

  defp validate_password_confirmation(_params), do: {:error, :password_confirmation_mismatch}

  defp changeset_error(changeset) do
    changeset.errors
    |> Enum.map(fn {field, error} ->
      gettext("%{field} %{message}", field: password_field_label(field), message: translate_error(error))
    end)
    |> List.first()
    |> Kernel.||(gettext("Password change failed."))
  end

  defp password_field_label(:current_password), do: gettext("Current password")
  defp password_field_label(:new_password), do: gettext("New password")
  defp password_field_label(:new_password_confirmation), do: gettext("Confirm new password")
  defp password_field_label(:password), do: gettext("Password")
  defp password_field_label(field), do: Phoenix.Naming.humanize(field)
end
