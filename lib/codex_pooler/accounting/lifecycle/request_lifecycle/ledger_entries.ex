defmodule CodexPooler.Accounting.RequestLifecycle.LedgerEntries do
  @moduledoc false

  alias CodexPooler.Access.APIKey
  alias CodexPooler.Accounting.{Attempt, LedgerEntry, Request}
  alias CodexPooler.Accounting.PreAttemptRelease
  alias CodexPooler.Accounting.PricingResolution
  alias CodexPooler.Accounting.PricingResolution.{Costing, InputEstimate}
  alias CodexPooler.Accounting.RequestLifecycle.ReferenceLocks
  alias CodexPooler.Accounting.RequestLifecycle.WindowUsage
  alias CodexPooler.Repo

  @entry_reservation "reservation"
  @entry_release "release"
  @entry_settlement "settlement"
  @amount_recorded "recorded"
  @amount_voided "voided"
  @usage_pending "usage_pending"
  @usage_not_applicable "not_applicable"
  @source_event_conflict_target {:unsafe_fragment, "(source_event_id) WHERE source_event_id IS NOT NULL"}

  @type cost :: Decimal.t() | nil
  @type reservation_auth :: %{
          required(:pool) => CodexPooler.Pools.Pool.t(),
          required(:api_key) => APIKey.t(),
          optional(:pool_id) => Ecto.UUID.t(),
          optional(:api_key_id) => Ecto.UUID.t(),
          optional(:key_prefix) => String.t()
        }
  @type estimate :: %{
          required(:input_tokens) => non_neg_integer() | nil,
          required(:cached_input_tokens) => non_neg_integer() | nil,
          required(:output_tokens) => non_neg_integer() | nil,
          required(:reasoning_tokens) => non_neg_integer() | nil,
          required(:total_tokens) => non_neg_integer() | nil,
          required(:estimated_cost_micros) => cost(),
          required(:strategy) => String.t() | atom() | nil,
          optional(:image_estimate) => InputEstimate.provenance()
        }
  @type ledger_attrs :: %{
          required(:request_id) => Ecto.UUID.t(),
          required(:pool_id) => Ecto.UUID.t(),
          required(:api_key_id) => Ecto.UUID.t() | nil,
          required(:model_id) => Ecto.UUID.t() | nil,
          required(:entry_kind) => String.t(),
          required(:amount_status) => String.t(),
          required(:usage_status) => String.t(),
          required(:transport) => String.t(),
          required(:currency_code) => String.t(),
          required(:request_count) => pos_integer(),
          required(:estimated_cost_micros) => Decimal.t(),
          required(:settled_cost_micros) => Decimal.t(),
          required(:source_event_id) => String.t(),
          required(:occurred_at) => DateTime.t(),
          required(:created_at) => DateTime.t(),
          required(:details) => map(),
          optional(atom()) => term()
        }
  @type pricing :: map()
  @type settlement_context :: %{
          required(:response_status_code) => non_neg_integer() | nil,
          required(:retry_count) => non_neg_integer(),
          required(:settled_cost) => cost()
        }
  @type usage :: %{
          required(:status) => String.t(),
          required(:input_tokens) => non_neg_integer(),
          required(:cached_input_tokens) => non_neg_integer() | nil,
          required(:output_tokens) => non_neg_integer(),
          required(:reasoning_tokens) => non_neg_integer(),
          required(:total_tokens) => non_neg_integer(),
          required(:source) => String.t(),
          required(:recorded_at) => DateTime.t(),
          optional(atom()) => term()
        }
  @type settlement_state :: %{
          required(:pricing) => pricing(),
          required(:usage) => usage(),
          required(:context) => settlement_context(),
          required(:timestamp) => DateTime.t()
        }
  @type release_state :: %{
          required(:pricing) => pricing(),
          required(:usage) => usage(),
          required(:timestamp) => DateTime.t()
        }
  @type create_status :: :inserted | :existing
  @type usage_window :: WindowUsage.usage_window()
  @type window_usage :: WindowUsage.window_usage()

  @spec create_or_get!(map()) :: LedgerEntry.t()
  def create_or_get!(attrs) do
    attrs
    |> create_or_get_with_status!()
    |> elem(0)
  end

  @spec create_or_get_with_status!(map()) :: {LedgerEntry.t(), create_status()}
  def create_or_get_with_status!(attrs) do
    source_event_id = attrs.source_event_id
    attrs = Map.put_new(attrs, :id, Ecto.UUID.generate())

    ReferenceLocks.lock_and_validate!(
      Map.get(attrs, :upstream_identity_id),
      Map.get(attrs, :pool_upstream_assignment_id)
    )

    case Repo.insert_all(LedgerEntry, [attrs],
           on_conflict: :nothing,
           conflict_target: @source_event_conflict_target,
           returning: true
         ) do
      {1, [%LedgerEntry{} = entry]} ->
        {entry, :inserted}

      {1, [entry]} when is_map(entry) ->
        {struct(LedgerEntry, entry), :inserted}

      {0, []} ->
        {Repo.get_by!(LedgerEntry, source_event_id: source_event_id), :existing}
    end
  end

  @spec replace_settlement!(LedgerEntry.t(), map()) :: LedgerEntry.t()
  def replace_settlement!(%LedgerEntry{} = existing, attrs) do
    existing
    |> Ecto.Changeset.change(%{amount_status: @amount_voided})
    |> Repo.update!()

    attrs
    |> Map.put(:correction_of_entry_id, existing.id)
    |> Map.put(:occurred_at, existing.occurred_at)
    |> Map.put(
      :source_event_id,
      reconciled_settlement_source_event_id(Map.fetch!(attrs, :request_id))
    )
    |> create_or_get!()
  end

  @spec window_usages(Ecto.UUID.t(), keyword(DateTime.t()) | %{usage_window() => DateTime.t()}) ::
          %{
            usage_window() => window_usage()
          }
  defdelegate window_usages(api_key_id, windows), to: WindowUsage

  @spec window_usages(Ecto.UUID.t(), WindowUsage.windows(), DateTime.t()) ::
          %{usage_window() => window_usage()}
  defdelegate window_usages(api_key_id, windows, as_of), to: WindowUsage

  @spec reservation_attrs(
          Request.t(),
          reservation_auth(),
          APIKey.t(),
          pricing(),
          estimate(),
          DateTime.t()
        ) :: ledger_attrs()
  def reservation_attrs(request, auth, api_key, pricing, estimate, timestamp) do
    snapshot = pricing.snapshot

    %{
      request_id: request.id,
      pricing_snapshot_id: snapshot && snapshot.id,
      pool_id: request.pool_id,
      api_key_id: request.api_key_id,
      model_id: request.model_id,
      entry_kind: @entry_reservation,
      amount_status: @amount_recorded,
      usage_status: @usage_pending,
      transport: request.transport,
      currency_code: (snapshot && snapshot.currency_code) || "USD",
      input_tokens: positive_or_nil(estimate.input_tokens),
      cached_input_tokens: positive_or_nil(estimate.cached_input_tokens),
      cache_write_tokens: nil,
      output_tokens: positive_or_nil(estimate.output_tokens),
      reasoning_tokens: positive_or_nil(estimate.reasoning_tokens),
      total_tokens: positive_or_nil(estimate.total_tokens),
      request_count: 1,
      estimated_cost_micros: ledger_cost_value(estimate.estimated_cost_micros),
      settled_cost_micros: Decimal.new(0),
      source_event_id: reservation_source_event_id(request.id),
      occurred_at: timestamp,
      created_at: timestamp,
      details:
        %{
          "strategy" => estimate.strategy,
          "key_prefix" => Map.get(auth, :key_prefix) || api_key.key_prefix
        }
        |> Map.merge(PricingResolution.details(pricing))
        |> InputEstimate.put_metadata(Map.get(estimate, :image_estimate))
    }
  end

  @spec settlement_attrs(Request.t(), Attempt.t(), LedgerEntry.t(), settlement_state()) ::
          ledger_attrs()
  def settlement_attrs(%Request{} = request, %Attempt{} = attempt, reservation, state) do
    snapshot = state.pricing.snapshot
    settled_cost = Map.fetch!(state.context, :settled_cost)

    %{
      request_id: request.id,
      attempt_id: attempt.id,
      pricing_snapshot_id: snapshot && snapshot.id,
      pool_id: request.pool_id,
      api_key_id: request.api_key_id,
      pool_upstream_assignment_id: attempt.pool_upstream_assignment_id,
      upstream_identity_id: attempt.upstream_identity_id,
      model_id: request.model_id,
      entry_kind: @entry_settlement,
      amount_status: @amount_recorded,
      usage_status: state.usage.status,
      transport: request.transport,
      currency_code: (snapshot && snapshot.currency_code) || reservation.currency_code,
      input_tokens: positive_or_nil(state.usage.input_tokens),
      cached_input_tokens: known_cached_input_tokens(state.usage),
      cache_write_tokens: known_cache_write_tokens(state.usage),
      output_tokens: positive_or_nil(state.usage.output_tokens),
      reasoning_tokens: positive_or_nil(state.usage.reasoning_tokens),
      total_tokens: positive_or_nil(state.usage.total_tokens),
      request_count: 1,
      estimated_cost_micros: settlement_estimated_cost(state.usage, reservation),
      settled_cost_micros: ledger_cost_value(settled_cost),
      source_event_id: settlement_source_event_id(request.id),
      occurred_at: state.usage.recorded_at,
      created_at: state.timestamp,
      details: settlement_details(request, attempt, state.usage, state.pricing, state.context)
    }
  end

  @spec release_attrs(Request.t(), Attempt.t(), LedgerEntry.t(), release_state()) ::
          ledger_attrs()
  def release_attrs(%Request{} = request, %Attempt{} = attempt, reservation, state) do
    %{
      request_id: request.id,
      attempt_id: attempt.id,
      pricing_snapshot_id: reservation.pricing_snapshot_id,
      pool_id: request.pool_id,
      api_key_id: request.api_key_id,
      pool_upstream_assignment_id: attempt.pool_upstream_assignment_id,
      upstream_identity_id: attempt.upstream_identity_id,
      model_id: request.model_id,
      entry_kind: @entry_release,
      amount_status: @amount_recorded,
      usage_status: state.usage.status,
      transport: request.transport,
      currency_code: reservation.currency_code,
      input_tokens: reservation.input_tokens,
      cached_input_tokens: reservation.cached_input_tokens,
      output_tokens: reservation.output_tokens,
      reasoning_tokens: reservation.reasoning_tokens,
      total_tokens: reservation.total_tokens,
      request_count: reservation.request_count,
      estimated_cost_micros: reservation.estimated_cost_micros,
      settled_cost_micros: Decimal.new(0),
      source_event_id: release_source_event_id(request.id),
      occurred_at: state.timestamp,
      created_at: state.timestamp,
      details: release_details(request, state.pricing)
    }
  end

  @spec reservation_failure_release_attrs(
          Request.t(),
          LedgerEntry.t(),
          String.t(),
          String.t() | nil,
          String.t() | nil,
          DateTime.t(),
          Attempt.t() | nil
        ) :: ledger_attrs()
  def reservation_failure_release_attrs(
        request,
        reservation,
        usage_status,
        last_error_code,
        pre_attempt_phase,
        timestamp,
        released_after_attempt \\ nil
      ) do
    %{
      request_id: request.id,
      attempt_id: released_after_attempt && released_after_attempt.id,
      pricing_snapshot_id: reservation.pricing_snapshot_id,
      pool_id: request.pool_id,
      api_key_id: request.api_key_id,
      model_id: request.model_id,
      entry_kind: @entry_release,
      amount_status: @amount_recorded,
      usage_status: usage_status,
      transport: request.transport,
      currency_code: reservation.currency_code,
      input_tokens: reservation.input_tokens,
      cached_input_tokens: reservation.cached_input_tokens,
      output_tokens: reservation.output_tokens,
      reasoning_tokens: reservation.reasoning_tokens,
      total_tokens: reservation.total_tokens,
      request_count: reservation.request_count,
      estimated_cost_micros: reservation.estimated_cost_micros,
      settled_cost_micros: Decimal.new(0),
      source_event_id: release_source_event_id(request.id),
      occurred_at: timestamp,
      created_at: timestamp,
      details:
        reservation_failure_release_details(
          request,
          last_error_code,
          pre_attempt_phase,
          released_after_attempt
        )
    }
  end

  @spec reservation_source_event_id(Ecto.UUID.t()) :: String.t()
  def reservation_source_event_id(id), do: "request:#{id}:reservation"

  @spec settlement_source_event_id(Ecto.UUID.t()) :: String.t()
  def settlement_source_event_id(id), do: "request:#{id}:settlement"

  @spec reconciled_settlement_source_event_id(Ecto.UUID.t()) :: String.t()
  def reconciled_settlement_source_event_id(id), do: "request:#{id}:settlement:usage-known"

  @spec release_source_event_id(Ecto.UUID.t()) :: String.t()
  def release_source_event_id(id), do: "request:#{id}:release"

  defp settlement_details(request, attempt, usage, pricing, context) do
    %{
      "usage_source" => usage.source,
      "request_status" => request.status,
      "attempt_status" => attempt.status,
      "response_status_code" => Map.fetch!(context, :response_status_code),
      "retry_count" => Map.fetch!(context, :retry_count),
      "estimated_from_reserve" => usage.status not in ["usage_known", @usage_not_applicable],
      "settled_cost_micros" => context |> Map.fetch!(:settled_cost) |> decimal_string_or_nil(),
      "cached_input_cost_micros" => cached_input_cost_micros(usage, pricing),
      "cache_write_rate_status" => cache_write_rate_status(usage, pricing),
      "cache_write_token_micros" => cache_write_token_micros(usage, pricing),
      "cache_write_cost_micros" => cache_write_cost_micros(usage, pricing),
      "pricing_importer_revision" => pricing_importer_revision(pricing)
    }
    |> Map.merge(PricingResolution.details(pricing))
  end

  defp release_details(request, pricing) do
    %{
      "released_by_source_event_id" => settlement_source_event_id(request.id),
      "reservation_source_event_id" => reservation_source_event_id(request.id)
    }
    |> Map.merge(PricingResolution.details(pricing))
  end

  # `request_status` is the status this same write just set, so it says nothing
  # about the phase the reservation was released from. `pre_attempt_phase` is
  # the field that does, and it is written for every reservation-failure
  # release — an explicit `unrecorded` when the caller declared nothing, never
  # an absent key, so the absent key keeps meaning "not a pre-attempt release,
  # or older than this field".
  defp reservation_failure_release_details(request, last_error_code, pre_attempt_phase, nil) do
    %{
      "reservation_source_event_id" => reservation_source_event_id(request.id),
      "release_reason" => last_error_code,
      "request_status" => request.status,
      PreAttemptRelease.detail_key() => PreAttemptRelease.phase(pre_attempt_phase)
    }
  end

  # Released after a terminal attempt: the attempt id on the entry says so,
  # and the pre-attempt phase key stays absent (findings#221).
  defp reservation_failure_release_details(request, last_error_code, _phase, _attempt) do
    %{
      "reservation_source_event_id" => reservation_source_event_id(request.id),
      "release_reason" => last_error_code,
      "request_status" => request.status
    }
  end

  # A settlement whose usage does not apply did no provider work, so it
  # carries no estimate either: the reservation's estimated cost would read as
  # the request's cost wherever usage is not known and priced.
  defp settlement_estimated_cost(%{status: @usage_not_applicable}, _reservation), do: Decimal.new(0)
  defp settlement_estimated_cost(_usage, reservation), do: reservation.estimated_cost_micros

  defp positive_or_nil(value), do: if(value && value > 0, do: value, else: nil)
  defp nonnegative_or_nil(value) when is_integer(value) and value >= 0, do: value
  defp nonnegative_or_nil(_value), do: nil

  defp known_cached_input_tokens(%{status: "usage_known", cached_input_tokens: value}),
    do: nonnegative_or_nil(value)

  defp known_cached_input_tokens(_usage), do: nil

  defp known_cache_write_tokens(%{status: "usage_known", cache_write_tokens: value}),
    do: nonnegative_or_nil(value)

  defp known_cache_write_tokens(_usage), do: nil
  defp ledger_cost_value(nil), do: Decimal.new(0)
  defp ledger_cost_value(%Decimal{} = value), do: value
  defp decimal_string_or_nil(nil), do: nil
  defp decimal_string_or_nil(%Decimal{} = value), do: Decimal.to_string(value)
  defp decimal_string_or_nil(value), do: to_string(value)

  defp cached_input_cost_micros(
         %{
           status: "usage_known",
           input_tokens: input_tokens,
           cached_input_tokens: cached_input_tokens
         },
         %{snapshot: %{cached_input_token_micros: %Decimal{} = token_micros}}
       )
       when is_integer(input_tokens) and is_integer(cached_input_tokens) do
    billable_tokens = cached_input_tokens |> min(input_tokens) |> max(0)
    amount = Decimal.mult(Decimal.new(billable_tokens), token_micros)
    if Costing.projectable_micros?(amount), do: decimal_string_or_nil(amount)
  end

  defp cached_input_cost_micros(_usage, _pricing), do: nil

  defp cache_write_rate_status(%{cache_write_tokens: tokens}, %{snapshot: snapshot})
       when is_integer(tokens) and tokens >= 0 do
    if match?(%{cache_write_token_micros: %Decimal{}}, snapshot),
      do: "available",
      else: "unavailable"
  end

  defp cache_write_rate_status(_usage, _pricing), do: "not_reported"

  defp cache_write_token_micros(
         %{cache_write_tokens: tokens},
         %{snapshot: %{cache_write_token_micros: %Decimal{} = rate}}
       )
       when is_integer(tokens) and tokens >= 0,
       do: decimal_string_or_nil(rate)

  defp cache_write_token_micros(_usage, _pricing), do: nil

  defp cache_write_cost_micros(
         %{status: "usage_known", cache_write_tokens: tokens},
         %{status: "priced", snapshot: %{cache_write_token_micros: %Decimal{} = rate}}
       )
       when is_integer(tokens) and tokens >= 0 do
    tokens |> Costing.cache_write_cost(rate) |> decimal_string_or_nil()
  end

  defp cache_write_cost_micros(%{status: "usage_known", cache_write_tokens: 0}, _pricing), do: "0"

  defp cache_write_cost_micros(_usage, _pricing), do: nil

  defp pricing_importer_revision(%{snapshot: %{config: config}}) when is_map(config),
    do: Map.get(config, "importer_format_revision")

  defp pricing_importer_revision(_pricing), do: nil
end
