defmodule CodexPooler.Repo.Migrations.WidenAggregateCostPrecision do
  use Ecto.Migration

  alias CodexPooler.Release.MigrationLockBudget

  @disable_ddl_transaction true

  # A signed bigint request count times a signed bigint cost fits in 38 whole digits.
  @tables [
    {"daily_rollups", ~w(estimated_cost_micros settled_cost_micros rounded_settled_cost_micros), true},
    {"hourly_model_usage_rollups", ~w(estimated_cost_micros settled_cost_micros), true},
    {"api_key_usage_buckets", ~w(effective_cost_micros known_cost_micros), false}
  ]

  def up do
    for {table, columns, nonnegative?} <- @tables do
      execute(fn -> widen(table, columns, nonnegative?) end)
    end
  end

  # Older releases already read aggregate costs as decimals. Keep the larger precision
  # on downgrade so new totals survive and narrowing never rewrites a live table.
  def down, do: :ok

  defp widen(table, columns, nonnegative?) do
    checks = if nonnegative?, do: columns, else: []

    {:ok, _result} =
      repo().transaction(fn ->
        query("LOCK TABLE public.#{table} IN ACCESS EXCLUSIVE MODE NOWAIT")

        # PostgreSQL would revalidate existing CHECKs under the type change's exclusive lock.
        # Restore them in this transaction, then validate with writers allowed after commit.
        for column <- checks, do: query("ALTER TABLE public.#{table} DROP CONSTRAINT #{table}_#{column}_check")

        alterations = Enum.map_join(columns, ", ", fn column -> "ALTER COLUMN #{column} TYPE numeric(#{precision(column)})" end)
        query("ALTER TABLE public.#{table} #{alterations}")

        for column <- checks do
          query("ALTER TABLE public.#{table} ADD CONSTRAINT #{table}_#{column}_check CHECK (#{column} >= 0) NOT VALID")
        end
      end)

    if checks != [] do
      validations = Enum.map_join(checks, ", ", fn column -> "VALIDATE CONSTRAINT #{table}_#{column}_check" end)
      MigrationLockBudget.run(repo(), fn -> query("ALTER TABLE public.#{table} #{validations}") end)
    end
  end

  defp precision("rounded_settled_cost_micros"), do: "38,0"
  defp precision(_column), do: "47,9"

  defp query(sql), do: repo().query!(sql, [], log: false, timeout: :infinity)
end
