defmodule CodexPoolerWeb.Admin.UpstreamCockpitComponents.Dialogs do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.Components, as: AdminComponents
  alias CodexPoolerWeb.Admin.UpstreamOAuthDialogComponents

  @oauth_docs_url "https://www.codex-pooler.com/docs/operators/upstreams/#openai-oauth-upstream-linking"
  @upstream_actions_docs_url "https://www.codex-pooler.com/docs/operators/upstreams/#card-action-menu"

  attr :account_label, :string, required: true
  attr :return_focus_id, :string, required: true
  attr :oauth_relinking, :boolean, required: true
  attr :oauth_relink_form, :any, required: true
  attr :oauth_relink_flow, :map, default: nil
  attr :oauth_relink_authorization_url, :string, default: nil
  attr :oauth_relink_result, :map, default: nil
  attr :oauth_relink_error, :map, default: nil
  attr :datetime_preferences, :map, default: %{}

  @spec oauth_relink_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def oauth_relink_dialog(assigns) do
    assigns = assign(assigns, :oauth_docs_url, @oauth_docs_url)

    ~H"""
    <dialog
      :if={@oauth_relinking}
      id="oauth-relink-dialog"
      aria-labelledby="oauth-relink-dialog-title"
      aria-describedby="oauth-relink-dialog-description"
      aria-modal="true"
      data-return-focus={@return_focus_id}
      phx-hook="OAuthRelinkDialog"
      class="modal modal-bottom overflow-x-hidden sm:modal-middle"
      open
    >
      <.focus_wrap id="oauth-relink-dialog-panel" class="modal-box sm:max-w-xl border border-base-300 bg-base-100 p-0 shadow-2xl">
        <div class="border-b border-base-300 px-5 py-4 sm:px-6 sm:py-5">
          <p class="text-xs font-semibold uppercase tracking-wide text-primary">
            OpenAI OAuth
          </p>
          <h2 id="oauth-relink-dialog-title" tabindex="-1" autofocus class="mt-1 text-xl font-bold text-base-content sm:text-2xl">
            {oauth_relink_title(@account_label, @oauth_relink_flow)}
          </h2>
          <p id="oauth-relink-dialog-description" class="mt-1.5 max-w-xl text-sm leading-5 text-base-content/65">
            {oauth_relink_description(@oauth_relink_flow)}
          </p>
        </div>

        <div class="grid gap-5 p-5 sm:p-6">
          <div
            :if={@oauth_relink_result && !oauth_relink_pending?(@oauth_relink_flow)}
            id="oauth-relink-status"
            class="alert alert-success"
          >
            <.icon name="hero-check-circle" class="size-5" />
            <span>{@oauth_relink_result.message}</span>
          </div>

          <div :if={@oauth_relink_error} id="oauth-relink-error" class="alert alert-error">
            <.icon name="hero-exclamation-triangle" class="size-5" />
            <span>{@oauth_relink_error.message}</span>
          </div>

          <UpstreamOAuthDialogComponents.method_doors
            :if={oauth_relink_start_visible?(@oauth_relink_flow)}
            id_prefix="oauth-relink"
            browser_event="start_oauth_relink_browser"
            device_event="start_oauth_relink_device"
          />

          <section :if={oauth_relink_browser_flow?(@oauth_relink_flow, @oauth_relink_authorization_url)}>
            <UpstreamOAuthDialogComponents.browser_authorization_step
              id_prefix="oauth-relink"
              authorization_url={@oauth_relink_authorization_url}
              form={@oauth_relink_form}
              submit_event="submit_oauth_relink_callback"
              submit_label={gettext("Complete relink")}
            />
          </section>

          <UpstreamOAuthDialogComponents.device_authorization_step
            :if={oauth_relink_device_flow?(@oauth_relink_flow)}
            id_prefix="oauth-relink"
            user_code={@oauth_relink_flow.device_user_code}
            verification_uri={@oauth_relink_flow.verification_uri}
            interval_seconds={Map.get(@oauth_relink_flow, :interval_seconds)}
            expires_at={Map.get(@oauth_relink_flow, :expires_at)}
            datetime_preferences={@datetime_preferences}
            status={oauth_relink_pending_status(@oauth_relink_result, @oauth_relink_flow)}
          />
        </div>

        <AdminComponents.dialog_footer id="oauth-relink-dialog-footer" docs_url={@oauth_docs_url}>
          <:actions>
            <AdminComponents.action_button
              id="oauth-relink-cancel"
              data-role="dialog-dismiss"
              label={oauth_relink_dialog_dismiss_label(@oauth_relink_flow)}
              phx-click="cancel_oauth_relink"
              variant={:ghost}
            />
            <AdminComponents.action_button
              :if={oauth_relink_browser_flow?(@oauth_relink_flow, @oauth_relink_authorization_url)}
              id={UpstreamOAuthDialogComponents.callback_submit_id("oauth-relink")}
              icon="hero-check"
              label={gettext("Complete relink")}
              type="submit"
              form={UpstreamOAuthDialogComponents.callback_form_id("oauth-relink")}
              variant={:primary}
            />
          </:actions>
        </AdminComponents.dialog_footer>
      </.focus_wrap>
      <form method="dialog" class="modal-backdrop">
        <button type="button" tabindex="-1" phx-click="cancel_oauth_relink">{gettext("close")}</button>
      </form>
    </dialog>
    """
  end

  attr :account, :map, default: nil
  attr :form, :any, default: nil

  @spec rename_account_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def rename_account_dialog(assigns) do
    assigns = assign(assigns, :upstream_actions_docs_url, @upstream_actions_docs_url)

    ~H"""
    <dialog
      :if={@account && @form}
      id="cockpit-rename-upstream-account-dialog"
      aria-labelledby="cockpit-rename-upstream-account-dialog-title cockpit-rename-upstream-account-dialog-eyebrow"
      class="modal modal-bottom overflow-x-hidden sm:modal-middle"
      open
    >
      <div class="modal-box sm:max-w-xl border border-base-300 bg-base-100 p-0 shadow-2xl">
        <div class="border-b border-base-300 px-5 py-4 sm:px-6 sm:py-5">
          <p id="cockpit-rename-upstream-account-dialog-eyebrow" class="break-words text-xs font-semibold uppercase tracking-wide text-primary">{gettext("Upstream account · %{label}", label: @account.label)}</p>
          <h2 id="cockpit-rename-upstream-account-dialog-title" class="mt-1 text-2xl font-bold text-base-content">{gettext("Rename upstream account")}</h2>
          <p class="mt-2 text-sm leading-6 text-base-content/70">
            {gettext("Update the operator label shown on this page and on the upstream account list.")}
          </p>
        </div>
        <.form
          id="cockpit-rename-upstream-account-form"
          for={@form}
          phx-change="validate_rename_account"
          phx-submit="rename_account"
          autocomplete="off"
          class="grid gap-5 p-5 sm:p-6"
        >
          <.input field={@form[:account_label]} type="text" label={gettext("Label")} required />
        </.form>

        <AdminComponents.dialog_footer
          id="cockpit-rename-upstream-account-dialog-footer"
          docs_url={@upstream_actions_docs_url}
        >
          <:actions>
            <AdminComponents.action_button
              id="cockpit-rename-upstream-account-cancel"
              label={gettext("Cancel")}
              variant={:ghost}
              phx-click="cancel_rename_account"
            />
            <AdminComponents.action_button
              id="cockpit-rename-upstream-account-submit"
              icon="hero-pencil-square"
              label={gettext("Rename")}
              type="submit"
              form="cockpit-rename-upstream-account-form"
              variant={:primary}
            />
          </:actions>
        </AdminComponents.dialog_footer>
      </div>
      <form method="dialog" class="modal-backdrop">
        <button type="button" phx-click="cancel_rename_account">{gettext("close")}</button>
      </form>
    </dialog>
    """
  end

  attr :account, :map, default: nil
  attr :form, :any, required: true

  @spec delete_account_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def delete_account_dialog(assigns) do
    assigns = assign(assigns, :upstream_actions_docs_url, @upstream_actions_docs_url)

    ~H"""
    <dialog
      :if={@account}
      id="cockpit-delete-upstream-account-dialog"
      class="modal modal-bottom overflow-x-hidden sm:modal-middle"
      open
    >
      <div class="modal-box sm:max-w-xl border border-base-300 bg-base-100 p-0 shadow-2xl">
        <div class="border-b border-base-300 px-5 py-4 sm:px-6 sm:py-5">
          <p class="text-sm font-semibold uppercase tracking-wide text-error">{gettext("Upstream account")}</p>
          <h2 class="mt-1 text-2xl font-bold text-base-content">{gettext("Delete %{label}?", label: @account.label)}</h2>
          <p class="mt-2 text-sm leading-6 text-base-content/70">
            {gettext("This permanently removes the account, credentials, quotas, Pool assignments, and account-specific statistics from the database. Shared request accounting remains without an account association. This cannot be undone.")}
          </p>
        </div>
        <.form
          id="cockpit-delete-upstream-account-form"
          for={@form}
          phx-submit="confirm_delete_account"
          autocomplete="off"
          class="grid gap-5 p-5 sm:p-6"
        >
          <.input field={@form[:id]} type="hidden" />
          <.input
            field={@form[:confirmation_label]}
            type="text"
            pattern={Regex.escape(@account.label)}
            placeholder={@account.label}
            required
          >
            <:label_content>
              <span class="font-semibold text-base-content">{gettext("Type %{label} to confirm", label: @account.label)}</span>
            </:label_content>
          </.input>
        </.form>

        <AdminComponents.dialog_footer
          id="cockpit-delete-upstream-account-dialog-footer"
          docs_url={@upstream_actions_docs_url}
        >
          <:actions>
            <AdminComponents.action_button
              id="cockpit-delete-upstream-account-cancel"
              label={gettext("Cancel")}
              variant={:ghost}
              phx-click="cancel_delete_account"
            />
            <AdminComponents.action_button
              id="cockpit-delete-upstream-account-submit"
              icon="hero-trash"
              label={gettext("Delete")}
              type="submit"
              form="cockpit-delete-upstream-account-form"
              variant={:danger}
            />
          </:actions>
        </AdminComponents.dialog_footer>
      </div>
      <form method="dialog" class="modal-backdrop">
        <button type="button" phx-click="cancel_delete_account">{gettext("close")}</button>
      </form>
    </dialog>
    """
  end

  defp oauth_relink_start_visible?(nil), do: true
  defp oauth_relink_start_visible?(%{status: "pending"}), do: false
  defp oauth_relink_start_visible?(%{status: "completed"}), do: false
  defp oauth_relink_start_visible?(_flow), do: true

  defp oauth_relink_browser_flow?(%{flow_kind: "browser", status: "pending"}, authorization_url)
       when is_binary(authorization_url),
       do: String.trim(authorization_url) != ""

  defp oauth_relink_browser_flow?(_flow, _authorization_url), do: false

  defp oauth_relink_device_flow?(%{flow_kind: "device", status: "pending"}), do: true
  defp oauth_relink_device_flow?(_flow), do: false

  # The pending message belongs to the running flow, so it renders inside that
  # flow's section instead of floating above the dialog body.
  defp oauth_relink_pending_status(%{message: message}, %{status: "pending"})
       when is_binary(message) and message != "",
       do: message

  defp oauth_relink_pending_status(_result, _flow), do: nil

  defp oauth_relink_pending?(%{status: "pending"}), do: true
  defp oauth_relink_pending?(_flow), do: false

  # Mirrors the link dialog: once the flow completes the header states the
  # outcome instead of repeating the instructions. This dialog needs no cockpit
  # link of its own - `OAuthRelinkWorkflow.complete/3` refreshes the page already
  # underneath it.
  defp oauth_relink_title(account_label, %{status: "completed"}),
    do: gettext("%{label} reauthorized", label: account_label)

  defp oauth_relink_title(account_label, _flow), do: gettext("Relink %{label}", label: account_label)

  defp oauth_relink_description(%{status: "completed"}) do
    gettext("This page already shows the refreshed authorization.")
  end

  defp oauth_relink_description(%{flow_kind: "browser", status: "pending"}) do
    gettext("Authorize with OpenAI, then paste the returned callback URL to finish.")
  end

  defp oauth_relink_description(%{flow_kind: "device", status: "pending"}) do
    gettext("Finish the device authorization in your browser. This dialog updates when the account is ready.")
  end

  defp oauth_relink_description(_flow) do
    gettext("Reconnect this upstream identity with browser authorization or a device code.")
  end

  defp oauth_relink_dialog_dismiss_label(%{status: "completed"}), do: gettext("Close")
  defp oauth_relink_dialog_dismiss_label(_flow), do: gettext("Cancel")
end
