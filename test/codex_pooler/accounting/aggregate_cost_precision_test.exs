defmodule CodexPooler.Accounting.AggregateCostPrecisionTest do
  use CodexPooler.DataCase, async: false

  alias CodexPooler.Accounting.{APIKeyUsageBucket, DailyRollup, HourlyModelUsageRollup, Rollups}
  alias CodexPooler.Repo

  import CodexPooler.AccountingTestSupport
  import CodexPooler.PoolerFixtures

  test "daily, hourly and minute totals retain the fractions from large representable settlements" do
    setup = accounting_setup()
    time = ~U[2026-01-20 12:00:00.000000Z]
    amount = "8000000000000000000.125"
    expected = Decimal.new("1000000000000000000015.625")

    for _i <- 1..125 do
      request = request_fixture(setup.auth, %{model_id: setup.model.id})
      entry = ledger_entry_fixture(request, %{occurred_at: time, estimated_cost_micros: amount, settled_cost_micros: amount})
      :ok = Rollups.accumulate!(request, entry)
    end

    minute = Repo.get_by!(APIKeyUsageBucket, api_key_id: setup.api_key.id, bucket_started_at: time)
    assert Decimal.equal?(minute.known_cost_micros, expected)
    assert Decimal.equal?(minute.effective_cost_micros, expected)

    date = DateTime.to_date(time)

    assert_rollups(setup.pool.id, date, time, expected)
    assert {:ok, 125} = Rollups.rebuild_for_date(date)
    assert {:ok, 125} = Rollups.rebuild_hourly_model_usage_rollups_for_hour(time)
    day = assert_rollups(setup.pool.id, date, time, expected)
    assert Decimal.equal?(day.rounded_settled_cost_micros, Decimal.new("1000000000000000000000"))
  end

  defp assert_rollups(pool_id, date, time, expected) do
    day = Repo.get_by!(DailyRollup, pool_id: pool_id, dimension_kind: "pool", rollup_date: date)
    hour = Repo.get_by!(HourlyModelUsageRollup, pool_id: pool_id, bucket_started_at: time)

    for aggregate <- [day, hour] do
      assert aggregate.request_count == 125
      assert Decimal.equal?(aggregate.settled_cost_micros, expected)
      assert Decimal.equal?(aggregate.estimated_cost_micros, expected)
    end

    day
  end
end
