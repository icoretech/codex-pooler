defmodule CodexPooler.Accounting.LatestSuccessQueryPlanTest do
  use CodexPooler.DataCase, async: false

  import CodexPooler.PoolerFixtures

  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.Attempt

  @history 1000

  # The least-recent-success profile asks for this on every route plan, and
  # nothing prunes attempts, so the read may grow with the assignments only.
  test "the latest success reads one attempt per assignment, not its history, with missing and fresh planner statistics" do
    %{pool: pool, api_key: api_key} = active_api_key_fixture()
    %{assignment: busy} = upstream_assignment_fixture(pool)
    %{assignment: never_succeeded} = upstream_assignment_fixture(pool)
    latest_completed_at = insert_attempt_history!(%{pool: pool, api_key: api_key}, busy, never_succeeded)

    for statistics <- [:missing, :fresh] do
      put_statistics!(statistics)

      {latest, queries} = capture_queries(fn -> Accounting.latest_success_by_assignment_ids([busy.id, never_succeeded.id, nil, busy.id]) end)
      assert [{query, params}] = queries

      %{rows: [[[explain]]]} = Repo.query!("EXPLAIN (ANALYZE, FORMAT JSON) " <> query, params)
      handled = handled_rows(explain["Plan"])

      assert handled <= 10, "latest success handled #{handled} plan rows for 2 assignments with #{@history} successes and #{statistics} statistics: #{inspect(explain)}"
      assert latest == %{busy.id => latest_completed_at}
    end
  end

  test "no assignments have no latest success" do
    assert Accounting.latest_success_by_assignment_ids([]) == %{}
    assert Accounting.latest_success_by_assignment_ids([nil]) == %{}
  end

  # @history successes for one assignment behind a newer failure and a success
  # without a completion time, and only a failure for the other one. Start times
  # differ as real ones do: repeated ones deduplicate `attempts_assignment_started_idx`
  # to a fraction of its size, which without statistics makes it the cheaper index.
  defp insert_attempt_history!(setup, busy, never_succeeded) do
    seed = setup |> request_fixture() |> attempt_fixture(busy)
    setup |> request_fixture() |> attempt_fixture(never_succeeded, %{status: "failed"})

    success = Map.take(seed, Attempt.__schema__(:fields))

    history =
      for ordinal <- 2..@history do
        shift = -10 * ordinal
        Map.merge(success, %{id: Ecto.UUID.generate(), attempt_number: ordinal, started_at: DateTime.add(seed.started_at, shift, :second), completed_at: DateTime.add(seed.completed_at, shift, :second)})
      end

    newer = [
      Map.merge(success, %{id: Ecto.UUID.generate(), attempt_number: @history + 1, status: "failed", completed_at: DateTime.add(seed.completed_at, 10, :second)}),
      Map.merge(success, %{id: Ecto.UUID.generate(), attempt_number: @history + 2, completed_at: nil})
    ]

    Repo.insert_all(Attempt, history ++ newer)
    seed.completed_at
  end

  # Missing: a table nobody analyzed yet, as right after a restore; it reaches
  # the table's indexes too.
  defp put_statistics!(:missing) do
    for relation <- relations(), do: Repo.query!("SELECT pg_clear_relation_stats('public', $1)", [relation])
    Repo.query!("SELECT pg_clear_attribute_stats('public', 'attempts', attname, false) FROM pg_attribute WHERE attrelid = 'public.attempts'::regclass AND attnum > 0 AND NOT attisdropped")
  end

  defp put_statistics!(:fresh), do: CodexPooler.PlannerStatistics.analyze!(["attempts"])

  defp relations do
    %{rows: rows} = Repo.query!("SELECT relname FROM pg_class JOIN pg_index ON indexrelid = pg_class.oid WHERE indrelid = 'public.attempts'::regclass")
    ["attempts" | List.flatten(rows)]
  end

  # Every row each plan node returned or filtered out, over all its loops. A
  # bitmap index scan counts dead entries of earlier tests' rolled-back rows;
  # the bitmap heap scan above it counts the live ones.
  defp handled_rows(%{"Node Type" => "Bitmap Index Scan"}), do: 0

  defp handled_rows(node) do
    own = (node["Actual Rows"] + Map.get(node, "Rows Removed by Filter", 0) + Map.get(node, "Rows Removed by Join Filter", 0) + Map.get(node, "Rows Removed by Index Recheck", 0)) * node["Actual Loops"]
    own + (node |> Map.get("Plans", []) |> Enum.sum_by(&handled_rows/1))
  end

  defp capture_queries(fun) do
    handler = {__MODULE__, make_ref()}
    test_pid = self()
    on_exit(fn -> :telemetry.detach(handler) end)

    :ok =
      :telemetry.attach(
        handler,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if self() == test_pid, do: send(test_pid, {handler, metadata.query, metadata.params})
        end,
        nil
      )

    result = fun.()
    :telemetry.detach(handler)
    {result, drain_queries(handler, [])}
  end

  defp drain_queries(handler, queries) do
    receive do
      {^handler, query, params} -> drain_queries(handler, [{query, params} | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end
end
