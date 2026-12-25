defmodule CodexPoolerWeb.Admin.PoolModelServingComponents do
  @moduledoc """
  Edit-only Pool model serving controls and catalog state presentation.
  """

  use CodexPoolerWeb, :html

  alias CodexPooler.Catalog.ModelInfo
  alias CodexPoolerWeb.Admin.Components, as: AdminComponents

  defp mode_options do
    [
      {:auto, gettext("Auto"), gettext("Recommended. Follow the capability discovered from current upstreams.")},
      {:lite, "Lite", gettext("Always use the lighter Responses serving path for this model.")},
      {:full, "Full", gettext("Force ordinary Responses when the selected upstream supports it.")}
    ]
  end

  attr :projection, :any, default: nil

  attr :status, :atom,
    default: :idle,
    values: [:idle, :loading, :ready, :empty, :error, :stale, :syncing]

  attr :dirty?, :boolean, default: false
  attr :sync_pending?, :boolean, default: false

  @spec model_serving_panel(map()) :: Phoenix.LiveView.Rendered.t()
  def model_serving_panel(assigns) do
    assigns =
      assigns
      |> assign(:html_form, to_form(%{}, as: :pool_model_serving))
      |> assign(:mode_options, mode_options())
      |> assign(:summary, assigns.projection && serving_summary(assigns.projection.rows))

    ~H"""
    <section
      id="pool-model-serving-panel"
      data-state={@status}
      aria-busy={to_string(@status in [:idle, :loading])}
      class="grid min-w-0 gap-4"
    >
      <h3 id="pool-model-serving-title" class="sr-only">{gettext("Model serving modes")}</h3>

      <AdminComponents.extended_notice
        :if={@status in [:idle, :loading]}
        id="pool-model-serving-state-loading"
        icon="hero-arrow-path"
        loading?={true}
        title={gettext("Loading model modes")}
        description={gettext("Reading the latest saved modes and routable model catalog.")}
      />

      <p
        :if={@status == :ready}
        id="pool-model-serving-state-ready"
        role="status"
        aria-live="polite"
        class="sr-only"
      >
        {gettext("Model serving modes loaded.")}
      </p>

      <AdminComponents.extended_notice
        :if={@status == :error}
        id="pool-model-serving-state-error"
        icon="hero-exclamation-triangle"
        tone={:error}
        role="alert"
        title={gettext("Model catalog needs attention")}
        description={gettext("The latest catalog state could not be confirmed. Saved choices remain available when present, and invalid changes are never applied.")}
      />

      <AdminComponents.extended_notice
        :if={@status == :syncing}
        id="pool-model-serving-state-syncing"
        icon="hero-arrow-path"
        role="status"
        title={gettext("Model sync is running")}
        description={gettext("Until it finishes, the list shows the models of the last finished sync.")}
      />

      <AdminComponents.extended_notice
        :if={@status == :stale}
        id="pool-model-serving-state-stale"
        icon="hero-exclamation-triangle"
        tone={:warning}
        role="status"
        title={gettext("Model catalog may be stale")}
        description={stale_description(@sync_pending?)}
      />

      <AdminComponents.guidance_notice
        :if={@status not in [:idle, :loading]}
        id="pool-model-serving-guidance"
        title={gettext("Choose Auto unless an upstream requires an override")}
        description={gettext("Full is an advanced provider-dependent override using ordinary Responses; upstream compatibility can change or reject it. Pooler never silently downgrades Full — switch a model back to Auto or Lite to change its configured mode.")}
      />

      <div
        :if={@status == :empty}
        id="pool-model-serving-state-empty-announcement"
        role="status"
        aria-live="polite"
      >
        <AdminComponents.empty_state
          id="pool-model-serving-state-empty"
          icon="hero-cube-transparent"
          title={gettext("No routable models")}
          description={gettext("This Pool has no routable catalog models or retained model overrides yet. Run model sync after assigning an active upstream.")}
        />
      </div>

      <.form
        :if={@projection}
        id="pool-model-serving-form"
        for={@html_form}
        phx-change="validate_pool_model_serving"
        phx-submit="save_pool_model_serving"
        phx-hook="ModelServingTools"
        aria-labelledby="pool-model-serving-title"
        autocomplete="off"
        class="grid min-w-0 gap-3"
      >
        <input
          id="pool-model-serving-revision"
          type="hidden"
          name={@projection.revision_name}
          value={@projection.revision}
        />

        <div
          id="pool-model-serving-summary"
          class="flex min-w-0 flex-wrap items-center justify-between gap-x-5 gap-y-2 rounded-box border border-base-300 bg-base-200/40 px-3 py-2"
        >
          <dl class="flex min-w-0 flex-wrap items-baseline gap-x-5 gap-y-1">
            <div class="flex items-baseline gap-1.5">
              <dt class="text-[0.6rem] font-bold uppercase tracking-wide text-base-content/50">
                {gettext("Configured")}
              </dt>
              <dd class="text-xs font-medium tabular-nums text-base-content/80">
                {@summary.configured}
              </dd>
            </div>
            <div class="flex items-baseline gap-1.5">
              <dt class="text-[0.6rem] font-bold uppercase tracking-wide text-base-content/50">
                {gettext("Catalog")}
              </dt>
              <dd class="text-xs font-medium tabular-nums text-base-content/80">
                {@summary.catalog}
              </dd>
            </div>
            <div class="flex items-baseline gap-1.5">
              <dt class="text-[0.6rem] font-bold uppercase tracking-wide text-base-content/50">
                {gettext("Effective (available)")}
              </dt>
              <dd class="text-xs font-medium tabular-nums text-base-content/80">
                {@summary.effective}
              </dd>
            </div>
          </dl>
          <button
            id="pool-model-serving-set-all-auto"
            type="button"
            data-role="model-serving-set-all-auto"
            class="btn btn-outline btn-primary btn-xs"
          >
            {gettext("Set all to Auto")}
          </button>
        </div>

        <div class="grid min-w-0 overflow-hidden rounded-box border border-base-300">
          <div class="hidden items-center gap-x-4 border-b border-base-300 px-3 py-1.5 text-[0.6rem] font-bold uppercase tracking-wide text-base-content/50 sm:grid sm:grid-cols-[minmax(0,1fr)_11.5rem_8.75rem]">
            <span>{gettext("Model")}</span>
            <span class="text-center">{gettext("Configured mode")}</span>
            <span class="text-right">{gettext("Effective")}</span>
          </div>

          <fieldset
            :for={row <- @projection.rows}
            id={row.dom_id}
            data-role="pool-model-serving-row"
            data-availability={availability(row)}
            aria-describedby={row_described_by(row)}
            class={row_class(row)}
          >
            <legend class="sr-only">{row.labels.fieldset} — {row.display_name}</legend>
            <input type="hidden" name={row.identifier_name} value={row.exposed_model_id} />

            <div class="col-start-1 row-start-1 min-w-0 sm:col-auto sm:row-auto">
              <div class="flex min-w-0 flex-wrap items-center gap-2">
                <p class={[
                  "text-[13px] font-semibold leading-tight",
                  (row.available? && "text-base-content") || "text-base-content/60"
                ]}>
                  {row.display_name}
                </p>
                <AdminComponents.model_info_popover
                  :if={ModelInfo.present?(row.model_info)}
                  id={"#{row.dom_id}-model-info"}
                  model_id={row.exposed_model_id}
                  info={row.model_info}
                />
                <span
                  :if={!row.available?}
                  class="rounded border border-warning/40 bg-warning/10 px-1 py-px text-[0.56rem] font-bold uppercase tracking-wide text-warning"
                >
                  {gettext("unavailable")}
                </span>
              </div>
              <p class={[
                "break-all text-[10.5px] font-normal leading-[1.3] tracking-[0.015em] text-base-content/50",
                !row.available? && "line-through decoration-base-content/40"
              ]}>
                {row.exposed_model_id}
              </p>
            </div>

            <div class={[
              "admin-segmented col-start-2 row-start-1 row-span-2 grid grid-cols-3 self-center overflow-hidden rounded-field border border-base-300 bg-base-100",
              "sm:col-auto sm:row-auto sm:row-span-1",
              !row.available? && "opacity-60"
            ]}>
              <label
                :for={{mode, label, description} <- @mode_options}
                title={description}
                class="cursor-pointer border-l border-base-300 px-2 py-1.5 text-center text-xs font-semibold text-base-content/70 transition-colors first:border-l-0 hover:bg-base-200 has-[:checked]:bg-primary has-[:checked]:text-primary-content has-[:focus-visible]:outline has-[:focus-visible]:outline-2 has-[:focus-visible]:-outline-offset-2 has-[:focus-visible]:outline-primary"
              >
                <input
                  id={Map.fetch!(row.input_ids, mode)}
                  type="radio"
                  class="sr-only"
                  name={row.mode_name}
                  value={Atom.to_string(mode)}
                  checked={row.configured_mode == Atom.to_string(mode)}
                />
                {label}
              </label>
            </div>

            <div class="col-start-1 row-start-2 flex min-w-0 justify-start sm:col-auto sm:row-auto sm:justify-end">
              <span
                id={"#{row.dom_id}-effective"}
                data-role="pool-model-serving-effective"
                data-effective-mode={row.effective_badge.mode}
                class="inline-flex items-baseline gap-1 whitespace-nowrap"
              >
                <span class="text-[0.6rem] font-semibold uppercase tracking-wide text-base-content/45">
                  {effective_pill_prefix(row)}
                </span>
                <span class={effective_mode_class(row)}>{effective_pill_text(row)}</span>
              </span>
            </div>

            <div
              :if={row.warning}
              id={"#{row.dom_id}-availability-warning"}
              role="status"
              class="col-span-full flex min-w-0 items-start gap-1.5 text-xs leading-5 text-warning"
            >
              <.icon name="hero-exclamation-triangle" class="mt-0.5 size-3.5 shrink-0" />
              <span>
                <strong>{availability_warning_label(row)}</strong> {row.warning}.
              </span>
            </div>
          </fieldset>
        </div>
      </.form>
    </section>
    """
  end

  defp availability(%{available?: true}), do: "available"
  defp availability(_row), do: "saved-unavailable"

  defp row_described_by(%{warning: nil, dom_id: dom_id}), do: "#{dom_id}-effective"

  defp row_described_by(%{dom_id: dom_id}),
    do: "#{dom_id}-effective #{dom_id}-availability-warning"

  # Three bands stacked (identity, control, effective) cost 157px a row, and ten
  # of them made this step five screens of scrolling on a phone. Below `sm` the
  # row is two columns instead: identity and effective share the left one, the
  # mode control takes the right and spans both of its rows. The children are
  # placed explicitly because the effective badge is a sibling in source order -
  # it has to land under the name rather than after the control.
  defp row_class(row) do
    [
      "grid min-w-0 grid-cols-[minmax(0,1fr)_9.5rem] items-center gap-x-3 gap-y-1 border-b border-base-300/70 px-3 py-2.5 last:border-b-0 sm:grid-cols-[minmax(0,1fr)_11.5rem_8.75rem] sm:gap-x-4 sm:gap-y-2",
      (row.available? && "bg-base-200 even:bg-base-200/55") || "bg-base-content/3"
    ]
  end

  defp serving_summary(rows) do
    configured = Enum.frequencies_by(rows, & &1.configured_mode)
    available = Enum.count(rows, & &1.available?)
    unavailable = length(rows) - available

    effective =
      rows
      |> Enum.filter(& &1.available?)
      |> Enum.frequencies_by(& &1.effective_badge.mode)

    %{
      configured: gettext("%{auto} Auto · %{lite} Lite · %{full} Full", auto: Map.get(configured, "auto", 0), lite: Map.get(configured, "lite", 0), full: Map.get(configured, "full", 0)),
      catalog: gettext("%{available} · %{unavailable}", available: ngettext("%{count} available", "%{count} available", available), unavailable: ngettext("%{count} unavailable", "%{count} unavailable", unavailable)),
      effective: gettext("%{full} Full · %{lite} Lite", full: Map.get(effective, "full", 0), lite: Map.get(effective, "lite", 0))
    }
  end

  defp effective_pill_prefix(%{available?: false, effective_badge: %{mode: "removed"}}),
    do: gettext("removed")

  defp effective_pill_prefix(%{available?: false}), do: gettext("retained")
  defp effective_pill_prefix(%{source: "override"}), do: gettext("forced")
  defp effective_pill_prefix(_row), do: gettext("resolves")

  defp effective_pill_text(%{effective_badge: %{mode: "removed"}}), do: "—"
  defp effective_pill_text(%{effective_badge: %{mode: mode}}), do: String.capitalize(mode)

  defp effective_mode_class(%{available?: false}), do: "text-xs font-bold text-base-content/45"

  defp effective_mode_class(%{effective_badge: %{mode: "lite"}}),
    do: "text-xs font-bold text-info"

  defp effective_mode_class(_row), do: "text-xs font-bold text-base-content/75"

  defp availability_warning_label(%{configured_mode: "auto"}),
    do: gettext("Selecting Auto removes this saved override when you save.")

  defp availability_warning_label(_row), do: gettext("Saved setting retained.")

  defp stale_description(true) do
    gettext("The catalog or saved modes changed while you were editing. Your unsaved choices are preserved; retry Save model modes to apply them to the latest saved revision. Reopen after saving to include newly synced models.")
  end

  defp stale_description(false) do
    gettext("Catalog evidence is older than the expected refresh window. You can review and save existing choices; revision checks reject conflicting updates.")
  end
end
