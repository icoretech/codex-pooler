defmodule CodexPoolerWeb.Admin.InvitesPageComponents do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.BadgeComponents, as: AdminBadges
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.PoolInviteForm
  alias CodexPoolerWeb.DateTimeDisplay
  alias CodexPoolerWeb.RelativeTime
  alias Phoenix.LiveView.JS

  @invite_docs_url "https://www.codex-pooler.com/docs/operators/invites/#active-invite-actions"

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :field_name, :string, required: true
  attr :hidden_id, :string, required: true
  attr :role, :string, required: true
  attr :event, :string, required: true
  attr :value_attr, :atom, required: true
  attr :selected_value, :string, required: true
  attr :options, :list, required: true

  @spec invite_filter_dropdown(map()) :: Phoenix.LiveView.Rendered.t()
  def invite_filter_dropdown(assigns) do
    assigns =
      assign(assigns,
        selected: selected_filter_option(assigns.options, assigns.selected_value)
      )

    ~H"""
    <div class="grid gap-2">
      <input
        type="hidden"
        id={@hidden_id}
        name={"filters[#{@field_name}]"}
        value={@selected_value}
      />
      <details
        id={@id}
        class="dropdown w-full"
        phx-click-away={JS.remove_attribute("open", to: "##{@id}")}
      >
        <summary
          data-role={"#{@role}-trigger"}
          aria-label={@label}
          class="select flex min-h-10 w-full cursor-pointer items-center gap-2 pr-8 text-left text-sm font-normal"
        >
          <.icon name={@selected.icon} class={["size-4 shrink-0", option_icon_class(@selected)]} />
          <span class="truncate">{@selected.label}</span>
        </summary>
        <ul
          data-role={"#{@role}-menu"}
          class="menu dropdown-content z-[60] mt-1 max-h-80 w-full flex-nowrap overflow-y-auto rounded-box border border-base-300 bg-base-100 p-1 !transition-none ![scale:100%] shadow-xl"
        >
          <li :for={option <- @options}>
            <button
              type="button"
              phx-click={@event}
              phx-value-pool-id={filter_option_value(@value_attr, :pool_id, option)}
              phx-value-status={filter_option_value(@value_attr, :status, option)}
              data-role={"#{@role}-option"}
              data-pool-id={filter_option_value(@value_attr, :pool_id, option)}
              data-status={filter_option_value(@value_attr, :status, option)}
              class={[
                "flex items-center gap-2 text-sm",
                option.value == @selected_value && "active"
              ]}
              aria-current={option.value == @selected_value && "true"}
            >
              <.icon name={option.icon} class={["size-4 shrink-0", option_icon_class(option)]} />
              <span class="truncate">{option.label}</span>
            </button>
          </li>
        </ul>
      </details>
    </div>
    """
  end

  attr :invites, :map, required: true
  attr :filtered?, :boolean, default: false
  attr :mailer_configured?, :boolean, required: true
  attr :datetime_preferences, :map, required: true
  attr :now, :any, default: nil

  @spec invites_table(map()) :: Phoenix.LiveView.Rendered.t()
  def invites_table(assigns) do
    assigns = assign(assigns, :now, assigns.now || DateTime.utc_now())

    ~H"""
    <AdminComponents.empty_state
      :if={@invites.items == []}
      id="invite-empty-state"
      icon="hero-envelope"
      title={gettext("No Pool invites")}
      description={if @filtered?, do: gettext("No invites match the current filters.")}
    />

    <div
      :if={@invites.items != []}
      id="invite-table-surface"
      class="min-w-0 overflow-visible rounded-box border border-base-300 bg-base-100"
    >
      <div
        id="invite-table-scroll-region"
        class="overflow-x-auto"
      >
        <table id="invite-table" class="table w-full min-w-[74rem] table-fixed">
          <colgroup>
            <col class="w-32" />
            <col class="w-24" />
            <col class="w-32" />
            <col class="w-48" />
            <col class="w-44" />
            <col class="w-16" />
            <col class="w-56" />
            <col class="w-24" />
            <col class="w-20" />
          </colgroup>
          <thead>
            <tr>
              <th>{gettext("Created")}</th>
              <th class="w-24 text-center">{gettext("Status")}</th>
              <th>{gettext("Pool")}</th>
              <th>{gettext("Codex account email")}</th>
              <th>{gettext("Invited by")}</th>
              <th class="text-center">{gettext("Email")}</th>
              <th>{gettext("Result")}</th>
              <th class="text-center">{gettext("Expires")}</th>
              <th class="text-right">{gettext("Actions")}</th>
            </tr>
          </thead>
          <tbody>
            <tr
              :for={invite <- @invites.items}
              id={"invite-row-#{invite.id}"}
              class="text-sm transition-colors hover:bg-base-200/80"
            >
              <td class="truncate whitespace-nowrap text-xs text-base-content/70">
                {datetime_label(invite.created_at, @datetime_preferences)}
              </td>
              <td class="w-24 text-center">
                <span id={"invite-status-#{invite.id}"} class={status_badge_class(invite.status)}>
                  {status_label(invite.status)}
                </span>
              </td>
              <td class="min-w-44">
                <div class="grid min-w-0 gap-0.5">
                  <span class="truncate font-semibold text-base-content">{invite.pool_name}</span>
                </div>
              </td>
              <td class="truncate font-semibold text-primary">
                <div class="truncate">{invite.invited_email}</div>
                <div id={"invite-locale-#{invite.id}"} class="text-xs font-normal text-base-content/60">
                  {gettext("Email language: %{language}", language: PoolInviteForm.locale_label(invite.locale))}
                </div>
              </td>
              <td class="truncate text-base-content/70">{invite.inviter_email}</td>
              <td class="text-center">
                <span
                  id={"invite-email-sent-#{invite.id}"}
                  class={email_sent_class(invite.email_sent_at)}
                  title={email_sent_label(invite.email_sent_at)}
                  aria-label={email_sent_label(invite.email_sent_at)}
                >
                  <.icon name={email_sent_icon(invite.email_sent_at)} class="size-4" />
                  <span class="sr-only">{email_sent_label(invite.email_sent_at)}</span>
                </span>
              </td>
              <td>
                <div class="grid min-w-0 gap-0.5 text-xs text-base-content/65">
                  <span class="truncate">{result_label(invite, @datetime_preferences)}</span>
                  <span
                    :if={invite.accepted_by_email}
                    class="truncate font-semibold text-base-content"
                  >
                    {invite.accepted_by_email}
                  </span>
                </div>
              </td>
              <td
                id={"invite-expires-#{invite.id}"}
                class="whitespace-nowrap text-center text-xs text-base-content/70"
                title={datetime_label(invite.expires_at, @datetime_preferences)}
              >
                {expiry_label(invite.expires_at, @now)}
              </td>
              <td class="text-right">
                <.invite_actions_menu
                  :if={invite.status == "active"}
                  invite={invite}
                  mailer_configured?={@mailer_configured?}
                />
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </div>
    """
  end

  attr :invite, :map, required: true
  attr :mailer_configured?, :boolean, required: true

  @spec invite_actions_menu(map()) :: Phoenix.LiveView.Rendered.t()
  def invite_actions_menu(assigns) do
    ~H"""
    <div class="dropdown dropdown-end inline-block">
      <button
        id={"invite-actions-menu-#{@invite.id}"}
        type="button"
        class="btn btn-ghost btn-sm btn-square"
        tabindex="0"
        aria-label={gettext("Actions for invite to %{email}", email: @invite.invited_email)}
      >
        <.icon name="hero-ellipsis-vertical" class="size-5" />
      </button>
      <ul
        tabindex="0"
        class="menu dropdown-content z-20 mt-2 w-56 rounded-box border border-base-300 bg-base-100 p-2 shadow-xl"
      >
        <li>
          <AdminComponents.dropdown_action_item
            id={"invite-reissue-#{@invite.id}"}
            icon="hero-paper-airplane"
            label={gettext("Reissue")}
            variant={:positive}
            phx-click="reissue_invite"
            phx-value-id={@invite.id}
            disabled={@invite.status != "active" || !@mailer_configured?}
            title={reissue_title(@invite, @mailer_configured?)}
          />
        </li>
        <li>
          <AdminComponents.dropdown_action_item
            id={"invite-revoke-open-#{@invite.id}"}
            icon="hero-no-symbol"
            label={gettext("Revoke")}
            variant={:danger}
            phx-click="open_revoke_invite"
            phx-value-id={@invite.id}
            disabled={@invite.status != "active"}
          />
        </li>
      </ul>
    </div>
    """
  end

  attr :invite, :map, default: nil

  @spec invite_revoke_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def invite_revoke_dialog(assigns) do
    assigns = assign(assigns, :invite_docs_url, @invite_docs_url)

    ~H"""
    <dialog
      :if={@invite}
      id="invite-revoke-dialog"
      class="modal modal-bottom overflow-x-hidden sm:modal-middle"
      open
    >
      <div class="modal-box sm:max-w-xl border border-base-300 bg-base-100 p-0 shadow-2xl">
        <div class="border-b border-base-300 px-5 py-4 sm:px-6 sm:py-5">
          <p class="text-sm font-semibold uppercase tracking-wide text-error">{gettext("Pool invite")}</p>
          <h2 class="mt-1 text-2xl font-bold text-base-content">
            {gettext("Revoke the invite for %{email}?", email: @invite.invited_email)}
          </h2>
          <p class="mt-2 text-sm leading-6 text-base-content/70">
            {gettext("The invite URL stops working immediately. Upstream accounts already onboarded through it keep working.")}
          </p>
        </div>

        <AdminComponents.dialog_footer
          id="invite-revoke-dialog-footer"
          docs_url={@invite_docs_url}
        >
          <:actions>
            <AdminComponents.action_button
              id="invite-revoke-cancel"
              label={gettext("Cancel")}
              variant={:ghost}
              phx-click="cancel_revoke_invite"
            />
            <AdminComponents.action_button
              id="invite-revoke-confirm"
              icon="hero-no-symbol"
              label={gettext("Revoke")}
              variant={:danger}
              phx-click="confirm_revoke_invite"
              phx-value-id={@invite.id}
            />
          </:actions>
        </AdminComponents.dialog_footer>
      </div>
      <form method="dialog" class="modal-backdrop">
        <button type="button" phx-click="cancel_revoke_invite">{gettext("close")}</button>
      </form>
    </dialog>
    """
  end

  defp selected_filter_option(options, value),
    do: Enum.find(options, &(&1.value == (value || ""))) || List.first(options)

  defp filter_option_value(current_attr, target_attr, option) when current_attr == target_attr,
    do: option.value

  defp filter_option_value(_current_attr, _target_attr, _option), do: nil

  defp option_icon_class(%{tone: :primary}), do: "text-primary"
  defp option_icon_class(%{tone: :success}), do: "text-success"
  defp option_icon_class(%{tone: :warning}), do: "text-warning"
  defp option_icon_class(%{tone: :error}), do: "text-error"
  defp option_icon_class(_option), do: "text-base-content/60"

  defp reissue_title(%{status: status}, _mailer_configured?) when status != "active",
    do: gettext("Only active invites can be reissued")

  defp reissue_title(_invite, false), do: gettext("SMTP is not configured")
  defp reissue_title(_invite, true), do: gettext("Reissue invite email")

  defp status_badge_class(status), do: AdminBadges.status_chip_class(status)

  defp status_label("active"), do: gettext("active")
  defp status_label("accepted"), do: gettext("accepted")
  defp status_label("expired"), do: gettext("expired")
  defp status_label("revoked"), do: gettext("revoked")
  defp status_label(status), do: status

  defp result_label(%{status: "accepted", accepted_at: accepted_at}, datetime_preferences),
    do: gettext("Accepted %{time}", time: datetime_label(accepted_at, datetime_preferences))

  defp result_label(%{status: "revoked", revoked_at: revoked_at}, datetime_preferences),
    do: gettext("Revoked %{time}", time: datetime_label(revoked_at, datetime_preferences))

  defp result_label(%{status: "expired"}, _datetime_preferences), do: gettext("Expired")

  defp result_label(_invite, _datetime_preferences), do: gettext("Awaiting acceptance")

  defp email_sent_icon(%DateTime{}), do: "hero-check-circle"
  defp email_sent_icon(_email_sent_at), do: "hero-minus-circle"

  defp email_sent_class(%DateTime{}), do: "inline-flex justify-center text-success"
  defp email_sent_class(_email_sent_at), do: "inline-flex justify-center text-base-content/35"

  defp email_sent_label(%DateTime{}), do: gettext("Invite email sent")
  defp email_sent_label(_email_sent_at), do: gettext("Invite email not sent")

  defp datetime_label(nil, _datetime_preferences), do: "-"

  defp datetime_label(%DateTime{} = datetime, datetime_preferences) do
    DateTimeDisplay.format_datetime(datetime, datetime_preferences)
  end

  defp expiry_label(nil, _now), do: gettext("No expiry")

  defp expiry_label(%DateTime{} = datetime, %DateTime{} = now) do
    diff_seconds = RelativeTime.seconds_until(datetime, now)

    cond do
      DateTime.compare(datetime, now) != :gt ->
        gettext("Expired")

      diff_seconds < 60 ->
        gettext("in <1 minute")

      diff_seconds < 3_600 ->
        relative_minutes(diff_seconds)

      diff_seconds < 86_400 ->
        pluralized_relative_time("hour", ceil(diff_seconds / 3_600))

      true ->
        pluralized_relative_time("day", ceil(diff_seconds / 86_400))
    end
  end

  defp pluralized_relative_time("hour", count),
    do: ngettext("in %{count} hour", "in %{count} hours", count)

  defp pluralized_relative_time("day", count),
    do: ngettext("in %{count} day", "in %{count} days", count)

  defp pluralized_relative_time("minute", count),
    do: ngettext("in %{count} minute", "in %{count} minutes", count)

  defp relative_minutes(diff_seconds) do
    minutes = ceil(diff_seconds / 60)

    if minutes == 60 do
      pluralized_relative_time("hour", 1)
    else
      pluralized_relative_time("minute", minutes)
    end
  end
end
