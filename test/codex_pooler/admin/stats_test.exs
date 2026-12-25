defmodule CodexPooler.Admin.StatsTest do
  use CodexPooler.DataCase, async: false

  alias CodexPooler.Upstreams.Quota.RoutingQuotaSnapshot
  alias CodexPooler.Upstreams.Quota.Windows, as: QuotaWindows

  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures
  import CodexPooler.UnboxedFixture, only: [register_unboxed_cleanup!: 1]

  alias CodexPooler.Access.APIKey
  alias CodexPooler.Accounting.{Attempt, DailyRollup, DailyRollupCoverage, LedgerEntry, Request}
  alias CodexPooler.Accounting.Rollups
  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Admin.GatewayReadModel
  alias CodexPooler.Admin.Stats
  alias CodexPooler.Admin.Stats.Buckets
  alias CodexPooler.Admin.Stats.Kpis
  alias CodexPooler.Admin.Stats.Tables
  alias CodexPooler.Audit
  alias CodexPooler.Gateway.Persistence.{CodexSession, CodexTurn}
  alias CodexPooler.Jobs
  alias CodexPooler.Jobs.RuntimeStateCleanupWorker
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Quotas.Evidence
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Assignments.PoolAssignments
  alias CodexPooler.Upstreams.Schemas.{PoolUpstreamAssignment, UpstreamIdentity}
  alias Ecto.Adapters.SQL.Sandbox

  # Failure-detection budget for an expected message: a green run returns as
  # soon as the message arrives, so only a missing one spends it.
  @detection_timeout_ms 15_000

  test "turn KPI sums SQL status buckets rather than counting buckets" do
    buckets = [%{status: "succeeded", count: 12}, %{status: "failed", count: 3}, %{status: "interrupted", count: 2}, %{status: "in_progress", count: 4}]
    assert Kpis.turn_kpi(buckets) == %{value: 21, succeeded: 12, failed: 5, in_progress: 4}
  end

  # A turn has no rejected or cancelled status (`codex_turns_status_check`): only a
  # failed or an interrupted turn is a failed one.
  test "turn KPI counts as failed only the failed statuses a turn can have" do
    buckets = [%{status: "failed", count: 3}, %{status: "interrupted", count: 2}, %{status: "rejected", count: 1}, %{status: "cancelled", count: 1}]
    assert Kpis.turn_kpi(buckets).failed == 5
  end

  test "top_api_keys/2 retains the ten highest-ranked API keys" do
    # Given
    pool = pool_fixture(%{name: "Leaderboard pool"})

    api_keys =
      for index <- 1..11 do
        %{api_key: api_key} =
          active_api_key_fixture(pool, %{display_name: "Leaderboard key #{index}"})

        api_key
      end

    settlements =
      api_keys
      |> Enum.with_index(1)
      |> Enum.map(fn {api_key, index} ->
        %{
          api_key_id: api_key.id,
          pool_id: pool.id,
          request_count: index,
          total_tokens: index * 100,
          settled_cost_micros: index * 1_000
        }
      end)

    # When
    rows = Tables.top_api_keys(settlements, [pool])

    # Then
    expected_api_keys = Enum.drop(api_keys, 1)

    assert MapSet.new(rows, & &1.api_key_id) == MapSet.new(expected_api_keys, & &1.id)
  end

  test "baseline: upstream inventory keeps a zero-usage quota account visible" do
    quota_account = %{
      pool_upstream_assignment_id: "assignment-a",
      upstream_identity_id: "identity-a",
      assignment_label: "Primary upstream",
      assignment_status: "active",
      health_status: "active",
      upstream_label: "Account A",
      upstream_status: "active",
      state: :unknown
    }

    assert [
             %{
               upstream_identity_id: "identity-a",
               requests: 0,
               total_tokens: 0,
               settled_cost_micros: 0,
               quota_state: :unknown
             }
           ] = Tables.upstream_table([], [quota_account])
  end

  test "admin stats reports fresh provider-available zero-window accounts as available" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-windowless-available"})
    as_of = now()

    %{identity: identity} =
      upstream_assignment_fixture(pool, %{
        identity_metadata: %{
          "credential_epoch" => 1,
          "quota_account_availability" => %{
            "version" => 1,
            "state" => "available",
            "observed_at" => DateTime.to_iso8601(as_of),
            "credential_epoch" => 1
          }
        }
      })

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{
               "pool_id" => pool.id,
               "window" => "24h",
               as_of: as_of
             })

    assert dashboard.quota.summary.state == :available
    assert dashboard.quota.summary.available == 1

    assert [%{upstream_identity_id: id, state: :available, evidence_count: 0}] =
             dashboard.quota.accounts

    assert id == identity.id
  end

  test "deleted upstreams and removed assignments without usage in the window are absent from stats" do
    scope = owner_scope()
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: current} = upstream_assignment_fixture(pool)
    %{identity: deleted, assignment: deleted_assignment} = upstream_assignment_fixture(pool)
    %{identity: removed, assignment: removed_assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    before_window = DateTime.add(as_of, -2, :hour)

    insert_timed_usage!(pool, api_key, deleted_assignment, deleted, before_window, 40)
    insert_timed_usage!(pool, api_key, removed_assignment, removed, before_window, 60)
    assert {:ok, _} = Upstreams.soft_delete_account_for_scope(scope, deleted, %{})
    assert {:ok, _} = PoolAssignments.delete_pool_assignment(pool, removed_assignment)

    assert {:ok, dashboard} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert [%{upstream_identity_id: current_id, requests: 0, lifecycle_state: :current}] = dashboard.tables.upstreams
    assert current_id == current.id
    assert [%{upstream_identity_id: ^current_id}] = dashboard.quota.accounts
    assert dashboard.quota.summary.total == 1
    assert dashboard.kpis.tokens.total_tokens == 0
  end

  test "deleted upstream usage stays attributed while removed membership is scoped to selected pools" do
    scope = owner_scope()
    pool = pool_fixture()
    other_pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{api_key: other_key} = active_api_key_fixture(other_pool)
    %{identity: deleted, assignment: deleted_assignment} = upstream_assignment_fixture(pool)
    %{identity: shared, assignment: removed_assignment} = upstream_assignment_fixture(pool)

    assert {:ok, current_assignment} =
             PoolAssignments.create_pool_assignment(other_pool, shared, %{
               status: "active",
               health_status: "active",
               eligibility_status: "eligible"
             })

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = DateTime.add(as_of, -30, :minute)
    insert_timed_usage!(pool, api_key, deleted_assignment, deleted, occurred_at, 40)
    insert_timed_usage!(pool, api_key, removed_assignment, shared, occurred_at, 60)
    insert_timed_usage!(other_pool, other_key, current_assignment, shared, occurred_at, 20)
    assert {:ok, _} = Upstreams.soft_delete_account_for_scope(scope, deleted, %{})
    assert {:ok, _} = PoolAssignments.delete_pool_assignment(pool, removed_assignment)

    assert {:ok, selected} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})
    rows = Map.new(selected.tables.upstreams, &{&1.upstream_identity_id, &1})
    assert %{lifecycle_state: :deleted, requests: 1, total_tokens: 40, settled_cost_micros: 40, traffic_share_percent: 50.0} = rows[deleted.id]
    assert %{lifecycle_state: :removed, requests: 1, total_tokens: 60, settled_cost_micros: 60, traffic_share_percent: 50.0} = rows[shared.id]
    assert selected.quota.accounts == []
    assert selected.quota.summary.total == 0
    assert selected.kpis.tokens.total_tokens == 100

    assert {:ok, aggregate} = Stats.build_dashboard(scope, %{window: "1h", as_of: as_of})
    aggregate_rows = Map.new(aggregate.tables.upstreams, &{&1.upstream_identity_id, &1})
    assert %{lifecycle_state: :current, assignment_count: 1, status: "active", requests: 2, total_tokens: 80, traffic_share_percent: 66.7} = aggregate_rows[shared.id]
    assert %{lifecycle_state: :deleted, requests: 1, total_tokens: 40, traffic_share_percent: 33.3} = aggregate_rows[deleted.id]
    assert [%{pool_id: current_pool_id, upstream_identity_id: shared_id}] = aggregate.quota.accounts
    assert current_pool_id == other_pool.id
    assert shared_id == shared.id
    assert aggregate.kpis.tokens.total_tokens == 120
  end

  test "deleted upstream history in hidden pools cannot retain a zero row or change visible shares" do
    %{user: owner} = bootstrap_owner_fixture()
    owner_scope = Scope.for_user(owner)
    %{user: admin} = operator_fixture(owner, %{"email" => unique_user_email()})
    pool = pool_fixture()
    hidden_pool = pool_fixture()
    operator_pool_assignment_fixture(admin, pool, created_by_user_id: owner.id)
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{api_key: hidden_key} = active_api_key_fixture(hidden_pool)
    %{identity: visible, assignment: visible_assignment} = upstream_assignment_fixture(pool)
    %{identity: deleted} = upstream_assignment_fixture(pool)
    %{identity: hidden, assignment: hidden_assignment} = upstream_assignment_fixture(hidden_pool)

    assert {:ok, shared_hidden_assignment} =
             PoolAssignments.create_pool_assignment(hidden_pool, deleted, %{
               status: "active",
               health_status: "active",
               eligibility_status: "eligible"
             })

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = DateTime.add(as_of, -30, :minute)
    insert_timed_usage!(pool, api_key, visible_assignment, visible, occurred_at, 10)
    insert_timed_usage!(hidden_pool, hidden_key, shared_hidden_assignment, deleted, occurred_at, 100)
    insert_timed_usage!(hidden_pool, hidden_key, hidden_assignment, hidden, occurred_at, 200)
    assert {:ok, _} = Upstreams.soft_delete_account_for_scope(owner_scope, deleted, %{})
    assert {:ok, _} = Upstreams.soft_delete_account_for_scope(owner_scope, hidden, %{})

    assert {:ok, dashboard} = Stats.build_dashboard(Scope.for_user(admin), %{window: "1h", as_of: as_of})
    assert [%{upstream_identity_id: visible_id, requests: 1, total_tokens: 10, traffic_share_percent: 100.0}] = dashboard.tables.upstreams
    assert visible_id == visible.id
    assert dashboard.quota.summary.total == 1
    assert dashboard.kpis.tokens.total_tokens == 10
  end

  test "upstream_table/2 calculates shares and sorts by requests before tokens" do
    quota_accounts = [
      quota_account("identity-a", "Alpha upstream", "assignment-a"),
      quota_account("identity-b", "Beta upstream", "assignment-b")
    ]

    settlements = [
      settlement("identity-a", 2, 10),
      settlement("identity-b", 1, 100)
    ]

    assert [
             %{
               upstream_identity_id: "identity-a",
               requests: 2,
               total_tokens: 10,
               traffic_share_percent: 66.7
             },
             %{
               upstream_identity_id: "identity-b",
               requests: 1,
               total_tokens: 100,
               traffic_share_percent: 33.3
             }
           ] = Tables.upstream_table(settlements, quota_accounts)
  end

  test "upstream_table/2 uses normalized label and identity for stable ties" do
    quota_accounts = [
      quota_account("identity-b", "Same upstream", "assignment-b"),
      quota_account("identity-a", "Same upstream", "assignment-a")
    ]

    settlements = [
      settlement("identity-b", 1, 10),
      settlement("identity-a", 1, 10)
    ]

    assert [
             %{upstream_identity_id: "identity-a", traffic_share_percent: 50.0},
             %{upstream_identity_id: "identity-b", traffic_share_percent: 50.0}
           ] = Tables.upstream_table(settlements, quota_accounts)
  end

  test "upstream_table/2 returns zero shares for every zero-traffic identity" do
    quota_accounts = [
      quota_account("identity-b", "Beta upstream", "assignment-b"),
      quota_account("identity-a", "Alpha upstream", "assignment-a")
    ]

    assert [
             %{
               upstream_identity_id: "identity-a",
               requests: 0,
               traffic_share_percent: first_share
             },
             %{
               upstream_identity_id: "identity-b",
               requests: 0,
               traffic_share_percent: second_share
             }
           ] = Tables.upstream_table([], quota_accounts)

    assert first_share == 0.0
    assert second_share == 0.0
  end

  test "upstream_table/2 emits no Repo queries and retains zero-traffic inventory" do
    quota_accounts = [
      quota_account("identity-a", "Alpha upstream", "assignment-a"),
      quota_account("identity-b", "Beta upstream", "assignment-b")
    ]

    settlements = [settlement("identity-a", 2, 10)]

    {_result, outside_events} =
      collect_repo_query_events(fn -> Repo.query!("SELECT 1") end)

    assert [%{command: "SELECT", row_count: 1}] = outside_events

    {rows, table_events} =
      collect_repo_query_events(fn -> Tables.upstream_table(settlements, quota_accounts) end)

    assert table_events == []

    assert [
             %{upstream_identity_id: "identity-a", requests: 2, traffic_share_percent: 100.0},
             %{upstream_identity_id: "identity-b", requests: 0, traffic_share_percent: zero_share}
           ] = rows

    assert zero_share == 0.0
  end

  test "cache_rate_kpi/1 rounds cached input over positive input and handles zero states" do
    assert Kpis.cache_rate_kpi(%{input_tokens: 60, cached_input_tokens: 10}) == %{
             value: 16.7,
             cached_input_tokens: 10,
             input_tokens: 60
           }

    assert Kpis.cache_rate_kpi(%{input_tokens: 60, cached_input_tokens: 0}) == %{
             value: 0.0,
             cached_input_tokens: 0,
             input_tokens: 60
           }

    assert Kpis.cache_rate_kpi(%{input_tokens: 0, cached_input_tokens: 0}) == %{
             value: nil,
             cached_input_tokens: 0,
             input_tokens: 0
           }
  end

  test "build_dashboard/2 returns pool-scoped KPI, table, chart, session, and quota aggregates" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-primary", name: "Stats Primary"})
    other_pool = pool_fixture(%{slug: "stats-other", name: "Stats Other"})
    %{api_key: api_key} = active_api_key_fixture(pool, %{display_name: "Stats key"})
    %{api_key: other_api_key} = active_api_key_fixture(other_pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    now = now()

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        requested_model: "gpt-stats-mini",
        correlation_id: "stats-success",
        request_metadata: %{"safe_request" => "req-safe"}
      })

    attempt =
      request
      |> attempt_fixture(assignment)
      |> Ecto.Changeset.change(%{latency_ms: 500})
      |> Repo.update!()

    ledger_entry_fixture(request, %{
      attempt_id: attempt.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      input_tokens: 60,
      output_tokens: 30,
      total_tokens: 100,
      estimated_cost_micros: 1_500_000,
      settled_cost_micros: 750_000
    })
    |> Ecto.Changeset.change(%{cached_input_tokens: 10, reasoning_tokens: 10})
    |> Repo.update!()

    failed_request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        requested_model: "gpt-stats-mini",
        status: "failed",
        correlation_id: "stats-failed",
        response_status_code: 429
      })
      |> Ecto.Changeset.change(%{last_error_code: "upstream_rate_limited"})
      |> Repo.update!()

    _failed_attempt =
      failed_request
      |> attempt_fixture(assignment, %{status: "failed"})
      |> Ecto.Changeset.change(%{latency_ms: 1500, network_error_code: "upstream_rate_limited"})
      |> Repo.update!()

    _other_request =
      request_fixture(%{pool: other_pool, api_key: other_api_key}, %{
        requested_model: "gpt-other",
        correlation_id: "stats-other"
      })

    session = insert_active_session!(pool, api_key, now)
    insert_turn!(session, request, now, %{status: "succeeded"})
    insert_turn!(session, failed_request, now, %{status: "succeeded", turn_sequence: 2})
    insert_daily_rollup!(pool, api_key, now)
    upsert_primary_5h!(identity, now)

    assert {:ok, _audit_event} =
             Audit.record_system_event(%{
               pool_id: pool.id,
               action: "operator.update",
               target_type: "pool",
               target_id: pool.id,
               outcome: "success",
               occurred_at: now,
               details: %{"authorization" => "Bearer hidden", "safe" => "visible"}
             })

    assert {:ok, _job} = Jobs.enqueue_account_reconciliation(pool, assignment)

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{
               "pool_id" => pool.id,
               "window" => "24h",
               as_of: DateTime.add(now, 60, :second)
             })

    assert dashboard.selected_pool.name == "Stats Primary"
    assert dashboard.filters.pool_id == pool.id
    assert dashboard.kpis.requests.value == 2
    assert dashboard.kpis.requests.succeeded == 1
    assert dashboard.kpis.requests.failed == 1
    assert dashboard.kpis.success_rate.value == 50.0
    assert dashboard.kpis.tokens.total_tokens == 100
    assert dashboard.kpis.tokens.input_tokens == 60
    assert dashboard.kpis.tokens.cached_input_tokens == 10
    assert dashboard.kpis.tokens.output_tokens == 30
    assert dashboard.kpis.tokens.reasoning_tokens == 10
    assert dashboard.kpis.tokens_per_second.value == 50.0
    assert dashboard.kpis.settled_cost.status == "settled"
    assert dashboard.kpis.settled_cost.micros == 750_000
    assert Decimal.equal?(dashboard.kpis.settled_cost.usd, Decimal.new("0.750000"))
    assert dashboard.kpis.average_latency_ms.value == 1000
    assert dashboard.kpis.active_sessions.value == 1
    assert dashboard.kpis.turns.value == 2

    assert dashboard.kpis.cache_rate == %{
             value: 16.7,
             cached_input_tokens: 10,
             input_tokens: 60
           }

    refute Map.has_key?(dashboard.kpis, :quota_health)
    assert dashboard.quota.summary.state == :available

    assert [
             %{
               display_name: "Stats key",
               pool_name: "Stats Primary",
               requests: 1,
               total_tokens: 100
             }
           ] =
             dashboard.tables.top_api_keys

    assert [
             %{
               quota_state: :available,
               requests: 1,
               total_tokens: 100,
               traffic_share_percent: 100.0
             }
           ] =
             dashboard.tables.upstreams

    assert [%{error_code: "upstream_rate_limited", status: "failed"}] =
             dashboard.tables.recent_failures

    assert Enum.count(dashboard.charts.requests) == 25

    assert Enum.any?(
             dashboard.charts.tokens,
             &match?(
               %{
                 cached_input_tokens: 10,
                 input_tokens: 60,
                 output_tokens: 30,
                 reasoning_tokens: 10,
                 total_tokens: 100,
                 uncached_input_tokens: 50
               },
               &1
             )
           )

    assert Enum.any?(dashboard.charts.settled_cost, &(&1.settled_cost_micros == 750_000))
    assert [%{request_count: 1, total_tokens: 100}] = dashboard.tables.daily_rollups

    assert %{requests: 2, attempts: 2, settlements: 1, daily_rollups: 1, codex_turns: 2} =
             dashboard.sources

    assert Enum.any?(dashboard.tables.recent_activity, &(&1.type == :audit_event))
    assert Enum.any?(dashboard.tables.recent_activity, &(&1.type == :job))
    refute inspect(dashboard.tables.recent_activity) =~ "Bearer hidden"
  end

  test "stats request projection preserves exact bounds and all admitted status totals" do
    first_pool = pool_fixture(%{slug: "stats-request-projection-a"})
    second_pool = pool_fixture(%{slug: "stats-request-projection-b"})
    %{api_key: first_key} = active_api_key_fixture(first_pool)
    %{api_key: second_key} = active_api_key_fixture(second_pool)
    started_at = ~U[2026-08-14 11:34:56.000000Z]
    ended_at = ~U[2026-08-14 12:34:56.000000Z]

    for {pool, api_key, status, timestamp} <- [
          {first_pool, first_key, "succeeded", started_at},
          {first_pool, first_key, "failed", ~U[2026-08-14 11:50:00.000000Z]},
          {second_pool, second_key, "rejected", ~U[2026-08-14 12:10:00.000000Z]},
          {second_pool, second_key, "cancelled", ~U[2026-08-14 12:20:00.000000Z]},
          {second_pool, second_key, "accepted", ~U[2026-08-14 12:30:00.000000Z]},
          {second_pool, second_key, "in_progress", ended_at},
          {first_pool, first_key, "cancelled", ~U[2026-08-14 12:34:56.000001Z]}
        ] do
      request_fixture(%{pool: pool, api_key: api_key}, %{status: status})
      |> set_request_time!(timestamp)
    end

    {rows, query_events} =
      collect_repo_query_events(fn ->
        GatewayReadModel.stats_request_status_buckets_for_pool_ids(
          [first_pool.id, second_pool.id],
          started_at,
          ended_at,
          :hour
        )
      end)

    assert rows == [
             %{
               bucket: ~U[2026-08-14 11:00:00.000000Z],
               requests: 2,
               succeeded: 1,
               failed: 1,
               client_cancelled: 0,
               in_progress: 0
             },
             # `cancelled` is a status nothing writes: an admitted request, and no outcome.
             %{
               bucket: ~U[2026-08-14 12:00:00.000000Z],
               requests: 4,
               succeeded: 0,
               failed: 1,
               client_cancelled: 0,
               in_progress: 1
             }
           ]

    assert [projection_event] =
             Enum.filter(query_events, &(&1.projection == :stats_request_status_buckets))

    assert projection_event.command == "SELECT"
    assert projection_event.row_count == 2
    assert projection_event.source in [nil, "requests"]

    assert GatewayReadModel.stats_request_status_buckets_for_pool_ids(
             [first_pool.id, first_pool.id, second_pool.id],
             started_at,
             ended_at,
             :hour
           ) == rows

    assert [%{requests: 1, in_progress: 1}] =
             GatewayReadModel.stats_request_status_buckets_for_pool_ids(
               [second_pool.id],
               ended_at,
               ended_at,
               :hour
             )

    assert GatewayReadModel.stats_request_status_buckets_for_pool_ids(
             [first_pool.id],
             ended_at,
             started_at,
             :hour
           ) == []

    assert GatewayReadModel.stats_request_status_buckets_for_pool_ids(
             [first_pool.id],
             started_at,
             ended_at,
             :invalid
           ) == []

    assert GatewayReadModel.stats_request_status_buckets_for_pool_ids(
             [Ecto.UUID.generate()],
             started_at,
             ended_at,
             :hour
           ) == []

    assert GatewayReadModel.stats_request_status_buckets_for_pool_ids(
             [],
             started_at,
             ended_at,
             :hour
           ) == []

    assert GatewayReadModel.recent_failures_for_pool_ids(
             [first_pool.id],
             started_at,
             ended_at,
             0
           ) == []
  end

  @tag :stats_five_minutes
  test "one-hour stats aligns requests tokens cost and models on inclusive UTC five-minute slots" do
    scope = owner_scope()
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    model = model_fixture(pool, %{exposed_model_id: "sample-five-minute-model"})
    started_at = ~U[2026-01-10 23:12:30.123456Z]
    as_of = ~U[2026-01-11 00:12:30.123456Z]

    for {timestamp, tokens, usage_status} <- [
          {DateTime.add(started_at, -1, :microsecond), 1_000, "usage_known"},
          {started_at, 10, "usage_known"},
          {~U[2026-01-10 23:14:59.999999Z], 20, "usage_known"},
          {~U[2026-01-10 23:15:00.000000Z], 30, "usage_known"},
          {~U[2026-01-10 23:15:00.000001Z], 40, "usage_known"},
          {~U[2026-01-10 23:25:00.000000Z], 9_000, "usage_unknown"},
          {as_of, 50, "usage_known"},
          {DateTime.add(as_of, 1, :microsecond), 2_000, "usage_known"}
        ] do
      request = insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens, %{usage_status: usage_status})

      outcome =
        case tokens do
          10 -> %{status: "succeeded"}
          20 -> %{status: "failed", last_error_code: "client_disconnected"}
          30 -> %{status: "failed", last_error_code: "upstream_error"}
          40 -> %{status: "in_progress"}
          50 -> %{status: "succeeded"}
          _other -> %{status: "accepted"}
        end

      request |> Ecto.Changeset.change(Map.put(outcome, :model_id, model.id)) |> Repo.update!()
    end

    other_pool = pool_fixture()
    %{api_key: other_key} = active_api_key_fixture(other_pool)
    %{identity: other_identity, assignment: other_assignment} = upstream_assignment_fixture(other_pool)
    other_model = model_fixture(other_pool)
    insert_model_request_and_settlement!(other_pool, other_key, other_assignment, other_identity, other_model, as_of, total_tokens: 50_000)
    insert_hourly_model_usage_rollup!(pool, model, ~U[2026-01-10 23:00:00.000000Z], total_tokens: 99_999)
    labels = Enum.map(~w(23:10 23:15 23:20 23:25 23:30 23:35 23:40 23:45 23:50 23:55), &("2026-01-10T" <> &1 <> ":00Z")) ++ Enum.map(~w(00:00 00:05 00:10), &("2026-01-11T" <> &1 <> ":00Z"))
    expected_requests = [2, 2, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    expected_tokens = [30, 70, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 50]

    for zone <- ["UTC", "Asia/Kathmandu"] do
      Repo.query!("SELECT set_config('TimeZone', $1, true)", [zone])
      assert Repo.query!("SHOW TimeZone").rows == [[zone]]
      assert {:ok, dashboard} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})
      assert Enum.map(dashboard.charts.requests, & &1.bucket) == labels
      assert Enum.map(dashboard.charts.tokens, & &1.bucket) == labels
      assert Enum.map(dashboard.charts.settled_cost, & &1.bucket) == labels
      assert Enum.map(dashboard.charts.model_usage, & &1.bucket) == labels
      assert Enum.map(dashboard.charts.requests, & &1.requests) == expected_requests
      assert Enum.map(dashboard.charts.tokens, & &1.total_tokens) == expected_tokens
      assert Enum.map(dashboard.charts.settled_cost, & &1.settled_cost_micros) == expected_tokens
      assert Enum.map(dashboard.charts.model_usage, & &1.total_tokens) == expected_tokens
      assert hd(dashboard.charts.requests).succeeded == 1
      assert hd(dashboard.charts.requests).client_cancelled == 1
      assert Enum.at(dashboard.charts.requests, 1).failed == 1
      assert Enum.at(dashboard.charts.requests, 1).in_progress == 1
      assert dashboard.kpis.requests.value == 6
      assert dashboard.kpis.tokens.total_tokens == 150
      assert dashboard.kpis.settled_cost.micros == 150
      assert dashboard.sources.model_usage_source == :raw_settlement_buckets
      assert dashboard.sources.model_usage_rollup_source == nil
      assert dashboard.sources.model_usage_edge_source == nil
    end
  end

  test "stats labels cover both exact inclusive bounds while fixed labels retain their counts" do
    for {window, seconds, stats_count, pool_usage_count} <- [
          {:one_hour, 60 * 60, 13, 1},
          {:five_hours, 5 * 60 * 60, 6, 5},
          {:twenty_four_hours, 24 * 60 * 60, 25, 24},
          {:seven_days, 7 * 24 * 60 * 60, 8, 7}
        ] do
      ended_at = ~U[2026-08-14 08:55:00.000000Z]
      started_at = DateTime.add(ended_at, -seconds, :second)
      context = %{window: window, started_at: started_at, ended_at: ended_at}

      assert length(Buckets.stats_labels(context)) == stats_count
      assert length(Buckets.labels(context)) == pool_usage_count
      assert hd(Buckets.stats_labels(context)) == Buckets.label(started_at, window)
      assert List.last(Buckets.stats_labels(context)) == Buckets.label(ended_at, window)
    end

    aligned = %{
      window: :one_hour,
      started_at: ~U[2026-08-14 07:00:00.000000Z],
      ended_at: ~U[2026-08-14 08:00:00.000000Z]
    }

    assert length(Buckets.stats_labels(aligned)) == 13
  end

  test "dashboard consumes bounded request buckets and database-limited recent failures" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-request-dashboard"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    as_of = ~U[2026-08-14 08:55:00.000000Z]
    started_at = DateTime.add(as_of, -5, :hour)

    for {status, offset, error_code} <- [
          {"succeeded", 0, nil},
          {"failed", 1, "failure-1"},
          {"rejected", 2, "failure-2"},
          {"cancelled", 3, "failure-3"},
          {"failed", 4, "failure-4"},
          {"rejected", 5, "failure-5"},
          {"failed", 6, "failure-6"},
          {"accepted", 7, nil},
          {"in_progress", 8, nil}
        ] do
      request_fixture(%{pool: pool, api_key: api_key}, %{
        status: status,
        last_error_code: error_code,
        response_status_code: if(status == "succeeded", do: 200, else: 500)
      })
      |> set_request_time!(DateTime.add(started_at, offset * 30, :minute))
    end

    {recent_failures, recent_events} =
      collect_repo_query_events(fn ->
        GatewayReadModel.recent_failures_for_pool_ids([pool.id], started_at, as_of, 5)
      end)

    assert length(recent_failures) == 5

    # failure-3 is the `cancelled` request, a status nothing writes: no failure.
    assert Enum.map(recent_failures, & &1.error_code) ==
             ["failure-6", "failure-5", "failure-4", "failure-2", "failure-1"]

    assert Enum.all?(recent_failures, fn row ->
             Map.keys(row) |> Enum.sort() ==
               [
                 :admitted_at,
                 :endpoint,
                 :error_code,
                 :id,
                 :pool_id,
                 :requested_model,
                 :response_status_code,
                 :status,
                 :transport
               ]
           end)

    assert [%{projection: :stats_recent_failures, row_count: 5}] =
             Enum.filter(recent_events, &(&1.projection == :stats_recent_failures))

    {dashboard_result, dashboard_events} =
      collect_repo_query_events(fn ->
        Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h", as_of: as_of})
      end)

    assert {:ok, dashboard} = dashboard_result
    assert dashboard.kpis.requests == %{value: 9, succeeded: 1, failed: 5, client_cancelled: 0, in_progress: 1}
    assert dashboard.kpis.success_rate == %{value: 16.7, unit: "percent", client_cancelled: 0}
    assert dashboard.sources.requests == 9
    assert Enum.sum(Enum.map(dashboard.charts.requests, & &1.requests)) == 9
    assert length(dashboard.charts.requests) == 6
    assert length(dashboard.tables.recent_failures) == 5
    assert Enum.any?(dashboard.empty_states, &(&1.code == :no_usage))
    refute Enum.any?(dashboard.empty_states, &(&1.code == :no_requests))
    assert dashboard.kpis.tokens.total_tokens == 0
    assert Enum.any?(dashboard.charts.requests, &(&1.requests > 0 and &1.requests == &1.failed))

    assert [%{row_count: request_rows}] =
             Enum.filter(
               dashboard_events,
               &(&1.projection == :stats_request_status_buckets)
             )

    assert request_rows <= 6

    assert [%{row_count: 5}] =
             Enum.filter(dashboard_events, &(&1.projection == :stats_recent_failures))

    refute Enum.any?(dashboard_events, fn event ->
             event.source == "requests" and is_nil(event.projection) and event.row_count > 6
           end)
  end

  test "dashboard request reads use only the bounded Stats projections" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-projection-only"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    as_of = ~U[2026-08-14 08:55:00.000000Z]

    request_fixture(%{pool: pool, api_key: api_key}, %{status: "succeeded"})
    |> set_request_time!(DateTime.add(as_of, -10, :minute))

    {dashboard_result, query_events} =
      collect_repo_query_events(fn ->
        Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})
      end)

    assert {:ok, dashboard} = dashboard_result
    assert dashboard.kpis.requests.value == 1

    request_events = Enum.filter(query_events, &(&1.source == "requests"))

    assert Enum.map(request_events, & &1.projection) == [
             :stats_request_status_buckets,
             :stats_recent_failures
           ]

    refute Enum.any?(request_events, &is_nil(&1.projection))
  end

  # A client cancellation is recorded `failed` with `client_disconnected` (499
  # on a websocket, the 200 an HTTP stream had already sent): the dashboard
  # counts it apart, outside the failures, the success rate's base and the
  # recent failures, while a Pooler-side 499 stays a failure (findings#292).
  test "client cancellations are counted apart from failures, the success rate and the recent failures" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-client-cancelled"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    as_of = ~U[2026-08-14 08:55:00.000000Z]

    for {status, code, status_code, transport, minutes} <- [
          {"succeeded", nil, 200, "http_json", 50},
          {"succeeded", nil, 200, "http_json", 45},
          {"succeeded", nil, 200, "http_json", 40},
          {"failed", "client_disconnected", 499, "websocket", 30},
          {"failed", "client_disconnected", 200, "http_sse", 20},
          {"failed", "owner_drained", 499, "websocket", 10}
        ] do
      request_fixture(%{pool: pool, api_key: api_key}, %{status: status, last_error_code: code, response_status_code: status_code, transport: transport})
      |> set_request_time!(DateTime.add(as_of, -minutes, :minute))
    end

    assert {:ok, dashboard} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    # Counted as failures, the two cancellations made 3 failed and 50.0%.
    assert dashboard.kpis.requests == %{value: 6, succeeded: 3, failed: 1, client_cancelled: 2, in_progress: 0}
    assert dashboard.kpis.success_rate == %{value: 75.0, unit: "percent", client_cancelled: 2}
    assert Enum.sum(Enum.map(dashboard.charts.requests, & &1.client_cancelled)) == 2
    assert Enum.sum(Enum.map(dashboard.charts.requests, & &1.failed)) == 1
    assert Enum.map(dashboard.tables.recent_failures, & &1.error_code) == ["owner_drained"]
  end

  test "failed-only request buckets do not invent settled usage" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-failed-only"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    as_of = ~U[2026-08-14 08:55:00.000000Z]

    request_fixture(%{pool: pool, api_key: api_key}, %{
      status: "failed",
      last_error_code: "bounded_failure"
    })
    |> set_request_time!(DateTime.add(as_of, -10, :minute))

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert dashboard.kpis.requests == %{value: 1, succeeded: 0, failed: 1, client_cancelled: 0, in_progress: 0}
    assert Enum.sum(Enum.map(dashboard.charts.requests, & &1.requests)) == 1
    assert dashboard.kpis.tokens.total_tokens == 0
    assert Enum.sum(Enum.map(dashboard.charts.tokens, & &1.total_tokens)) == 0
    assert Enum.any?(dashboard.empty_states, &(&1.code == :no_usage))
    refute Enum.any?(dashboard.empty_states, &(&1.code == :no_requests))
  end

  test "stats request query count and returned cardinality stay invariant as volume grows" do
    scope = owner_scope()
    as_of = ~U[2026-08-14 08:55:00.000000Z]
    started_at = DateTime.add(as_of, -5, :hour)

    results =
      for {suffix, request_count} <- [{"small", 8}, {"large", 80}] do
        pool = pool_fixture(%{slug: "stats-cardinality-#{suffix}"})
        %{api_key: api_key} = active_api_key_fixture(pool)

        for index <- 0..(request_count - 1) do
          timestamp = DateTime.add(started_at, rem(index, 6) * 50, :minute)

          request_fixture(%{pool: pool, api_key: api_key}, %{status: "succeeded"})
          |> set_request_time!(timestamp)
        end

        {dashboard_result, query_events} =
          collect_repo_query_events(fn ->
            Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h", as_of: as_of})
          end)

        assert {:ok, dashboard} = dashboard_result
        assert dashboard.kpis.requests.value == request_count
        assert Enum.sum(Enum.map(dashboard.charts.requests, & &1.requests)) == request_count

        projection_events =
          Enum.filter(query_events, fn event ->
            event.projection in [:stats_request_status_buckets, :stats_recent_failures]
          end)

        assert Enum.map(projection_events, & &1.projection) == [
                 :stats_request_status_buckets,
                 :stats_recent_failures
               ]

        assert Enum.map(projection_events, & &1.row_count) == [6, 0]
        {request_count, projection_events}
      end

    assert Enum.map(results, fn {_count, events} -> length(events) end) == [2, 2]
  end

  test "build_dashboard/2 sorts upstream usage by tokens descending" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-upstream-sort", name: "Stats Upstream Sort"})
    %{api_key: api_key} = active_api_key_fixture(pool)

    %{identity: low_identity, assignment: low_assignment} =
      upstream_assignment_fixture(pool, %{assignment_label: "Low upstream"})

    %{identity: high_identity, assignment: high_assignment} =
      upstream_assignment_fixture(pool, %{assignment_label: "High upstream"})

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]

    insert_timed_usage!(pool, api_key, low_assignment, low_identity, occurred_at, 10)
    insert_timed_usage!(pool, api_key, high_assignment, high_identity, occurred_at, 90)

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert [
             %{assignment_label: "High upstream", total_tokens: 90},
             %{assignment_label: "Low upstream", total_tokens: 10}
           ] = dashboard.tables.upstreams
  end

  test "build_dashboard/2 collapses repeated assignments for the same upstream identity" do
    scope = owner_scope()
    first_pool = pool_fixture(%{slug: "stats-shared-upstream-a", name: "Stats Shared A"})
    second_pool = pool_fixture(%{slug: "stats-shared-upstream-b", name: "Stats Shared B"})
    third_pool = pool_fixture(%{slug: "stats-shared-label", name: "Stats Shared Label"})
    %{api_key: first_api_key} = active_api_key_fixture(first_pool)
    %{api_key: second_api_key} = active_api_key_fixture(second_pool)
    %{api_key: third_api_key} = active_api_key_fixture(third_pool)

    %{identity: shared_identity, assignment: first_assignment} =
      upstream_assignment_fixture(first_pool, %{
        account_label: "Shared account",
        assignment_label: "Pool A custom label"
      })

    assert {:ok, second_assignment} =
             PoolAssignments.create_pool_assignment(second_pool, shared_identity, %{
               assignment_label: "Pool B custom label",
               status: "active",
               health_status: "active",
               eligibility_status: "eligible"
             })

    %{identity: same_label_identity, assignment: same_label_assignment} =
      upstream_assignment_fixture(third_pool, %{
        account_label: "Shared account",
        assignment_label: "Pool A custom label"
      })

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]

    insert_timed_usage!(
      first_pool,
      first_api_key,
      first_assignment,
      shared_identity,
      occurred_at,
      40
    )

    insert_timed_usage!(
      second_pool,
      second_api_key,
      second_assignment,
      shared_identity,
      occurred_at,
      60
    )

    insert_timed_usage!(
      third_pool,
      third_api_key,
      same_label_assignment,
      same_label_identity,
      occurred_at,
      25
    )

    assert {:ok, dashboard} = Stats.build_dashboard(scope, %{window: "1h", as_of: as_of})

    assert [
             %{
               upstream_identity_id: shared_identity_id,
               assignment_label: nil,
               upstream_label: "Shared account",
               status: "active",
               assignment_count: 2,
               requests: 2,
               total_tokens: 100,
               traffic_share_percent: 66.7
             },
             %{
               upstream_identity_id: same_label_identity_id,
               assignment_label: "Pool A custom label",
               upstream_label: "Shared account",
               assignment_count: 1,
               requests: 1,
               total_tokens: 25,
               traffic_share_percent: 33.3
             }
           ] = dashboard.tables.upstreams

    assert shared_identity_id == shared_identity.id
    assert same_label_identity_id == same_label_identity.id
  end

  test "build_dashboard/2 returns hourly model usage top five plus Other for sub-day windows" do
    %{user: owner} = bootstrap_owner_fixture()
    %{user: admin} = operator_fixture(owner, %{"email" => unique_user_email()})
    scope = Scope.for_user(admin)

    pool = pool_fixture(%{slug: "stats-model-usage", name: "Stats Model Usage"})
    hidden_pool = pool_fixture(%{slug: "stats-model-hidden", name: "Stats Model Hidden"})
    operator_pool_assignment_fixture(admin, pool, created_by_user_id: owner.id)

    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    %{api_key: hidden_api_key} = active_api_key_fixture(hidden_pool)

    %{identity: hidden_identity, assignment: hidden_assignment} =
      upstream_assignment_fixture(hidden_pool)

    as_of = ~U[2026-01-10 12:34:56.000000Z]
    current_bucket = truncate_to_hour(as_of)
    previous_bucket = DateTime.add(current_bucket, -1, :hour)
    before_window_bucket = DateTime.add(current_bucket, -6, :hour)
    after_window_bucket = DateTime.add(current_bucket, 1, :hour)

    m55 =
      model_fixture(pool, %{
        exposed_model_id: "gpt-6.1-sol",
        display_name: "Display name must not label gpt-6.1-sol"
      })

    m54 =
      model_fixture(pool, %{
        exposed_model_id: "gpt-6-luna",
        display_name: "Display name must not label gpt-6-luna"
      })

    m53 = model_fixture(pool, %{exposed_model_id: "gpt-5.3"})
    m50 = model_fixture(pool, %{exposed_model_id: "gpt-5.0"})
    m51 = model_fixture(pool, %{exposed_model_id: "gpt-5.1"})
    m41 = model_fixture(pool, %{exposed_model_id: "gpt-4.1"})
    zero = model_fixture(pool, %{exposed_model_id: "gpt-zero"})

    hidden_model =
      model_fixture(hidden_pool, %{
        exposed_model_id: "gpt-hidden-internal",
        display_name: "Hidden display name must not leak"
      })

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m55,
      current_bucket,
      total_tokens: 900,
      input_tokens: 600,
      cached_input_tokens: 100,
      output_tokens: 200,
      reasoning_tokens: 100,
      request_count: 1,
      estimated_cost_micros: 901_000,
      settled_cost_micros: 899_000,
      ledger_total_tokens: 9
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m54,
      current_bucket,
      total_tokens: 700,
      request_count: 7,
      ledger_total_tokens: 7
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m53,
      previous_bucket,
      total_tokens: 700,
      request_count: 3,
      ledger_total_tokens: 7
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m50,
      current_bucket,
      total_tokens: 400,
      request_count: 5,
      ledger_total_tokens: 4
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m51,
      current_bucket,
      total_tokens: 400,
      request_count: 5,
      ledger_total_tokens: 4
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      m41,
      current_bucket,
      total_tokens: 50,
      request_count: 1,
      ledger_total_tokens: 1
    )

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      zero,
      current_bucket,
      total_tokens: 0,
      request_count: 1,
      ledger_total_tokens: 0
    )

    insert_hourly_model_usage_rollup!(
      pool,
      m55,
      before_window_bucket,
      total_tokens: 999,
      request_count: 9
    )

    insert_hourly_model_usage_rollup!(
      pool,
      m55,
      after_window_bucket,
      total_tokens: 888,
      request_count: 8
    )

    insert_hourly_model_usage!(
      hidden_pool,
      hidden_api_key,
      hidden_assignment,
      hidden_identity,
      hidden_model,
      current_bucket,
      total_tokens: 10_000,
      request_count: 10,
      ledger_total_tokens: 10_000
    )

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{window: "5h", as_of: as_of})

    model_usage = Map.fetch!(dashboard.charts, :model_usage)

    assert model_usage_series_order(model_usage) == [
             "gpt-5.3",
             "gpt-6.1-sol",
             "gpt-6-luna",
             "gpt-5.0",
             "gpt-5.1",
             "Other"
           ]

    assert model_usage_total(model_usage, "gpt-6.1-sol") == 9
    assert model_usage_total(model_usage, "Other") == 1
    assert model_usage_bucket_labels(model_usage) == hourly_bucket_labels(as_of, 6)
    assert length(model_usage) <= 6 * 6

    assert_model_usage_point!(model_usage, "gpt-6.1-sol", hourly_bucket(current_bucket), %{
      request_count: 1,
      input_tokens: 9,
      cached_input_tokens: 0,
      output_tokens: 0,
      reasoning_tokens: 0,
      total_tokens: 9,
      estimated_cost_micros: 0,
      settled_cost_micros: 0
    })

    rendered = inspect(model_usage)

    refute rendered =~ "Display name must not label"
    refute rendered =~ "gpt-hidden-internal"
    refute rendered =~ "Hidden display name must not leak"
    refute rendered =~ "gpt-zero"
    refute rendered =~ hourly_bucket(before_window_bucket)
    refute rendered =~ hourly_bucket(after_window_bucket)

    assert dashboard.sources.model_usage_source == :hourly_model_usage_rollups_with_exact_edges
    assert dashboard.sources.model_usage_rows == length(model_usage)
  end

  test "build_dashboard/2 omits Other when non-top model rows have no positive tokens" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-model-no-other", name: "Stats Model No Other"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    bucket = truncate_to_hour(as_of)

    positive_models =
      for {code, tokens} <- [
            {"gpt-no-other-5", 500},
            {"gpt-no-other-4", 400},
            {"gpt-no-other-3", 300},
            {"gpt-no-other-2", 200},
            {"gpt-no-other-1", 100}
          ] do
        {model_fixture(pool, %{exposed_model_id: code}), tokens}
      end

    zero_model = model_fixture(pool, %{exposed_model_id: "gpt-no-other-zero"})

    for {model, tokens} <- positive_models do
      insert_hourly_model_usage!(
        pool,
        api_key,
        assignment,
        identity,
        model,
        bucket,
        total_tokens: tokens,
        request_count: 1,
        ledger_total_tokens: 1
      )
    end

    insert_hourly_model_usage!(
      pool,
      api_key,
      assignment,
      identity,
      zero_model,
      bucket,
      total_tokens: 0,
      request_count: 1,
      ledger_total_tokens: 0
    )

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    model_usage = Map.fetch!(dashboard.charts, :model_usage)

    refute "Other" in model_usage_series_order(model_usage)
    refute inspect(model_usage) =~ "gpt-no-other-zero"
  end

  test "build_dashboard/2 returns daily model usage for seven day windows" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-model-daily", name: "Stats Model Daily"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    today = DateTime.to_date(as_of)
    first_visible_date = Date.add(today, -6)
    in_range_date = Date.add(today, -2)
    out_of_range_date = Date.add(today, -8)

    model =
      model_fixture(pool, %{
        exposed_model_id: "gpt-6.1-sol-daily",
        display_name: "Daily display name must not label"
      })

    other_model = model_fixture(pool, %{exposed_model_id: "gpt-4.1-daily"})

    insert_daily_model_rollup!(
      pool,
      model,
      first_visible_date,
      total_tokens: 111,
      input_tokens: 70,
      cached_input_tokens: 10,
      output_tokens: 25,
      reasoning_tokens: 16,
      request_count: 2,
      estimated_cost_micros: 45_000,
      settled_cost_micros: 40_000
    )

    insert_daily_model_rollup!(
      pool,
      model,
      in_range_date,
      total_tokens: 321,
      input_tokens: 200,
      cached_input_tokens: 20,
      output_tokens: 80,
      reasoning_tokens: 41,
      request_count: 3,
      estimated_cost_micros: 123_000,
      settled_cost_micros: 120_000
    )

    insert_daily_model_rollup!(
      pool,
      other_model,
      out_of_range_date,
      total_tokens: 999,
      request_count: 9
    )

    insert_model_request_and_settlement!(
      pool,
      api_key,
      assignment,
      identity,
      model,
      DateTime.new!(in_range_date, ~T[10:00:00], "Etc/UTC"),
      total_tokens: 3
    )

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "7d", as_of: as_of})

    model_usage = Map.fetch!(dashboard.charts, :model_usage)

    assert model_usage_series_order(model_usage) == ["gpt-6.1-sol-daily"]
    assert model_usage_bucket_labels(model_usage) == daily_bucket_labels(as_of, 8)
    assert length(model_usage) <= 8

    assert_model_usage_point!(model_usage, "gpt-6.1-sol-daily", Date.to_iso8601(in_range_date), %{
      request_count: 3,
      input_tokens: 200,
      cached_input_tokens: 20,
      output_tokens: 80,
      reasoning_tokens: 41,
      total_tokens: 321,
      estimated_cost_micros: 123_000,
      settled_cost_micros: 120_000
    })

    assert_model_usage_point!(
      model_usage,
      "gpt-6.1-sol-daily",
      Date.to_iso8601(first_visible_date),
      %{
        request_count: 2,
        input_tokens: 70,
        cached_input_tokens: 10,
        output_tokens: 25,
        reasoning_tokens: 16,
        total_tokens: 111,
        estimated_cost_micros: 45_000,
        settled_cost_micros: 40_000
      }
    )

    rendered = inspect(model_usage)

    refute rendered =~ "Daily display name must not label"
    refute rendered =~ "gpt-4.1-daily"
    refute rendered =~ Date.to_iso8601(out_of_range_date)

    assert dashboard.sources.model_usage_source == :daily_model_rollups_with_exact_edges
    assert dashboard.sources.model_usage_rows == length(model_usage)
  end

  test "dashboard model series reconcile exact assigned-model edges and expose temporal confidence" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-model-exact-edges"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    model = model_fixture(pool, %{exposed_model_id: "gpt-stats-exact"})
    as_of = ~U[2026-08-14 12:45:00.000000Z]
    started_at = DateTime.add(as_of, -5, :hour)

    for {occurred_at, tokens} <- [
          {started_at, 10},
          {~U[2026-08-14 08:10:00.000000Z], 20},
          {as_of, 30},
          {DateTime.add(as_of, 1, :microsecond), 4_000}
        ] do
      insert_model_request_and_settlement!(
        pool,
        api_key,
        assignment,
        identity,
        model,
        occurred_at,
        total_tokens: tokens
      )
    end

    insert_hourly_model_usage_rollup!(pool, model, ~U[2026-08-14 08:00:00.000000Z], total_tokens: 20)

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h", as_of: as_of})

    model_usage = dashboard.charts.model_usage
    assert model_usage_total(model_usage, "gpt-stats-exact") == 60
    assert dashboard.kpis.tokens.total_tokens == 60
    assert dashboard.sources.model_usage_source == :hourly_model_usage_rollups_with_exact_edges
    assert dashboard.sources.model_usage_rollup_source == :hourly_model_usage_rollups
    assert dashboard.sources.model_usage_edge_source == :raw_settlement_edges
    assert dashboard.sources.model_usage_confidence == :temporal_containment_only
  end

  test "empty selected period returns typed empty states and unavailable KPI values" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-empty", name: "Stats Empty"})
    upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert dashboard.kpis.requests == %{value: 0, succeeded: 0, failed: 0, client_cancelled: 0, in_progress: 0}
    assert dashboard.kpis.success_rate == %{value: nil, unit: "percent", client_cancelled: 0}
    assert dashboard.kpis.tokens.total_tokens == 0
    assert dashboard.kpis.tokens_per_second == %{value: nil, unit: "tokens/second"}
    assert dashboard.kpis.settled_cost == %{status: "unavailable", micros: 0, usd: nil}
    assert dashboard.kpis.average_latency_ms == %{value: nil, unit: "ms"}
    assert dashboard.kpis.turns == %{value: 0, succeeded: 0, failed: 0, in_progress: 0}
    assert dashboard.quota.summary.state == :unknown
    assert Enum.map(dashboard.empty_states, & &1.code) == [:no_requests, :no_usage]

    labels = Enum.map(~w(11:00 11:05 11:10 11:15 11:20 11:25 11:30 11:35 11:40 11:45 11:50 11:55 12:00), &("2026-01-10T" <> &1 <> ":00Z"))
    assert Enum.map(dashboard.charts.requests, & &1.bucket) == labels
    assert Enum.all?(dashboard.charts.requests, &(&1.requests == 0 and &1.succeeded == 0 and &1.failed == 0 and &1.client_cancelled == 0 and &1.in_progress == 0))
    assert Enum.map(dashboard.charts.tokens, & &1.bucket) == labels
    assert Enum.all?(dashboard.charts.tokens, &(&1.total_tokens == 0))
    assert Map.fetch!(dashboard.charts, :model_usage) == []
  end

  test "empty scoped dashboard returns an empty model usage chart" do
    %{user: owner} = bootstrap_owner_fixture()
    %{user: admin} = operator_fixture(owner, %{"email" => unique_user_email()})
    hidden_pool = pool_fixture(%{slug: "stats-model-empty-hidden", name: "Stats Empty Hidden"})
    hidden_model = model_fixture(hidden_pool, %{exposed_model_id: "gpt-hidden-empty"})

    insert_hourly_model_usage_rollup!(
      hidden_pool,
      hidden_model,
      ~U[2026-01-10 12:00:00.000000Z],
      total_tokens: 500,
      request_count: 5
    )

    admin_scope = Scope.for_user(admin)

    assert {:ok, dashboard} =
             Stats.build_dashboard(admin_scope, %{
               window: "1h",
               as_of: ~U[2026-01-10 12:00:00.000000Z]
             })

    assert dashboard.filters.pool_options == []
    assert dashboard.charts.requests == []
    assert dashboard.charts.tokens == []
    assert dashboard.charts.settled_cost == []
    assert Map.fetch!(dashboard.charts, :model_usage) == []
  end

  test "dashboard activity sources use full-window counts while recent activity remains capped" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-activity-counts", name: "Stats Activity Counts"})
    started_at = ~U[2026-06-02 10:00:00.000000Z]
    ended_at = ~U[2026-06-02 11:00:00.000000Z]

    for index <- 1..12 do
      insert_activity_audit_event!(pool, DateTime.add(started_at, index, :minute))
    end

    for index <- 1..11 do
      insert_activity_job!(pool, DateTime.add(started_at, 20 + index, :minute))
    end

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: ended_at})

    assert dashboard.sources.audit_events == 12
    assert dashboard.sources.jobs == 11
    assert length(dashboard.tables.recent_activity) == 10
    assert Enum.all?(dashboard.tables.recent_activity, &(&1.type in [:audit_event, :job]))
  end

  test "missing daily rollups still falls back to raw request and ledger data" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-rollup-fallback", name: "Stats Rollup Fallback"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{correlation_id: "stats-raw-fallback"})
      |> set_request_time!(occurred_at)

    attempt =
      request
      |> attempt_fixture(assignment)
      |> set_attempt_time!(occurred_at, %{latency_ms: 250})

    ledger_entry_fixture(request, %{
      attempt_id: attempt.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      total_tokens: 42,
      input_tokens: 30,
      output_tokens: 12,
      estimated_cost_micros: 420_000,
      settled_cost_micros: 210_000
    })
    |> set_ledger_time!(occurred_at)

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert dashboard.kpis.requests.value == 1
    assert dashboard.kpis.tokens.total_tokens == 42
    assert dashboard.kpis.settled_cost.micros == 210_000
    assert dashboard.tables.daily_rollups == []
    assert dashboard.sources.daily_rollups == 0
    assert dashboard.sources.usage_source == :raw_ledger_fallback
  end

  @tag :pool_five_minutes
  test "pool one-hour traffic zero-fills UTC five-minute slots without losing inclusive edges" do
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 16:12:30.123456Z]
    started_at = ~U[2026-01-10 15:12:30.123456Z]

    for {timestamp, tokens} <- [
          {DateTime.add(started_at, -1, :microsecond), 1_000},
          {started_at, 10},
          {~U[2026-01-10 15:14:59.999999Z], 20},
          {~U[2026-01-10 15:15:00.000000Z], 30},
          {~U[2026-01-10 15:15:00.000001Z], 40},
          {~U[2026-01-10 15:20:00.000000Z], 50},
          {as_of, 60},
          {DateTime.add(as_of, 1, :microsecond), 2_000}
        ] do
      insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens)
    end

    insert_timed_usage!(pool, api_key, assignment, identity, ~U[2026-01-10 15:25:00.000000Z], 9_000, %{usage_status: "usage_unknown"})
    other_pool = pool_fixture()
    %{api_key: other_key} = active_api_key_fixture(other_pool)
    %{identity: other_identity, assignment: other_assignment} = upstream_assignment_fixture(other_pool)
    insert_timed_usage!(other_pool, other_key, other_assignment, other_identity, as_of, 5_000)

    labels = Enum.map(~w(15:10 15:15 15:20 15:25 15:30 15:35 15:40 15:45 15:50 15:55 16:00 16:05 16:10), &("2026-01-10T" <> &1 <> ":00Z"))
    requests = [2, 2, 1, 1, 0, 0, 0, 0, 0, 0, 0, 0, 1]
    tokens = [30, 70, 50, 0, 0, 0, 0, 0, 0, 0, 0, 0, 60]

    for zone <- ["UTC", "Asia/Kathmandu"] do
      Repo.query!("SELECT set_config('TimeZone', $1, true)", [zone])
      assert Repo.query!("SHOW TimeZone").rows == [[zone]]
      metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: "1h")[pool.id]

      assert metrics.request_count == 7
      assert metrics.total_tokens == 210
      assert metrics.request_histogram == Enum.zip_with(labels, requests, &%{bucket: &1, requests: &2})
      assert metrics.token_histogram == Enum.zip_with(labels, tokens, &%{bucket: &1, total_tokens: &2})
      assert Enum.sum_by(metrics.request_histogram, & &1.requests) == metrics.request_count
      assert Enum.sum_by(metrics.token_histogram, & &1.total_tokens) == metrics.total_tokens
    end
  end

  @tag :pool_five_minutes
  test "pool one-hour histogram uses its custom start independently of summary bounds" do
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 16:12:30.000000Z]
    histogram_started_at = ~U[2026-01-10 15:47:31.000000Z]

    for {timestamp, tokens} <- [{~U[2026-01-10 15:20:00.000000Z], 10}, {DateTime.add(histogram_started_at, -1, :microsecond), 20}, {histogram_started_at, 30}, {as_of, 40}, {DateTime.add(as_of, 1, :microsecond), 5_000}] do
      insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens)
    end

    result = Stats.pool_usage_by_pool_ids([pool.id], as_of: as_of, traffic_window: "1h", histogram_started_at: histogram_started_at, histogram_pool_ids: [pool.id])
    summary = result.summary_by_pool_id[pool.id]
    histogram = result.histogram_by_pool_id[pool.id]
    labels = Enum.map(~w(15:45 15:50 15:55 16:00 16:05 16:10), &("2026-01-10T" <> &1 <> ":00Z"))

    assert summary.request_count == 4
    assert summary.total_tokens == 100
    assert histogram.request_histogram == Enum.zip_with(labels, [1, 0, 0, 0, 0, 1], &%{bucket: &1, requests: &2})
    assert histogram.token_histogram == Enum.zip_with(labels, [30, 0, 0, 0, 0, 40], &%{bucket: &1, total_tokens: &2})
  end

  @tag :pool_partial_hour
  test "pool rolling hour includes persisted requests and settlements from its first partial hour" do
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 16:10:00.000000Z]

    insert_timed_usage!(pool, api_key, assignment, identity, ~U[2026-01-10 15:20:00.000000Z], 30)
    insert_timed_usage!(pool, api_key, assignment, identity, ~U[2026-01-10 16:05:00.000000Z], 70)

    metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: "1h")[pool.id]

    assert metrics.request_count == 2
    assert metrics.total_tokens == 100
    assert Enum.sum_by(metrics.request_histogram, & &1.requests) == metrics.request_count
    assert Enum.sum_by(metrics.token_histogram, & &1.total_tokens) == metrics.total_tokens
  end

  for {window, hours} <- [{"1h", 1}, {"5h", 5}, {"24h", 24}] do
    @tag :pool_partial_hour
    test "pool #{window} histograms preserve inclusive rolling boundaries and partial buckets" do
      pool = pool_fixture()
      %{api_key: api_key} = active_api_key_fixture(pool)
      %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
      as_of = ~U[2026-01-10 16:10:00.000000Z]
      started_at = DateTime.add(as_of, -unquote(hours), :hour)

      for {timestamp, tokens} <- [
            {DateTime.add(started_at, -1, :microsecond), 1_000},
            {started_at, 10},
            {DateTime.add(started_at, 10, :minute), 20},
            {DateTime.add(as_of, -5, :minute), 30},
            {as_of, 40},
            {DateTime.add(as_of, 1, :microsecond), 2_000}
          ] do
        insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens)
      end

      metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: unquote(window))[pool.id]

      assert metrics.request_count == 4
      assert metrics.total_tokens == 100

      if unquote(window) == "1h" do
        assert length(metrics.request_histogram) == 13
        assert hd(metrics.request_histogram).requests == 1
        assert List.last(metrics.request_histogram).requests == 1
        assert hd(metrics.token_histogram).total_tokens == 10
        assert List.last(metrics.token_histogram).total_tokens == 40
      else
        assert length(metrics.request_histogram) == unquote(hours) + 1
        assert hd(metrics.request_histogram).requests == 2
        assert List.last(metrics.request_histogram).requests == 2
        assert hd(metrics.token_histogram).total_tokens == 30
        assert List.last(metrics.token_histogram).total_tokens == 70
      end

      assert Enum.sum_by(metrics.request_histogram, & &1.requests) == metrics.request_count
      assert Enum.sum_by(metrics.token_histogram, & &1.total_tokens) == metrics.total_tokens
    end
  end

  @tag :pool_five_minutes
  @tag :pool_partial_hour
  test "pool five-minute histogram includes exact aligned start and end buckets" do
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    started_at = ~U[2026-01-10 15:00:00.000000Z]
    as_of = ~U[2026-01-10 16:00:00.000000Z]

    for {timestamp, tokens} <- [{DateTime.add(started_at, -1, :microsecond), 1_000}, {started_at, 30}, {as_of, 70}, {DateTime.add(as_of, 1, :microsecond), 2_000}] do
      insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens)
    end

    metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: "1h")[pool.id]
    assert metrics.request_count == 2
    assert metrics.total_tokens == 100
    labels = Enum.map(~w(15:00 15:05 15:10 15:15 15:20 15:25 15:30 15:35 15:40 15:45 15:50 15:55 16:00), &("2026-01-10T" <> &1 <> ":00Z"))
    assert metrics.request_histogram == Enum.zip_with(labels, [1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1], &%{bucket: &1, requests: &2})
    assert metrics.token_histogram == Enum.zip_with(labels, [30, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 70], &%{bucket: &1, total_tokens: &2})
  end

  @tag :pool_partial_hour
  test "pool histogram labels honor a custom start independently of summary bounds" do
    pool = pool_fixture()
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 16:10:00.000000Z]
    histogram_started_at = ~U[2026-01-10 15:30:00.000000Z]

    for {timestamp, tokens} <- [
          {~U[2026-01-10 12:00:00.000000Z], 100},
          {DateTime.add(histogram_started_at, -1, :microsecond), 200},
          {histogram_started_at, 30},
          {as_of, 70},
          {DateTime.add(as_of, 1, :microsecond), 400}
        ] do
      insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens)
    end

    result = Stats.pool_usage_by_pool_ids([pool.id], as_of: as_of, traffic_window: "5h", histogram_started_at: histogram_started_at, histogram_pool_ids: [pool.id])
    summary = result.summary_by_pool_id[pool.id]
    histogram = result.histogram_by_pool_id[pool.id]

    assert summary.request_count == 4
    assert summary.total_tokens == 400
    assert histogram.request_histogram == [%{bucket: "2026-01-10T15:00:00Z", requests: 1}, %{bucket: "2026-01-10T16:00:00Z", requests: 1}]
    assert histogram.token_histogram == [%{bucket: "2026-01-10T15:00:00Z", total_tokens: 30}, %{bucket: "2026-01-10T16:00:00Z", total_tokens: 70}]
  end

  test "pool_usage_metrics_by_pool_ids/2 returns per-pool request and usage aggregates" do
    pool = pool_fixture(%{slug: "stats-pool-usage", name: "Stats Pool Usage"})
    other_pool = pool_fixture(%{slug: "stats-pool-usage-other", name: "Stats Pool Usage Other"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{api_key: other_api_key} = active_api_key_fixture(other_pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)

    %{identity: other_identity, assignment: other_assignment} =
      upstream_assignment_fixture(other_pool)

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{correlation_id: "stats-pool-usage"})
      |> set_request_time!(occurred_at)

    attempt =
      request
      |> attempt_fixture(assignment)
      |> set_attempt_time!(occurred_at, %{latency_ms: 2_000})

    ledger_entry_fixture(request, %{
      attempt_id: attempt.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      total_tokens: 100,
      input_tokens: 60,
      cached_input_tokens: 20,
      output_tokens: 40,
      estimated_cost_micros: 1_500_000,
      settled_cost_micros: 700_000
    })
    |> set_ledger_time!(occurred_at)

    insert_timed_usage!(
      other_pool,
      other_api_key,
      other_assignment,
      other_identity,
      DateTime.add(as_of, -6, :hour),
      50
    )

    insert_timed_usage!(
      pool,
      api_key,
      assignment,
      identity,
      DateTime.add(as_of, -6, :day),
      25
    )

    metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id, other_pool.id], as_of: as_of)

    assert metrics[pool.id].request_count == 1
    assert metrics[pool.id].tokens_per_second == 50.0
    assert metrics[pool.id].token_usage.total_tokens == 100
    assert metrics[pool.id].token_usage.cached_input_tokens == 20
    refute Map.has_key?(metrics[pool.id], :token_usage_weekly)
    assert metrics[pool.id].settled_cost_micros == 700_000
    assert length(metrics[pool.id].token_histogram) == 25
    assert Enum.any?(metrics[pool.id].token_histogram, &(&1.total_tokens == 100))
    assert Enum.sum(Enum.map(metrics[pool.id].token_histogram, & &1.total_tokens)) == 100
    assert length(metrics[pool.id].request_histogram) == 25
    assert Enum.any?(metrics[pool.id].request_histogram, &(&1.requests == 1))
    assert Enum.sum(Enum.map(metrics[pool.id].request_histogram, & &1.requests)) == 1

    assert metrics[other_pool.id].request_count == 1
    assert metrics[other_pool.id].tokens_per_second == 500.0
    assert metrics[other_pool.id].token_usage.total_tokens == 50
    assert metrics[other_pool.id].settled_cost_micros == 50
    assert Enum.sum(Enum.map(metrics[other_pool.id].token_histogram, & &1.total_tokens)) == 50
    assert Enum.sum(Enum.map(metrics[other_pool.id].request_histogram, & &1.requests)) == 1

    seven_day_metrics =
      Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: "7d")

    assert seven_day_metrics[pool.id].request_count == 2
    assert seven_day_metrics[pool.id].token_usage.total_tokens == 125
    assert seven_day_metrics[pool.id].settled_cost_micros == 700_025
    assert length(seven_day_metrics[pool.id].token_histogram) == 7

    assert Enum.sum(Enum.map(seven_day_metrics[pool.id].token_histogram, & &1.total_tokens)) ==
             125

    assert Enum.sum(Enum.map(seven_day_metrics[pool.id].request_histogram, & &1.requests)) == 2
  end

  test "pool_usage_by_pool_ids/2 keeps every summary while selecting histogram pools" do
    # Given
    pool = pool_fixture(%{slug: "stats-selective-histogram", name: "Selective Histogram"})

    other_pool =
      pool_fixture(%{slug: "stats-selective-histogram-other", name: "Selective Other"})

    hidden_pool =
      pool_fixture(%{slug: "stats-selective-histogram-hidden", name: "Selective Hidden"})

    %{api_key: api_key} = active_api_key_fixture(pool)
    %{api_key: other_api_key} = active_api_key_fixture(other_pool)
    %{api_key: hidden_api_key} = active_api_key_fixture(hidden_pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)

    %{identity: other_identity, assignment: other_assignment} =
      upstream_assignment_fixture(other_pool)

    %{identity: hidden_identity, assignment: hidden_assignment} =
      upstream_assignment_fixture(hidden_pool)

    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]
    completed_dates = Date.range(~D[2026-01-04], ~D[2026-01-09]) |> Enum.to_list()

    insert_timed_usage!(pool, api_key, assignment, identity, occurred_at, 100)

    insert_timed_usage!(
      other_pool,
      other_api_key,
      other_assignment,
      other_identity,
      occurred_at,
      50
    )

    insert_timed_usage!(
      hidden_pool,
      hidden_api_key,
      hidden_assignment,
      hidden_identity,
      occurred_at,
      25
    )

    Enum.each(completed_dates, fn date ->
      assert {:ok, _count} = Rollups.rebuild_for_date(date)
    end)

    # When
    result =
      Stats.pool_usage_by_pool_ids([pool.id, other_pool.id, hidden_pool.id],
        as_of: as_of,
        traffic_window: "7d",
        histogram_pool_ids: [pool.id, pool.id, Ecto.UUID.generate()]
      )

    # Then
    assert result.source == :daily_rollups_with_raw_tail

    assert Map.keys(result.summary_by_pool_id) |> MapSet.new() ==
             MapSet.new([pool.id, other_pool.id, hidden_pool.id])

    assert result.summary_by_pool_id[pool.id].total_tokens == 100
    assert result.summary_by_pool_id[other_pool.id].total_tokens == 50
    assert result.summary_by_pool_id[hidden_pool.id].total_tokens == 25
    assert Map.keys(result.histogram_by_pool_id) == [pool.id]

    assert Enum.sum(Enum.map(result.histogram_by_pool_id[pool.id].token_histogram, & &1.total_tokens)) == 100

    assert Enum.sum(Enum.map(result.histogram_by_pool_id[pool.id].request_histogram, & &1.requests)) == 1
  end

  @tag :pool_usage_rollup_fallback
  test "seven-day Pool usage falls back wholly when the coverage query is unavailable" do
    # Registered before the commit, never scoped in `try/after`: the coverage lock holder is a
    # linked task, so its failure kills the test process before an enclosing `after` runs, and
    # the committed pool, identity, request and ledger rows would outlive the test.
    suffix = System.unique_integer([:positive])
    register_unboxed_cleanup!(fn -> delete_unboxed_pool_usage_fixture!(suffix) end)

    Sandbox.unboxed_run(Repo, fn ->
      as_of = DateTime.new!(Date.utc_today(), ~T[12:00:00.000000], "Etc/UTC")
      fixture = insert_unboxed_pool_usage_fixture!(as_of, suffix)
      opts = [as_of: as_of, traffic_window: "7d", histogram_pool_ids: [fixture.pool.id]]
      raw = Stats.pool_usage_by_pool_ids([fixture.pool.id], Keyword.put(opts, :force_raw, true))
      parent = self()
      barrier = make_ref()

      lock_task =
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            Repo.transaction(
              fn ->
                Repo.query!("LOCK TABLE daily_rollup_coverages IN ACCESS EXCLUSIVE MODE")
                send(parent, {barrier, :coverage_locked})

                receive do
                  {^barrier, :release} -> :released
                after
                  5_000 -> raise "timed out waiting to release the coverage table lock"
                end
              end,
              timeout: 10_000
            )
          end)
        end)

      handler_id = {__MODULE__, :pool_usage_rollup_fallback, barrier}

      :ok =
        :telemetry.attach(
          handler_id,
          [:codex_pooler, :admin, :pool_usage, :rollup_fallback],
          fn _event, measurements, metadata, test_pid ->
            send(test_pid, {handler_id, measurements, metadata})
          end,
          parent
        )

      # Also on_exit: a linked crash or the ExUnit timeout kills the test before `after` runs.
      on_exit(fn -> :telemetry.detach(handler_id) end)

      try do
        assert_receive {^barrier, :coverage_locked}, 5_000

        # The session-level timeout is set and reset inside one checkout. An owner killed between
        # two queries of a plain unboxed checkout (the linked lock task failing, the ExUnit timeout)
        # hands the connection back to the pool with the 100 ms timeout still set, and whichever
        # test draws it next fails its own lock waits; an owner killed inside a checkout gets the
        # connection disconnected instead.
        result =
          Repo.checkout(fn ->
            Repo.query!("SET lock_timeout TO '100ms'")

            try do
              Stats.pool_usage_by_pool_ids([fixture.pool.id], opts)
            after
              Repo.query!("SET lock_timeout TO DEFAULT")
            end
          end)

        assert result.source == :raw_fallback
        assert result == raw

        assert_receive {^handler_id, %{count: 1},
                        %{
                          reason: :reporting_unavailable,
                          pool_count: 1,
                          histogram_pool_count: 1
                        }},
                       @detection_timeout_ms

        refute_receive {^handler_id, _measurements, _metadata}
      after
        :telemetry.detach(handler_id)
        send(lock_task.pid, {barrier, :release})
        assert {:ok, :released} = Task.await(lock_task, 5_000)
      end
    end)
  end

  test "seven-day Pool usage combines covered days with the exact raw current-day tail" do
    pool = pool_fixture(%{slug: "stats-covered-seven-day", name: "Covered Seven Day"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    completed_dates = Date.range(~D[2026-01-04], ~D[2026-01-09]) |> Enum.to_list()

    for cost <- [Decimal.new("0.5"), Decimal.new("0.5")] do
      insert_timed_usage!(
        pool,
        api_key,
        assignment,
        identity,
        ~U[2026-01-04 00:00:00.000000Z],
        10,
        %{
          input_tokens: 6,
          cached_input_tokens: 2,
          output_tokens: 3,
          reasoning_tokens: 1,
          settled_cost_micros: cost
        }
      )
    end

    insert_timed_usage!(
      pool,
      api_key,
      assignment,
      identity,
      ~U[2026-01-05 09:00:00.000000Z],
      9_999,
      %{usage_status: "usage_unknown", settled_cost_micros: 9_999}
    )

    request_fixture(%{pool: pool, api_key: api_key}, %{
      correlation_id: "stats-covered-unsettled"
    })
    |> set_request_time!(~U[2026-01-06 10:00:00.000000Z])

    insert_timed_usage!(
      pool,
      api_key,
      assignment,
      identity,
      ~U[2026-01-10 00:00:00.000000Z],
      7,
      %{settled_cost_micros: 3}
    )

    insert_timed_usage!(pool, api_key, assignment, identity, ~U[2026-01-03 23:59:59.999999Z], 500)

    insert_timed_usage!(
      pool,
      api_key,
      assignment,
      identity,
      DateTime.add(as_of, 1, :microsecond),
      700
    )

    Enum.each(completed_dates, fn date ->
      assert {:ok, _count} = Rollups.rebuild_for_date(date)
    end)

    opts = [as_of: as_of, traffic_window: "7d", histogram_pool_ids: [pool.id]]
    optimized = Stats.pool_usage_by_pool_ids([pool.id], opts)
    raw = Stats.pool_usage_by_pool_ids([pool.id], Keyword.put(opts, :force_raw, true))

    assert optimized.source == :daily_rollups_with_raw_tail
    assert raw.source == :raw_fallback
    assert %{optimized | source: :raw_fallback} == raw
    assert optimized.summary_by_pool_id[pool.id].request_count == 5

    assert optimized.summary_by_pool_id[pool.id].token_usage == %{
             cached_input_tokens: 4,
             input_tokens: 19,
             output_tokens: 6,
             reasoning_tokens: 2,
             total_tokens: 27
           }

    assert optimized.summary_by_pool_id[pool.id].settled_cost_micros == 5
    assert optimized.summary_by_pool_id[pool.id].latency_ms == 400
    assert optimized.summary_by_pool_id[pool.id].tokens_per_second == 67.5
    assert length(optimized.histogram_by_pool_id[pool.id].token_histogram) == 7

    assert Enum.sum_by(optimized.histogram_by_pool_id[pool.id].token_histogram, & &1.total_tokens) ==
             27

    assert Enum.sum_by(optimized.histogram_by_pool_id[pool.id].request_histogram, & &1.requests) ==
             5
  end

  @tag :pool_usage_rollup_fallback
  test "seven-day Pool usage falls back wholly for missing, incompatible, or incomplete coverage" do
    pool = pool_fixture(%{slug: "stats-seven-day-fallback", name: "Seven Day Fallback"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    completed_dates = Date.range(~D[2026-01-04], ~D[2026-01-09]) |> Enum.to_list()

    insert_timed_usage!(pool, api_key, assignment, identity, ~U[2026-01-04 12:00:00.000000Z], 13)

    Enum.each(completed_dates, fn date ->
      assert {:ok, _count} = Rollups.rebuild_for_date(date)
    end)

    opts = [as_of: as_of, traffic_window: "7d", histogram_pool_ids: [pool.id]]
    raw = Stats.pool_usage_by_pool_ids([pool.id], Keyword.put(opts, :force_raw, true))

    for coverage_change <- [
          [completed_at: nil],
          [contract_version: 3],
          :delete
        ] do
      coverage = Repo.get!(DailyRollupCoverage, ~D[2026-01-09])

      case coverage_change do
        :delete -> Repo.delete!(coverage)
        changes -> coverage |> Ecto.Changeset.change(changes) |> Repo.update!()
      end

      result = Stats.pool_usage_by_pool_ids([pool.id], opts)
      assert result.source == :raw_fallback
      assert result == raw

      Repo.insert!(
        %DailyRollupCoverage{
          rollup_date: ~D[2026-01-09],
          contract_version: 2,
          completed_at: as_of,
          mutation_version: 0,
          created_at: as_of,
          updated_at: as_of
        },
        on_conflict: :replace_all,
        conflict_target: :rollup_date
      )
    end
  end

  test "pool_usage_by_pool_ids/2 bypasses histogram queries when no pool is eligible" do
    # Given
    pool = pool_fixture(%{slug: "stats-no-histogram", name: "No Histogram"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]
    insert_timed_usage!(pool, api_key, assignment, identity, occurred_at, 100)

    # When
    {result, query_events} =
      collect_repo_query_events(fn ->
        Stats.pool_usage_by_pool_ids([pool.id], as_of: as_of, histogram_pool_ids: [])
      end)

    # Then
    assert result.summary_by_pool_id[pool.id].total_tokens == 100
    assert result.summary_by_pool_id[pool.id].settled_cost_micros == 100
    assert result.histogram_by_pool_id == %{}

    refute Enum.any?(query_events, &(&1.projection == :settlement_usage_buckets))

    assert query_events
           |> Enum.filter(&(&1.source == "requests" and &1.command == "SELECT"))
           |> length() == 1
  end

  test "pool_usage_metrics_by_pool_ids/2 excludes unknown usage estimates from consumption totals" do
    pool = pool_fixture(%{slug: "stats-known-only", name: "Stats Known Only"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    occurred_at = ~U[2026-01-10 11:30:00.000000Z]

    insert_timed_usage!(pool, api_key, assignment, identity, occurred_at, 100, %{
      input_tokens: 60,
      cached_input_tokens: 20,
      output_tokens: 30,
      reasoning_tokens: 10,
      estimated_cost_micros: 1_500_000,
      settled_cost_micros: 700_000
    })

    insert_timed_usage!(pool, api_key, assignment, identity, occurred_at, 20_000, %{
      usage_status: "usage_unknown",
      input_tokens: 12_000,
      cached_input_tokens: 4_000,
      output_tokens: 6_000,
      reasoning_tokens: 2_000,
      estimated_cost_micros: 200_000_000,
      settled_cost_micros: 90_000_000
    })

    metrics = Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of)

    assert metrics[pool.id].request_count == 2
    assert metrics[pool.id].total_tokens == 100
    assert metrics[pool.id].tokens_per_second == 500.0

    assert metrics[pool.id].token_usage == %{
             cached_input_tokens: 20,
             input_tokens: 60,
             output_tokens: 30,
             reasoning_tokens: 10,
             total_tokens: 100
           }

    assert metrics[pool.id].settled_cost_micros == 700_000
    assert Enum.sum(Enum.map(metrics[pool.id].token_histogram, & &1.total_tokens)) == 100
    assert Enum.sum(Enum.map(metrics[pool.id].request_histogram, & &1.requests)) == 2

    assert {:ok, dashboard} =
             Stats.build_dashboard(owner_scope(), %{pool_id: pool.id, window: "24h", as_of: as_of})

    assert dashboard.kpis.requests.value == 2

    assert dashboard.kpis.tokens == %{
             cached_input_tokens: 20,
             input_tokens: 60,
             output_tokens: 30,
             reasoning_tokens: 10,
             total_tokens: 100
           }

    assert dashboard.kpis.tokens_per_second == %{value: 500.0, unit: "tokens/second"}
    assert dashboard.kpis.settled_cost.micros == 700_000
    assert Enum.sum(Enum.map(dashboard.charts.tokens, & &1.total_tokens)) == 100
    assert Enum.sum(Enum.map(dashboard.charts.settled_cost, & &1.settled_cost_micros)) == 700_000

    assert [top_api_key] = dashboard.tables.top_api_keys
    assert top_api_key.requests == 2
    assert top_api_key.total_tokens == 100
    assert top_api_key.settled_cost_micros == 700_000
  end

  test "pool_usage_metrics_by_pool_ids/2 materializes bounded settlement bucket rows" do
    pool = pool_fixture(%{slug: "stats-bounded-buckets", name: "Stats Bounded Buckets"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:34:56.000000Z]

    for minute <- 1..4 do
      insert_timed_usage!(
        pool,
        api_key,
        assignment,
        identity,
        ~U[2026-01-10 12:00:00.000000Z] |> DateTime.add(minute, :minute),
        minute * 10
      )
    end

    {metrics, query_events} =
      collect_repo_query_events(fn ->
        Stats.pool_usage_metrics_by_pool_ids([pool.id], as_of: as_of, traffic_window: "1h")
      end)

    assert metrics[pool.id].request_count == 4
    assert metrics[pool.id].settled_cost_micros == 100
    assert Enum.sum(Enum.map(metrics[pool.id].token_histogram, & &1.total_tokens)) == 100

    grouped_bucket_events =
      Enum.filter(query_events, &(&1.projection == :settlement_usage_buckets))

    safe_keys = MapSet.new([:command, :duration, :projection, :row_count, :source])
    assert Enum.all?(query_events, &(MapSet.new(Map.keys(&1)) == safe_keys))

    assert [grouped_bucket_event] = grouped_bucket_events
    assert grouped_bucket_event.command == "SELECT"
    assert grouped_bucket_event.row_count == 1
    assert grouped_bucket_event.source in [nil, ""]

    refute Enum.any?(query_events, fn event ->
             event.projection != :settlement_usage_buckets and event.source == "ledger_entries" and
               event.command == "SELECT" and event.row_count > 1
           end)
  end

  test "pool usage buckets cover rolling hourly and seven-day calendar windows" do
    pool = pool_fixture(%{slug: "stats-all-bucket-windows", name: "Stats All Bucket Windows"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:34:56.000000Z]

    insert_timed_usage!(
      pool,
      api_key,
      assignment,
      identity,
      ~U[2026-01-10 12:10:00.000000Z],
      10
    )

    for {window, bucket_count} <- [{"1h", 13}, {"5h", 6}, {"24h", 25}, {"7d", 7}] do
      metrics =
        Stats.pool_usage_metrics_by_pool_ids([pool.id],
          as_of: as_of,
          traffic_window: window
        )

      assert length(metrics[pool.id].token_histogram) == bucket_count
      assert Enum.sum(Enum.map(metrics[pool.id].token_histogram, & &1.total_tokens)) == 10
      assert metrics[pool.id].settled_cost_micros == 10

      if window in ["1h", "5h", "24h"] do
        opts = [as_of: as_of, traffic_window: window, histogram_pool_ids: [pool.id]]
        raw = Stats.pool_usage_by_pool_ids([pool.id], opts)
        forced_raw = Stats.pool_usage_by_pool_ids([pool.id], Keyword.put(opts, :force_raw, true))

        assert raw.source == :raw_fallback
        assert raw == forced_raw
      end
    end
  end

  test "UTC window boundaries include exact start and end and exclude adjacent rows" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-boundary", name: "Stats Boundary"})
    %{api_key: api_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    as_of = ~U[2026-01-10 12:00:00.000000Z]
    started_at = ~U[2026-01-10 11:00:00.000000Z]
    before_start = ~U[2026-01-10 10:59:59.999999Z]
    after_end = ~U[2026-01-10 12:00:00.000001Z]

    insert_timed_usage!(pool, api_key, assignment, identity, before_start, 10)
    insert_timed_usage!(pool, api_key, assignment, identity, started_at, 20)
    insert_timed_usage!(pool, api_key, assignment, identity, as_of, 30)
    insert_timed_usage!(pool, api_key, assignment, identity, after_end, 40)

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "1h", as_of: as_of})

    assert dashboard.filters.started_at == started_at
    assert dashboard.filters.ended_at == as_of
    assert dashboard.kpis.requests.value == 2
    assert dashboard.kpis.tokens.total_tokens == 50
    assert dashboard.kpis.settled_cost.micros == 50
    assert Enum.sum(Enum.map(dashboard.charts.tokens, & &1.total_tokens)) == 50
    assert Enum.sum(Enum.map(dashboard.charts.settled_cost, & &1.settled_cost_micros)) == 50
  end

  test "selected hard-deleted pool ids are excluded from management-visible stats" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-deleted", name: "Stats Deleted"})
    pool_id = pool.id
    Repo.delete!(pool)

    assert {:error, %{code: :pool_not_found}} =
             Stats.build_dashboard(scope, %{pool_id: pool_id, window: "24h"})
  end

  test "weekly-only free-plan quota evidence is not treated as zero or exhausted" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-free-plan", name: "Stats Free Plan"})
    %{identity: identity} = upstream_assignment_fixture(pool, %{plan_family: "free"})
    now = now()

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "secondary",
                 window_minutes: 10_080,
                 active_limit: 100,
                 used_percent: Decimal.new(25),
                 reset_at: DateTime.add(now, 7, :day),
                 source: "codex_usage",
                 source_precision: "authoritative",
                 quota_scope: "account",
                 quota_family: "account"
               }
             ])

    assert {:ok, dashboard} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h"})
    assert dashboard.quota.summary.state == :weekly_only_evidence
    assert dashboard.quota.summary.weekly_only_evidence == 1
    assert dashboard.quota.summary.exhausted == 0

    assert [account] = dashboard.quota.accounts
    assert account.state == :weekly_only_evidence
    assert is_nil(account.primary_5h)
    assert account.secondary.window_minutes == 10_080
    assert account.secondary.used_percent == 25.0
  end

  test "dashboard derives quota freshness at the supplied as_of" do
    scope = owner_scope()
    as_of = ~U[2026-08-08 12:00:00Z]

    observed_at =
      DateTime.add(as_of, -Evidence.freshness_ttl_seconds() - 1, :second)

    pool = pool_fixture(%{slug: "stats-read-time-freshness", name: "Stats Read Time Freshness"})
    %{identity: identity} = upstream_assignment_fixture(pool)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "primary",
                 window_minutes: 300,
                 used_percent: Decimal.new("20"),
                 reset_at: DateTime.add(as_of, 4, :hour),
                 source: "codex_usage_api",
                 source_precision: "observed",
                 freshness_state: "fresh",
                 observed_at: observed_at
               }
             ])

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h", as_of: as_of})

    assert dashboard.quota.summary.state == :missing_evidence
    assert dashboard.quota.summary.missing_evidence == 1
    assert [account] = dashboard.quota.accounts
    assert account.primary_5h.freshness_state == "stale"
    refute account.primary_5h.routing_usable?
  end

  test "admin stats marks an exhausted account primary non-routeable like the shared classifier" do
    scope = owner_scope()
    as_of = ~U[2026-08-08 12:00:00Z]
    pool = pool_fixture(%{slug: "stats-exhausted-primary", name: "Stats Exhausted Primary"})
    %{identity: identity} = upstream_assignment_fixture(pool)

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "primary",
                 window_minutes: 300,
                 used_percent: Decimal.new("100"),
                 reset_at: DateTime.add(as_of, 4, :hour),
                 source: "codex_usage_api",
                 source_precision: "observed",
                 quota_scope: "account",
                 quota_family: "account",
                 freshness_state: "fresh",
                 observed_at: as_of,
                 last_sync_at: as_of
               }
             ])

    snapshot = RoutingQuotaSnapshot.load_by_identity_ids([identity.id], as_of)[identity.id]

    assert %{eligible?: false, routing_state: :blocked, exclusions: exclusions} =
             QuotaWindows.routing_quota_eligibility_from_snapshot(snapshot, account_only: true)

    assert Enum.any?(exclusions, &("exhausted" in Map.get(&1, :reason_codes, [])))

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h", as_of: as_of})

    assert dashboard.quota.summary.state == :exhausted
    assert [account] = dashboard.quota.accounts
    assert account.state == :exhausted
    refute account.primary_5h.routing_usable?
  end

  test "monthly-only primary quota evidence is available with a separate 30d projection" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-monthly-plan", name: "Stats Monthly Plan"})
    %{identity: identity} = upstream_assignment_fixture(pool, %{plan_family: "free"})
    now = now()

    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "primary",
                 window_minutes: 43_200,
                 used_percent: Decimal.new("42.5"),
                 reset_at: DateTime.add(now, 30, :day),
                 source: "codex_usage",
                 source_precision: "authoritative",
                 quota_scope: "account",
                 quota_family: "account"
               }
             ])

    assert {:ok, dashboard} = Stats.build_dashboard(scope, %{pool_id: pool.id, window: "5h"})
    assert dashboard.quota.summary.state == :available
    assert dashboard.quota.summary.available == 1
    assert dashboard.quota.summary.missing_evidence == 0
    assert dashboard.quota.summary.exhausted == 0
    assert dashboard.quota.summary.weekly_only_evidence == 0

    assert [account] = dashboard.quota.accounts
    assert account.state == :available
    assert is_nil(account.primary_5h)
    assert is_nil(account.secondary)
    assert account.primary_30d.window_kind == "primary"
    assert account.primary_30d.window_minutes == 43_200
    assert account.primary_30d.used_percent == 42.5
    assert account.primary_30d.routing_usable? == true
  end

  test "dashboard data is metadata-only and does not expose raw prompts, bodies, tokens, or idempotency keys" do
    scope = owner_scope()
    pool = pool_fixture(%{slug: "stats-redaction", name: "Stats Redaction"})
    %{api_key: api_key, raw_key: raw_key} = active_api_key_fixture(pool)
    %{identity: identity, assignment: assignment} = upstream_assignment_fixture(pool)
    raw_prompt = "raw prompt that must never appear"
    raw_token = "access-token-that-must-never-appear"
    raw_idempotency_key = "idem-secret-that-must-never-appear"

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        correlation_id: "stats-redaction",
        request_metadata: %{
          "prompt" => raw_prompt,
          "authorization" => "Bearer #{raw_token}",
          "idempotency_key" => raw_idempotency_key,
          "safe_request_id" => "req-safe"
        }
      })

    attempt = attempt_fixture(request, assignment)

    ledger_entry_fixture(request, %{
      attempt_id: attempt.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      total_tokens: 9,
      estimated_cost_micros: 0,
      details: %{"body" => raw_prompt, "access_token" => raw_token}
    })

    assert {:ok, dashboard} =
             Stats.build_dashboard(scope, %{pool_id: pool.id, window: "24h"})

    rendered = inspect(dashboard)

    refute rendered =~ raw_prompt
    refute rendered =~ raw_token
    refute rendered =~ raw_idempotency_key
    refute rendered =~ raw_key
    refute Map.has_key?(hd(dashboard.tables.recent_failures ++ [%{}]), :metadata)
  end

  defp quota_account(identity_id, assignment_label, assignment_id) do
    %{
      pool_upstream_assignment_id: assignment_id,
      upstream_identity_id: identity_id,
      assignment_label: assignment_label,
      assignment_status: "active",
      health_status: "active",
      upstream_label: assignment_label,
      upstream_status: "active",
      state: :unknown
    }
  end

  defp settlement(identity_id, requests, total_tokens) do
    %{
      upstream_identity_id: identity_id,
      request_count: requests,
      total_tokens: total_tokens,
      settled_cost_micros: total_tokens
    }
  end

  defp owner_scope do
    %{user: user} = bootstrap_owner_fixture()
    Scope.for_user(user, ["instance_owner"])
  end

  defp insert_active_session!(pool, api_key, now) do
    %CodexSession{
      pool_id: pool.id,
      api_key_id: api_key.id,
      session_key: "stats-session-#{System.unique_integer([:positive])}",
      status: "active",
      owner_instance_id: "test-instance",
      owner_lease_token: Ecto.UUID.generate(),
      owner_lease_expires_at: DateTime.add(now, 60, :second),
      last_heartbeat_at: now,
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp insert_turn!(session, request, now, attrs) do
    %CodexTurn{
      codex_session_id: session.id,
      request_id: request.id,
      turn_sequence: Map.get(attrs, :turn_sequence, 1),
      transport_kind: request.transport,
      status: Map.get(attrs, :status, "in_progress"),
      started_at: now,
      completed_at: Map.get(attrs, :completed_at, now),
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp insert_daily_rollup!(pool, api_key, now) do
    %DailyRollup{
      rollup_date: DateTime.to_date(now),
      dimension_kind: "api_key",
      pool_id: pool.id,
      api_key_id: api_key.id,
      request_count: 1,
      success_count: 1,
      failure_count: 0,
      retry_count: 0,
      input_tokens: 60,
      cached_input_tokens: 10,
      output_tokens: 30,
      reasoning_tokens: 10,
      total_tokens: 100,
      estimated_cost_micros: Decimal.new(1_500_000),
      settled_cost_micros: Decimal.new(750_000),
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp insert_activity_audit_event!(pool, occurred_at) do
    assert {:ok, audit_event} =
             Audit.record_system_event(%{
               pool_id: pool.id,
               action: "stats.activity_count",
               target_type: "pool",
               target_id: pool.id,
               outcome: "success",
               occurred_at: occurred_at,
               details: %{"safe" => "stats-dashboard-test"}
             })

    audit_event
  end

  defp insert_activity_job!(pool, inserted_at) do
    index = System.unique_integer([:positive])

    assert {:ok, job} =
             %{"pool_id" => pool.id, "index" => index}
             |> RuntimeStateCleanupWorker.new(
               meta: %{"source" => "stats-dashboard-test"},
               unique: false
             )
             |> Oban.insert()

    {1, _rows} =
      from(job in Oban.Job, where: job.id == ^job.id)
      |> Repo.update_all(set: [inserted_at: inserted_at, scheduled_at: inserted_at])

    Repo.get!(Oban.Job, job.id)
  end

  defp insert_timed_usage!(pool, api_key, assignment, identity, timestamp, tokens, attrs \\ %{}) do
    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        correlation_id: "stats-boundary-#{System.unique_integer([:positive])}"
      })
      |> set_request_time!(timestamp)

    attempt =
      request
      |> attempt_fixture(assignment)
      |> set_attempt_time!(timestamp, %{latency_ms: 100})

    ledger_attrs =
      Map.merge(
        %{
          attempt_id: attempt.id,
          pool_upstream_assignment_id: assignment.id,
          upstream_identity_id: identity.id,
          total_tokens: tokens,
          input_tokens: tokens,
          output_tokens: 0,
          estimated_cost_micros: tokens,
          settled_cost_micros: tokens
        },
        attrs
      )

    ledger_entry_fixture(request, ledger_attrs)
    |> set_ledger_time!(timestamp)

    request
  end

  defp insert_hourly_model_usage!(pool, api_key, assignment, identity, model, bucket, attrs) do
    occurred_at = Keyword.get(attrs, :occurred_at, bucket)

    insert_model_request_and_settlement!(
      pool,
      api_key,
      assignment,
      identity,
      model,
      occurred_at,
      total_tokens: Keyword.get(attrs, :ledger_total_tokens, Keyword.fetch!(attrs, :total_tokens))
    )

    insert_hourly_model_usage_rollup!(pool, model, bucket, attrs)
  end

  defp insert_model_request_and_settlement!(
         pool,
         api_key,
         assignment,
         identity,
         model,
         timestamp,
         attrs
       ) do
    timestamp = to_utc_datetime_usec(timestamp)
    total_tokens = Keyword.fetch!(attrs, :total_tokens)

    request =
      request_fixture(%{pool: pool, api_key: api_key}, %{
        model_id: model.id,
        requested_model: "requested-#{model.exposed_model_id}",
        correlation_id: "stats-model-#{System.unique_integer([:positive])}"
      })
      |> set_request_time!(timestamp)

    attempt =
      request
      |> attempt_fixture(assignment)
      |> set_attempt_time!(timestamp, %{latency_ms: 100})

    ledger_entry_fixture(request, %{
      attempt_id: attempt.id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      total_tokens: total_tokens,
      input_tokens: total_tokens,
      output_tokens: 0,
      estimated_cost_micros: 0
    })
    |> Ecto.Changeset.change(%{
      model_id: model.id,
      occurred_at: timestamp,
      created_at: timestamp
    })
    |> Repo.update!()

    request
  end

  defp insert_hourly_model_usage_rollup!(pool, model, bucket, attrs) do
    total_tokens = Keyword.fetch!(attrs, :total_tokens)
    request_count = Keyword.get(attrs, :request_count, 1)
    now = now()

    Repo.insert_all("hourly_model_usage_rollups", [
      %{
        bucket_started_at: truncate_to_hour(bucket),
        pool_id: Ecto.UUID.dump!(pool.id),
        model_id: Ecto.UUID.dump!(model.id),
        model_code: Keyword.get(attrs, :model_code, model.exposed_model_id),
        request_count: request_count,
        success_count: Keyword.get(attrs, :success_count, request_count),
        failure_count: Keyword.get(attrs, :failure_count, 0),
        retry_count: Keyword.get(attrs, :retry_count, 0),
        input_tokens: Keyword.get(attrs, :input_tokens, total_tokens),
        cached_input_tokens: Keyword.get(attrs, :cached_input_tokens, 0),
        output_tokens: Keyword.get(attrs, :output_tokens, 0),
        reasoning_tokens: Keyword.get(attrs, :reasoning_tokens, 0),
        total_tokens: total_tokens,
        estimated_cost_micros: Decimal.new(Keyword.get(attrs, :estimated_cost_micros, 0)),
        settled_cost_micros: Decimal.new(Keyword.get(attrs, :settled_cost_micros, 0)),
        created_at: now,
        updated_at: now
      }
    ])
  end

  defp insert_daily_model_rollup!(pool, model, date, attrs) do
    total_tokens = Keyword.fetch!(attrs, :total_tokens)
    request_count = Keyword.get(attrs, :request_count, 1)
    now = now()

    %DailyRollup{
      rollup_date: date,
      dimension_kind: "model",
      pool_id: pool.id,
      model_id: model.id,
      request_count: request_count,
      success_count: Keyword.get(attrs, :success_count, request_count),
      failure_count: Keyword.get(attrs, :failure_count, 0),
      retry_count: Keyword.get(attrs, :retry_count, 0),
      input_tokens: Keyword.get(attrs, :input_tokens, total_tokens),
      cached_input_tokens: Keyword.get(attrs, :cached_input_tokens, 0),
      output_tokens: Keyword.get(attrs, :output_tokens, 0),
      reasoning_tokens: Keyword.get(attrs, :reasoning_tokens, 0),
      total_tokens: total_tokens,
      estimated_cost_micros: Decimal.new(Keyword.get(attrs, :estimated_cost_micros, 0)),
      settled_cost_micros: Decimal.new(Keyword.get(attrs, :settled_cost_micros, 0)),
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp assert_model_usage_point!(rows, model_code, bucket, expected) do
    row =
      Enum.find(rows, fn row ->
        row.model_code == model_code and row.bucket == bucket
      end)

    assert row

    assert Map.take(row, Map.keys(expected)) == expected
  end

  defp model_usage_series_order(rows) do
    rows
    |> Enum.map(& &1.model_code)
    |> Enum.uniq()
  end

  defp model_usage_total(rows, model_code) do
    rows
    |> Enum.filter(&(&1.model_code == model_code))
    |> Enum.reduce(0, &(&1.total_tokens + &2))
  end

  defp model_usage_bucket_labels(rows) do
    rows
    |> Enum.map(& &1.bucket)
    |> Enum.uniq()
  end

  defp hourly_bucket_labels(as_of, count) do
    current_hour = truncate_to_hour(as_of)

    (count - 1)..0//-1
    |> Enum.map(&DateTime.add(current_hour, -&1, :hour))
    |> Enum.map(&hourly_bucket/1)
  end

  defp daily_bucket_labels(as_of, count) do
    today = DateTime.to_date(as_of)

    (count - 1)..0//-1
    |> Enum.map(&Date.add(today, -&1))
    |> Enum.map(&Date.to_iso8601/1)
  end

  defp hourly_bucket(datetime) do
    datetime = truncate_to_hour(datetime)
    date = datetime |> DateTime.to_date() |> Date.to_iso8601()
    hour = datetime.hour |> Integer.to_string() |> String.pad_leading(2, "0")
    date <> "T" <> hour <> ":00:00Z"
  end

  defp truncate_to_hour(datetime) do
    %{datetime | minute: 0, second: 0, microsecond: {0, 6}}
  end

  defp to_utc_datetime_usec(datetime) do
    %{datetime | microsecond: {elem(datetime.microsecond, 0), 6}}
  end

  defp insert_unboxed_pool_usage_fixture!(as_of, suffix) do
    occurred_at = DateTime.add(as_of, -30, :minute)

    pool =
      Repo.insert!(%Pool{
        slug: "stats-unavailable-#{suffix}",
        name: "Stats Unavailable #{suffix}",
        status: "active",
        created_at: as_of,
        updated_at: as_of
      })

    api_key =
      Repo.insert!(%APIKey{
        pool_id: pool.id,
        display_name: "Stats unavailable key",
        key_prefix: "stats-unavailable-#{suffix}",
        key_hash: :crypto.hash(:sha256, "stats-unavailable-#{suffix}"),
        status: "active",
        dashboard_access: false,
        metadata: %{},
        created_at: as_of
      })

    identity =
      Repo.insert!(%UpstreamIdentity{
        account_label: "Stats unavailable upstream #{suffix}",
        onboarding_method: "import",
        status: "active",
        headers_profile_version: 1,
        created_at: as_of,
        updated_at: as_of,
        metadata: %{}
      })

    assignment =
      Repo.insert!(%PoolUpstreamAssignment{
        pool_id: pool.id,
        upstream_identity_id: identity.id,
        assignment_label: "Stats unavailable assignment",
        status: "active",
        health_status: "active",
        eligibility_status: "eligible",
        created_at: as_of,
        updated_at: as_of,
        metadata: %{}
      })

    request =
      Repo.insert!(%Request{
        pool_id: pool.id,
        api_key_id: api_key.id,
        requested_model: "performance-model",
        endpoint: "/backend-api/codex/responses",
        transport: "http_json",
        status: "succeeded",
        usage_status: "usage_known",
        correlation_id: "stats-unavailable-#{suffix}",
        request_metadata: %{},
        admitted_at: occurred_at,
        completed_at: occurred_at,
        response_status_code: 200,
        retry_count: 0
      })

    attempt =
      Repo.insert!(%Attempt{
        request_id: request.id,
        attempt_number: 1,
        pool_upstream_assignment_id: assignment.id,
        upstream_identity_id: identity.id,
        upstream_model_id: "performance-model",
        transport: "http_json",
        status: "succeeded",
        started_at: occurred_at,
        completed_at: occurred_at,
        upstream_status_code: 200,
        retryable: false,
        latency_ms: 100,
        usage_status: "usage_known",
        response_metadata: %{}
      })

    ledger_entry =
      Repo.insert!(%LedgerEntry{
        request_id: request.id,
        attempt_id: attempt.id,
        pool_id: pool.id,
        api_key_id: api_key.id,
        pool_upstream_assignment_id: assignment.id,
        upstream_identity_id: identity.id,
        entry_kind: "settlement",
        amount_status: "recorded",
        usage_status: "usage_known",
        transport: "http_json",
        currency_code: "USD",
        input_tokens: 17,
        cached_input_tokens: 0,
        output_tokens: 0,
        reasoning_tokens: 0,
        total_tokens: 17,
        request_count: 1,
        estimated_cost_micros: Decimal.new(17),
        settled_cost_micros: Decimal.new(17),
        source_event_id: "stats-unavailable-settlement-#{suffix}",
        occurred_at: occurred_at,
        created_at: occurred_at,
        details: %{}
      })

    %{
      pool: pool,
      identity: identity,
      request_id: request.id,
      ledger_entry_id: ledger_entry.id
    }
  end

  # Keyed on the suffix every committed key derives from, so it can be registered before the
  # fixture exists and still finds one that failed partway. The pool delete cascades to the
  # request and ledger rows; the refutes come last, so a broken cascade fails loudly without
  # cutting the rest of the teardown short.
  defp delete_unboxed_pool_usage_fixture!(suffix) do
    Repo.delete_all(from pool in Pool, where: pool.slug == ^"stats-unavailable-#{suffix}")

    Repo.delete_all(
      from identity in UpstreamIdentity,
        where: identity.account_label == ^"Stats unavailable upstream #{suffix}"
    )

    refute Repo.exists?(
             from request in Request,
               where: request.correlation_id == ^"stats-unavailable-#{suffix}"
           )

    refute Repo.exists?(
             from ledger_entry in LedgerEntry,
               where: ledger_entry.source_event_id == ^"stats-unavailable-settlement-#{suffix}"
           )
  end

  defp set_request_time!(request, timestamp) do
    request
    |> Ecto.Changeset.change(%{admitted_at: timestamp, completed_at: timestamp})
    |> Repo.update!()
  end

  defp set_attempt_time!(attempt, timestamp, attrs) do
    attempt
    |> Ecto.Changeset.change(Map.merge(%{started_at: timestamp, completed_at: timestamp}, attrs))
    |> Repo.update!()
  end

  defp set_ledger_time!(ledger_entry, timestamp) do
    ledger_entry
    |> Ecto.Changeset.change(%{occurred_at: timestamp, created_at: timestamp})
    |> Repo.update!()
  end

  defp collect_repo_query_events(fun) when is_function(fun, 0) do
    handler_id = {__MODULE__, self(), System.unique_integer([:positive])}

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        &__MODULE__.handle_repo_query_event/4,
        {handler_id, self()}
      )

    # Also on_exit: a linked crash or the ExUnit timeout kills the test before `after` runs.
    on_exit(fn -> :telemetry.detach(handler_id) end)

    try do
      result = fun.()
      {result, drain_repo_query_events(handler_id, [])}
    after
      :telemetry.detach(handler_id)
    end
  end

  def handle_repo_query_event(_event, measurements, metadata, {handler_id, test_pid}) do
    if metadata[:repo] == Repo do
      send(test_pid, {
        handler_id,
        %{
          source: to_string(metadata[:source]),
          command: repo_query_command(metadata[:query]),
          row_count: repo_query_row_count(metadata[:result]),
          duration: measurements[:total_time],
          projection: metadata[:options][:reporting_projection]
        }
      })
    end
  end

  defp drain_repo_query_events(handler_id, events) do
    receive do
      {^handler_id, event} -> drain_repo_query_events(handler_id, [event | events])
    after
      0 -> Enum.reverse(events)
    end
  end

  defp repo_query_command(query) do
    query
    |> String.trim_leading()
    |> String.split(~r/\s+/, parts: 2)
    |> List.first()
  end

  defp repo_query_row_count({:ok, %{num_rows: row_count}}) when is_integer(row_count),
    do: row_count

  defp repo_query_row_count(%{num_rows: row_count}) when is_integer(row_count), do: row_count
  defp repo_query_row_count(_result), do: 0

  defp upsert_primary_5h!(identity, now) do
    assert {:ok, [_window]} =
             QuotaWindows.upsert_quota_windows(identity, [
               %{
                 quota_key: "account",
                 window_kind: "primary",
                 window_minutes: 300,
                 active_limit: 100,
                 used_percent: Decimal.new(10),
                 reset_at: DateTime.add(now, 5, :hour),
                 source: "codex_rate_limits",
                 source_precision: "authoritative",
                 quota_scope: "account",
                 quota_family: "account"
               }
             ])
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
