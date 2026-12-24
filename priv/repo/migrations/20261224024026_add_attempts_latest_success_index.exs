defmodule CodexPooler.Repo.Migrations.AddAttemptsLatestSuccessIndex do
  use Ecto.Migration

  alias CodexPooler.Release.MigrationLockBudget

  # The least-recent-success routing profile asks for the newest completion of
  # every candidate account on each route plan
  # (`LedgerReads.latest_success_by_assignment_ids/1`), and nothing prunes
  # attempts. With this index each account is one probe of its newest entry;
  # without it the read covers every attempt the accounts ever made. The
  # predicate is the query's own condition word for word. `status` is already
  # indexed and `completed_at` is written together with it, so finishing an
  # attempt loses no HOT update. Built CONCURRENTLY while the previous release
  # serves traffic; a build a previous run left INVALID is dropped and rebuilt.

  @disable_ddl_transaction true

  @index %{
    name: "attempts_assignment_success_completed_idx",
    create: """
    CREATE INDEX CONCURRENTLY attempts_assignment_success_completed_idx
    ON public.attempts (pool_upstream_assignment_id, completed_at DESC)
    WHERE status = 'succeeded' AND completed_at IS NOT NULL
    """,
    definition: "CREATE INDEX attempts_assignment_success_completed_idx ON public.attempts USING btree (pool_upstream_assignment_id, completed_at DESC) WHERE ((status = 'succeeded'::text) AND (completed_at IS NOT NULL))"
  }

  def change do
    execute(
      fn -> with_lock_budget(fn -> converge_index(@index) end) end,
      fn -> with_lock_budget(fn -> drop_index(@index) end) end
    )
  end

  defp converge_index(%{name: name, create: create, definition: definition} = index) do
    case index_state(name) do
      [[true, true, ^definition]] ->
        :ok

      [] ->
        repo().query!(create, [], log: false, timeout: :infinity)
        [[true, true, ^definition]] = index_state(name)
        :ok

      [[_valid, _ready, ^definition]] ->
        drop_index(index)
        converge_index(index)

      _conflicting ->
        raise "conflicting index: #{name}"
    end
  end

  defp index_state(name) do
    repo().query!(
      """
      SELECT i.indisvalid,i.indisready,pg_get_indexdef(c.oid)
      FROM pg_class c LEFT JOIN pg_index i ON i.indexrelid=c.oid
      WHERE c.oid=to_regclass('public.#{name}')
      """,
      [],
      log: false
    ).rows
  end

  defp drop_index(%{name: name}) do
    repo().query!("DROP INDEX CONCURRENTLY IF EXISTS public.#{name}", [],
      log: false,
      timeout: :infinity
    )
  end

  # Table and row lock waits keep ten seconds; the concurrent build's wait for older transactions
  # gets the helper's longer budget and names the blocking sessions when it runs out.
  defp with_lock_budget(fun), do: MigrationLockBudget.run(repo(), fun)
end
