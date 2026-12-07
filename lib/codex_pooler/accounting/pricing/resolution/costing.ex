defmodule CodexPooler.Accounting.PricingResolution.Costing do
  @moduledoc """
  Pricing reservation estimates, token estimates, and cost calculations.
  """

  alias CodexPooler.Accounting.PricingResolution.InputEstimate
  alias CodexPooler.Catalog.PricingSnapshot

  @default_output_reservation_tokens 512
  @opaque_context_output_reservation_tokens 2_048

  # Request-log facts store rounded bigint micros. Ledger amounts round to nine
  # decimal places first. At max_bigint + 0.4999999995 these two rounds
  # carry into max_bigint + 1. Compare before quantizing a possibly large value.
  @first_unsupported_micros Decimal.new("9223372036854775807.4999999995")

  @spec projectable_micros?(Decimal.t() | nil) :: boolean()
  def projectable_micros?(nil), do: true
  def projectable_micros?(%Decimal{} = amount), do: Decimal.lt?(amount, @first_unsupported_micros)

  @spec reservation_estimate(map(), struct() | nil, term(), map() | nil, InputEstimate.context()) :: {:ok, map()}
  def reservation_estimate(payload, snapshot, policy, precomputed \\ nil, context \\ %{}) do
    input =
      case precomputed do
        %{input_tokens: tokens} when is_integer(tokens) -> InputEstimate.precomputed(precomputed)
        _ -> input_estimate(payload, context)
      end

    input_tokens = input.input_tokens

    output_tokens =
      precomputed_output_tokens(precomputed) || output_reservation_tokens(payload, snapshot, nil)

    output_tokens = max(output_tokens, policy_output_tokens(policy))
    total_tokens = input_tokens + output_tokens

    {:ok,
     %{
       input_tokens: input_tokens,
       cached_input_tokens: 0,
       output_tokens: output_tokens,
       reasoning_tokens: 0,
       total_tokens: total_tokens,
       estimated_cost_micros:
         cost_micros(snapshot, %{
           input_tokens: input_tokens,
           cached_input_tokens: 0,
           output_tokens: output_tokens,
           reasoning_tokens: 0
         }),
       strategy: input.strategy
     }
     |> Map.merge(Map.take(input, [:image_estimate]))}
  end

  @spec cost_micros(struct() | nil, map()) :: Decimal.t() | nil
  def cost_micros(nil, _usage), do: nil

  def cost_micros(%PricingSnapshot{cached_input_token_micros: nil} = snapshot, usage) do
    if min(usage_value(usage, :cached_input_tokens), usage_value(usage, :input_tokens)) > 0,
      do: nil,
      else: priced_cost_micros(snapshot, usage)
  end

  def cost_micros(%PricingSnapshot{} = snapshot, usage), do: priced_cost_micros(snapshot, usage)

  defp priced_cost_micros(snapshot, usage) do
    input_tokens = usage_value(usage, :input_tokens)
    cached_input_tokens = usage_value(usage, :cached_input_tokens)
    cache_write_tokens = reported_usage_value(usage, :cache_write_tokens)
    output_tokens = usage_value(usage, :output_tokens)
    reasoning_tokens = usage_value(usage, :reasoning_tokens)
    billable_cached_input = min(cached_input_tokens, input_tokens)
    billable_cache_write = cache_write_tokens || 0

    billable_standard_input =
      max(input_tokens - billable_cached_input - billable_cache_write, 0)

    billable_reasoning = min(reasoning_tokens, output_tokens)
    billable_standard_output = max(output_tokens - billable_reasoning, 0)

    Decimal.new(billable_standard_input)
    |> Decimal.mult(snapshot.input_token_micros || Decimal.new(0))
    |> Decimal.add(
      Decimal.mult(
        Decimal.new(billable_cached_input),
        snapshot.cached_input_token_micros || Decimal.new(0)
      )
    )
    |> Decimal.add(
      Decimal.mult(
        Decimal.new(billable_standard_output),
        snapshot.output_token_micros || Decimal.new(0)
      )
    )
    |> Decimal.add(
      Decimal.mult(
        Decimal.new(billable_reasoning),
        snapshot.reasoning_token_micros || Decimal.new(0)
      )
    )
    |> Decimal.add(snapshot.request_base_micros || Decimal.new(0))
    |> add_cache_write_cost(billable_cache_write, snapshot.cache_write_token_micros)
  end

  defp add_cache_write_cost(amount, 0, _rate), do: amount
  defp add_cache_write_cost(amount, _tokens, nil), do: amount

  defp add_cache_write_cost(amount, tokens, rate) do
    component = cache_write_cost(tokens, rate)
    context = Decimal.Context.get()
    # Other rates have nine fractional places. A reportable sum has at most
    # 19 whole digits, but the cache-write rate keeps its entire stored scale.
    precision = max(context.precision, 19 + max(9, Decimal.scale(component)))

    Decimal.Context.with(%{context | precision: precision, emax: :infinity, emin: :infinity}, fn ->
      Decimal.add(amount, component)
    end)
  end

  @spec cache_write_cost(non_neg_integer(), Decimal.t()) :: Decimal.t()
  def cache_write_cost(tokens, %Decimal{sign: sign, coef: coefficient, exp: exponent}) do
    Decimal.new(sign, tokens * coefficient, exponent)
  end

  @spec input_estimate(map(), InputEstimate.context()) :: InputEstimate.t()
  def input_estimate(payload, context \\ %{}), do: InputEstimate.estimate(payload, context)

  @spec estimate_input_tokens(map(), InputEstimate.context()) :: non_neg_integer()
  def estimate_input_tokens(payload, context \\ %{}), do: input_estimate(payload, context).input_tokens

  defp output_reservation_tokens(payload, _snapshot, policy) do
    payload_cap =
      get_int(payload, [:max_output_tokens, "max_output_tokens", :max_tokens, "max_tokens"])

    policy_cap = policy && policy.max_output_tokens_per_request

    [payload_cap, policy_cap, conservative_output_default(payload)]
    |> Enum.reject(&is_nil/1)
    |> Enum.max()
  end

  defp precomputed_output_tokens(%{output_tokens: output_tokens}) when is_integer(output_tokens),
    do: output_tokens

  defp precomputed_output_tokens(_precomputed), do: nil

  defp policy_output_tokens(%{max_output_tokens_per_request: output_tokens})
       when is_integer(output_tokens),
       do: output_tokens

  defp policy_output_tokens(%{max_output_tokens_per_request: %Decimal{} = output_tokens}),
    do: decimal_to_integer(output_tokens)

  defp policy_output_tokens(_policy), do: 0

  defp conservative_output_default(payload) do
    if opaque_context_request?(payload),
      do: @opaque_context_output_reservation_tokens,
      else: @default_output_reservation_tokens
  end

  defp opaque_context_request?(payload) when is_map(payload) do
    has_nonblank_key?(payload, ["previous_response_id", :previous_response_id]) or
      has_nonblank_key?(payload, ["conversation", :conversation]) or
      contains_opaque_reference?(payload)
  end

  defp contains_opaque_reference?(%{} = value) do
    opaque_reference?(value) or Enum.any?(Map.values(value), &contains_opaque_reference?/1)
  end

  defp contains_opaque_reference?(values) when is_list(values) do
    Enum.any?(values, &contains_opaque_reference?/1)
  end

  defp contains_opaque_reference?(_value), do: false

  defp opaque_reference?(%{"type" => type} = value) when type in ["input_image", "input_file"] do
    has_nonblank_key?(value, ["file_id", :file_id, "image_url", :image_url])
  end

  defp opaque_reference?(%{type: type} = value) when type in ["input_image", "input_file"] do
    has_nonblank_key?(value, ["file_id", :file_id, "image_url", :image_url])
  end

  defp opaque_reference?(value) do
    has_nonblank_key?(value, ["file_id", :file_id]) or tool_result_continuation?(value)
  end

  defp tool_result_continuation?(%{} = value) do
    has_nonblank_key?(value, ["call_id", :call_id]) and
      Enum.any?(
        [
          "output",
          :output,
          "result",
          :result,
          "tool_output",
          :tool_output,
          "function_call_output",
          :function_call_output
        ],
        &Map.has_key?(value, &1)
      )
  end

  defp has_nonblank_key?(%{} = value, keys) do
    Enum.any?(keys, fn key ->
      case Map.get(value, key) do
        binary when is_binary(binary) -> String.trim(binary) != ""
        nil -> false
        _value -> true
      end
    end)
  end

  defp get_int(map, keys),
    do: keys |> Enum.find_value(fn key -> Map.get(map, key) end) |> int_value()

  defp int_value(nil), do: nil
  defp int_value(%Decimal{} = value), do: decimal_to_integer(value)
  defp int_value(value) when is_integer(value), do: value

  defp int_value(value) when is_binary(value) do
    case Integer.parse(value) do
      {i, _} -> i
      :error -> nil
    end
  end

  defp int_value(_value), do: nil
  defp usage_value(usage, key), do: Map.get(usage, key) || Map.get(usage, to_string(key)) || 0

  defp reported_usage_value(usage, key) do
    case Map.fetch(usage, key) do
      {:ok, value} -> value
      :error -> Map.get(usage, to_string(key))
    end
  end

  defp decimal_to_integer(%Decimal{} = value),
    do: value |> Decimal.round(0) |> Decimal.to_integer()
end
