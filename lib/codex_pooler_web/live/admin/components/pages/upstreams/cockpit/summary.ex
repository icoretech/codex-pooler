defmodule CodexPoolerWeb.Admin.UpstreamCockpitComponents.Summary do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.AvatarComponents
  alias CodexPoolerWeb.Admin.BadgeComponents, as: AdminBadges
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.Formatting, as: ResetFormatting
  alias CodexPoolerWeb.Admin.UpstreamCockpitComponents.Formatting
  alias CodexPoolerWeb.Admin.UpstreamCockpitReadModel
  alias CodexPoolerWeb.Admin.UpstreamPageComponents.DeletionNotice

  @doc """
  Relink in progress: a status timeline for the account's pending OAuth flow,
  rendered in the rail directly above Actions and only while a flow is
  actively pending. The lone action is cancelling the flow — a browser flow
  cannot be resumed because its authorization link never leaves the session
  that started it.
  """
  attr :cockpit, :map, required: true
  attr :datetime_preferences, :map, required: true
  attr :now, :any, default: nil

  @spec relink_card(map()) :: Phoenix.LiveView.Rendered.t()
  def relink_card(assigns) do
    now = assigns.now || DateTime.utc_now()

    assigns =
      assigns
      |> assign(:now, now)
      |> assign(
        :flow,
        UpstreamCockpitReadModel.pending_relink_flow(assigns.cockpit.oauth_flows, now)
      )

    ~H"""
    <section
      :if={@flow}
      id="upstream-cockpit-relink"
      data-flow-kind={@flow.flow_kind}
      aria-label={gettext("OAuth relink in progress")}
      class="min-w-0 overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <header class={[
        "flex flex-wrap items-center justify-between gap-3 border-b border-base-300 px-4 py-3",
        relink_wash_class(@flow.flow_kind)
      ]}>
        <h2 class="flex items-center gap-2.5 text-base font-semibold leading-5 text-base-content">
          <span class="relative flex size-2" aria-hidden="true">
            <span class={[
              "absolute inline-flex h-full w-full rounded-full opacity-60 motion-safe:animate-ping",
              relink_dot_class(@flow.flow_kind)
            ]}></span>
            <span class={[
              "relative inline-flex size-2 rounded-full",
              relink_dot_class(@flow.flow_kind)
            ]}></span>
          </span>
          <span>{gettext("Relink in progress")}</span>
        </h2>
        <span
          id="upstream-cockpit-relink-kind"
          class={[
            AdminBadges.metadata_chip_class(relink_chip_tone(@flow.flow_kind)),
            "!px-2 !py-0.5 !text-[10px] uppercase"
          ]}
        >
          {flow_kind_label(@flow.flow_kind)}
        </span>
      </header>

      <ol class="grid px-4 py-3" role="list">
        <.relink_step
          done
          connector
          title={relink_issued_title(@flow.flow_kind)}
          time={ResetFormatting.relative_time_label(@flow.inserted_at, @now)}
          time_title={Formatting.format_oauth_flow_time(@flow.inserted_at, @datetime_preferences)}
          hint={relink_issued_hint(@flow.flow_kind)}
        >
          <div :if={@flow.device} class="flex flex-wrap items-center gap-3 pt-1">
            <span class="inline-flex items-center gap-1 rounded-lg border border-base-300 bg-base-200/60 py-1 pl-3 pr-1">
              <code
                id="upstream-cockpit-relink-code"
                class="font-mono text-[13px] font-semibold tracking-[0.12em] text-base-content"
              >
                {@flow.device.user_code}
              </code>
              <button
                id="upstream-cockpit-relink-copy-code"
                type="button"
                class="btn btn-ghost btn-xs btn-square text-base-content/45 hover:text-base-content"
                phx-hook="ClipboardCopy"
                phx-update="ignore"
                data-copy-text={@flow.device.user_code}
                aria-label={gettext("Copy device code")}
              >
                <.icon name="hero-clipboard-document" class="copy-icon size-3.5" />
              </button>
            </span>
            <div
              :if={@flow.device.verification_uri}
              class="flex min-w-0 items-center gap-1"
            >
              <a
                id="upstream-cockpit-relink-verification-link"
                href={@flow.device.verification_uri}
                target="_blank"
                rel="noopener noreferrer"
                class="inline-flex min-w-0 items-center gap-1 text-xs font-semibold text-info hover:underline"
              >
                <span>{gettext("Open verification page")}</span>
                <.icon name="hero-arrow-top-right-on-square" class="size-3 shrink-0" />
              </a>
              <AdminComponents.clipboard_button
                id="upstream-cockpit-relink-copy-verification-url"
                copy_text={@flow.device.verification_uri}
                aria_label={gettext("Copy device verification URL")}
                class="btn btn-ghost btn-xs btn-square text-base-content/45 hover:text-base-content"
                icon_class="size-3.5"
              />
            </div>
          </div>
        </.relink_step>
        <.relink_step
          pulse_class={relink_dot_class(@flow.flow_kind)}
          title={relink_waiting_title(@flow.flow_kind)}
          time={relink_checked_label(@flow, @now)}
          time_title={Formatting.format_oauth_flow_time(@flow.last_polled_at, @datetime_preferences)}
          hint={relink_waiting_hint(@flow.flow_kind)}
        />
      </ol>

      <footer class="flex items-center justify-between gap-3 border-t border-base-300/70 bg-base-200/25 px-4 py-1.5">
        <span
          id="upstream-cockpit-relink-expiry"
          title={Formatting.format_oauth_flow_time(@flow.expires_at, @datetime_preferences)}
          class="inline-flex items-baseline gap-1.5 text-[11px] tabular-nums text-base-content/55"
        >
          <.icon name="hero-clock" class="size-3 shrink-0 translate-y-0.5" />
          <span>{gettext("expires %{time}", time: ResetFormatting.relative_time_label(@flow.expires_at, @now))}</span>
        </span>
        <button
          id="upstream-cockpit-relink-cancel"
          type="button"
          phx-click="cancel_pending_oauth_flow"
          phx-value-id={@flow.id}
          class="btn btn-ghost btn-xs text-base-content/55 hover:text-error"
        >
          {gettext("Cancel flow")}
        </button>
      </footer>
    </section>
    """
  end

  attr :title, :string, required: true
  attr :done, :boolean, default: false
  attr :connector, :boolean, default: false
  attr :pulse_class, :string, default: nil
  attr :time, :string, default: nil
  attr :time_title, :string, default: nil
  attr :hint, :string, default: nil
  slot :inner_block

  defp relink_step(assigns) do
    ~H"""
    <li class="relative grid gap-1 pb-3.5 pl-6 last:pb-0">
      <span
        :if={@connector}
        class="absolute bottom-0 left-[3.5px] top-4 w-px bg-base-300/80"
        aria-hidden="true"
      ></span>
      <span class="absolute left-0 top-1 flex size-2" aria-hidden="true">
        <span
          :if={@pulse_class}
          class={[
            "absolute inline-flex h-full w-full rounded-full opacity-60 motion-safe:animate-ping",
            @pulse_class
          ]}
        ></span>
        <span class={[
          "relative inline-flex size-2 rounded-full",
          relink_step_dot(@done, @pulse_class)
        ]}></span>
      </span>
      <div class="flex items-baseline justify-between gap-3">
        <h3 class="text-[13px] font-semibold leading-4 text-base-content">{@title}</h3>
        <span
          :if={@time}
          title={@time_title}
          class="shrink-0 text-[11px] tabular-nums text-base-content/45"
        >
          {@time}
        </span>
      </div>
      <p :if={@hint} class="text-xs leading-5 text-base-content/60">{@hint}</p>
      {render_slot(@inner_block)}
    </li>
    """
  end

  defp relink_step_dot(true, _pulse_class), do: "bg-success"
  defp relink_step_dot(false, pulse_class) when is_binary(pulse_class), do: pulse_class
  defp relink_step_dot(false, _pulse_class), do: "bg-base-300"

  defp relink_wash_class("browser"), do: "bg-primary/5"
  defp relink_wash_class(_kind), do: "bg-info/5"

  defp relink_dot_class("browser"), do: "bg-primary"
  defp relink_dot_class(_kind), do: "bg-info"

  defp flow_kind_label("browser"), do: gettext("browser flow")
  defp flow_kind_label("device"), do: gettext("device flow")
  defp flow_kind_label(kind), do: gettext("%{kind} flow", kind: kind)

  defp relink_chip_tone("browser"), do: :primary
  defp relink_chip_tone(_kind), do: :info

  defp relink_issued_title("device"), do: gettext("Device code issued")
  defp relink_issued_title(_kind), do: gettext("Authorization link issued")

  defp relink_issued_hint("device"),
    do: gettext("Enter this code on the provider's verification page to finish linking this account.")

  defp relink_issued_hint(_kind),
    do: gettext("The link only lives in the browser tab where it was opened — it can't be reissued here.")

  defp relink_waiting_title("device"), do: gettext("Waiting for confirmation")
  defp relink_waiting_title(_kind), do: gettext("Waiting for authorization")

  defp relink_waiting_hint("device"),
    do: gettext("The page that started this relink checks the provider until the code is confirmed. If that page is closed, cancel this flow and start again.")

  defp relink_waiting_hint(_kind),
    do: gettext("Paste the callback URL in the dialog that started this relink to finish. If that dialog is closed, cancel this flow and start again.")

  defp relink_checked_label(%{last_polled_at: %DateTime{} = polled_at}, now),
    do: gettext("checked %{time}", time: ResetFormatting.relative_time_label(polled_at, now))

  defp relink_checked_label(_flow, _now), do: nil

  @doc """
  Credential card: the account rendered as a badge — avatar with a lifecycle
  presence dot, name and status lockup, plan chip, onboarding meta line, and
  a fingerprint band (account hash / subject ref / workspace).
  """
  attr :cockpit, :map, required: true

  @spec credential_card(map()) :: Phoenix.LiveView.Rendered.t()
  def credential_card(assigns) do
    ~H"""
    <section
      id="upstream-cockpit-header"
      data-deletion-state={Map.get(@cockpit, :deletion_state, :none)}
      aria-label={gettext("Account identity")}
      class="relative min-w-0 overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <.icon
        name="hero-key"
        class="pointer-events-none absolute -right-3 bottom-9 size-28 text-base-content/5"
      />
      <div class="relative grid gap-3 px-4 pb-3.5 pt-4">
        <div class="flex items-center gap-3">
          <.cockpit_avatar identity={@cockpit.identity} status={@cockpit.header.status} />
          <div class="min-w-0 flex-1">
            <h2
              id="upstream-cockpit-title"
              data-role="upstream-cockpit-title"
              class="min-w-0 break-words text-xl font-bold leading-tight text-base-content"
            >
              {@cockpit.header.title}
            </h2>
            <p
              id="upstream-cockpit-status"
              class={["mt-0.5 text-xs font-semibold", status_text_class(@cockpit.header.status)]}
            >
              {@cockpit.header.status_label}
            </p>
          </div>
          <AdminBadges.plan_badge
            :if={@cockpit.header.plan_reported?}
            id="upstream-cockpit-plan-badge"
            label={@cockpit.header.plan_label}
            class="self-start"
          />
        </div>
        <p class="text-xs text-base-content/55">{onboarding_meta(@cockpit.identity)}</p>
      </div>
      <dl class="relative border-t border-base-300/70 bg-base-200/45">
        <.fingerprint_row
          id="upstream-cockpit-safe-account-id"
          icon="hero-finger-print"
          label={gettext("account")}
          value={@cockpit.header.safe_account_id_value}
          title={@cockpit.header.safe_account_id_label}
        />
        <.fingerprint_row
          id="upstream-cockpit-safe-subject-ref"
          data-role="upstream-subject-ref"
          icon="hero-user"
          label={gettext("user")}
          value={@cockpit.header.subject_ref}
          title={gettext("Sanitized reference to the ChatGPT user behind this credential; it separates credentials that share the same account")}
        />
        <.fingerprint_row
          id="upstream-cockpit-workspace"
          icon="hero-briefcase"
          label={gettext("workspace")}
          value={workspace_value(@cockpit.identity)}
          title={workspace_title(@cockpit.identity)}
        />
      </dl>
      <div :if={Map.get(@cockpit, :deletion_state) == :in_progress} class="border-t border-base-300 p-4">
        <DeletionNotice.deletion_notice
          id="upstream-cockpit-deletion-notice"
          label={@cockpit.header.title}
          paused={Map.get(@cockpit, :deletion_updates_paused?, false)}
          surface={:cockpit}
        />
      </div>
    </section>
    """
  end

  attr :identity, :map, required: true
  attr :status, :string, required: true

  defp cockpit_avatar(assigns) do
    ~H"""
    <span class="relative inline-block size-11 shrink-0" aria-hidden="true">
      <img
        :if={@identity.account_email}
        id="upstream-cockpit-avatar"
        src={AvatarComponents.gravatar_url(@identity.account_email, size: 88)}
        alt=""
        loading="lazy"
        referrerpolicy="no-referrer"
        class="size-11 rounded-full bg-base-200 ring-1 ring-base-300"
      />
      <span
        :if={!@identity.account_email}
        id="upstream-cockpit-avatar"
        class="grid size-11 place-items-center rounded-full border border-primary/25 bg-primary/10 text-sm font-extrabold text-primary"
      >
        {monogram(@identity.label)}
      </span>
      <span
        id="upstream-cockpit-presence"
        data-status={@status}
        class={[
          "absolute -bottom-px -right-px size-3 rounded-full border-2 border-base-100",
          presence_class(@status)
        ]}
      ></span>
    </span>
    """
  end

  attr :id, :string, required: true
  attr :icon, :string, required: true
  attr :label, :string, required: true
  attr :value, :string, default: nil
  attr :title, :string, default: nil
  attr :rest, :global

  defp fingerprint_row(assigns) do
    ~H"""
    <div
      id={@id}
      title={@title}
      class="flex items-center gap-2.5 border-t border-base-300/45 px-3.5 py-2 first:border-t-0"
      {@rest}
    >
      <.icon name={@icon} class="size-3.5 shrink-0 text-base-content/40" />
      <dt class="w-[4.2rem] shrink-0 text-[10px] font-semibold uppercase tracking-[0.07em] text-base-content/40">
        {@label}
      </dt>
      <dd class={[
        "min-w-0 truncate font-mono text-[11.5px] tracking-wide",
        (@value && "text-base-content/75") || "text-base-content/40"
      ]}>
        {@value || "–"}
      </dd>
    </div>
    """
  end

  @doc """
  Vitals: credential and evidence freshness — the facts an operator checks
  before deciding whether recovery is needed.
  """
  attr :cockpit, :map, required: true

  @spec vitals_card(map()) :: Phoenix.LiveView.Rendered.t()
  def vitals_card(assigns) do
    assigns = assign(assigns, :rows, vitals_rows(assigns.cockpit))

    ~H"""
    <section
      id="upstream-status-summary"
      aria-label={gettext("Credential and evidence vitals")}
      class="min-w-0 overflow-hidden rounded-box border border-base-300 bg-base-100"
    >
      <header class="border-b border-base-300 bg-base-200/35 px-4 py-3">
        <h2 class="text-base font-semibold leading-5 text-base-content">{gettext("Vitals")}</h2>
        <p class="text-xs leading-5 text-base-content/60">{gettext("Credential & evidence freshness")}</p>
      </header>
      <dl>
        <div
          :for={row <- @rows}
          id={row.id}
          class="flex items-baseline justify-between gap-3 border-t border-base-300/50 px-4 py-2 text-xs first:border-t-0"
        >
          <dt class="shrink-0 text-base-content/55">{row.label}</dt>
          <dd
            title={row.value}
            class={["min-w-0 truncate text-right font-semibold tabular-nums", row.class]}
          >
            {row.value}
          </dd>
        </div>
      </dl>
    </section>
    """
  end

  defp vitals_rows(cockpit) do
    header = cockpit.header
    observability = header.identity_observability

    [
      %{
        id: "upstream-vitals-access-token",
        label: gettext("Access token"),
        value: credential_expiry_label(header.credential_expiry),
        class: credential_expiry_class(header.credential_expiry)
      },
      %{
        id: "upstream-vitals-token-refresh",
        label: gettext("Token refresh"),
        value: header.token_refresh_value_label,
        class: refresh_status_class(header.refresh_status)
      },
      %{
        id: "upstream-vitals-auth-verified",
        label: gettext("Auth verified"),
        value: header.auth_verified_value_label,
        class: "text-base-content/80"
      },
      %{
        id: "upstream-vitals-quota-refresh",
        label: gettext("Quota refresh"),
        value: Formatting.status_text(header.quota_refresh_status),
        class: refresh_status_class(header.quota_refresh_status)
      },
      quota_evidence_row(observability),
      reconciliation_row(observability)
    ]
    |> Enum.reject(&is_nil/1)
  end

  defp quota_evidence_row(%{quota_evidence_age: age}) when is_binary(age) and age != "" do
    %{
      id: "upstream-vitals-quota-evidence",
      label: gettext("Quota evidence"),
      value: age,
      class: "text-base-content/80"
    }
  end

  defp quota_evidence_row(_observability) do
    %{
      id: "upstream-vitals-quota-evidence",
      label: gettext("Quota evidence"),
      value: gettext("not reported"),
      class: "text-base-content/45"
    }
  end

  defp reconciliation_row(%{reconciliation: %{status: status, message: message} = reconciliation})
       when is_binary(status) do
    value =
      [message || Formatting.status_text(status), reconciliation_age(reconciliation)]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.join(" · ")

    %{
      id: "upstream-vitals-reconciliation",
      label: gettext("Reconciliation"),
      value: value,
      class: reconciliation_class(status)
    }
  end

  defp reconciliation_row(_observability), do: nil

  defp reconciliation_age(%{attempt_age: age}) when is_binary(age) and age != "", do: age
  defp reconciliation_age(_reconciliation), do: nil

  defp reconciliation_class("succeeded"), do: "text-success"
  defp reconciliation_class("failed"), do: "text-error"
  defp reconciliation_class(_status), do: "text-warning"

  defp credential_expiry_label(%{state: "known_future", age: age}) when is_binary(age),
    do: gettext("expires %{age}", age: age)

  defp credential_expiry_label(%{state: "known_past", age: age}) when is_binary(age),
    do: gettext("expired %{age}", age: age)

  defp credential_expiry_label(_expiry), do: gettext("expiry unavailable")

  defp credential_expiry_class(%{state: "known_past"}), do: "text-error"

  defp credential_expiry_class(_expiry), do: "text-base-content/80"

  defp refresh_status_class(status) when status in ["succeeded", "imported"], do: "text-success"
  defp refresh_status_class("refreshing"), do: "text-info"
  defp refresh_status_class(status) when status in ["failed", "errored"], do: "text-error"
  defp refresh_status_class(_status), do: "text-base-content/80"

  defp status_text_class("active"), do: "text-success"

  defp status_text_class(status) when status in ["refresh_failed", "reauth_required", "errored"],
    do: "text-error"

  defp status_text_class(_status), do: "text-warning"

  defp presence_class("active"), do: "bg-success"

  defp presence_class(status) when status in ["refresh_failed", "reauth_required", "errored"],
    do: "bg-error"

  defp presence_class(_status), do: "bg-warning"

  defp monogram(label) when is_binary(label) and label != "" do
    label
    |> String.trim()
    |> String.slice(0, 2)
    |> String.upcase()
  end

  defp monogram(_label), do: "?"

  defp onboarding_meta(identity) do
    gettext("linked via %{method}", method: onboarding_method_label(identity.onboarding_method))
  end

  defp onboarding_method_label("browser"), do: gettext("OAuth (browser)")
  defp onboarding_method_label("device"), do: gettext("OAuth (device code)")
  defp onboarding_method_label("import"), do: gettext("auth.json import")
  defp onboarding_method_label("invite"), do: gettext("invite")
  defp onboarding_method_label(_method), do: gettext("unreported onboarding")

  defp workspace_value(%{workspace_label: label}) when is_binary(label) and label != "", do: label

  defp workspace_value(%{workspace_ref: ref}) when is_binary(ref) and ref not in ["", "legacy"],
    do: ref

  defp workspace_value(_identity), do: nil

  defp workspace_title(%{workspace_ref: ref}) when is_binary(ref) and ref not in ["", "legacy"],
    do: gettext("Workspace reference %{ref}", ref: ref)

  defp workspace_title(_identity), do: gettext("Workspace reference, when the account reports one")
end
