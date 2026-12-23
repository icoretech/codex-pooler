defmodule CodexPooler.Repo.Migrations.AllowStandaloneSearchRequests do
  use Ecto.Migration

  @existing ~w(
    /backend-api/codex/models
    /backend-api/codex/responses
    /backend-api/codex/responses/compact
    /backend-api/codex/images/generations
    /backend-api/codex/images/edits
    /backend-api/transcribe
    /backend-api/files
    /backend-api/files/uploaded
    /api/codex/usage
    /wham/usage
    /backend-api/wham/usage
    /v1/models
    /v1/responses
    /v1/usage
    /v1/files
    /v1/files/content
    /v1/files/delete
  )

  def up, do: set_endpoints(@existing ++ ["/backend-api/codex/alpha/search"])
  def down, do: set_endpoints(@existing)

  # Both directions must tolerate historical rows from previously supported
  # routes. Enforce the constraint on new writes without scanning the ledger.
  defp set_endpoints(endpoints) do
    values = Enum.map_join(endpoints, ", ", &"'#{&1}'::text")

    # Avoid queueing an exclusive lock in front of active request writers.
    # Both statements run in the same migration transaction.
    execute("""
    DO $migration_lock$
    DECLARE
      deadline timestamptz := clock_timestamp() + interval '10 seconds';
    BEGIN
      LOOP
        BEGIN
          LOCK TABLE public.requests IN ACCESS EXCLUSIVE MODE NOWAIT;
          EXIT;
        EXCEPTION WHEN lock_not_available THEN
          IF clock_timestamp() >= deadline THEN
            RAISE;
          END IF;
        END;
        PERFORM pg_sleep(0.05);
      END LOOP;
    END
    $migration_lock$
    """)

    execute("""
    ALTER TABLE public.requests
      DROP CONSTRAINT requests_endpoint_check,
      ADD CONSTRAINT requests_endpoint_check CHECK (endpoint = ANY (ARRAY[#{values}])) NOT VALID
    """)
  end
end
