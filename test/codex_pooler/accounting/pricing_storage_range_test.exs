defmodule CodexPooler.Accounting.PricingStorageRangeTest do
  use CodexPooler.DataCase, async: false

  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.{LedgerEntry, Request, RequestLogFact}
  alias CodexPooler.Catalog.OpenAIPricingImporter

  import CodexPooler.AccountingTestSupport, only: [accounting_setup: 0, accounting_setup: 1, write_tmp_pricing_json!: 3]

  @max_bigint 9_223_372_036_854_775_807
  @unpriced "unpriced_cost_out_of_range"

  test "an unpriced estimate can settle at the representable rounding boundary with its full fractional cost" do
    setup = import_rates!(%{"input" => 0.499999999, "output" => @max_bigint})
    reserved = reserve!(setup)
    assert reserved.pricing_status == @unpriced
    assert is_nil(reserved.estimate.estimated_cost_micros)

    {entry, fact} = settle!(setup, reserved, 1, 1)
    assert entry.details["pricing_status"] == "priced"
    assert Decimal.equal?(entry.settled_cost_micros, Decimal.new("9223372036854775807.499999999"))
    assert fact.latest_settled_cost_micros == @max_bigint
  end

  test "a cost rounding above the bigint boundary keeps the successful request and measured usage" do
    setup = import_rates!(%{"input" => 0.5, "output" => @max_bigint})
    reserved = reserve!(setup)
    assert reserved.pricing_status == @unpriced

    {entry, fact} = settle!(setup, reserved, 1, 1)
    assert_unpriced!(setup, entry, fact)
  end

  test "cache-write totals round to ledger precision before projecting or checking the bigint boundary" do
    setup = import_rates!(%{"input" => 0, "cache_write" => 0.4999999995, "output" => @max_bigint})

    {entry, fact} = settle!(setup, reserve!(setup), 1, 0, %{cache_write_tokens: 1})
    assert entry.cache_write_tokens == 1
    assert Decimal.equal?(entry.settled_cost_micros, Decimal.new("0.500000000"))
    assert Decimal.equal?(Decimal.new(entry.details["settled_cost_micros"]), entry.settled_cost_micros)
    assert fact.latest_settled_cost_micros == 1

    {entry, fact} = settle!(setup, reserve!(setup), 1, 1, %{cache_write_tokens: 1})
    assert_unpriced!(setup, entry, fact)
  end

  test "a cache-write fraction below the rounding threshold stays priced at the largest projectable amount" do
    setup = import_rates!(%{"input" => 0, "cache_write" => 0.49999999949999996, "output" => @max_bigint})
    {entry, fact} = settle!(setup, reserve!(setup), 1, 1, %{cache_write_tokens: 1})
    assert entry.details["pricing_status"] == "priced"
    assert Decimal.equal?(Decimal.new(entry.details["cache_write_cost_micros"]), Decimal.new("0.49999999949999996"))
    assert Decimal.equal?(entry.settled_cost_micros, Decimal.new("9223372036854775807.499999999"))
    assert fact.latest_settled_cost_micros == @max_bigint
  end

  test "a priced estimate stays recorded when larger measured usage is outside the reporting range" do
    rate = div(@max_bigint, 512)
    setup = import_rates!(%{"input" => 0, "output" => rate})
    reserved = reserve!(setup)
    assert reserved.pricing_status == "priced"
    assert Decimal.equal?(reserved.reservation.estimated_cost_micros, 512 * rate)

    {entry, fact} = settle!(setup, reserved, 1, 513)
    assert_unpriced!(setup, entry, fact)
    assert fact.latest_estimated_cost_micros == 512 * rate
  end

  test "an existing snapshot with an unrepresentable cached rate can settle known usage" do
    setup = accounting_setup(%{cached_input_token_micros: Decimal.new("9223372036854775807.5")})
    reserved = reserve!(setup)
    assert reserved.pricing_status == @unpriced

    {entry, fact} = settle!(setup, reserved, 1, 1)
    assert_unpriced!(setup, entry, fact)
    assert is_nil(fact.latest_cached_input_token_micros)
  end

  test "an already unpriced settlement reports only representable component costs" do
    setup = import_rates!(%{"input" => 1, "output" => 1, "cached_input" => @max_bigint})
    {entry, fact} = settle!(setup, reserve!(setup), 3, 0, %{cached_input_tokens: 2, cache_write_tokens: 1})
    assert entry.details["pricing_status"] == "unpriced_missing_cache_write_rate"
    assert fact.latest_cached_input_token_micros == @max_bigint
    assert is_nil(entry.details["cached_input_cost_micros"])
    assert is_nil(fact.latest_cached_input_cost_micros)
  end

  test "an existing reservation outside bigint releases its original amount and preserves the measured settlement" do
    setup = accounting_setup()
    reserved = reserve!(setup)
    previous_estimate = Decimal.new(@max_bigint + 1)
    Repo.update!(Ecto.Changeset.change(reserved.reservation, estimated_cost_micros: previous_estimate))

    {entry, fact} = settle!(setup, reserved, 1, 1)
    release = Repo.get_by!(LedgerEntry, request_id: reserved.request.id, entry_kind: "release")
    assert Decimal.equal?(release.estimated_cost_micros, previous_estimate)
    assert Decimal.equal?(entry.estimated_cost_micros, previous_estimate)
    assert is_nil(fact.latest_estimated_cost_micros)
    assert entry.details["pricing_status"] == "priced"
    assert Decimal.equal?(entry.settled_cost_micros, 30)
    assert fact.latest_settled_cost_micros == 30
  end

  defp import_rates!(rates) do
    setup = accounting_setup()
    Repo.delete!(setup.pricing)
    path = write_tmp_pricing_json!(~U[2026-07-28 00:00:00.000000Z], setup.model.pricing_ref, rates)
    assert {:ok, %{inserted: 1}} = OpenAIPricingImporter.import_file(path)
    setup
  end

  defp reserve!(setup) do
    assert {:ok, reserved} = Accounting.reserve(setup.auth, setup.model, %{"model" => setup.model.exposed_model_id}, %{})
    reserved
  end

  defp settle!(setup, reserved, input, output, components \\ %{}) do
    assert {:ok, attempt} = Accounting.create_attempt(reserved.request, setup.assignment)
    usage = %{status: "usage_known", input_tokens: input, cached_input_tokens: 0, output_tokens: output, total_tokens: input + output}
    assert {:ok, result} = Accounting.finalize_success(reserved.request, attempt, Map.merge(usage, components), %{response_status_code: 200})
    assert Repo.get!(Request, reserved.request.id).status == "succeeded"

    entry = Repo.get!(LedgerEntry, result.settlement.id)
    fact = Repo.get!(RequestLogFact, reserved.request.id)
    assert entry.usage_status == "usage_known"
    assert entry.total_tokens == input + output
    assert fact.latest_total_tokens == entry.total_tokens
    {entry, fact}
  end

  defp assert_unpriced!(setup, entry, fact) do
    assert entry.details["pricing_status"] == @unpriced
    assert is_nil(entry.details["settled_cost_micros"])
    assert fact.latest_settlement_pricing_status == @unpriced
    %{items: logs} = Accounting.list_request_logs(setup.pool)
    log = Enum.find(logs, &(&1.id == entry.request_id))
    assert log.cost.status == @unpriced
    assert is_nil(log.cost.usd)
  end
end
