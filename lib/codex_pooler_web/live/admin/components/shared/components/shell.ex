defmodule CodexPoolerWeb.Admin.Components.Shell do
  @moduledoc false

  use CodexPoolerWeb, :html

  import CodexPoolerWeb.Components.LanguageSwitcher, only: [language_switcher: 1]

  alias CodexPooler.Pools
  alias CodexPooler.Status.Freshness
  alias CodexPoolerWeb.Admin.OperatorComponents.Identity
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.Formatting, as: RelativeTime
  alias CodexPoolerWeb.DateTimeDisplay
  alias CodexPoolerWeb.UpstreamRelinkLink

  defp navigation_items do
    [
      %{
        key: :pools,
        id: "admin-nav-pools",
        label: gettext("Pools"),
        path: "/admin/pools",
        icon: "hero-server-stack"
      },
      %{
        key: :upstreams,
        id: "admin-nav-upstreams",
        label: gettext("Upstreams"),
        path: "/admin/upstreams",
        icon: "hero-cloud-arrow-up"
      },
      %{
        key: :api_keys,
        id: "admin-nav-api-keys",
        label: gettext("API keys"),
        path: "/admin/api-keys",
        icon: "hero-key"
      },
      %{
        key: :stats,
        id: "admin-nav-stats",
        label: gettext("Stats"),
        path: "/admin/stats",
        icon: "hero-chart-pie"
      },
      %{
        key: :operators,
        id: "admin-nav-operators",
        label: gettext("Operators"),
        path: "/admin/operators",
        icon: "hero-users"
      },
      %{
        key: :invites,
        id: "admin-nav-invites",
        label: gettext("Invites"),
        path: "/admin/invites",
        icon: "hero-envelope"
      },
      %{
        key: :request_logs,
        id: "admin-nav-request-logs",
        label: gettext("Request logs"),
        path: "/admin/request-logs",
        icon: "hero-chat-bubble-bottom-center-text"
      },
      %{
        key: :audit_logs,
        id: "admin-nav-audit-logs",
        label: gettext("Audit logs"),
        path: "/admin/audit-logs",
        icon: "hero-finger-print"
      },
      %{
        key: :lens,
        id: "admin-nav-lens",
        label: gettext("Lens"),
        path: "/admin/lens",
        icon: "hero-magnifying-glass"
      },
      %{
        key: :jobs,
        id: "admin-nav-jobs",
        label: gettext("System Jobs"),
        path: "/admin/jobs",
        icon: "hero-clock"
      },
      %{
        key: :system,
        id: "admin-nav-system",
        label: gettext("System Settings"),
        path: "/admin/system",
        icon: "hero-adjustments-horizontal"
      }
    ]
  end

  defp footer_navigation_items do
    [
      %{
        key: :incidents,
        id: "admin-nav-incidents",
        label: gettext("OpenAI incidents"),
        path: "/admin/incidents",
        icon: "hero-exclamation-triangle"
      },
      %{
        key: :alerts,
        id: "admin-nav-alerts",
        label: gettext("Alerts"),
        path: "/admin/alerts",
        icon: "hero-bell-alert"
      },
      %{
        key: :settings,
        id: "admin-nav-settings",
        label: gettext("Settings"),
        path: "/admin/settings",
        icon: "hero-cog-6-tooth"
      }
    ]
  end

  attr :flash, :map, required: true
  attr :current_scope, :any, required: true
  attr :active_nav, :atom, required: true
  attr :alert_notification_center, :map, required: true
  attr :locale, :map, default: nil
  attr :locale_preference, :string, default: nil

  attr :openai_status_aggregate, :map, default: %{incidents: [], last_success_at: nil, stale?: false}

  slot :inner_block, required: true

  @spec admin_shell(map()) :: Phoenix.LiveView.Rendered.t()
  def admin_shell(assigns) do
    assigns =
      assigns
      |> assign(:admin_nav_items, admin_nav_items(assigns.current_scope))
      |> assign(:admin_footer_nav_items, footer_navigation_items())
      |> assign(:admin_identity, admin_identity(assigns.current_scope))
      |> assign(:app_version, app_version())
      |> assign(:release_notes_url, release_notes_url(app_version()))
      |> assign(:repository_url, repository_url())
      |> assign(:docs_url, docs_url())
      |> assign(:x_profile_url, x_profile_url())

    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} auth_surface chrome={:admin} locale={@locale} locale_preference={@locale_preference}>
      <div id="admin-shell-root" class="h-svh overflow-hidden bg-base-200 text-base-content">
        <header class="fixed inset-x-0 top-0 z-50 border-b border-base-300/70 bg-base-100">
          <div class="flex h-12 items-center justify-between gap-4 px-4">
            <.link
              navigate={~p"/admin/pools"}
              class="flex h-12 shrink-0 items-center font-mono text-lg font-black uppercase leading-none tracking-[-0.04em] text-primary transition-colors hover:text-primary/80"
            >
              CODEX POOLER
            </.link>

            <div class="flex min-w-0 items-center gap-3">
              <.github_resources_dropdown
                app_version={@app_version}
                release_notes_url={@release_notes_url}
                repository_url={@repository_url}
                docs_url={@docs_url}
                x_profile_url={@x_profile_url}
              />
              <.alert_notification_dropdown center={@alert_notification_center} datetime_preferences={DateTimeDisplay.preferences_for_user(@current_scope.user)} />
              <.live_updates_toggle />
              <.language_switcher id="admin-language-switcher" locale={@locale} preference={@locale_preference} />
              <details
                id="topbar-connection-indicator"
                class="dropdown dropdown-end"
                data-state="connecting"
                data-transport="pending"
                data-ws-labels={Jason.encode!(connection_labels())}
                data-preserve-open
                phx-click-away={JS.remove_attribute("open", to: "#topbar-connection-indicator")}
              >
                <summary
                  id="admin-websocket-state-button"
                  class="btn btn-ghost btn-sm btn-square relative list-none text-base-content/60 [&::-webkit-details-marker]:hidden"
                  role="button"
                  aria-label={gettext("Live updates: syncing")}
                  data-ws-button
                  phx-update="ignore"
                >
                  <span data-ws-icon>
                    <.icon name="hero-wifi" class="size-5 text-base-content/45" />
                  </span>
                  <span class="sr-only" data-ws-label>{gettext("Live updates: syncing")}</span>
                </summary>
                <section
                  id="admin-websocket-state-popover"
                  class="dropdown-content z-50 mt-3 w-72 overflow-hidden rounded-box border border-base-300 bg-base-100 text-left shadow-2xl"
                  data-state="connecting"
                  data-transport="pending"
                  phx-update="ignore"
                  aria-label={gettext("Live updates connection")}
                >
                  <div class="grid gap-2 px-4 pb-3 pt-3.5">
                    <p class="font-mono text-[0.62rem] font-semibold uppercase tracking-[0.18em] text-primary">
                      {gettext("Live Updates")}
                    </p>
                    <ol data-ws-timeline role="list" class="grid list-none">
                      <li class="ws-step" data-tone="pending">
                        <span class="ws-step-dot" aria-hidden="true"></span>
                        <span class="ws-step-text">{gettext("Connecting to live updates")}</span>
                        <span class="ws-step-time">{gettext("now")}</span>
                      </li>
                    </ol>
                    <p data-ws-hint class="text-xs leading-5 text-base-content/60" hidden></p>
                  </div>
                  <footer class="flex min-h-9 items-center justify-between gap-3 border-t border-base-300 bg-base-200/60 py-1.5 pl-4 pr-2 text-[11px] text-base-content/55">
                    <span data-ws-meta>{gettext("connecting…")}</span>
                    <span class="flex shrink-0 items-center">
                      <span data-ws-detail class="pr-2" hidden></span>
                      <button
                        type="button"
                        data-ws-action
                        class="btn btn-ghost btn-xs text-base-content/55 hover:text-primary"
                        hidden
                      ></button>
                    </span>
                  </footer>
                </section>
              </details>
            </div>
          </div>
        </header>

        <aside
          class="admin-rail fixed left-0 top-12 z-40 flex h-[calc(100svh-3rem)] w-16 flex-col border-r border-base-300/70 bg-base-100 py-4 xl:w-64"
          aria-label={gettext("Admin navigation")}
        >
          <div class="mb-6 flex min-w-0 shrink-0 justify-center px-3 text-center rail-open:flex-col rail-open:items-start rail-open:gap-1 rail-open:px-4 rail-open:text-left">
            <Identity.operator_avatar
              id="admin-sidebar-operator-avatar"
              operator={@current_scope.user}
              status={@current_scope.user.status}
              class="rail-open:hidden"
            />
            <div id="admin-sidebar-operator-label" class="hidden w-full min-w-0 rail-open:block">
              <p class="text-sm font-semibold uppercase tracking-wide text-primary">
                {gettext("operator")}
              </p>
              <p
                class="mt-1 block w-full min-w-0 truncate text-xs font-medium uppercase tracking-wide text-base-content/50"
                title={@admin_identity}
              >
                {@admin_identity}
              </p>
            </div>
          </div>

          <nav
            id="admin-nav"
            aria-label={gettext("Admin workflow navigation")}
            class="scrollbar-none flex min-h-0 flex-1 flex-col gap-1 overflow-x-hidden overflow-y-auto overscroll-contain"
          >
            <.link
              :for={item <- @admin_nav_items}
              id={item.id}
              navigate={item.path}
              aria-current={item.key == @active_nav && "page"}
              aria-label={item.label}
              class={admin_nav_item_class(item.key == @active_nav)}
              title={item.label}
            >
              <.icon
                name={item.icon}
                class={[
                  "size-5 shrink-0 transition-colors group-hover:text-primary",
                  item.key == @active_nav && "text-primary"
                ]}
              />
              <span class="hidden rail-open:block">{item.label}</span>
            </.link>

            <.link
              id="admin-nav-observatory"
              href={~p"/observatory/login"}
              target="_blank"
              rel="noopener noreferrer"
              aria-label={gettext("Observatory — hold to open in a new tab")}
              class={[admin_nav_item_class(false), "admin-nav-hold select-none touch-none"]}
              title={gettext("Observatory — hold to open in a new tab")}
              phx-hook="HoldToLaunch"
            >
              <span data-role="admin-nav-hold-ring" class="relative size-5 shrink-0">
                <svg
                  class="pointer-events-none absolute -inset-1 size-7 -rotate-90"
                  viewBox="0 0 28 28"
                  aria-hidden="true"
                >
                  <circle class="admin-nav-hold-track" cx="14" cy="14" r="12" />
                  <circle
                    class="admin-nav-hold-fill"
                    data-role="admin-nav-hold-ring-fill"
                    cx="14"
                    cy="14"
                    r="12"
                  />
                </svg>
                <.icon
                  name="hero-sparkles"
                  class="size-5 shrink-0 transition-colors group-hover:text-primary"
                />
              </span>
              <span class="hidden rail-open:block">{gettext("Observatory")}</span>
            </.link>
          </nav>

          <div id="admin-sidebar-footer" class="mt-auto grid shrink-0 gap-1">
            <.link
              :for={item <- @admin_footer_nav_items}
              id={item.id}
              navigate={item.path}
              aria-current={item.key == @active_nav && "page"}
              aria-label={item.label}
              class={admin_nav_item_class(item.key == @active_nav)}
              title={item.label}
            >
              <.icon
                name={item.icon}
                class={[
                  "size-5 shrink-0 transition-colors group-hover:text-primary",
                  item.key == @active_nav && "text-primary"
                ]}
              />
              <span class="hidden rail-open:block">{item.label}</span>
            </.link>

            <.link
              id="admin-sidebar-logout"
              href={~p"/logout"}
              method="delete"
              aria-label={gettext("Log out")}
              class={admin_nav_item_class(false)}
              title={gettext("Log out")}
            >
              <.icon
                name="hero-arrow-left-on-rectangle"
                class="size-5 shrink-0 transition-colors group-hover:text-primary"
              />
              <span class="hidden rail-open:block">{gettext("Log out")}</span>
            </.link>
          </div>
        </aside>

        <main
          id="admin-shell-scroll-region"
          class="relative ml-16 h-full min-h-0 overflow-x-hidden overflow-y-auto bg-base-200 pt-12 xl:ml-64"
        >
          <div class="flex min-w-0 flex-col gap-6 p-4 sm:p-6 xl:p-8">
            <.openai_status_banner
              :if={@active_nav != :incidents and openai_status_banner_visible?(@openai_status_aggregate)}
              aggregate={@openai_status_aggregate}
            />
            {render_slot(@inner_block)}
          </div>
        </main>
      </div>
    </Layouts.app>
    """
  end

  attr :aggregate, :map, required: true

  defp openai_status_banner(assigns) do
    incidents = Map.get(assigns.aggregate, :incidents, [])
    titles = incidents |> Enum.take(3) |> Enum.map(& &1.title)
    total = length(incidents)
    # A single hidden incident is never worth a "+1 more": show three or fewer in full.
    shown = if total <= 3, do: total, else: 2

    assigns = assign(assigns, shown: Enum.take(titles, shown), titles: titles, total: total, more: total - shown)

    ~H"""
    <section
      id="admin-openai-status-banner"
      role="status"
      aria-live="polite"
      class="rounded-box bg-warning/5 px-4 py-3 text-base-content"
    >
      <div class="flex items-center gap-3">
        <span aria-hidden="true" class="grid size-8 shrink-0 place-items-center rounded-lg bg-warning/15 text-warning">
          <.icon name="hero-exclamation-triangle" class="size-4.5" />
        </span>
        <div class="grid min-w-0 flex-1 gap-0.5" title={Enum.join(@titles, " · ")}>
          <p class="truncate text-sm font-semibold leading-5">
            {ngettext("OpenAI is reporting an incident", "OpenAI is reporting %{count} incidents", @total)}
          </p>
          <p class="flex min-w-0 gap-1 text-xs leading-5 text-base-content/60">
            <span class="truncate">{Enum.join(@shown, " · ")}</span>
            <span :if={@more > 0} class="shrink-0 text-base-content/45">{ngettext("+%{count} more", "+%{count} more", @more)}</span>
          </p>
          <p
            :if={@aggregate.stale? || !Map.get(@aggregate, :polling_enabled?, true)}
            id="admin-openai-status-stale"
            class="text-xs leading-5 text-base-content/45"
          >
            {if Map.get(@aggregate, :polling_enabled?, true),
              do: gettext("The feed may be out of date. Automatic refresh continues every five minutes."),
              else: gettext("Status polling is disabled in System settings. Showing the last known incidents.")}
          </p>
        </div>
        <span class="hidden shrink-0 items-center gap-1.5 text-xs text-base-content/50 md:inline-flex" title={gettext("Reported on the OpenAI status page, not detected by Codex Pooler")}>
          <span aria-hidden="true" class="size-3.5 bg-current" style={openai_mark_style()}></span>status.openai.com
        </span>
        <.link
          id="admin-openai-status-link"
          navigate={~p"/admin/incidents"}
          aria-label={gettext("View OpenAI incidents")}
          class="inline-flex shrink-0 items-center gap-1 rounded-full border border-warning/30 bg-warning/10 px-3 py-1 text-xs font-semibold text-base-content transition-colors hover:bg-warning/20 focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-warning"
        >
          {gettext("View")} <.icon name="hero-arrow-right" class="size-3.5" />
        </.link>
        <button
          id="admin-openai-status-dismiss"
          type="button"
          phx-click="dismiss_openai_status"
          class="btn btn-ghost btn-xs btn-square shrink-0 text-base-content/60 hover:text-base-content"
          aria-label={gettext("Dismiss current status incidents")}
        >
          <.icon name="hero-x-mark" class="size-4" />
        </button>
      </div>
    </section>
    """
  end

  defp openai_mark_style do
    url = ~p"/images/client-logos/openai.svg"
    "mask: url(#{url}) center / contain no-repeat; -webkit-mask: url(#{url}) center / contain no-repeat"
  end

  defp openai_status_banner_visible?(%{
         incidents: incidents,
         last_success_at: %DateTime{} = timestamp
       })
       when is_list(incidents) do
    Freshness.banner_fresh?(timestamp) and incidents != []
  end

  defp openai_status_banner_visible?(_), do: false

  defp admin_nav_item_class(active?) do
    [
      "group flex w-full items-center justify-center gap-3 border-l-[3px] border-transparent px-3 py-2.5 font-mono text-[0.58rem] font-semibold uppercase tracking-[0.12em] text-base-content/55 opacity-75 outline-none transition-all duration-200 xl:transition-[background-color,border-color,color,opacity] hover:bg-base-300/70 hover:text-base-content hover:opacity-100 focus-visible:border-primary focus-visible:text-base-content rail-open:justify-start rail-open:px-4 rail-open:text-xs",
      active? && "!border-l-primary bg-base-300 text-base-content opacity-100"
    ]
  end

  # Whether the self-refreshing surfaces keep rebuilding is the operator's call:
  # those pages are right to move while you watch and wrong to move while you
  # read, and only the operator knows which they are doing. The state lives in
  # the browser session (see live_updates_toggle.mjs), so the server renders the
  # resting shape and the hook corrects it on mount and on rejoin.
  #
  # No phx-update="ignore": it would not protect data-paused anyway — LiveView
  # merges data-* onto ignored elements — and the hook reasserts state on update.
  # The name stays "Pause live updates" in both states, because with aria-pressed
  # a name that flips announces a contradiction.
  defp live_updates_toggle(assigns) do
    ~H"""
    <button
      id="admin-live-updates-toggle"
      type="button"
      phx-hook="LiveUpdatesToggle"
      data-paused="false"
      class="btn btn-ghost btn-sm btn-square text-base-content/60 hover:text-base-content"
      aria-pressed="false"
      aria-label={gettext("Pause live updates")}
      title={gettext("Pause live updates")}
    >
      <span data-role="live-updates-live">
        <.icon name="hero-pause" class="size-5" />
      </span>
      <span data-role="live-updates-paused" class="text-warning">
        <.icon name="hero-play" class="size-5" />
      </span>
    </button>
    """
  end

  attr :app_version, :string, required: true
  attr :release_notes_url, :string, required: true
  attr :repository_url, :string, required: true
  attr :docs_url, :string, required: true
  attr :x_profile_url, :string, required: true

  defp github_resources_dropdown(assigns) do
    ~H"""
    <details
      id="admin-github-dropdown"
      class="dropdown dropdown-end"
      data-preserve-open
      phx-click-away={JS.remove_attribute("open", to: "#admin-github-dropdown")}
    >
      <summary
        id="admin-github-button"
        class="btn btn-ghost btn-sm btn-square relative list-none text-base-content/60 [&::-webkit-details-marker]:hidden"
        role="button"
        aria-label={gettext("Codex Pooler project links")}
        data-role="admin-github-trigger"
      >
        <.github_icon class="size-5 fill-current" />
        <span class="sr-only">{gettext("Project links")}</span>
      </summary>

      <section
        id="admin-github-popover"
        class="dropdown-content z-50 mt-3 w-[min(20rem,calc(100vw-2rem))] overflow-hidden rounded-box border border-base-300 bg-base-100 p-4 text-left shadow-2xl"
        aria-label={gettext("Codex Pooler project links")}
      >
        <div class="grid gap-3">
          <p class="font-mono text-[0.62rem] font-semibold uppercase tracking-[0.18em] text-primary">
            Codex Pooler
          </p>

          <nav class="grid" aria-label={gettext("Codex Pooler project resources")}>
            <.github_resource_row
              id="admin-github-release-notes"
              href={@release_notes_url}
              icon="hero-sparkles"
              title={gettext("Release notes")}
              subtitle={"v#{@app_version}"}
            />
            <.github_resource_row
              id="admin-github-repository"
              href={@repository_url}
              github_mark
              title={gettext("Repository")}
              subtitle="icoretech/codex-pooler"
            />
            <.github_resource_row
              id="admin-github-docs"
              href={@docs_url}
              icon="hero-book-open"
              title={gettext("Documentation")}
              subtitle="www.codex-pooler.com/docs"
            />
            <.github_resource_row
              id="admin-github-x-profile"
              href={@x_profile_url}
              icon="hero-at-symbol"
              title={gettext("iCoreTech on X")}
              subtitle="@icoretech_inc"
            />
          </nav>

          <a
            id="admin-github-star-invite"
            href={@repository_url}
            target="_blank"
            rel="noopener noreferrer"
            class="group -mx-4 -mb-4 flex items-center gap-2 border-t border-base-300 bg-base-200/60 px-5 py-2.5 text-xs leading-5 text-base-content/60 transition-colors hover:bg-base-200 hover:text-base-content"
          >
            <.icon name="hero-star" class="size-3.5 shrink-0 text-primary group-hover:hidden" />
            <.icon
              name="hero-star-solid"
              class="hidden size-3.5 shrink-0 text-primary group-hover:inline-block"
            />
            <span>{gettext("Star the repository to follow updates.")}</span>
          </a>
        </div>
      </section>
    </details>
    """
  end

  attr :id, :string, required: true
  attr :href, :string, required: true
  attr :icon, :string, default: nil
  attr :github_mark, :boolean, default: false
  attr :title, :string, required: true
  attr :subtitle, :string, required: true

  defp github_resource_row(assigns) do
    ~H"""
    <a
      id={@id}
      href={@href}
      target="_blank"
      rel="noopener noreferrer"
      class="group flex items-center gap-2.5 border-t border-base-300/55 px-1 py-2 text-base-content/55 transition-colors first:border-t-0 hover:text-base-content"
    >
      <.github_icon :if={@github_mark} class="size-4 shrink-0 fill-current" />
      <.icon :if={!@github_mark} name={@icon} class="size-4 shrink-0" />
      <span class="min-w-0 truncate text-xs font-semibold text-base-content">
        {@title}
      </span>
      <span class="ml-auto shrink-0 text-[11px] text-base-content/45">
        {@subtitle}
      </span>
      <.icon
        name="hero-arrow-top-right-on-square"
        class="size-3 shrink-0 translate-y-px opacity-0 transition-opacity group-hover:opacity-60"
      />
    </a>
    """
  end

  attr :center, :map, required: true
  attr :datetime_preferences, :map, required: true

  defp alert_notification_dropdown(assigns) do
    ~H"""
    <details
      id="admin-notifications-dropdown"
      class="dropdown dropdown-end max-sm:static"
      data-preserve-open
      phx-click-away={JS.remove_attribute("open", to: "#admin-notifications-dropdown")}
    >
      <summary
        id="admin-notifications-button"
        class="btn btn-ghost btn-sm btn-square relative list-none text-base-content/60 [&::-webkit-details-marker]:hidden"
        role="button"
        aria-label={notification_button_label(@center)}
        data-role="admin-notifications-trigger"
      >
        <.icon name="hero-bell" class="size-5" />
        <span class="sr-only">{gettext("Notifications")}</span>
        <span
          :if={notification_badge_visible?(@center)}
          id="admin-notifications-badge"
          class="badge badge-error badge-xs absolute -right-1 -top-1 h-5 min-w-5 border-base-100 px-1 text-[0.62rem] font-semibold tabular-nums"
          aria-label={ngettext("%{unread} unread notification", "%{unread} unread notifications", notification_badge_count(@center), unread: notification_badge_label(@center))}
        >
          {notification_badge_label(@center)}
        </span>
      </summary>

      <section
        id="admin-notifications-popover"
        class="dropdown-content z-50 mt-3 w-[min(24rem,calc(100vw-2rem))] overflow-hidden rounded-box border border-base-300 bg-base-100 text-left shadow-2xl max-sm:end-4 max-sm:top-full max-sm:mt-1"
        aria-label={gettext("Admin notifications")}
      >
        <div class="grid gap-2 px-4 pb-2 pt-3.5">
          <p class="font-mono text-[0.62rem] font-semibold uppercase tracking-[0.18em] text-primary">
            {gettext("Alert Notifications")}
          </p>

          <ul
            id="admin-notifications-list"
            class="-mx-2 max-h-96 overflow-y-auto overscroll-contain"
            data-role="admin-notifications-list"
          >
            <li
              :if={!notification_has_rows?(@center)}
              class="grid place-items-center gap-2 rounded-box border border-dashed border-base-300 px-4 py-8 text-center text-sm font-medium text-base-content/55"
            >
              <span data-role="admin-notifications-empty-icon">
                <.icon name="hero-check-circle" class="size-8 text-base-content/35" />
              </span>
              {gettext("No active notifications")}
            </li>
            <li :for={row <- notification_rows(@center)}>
              <article
                id={notification_row_id(row)}
                class="group relative grid gap-0.5 border-t border-base-300/50 py-2 pl-5 pr-2 transition-colors first:border-t-0 hover:bg-base-200/60"
                data-role="admin-notification-row"
                data-severity={notification_severity(row)}
                data-alert-anchor-id={notification_anchor_id(row)}
                aria-label={gettext("%{severity} alert: %{title}", severity: notification_severity_label(row), title: notification_title(row))}
              >
                <span
                  class={[
                    "absolute bottom-2 left-1 top-2 w-[3px] rounded-full",
                    notification_stripe_class(row)
                  ]}
                  data-role="admin-notification-stripe"
                  aria-hidden="true"
                ></span>
                <div class="flex items-center gap-2">
                  <span
                    :if={notification_row_unread?(row)}
                    data-role="admin-notification-unread-indicator"
                    class="size-1.5 shrink-0 rounded-full bg-primary"
                    aria-label={gettext("Unread")}
                  ></span>
                  <h2 class={[
                    "min-w-0 truncate text-[13px] leading-5 text-base-content",
                    (notification_row_unread?(row) && "font-semibold") || "font-medium"
                  ]}>
                    {notification_title(row)}
                  </h2>
                  <p
                    class="ml-auto shrink-0 text-[11px] leading-5 text-base-content/45"
                    title={notification_timestamp(row, @datetime_preferences)}
                  >
                    {notification_relative_time(row)}
                  </p>
                </div>
                <div class="flex min-h-6 items-center gap-2">
                  <p
                    class="min-w-0 truncate text-xs leading-5 text-base-content/55"
                    data-role="admin-notification-meta"
                  >
                    {notification_meta_line(row)}
                  </p>
                  <span
                    class="ml-auto flex shrink-0 items-center gap-0.5 opacity-0 transition-opacity group-focus-within:opacity-100 group-hover:opacity-100"
                    data-role="admin-notification-actions"
                  >
                    <button
                      id={"admin-notification-open-#{notification_row_value(row, :id)}"}
                      type="button"
                      class="btn btn-ghost btn-xs btn-square text-base-content/50 hover:text-primary"
                      data-role="admin-notification-primary-action"
                      title={gettext("View incident")}
                      aria-label={gettext("View incident")}
                      phx-click="open_alert_notification_incident"
                      phx-value-id={notification_row_value(row, :id)}
                    >
                      <.icon name="hero-arrow-top-right-on-square" class="size-3.5" />
                    </button>
                    <button
                      :if={notification_row_unread?(row)}
                      id={"admin-notification-mark-read-#{notification_row_value(row, :id)}"}
                      type="button"
                      class="btn btn-ghost btn-xs btn-square text-base-content/50 hover:text-base-content"
                      data-role="admin-notification-mark-read"
                      title={gettext("Mark read")}
                      aria-label={gettext("Mark read")}
                      phx-click="mark_alert_notification_read"
                      phx-value-id={notification_row_value(row, :id)}
                    >
                      <.icon name="hero-envelope-open" class="size-3.5" />
                    </button>
                    <button
                      id={"admin-notification-dismiss-#{notification_row_value(row, :id)}"}
                      type="button"
                      class="btn btn-ghost btn-xs btn-square text-base-content/50 hover:text-error"
                      data-role="admin-notification-dismiss"
                      title={gettext("Dismiss notification")}
                      aria-label={gettext("Dismiss notification")}
                      phx-click="dismiss_alert_notification"
                      phx-value-id={notification_row_value(row, :id)}
                    >
                      <.icon name="hero-x-mark" class="size-3.5" />
                    </button>
                  </span>
                </div>
                <.link
                  :if={account = notification_row_value(row, :relink_account)}
                  id={"admin-notification-relink-#{notification_row_value(row, :id)}"}
                  navigate={UpstreamRelinkLink.path(account.id)}
                  class="link link-primary inline-flex min-h-8 min-w-0 max-w-full items-center justify-self-start text-xs"
                  title={gettext("Relink %{label}", label: account.label)}
                >
                  <span class="truncate">{gettext("Relink %{label}", label: account.label)}</span>
                </.link>
              </article>
            </li>
          </ul>
        </div>

        <footer class="flex items-center justify-between gap-3 border-t border-base-300 bg-base-200/60 py-1.5 pl-4 pr-2 text-xs text-base-content/60">
          <span id="admin-notifications-summary">{notification_header_summary(@center)}</span>
          <button
            :if={notification_has_rows?(@center)}
            id="admin-notifications-dismiss-all"
            type="button"
            class="btn btn-ghost btn-xs text-base-content/55 hover:text-error"
            data-role="admin-notifications-dismiss-all"
            aria-label={gettext("Dismiss all notifications")}
            phx-click="dismiss_all_alert_notifications"
          >
            {gettext("Dismiss all")}
          </button>
        </footer>
      </section>
    </details>
    """
  end

  defp notification_button_label(center) do
    case notification_badge_count(center) do
      0 -> gettext("Notifications: no unread notifications")
      count -> ngettext("Notifications: %{unread} unread", "Notifications: %{unread} unread", count, unread: notification_badge_label(center))
    end
  end

  defp notification_badge_visible?(center), do: notification_badge_count(center) > 0

  defp notification_badge_count(%{badge_count: count}) when is_integer(count) and count >= 0,
    do: count

  defp notification_badge_count(_center), do: 0

  defp notification_badge_label(%{badge_label: label}) when is_binary(label), do: label

  defp notification_badge_label(center),
    do: center |> notification_badge_count() |> Integer.to_string()

  defp notification_has_rows?(%{has_rows?: has_rows?}) when is_boolean(has_rows?), do: has_rows?
  defp notification_has_rows?(%{rows: rows}) when is_list(rows), do: rows != []
  defp notification_has_rows?(_center), do: false

  defp notification_rows(%{rows: rows}) when is_list(rows), do: rows
  defp notification_rows(_center), do: []

  defp notification_row_id(%{id: id}), do: "admin-notification-row-#{id}"
  defp notification_row_id(_row), do: "admin-notification-row-unknown"

  defp notification_row_value(row, key) when is_map(row), do: Map.get(row, key)
  defp notification_row_value(_row, _key), do: nil

  defp notification_anchor_id(%{anchor_id: anchor_id}) when is_binary(anchor_id), do: anchor_id
  defp notification_anchor_id(_row), do: nil

  defp notification_row_unread?(%{unread?: unread?}) when is_boolean(unread?), do: unread?
  defp notification_row_unread?(_row), do: false

  defp notification_severity(%{severity: severity}) when is_binary(severity), do: severity
  defp notification_severity(_row), do: "unknown"

  # Severity is carried by the stripe (plus the row's aria-label), so the
  # meta line stays free for state and impacted pools.
  defp notification_stripe_class(row) do
    case notification_severity(row) do
      "critical" -> "bg-error/80"
      "warning" -> "bg-warning/80"
      "info" -> "bg-info/75"
      _severity -> "bg-base-300"
    end
  end

  defp notification_meta_line(row) do
    pools =
      row
      |> notification_impacted_pools()
      |> Enum.map(&notification_pool_label/1)
      |> Enum.reject(&is_nil/1)

    [notification_state(row) | pools]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp notification_relative_time(%{last_seen_at: %DateTime{} = datetime}),
    do: RelativeTime.relative_time_label(datetime)

  defp notification_relative_time(_row), do: gettext("not recorded")

  defp notification_header_summary(center) do
    cond do
      notification_badge_count(center) > 0 -> ngettext("%{unread} unread", "%{unread} unread", notification_badge_count(center), unread: notification_badge_label(center))
      notification_has_rows?(center) -> gettext("All visible alerts are read")
      true -> gettext("No unread alerts")
    end
  end

  defp notification_severity_label(%{severity_label: label}) when is_binary(label), do: label
  defp notification_severity_label(_row), do: gettext("Unknown severity")

  defp notification_state(%{state: "open"}), do: pgettext("notification state", "open")
  defp notification_state(%{state: "acknowledged"}), do: pgettext("notification state", "acknowledged")
  defp notification_state(%{state: "resolved"}), do: pgettext("notification state", "resolved")
  defp notification_state(%{state: state}) when is_binary(state), do: state
  defp notification_state(_row), do: nil

  defp notification_title(%{reason_title: title}) when is_binary(title), do: title
  defp notification_title(_row), do: gettext("Alert condition matched")

  defp notification_timestamp(%{last_seen_at: %DateTime{} = datetime}, preferences),
    do: DateTimeDisplay.format_datetime(datetime, preferences)

  defp notification_timestamp(_row, _preferences), do: gettext("not recorded")

  defp notification_impacted_pools(%{impacted_pools: pools}) when is_list(pools), do: pools
  defp notification_impacted_pools(_row), do: []

  defp notification_pool_label(pool) do
    pool
    |> pool_label_value(:name)
    |> blank_to_nil()
    |> case do
      nil -> pool |> pool_label_value(:slug) |> blank_to_nil() || pool_label_value(pool, :id)
      name -> name
    end
  end

  defp pool_label_value(pool, key) when is_map(pool) do
    Map.get(pool, key) || Map.get(pool, Atom.to_string(key))
  end

  defp pool_label_value(_pool, _key), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp blank_to_nil(_value), do: nil

  defp admin_nav_items(current_scope) do
    if Pools.owner?(current_scope) do
      navigation_items()
    else
      Enum.reject(navigation_items(), &(&1.key in [:jobs, :system, :operators]))
    end
  end

  defp admin_identity(%{user: %{display_name: display_name, email: email}}) do
    display_name = display_name && String.trim(display_name)

    cond do
      is_binary(display_name) && display_name != "" -> display_name
      is_binary(email) && email != "" -> email
      true -> gettext("operator")
    end
  end

  defp admin_identity(_current_scope), do: gettext("operator")

  defp app_version do
    :codex_pooler
    |> Application.spec(:vsn)
    |> to_string()
  end

  defp release_notes_url(version) when is_binary(version) do
    "https://github.com/icoretech/codex-pooler/releases/tag/codex-pooler-v#{version}"
  end

  defp connection_labels do
    %{
      connectingLabel: gettext("Live updates: syncing"),
      connectedLabel: gettext("Live updates: live"),
      fallbackLabel: gettext("Live updates: fallback connection"),
      disconnectedLabel: gettext("Live updates: offline"),
      now: gettext("now"),
      ago: gettext("%{duration} ago", duration: "%{duration}"),
      longPollingDropped: gettext("Long polling dropped"),
      websocketClosed: gettext("WebSocket closed"),
      websocketConnected: gettext("WebSocket connected"),
      heartbeatHealthy: gettext("Heartbeat healthy · %{milliseconds}ms", milliseconds: "%{milliseconds}"),
      websocketFailed: gettext("WebSocket failed"),
      longPollingActive: gettext("Long polling active"),
      longPollingActiveRtt: gettext("Long polling active · %{milliseconds}ms", milliseconds: "%{milliseconds}"),
      reconnecting: gettext("Reconnecting · attempt %{attempt}", attempt: "%{attempt}"),
      connecting: gettext("Connecting to live updates"),
      offlineStale: gettext("Offline · data may be stale"),
      fallbackHint: gettext("Updates arrive by polling — slightly slower but complete."),
      connectingHint: gettext("Page data is still shown; refreshes resume once the socket is back."),
      keepalive: gettext("keepalive %{seconds}s", seconds: "%{seconds}"),
      keepaliveDefault: gettext("keepalive default"),
      networkOnline: gettext("network: online"),
      networkOffline: gettext("network: offline"),
      retryWebsocket: gettext("Retry WebSocket"),
      reconnectNow: gettext("Reconnect now"),
      retriesOne: ngettext("%{retries} retry failed", "%{retries} retries failed", 1, retries: "%{retries}"),
      retriesOther: ngettext("%{retries} retry failed", "%{retries} retries failed", 2, retries: "%{retries}")
    }
  end

  defp repository_url, do: "https://github.com/icoretech/codex-pooler"

  defp docs_url, do: "https://www.codex-pooler.com/docs/"

  defp x_profile_url, do: "https://x.com/icoretech_inc"
end
