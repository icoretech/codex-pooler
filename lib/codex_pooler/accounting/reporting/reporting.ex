defmodule CodexPooler.Accounting.Reporting do
  @moduledoc """
  Read-only accounting projections for admin/reporting surfaces.
  """

  import Ecto.Query

  alias CodexPooler.Accounting.{DailyRollup, DailyRollupCoverage, LedgerEntry}
  alias CodexPooler.Accounting.Reporting.Amount
  alias CodexPooler.Accounting.Reporting.ModelUsage
  alias CodexPooler.Accounting.Reporting.StatsUsage
  alias CodexPooler.Repo

  @settlement "settlement"
  @recorded "recorded"
  @usage_known "usage_known"
  @type model_usage_source ::
          :raw_settlement_buckets
          | :hourly_model_usage_rollups_with_exact_edges
          | :daily_model_rollups_with_exact_edges
  @type model_usage_bucket :: %{
          required(:bucket) => Date.t() | DateTime.t(),
          required(:model_code) => String.t(),
          required(:series_rank) => pos_integer(),
          required(:request_count) => non_neg_integer(),
          required(:success_count) => non_neg_integer(),
          required(:failure_count) => non_neg_integer(),
          required(:retry_count) => non_neg_integer(),
          required(:input_tokens) => non_neg_integer(),
          required(:cached_input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:reasoning_tokens) => non_neg_integer(),
          required(:total_tokens) => non_neg_integer(),
          required(:estimated_cost_micros) => non_neg_integer(),
          required(:settled_cost_micros) => non_neg_integer()
        }
  @type model_usage_bucket_result :: %{
          required(:source) => model_usage_source(),
          required(:rollup_source) => :hourly_model_usage_rollups | :daily_model_rollups | nil,
          required(:edge_source) => :raw_settlement_edges | nil,
          required(:confidence) => :temporal_containment_only,
          required(:rows) => [model_usage_bucket()]
        }
  @type settlement_bucket_granularity :: :five_minutes | :hour | :day
  @type daily_rollup_coverage_status :: :complete | :incomplete | :missing | :incompatible
  @type covered_pool_daily_usage_row :: %{
          required(:pool_id) => Ecto.UUID.t(),
          required(:rollup_date) => Date.t(),
          required(:admitted_request_count) => non_neg_integer(),
          required(:input_tokens) => non_neg_integer(),
          required(:cached_input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:reasoning_tokens) => non_neg_integer(),
          required(:total_tokens) => non_neg_integer(),
          required(:rounded_settled_cost_micros) => non_neg_integer()
        }
  @type settlement_usage_bucket :: %{
          required(:pool_id) => Ecto.UUID.t(),
          required(:bucket) => DateTime.t(),
          required(:request_count) => non_neg_integer(),
          required(:input_tokens) => non_neg_integer(),
          required(:cached_input_tokens) => non_neg_integer(),
          required(:output_tokens) => non_neg_integer(),
          required(:reasoning_tokens) => non_neg_integer(),
          required(:total_tokens) => non_neg_integer(),
          required(:settled_cost_micros) => non_neg_integer()
        }

  @spec daily_rollup_coverage_statuses([Date.t()]) :: %{
          optional(Date.t()) => daily_rollup_coverage_status()
        }
  def daily_rollup_coverage_statuses(dates) when is_list(dates) do
    requested_dates = dates |> Enum.filter(&match?(%Date{}, &1)) |> Enum.uniq()

    coverage_by_date =
      DailyRollupCoverage
      |> where([coverage], coverage.rollup_date in ^requested_dates)
      |> select([coverage], {
        coverage.rollup_date,
        {coverage.contract_version, coverage.completed_at}
      })
      |> Repo.all()
      |> Map.new()

    expected_contract_version = DailyRollupCoverage.contract_version()

    Map.new(requested_dates, fn date ->
      status =
        case Map.get(coverage_by_date, date) do
          nil -> :missing
          {^expected_contract_version, nil} -> :incomplete
          {^expected_contract_version, %DateTime{}} -> :complete
          {_version, _completed_at} -> :incompatible
        end

      {date, status}
    end)
  end

  def daily_rollup_coverage_statuses(_dates), do: %{}

  @spec settlements_for_pool_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: [map()]
  def settlements_for_pool_ids([], _started_at, _ended_at), do: []

  def settlements_for_pool_ids(pool_ids, started_at, ended_at) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.pool_id in ^pool_ids and entry.entry_kind == ^@settlement and
            entry.amount_status == ^@recorded and entry.occurred_at >= ^started_at and
            entry.occurred_at <= ^ended_at,
        order_by: [desc: entry.occurred_at, desc: entry.created_at],
        select: %{
          pool_id: entry.pool_id,
          api_key_id: entry.api_key_id,
          upstream_identity_id: entry.upstream_identity_id,
          request_count: entry.request_count,
          input_tokens:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.input_tokens
            ),
          cached_input_tokens:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.cached_input_tokens
            ),
          output_tokens:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.output_tokens
            ),
          reasoning_tokens:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.reasoning_tokens
            ),
          total_tokens:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.total_tokens
            ),
          estimated_cost_micros:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.estimated_cost_micros
            ),
          settled_cost_micros:
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.settled_cost_micros
            ),
          occurred_at: entry.occurred_at
        }
    )
  end

  @spec stats_usage_for_pool_ids([Ecto.UUID.t()], :five_minutes | :hour | :day, DateTime.t(), DateTime.t()) :: StatsUsage.result()
  defdelegate stats_usage_for_pool_ids(pool_ids, granularity, started_at, ended_at), to: StatsUsage, as: :query

  @spec settlement_usage_buckets_for_pool_ids(
          [Ecto.UUID.t()],
          settlement_bucket_granularity(),
          DateTime.t(),
          DateTime.t()
        ) :: [settlement_usage_bucket()]
  def settlement_usage_buckets_for_pool_ids(pool_ids, granularity, started_at, ended_at)

  def settlement_usage_buckets_for_pool_ids(
        pool_ids,
        granularity,
        %DateTime{} = started_at,
        %DateTime{} = ended_at
      )
      when granularity in [:five_minutes, :hour, :day] do
    pool_ids = valid_pool_ids(pool_ids)

    if pool_ids == [] or DateTime.compare(started_at, ended_at) == :gt do
      []
    else
      query = settlement_usage_bucket_query(pool_ids, granularity, started_at, ended_at)

      query
      |> Repo.all(telemetry_options: [reporting_projection: :settlement_usage_buckets])
      |> Enum.map(&normalize_settlement_usage_bucket/1)
      |> Enum.sort_by(&{&1.pool_id, DateTime.to_unix(&1.bucket, :microsecond)})
    end
  end

  def settlement_usage_buckets_for_pool_ids(_pool_ids, _granularity, _started_at, _ended_at),
    do: []

  @spec token_totals_by_pool_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: %{
          optional(Ecto.UUID.t()) => non_neg_integer()
        }
  def token_totals_by_pool_ids([], _started_at, _ended_at), do: %{}

  def token_totals_by_pool_ids(pool_ids, started_at, ended_at) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.pool_id in ^pool_ids and entry.entry_kind == ^@settlement and
            entry.amount_status == ^@recorded and entry.occurred_at >= ^started_at and
            entry.occurred_at <= ^ended_at,
        group_by: entry.pool_id,
        select:
          {entry.pool_id,
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ? ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.total_tokens
             )
           )}
    )
    |> Map.new(fn {pool_id, total} -> {pool_id, non_negative_integer(total)} end)
  end

  @spec settled_cost_totals_by_pool_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: %{
          optional(Ecto.UUID.t()) => non_neg_integer()
        }
  def settled_cost_totals_by_pool_ids([], _started_at, _ended_at), do: %{}

  def settled_cost_totals_by_pool_ids(pool_ids, started_at, ended_at) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.pool_id in ^pool_ids and entry.entry_kind == ^@settlement and
            entry.amount_status == ^@recorded and entry.occurred_at >= ^started_at and
            entry.occurred_at <= ^ended_at,
        group_by: entry.pool_id,
        select:
          {entry.pool_id,
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ROUND(?, 0) ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.settled_cost_micros
             )
           )}
    )
    |> Map.new(fn {pool_id, total} -> {pool_id, non_negative_integer(total)} end)
  end

  @spec token_totals_by_upstream_identity_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: %{
          optional(Ecto.UUID.t()) => non_neg_integer()
        }
  def token_totals_by_upstream_identity_ids([], _started_at, _ended_at), do: %{}

  def token_totals_by_upstream_identity_ids(upstream_identity_ids, started_at, ended_at) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.upstream_identity_id in ^upstream_identity_ids and
            entry.entry_kind == ^@settlement and entry.amount_status == ^@recorded and
            entry.occurred_at >= ^started_at and entry.occurred_at <= ^ended_at,
        group_by: entry.upstream_identity_id,
        select:
          {entry.upstream_identity_id,
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ? ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.total_tokens
             )
           )}
    )
    |> Map.new(fn {upstream_identity_id, total} ->
      {upstream_identity_id, non_negative_integer(total)}
    end)
  end

  @type model_usage_total :: %{
          required(:pool_id) => Ecto.UUID.t() | nil,
          required(:model_id) => Ecto.UUID.t() | nil,
          required(:total_tokens) => non_neg_integer(),
          required(:request_count) => non_neg_integer(),
          required(:known_request_count) => non_neg_integer(),
          required(:unknown_request_count) => non_neg_integer(),
          required(:settled_cost_micros) => non_neg_integer()
        }

  @spec token_totals_by_upstream_identity_pool_and_model_ids(
          [Ecto.UUID.t()],
          DateTime.t(),
          DateTime.t()
        ) :: %{optional(Ecto.UUID.t()) => [model_usage_total()]}
  def token_totals_by_upstream_identity_pool_and_model_ids([], _started_at, _ended_at), do: %{}

  def token_totals_by_upstream_identity_pool_and_model_ids(
        upstream_identity_ids,
        started_at,
        ended_at
      ) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.upstream_identity_id in ^upstream_identity_ids and
            entry.entry_kind == ^@settlement and entry.amount_status == ^@recorded and
            entry.occurred_at >= ^started_at and entry.occurred_at <= ^ended_at,
        group_by: [entry.upstream_identity_id, entry.pool_id, entry.model_id],
        select:
          {entry.upstream_identity_id, entry.pool_id, entry.model_id,
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ? ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.total_tokens
             )
           ), sum(entry.request_count),
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ? ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.request_count
             )
           ),
           sum(
             fragment(
               "CASE WHEN ? = ? THEN 0 ELSE ? END",
               entry.usage_status,
               ^@usage_known,
               entry.request_count
             )
           ),
           sum(
             fragment(
               "CASE WHEN ? = ? THEN ? ELSE 0 END",
               entry.usage_status,
               ^@usage_known,
               entry.settled_cost_micros
             )
           )}
    )
    |> Enum.reduce(%{}, fn {upstream_identity_id, pool_id, model_id, total, requests, known_requests, unknown_requests, cost}, acc ->
      row = %{
        pool_id: pool_id,
        model_id: model_id,
        total_tokens: non_negative_integer(total),
        request_count: non_negative_integer(requests),
        known_request_count: non_negative_integer(known_requests),
        unknown_request_count: non_negative_integer(unknown_requests),
        settled_cost_micros: non_negative_integer(cost)
      }

      Map.update(acc, upstream_identity_id, [row], &[row | &1])
    end)
  end

  @spec token_usage_by_pool_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: %{
          optional(Ecto.UUID.t()) => map()
        }
  def token_usage_by_pool_ids([], _started_at, _ended_at), do: %{}

  def token_usage_by_pool_ids(pool_ids, started_at, ended_at) do
    Repo.all(
      from entry in LedgerEntry,
        where:
          entry.pool_id in ^pool_ids and entry.entry_kind == ^@settlement and
            entry.amount_status == ^@recorded and entry.occurred_at >= ^started_at and
            entry.occurred_at <= ^ended_at,
        group_by: entry.pool_id,
        select:
          {entry.pool_id,
           %{
             cached_input_tokens:
               sum(
                 fragment(
                   "CASE WHEN ? = ? THEN ? ELSE 0 END",
                   entry.usage_status,
                   ^@usage_known,
                   entry.cached_input_tokens
                 )
               ),
             input_tokens:
               sum(
                 fragment(
                   "CASE WHEN ? = ? THEN ? ELSE 0 END",
                   entry.usage_status,
                   ^@usage_known,
                   entry.input_tokens
                 )
               ),
             output_tokens:
               sum(
                 fragment(
                   "CASE WHEN ? = ? THEN ? ELSE 0 END",
                   entry.usage_status,
                   ^@usage_known,
                   entry.output_tokens
                 )
               ),
             reasoning_tokens:
               sum(
                 fragment(
                   "CASE WHEN ? = ? THEN ? ELSE 0 END",
                   entry.usage_status,
                   ^@usage_known,
                   entry.reasoning_tokens
                 )
               ),
             total_tokens:
               sum(
                 fragment(
                   "CASE WHEN ? = ? THEN ? ELSE 0 END",
                   entry.usage_status,
                   ^@usage_known,
                   entry.total_tokens
                 )
               )
           }}
    )
    |> Map.new(fn {pool_id, usage} -> {pool_id, normalize_token_usage(usage)} end)
  end

  @spec daily_rollups_for_pool_ids([Ecto.UUID.t()], DateTime.t(), DateTime.t()) :: [map()]
  def daily_rollups_for_pool_ids([], _started_at, _ended_at), do: []

  def daily_rollups_for_pool_ids(pool_ids, started_at, ended_at) do
    start_date = DateTime.to_date(started_at)
    end_date = DateTime.to_date(ended_at)

    Repo.all(
      from rollup in DailyRollup,
        where:
          rollup.pool_id in ^pool_ids and rollup.rollup_date >= ^start_date and
            rollup.rollup_date <= ^end_date,
        order_by: [desc: rollup.rollup_date, asc: rollup.dimension_kind],
        select: %{
          rollup_date: rollup.rollup_date,
          dimension_kind: rollup.dimension_kind,
          pool_id: rollup.pool_id,
          request_count: rollup.request_count,
          success_count: rollup.success_count,
          failure_count: rollup.failure_count,
          total_tokens: rollup.total_tokens,
          estimated_cost_micros: rollup.estimated_cost_micros,
          settled_cost_micros: rollup.settled_cost_micros
        }
    )
  end

  @spec covered_pool_daily_usage_snapshot([Ecto.UUID.t()], [Date.t()]) ::
          {:ok, [covered_pool_daily_usage_row()]}
          | {:fallback, :incomplete_coverage}
          | {:error, :unavailable}
  def covered_pool_daily_usage_snapshot(pool_ids, dates)
      when is_list(pool_ids) and is_list(dates) do
    pool_ids = valid_pool_ids(pool_ids)
    dates = dates |> Enum.filter(&match?(%Date{}, &1)) |> Enum.uniq()

    if pool_ids == [] or length(dates) != 6 do
      {:fallback, :incomplete_coverage}
    else
      query_covered_pool_daily_usage_snapshot(pool_ids, dates)
    end
  end

  def covered_pool_daily_usage_snapshot(_pool_ids, _dates),
    do: {:fallback, :incomplete_coverage}

  @spec model_usage_buckets_for_pool_ids(
          [Ecto.UUID.t()],
          atom(),
          DateTime.t(),
          DateTime.t()
        ) :: model_usage_bucket_result()
  def model_usage_buckets_for_pool_ids(pool_ids, window, started_at, ended_at)

  def model_usage_buckets_for_pool_ids(pool_ids, window, started_at, ended_at) do
    granularity = model_usage_granularity(window)
    pool_ids = valid_pool_ids(pool_ids)
    source = model_usage_source(granularity)

    rows =
      if granularity && pool_ids != [] && valid_bounds?(started_at, ended_at) do
        ModelUsage.query(pool_ids, granularity, started_at, ended_at)
      else
        []
      end

    %{
      source: source,
      rollup_source: model_usage_rollup_source(granularity),
      edge_source: if(granularity == :five_minutes, do: nil, else: :raw_settlement_edges),
      confidence: :temporal_containment_only,
      rows: rows
    }
  end

  defp normalize_token_usage(usage) when is_map(usage) do
    %{
      cached_input_tokens: non_negative_integer(usage.cached_input_tokens),
      input_tokens: non_negative_integer(usage.input_tokens),
      output_tokens: non_negative_integer(usage.output_tokens),
      reasoning_tokens: non_negative_integer(usage.reasoning_tokens),
      total_tokens: non_negative_integer(usage.total_tokens)
    }
  end

  defp settlement_usage_bucket_query(pool_ids, granularity, started_at, ended_at) do
    entries =
      from entry in LedgerEntry,
        where:
          entry.pool_id in ^pool_ids and entry.entry_kind == ^@settlement and
            entry.amount_status == ^@recorded and entry.occurred_at >= ^started_at and
            entry.occurred_at <= ^ended_at

    entries
    |> select_settlement_bucket(granularity)
    |> aggregate_settlement_buckets()
  end

  defp select_settlement_bucket(query, :five_minutes) do
    select(query, [entry], %{
      pool_id: entry.pool_id,
      bucket: type(fragment("date_bin(INTERVAL '5 minutes', ? AT TIME ZONE 'UTC', TIMESTAMP '1970-01-01')", entry.occurred_at), :utc_datetime_usec),
      request_count: entry.request_count,
      usage_status: entry.usage_status,
      input_tokens: entry.input_tokens,
      cached_input_tokens: entry.cached_input_tokens,
      output_tokens: entry.output_tokens,
      reasoning_tokens: entry.reasoning_tokens,
      total_tokens: entry.total_tokens,
      settled_cost_micros: entry.settled_cost_micros
    })
  end

  defp select_settlement_bucket(query, :hour) do
    select(query, [entry], %{
      pool_id: entry.pool_id,
      bucket: fragment("date_trunc('hour', ?, 'UTC')", entry.occurred_at),
      request_count: entry.request_count,
      usage_status: entry.usage_status,
      input_tokens: entry.input_tokens,
      cached_input_tokens: entry.cached_input_tokens,
      output_tokens: entry.output_tokens,
      reasoning_tokens: entry.reasoning_tokens,
      total_tokens: entry.total_tokens,
      settled_cost_micros: entry.settled_cost_micros
    })
  end

  defp select_settlement_bucket(query, :day) do
    select(query, [entry], %{
      pool_id: entry.pool_id,
      bucket: fragment("date_trunc('day', ?, 'UTC')", entry.occurred_at),
      request_count: entry.request_count,
      usage_status: entry.usage_status,
      input_tokens: entry.input_tokens,
      cached_input_tokens: entry.cached_input_tokens,
      output_tokens: entry.output_tokens,
      reasoning_tokens: entry.reasoning_tokens,
      total_tokens: entry.total_tokens,
      settled_cost_micros: entry.settled_cost_micros
    })
  end

  defp aggregate_settlement_buckets(entries) do
    from entry in subquery(entries),
      group_by: [entry.pool_id, entry.bucket],
      select: %{
        pool_id: entry.pool_id,
        bucket: entry.bucket,
        request_count: sum(entry.request_count),
        input_tokens:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.input_tokens
            )
          ),
        cached_input_tokens:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.cached_input_tokens
            )
          ),
        output_tokens:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.output_tokens
            )
          ),
        reasoning_tokens:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.reasoning_tokens
            )
          ),
        total_tokens:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ? ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.total_tokens
            )
          ),
        settled_cost_micros:
          sum(
            fragment(
              "CASE WHEN ? = ? THEN ROUND(?, 0) ELSE 0 END",
              entry.usage_status,
              ^@usage_known,
              entry.settled_cost_micros
            )
          )
      }
  end

  defp normalize_settlement_usage_bucket(row) do
    %{
      pool_id: row.pool_id,
      bucket: row.bucket,
      request_count: non_negative_integer(row.request_count),
      input_tokens: non_negative_integer(row.input_tokens),
      cached_input_tokens: non_negative_integer(row.cached_input_tokens),
      output_tokens: non_negative_integer(row.output_tokens),
      reasoning_tokens: non_negative_integer(row.reasoning_tokens),
      total_tokens: non_negative_integer(row.total_tokens),
      settled_cost_micros: non_negative_integer(row.settled_cost_micros)
    }
  end

  defp query_covered_pool_daily_usage_snapshot(pool_ids, dates) do
    sql = """
    WITH requested_pools(pool_id) AS (
      SELECT DISTINCT unnest($1::uuid[])
    ),
    requested_dates(rollup_date) AS (
      SELECT DISTINCT unnest($2::date[])
    ),
    coverage AS (
      SELECT COUNT(coverage.rollup_date) = 6 AS complete
      FROM requested_dates AS requested
      LEFT JOIN daily_rollup_coverages AS coverage
        ON coverage.rollup_date = requested.rollup_date
       AND coverage.contract_version = $3
       AND coverage.completed_at IS NOT NULL
    ),
    covered_rows AS (
      SELECT
        pools.pool_id,
        dates.rollup_date,
        COALESCE(rollups.admitted_request_count, 0)::bigint AS admitted_request_count,
        COALESCE(rollups.input_tokens, 0)::bigint AS input_tokens,
        COALESCE(rollups.cached_input_tokens, 0)::bigint AS cached_input_tokens,
        COALESCE(rollups.output_tokens, 0)::bigint AS output_tokens,
        COALESCE(rollups.reasoning_tokens, 0)::bigint AS reasoning_tokens,
        COALESCE(rollups.total_tokens, 0)::bigint AS total_tokens,
        COALESCE(rollups.rounded_settled_cost_micros, 0)::numeric AS rounded_settled_cost_micros
      FROM requested_pools AS pools
      CROSS JOIN requested_dates AS dates
      CROSS JOIN coverage
      LEFT JOIN daily_rollups AS rollups
        ON rollups.dimension_kind = 'pool'
       AND rollups.pool_id = pools.pool_id
       AND rollups.rollup_date = dates.rollup_date
      WHERE coverage.complete
    )
    SELECT
      coverage.complete,
      covered_rows.pool_id,
      covered_rows.rollup_date,
      covered_rows.admitted_request_count,
      covered_rows.input_tokens,
      covered_rows.cached_input_tokens,
      covered_rows.output_tokens,
      covered_rows.reasoning_tokens,
      covered_rows.total_tokens,
      covered_rows.rounded_settled_cost_micros
    FROM coverage
    LEFT JOIN covered_rows ON coverage.complete
    ORDER BY covered_rows.rollup_date, covered_rows.pool_id
    """

    dumped_pool_ids = Enum.map(pool_ids, &Ecto.UUID.dump!/1)

    case Repo.query(sql, [dumped_pool_ids, dates, DailyRollupCoverage.contract_version()], telemetry_options: [reporting_projection: :covered_pool_daily_usage_snapshot]) do
      {:ok, %{rows: [[false | _rest]]}} ->
        {:fallback, :incomplete_coverage}

      {:ok, %{rows: rows}} ->
        {:ok, Enum.map(rows, &normalize_covered_pool_daily_usage_row/1)}

      {:error, _error} ->
        {:error, :unavailable}
    end
  rescue
    _error in [DBConnection.ConnectionError, DBConnection.OwnershipError] ->
      {:error, :unavailable}
  end

  defp normalize_covered_pool_daily_usage_row([
         true,
         pool_id,
         rollup_date,
         admitted_request_count,
         input_tokens,
         cached_input_tokens,
         output_tokens,
         reasoning_tokens,
         total_tokens,
         rounded_settled_cost_micros
       ]) do
    {:ok, loaded_pool_id} = Ecto.UUID.load(pool_id)

    %{
      pool_id: loaded_pool_id,
      rollup_date: rollup_date,
      admitted_request_count: non_negative_integer(admitted_request_count),
      input_tokens: non_negative_integer(input_tokens),
      cached_input_tokens: non_negative_integer(cached_input_tokens),
      output_tokens: non_negative_integer(output_tokens),
      reasoning_tokens: non_negative_integer(reasoning_tokens),
      total_tokens: non_negative_integer(total_tokens),
      rounded_settled_cost_micros: non_negative_integer(rounded_settled_cost_micros)
    }
  end

  defp valid_pool_ids(pool_ids) when is_list(pool_ids) do
    pool_ids
    |> Enum.filter(&(is_binary(&1) and match?({:ok, _binary}, Ecto.UUID.dump(&1))))
    |> Enum.uniq()
  end

  defp valid_pool_ids(_pool_ids), do: []

  defp model_usage_granularity(:one_hour), do: :five_minutes
  defp model_usage_granularity(:seven_days), do: :day

  defp model_usage_granularity(window)
       when window in [:five_hours, :twenty_four_hours],
       do: :hour

  defp model_usage_granularity(_window), do: nil

  defp model_usage_source(:five_minutes), do: :raw_settlement_buckets
  defp model_usage_source(:day), do: :daily_model_rollups_with_exact_edges
  defp model_usage_source(_granularity), do: :hourly_model_usage_rollups_with_exact_edges

  defp model_usage_rollup_source(:five_minutes), do: nil
  defp model_usage_rollup_source(:day), do: :daily_model_rollups
  defp model_usage_rollup_source(_granularity), do: :hourly_model_usage_rollups

  defp valid_bounds?(%DateTime{} = started_at, %DateTime{} = ended_at),
    do: DateTime.compare(started_at, ended_at) != :gt

  defp valid_bounds?(_started_at, _ended_at), do: false

  defp non_negative_integer(%Decimal{} = value),
    do: Amount.integer(value)

  defp non_negative_integer(value) when is_integer(value), do: max(value, 0)
  defp non_negative_integer(value) when is_float(value), do: max(round(value), 0)
  defp non_negative_integer(_value), do: 0
end
