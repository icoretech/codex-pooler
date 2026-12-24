defmodule CodexPooler.Accounting.RequestLogCountTest do
  use CodexPooler.DataCase, async: false

  import CodexPooler.PoolerFixtures

  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.{Request, RequestLogFact}

  @upstream_history 1000

  # The request-log total counted every matching row on every load and live
  # refresh: for the all-Pools page that is the whole request history, about
  # 10M blocks for 600 loads on production (findings#206 row 206-385). A reader
  # may bound it with `:count_limit`: the count stops one row past the limit and
  # says whether the total is exact, so the page can print "more than" instead
  # of a wrong number, and a caller that passes no limit keeps the exact total.
  setup do
    %{pool: pool, api_key: api_key} = active_api_key_fixture()
    %{pool: other_pool, api_key: other_key} = active_api_key_fixture()

    requests =
      for index <- 1..5 do
        request_fixture(%{pool: pool, api_key: api_key}, %{status: if(rem(index, 2) == 0, do: "failed", else: "succeeded")})
      end

    request_fixture(%{pool: other_pool, api_key: other_key})
    %{pool: pool, other_pool: other_pool, requests: requests}
  end

  test "a count limit below the matching rows reports the limit as an inexact total", %{pool: pool} do
    assert %{items: items, total: 3, total_exact?: false, limit: 2, offset: 0} = Accounting.list_request_logs(pool, limit: 2, count_limit: 3)
    assert length(items) == 2
  end

  test "a count limit at or above the matching rows reports the exact total", %{pool: pool} do
    for count_limit <- [5, 6, 10_000] do
      assert %{total: 5, total_exact?: true} = Accounting.list_request_logs(pool, count_limit: count_limit)
    end
  end

  test "without a count limit the total stays exact", %{pool: pool} do
    assert %{total: 5, total_exact?: true} = Accounting.list_request_logs(pool)
  end

  test "the bounded count applies the same filters and visible Pools as the page", %{pool: pool, other_pool: other_pool} do
    filters = [status: "failed"]
    assert %{total: 2, total_exact?: true} = Accounting.list_request_logs(pool, filters: filters, count_limit: 10)
    assert %{total: 1, total_exact?: false} = Accounting.list_request_logs(pool, filters: filters, count_limit: 1)

    assert %{total: 6, total_exact?: true} = Accounting.list_request_logs(nil, visible_pool_ids: [pool.id, other_pool.id], count_limit: 10)
    assert %{total: 1, total_exact?: true} = Accounting.list_request_logs(nil, visible_pool_ids: [other_pool.id], count_limit: 10)
    assert %{total: 0, total_exact?: true} = Accounting.list_request_logs(nil, visible_pool_ids: [], count_limit: 10)
  end

  test "the bounded count reads at most one row past the limit", %{pool: pool} do
    {_page, [{sql, params}]} = capture_queries("count(", fn -> Accounting.list_request_logs(pool, count_limit: 3) end)
    assert sql =~ ~r/LIMIT \$\d+/
    assert 4 in params

    %{rows: [[[explain]]]} = Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params)

    request_rows =
      explain["Plan"]
      |> plan_nodes()
      |> Enum.filter(&(&1["Relation Name"] == "requests"))
      |> Enum.sum_by(&(&1["Actual Rows"] * &1["Actual Loops"]))

    assert request_rows == 4, "the bounded count read #{request_rows} request rows: #{inspect(explain)}"
  end

  # The account filter must reach its own index on the facts: the upstream
  # cockpit links to this page for new and quiet accounts too, whose few rows
  # would otherwise be searched for in the whole request history.
  test "the upstream filter reads only the account's own requests", %{pool: pool, requests: [seed | _requests]} do
    %{assignment: busy} = upstream_assignment_fixture(pool)
    %{assignment: quiet} = upstream_assignment_fixture(pool)
    newest_ids = insert_upstream_history!(seed, busy)
    CodexPooler.PlannerStatistics.analyze!(["requests", "request_log_facts"])

    list = fn assignment -> Accounting.list_request_logs(pool, limit: 50, count_limit: 10_000, filters: [upstream_identity_id: assignment.upstream_identity_id]) end

    {page, queries} = capture_queries(~s("request_log_facts"), fn -> list.(quiet) end)
    assert %{items: [], total: 0, total_exact?: true} = page
    assert [_count_query, _page_query] = queries

    for {sql, params} <- queries do
      %{rows: [[[explain]]]} = Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) " <> sql, params)
      handled = explain["Plan"] |> plan_nodes() |> Enum.sum_by(&handled_rows/1)
      assert handled <= 10, "an account without requests handled #{handled} plan rows of #{@upstream_history} requests: #{inspect(explain)}"
    end

    assert %{items: items, total: @upstream_history, total_exact?: true} = list.(busy)
    assert Enum.map(items, & &1.id) == Enum.take(newest_ids, 50)
  end

  # Returns the ids of the account's requests, newest first.
  defp insert_upstream_history!(seed, assignment) do
    seed_attempt = attempt_fixture(seed, assignment)
    request = Map.take(seed, Request.__schema__(:fields))
    fact = RequestLogFact |> Repo.get!(seed.id) |> Map.take(RequestLogFact.__schema__(:fields))
    assert fact.latest_upstream_identity_id == seed_attempt.upstream_identity_id

    requests =
      for ordinal <- 1..(@upstream_history - 1) do
        Map.merge(request, %{id: Ecto.UUID.generate(), correlation_id: "upstream-filter-#{ordinal}-#{System.unique_integer([:positive])}", admitted_at: DateTime.add(seed.admitted_at, -ordinal, :second)})
      end

    Repo.insert_all(Request, requests)
    Repo.insert_all(RequestLogFact, Enum.map(requests, &Map.merge(fact, %{request_id: &1.id, latest_attempt_id: nil})))
    [seed.id | Enum.map(requests, & &1.id)]
  end

  # The queries this process makes that contain `fragment`, with their parameters.
  defp capture_queries(fragment, fun) do
    handler_id = {__MODULE__, make_ref()}
    test_pid = self()
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, pid ->
          if self() == pid and metadata.query =~ fragment, do: send(pid, {handler_id, metadata.query, metadata.params})
        end,
        test_pid
      )

    result = fun.()
    :telemetry.detach(handler_id)
    {result, drain_queries(handler_id, [])}
  end

  defp drain_queries(handler_id, queries) do
    receive do
      {^handler_id, sql, params} -> drain_queries(handler_id, [{sql, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  # A bitmap index scan counts dead entries of earlier tests' rolled-back rows;
  # the bitmap heap scan above it counts the live ones.
  defp handled_rows(%{"Node Type" => "Bitmap Index Scan"}), do: 0
  defp handled_rows(node), do: (node["Actual Rows"] + Map.get(node, "Rows Removed by Filter", 0) + Map.get(node, "Rows Removed by Join Filter", 0) + Map.get(node, "Rows Removed by Index Recheck", 0)) * node["Actual Loops"]

  defp plan_nodes(node), do: [node | Enum.flat_map(Map.get(node, "Plans", []), &plan_nodes/1)]
end
