defmodule CodexPoolerWeb.Admin.UpstreamCockpitReadModel do
  @moduledoc false

  use Gettext, backend: CodexPoolerWeb.Gettext

  alias CodexPooler.Accounting.RequestOutcome
  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Admin.{UpstreamCircuitReadiness, UpstreamCockpitMetrics}
  alias CodexPooler.Audit
  alias CodexPooler.Pools
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Auth.{AccessTokenExpiry, TokenRefreshMetadata}
  alias CodexPooler.Upstreams.SavedResets
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity
  alias CodexPooler.Upstreams.Secrets
  alias CodexPoolerWeb.Admin.AuditLogsComponents.Presentation, as: AuditPresentation
  alias CodexPoolerWeb.Admin.SavedResetCalendar
  alias CodexPoolerWeb.Admin.UpstreamAccountActions
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.Formatting
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.QuotaProjection
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.SavedResetOperationProjection
  alias CodexPoolerWeb.Admin.UpstreamAccountsReadModel.SavedResetProjection
  alias CodexPoolerWeb.DateTimeDisplay

  @reactivatable_statuses ~w(paused refresh_due refresh_failed)
  @recovery_statuses ~w(paused refresh_due refresh_failed reauth_required)
  @usable_refresh_statuses ~w(succeeded imported refreshing)
  @request_failed_statuses ~w(failed rejected)
  @recent_event_limit 8
  @recent_event_prefetch_limit 32
  @oauth_terminal_statuses ~w(failed expired cancelled)
  @oauth_recent_event_window_seconds 24 * 60 * 60

  @type safe_identity :: %{
          required(:id) => Ecto.UUID.t(),
          required(:label) => String.t(),
          required(:status) => String.t(),
          required(:onboarding_method) => String.t() | nil,
          required(:plan_label) => String.t() | nil,
          required(:plan_reported?) => boolean(),
          required(:safe_account_id_label) => String.t(),
          required(:safe_account_id_value) => String.t(),
          required(:subject_ref) => String.t() | nil,
          required(:account_email) => String.t() | nil,
          required(:workspace_ref) => String.t() | nil,
          required(:workspace_label) => String.t() | nil,
          required(:saved_resets) => SavedResets.snapshot_projection(),
          required(:saved_reset_policy) => SavedResets.auto_policy_projection()
        }
  @type header :: %{
          required(:title) => String.t(),
          required(:status) => String.t(),
          required(:status_label) => String.t(),
          required(:plan_label) => String.t() | nil,
          required(:plan_reported?) => boolean(),
          required(:refresh_status) => String.t(),
          required(:quota_refresh_status) => String.t(),
          required(:auth_fresh_label) => String.t(),
          required(:auth_verified_label) => String.t(),
          required(:auth_verified_value_label) => String.t(),
          required(:access_token_label) => String.t(),
          required(:credential_expiry) => UpstreamAccountsReadModel.credential_expiry_projection(),
          required(:secret_status) => :present | :missing | :expired | :refresh_due | :reauth_required,
          required(:token_refresh_label) => String.t(),
          required(:token_refresh_value_label) => String.t(),
          required(:refresh_job_state) => String.t() | nil,
          required(:reauth_required?) => boolean(),
          required(:reauth_reason_code) => String.t() | nil,
          required(:reauth_reason_message) => String.t() | nil,
          required(:disabled?) => boolean(),
          required(:safe_account_id_label) => String.t(),
          required(:safe_account_id_value) => String.t(),
          required(:subject_ref) => String.t() | nil,
          required(:routing_readiness) => map(),
          required(:identity_observability) => UpstreamAccountsReadModel.identity_observability()
        }
  @type assignment :: %{
          required(:id) => Ecto.UUID.t(),
          required(:upstream_identity_id) => Ecto.UUID.t(),
          required(:pool_id) => Ecto.UUID.t(),
          required(:assignment_label) => String.t(),
          required(:status) => String.t(),
          required(:health_status) => String.t(),
          required(:eligibility_status) => String.t(),
          required(:identity_status) => String.t(),
          required(:quota_priming_status) => String.t(),
          required(:quota_priming_label) => String.t(),
          required(:last_successful_refresh_at) => DateTime.t() | nil,
          required(:pool_label) => String.t(),
          required(:circuit_readiness) => UpstreamCircuitReadiness.summary()
        }
  @type assignments :: %{
          required(:items) => [assignment()],
          required(:count) => non_neg_integer(),
          required(:empty?) => boolean(),
          required(:degraded?) => boolean()
        }
  @type quota_health :: UpstreamCockpitMetrics.quota_health()
  @type request_health :: UpstreamCockpitMetrics.request_health()
  @type pool_contribution :: UpstreamCockpitMetrics.pool_contribution()
  @type charts :: %{
          required(:quota_health) => quota_health(),
          required(:request_health) => request_health(),
          required(:pool_contribution) => pool_contribution(),
          required(:empty?) => boolean(),
          required(:degraded?) => boolean()
        }
  @type recent_event_item :: %{
          required(:timestamp) => DateTime.t(),
          required(:source) => String.t(),
          required(:title) => String.t(),
          required(:subtitle) => String.t(),
          required(:link) => String.t() | nil,
          required(:request_id) => Ecto.UUID.t() | nil,
          required(:failure?) => boolean()
        }
  @type recent_events :: %{
          required(:items) => [recent_event_item()],
          required(:count) => non_neg_integer(),
          required(:empty?) => boolean(),
          required(:degraded?) => boolean(),
          required(:missing?) => boolean(),
          required(:searched_attempt_limit) => pos_integer() | nil
        }
  @type action :: %{
          required(:available?) => boolean(),
          required(:reason) => String.t() | nil
        }
  @type actions :: %{
          required(:rename) => action(),
          required(:pause) => action(),
          required(:reactivate) => action(),
          required(:refresh_token) => action(),
          required(:redeem_saved_reset) => action(),
          required(:download_reset_calendar) => action(),
          required(:replace_auth_json) => action(),
          required(:oauth_relink) => action(),
          required(:reinvite) => action(),
          required(:delete) => action(),
          required(:empty?) => boolean(),
          required(:degraded?) => boolean()
        }
  @type section_state :: %{required(:empty?) => boolean(), required(:degraded?) => boolean()}
  @type sections :: %{
          required(:header) => section_state(),
          required(:assignments) => section_state(),
          required(:charts) => section_state(),
          required(:recent_events) => section_state(),
          required(:actions) => section_state()
        }
  @type flags :: %{
          required(:missing_quota?) => boolean(),
          required(:missing_requests?) => boolean(),
          required(:missing_assignments?) => boolean(),
          required(:disabled_identity?) => boolean(),
          required(:reauth_required?) => boolean()
        }
  @type oauth_flow_state :: UpstreamAccountsReadModel.oauth_flow_state()
  @type t :: %{
          required(:identity) => safe_identity(),
          required(:deletion_state) => :in_progress | :failed | nil,
          required(:header) => header(),
          required(:assignments) => assignments(),
          required(:charts) => charts(),
          required(:recent_events) => recent_events(),
          required(:actions) => actions(),
          required(:oauth_flows) => oauth_flow_state(),
          required(:sections) => sections(),
          required(:saved_resets) => SavedResets.snapshot_projection(),
          required(:saved_reset_policy) => SavedResets.auto_policy_projection(),
          required(:saved_reset_confirmation) => QuotaProjection.saved_reset_confirmation() | nil,
          required(:saved_reset_operation) => SavedResetOperationProjection.t() | nil,
          required(:saved_reset_refresh_cursor) => UpstreamAccountsReadModel.saved_reset_refresh_cursor() | nil,
          required(:quota_limits) => [UpstreamAccountsReadModel.quota_limit_row()],
          required(:quota_readiness) => UpstreamAccountsReadModel.quota_readiness(),
          required(:provider_credits_policy) => %{allow_provider_credits: boolean()},
          required(:provider_credits_summary) => QuotaProjection.provider_credits_summary(),
          required(:can_relink?) => boolean(),
          required(:can_manage_provider_credits?) => boolean(),
          required(:usage_cap_percent) => 1..99 | nil,
          required(:usage_cap_unmeasurable?) => boolean(),
          required(:five_hour_usage_cap_percent) => 1..99 | nil,
          required(:five_hour_usage_cap_unmeasurable?) => boolean(),
          required(:usage_poll_pause) => UpstreamAccountsReadModel.usage_poll_pause() | nil,
          required(:flags) => flags()
        }

  @spec load_visible(term(), Ecto.UUID.t()) :: {:ok, t()} | :error
  def load_visible(scope, identity_id) when is_binary(identity_id) do
    load_visible(scope, identity_id, request_metrics?: true)
  end

  def load_visible(_scope, _identity_id), do: :error

  @spec load_visible_without_request_metrics(term(), Ecto.UUID.t()) :: {:ok, t()} | :error
  def load_visible_without_request_metrics(scope, identity_id) when is_binary(identity_id) do
    load_visible(scope, identity_id, request_metrics?: false, request_events?: false)
  end

  @doc "Status refresh for an already visible account, distinguishing removal from lost access."
  @spec refresh_visible_status(Scope.t(), Ecto.UUID.t(), :in_progress | :failed | nil) :: {:ok, t()} | :deleted | :error
  def refresh_visible_status(%Scope{} = scope, identity_id, previous_deletion_state) do
    case load_visible_without_request_metrics(scope, identity_id) do
      :error ->
        if previous_deletion_state in [:in_progress, :failed] and Pools.owner?(scope) and is_nil(Upstreams.get_upstream_identity(identity_id)), do: :deleted, else: :error

      result ->
        result
    end
  end

  @spec deferred_request_data(Scope.t(), t()) :: %{
          request_health: request_health(),
          pool_contribution: pool_contribution(),
          recent_events: recent_events()
        }
  def deferred_request_data(%Scope{} = scope, %{identity: %{id: identity_id}} = cockpit) do
    scope
    |> request_metrics(cockpit)
    |> Map.put(:recent_events, recent_events(identity_id, scope, cockpit.oauth_flows))
  end

  @spec request_metrics(Scope.t(), Ecto.UUID.t(), assignments()) :: %{
          request_health: request_health(),
          pool_contribution: pool_contribution()
        }
  def request_metrics(%Scope{} = scope, identity_id, %{items: assignments}) do
    request_health = UpstreamCockpitMetrics.request_health(scope, identity_id)

    pool_contribution =
      UpstreamCockpitMetrics.pool_contribution(scope, identity_id, assignments)

    %{request_health: request_health, pool_contribution: pool_contribution}
  end

  @spec request_metrics(Scope.t(), t()) :: %{
          request_health: request_health(),
          pool_contribution: pool_contribution()
        }
  def request_metrics(%Scope{} = scope, %{identity: %{id: identity_id}} = cockpit) do
    request_health = UpstreamCockpitMetrics.request_health(scope, identity_id)

    pool_contribution =
      UpstreamCockpitMetrics.pool_contribution_from_readiness(
        scope,
        identity_id,
        cockpit.assignments.items,
        cockpit.quota_readiness
      )

    %{request_health: request_health, pool_contribution: pool_contribution}
  end

  @spec merge_request_metrics(t(), %{
          optional(:recent_events) => recent_events(),
          request_health: request_health(),
          pool_contribution: pool_contribution()
        }) ::
          t()
  def merge_request_metrics(cockpit, %{
        request_health: request_health,
        pool_contribution: pool_contribution
      }) do
    flags = %{cockpit.flags | missing_requests?: request_health.missing?}

    charts =
      charts(flags, cockpit.charts.quota_health, request_health, pool_contribution)

    %{
      cockpit
      | flags: flags,
        charts: charts,
        sections: sections(flags, cockpit.assignments, charts, cockpit.recent_events, cockpit.actions)
    }
  end

  @spec merge_deferred_request_data(t(), %{
          request_health: request_health(),
          pool_contribution: pool_contribution(),
          recent_events: recent_events()
        }) :: t()
  def merge_deferred_request_data(cockpit, %{recent_events: recent_events} = data) do
    cockpit = merge_request_metrics(cockpit, data)

    %{
      cockpit
      | recent_events: recent_events,
        sections:
          sections(
            cockpit.flags,
            cockpit.assignments,
            cockpit.charts,
            recent_events,
            cockpit.actions
          )
    }
  end

  @spec preserve_request_data(t(), t()) :: t()
  def preserve_request_data(cockpit, previous) do
    recent_events =
      previous.recent_events.items
      |> Enum.filter(&(&1.source == "request_log"))
      |> Enum.concat(cockpit.recent_events.items)
      |> summarize_recent_events(previous.recent_events.searched_attempt_limit)

    merge_deferred_request_data(cockpit, %{
      request_health: previous.charts.request_health,
      pool_contribution: previous.charts.pool_contribution,
      recent_events: recent_events
    })
  end

  defp load_visible(scope, identity_id, options) when is_binary(identity_id) do
    pools = Pools.list_visible_pools(scope)

    scope
    |> UpstreamAccountsReadModel.list_visible_accounts(
      pools,
      %{identity_id: identity_id},
      DateTimeDisplay.preferences_for_user(scope.user)
    )
    |> case do
      [account | _rest] -> {:ok, from_account_snapshot(account, scope, options)}
      [] -> :error
    end
  end

  @spec from_account_snapshot(UpstreamAccountsReadModel.account_snapshot()) :: t()
  def from_account_snapshot(%{identity: %UpstreamIdentity{}} = account) do
    from_account_snapshot(account, nil)
  end

  @spec from_account_snapshot(UpstreamAccountsReadModel.account_snapshot(), term() | nil) :: t()
  defp from_account_snapshot(%{identity: %UpstreamIdentity{}} = account, scope) do
    from_account_snapshot(account, scope, request_metrics?: true)
  end

  defp from_account_snapshot(%{identity: %UpstreamIdentity{}} = account, scope, options) do
    quota_readiness =
      Map.get(account, :quota_readiness) ||
        get_in(account, [:routing_readiness, :quota_readiness]) ||
        %{routing_ready_now?: false}

    safe_identity = safe_identity(account)
    header = header(account, safe_identity)
    assignments = assignments(account)
    quota_health = quota_health(account, assignments, scope)

    {request_health, pool_contribution} =
      request_metrics(account.identity, assignments, quota_readiness, scope, options)

    flags = flags(account, assignments, quota_health, request_health)
    charts = charts(flags, quota_health, request_health, pool_contribution)
    oauth_flows = oauth_flows(account, scope)
    recent_events = recent_events(account.identity.id, scope, oauth_flows, options)
    actions = actions(account, header)
    saved_resets = saved_resets(account)
    saved_reset_policy = saved_reset_policy(account)
    saved_reset_confirmation = Map.get(account, :saved_reset_confirmation)
    sections = sections(flags, assignments, charts, recent_events, actions)

    %{
      identity: safe_identity,
      deletion_state: Map.get(account, :deletion_state),
      header: header,
      assignments: assignments,
      charts: charts,
      recent_events: recent_events,
      actions: actions,
      saved_resets: saved_resets,
      saved_reset_policy: saved_reset_policy,
      saved_reset_confirmation: saved_reset_confirmation,
      saved_reset_operation: Map.get(account, :saved_reset_operation),
      saved_reset_refresh_cursor: Map.get(account, :saved_reset_refresh_cursor),
      quota_limits: quota_limits(account),
      quota_readiness: quota_readiness,
      provider_credits_policy: account.provider_credits_policy,
      provider_credits_summary: account.provider_credits_summary,
      can_manage_provider_credits?: account.can_manage_provider_credits?,
      can_relink?: account.can_relink?,
      usage_cap_percent: Map.get(account, :usage_cap_percent),
      usage_cap_unmeasurable?: Map.get(account, :usage_cap_unmeasurable?, false),
      five_hour_usage_cap_percent: Map.get(account, :five_hour_usage_cap_percent),
      five_hour_usage_cap_unmeasurable?: Map.get(account, :five_hour_usage_cap_unmeasurable?, false),
      usage_poll_pause: Map.get(account, :usage_poll_pause),
      oauth_flows: oauth_flows,
      sections: sections,
      flags: flags
    }
  end

  defp request_metrics(identity, assignments, quota_readiness, scope, options) do
    if Keyword.get(options, :request_metrics?, true) do
      {
        request_health(identity, scope),
        pool_contribution_from_readiness(identity, assignments, quota_readiness, scope)
      }
    else
      {
        UpstreamCockpitMetrics.request_health_without_request_data(),
        UpstreamCockpitMetrics.pool_contribution_without_request_data(assignments.items)
      }
    end
  end

  defp pool_contribution_from_readiness(
         %UpstreamIdentity{} = identity,
         %{items: assignments},
         quota_readiness,
         %Scope{} = scope
       ) do
    UpstreamCockpitMetrics.pool_contribution_from_readiness(
      scope,
      identity,
      assignments,
      quota_readiness
    )
  end

  defp pool_contribution_from_readiness(
         %UpstreamIdentity{},
         %{items: assignments},
         _quota_readiness,
         _scope
       ) do
    UpstreamCockpitMetrics.pool_contribution_without_request_data(assignments)
  end

  defp oauth_flows(_account, nil), do: UpstreamAccountsReadModel.empty_oauth_flow_state()

  defp oauth_flows(%{identity: %UpstreamIdentity{} = identity, assignments: assignments}, scope) do
    pools = Enum.map(assignments, &%{id: &1.pool_id})

    UpstreamAccountsReadModel.oauth_flow_state(
      scope,
      pools,
      DateTimeDisplay.preferences_for_user(scope.user),
      upstream_identity_ids: [identity.id]
    )
  end

  defp safe_identity(%{identity: %UpstreamIdentity{} = identity} = account) do
    %{
      id: identity.id,
      label: account.label,
      status: identity.status,
      onboarding_method: identity.onboarding_method,
      plan_label: account.plan_label,
      plan_reported?: account.plan_reported?,
      safe_account_id_label: safe_account_id_label(identity.chatgpt_account_id),
      safe_account_id_value: safe_account_id_value(identity.chatgpt_account_id),
      subject_ref: account.subject_ref,
      account_email: identity.account_email,
      workspace_ref: account.workspace_ref,
      workspace_label: account.workspace_label,
      saved_resets: saved_resets(account),
      saved_reset_policy: saved_reset_policy(account)
    }
  end

  defp quota_limits(%{quota_limits: quota_limits}) when is_list(quota_limits),
    do: quota_limits

  defp quota_limits(_account), do: []

  defp saved_resets(%{saved_resets: saved_resets}), do: saved_resets

  defp saved_resets(%{identity: %UpstreamIdentity{} = identity}),
    do: SavedResets.snapshot(identity)

  defp saved_reset_policy(%{saved_reset_policy: saved_reset_policy}), do: saved_reset_policy

  defp saved_reset_policy(%{identity: %UpstreamIdentity{} = identity}),
    do: SavedResets.auto_policy(identity)

  defp header(account, safe_identity) do
    %{
      title: account.label,
      status: account.identity.status,
      status_label: status_label(account),
      plan_label: account.plan_label,
      plan_reported?: account.plan_reported?,
      refresh_status: account.refresh_status,
      quota_refresh_status: account.quota_refresh_status,
      auth_fresh_label: account.auth_fresh_label,
      auth_verified_label: account.auth_verified_label,
      auth_verified_value_label: account.auth_verified_value_label,
      access_token_label: account.access_token_label,
      credential_expiry: credential_expiry(account.identity),
      secret_status: Secrets.secret_status(account.identity),
      token_refresh_label: account.token_refresh_label,
      token_refresh_value_label: account.token_refresh_value_label,
      refresh_job_state: account.refresh_job_state,
      reauth_required?: account.reauth_required?,
      reauth_reason_code: account.reauth_reason_code,
      reauth_reason_message: account.reauth_reason_message,
      disabled?: account.identity.status == "disabled",
      safe_account_id_label: safe_identity.safe_account_id_label,
      safe_account_id_value: safe_identity.safe_account_id_value,
      subject_ref: safe_identity.subject_ref,
      routing_readiness: account.routing_readiness,
      identity_observability: account.identity_observability
    }
  end

  defp status_label(%{deletion_state: :in_progress}), do: gettext("Deletion in progress")
  defp status_label(%{deletion_state: :failed}), do: gettext("Deletion failed - retry Delete")
  defp status_label(account), do: status_text(account.identity.status)

  defp status_text("active"), do: gettext("Active")
  defp status_text("disabled"), do: gettext("Disabled")
  defp status_text("deleted"), do: gettext("Deleted")
  defp status_text("refresh_due"), do: gettext("Refresh due")
  defp status_text("refresh_failed"), do: gettext("Refresh failed")
  defp status_text("reauth_required"), do: gettext("Reauth required")
  defp status_text("pending"), do: gettext("Pending")
  defp status_text("paused"), do: gettext("Paused")
  defp status_text("refreshing"), do: gettext("Refreshing")
  defp status_text("errored"), do: gettext("Errored")
  defp status_text(status) when is_binary(status), do: String.capitalize(String.replace(status, "_", " "))

  defp assignments(%{identity: %UpstreamIdentity{} = identity, assignments: assignment_snapshots})
       when is_list(assignment_snapshots) do
    items = Enum.map(assignment_snapshots, &assignment(&1, identity.status))

    %{
      items: items,
      count: length(items),
      empty?: items == [],
      degraded?: Enum.any?(items, &(&1.status in ["disabled", "errored"]))
    }
  end

  defp assignment(snapshot, identity_status) do
    %{
      id: snapshot.id,
      upstream_identity_id: snapshot.upstream_identity_id,
      pool_id: snapshot.pool_id,
      assignment_label: snapshot.assignment_label,
      status: snapshot.status,
      health_status: snapshot.health_status,
      eligibility_status: snapshot.eligibility_status,
      identity_status: identity_status,
      quota_priming_status: snapshot.quota_priming_status,
      quota_priming_label: snapshot.quota_priming_label,
      last_successful_refresh_at: snapshot.last_successful_refresh_at,
      pool_label: snapshot.pool_label,
      routing_readiness: Map.get(snapshot, :routing_readiness),
      circuit_readiness: snapshot.circuit_readiness
    }
  end

  defp flags(account, assignments, quota_health, request_health) do
    %{
      missing_quota?: quota_health.missing?,
      missing_requests?: request_health.missing?,
      missing_assignments?: assignments.empty?,
      disabled_identity?: account.identity.status == "disabled",
      reauth_required?: account.reauth_required?
    }
  end

  defp charts(_flags, quota_health, request_health, pool_contribution) do
    %{
      quota_health: quota_health,
      request_health: request_health,
      pool_contribution: pool_contribution,
      empty?: quota_health.empty? and request_health.empty? and pool_contribution.empty?,
      degraded?: quota_health.degraded? or request_health.degraded? or pool_contribution.degraded?
    }
  end

  @spec request_health(UpstreamIdentity.t(), Scope.t() | term()) :: request_health()
  defp request_health(%UpstreamIdentity{} = identity, %Scope{} = scope) do
    UpstreamCockpitMetrics.request_health(scope, identity)
  end

  defp request_health(%UpstreamIdentity{}, _scope) do
    UpstreamCockpitMetrics.request_health_without_request_data()
  end

  defp quota_health(
         %{identity: %UpstreamIdentity{} = identity, quota_readiness: readiness},
         %{items: assignments},
         %Scope{} = scope
       ) do
    UpstreamCockpitMetrics.quota_health_from_readiness(scope, identity, assignments, readiness)
  end

  defp quota_health(%{identity: %UpstreamIdentity{}}, %{items: assignments}, _scope) do
    UpstreamCockpitMetrics.quota_health_without_quota_data(assignments)
  end

  defp datetime_sort_value(%DateTime{} = datetime), do: DateTime.to_unix(datetime, :microsecond)
  defp datetime_sort_value(_datetime), do: 0

  defp recent_events(identity_id, scope, oauth_flows, options \\ [])
       when is_binary(identity_id) do
    %{rows: request_rows, searched_attempt_limit: searched_attempt_limit} =
      if Keyword.get(options, :request_events?, true) do
        request_recent_events(identity_id, scope)
      else
        %{rows: [], searched_attempt_limit: nil}
      end

    request_rows
    |> Enum.map(&request_recent_event_item/1)
    |> Enum.concat(audit_recent_event_items(scope, identity_id))
    |> Enum.concat(oauth_recent_event_items(oauth_flows))
    |> summarize_recent_events(searched_attempt_limit)
  end

  # `searched_attempt_limit` is set only when the request walk stopped at its
  # attempt window with older attempts left unread.
  defp summarize_recent_events(items, searched_attempt_limit) do
    items =
      items
      |> Enum.sort_by(&datetime_sort_value(&1.timestamp), :desc)
      |> Enum.take(@recent_event_limit)

    %{
      items: items,
      count: length(items),
      empty?: items == [],
      degraded?: Enum.any?(items, & &1.failure?),
      missing?: false,
      searched_attempt_limit: searched_attempt_limit
    }
  end

  defp request_recent_events(identity_id, %Scope{} = scope) do
    UpstreamCockpitMetrics.recent_request_events(scope, identity_id, @recent_event_prefetch_limit)
  end

  defp request_recent_events(_identity_id, _scope), do: %{rows: [], searched_attempt_limit: nil}

  defp request_recent_event_item(row) do
    %{
      timestamp: row.admitted_at || row.completed_at,
      source: "request_log",
      title: request_recent_event_title(row),
      subtitle: request_recent_event_subtitle(row),
      link: request_recent_event_link(row.id),
      request_id: row.id,
      failure?: row.status in @request_failed_statuses and not RequestOutcome.client_cancelled?(row)
    }
  end

  # Failures lead with the distinctive fact (the error), not a repeated
  # "Request failed" heading; the outcome moves to the subtitle.
  defp request_recent_event_title(row) do
    [status_code_label(row.response_status_code), row.last_error_code]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" · ")
    |> case do
      "" -> fallback_request_event_title(row)
      title -> title
    end
  end

  defp fallback_request_event_title(%{status: status}) when status in @request_failed_statuses,
    do: gettext("Request failed")

  defp fallback_request_event_title(_row), do: gettext("Request retried")

  # A client cancellation reaches the feed only through a retry: it names its
  # class, not "Failed".
  defp request_recent_event_subtitle(row) do
    [
      request_event_status(row),
      retry_label(row),
      ngettext("%{attempts} attempt", "%{attempts} attempts", row.attempt_count, attempts: row.attempt_count)
    ]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" · ")
  end

  defp retry_label(%{status: status, attempt_count: attempt_count})
       when status in @request_failed_statuses and attempt_count > 1,
       do: gettext("after retry")

  defp retry_label(_row), do: nil

  # The id alone: the account filter of the request logs reads the account that
  # finished a request, which after a failover is another one than this.
  defp request_recent_event_link(request_id), do: "/admin/request-logs?#{URI.encode_query([{"request_id", request_id}])}"

  defp audit_recent_event_items(scope, identity_id) do
    scope
    |> audit_recent_event_rows(identity_id)
    |> Enum.filter(&(&1.target_type == "upstream_identity" and &1.target_id == identity_id))
    |> Enum.map(&audit_recent_event_item(&1, identity_id))
  end

  defp audit_recent_event_rows(nil, identity_id) do
    nil
    |> Audit.list_events(limit: @recent_event_prefetch_limit, count_limit: @recent_event_prefetch_limit, filters: [target: identity_id])
    |> Map.fetch!(:items)
  end

  defp audit_recent_event_rows(scope, identity_id) do
    scope
    |> Audit.list_events_for_scope(
      limit: @recent_event_prefetch_limit,
      count_limit: @recent_event_prefetch_limit,
      filters: [target: identity_id]
    )
    |> Map.fetch!(:items)
  end

  defp audit_recent_event_item(row, identity_id) do
    %{
      timestamp: row.occurred_at,
      source: "audit_log",
      title: AuditPresentation.event_title(row),
      subtitle: AuditPresentation.outcome_label(row.outcome),
      link: audit_recent_event_link(identity_id),
      request_id: nil,
      failure?: false
    }
  end

  defp audit_recent_event_link(identity_id) do
    query = URI.encode_query([{"target", identity_id}])
    "/admin/audit-logs?#{query}"
  end

  @doc """
  The account's most recent OAuth flow that is still actionable: pending and
  not yet past its deadline. A pending flow whose expiry has passed is dead
  even if the expiry sweeper has not relabelled it yet, so it never keeps the
  relink card alive.
  """
  @spec pending_relink_flow(oauth_flow_state()) :: map() | nil
  def pending_relink_flow(%{items: items}) when is_list(items) do
    find_pending_relink_flow(items, DateTime.utc_now())
  end

  def pending_relink_flow(_oauth_flows), do: nil

  @spec pending_relink_flow(oauth_flow_state(), DateTime.t()) :: map() | nil
  def pending_relink_flow(%{items: items}, %DateTime{} = now) when is_list(items) do
    find_pending_relink_flow(items, now)
  end

  def pending_relink_flow(_oauth_flows, _now), do: nil

  defp find_pending_relink_flow(items, now) do
    Enum.find(items, &actively_pending_flow?(&1, now))
  end

  defp actively_pending_flow?(
         %{status: "pending", expires_at: %DateTime{} = expires_at},
         %DateTime{} = now
       ),
       do: DateTime.after?(expires_at, now)

  defp actively_pending_flow?(_flow, _now), do: false

  # Failed, expired, and cancelled relink flows emit no audit event (only
  # successful completions do), so these feed rows are their only surface.
  # The recency window keeps a stale flow from resurfacing days later.
  defp oauth_recent_event_items(%{items: items}) when is_list(items) do
    items
    |> Enum.map(&normalize_oauth_flow_status/1)
    |> Enum.filter(&(&1.status in @oauth_terminal_statuses))
    |> Enum.map(&oauth_recent_event_item/1)
    |> Enum.filter(&recent_oauth_event?/1)
  end

  # A pending flow past its deadline is expired in fact; present it as such
  # without waiting for the expiry sweeper to relabel the row.
  defp normalize_oauth_flow_status(%{status: "pending", expires_at: %DateTime{} = expires_at} = flow) do
    if DateTime.after?(expires_at, DateTime.utc_now()) do
      flow
    else
      %{flow | status: "expired"}
    end
  end

  defp normalize_oauth_flow_status(flow), do: flow

  defp oauth_recent_event_item(flow) do
    %{
      timestamp: oauth_terminal_timestamp(flow),
      source: "oauth_flow",
      title: oauth_recent_event_title(flow.status),
      subtitle: oauth_recent_event_subtitle(flow),
      link: nil,
      request_id: nil,
      failure?: flow.status in ["failed", "expired"]
    }
  end

  defp recent_oauth_event?(%{timestamp: %DateTime{} = timestamp}) do
    DateTime.diff(DateTime.utc_now(), timestamp, :second) <= @oauth_recent_event_window_seconds
  end

  defp recent_oauth_event?(_item), do: false

  defp oauth_terminal_timestamp(%{status: "cancelled"} = flow),
    do: flow.cancelled_at || flow.inserted_at

  defp oauth_terminal_timestamp(%{status: "failed"} = flow),
    do: flow.completed_at || flow.inserted_at

  defp oauth_terminal_timestamp(%{status: "expired"} = flow),
    do: flow.expires_at || flow.inserted_at

  defp oauth_terminal_timestamp(flow), do: flow.inserted_at

  defp oauth_recent_event_title("failed"), do: gettext("OAuth relink failed")
  defp oauth_recent_event_title("expired"), do: gettext("OAuth relink expired")
  defp oauth_recent_event_title(_status), do: gettext("OAuth relink cancelled")

  defp oauth_recent_event_subtitle(flow) do
    [gettext("%{flow_kind} flow", flow_kind: flow.flow_kind), oauth_error_label(flow.error)]
    |> Enum.reject(&blank?/1)
    |> Enum.join(" · ")
  end

  defp oauth_error_label(%{message: message}) when is_binary(message) and message != "",
    do: message

  defp oauth_error_label(%{code: code}) when is_binary(code) and code != "",
    do: human_status(code)

  defp oauth_error_label(_error), do: nil

  defp request_event_status(row), do: if(RequestOutcome.client_cancelled?(row), do: gettext("Client cancelled"), else: human_status(row.status))

  defp human_status("succeeded"), do: gettext("Succeeded")
  defp human_status("failed"), do: gettext("Failed")
  defp human_status("rejected"), do: gettext("Rejected")
  defp human_status("accepted"), do: gettext("Accepted")
  defp human_status("in_progress"), do: gettext("In progress")
  defp human_status("cancelled"), do: gettext("Cancelled")
  defp human_status(value) when is_binary(value), do: String.capitalize(String.replace(value, "_", " "))
  defp human_status(value), do: to_string(value)

  defp status_code_label(nil), do: nil
  defp status_code_label(status_code), do: gettext("HTTP %{status_code}", status_code: status_code)

  defp blank?(nil), do: true
  defp blank?(value), do: String.trim(to_string(value)) == ""

  defp actions(account, header) do
    status = account.identity.status
    recovery_eligible? = recovery_eligible?(account, header)
    redeem_saved_reset = redeem_saved_reset_action(account, header)

    %{
      rename: assignment_action(account, status != "deleted", gettext("deleted accounts cannot be renamed")),
      pause:
        assignment_action(
          account,
          status in ["active", "refresh_due", "refresh_failed"],
          gettext("account is not pausable")
        ),
      reactivate:
        assignment_action(
          account,
          status in @reactivatable_statuses,
          gettext("account is not reactivatable")
        ),
      refresh_token:
        assignment_action(
          account,
          status in ["active", "refresh_due", "refresh_failed"],
          gettext("token refresh is unavailable")
        ),
      redeem_saved_reset: redeem_saved_reset,
      download_reset_calendar: action(SavedResetCalendar.available?(account.identity), gettext("no upcoming banked reset expirations are available")),
      replace_auth_json:
        recovery_eligible?
        |> action(gettext("credential replacement is not needed"))
        |> UpstreamAccountActions.restrict(UpstreamAccountActions.manage_unavailable_reason(account.assignments, account.can_relink?)),
      oauth_relink:
        action(
          status != "deleted" and account.assignments != [],
          gettext("OAuth relink requires a Pool assignment")
        )
        |> UpstreamAccountActions.restrict(UpstreamAccountActions.relink_unavailable_reason(account.can_relink?)),
      reinvite:
        action(
          recovery_eligible? and account.assignments != [],
          if(account.assignments == [], do: gettext("reinvite requires a Pool assignment"), else: gettext("credential replacement is not needed"))
        ),
      delete: action(Map.get(account, :can_delete?, false), deletion_unavailable_reason(account)),
      empty?: false,
      degraded?: recovery_eligible?
    }
  end

  defp deletion_unavailable_reason(%{deletion_state: :in_progress}),
    do: gettext("account deletion is already in progress")

  defp deletion_unavailable_reason(%{assignments: [_ | _]}),
    do: gettext("Remove this account from all Pools before deleting it.")

  defp deletion_unavailable_reason(_account),
    do: gettext("You do not have permission to permanently delete this account.")

  defp redeem_saved_reset_action(account, header) do
    if account.identity.status not in ["deleted", "disabled"] and not auth_clearly_usable?(header) do
      action(false, gettext("saved reset redemption requires usable credentials"))
    else
      Map.get_lazy(account, :saved_reset_redemption_action, fn -> SavedResetProjection.redemption_action(account) end)
    end
  end

  defp action(true, _reason), do: %{available?: true, reason: nil}
  defp action(false, reason), do: %{available?: false, reason: reason}

  defp assignment_action(account, available?, reason) do
    case UpstreamAccountActions.manage_unavailable_reason(account.assignments, account.can_manage_provider_credits?) do
      nil -> action(available?, reason)
      unavailable_reason -> action(false, unavailable_reason)
    end
  end

  defp sections(flags, assignments, charts, recent_events, actions) do
    %{
      header: %{empty?: false, degraded?: flags.disabled_identity? or flags.reauth_required?},
      assignments: %{empty?: assignments.empty?, degraded?: assignments.degraded?},
      charts: %{empty?: charts.empty?, degraded?: charts.degraded?},
      recent_events: %{empty?: recent_events.empty?, degraded?: recent_events.degraded?},
      actions: %{empty?: actions.empty?, degraded?: actions.degraded?}
    }
  end

  defp recovery_eligible?(%{identity: %{status: status}}, header) do
    status in @recovery_statuses and status != "deleted" and not auth_clearly_usable?(header)
  end

  defp auth_clearly_usable?(%{
         reauth_required?: false,
         refresh_status: refresh_status,
         secret_status: :present,
         credential_expiry: %{state: expiry_state}
       }) do
    refresh_status in @usable_refresh_statuses and
      expiry_state != "known_past"
  end

  defp auth_clearly_usable?(_account), do: false

  defp credential_expiry(%UpstreamIdentity{} = identity) do
    now = DateTime.utc_now()

    case identity.metadata
         |> TokenRefreshMetadata.project_access_token_expiry()
         |> AccessTokenExpiry.evaluate(now) do
      %{state: :known, deadline: %DateTime{} = deadline} ->
        %{
          state: "known_future",
          expires_at: deadline,
          age: Formatting.relative_time_label(deadline, now)
        }

      %{state: :expired, deadline: %DateTime{} = deadline} ->
        %{
          state: "known_past",
          expires_at: deadline,
          age: Formatting.relative_time_label(deadline, now)
        }

      _unknown ->
        %{state: "unavailable", expires_at: nil, age: nil}
    end
  end

  defp safe_account_id_label(value) when is_binary(value) and value != "" do
    gettext("stored account id sha256:%{fingerprint}", fingerprint: safe_account_id_fingerprint(value))
  end

  defp safe_account_id_label(_value), do: gettext("stored account id not reported")

  defp safe_account_id_value(value) when is_binary(value) and value != "" do
    "sha256:" <> safe_account_id_fingerprint(value)
  end

  defp safe_account_id_value(_value), do: gettext("not reported")

  defp safe_account_id_fingerprint(value) do
    :sha256
    |> :crypto.hash(value)
    |> Base.encode16(case: :lower)
    |> binary_part(0, 12)
  end
end
