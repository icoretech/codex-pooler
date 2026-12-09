defmodule CodexPooler.Upstreams.Quota.Windows.PinnedCreditReset do
  @moduledoc """
  Binds an exhausted account window's canonical reset to the actual credit
  receipt accepted by the window writer. Separate provider endpoints in one
  poll share a clock, and a rejected window can still advance its sync clock.
  """

  alias CodexPooler.Quotas.{CapacityFacts, Evidence}
  alias CodexPooler.Upstreams.Quota.{AccountQuotaWindow, CapacityFactsStore}

  @key "__pinned_credit_reset_v1"

  # Only the selected window survives the independent endpoint reduction. This
  # transient atom key identifies its parsed receipt and never enters storage.
  @spec bind_receipt([Evidence.t()], CapacityFacts.t()) :: [Evidence.t()]
  def bind_receipt(windows, facts) do
    Enum.map(windows, fn
      %Evidence{quota_scope: "account"} = window -> put_in(window.metadata[:usage_receipt_source], facts.source_kind)
      window -> window
    end)
  end

  @spec clear_input(map()) :: map()
  def clear_input(metadata), do: Map.drop(metadata, [:usage_receipt_source, "usage_receipt_source", :__pinned_credit_reset_v1, @key])

  # Both ordinary merges can adopt a positive credit receipt: sub-unit
  # balances round to zero for legacy window capacity and use :same_cycle.
  # The separate reanchor/candidate branches never authorize a pin.
  @spec record(map(), AccountQuotaWindow.t(), Evidence.t(), pos_integer()) :: map()
  def record(%{credit_receipt: %CapacityFacts{} = facts} = attrs, existing, evidence, reanchor_seconds) do
    pinned_by = DateTime.diff(attrs.reset_at, evidence.reset_at, :microsecond)

    marker = binding(facts, evidence, attrs.reset_at)

    if existing.source == "codex_usage_api" and existing.metadata["credential_epoch"] == facts.credential_epoch and
         pinned_by in 1..(reanchor_seconds * 1_000_000) and current_or_replayed?(evidence.observed_at, existing, marker) do
      put_in(attrs.metadata[@key], marker)
    else
      Map.update!(attrs, :metadata, &Map.delete(&1, @key))
    end
  end

  def record(attrs, _existing, _evidence, _reanchor_seconds), do: Map.update!(attrs, :metadata, &Map.delete(&1, @key))

  defp current_or_replayed?(observed_at, existing, marker) do
    case DateTime.compare(observed_at, existing.observed_at) do
      :gt -> true
      :eq -> existing.metadata[@key] == marker
      :lt -> false
    end
  end

  # CapacityFactsStore ignores strictly older grants. Preserve the matching
  # window clock as well when the ordinary capacity merge would move it back.
  @spec older_than_pin?(map(), AccountQuotaWindow.t()) :: boolean()
  def older_than_pin?(%{credit_receipt: facts}, %AccountQuotaWindow{source: "codex_usage_api", metadata: %{@key => %{"provider_reset" => raw} = marker, "credential_epoch" => epoch}} = existing)
      when facts.credential_epoch == epoch and is_integer(raw) do
    with :lt <- DateTime.compare(facts.observed_at, existing.observed_at),
         {:ok, reset} <- DateTime.from_unix(raw, :microsecond) do
      marker == binding(%{facts | observed_at: existing.observed_at}, %{existing | reset_at: reset}, existing.reset_at)
    else
      _unmatched -> false
    end
  end

  def older_than_pin?(_attrs, _existing), do: false

  # Only the three recognized usage endpoints can supply this provenance.
  # The grant travels through the merge as a transient attribute.
  @spec prepare(map(), Evidence.t(), map(), DateTime.t()) :: map()
  def prepare(attrs, evidence, %{credential_epoch: epoch, receipt_capacity: {%CapacityFacts{} = facts, _observations}}, now) do
    if finite_credit_grant?(facts) and CapacityFactsStore.fresh?(facts, epoch, now) and
         current_receipt_window?(evidence, facts, now) do
      Map.put(attrs, :credit_receipt, facts)
    else
      attrs
    end
  end

  def prepare(attrs, _evidence, _context, _now), do: attrs

  defp current_receipt_window?(
         %Evidence{
           quota_key: "account",
           quota_scope: "account",
           quota_family: "account",
           model: nil,
           upstream_model: nil,
           source: "codex_usage_api",
           source_precision: precision,
           metadata: %{"credential_epoch" => epoch, usage_receipt_source: source},
           used_percent: %Decimal{} = percent,
           reset_at: %DateTime{} = reset
         } = window,
         %CapacityFacts{source_kind: source, credential_epoch: epoch} = facts,
         now
       )
       when precision in ["observed", "authoritative"] and source in [:wham_usage, :api_codex_usage, :codex_usage] do
    Decimal.equal?(percent, 100) and DateTime.compare(reset, now) == :gt and
      DateTime.compare(window.observed_at, facts.observed_at) == :eq and
      Enum.any?(facts.account_windows, &matches_descriptor?(&1, window))
  end

  defp current_receipt_window?(_window, _facts, _now), do: false

  @spec matches?(AccountQuotaWindow.t(), CapacityFacts.account_window(), CapacityFacts.t(), DateTime.t()) :: boolean()
  def matches?(%AccountQuotaWindow{quota_key: "account", quota_scope: "account", quota_family: "account", source: "codex_usage_api", model: nil, upstream_model: nil} = window, %{used_percent: "100"} = descriptor, facts, as_of) do
    finite_credit_grant?(facts) and DateTime.compare(descriptor.reset_at, as_of) == :gt and
      DateTime.compare(descriptor.reset_at, window.reset_at) == :lt and
      window.metadata[@key] == binding(facts, descriptor, window.reset_at)
  end

  def matches?(_window, _descriptor, _facts, _as_of), do: false

  defp finite_credit_grant?(%CapacityFacts{credit_permission: :available, included_permission: :exhausted, denial_category: :included_limit, has_credits: true, unlimited: false} = facts), do: CapacityFacts.positive_balance?(facts)
  defp finite_credit_grant?(_facts), do: false

  defp matches_descriptor?(%{window_kind: kind, window_minutes: minutes, used_percent: "100", reset_at: at}, %{window_kind: kind, window_minutes: minutes, reset_at: reset}), do: DateTime.compare(at, reset) == :eq
  defp matches_descriptor?(_descriptor, _evidence), do: false

  defp binding(facts, descriptor, canonical_reset) do
    %{
      "credential_epoch" => facts.credential_epoch,
      "observed_at" => DateTime.to_unix(facts.observed_at, :microsecond),
      "source" => Atom.to_string(facts.source_kind),
      "kind" => descriptor.window_kind,
      "minutes" => descriptor.window_minutes,
      "provider_reset" => DateTime.to_unix(descriptor.reset_at, :microsecond),
      "canonical_reset" => DateTime.to_unix(canonical_reset, :microsecond)
    }
  end
end
