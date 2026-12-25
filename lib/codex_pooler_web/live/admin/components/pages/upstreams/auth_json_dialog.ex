defmodule CodexPoolerWeb.Admin.UpstreamPageComponents.AuthJsonDialog do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.Components, as: AdminComponents

  @auth_json_docs_url "https://www.codex-pooler.com/docs/operators/upstreams/#import-authjson"

  attr :auth_json_form, :any, required: true
  attr :importing_auth_json, :boolean, required: true
  attr :pool_options, :list, required: true
  attr :upload, :map, required: true
  attr :upload_limit_label, :string, required: true
  attr :replaced_account_label, :string, default: nil, doc: "names the one account whose credentials the dialog replaces"

  @spec auth_json_import_dialog(map()) :: Phoenix.LiveView.Rendered.t()
  def auth_json_import_dialog(assigns) do
    assigns =
      assign(assigns,
        auth_json_docs_url: @auth_json_docs_url,
        action_label: if(assigns.replaced_account_label, do: gettext("Replace auth.json"), else: gettext("Import auth.json"))
      )

    ~H"""
    <dialog
      :if={@importing_auth_json}
      id="auth-json-import-dialog"
      class="modal modal-bottom overflow-x-hidden sm:modal-middle"
      open
    >
      <div class="modal-box sm:max-w-5xl border border-base-300 bg-base-100 p-0 shadow-2xl">
        <div class="border-b border-base-300 px-5 py-4 sm:px-6 sm:py-5">
          <p class="break-words text-sm font-semibold uppercase tracking-wide text-primary">
            {if @replaced_account_label, do: gettext("Upstream account · %{label}", label: @replaced_account_label), else: gettext("Upstream credentials")}
          </p>
          <h2 class="mt-1 text-2xl font-bold text-base-content">{@action_label}</h2>
          <p class="mt-2 w-full text-sm leading-6 text-base-content/70">
            {gettext("Import a Codex CLI or Codex Desktop auth.json into encrypted upstream storage.")}
          </p>
        </div>

        <.form
          id="auth-json-import-form"
          for={@auth_json_form}
          phx-change="validate_auth_json_import"
          phx-submit="import_auth_json"
          autocomplete="off"
          class="grid gap-5 p-5 sm:p-6"
        >
          <.input
            field={@auth_json_form[:pool_id]}
            type="select"
            label={gettext("Target Pool")}
            options={@pool_options}
            prompt={if match?([_, _ | _], @pool_options), do: gettext("Select Pool")}
            required
          />

          <div
            :if={auth_json_form_error_messages(@auth_json_form) != []}
            id="auth-json-import-errors"
            class="rounded-box border border-error/30 bg-error/10 p-3 text-sm text-error"
          >
            <p :for={message <- auth_json_form_error_messages(@auth_json_form)}>{message}</p>
          </div>

          <div class="grid items-stretch gap-4 lg:grid-cols-2">
            <section
              id="auth-json-import-paste-panel"
              class="grid gap-3 rounded-box border border-base-300 bg-base-100 p-4"
            >
              <div>
                <h3 class="font-semibold text-base-content">{gettext("Paste contents")}</h3>
                <p class="mt-1 text-sm leading-6 text-base-content/65">
                  {gettext("Use this when the file is already open.")}
                </p>
              </div>
              <.input
                field={@auth_json_form[:content]}
                type="textarea"
                label={gettext("File contents")}
                placeholder={gettext("Paste auth.json contents")}
                value=""
              />
            </section>

            <section
              id="auth-json-import-file-dropzone"
              phx-drop-target={@upload.ref}
              class="grid gap-3 rounded-box border border-dashed border-base-300 bg-base-200/40 p-4"
            >
              <div class="grid h-full min-h-40 place-items-center gap-3 rounded-box bg-base-100 p-5 text-center">
                <.icon name="hero-document-arrow-up" class="size-7 text-base-content/45" />
                <div class="grid gap-0.5">
                  <h3 class="font-semibold text-base-content">{gettext("Drop auth.json")}</h3>
                  <p class="text-sm leading-6 text-base-content/65">
                    {gettext("Upload auth.json up to %{limit}.", limit: @upload_limit_label)}
                  </p>
                </div>
                <label for={@upload.ref} class="btn btn-neutral btn-sm cursor-pointer gap-2">
                  <.icon name="hero-folder-open" class="size-4" />
                  <span>{gettext("Choose file")}</span>
                </label>
                <span id="auth-json-import-file-input" class="sr-only">
                  <.live_file_input upload={@upload} />
                </span>
              </div>

              <div class="grid gap-3">
                <article
                  :for={entry <- @upload.entries}
                  id={"auth-json-import-upload-#{entry.ref}"}
                  class="rounded-box border border-base-300 bg-base-100 p-3"
                >
                  <div class="flex items-center justify-between gap-3">
                    <div class="min-w-0">
                      <p class="font-semibold text-base-content">{gettext("auth.json selected")}</p>
                      <p class="text-xs text-base-content/60">{gettext("%{progress}% uploaded", progress: entry.progress)}</p>
                    </div>
                    <button
                      id={"auth-json-import-upload-cancel-#{entry.ref}"}
                      type="button"
                      class="btn btn-ghost btn-sm btn-square"
                      phx-click="cancel_auth_json_upload"
                      phx-value-ref={entry.ref}
                      aria-label={gettext("Remove selected auth.json file")}
                    >
                      <.icon name="hero-x-mark" class="size-4" />
                    </button>
                  </div>
                  <progress
                    class="progress progress-primary mt-3 h-1.5 w-full"
                    value={entry.progress}
                    max="100"
                  >
                    {entry.progress}%
                  </progress>
                  <p
                    :for={message <- auth_json_upload_error_messages(@upload, entry)}
                    class="mt-2 text-xs text-error"
                  >
                    {message}
                  </p>
                </article>

                <p
                  :for={message <- auth_json_upload_error_messages(@upload)}
                  class="rounded-box border border-error/30 bg-error/10 p-3 text-sm text-error"
                >
                  {message}
                </p>
              </div>
            </section>
          </div>
        </.form>

        <AdminComponents.dialog_footer
          id="auth-json-import-dialog-footer"
          docs_url={@auth_json_docs_url}
        >
          <:actions>
            <AdminComponents.action_button
              id="auth-json-import-cancel"
              label={gettext("Cancel")}
              variant={:ghost}
              phx-click="cancel_import_auth_json"
            />
            <AdminComponents.action_button
              id="auth-json-import-submit"
              icon="hero-document-arrow-up"
              label={@action_label}
              type="submit"
              form="auth-json-import-form"
              variant={:primary}
            />
          </:actions>
        </AdminComponents.dialog_footer>
      </div>
      <form method="dialog" class="modal-backdrop">
        <button type="button" phx-click="cancel_import_auth_json">{gettext("close")}</button>
      </form>
    </dialog>
    """
  end

  defp auth_json_form_error_messages(form) do
    form.errors
    |> Enum.map(fn
      {_field, {message, opts}} -> translate_error({message, opts})
      {_field, message} when is_binary(message) -> message
    end)
    |> Enum.uniq()
  end

  defp auth_json_upload_error_messages(upload) do
    upload
    |> Phoenix.Component.upload_errors()
    |> Enum.map(&auth_json_upload_error_message/1)
  end

  defp auth_json_upload_error_messages(upload, entry) do
    upload
    |> Phoenix.Component.upload_errors(entry)
    |> Enum.map(&auth_json_upload_error_message/1)
  end

  defp auth_json_upload_error_message(:too_large), do: gettext("File must be 64 KB or smaller")
  defp auth_json_upload_error_message(:too_many_files), do: gettext("Upload one auth.json file")
  defp auth_json_upload_error_message(:not_accepted), do: gettext("Upload auth.json as a .json file")
  defp auth_json_upload_error_message(_error), do: gettext("Uploaded file is invalid")
end
