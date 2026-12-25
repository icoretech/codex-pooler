defmodule CodexPooler.Admin.Stats.SourceSummary do
  @moduledoc false

  @spec build(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [map()],
          [map()],
          term(),
          non_neg_integer()
        ) ::
          map()
  def build(
        request_count,
        attempts,
        settlements,
        daily_rollups,
        turns,
        model_usage_source,
        model_usage_rows
      ) do
    %{
      requests: request_count,
      attempts: attempts,
      settlements: settlements,
      daily_rollups: length(daily_rollups),
      codex_turns: Enum.sum(Enum.map(turns, & &1.count)),
      model_usage_source: model_usage_source,
      model_usage_rows: model_usage_rows,
      usage_source: if(daily_rollups == [], do: :raw_ledger_fallback, else: :raw_ledger_with_rollup_context)
    }
  end
end
