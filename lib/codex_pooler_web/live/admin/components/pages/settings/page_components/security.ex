defmodule CodexPoolerWeb.Admin.SettingsPageComponents.Security do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPooler.Accounts.TOTPSetup
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.DateTimeDisplay

  attr :totp_enabled?, :boolean, required: true
  attr :totp_setup, TOTPSetup, default: nil
  attr :totp_form, :any, required: true
  attr :current_scope, :any, required: true
  attr :datetime_preferences, :map, required: true
  attr :password_form, :any, required: true
  attr :browser_sessions, :list, required: true

  @spec panel(map()) :: Phoenix.LiveView.Rendered.t()
  def panel(assigns) do
    ~H"""
    <section id="settings-security-panel" class="grid gap-4">
      <.totp_panel
        current_scope={@current_scope}
        totp_enabled?={@totp_enabled?}
        totp_setup={@totp_setup}
        totp_form={@totp_form}
      />
      <.password_panel password_form={@password_form} />
      <.browser_sessions_panel
        browser_sessions={@browser_sessions}
        datetime_preferences={@datetime_preferences}
      />
    </section>
    """
  end

  attr :totp_enabled?, :boolean, required: true
  attr :totp_setup, TOTPSetup, default: nil
  attr :totp_form, :any, required: true
  attr :current_scope, :any, required: true

  defp totp_panel(assigns) do
    ~H"""
    <div class="rounded-box border border-base-300 bg-base-100 p-5">
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div class="grid gap-2">
          <p class="text-xs font-semibold uppercase tracking-wide text-base-content/45">
            {gettext("Second factor")}
          </p>
          <h3 class="text-xl font-semibold text-base-content">{gettext("Authenticator app")}</h3>
          <p id="settings-totp-status" class="text-sm leading-6 text-base-content/65">
            {if @totp_enabled?,
              do: gettext("TOTP enabled"),
              else: gettext("TOTP not set up")}
          </p>
        </div>
        <AdminComponents.action_button
          :if={!@totp_enabled? && !@totp_setup}
          id="settings-enable-totp"
          icon="hero-shield-check"
          label={gettext("Set up TOTP")}
          phx-click="start_totp_setup"
          variant={:primary}
        />
      </div>

      <.totp_scan :if={pending_setup?(@totp_setup)} setup={@totp_setup} form={@totp_form} user={@current_scope.user} />
      <.recovery_codes :if={@totp_setup && !pending_setup?(@totp_setup)} setup={@totp_setup} />
    </div>
    """
  end

  attr :setup, TOTPSetup, required: true
  attr :form, :any, required: true
  attr :user, :any, required: true

  defp totp_scan(assigns) do
    ~H"""
    <div
      id="settings-totp-setup"
      class="mt-5 grid gap-4 rounded-box border border-warning/25 bg-warning/10 p-4 lg:grid-cols-[13rem_minmax(0,1fr)]"
    >
      <div
        id="settings-totp-setup-tools"
        class="grid content-start gap-3"
        phx-hook="TotpSetupTools"
        data-otpauth-uri={totp_otpauth_uri(@setup, @user)}
        data-qr-label={gettext("Authenticator app QR code")}
        data-qr-error-label={gettext("QR code could not be rendered")}
      >
        <div class="rounded-box border border-base-300 bg-base-100 p-3">
          <div
            id="settings-totp-qr"
            data-totp-qr
            data-qr-size="176"
            class="size-44"
          >
          </div>
        </div>
        <button
          id="settings-totp-secret-copy"
          type="button"
          class="btn btn-secondary btn-sm gap-2"
          phx-hook="ClipboardCopy"
          data-copy-text={@setup.secret}
          data-copy-label={gettext("Copy secret")}
          data-copied-label={gettext("Copied")}
        >
          <.icon name="hero-clipboard-document" class="copy-icon size-4" />
          <span data-copy-label>{gettext("Copy secret")}</span>
        </button>
      </div>
      <div class="grid min-w-0 content-start gap-4">
        <p class="text-sm leading-6 text-base-content/70">
          {gettext("Scan the QR code, or enter the secret in your authenticator app. TOTP turns on when you enter the code the app shows.")}
        </p>
        <code
          id="settings-totp-secret"
          class="break-all rounded-box border border-base-300 bg-base-100 p-3 font-mono text-sm"
        >
          {@setup.secret}
        </code>
        <.form
          id="settings-totp-form"
          for={@form}
          phx-submit="confirm_totp_setup"
          autocomplete="off"
          class="grid gap-2"
        >
          <div class="max-w-xs">
            <.input
              field={@form[:totp_code]}
              type="text"
              label={gettext("Six-digit code")}
              inputmode="numeric"
              autocomplete="one-time-code"
              required
            />
          </div>
          <div class="flex flex-wrap gap-2">
            <AdminComponents.action_button
              id="settings-totp-cancel"
              label={gettext("Cancel")}
              variant={:ghost}
              phx-click="cancel_totp_setup"
            />
            <AdminComponents.action_button
              id="settings-totp-submit"
              icon="hero-shield-check"
              label={gettext("Turn on TOTP")}
              type="submit"
              variant={:primary}
            />
          </div>
        </.form>
      </div>
    </div>
    """
  end

  attr :setup, TOTPSetup, required: true

  defp recovery_codes(assigns) do
    ~H"""
    <div id="settings-totp-recovery" class="mt-5 grid gap-4 rounded-box border border-warning/25 bg-warning/10 p-4">
      <div class="flex flex-wrap items-start justify-between gap-3">
        <div class="grid gap-1">
          <p class="font-semibold text-base-content">{gettext("Save your recovery codes now")}</p>
          <p class="text-sm leading-6 text-base-content/70">
            {gettext("If you lose the authenticator app, each code signs you in once. They are not shown again.")}
          </p>
        </div>
        <div class="flex flex-wrap gap-2">
          <button
            id="settings-totp-recovery-copy"
            type="button"
            class="btn btn-secondary btn-sm gap-2"
            phx-hook="ClipboardCopy"
            data-copy-text={recovery_codes_text(@setup)}
            data-copy-label={gettext("Copy codes")}
            data-copied-label={gettext("Copied")}
          >
            <.icon name="hero-clipboard-document" class="copy-icon size-4" />
            <span data-copy-label>{gettext("Copy codes")}</span>
          </button>
          <a
            id="settings-totp-recovery-download"
            class="btn btn-secondary btn-sm gap-2"
            href={recovery_codes_data_uri(@setup)}
            download="codex-pooler-recovery-codes.txt"
          >
            <.icon name="hero-arrow-down-tray" class="size-4" />
            <span>{gettext("Download")}</span>
          </a>
          <AdminComponents.action_button
            id="settings-totp-recovery-done"
            icon="hero-check"
            label={gettext("Done")}
            variant={:primary}
            phx-click="close_totp_recovery_codes"
          />
        </div>
      </div>
      <ul id="settings-totp-recovery-codes" class="grid gap-1 sm:grid-cols-2">
        <li
          :for={index <- recovery_code_indexes(@setup)}
          class="rounded border border-base-300 bg-base-100 px-3 py-2 font-mono text-xs"
        >
          {Enum.at(@setup.recovery_codes, index)}
        </li>
      </ul>
    </div>
    """
  end

  defp pending_setup?(%TOTPSetup{secret: secret}), do: is_binary(secret)
  defp pending_setup?(nil), do: false

  attr :password_form, :any, required: true

  defp password_panel(assigns) do
    ~H"""
    <div class="rounded-box border border-base-300 bg-base-100 p-4">
      <.form
        id="settings-password-form"
        for={@password_form}
        phx-submit="save_password"
        autocomplete="off"
        class="grid gap-4"
      >
        <div class="grid gap-3 lg:grid-cols-[minmax(0,1fr)_minmax(0,2fr)]">
          <div>
            <p class="text-xs font-semibold uppercase tracking-wide text-base-content/45">
              {gettext("Password")}
            </p>
            <h3 class="mt-1 text-xl font-semibold text-base-content">{gettext("Change password")}</h3>
            <p class="mt-1 text-sm leading-6 text-base-content/65">
              {gettext("Enter your current password and choose the password you will use next.")}
            </p>
          </div>
          <div class="grid gap-4 md:grid-cols-3">
            <.input
              id="settings-current-password"
              field={@password_form[:current_password]}
              type="password"
              label={gettext("Current password")}
              autocomplete="current-password"
              required
            />
            <.input
              id="settings-new-password"
              field={@password_form[:new_password]}
              type="password"
              label={gettext("New password")}
              autocomplete="new-password"
              required
            />
            <.input
              id="settings-new-password-confirmation"
              field={@password_form[:new_password_confirmation]}
              type="password"
              label={gettext("Confirm new password")}
              autocomplete="new-password"
              required
            />
          </div>
        </div>
        <div class="flex justify-end border-t border-base-300 pt-4">
          <AdminComponents.action_button
            id="settings-password-submit"
            icon="hero-lock-closed"
            label={gettext("Update password")}
            type="submit"
            variant={:primary}
          />
        </div>
      </.form>
    </div>
    """
  end

  attr :browser_sessions, :list, required: true
  attr :datetime_preferences, :map, required: true

  defp browser_sessions_panel(assigns) do
    ~H"""
    <div
      id="settings-session-panel"
      class="rounded-box border border-base-300 bg-base-100 p-5"
    >
      <div class="flex flex-wrap items-start justify-between gap-4">
        <div class="grid gap-2">
          <p class="text-xs font-semibold uppercase tracking-wide text-base-content/45">
            {gettext("Sessions")}
          </p>
          <h3 class="text-xl font-semibold text-base-content">{gettext("Browser sessions")}</h3>
          <p class="text-sm leading-6 text-base-content/65">
            {gettext("Review active browser sessions for this operator account.")}
          </p>
        </div>
        <AdminComponents.action_button
          id="settings-logout-other-sessions"
          icon="hero-arrow-left-start-on-rectangle"
          label={gettext("Log out other sessions")}
          phx-click="logout_other_sessions"
          disabled={other_session_count(@browser_sessions) == 0}
          variant={:secondary}
        />
      </div>

      <ul id="settings-session-list" class="mt-5 grid gap-2">
        <li
          :for={session <- @browser_sessions}
          id={"settings-session-#{session.id}"}
          data-session-device={session_device(session)}
          class="grid min-w-0 gap-3 rounded-box border border-base-300 bg-base-100 p-4 md:grid-cols-[12rem_minmax(0,1fr)_auto]"
        >
          <div class="flex min-w-0 items-center gap-3">
            <span class="grid size-9 shrink-0 place-items-center rounded-field bg-base-200 text-base-content/70">
              <.icon name={session_icon(session)} class="size-5" />
            </span>
            <div class="min-w-0">
              <p class="truncate font-semibold leading-5 text-base-content">
                {session_title(session)}
              </p>
              <span
                :if={session.current?}
                id="settings-current-session-badge"
                class={[CodexPoolerWeb.Admin.BadgeComponents.metadata_chip_class(:primary), "mt-1"]}
              >
                {gettext("This session")}
              </span>
            </div>
          </div>
          <div class="grid min-w-0 content-center gap-1">
            <p
              id={"settings-session-user-agent-#{session.id}"}
              class="truncate text-sm leading-5 text-base-content/65"
            >
              {user_agent_label(session.user_agent)}
            </p>
            <p class="text-xs leading-5 text-base-content/50">
              {gettext("IP %{ip} · Created %{created} · Last seen %{last_seen} · Expires %{expires}",
                ip: ip_address_label(session.ip_address),
                created: datetime_label(session.created_at, @datetime_preferences),
                last_seen: datetime_label(session.last_seen_at, @datetime_preferences),
                expires: datetime_label(session.expires_at, @datetime_preferences)
              )}
            </p>
          </div>
          <button
            id={"settings-session-revoke-#{session.id}"}
            type="button"
            class="btn btn-secondary btn-sm gap-2 md:self-center"
            phx-click="logout_session"
            phx-value-id={session.id}
          >
            <.icon name="hero-arrow-left-start-on-rectangle" class="size-4" />
            <span>{gettext("Sign out")}</span>
          </button>
        </li>
      </ul>
    </div>
    """
  end

  defp totp_otpauth_uri(%{secret: secret}, user) when is_binary(secret) do
    label =
      ["Codex Pooler", user.email || "operator"]
      |> Enum.join(":")
      |> URI.encode(&URI.char_unreserved?/1)

    query =
      URI.encode_query(%{
        secret: secret,
        issuer: "Codex Pooler",
        algorithm: "SHA1",
        digits: "6",
        period: "30"
      })

    "otpauth://totp/#{label}?#{query}"
  end

  # LiveView keeps the values a list is rendered from in the page process, so the list goes
  # over positions: a crash report then shows numbers instead of the codes.
  defp recovery_code_indexes(%TOTPSetup{recovery_codes: codes}), do: Enum.to_list(0..(length(codes) - 1)//1)

  defp recovery_codes_text(%{recovery_codes: codes}) when is_list(codes) do
    Enum.join(codes, "\n") <> "\n"
  end

  defp recovery_codes_data_uri(setup) do
    "data:text/plain;charset=utf-8,#{URI.encode(recovery_codes_text(setup))}"
  end

  defp other_session_count(sessions), do: Enum.count(sessions, &(not &1.current?))

  defp session_icon(session) do
    case session_device(session) do
      "mobile" -> "hero-device-phone-mobile"
      "tablet" -> "hero-device-tablet"
      _device -> "hero-computer-desktop"
    end
  end

  defp session_device(%{user_agent: user_agent}) when is_binary(user_agent) do
    user_agent = String.downcase(user_agent)

    cond do
      String.contains?(user_agent, ["ipad", "tablet"]) -> "tablet"
      String.contains?(user_agent, ["mobile", "iphone", "android"]) -> "mobile"
      true -> "desktop"
    end
  end

  defp session_device(_session), do: "desktop"

  defp session_title(%{current?: true}), do: gettext("Current browser")
  defp session_title(_session), do: gettext("Browser session")

  defp user_agent_label(user_agent) when is_binary(user_agent) and user_agent != "",
    do: user_agent

  defp user_agent_label(_user_agent), do: gettext("Unknown browser")

  defp ip_address_label(ip_address) when is_binary(ip_address) and ip_address != "",
    do: ip_address

  defp ip_address_label(_ip_address), do: gettext("not recorded")

  defp datetime_label(datetime, preferences) do
    DateTimeDisplay.format_datetime(datetime, preferences, missing_label: gettext("not yet"))
  end
end
