defmodule CodexPooler.Accounting.Reporting.Amount do
  @moduledoc false

  # Aggregate micros can have 38 whole digits before totals are combined across
  # buckets. Decimal.round/2 requires enough precision for the result, even if
  # it only discards fractional digits. Allow a carry into the next whole digit.
  @spec round(Decimal.t(), non_neg_integer()) :: Decimal.t()
  def round(%Decimal{coef: coefficient, exp: exponent} = amount, places) do
    context = Decimal.Context.get()
    digits = byte_size(Integer.to_string(coefficient)) + exponent + places + 1

    if digits > context.precision do
      Decimal.Context.with(%{context | precision: digits}, fn -> Decimal.round(amount, places) end)
    else
      Decimal.round(amount, places)
    end
  end

  @spec integer(Decimal.t()) :: integer()
  def integer(amount), do: amount |> round(0) |> Decimal.to_integer()

  @spec usd_from_micros(Decimal.t() | integer()) :: Decimal.t()
  def usd_from_micros(%Decimal{} = micros), do: micros |> integer() |> usd_from_micros()

  def usd_from_micros(micros) when is_integer(micros) do
    %Decimal{sign: sign, coef: coefficient} = Decimal.new(micros)
    Decimal.new(sign, coefficient, -6)
  end
end
