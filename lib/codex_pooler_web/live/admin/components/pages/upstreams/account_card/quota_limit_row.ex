defmodule CodexPoolerWeb.Admin.UpstreamPageComponents.AccountCard.QuotaLimitRow do
  @moduledoc false

  use CodexPoolerWeb, :html

  alias CodexPoolerWeb.Admin.UpstreamPageComponents.AccountCard.QuotaObservationsDialog

  attr :id, :string, required: true
  attr :account_label, :string, required: true
  attr :limit, :map, required: true

  @spec quota_limit_row(map()) :: Phoenix.LiveView.Rendered.t()
  def quota_limit_row(assigns) do
    ~H"""
    <div
      id={@id}
      data-role="upstream-limit-chart"
      data-evidence-state={quota_limit_evidence_state(@limit)}
      data-meter-state={quota_limit_meter_state(@limit)}
      data-measurement-pending={if measurement_pending?(@limit), do: "true", else: nil}
      class="relative grid min-w-0 gap-1.5"
    >
      <span
        :if={measurement_pending?(@limit)}
        id={pending_description_id(@id)}
        class="sr-only"
      >
        {gettext("%{label}. %{detail}", label: measurement_pending_label(@limit), detail: measurement_pending_detail(@limit))}
      </span>
      <button
        :if={Map.get(@limit, :observations, []) != []}
        id={"#{@id}-observations-open"}
        type="button"
        class={[
          "absolute -inset-x-2 -inset-y-1.5 z-10 cursor-pointer rounded border border-transparent transition-colors focus-visible:outline focus-visible:outline-2 focus-visible:outline-offset-2",
          observation_trigger_tone(@limit),
          measurement_pending?(@limit) && "cursor-help"
        ]}
        aria-label={quota_observations_trigger_label(@limit)}
        aria-describedby={observation_descriptions(@id, @limit)}
        title={observation_title(@limit)}
        aria-haspopup="dialog"
        aria-controls={"#{@id}-observations-dialog"}
        phx-click={QuotaObservationsDialog.open("#{@id}-observations-dialog")}
      ><span class="sr-only">{gettext("Show quota observations")}</span></button>
      <div class="flex min-w-0 items-center justify-between gap-3 text-xs">
        <span data-role="upstream-limit-title" class="min-w-0 truncate font-medium text-base-content">
          {@limit.label}
        </span>
        <span class={[quota_limit_percent_class(@limit), "shrink-0"]}>{@limit.percent_label}</span>
      </div>
      <div class="relative grid">
        <progress
          id={"#{@id}-progress"}
          data-role="upstream-limit-progress"
          data-evidence-state={quota_limit_evidence_state(@limit)}
          data-meter-state={quota_limit_meter_state(@limit)}
          aria-label={quota_limit_progress_label(@limit)}
          aria-describedby={if measurement_pending?(@limit), do: pending_description_id(@id)}
          class={quota_limit_progress_class(@limit)}
          value={if is_nil(@limit.percent), do: nil, else: @limit.percent_value}
          max="100"
        >
          {@limit.percent_label}
        </progress>
        <span
          :if={usage_cap_percent(@limit)}
          id={"#{@id}-usage-cap-marker"}
          data-role="usage-cap-marker"
          data-cap-percent={usage_cap_percent(@limit)}
          data-reserve-percent={100 - usage_cap_percent(@limit)}
          class="pointer-events-none absolute -inset-y-0.5 w-0.5 -translate-x-1/2 rounded-full bg-base-content"
          style={"left: #{100 - usage_cap_percent(@limit)}%"}
          role="img"
          aria-label={usage_cap_label(@limit)}
          title={usage_cap_label(@limit)}
        ></span>
      </div>
      <div
        :if={quota_limit_details?(@limit)}
        class="flex items-center justify-between gap-3 text-[11px] text-base-content/60"
      >
        <span
          :if={@limit.count_label}
          id={"#{@id}-count"}
          class="tabular-nums"
          aria-label={Map.get(@limit, :count_title)}
          title={Map.get(@limit, :count_title)}
        >
          {@limit.count_label}
        </span>
        <span :if={is_nil(@limit.count_label)} aria-hidden="true"></span>
        <span
          :if={quota_limit_reset_visible?(@limit)}
          id={"#{@id}-reset"}
          data-countdown-at={countdown_at(@limit)}
          data-countdown-state={countdown_state(@limit)}
          data-countdown-due-label={gettext("due")}
          phx-hook={countdown_hook(@limit)}
          class="inline-flex items-baseline gap-1"
          title={@limit.reset_title}
        >
          <%!-- Anchor the icon to the text baseline, not the line box: the
          box center shifts per engine, the baseline doesn't. Bottom-on-
          baseline puts the 12px icon ~2px high of the glyph ink center. --%>
          <.icon name="hero-clock" class="size-3 translate-y-0.5" />
          <span data-role="relative-countdown-value">{Map.get(@limit, :reset_countdown_label, @limit.reset_label)}</span>
        </span>
      </div>
      <%!-- After a reset the bar keeps the last verified value until a usage report confirms the new cycle. The card states
      that only to assistive technology; the quota observations dialog shows it next to each source. --%>
      <div :if={context = Map.get(@limit, :saved_reset_context)} class="sr-only">
        <span data-role="last-verified-quota">{context.label}</span>
        <span :if={context.candidate?} data-role="unconfirmed-quota-report">{context.candidate_label}</span>
      </div>
    </div>
    <QuotaObservationsDialog.dialog
      :if={Map.get(@limit, :observations, []) != []}
      id={"#{@id}-observations-dialog"}
      account_label={@account_label}
      limit={@limit}
    />
    """
  end

  defp usage_cap_percent(%{usage_cap_percent: cap}) when is_integer(cap) and cap in 1..99, do: cap
  defp usage_cap_percent(_limit), do: nil

  defp usage_cap_label(limit), do: gettext("Stop at %{percent}% remaining", percent: 100 - usage_cap_percent(limit))

  defp countdown_at(%{reset_semantics: :anchored, reset_at: %DateTime{} = reset_at}),
    do: DateTime.to_iso8601(reset_at)

  defp countdown_at(_limit), do: nil

  defp countdown_state(%{reset_semantics: :anchored}), do: "running"
  defp countdown_state(%{reset_semantics: :floating}), do: "waiting"
  defp countdown_state(_limit), do: "unknown"

  defp countdown_hook(%{reset_semantics: :anchored, reset_at: %DateTime{}}),
    do: "RelativeCountdown"

  defp countdown_hook(_limit), do: nil

  defp quota_limit_details?(limit) do
    count_label = Map.get(limit, :count_label)

    reset_label =
      if quota_limit_reset_visible?(limit), do: Map.get(limit, :reset_label), else: nil

    present_string?(count_label) or present_string?(reset_label)
  end

  defp quota_limit_reset_visible?(%{reset_display_state: state})
       when state in [:absent, :unconfirmed],
       do: false

  defp quota_limit_reset_visible?(limit), do: present_string?(Map.get(limit, :reset_label))

  defp present_string?(value) when is_binary(value), do: String.trim(value) != ""
  defp present_string?(_value), do: false

  defp quota_limit_percent_class(%{percent: %Decimal{} = percent} = limit) do
    if measurement_pending?(limit) do
      "tabular-nums font-medium text-base-content underline decoration-warning decoration-dotted underline-offset-4"
    else
      cond do
        Decimal.compare(percent, Decimal.new(70)) != :lt ->
          "tabular-nums font-medium text-success"

        Decimal.compare(percent, Decimal.new(30)) != :lt ->
          "tabular-nums font-medium text-warning"

        true ->
          "tabular-nums font-medium text-error"
      end
    end
  end

  defp quota_limit_percent_class(_limit), do: "tabular-nums font-medium text-base-content/50"

  defp observation_trigger_tone(%{percent: %Decimal{} = percent} = limit) do
    if measurement_pending?(limit) do
      "hover:border-warning/25 hover:bg-warning/5 focus-visible:outline-warning"
    else
      cond do
        Decimal.compare(percent, Decimal.new(70)) != :lt ->
          "hover:border-success/25 hover:bg-success/5 focus-visible:outline-success"

        Decimal.compare(percent, Decimal.new(30)) != :lt ->
          "hover:border-warning/25 hover:bg-warning/5 focus-visible:outline-warning"

        true ->
          "hover:border-error/25 hover:bg-error/5 focus-visible:outline-error"
      end
    end
  end

  defp observation_trigger_tone(_limit),
    do: "hover:border-base-content/25 hover:bg-base-content/5 focus-visible:outline-base-content"

  defp quota_limit_progress_class(%{percent: %Decimal{} = percent} = limit) do
    tone_class =
      if measurement_pending?(limit) do
        "progress-warning"
      else
        cond do
          Decimal.compare(percent, Decimal.new(70)) != :lt -> "progress-success"
          Decimal.compare(percent, Decimal.new(30)) != :lt -> "progress-warning"
          true -> "progress-error"
        end
      end

    "progress admin-live-progress #{tone_class} h-1.5 w-full"
  end

  defp quota_limit_progress_class(_limit),
    do: "progress admin-live-progress admin-static-unknown-progress progress-neutral h-1.5 w-full"

  defp quota_limit_progress_label(limit) do
    cond do
      measurement_pending?(limit) ->
        gettext("%{label} remaining %{percent}; %{detail}", label: limit.label, percent: limit.percent_label, detail: measurement_pending_detail(limit))

      Map.get(limit, :key) in [:primary_5h, :primary_30d, :weekly] ->
        gettext("%{label} included Codex quota remaining %{percent}", label: limit.label, percent: limit.percent_label)

      true ->
        gettext("%{label} remaining %{percent}", label: limit.label, percent: limit.percent_label)
    end
  end

  defp quota_limit_evidence_state(%{evidence_state: state})
       when state in [:fresh, :stale, :unknown],
       do: Atom.to_string(state)

  defp quota_limit_evidence_state(%{evidence_state: state})
       when state in ["fresh", "stale", "unknown"],
       do: state

  defp quota_limit_evidence_state(_limit), do: "fresh"

  defp quota_limit_meter_state(%{meter_state: state})
       when state in [:current, :historical, :historical_exhausted, :unknown],
       do: Atom.to_string(state)

  defp quota_limit_meter_state(%{meter_state: state})
       when state in ["current", "historical", "historical_exhausted", "unknown"],
       do: state

  defp quota_limit_meter_state(_limit), do: "current"

  defp measurement_pending?(%{measurement_pending?: true}), do: true
  defp measurement_pending?(_limit), do: false

  defp measurement_pending_label(limit), do: Map.get(limit, :measurement_pending_label)

  defp measurement_pending_detail(limit),
    do: Map.get(limit, :measurement_pending_detail)

  defp pending_description_id(id), do: "#{id}-pending-description"

  defp quota_observations_trigger_label(limit) do
    if measurement_pending?(limit) do
      gettext("Show %{label} quota observations; %{percent} remaining; %{detail}", label: limit.label, percent: limit.percent_label, detail: measurement_pending_detail(limit))
    else
      gettext("Show %{label} quota observations", label: limit.label)
    end
  end

  # The observations button is the pointer target over the entire quota row.
  defp observation_title(limit) do
    join_details([
      if(measurement_pending?(limit), do: measurement_pending_detail(limit)),
      if(usage_cap_percent(limit), do: usage_cap_label(limit))
    ])
  end

  defp observation_descriptions(id, limit) do
    join_details([
      if(measurement_pending?(limit), do: pending_description_id(id)),
      if(usage_cap_percent(limit), do: "#{id}-usage-cap-marker")
    ])
  end

  defp join_details(values) do
    case Enum.reject(values, &is_nil/1) do
      [] -> nil
      present -> Enum.join(present, " ")
    end
  end
end
