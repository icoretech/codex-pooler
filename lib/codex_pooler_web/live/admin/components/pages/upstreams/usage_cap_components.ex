defmodule CodexPoolerWeb.Admin.UpstreamPageComponents.UsageCapComponents do
  @moduledoc false

  use CodexPoolerWeb, :html

  attr :form, Phoenix.HTML.Form, required: true
  attr :change_event, :string, default: "validate_usage_cap_policy"
  attr :submit_event, :string, default: "save_usage_cap_policy"
  attr :disabled, :boolean, default: false

  @spec usage_cap_policy_form(map()) :: Phoenix.LiveView.Rendered.t()
  def usage_cap_policy_form(assigns) do
    ~H"""
    <.form
      id="usage-cap-policy-form"
      for={@form}
      phx-change={@change_event}
      phx-submit={@submit_event}
      autocomplete="off"
      class="grid gap-5"
    >
      <p class="text-sm leading-5 text-base-content/80" id="usage-cap-policy-help">
        {gettext("Choose how much quota to keep for yourself. All Pools stop sending new work when either window reaches its reserve.")}
      </p>
      <.reserve
        id="usage-cap-five-hour-percent"
        label={gettext("5-hour reserve")}
        field={@form[:five_hour_reserve_percent]}
        disabled={@disabled}
      />
      <.reserve
        id="usage-cap-percent"
        label={gettext("Weekly or 30-day reserve")}
        field={@form[:reserve_percent]}
        disabled={@disabled}
      />
      <div class="grid gap-1 border-t border-base-300 pt-3 text-xs leading-5 text-base-content/70">
        <p id="usage-cap-policy-running-help">{gettext("A running turn can finish and use part of the reserve. Set a slider to 0% to turn off that reserve.")}</p>
        <p id="usage-cap-policy-redemption-help">{gettext("Accounts held by a cap are skipped for automatic saved resets.")}</p>
      </div>
    </.form>
    """
  end

  attr :id, :string, required: true
  attr :label, :string, required: true
  attr :field, Phoenix.HTML.FormField, required: true
  attr :disabled, :boolean, required: true

  defp reserve(assigns) do
    field = assigns.field

    errors =
      if field.form.action == :submit or Phoenix.Component.used_input?(field),
        do: Enum.map(field.errors, &translate_error/1),
        else: []

    value = Ecto.Changeset.get_field(field.form.source, field.field, 0)
    assigns = assigns |> assign(:errors, errors) |> assign(:value, value) |> assign(:off, gettext("Off"))

    ~H"""
    <div id={@id <> "-control"} phx-hook="QuotaReserve" data-off={@off} class="grid gap-2">
      <div class="flex items-center justify-between gap-3 text-sm font-semibold">
        <label for={@id}>{@label}</label>
        <output for={@id} class="shrink-0 font-mono text-base tabular-nums">
          {if @value == 0, do: @off, else: "#{@value}%"}
        </output>
      </div>
      <input
        id={@id}
        type="range"
        name={@field.name}
        value={@value}
        min="0"
        max="99"
        step="1"
        phx-debounce="150"
        disabled={@disabled}
        class="range range-sm range-success w-full focus-visible:outline-2 focus-visible:outline-offset-4 focus-visible:outline-primary"
        aria-describedby={Enum.join(["usage-cap-policy-help", "usage-cap-policy-running-help", "usage-cap-policy-redemption-help" | if(@errors == [], do: [], else: ["#{@id}-errors"])], " ")}
        aria-invalid={if @errors != [], do: "true", else: nil}
      />
      <div :if={@errors != []} id={@id <> "-errors"} role="alert" class="grid gap-1 text-sm text-error">
        <p :for={error <- @errors}>{error}</p>
      </div>
    </div>
    """
  end

  attr :id, :string, required: true
  attr :account, :map, required: true

  @spec usage_cap_warnings(map()) :: Phoenix.LiveView.Rendered.t()
  def usage_cap_warnings(assigns) do
    ~H"""
    <p :if={Map.get(@account, :five_hour_usage_cap_unmeasurable?, false)} id={@id <> "-five-hour-usage-cap-unmeasurable"} data-role="usage-cap-unmeasurable" class="text-xs leading-5 text-warning">
      {gettext("The %{percent}% reserve is inactive until a 5-hour quota reading is available.", percent: 100 - @account.five_hour_usage_cap_percent)}
    </p>
    <p :if={Map.get(@account, :usage_cap_unmeasurable?, false)} id={@id <> "-usage-cap-unmeasurable"} data-role="usage-cap-unmeasurable" class="text-xs leading-5 text-warning">
      {gettext("The %{percent}% reserve is inactive until a weekly or 30-day quota reading is available.", percent: 100 - @account.usage_cap_percent)}
    </p>
    """
  end
end
