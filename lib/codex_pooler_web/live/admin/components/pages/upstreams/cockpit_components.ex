defmodule CodexPoolerWeb.Admin.UpstreamCockpitComponents do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.RequestLogDetailDrawer
  alias CodexPoolerWeb.Admin.UpstreamCockpitComponents.{Charts, Dialogs, Sections, Summary}
  alias CodexPoolerWeb.Admin.UpstreamPageComponents
  alias CodexPoolerWeb.Admin.UpstreamPageComponents.AuthJsonDialog
  alias CodexPoolerWeb.Admin.UpstreamPageComponents.ReconciliationStatus
  alias CodexPoolerWeb.Admin.UpstreamPageComponents.UsagePollPause

  attr :cockpit, :map, required: true
  attr :auth_json_form, :any, required: true
  attr :auth_json_upload_limit_label, :string, required: true
  attr :dialog_pool_options, :list, required: true
  attr :importing_auth_json, :boolean, required: true
  attr :oauth_relinking, :boolean, required: true
  attr :oauth_relink_form, :any, required: true
  attr :oauth_relink_flow, :map, default: nil
  attr :oauth_relink_authorization_url, :string, default: nil
  attr :oauth_relink_result, :map, default: nil
  attr :oauth_relink_error, :map, default: nil
  attr :renaming_account, :map, default: nil
  attr :rename_account_form, :any, default: nil
  attr :deleting_account, :map, default: nil
  attr :delete_account_form, :any, required: true
  attr :saved_reset_policy_form, :any, required: true
  attr :editing_provider_credits_policy, :map, default: nil
  attr :provider_credits_policy_form, :any, default: nil
  attr :editing_usage_cap_policy, :map, default: nil
  attr :usage_cap_policy_form, :any, default: nil
  attr :confirming_saved_reset_redemption, :map, default: nil
  attr :selected_request_log, :map, default: nil
  attr :refresh_data_message, :string, default: nil
  attr :request_metrics_loaded?, :boolean, default: true
  attr :request_metrics_loading?, :boolean, default: false
  attr :request_metrics_running?, :boolean, default: false
  attr :uploads, :map, required: true
  attr :datetime_preferences, :map, required: true

  @spec cockpit_page(map()) :: Phoenix.LiveView.Rendered.t()
  def cockpit_page(assigns) do
    ~H"""
    <div id="request-log-detail-drawer-root" class="drawer drawer-end">
      <input
        id="request-log-detail-drawer"
        type="checkbox"
        class="drawer-toggle"
        checked={@selected_request_log != nil}
      />

      <div class="drawer-content min-w-0">
        <section
          id="upstream-cockpit"
          phx-hook="SavedResetConnection"
          class="grid gap-4"
          aria-busy={to_string(@request_metrics_loading? || @request_metrics_running?)}
        >
          <AdminComponents.saved_reset_connection_notice id="saved-reset-connection-cockpit" in_flight={match?(%{saved_reset_operation: %{open?: true}}, @cockpit)} />
          <AdminComponents.page_header
            id="upstream-cockpit-page-header"
            title={gettext("Upstream health")}
            description={gettext("One upstream account up close: serving state, quota evidence, and its recovery actions.")}
          />

          <AuthJsonDialog.auth_json_import_dialog
            replaced_account_label={@cockpit.header.title}
            auth_json_form={@auth_json_form}
            importing_auth_json={@importing_auth_json}
            pool_options={@dialog_pool_options}
            upload={@uploads.auth_json}
            upload_limit_label={@auth_json_upload_limit_label}
          />

          <Dialogs.oauth_relink_dialog
            return_focus_id={"cockpit-oauth-relink-upstream-account-#{@cockpit.identity.id}"}
            account_label={@cockpit.header.title}
            oauth_relinking={@oauth_relinking}
            oauth_relink_form={@oauth_relink_form}
            oauth_relink_flow={@oauth_relink_flow}
            oauth_relink_authorization_url={@oauth_relink_authorization_url}
            oauth_relink_result={@oauth_relink_result}
            oauth_relink_error={@oauth_relink_error}
            datetime_preferences={@datetime_preferences}
          />

          <Dialogs.rename_account_dialog account={@renaming_account} form={@rename_account_form} />
          <Dialogs.delete_account_dialog account={@deleting_account} form={@delete_account_form} />

          <ReconciliationStatus.reconciliation_status
            id_prefix="upstream-cockpit"
            identity_observability={@cockpit.header.identity_observability}
            reauth_required?={@cockpit.flags.reauth_required?}
            relink_identity_id={if Map.get(@cockpit, :can_relink?, false) && @cockpit.actions.oauth_relink.available?, do: @cockpit.identity.id}
          />

          <UsagePollPause.usage_poll_pause id_prefix="upstream-cockpit" pause={Map.get(@cockpit, :usage_poll_pause)} />

          <div class="grid items-start gap-4 xl:grid-cols-[minmax(0,4fr)_minmax(0,8fr)]">
            <div class="grid gap-4 xl:sticky xl:top-4">
              <Summary.credential_card cockpit={@cockpit} />
              <Summary.vitals_card cockpit={@cockpit} />
              <Summary.relink_card cockpit={@cockpit} datetime_preferences={@datetime_preferences} />
              <Sections.actions_rail
                cockpit={@cockpit}
                confirming_saved_reset_redemption={@confirming_saved_reset_redemption}
              />
            </div>

            <div class="grid min-w-0 gap-4">
              <Sections.readiness_section
                cockpit={@cockpit}
                datetime_preferences={@datetime_preferences}
                request_metrics_loaded?={@request_metrics_loaded?}
                request_metrics_loading?={@request_metrics_loading?}
                request_metrics_running?={@request_metrics_running?}
              />
              <Charts.quota_section
                cockpit={@cockpit}
                saved_reset_policy_form={@saved_reset_policy_form}
                datetime_preferences={@datetime_preferences}
              />
              <UpstreamPageComponents.provider_credits_policy_dialog account={@editing_provider_credits_policy} account_label={@editing_provider_credits_policy && @editing_provider_credits_policy.header.title} form={@provider_credits_policy_form} />
              <UpstreamPageComponents.usage_cap_policy_dialog account={@editing_usage_cap_policy} account_label={@editing_usage_cap_policy && @editing_usage_cap_policy.header.title} form={@usage_cap_policy_form} />
              <Charts.request_section
                cockpit={@cockpit}
                refresh_data_message={@refresh_data_message}
                request_metrics_loaded?={@request_metrics_loaded?}
                request_metrics_loading?={@request_metrics_loading?}
                request_metrics_running?={@request_metrics_running?}
              />
              <Sections.recent_events_section
                cockpit={@cockpit}
                datetime_preferences={@datetime_preferences}
                request_data_loaded?={@request_metrics_loaded?}
                request_data_loading?={@request_metrics_loading? || @request_metrics_running?}
              />
            </div>
          </div>
        </section>
      </div>

      <RequestLogDetailDrawer.request_log_detail_drawer
        selected_request_log={@selected_request_log}
        datetime_preferences={@datetime_preferences}
      />
    </div>
    """
  end
end
