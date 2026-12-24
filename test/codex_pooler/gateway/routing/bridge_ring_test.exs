defmodule CodexPooler.Gateway.Routing.BridgeRingTest do
  use CodexPooler.DataCase, async: false

  alias CodexPooler.Upstreams.Quota.Windows, as: QuotaWindows

  import CodexPooler.PoolerFixtures

  alias CodexPooler.Gateway.Payloads.{PayloadNormalizer, RequestOptions}

  alias CodexPooler.Gateway.Persistence.{
    BridgeAffinity,
    BridgeDemotion,
    BridgeOwnerLease,
    BridgeSessionAlias,
    CodexSession,
    SessionContinuity
  }

  alias CodexPooler.Gateway.Routing.AffinityTelemetry
  alias CodexPooler.Gateway.Routing.{BridgeRing, ProviderCredits, RoutePlanInput}
  alias CodexPooler.Gateway.Routing.SessionContinuity, as: RoutingSessionContinuity
  alias CodexPooler.Gateway.Runtime.Dispatch.RouteState
  alias CodexPooler.Pools
  alias CodexPooler.Pools.RoutingStrategy
  alias CodexPooler.Quotas.CapacityFacts
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Quota.AccountAvailabilityStore
  alias CodexPooler.Upstreams.Quota.AccountQuotaWindow
  alias CodexPooler.Upstreams.Quota.CapacityFactsStore
  alias CodexPooler.Upstreams.Quota.RoutingQuotaSnapshot
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  alias Ecto.Adapters.SQL.Sandbox

  describe "plan_route/1 leaf ordering" do
    test "ring truncation keeps ordinary quota ahead of an earlier windowless candidate" do
      %{setup: setup, candidates: [windowless, ordinary], route_state: route_state} =
        tiered_setup([:windowless, :ordinary])

      ordinary_assignment = elem(ordinary, 0)
      candidates = [windowless, ordinary]

      plan =
        plan_for(setup, "deterministic_rotation", seed_rotating_to_index(0, 2),
          candidates: candidates,
          ring_size: 1,
          route_state: route_state
        )

      assert plan.selected_assignment_id == ordinary_assignment.id
      assert candidate_ids(plan.candidates) == [ordinary_assignment.id]
    end

    test "bridge_ring keeps rendezvous ordering stable for the same seed and candidate set" do
      setup = routing_setup(3)
      seed = "bridge-ring-stable-seed"

      expected_ids = rendezvous_order_ids(setup.candidates, seed)

      first_plan = plan_for(setup, "bridge_ring", seed)
      second_plan = plan_for(setup, "bridge_ring", seed)

      assert candidate_ids(first_plan.candidates) == expected_ids
      assert candidate_ids(second_plan.candidates) == expected_ids
      assert first_plan.selected_assignment_id == hd(expected_ids)
      assert second_plan.selected_assignment_id == hd(expected_ids)
    end

    test "idempotency affinity survives request-id changes without exposing the raw key" do
      setup = routing_setup(3)
      raw_key = "idempotency-affinity-private-key"

      first_plan =
        plan_for(setup, "bridge_ring", "first-request-id", idempotency_key: raw_key)

      second_plan =
        plan_for(setup, "bridge_ring", "second-request-id", idempotency_key: raw_key)

      assert first_plan.affinity.kind == "idempotency_key"
      assert second_plan.affinity.kind == "idempotency_key"
      assert first_plan.affinity.key_hash == second_plan.affinity.key_hash
      assert byte_size(first_plan.affinity.key_hash) == 32
      assert first_plan.affinity.seed == first_plan.affinity.key_hash
      assert second_plan.affinity.seed == second_plan.affinity.key_hash
      assert candidate_ids(first_plan.candidates) == candidate_ids(second_plan.candidates)
      refute inspect(first_plan, limit: :infinity, printable_limit: :infinity) =~ raw_key
      refute inspect(second_plan, limit: :infinity, printable_limit: :infinity) =~ raw_key
    end

    test "deterministic_rotation rotates the current candidate list by seed" do
      setup = routing_setup(4)
      seed = "rotation-seed"
      base_ids = candidate_ids(setup.candidates)

      plan = plan_for(setup, "deterministic_rotation", seed)

      assert candidate_ids(plan.candidates) == rotated_ids(base_ids, seed)
    end

    test "deterministic_rotation is deterministic and not live round robin across calls" do
      setup = routing_setup(4)
      seed = "rotation-repeat-seed"

      first_plan = plan_for(setup, "deterministic_rotation", seed)
      second_plan = plan_for(setup, "deterministic_rotation", seed)

      assert candidate_ids(first_plan.candidates) == candidate_ids(second_plan.candidates)
      assert first_plan.selected_assignment_id == second_plan.selected_assignment_id
    end

    test "eligible codex session assignment remains preferred after strategy ordering" do
      setup = routing_setup(3)
      preferred_assignment = List.last(setup.assignments)
      seed = seed_avoiding_assignment(setup.candidates, preferred_assignment.id)

      plan = plan_for(setup, "bridge_ring", seed, session_assignment_id: preferred_assignment.id)

      assert plan.selected_assignment_id == preferred_assignment.id
    end

    test "codex session preference does not restore a candidate excluded before planning" do
      setup = routing_setup(3)
      excluded_assignment = List.last(setup.assignments)

      candidates =
        Enum.reject(setup.candidates, fn {assignment, _identity} ->
          assignment.id == excluded_assignment.id
        end)

      plan =
        plan_for(setup, "bridge_ring", "excluded-session-assignment",
          candidates: candidates,
          ring_size: 3,
          session_assignment_id: excluded_assignment.id
        )

      refute excluded_assignment.id in candidate_ids(plan.candidates)

      assert Enum.sort(candidate_ids(plan.candidates)) == Enum.sort(candidate_ids(candidates))
      assert length(plan.candidates) == 2
    end
  end

  describe "plan_route/1 deterministic distribution" do
    test "bridge_ring distributes first selection across fixed request seeds" do
      setup = routing_setup(3)

      assignment_ids = candidate_ids(setup.candidates)

      seeds =
        setup.assignments
        |> Enum.flat_map(fn assignment ->
          seeds_preferring_assignment(assignment_ids, assignment.id, 4)
        end)

      selected_ids =
        Enum.map(seeds, fn seed ->
          expected_ids = rendezvous_order_ids(setup.candidates, seed)
          plan = plan_for(setup, "bridge_ring", seed)

          assert candidate_ids(plan.candidates) == expected_ids
          assert plan.selected_assignment_id == hd(expected_ids)

          plan.selected_assignment_id
        end)

      expected_selected_ids = Enum.flat_map(setup.assignments, &List.duplicate(&1.id, 4))

      assert length(seeds) == 12
      assert selected_ids == expected_selected_ids

      selection_counts = Enum.frequencies(selected_ids)

      assert Enum.map(setup.assignments, &Map.fetch!(selection_counts, &1.id)) == [4, 4, 4]
    end

    test "deterministic_rotation distributes first selection across fixed request seeds" do
      setup = routing_setup(4)
      base_ids = candidate_ids(setup.candidates)

      seeds =
        0..3
        |> Enum.map(fn rotation_index ->
          seed_rotating_to_index(rotation_index, length(base_ids))
        end)

      selected_ids =
        Enum.map(seeds, fn seed ->
          expected_ids = rotated_ids(base_ids, seed)
          plan = plan_for(setup, "deterministic_rotation", seed)

          assert candidate_ids(plan.candidates) == expected_ids
          assert plan.selected_assignment_id == hd(expected_ids)

          plan.selected_assignment_id
        end)

      assert selected_ids == base_ids
    end

    test "least_recent_success uses assignment-global succeeded attempt recency and ignores failures" do
      setup = routing_setup(4)
      [first, second, third, fourth] = setup.assignments
      base_time = ~U[2026-05-09 10:00:00.000000Z]
      seed = seed_preferring_assignment([first.id, fourth.id], first.id)

      older_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "older"})

      newer_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "newer"})

      failed_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "failed"})

      attempt_fixture(older_request, second, %{
        attempt_number: 1,
        completed_at: DateTime.add(base_time, 10, :second)
      })

      attempt_fixture(newer_request, third, %{
        attempt_number: 1,
        completed_at: DateTime.add(base_time, 50, :second)
      })

      attempt_fixture(failed_request, second, %{
        attempt_number: 1,
        status: "failed",
        completed_at: DateTime.add(base_time, 90, :second)
      })

      attempt_fixture(failed_request, fourth, %{
        attempt_number: 2,
        status: "failed",
        completed_at: DateTime.add(base_time, 120, :second)
      })

      plan = plan_for(setup, "least_recent_success", seed)

      assert candidate_ids(plan.candidates) == [first.id, fourth.id, second.id, third.id]
      assert plan.selected_assignment_id == first.id
    end

    test "least_recent_success sorts timestamps chronologically across dates" do
      setup = routing_setup(2)
      [newest, oldest] = setup.assignments
      seed = seed_preferring_assignment([newest.id, oldest.id], newest.id)

      newest_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "newest-date"})

      oldest_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "oldest-date"})

      attempt_fixture(newest_request, newest, %{
        attempt_number: 1,
        completed_at: ~U[2026-06-01 00:00:00.000000Z]
      })

      attempt_fixture(oldest_request, oldest, %{
        attempt_number: 1,
        completed_at: ~U[2026-05-12 10:01:00.000000Z]
      })

      plan = plan_for(setup, "least_recent_success", seed)

      assert candidate_ids(plan.candidates) == [oldest.id, newest.id]
      assert plan.selected_assignment_id == oldest.id
    end

    test "least_recent_success breaks equal recency ties with rendezvous order" do
      setup = routing_setup(3)
      [first, second, third] = setup.assignments
      shared_time = ~U[2026-05-09 11:00:00.000000Z]
      seed = seed_preferring_assignment([first.id, second.id], first.id)

      shared_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "tie"})

      attempt_fixture(shared_request, first, %{attempt_number: 1, completed_at: shared_time})
      attempt_fixture(shared_request, second, %{attempt_number: 2, completed_at: shared_time})

      plan = plan_for(setup, "least_recent_success", seed)

      assert candidate_ids(plan.candidates) == [third.id, first.id, second.id]
      assert plan.selected_assignment_id == third.id
    end

    test "least_recent_success puts no-success candidates before older successes and ties them by rendezvous" do
      setup = routing_setup(4)
      [first, second, third, fourth] = setup.assignments
      shared_time = ~U[2026-05-09 12:00:00.000000Z]
      seed = seed_preferring_assignment([first.id, third.id], third.id)

      shared_request =
        request_fixture(setup.auth, %{model_id: setup.model.id, correlation_id: "no-success-tie"})

      attempt_fixture(shared_request, second, %{attempt_number: 1, completed_at: shared_time})
      attempt_fixture(shared_request, fourth, %{attempt_number: 2, completed_at: shared_time})

      plan = plan_for(setup, "least_recent_success", seed)

      no_success_candidates = [
        {first, Enum.at(setup.identities, 0)},
        {third, Enum.at(setup.identities, 2)}
      ]

      equal_success_candidates = [
        {second, Enum.at(setup.identities, 1)},
        {fourth, Enum.at(setup.identities, 3)}
      ]

      expected_ids =
        rendezvous_order_ids(no_success_candidates, seed) ++
          rendezvous_order_ids(equal_success_candidates, seed)

      assert candidate_ids(plan.candidates) == expected_ids
      assert plan.selected_assignment_id == hd(expected_ids)
    end
  end

  describe "plan_route/1 automatic strategy profiles" do
    test "cache locality cannot override opposing quota, recency, and rotation winners" do
      setup = routing_setup(4)
      [cache_winner, rotation_winner, recency_winner, quota_winner] = setup.assignments
      seed = seed_rotating_to_index(1, 4)
      key = prompt_cache_key_preferring_assignment(setup, candidate_ids(setup.candidates), cache_winner.id)
      assert hd(prompt_cache_order_ids(setup, setup.candidates, key)) == cache_winner.id

      Enum.each(Enum.with_index(setup.assignments), fn {assignment, index} ->
        prime_account_quota!(setup, assignment, Decimal.new(if(assignment.id == quota_winner.id, do: 10, else: 60 + index)))

        unless assignment.id == recency_winner.id do
          request = request_fixture(setup.auth, %{model_id: setup.model.id})
          attempt_fixture(request, assignment, %{completed_at: DateTime.add(DateTime.utc_now(), -60 - index, :second)})
        end
      end)

      for {strategy, winner} <- [{"bridge_ring", cache_winner}, {"deterministic_rotation", rotation_winner}, {"least_recent_success", recency_winner}, {"quota_first", quota_winner}] do
        no_key = plan_for_prompt_cache(setup, strategy, seed, nil)
        keyed = plan_for_prompt_cache(setup, strategy, seed, key)
        assert keyed.selected_assignment_id == winner.id

        if strategy == "bridge_ring" do
          assert keyed.request_metadata["routing_locality_status"] == "applied"
        else
          assert no_key.selected_assignment_id == winner.id
          assert candidate_ids(keyed.candidates) == candidate_ids(no_key.candidates)
          assert keyed.request_metadata["routing_locality_status"] == "disabled"
          assert keyed.request_metadata["routing_locality_unhonored_reason"] == "routing_strategy_policy"
        end

        refute inspect(keyed.request_metadata) =~ key
      end
    end
  end

  describe "automatic affinity and locality precedence" do
    test "all legacy combinations leave profile policy and durable identity precedence unchanged" do
      setup = routing_setup(3)
      session = %CodexSession{id: Ecto.UUID.generate()}
      [assignment | _] = setup.assignments
      key = prompt_cache_key_preferring_assignment(setup, candidate_ids(setup.candidates), assignment.id)

      for websocket <- [false, true], http <- [false, true], cache <- [false, true] do
        put_legacy_affinity_settings!(setup.pool, websocket, http, cache)

        for strategy <- RoutingStrategy.ids() do
          correlation = plan_for_prompt_cache(setup, strategy, "correlation-only", key)
          refute correlation.affinity.enabled?
          assert correlation.affinity.seed == "correlation-only"
          {selected, identity} = hd(correlation.candidates)
          assert :ok = BridgeRing.record_success(correlation, selected, identity)
          assert all_affinities(setup) == []
          assert correlation.locality.applied? == (strategy == "bridge_ring")

          initial_session = plan_for_prompt_cache(setup, strategy, "session-request", key, codex_session: session, idempotency_key: "synthetic-idempotency", request_id: "synthetic-request")
          assert initial_session.affinity.kind == "codex_session"
          assert initial_session.affinity.seed == session.id
          no_cache_session = plan_for_prompt_cache(setup, strategy, "different-request", nil, codex_session: session)
          assert candidate_ids(initial_session.candidates) == candidate_ids(no_cache_session.candidates)

          idempotent = plan_for_prompt_cache(setup, strategy, "idempotent-request", key, idempotency_key: "synthetic-idempotency", request_id: "synthetic-request")
          no_cache_idempotent = plan_for_prompt_cache(setup, strategy, "other-request", nil, idempotency_key: "synthetic-idempotency")
          assert idempotent.affinity.kind == "idempotency_key"
          assert candidate_ids(idempotent.candidates) == candidate_ids(no_cache_idempotent.candidates)
          request = plan_for_prompt_cache(setup, strategy, "correlation", nil, request_id: "synthetic-request")
          assert request.affinity.kind == "request_correlation"
        end
      end
    end

    test "session and idempotency success affinity overrides a different cache winner for every profile" do
      setup = routing_setup(3)

      for strategy <- RoutingStrategy.ids(), kind <- [:session, :idempotency] do
        opts =
          case kind do
            :session -> [codex_session: %CodexSession{id: Ecto.UUID.generate()}]
            :idempotency -> [idempotency_key: "synthetic-idempotency-#{strategy}"]
          end

        initial = plan_for_prompt_cache(setup, strategy, "first-turn", nil, opts)
        {assignment, identity} = List.last(initial.candidates)
        refute assignment.id == initial.selected_assignment_id
        assert :ok = BridgeRing.record_success(initial, assignment, identity)
        cache_winner = hd(initial.candidates) |> elem(0)
        key = prompt_cache_key_preferring_assignment(setup, candidate_ids(setup.candidates), cache_winner.id)
        assert hd(prompt_cache_order_ids(setup, setup.candidates, key)) == cache_winner.id
        continued = plan_for_prompt_cache(setup, strategy, "next-turn", key, opts)
        assert continued.affinity.status == "hit"
        assert continued.selected_assignment_id == assignment.id
        assert continued.locality.unhonored_reason == if(strategy == "bridge_ring", do: "durable_affinity_hit", else: "routing_strategy_policy")
      end
    end

    test "historical locality reason remains readable in attempt metadata" do
      setup = routing_setup(2)
      plan = plan_for_prompt_cache(setup, "bridge_ring", "historical-row", nil)
      {assignment, identity} = hd(plan.candidates)
      historical = %{plan | locality: %{plan.locality | status: "disabled", unhonored_reason: "pool_toggle_disabled"}}
      metadata = BridgeRing.attempt_metadata(historical, assignment, identity, 0)
      assert metadata["routing"]["routing_locality_unhonored_reason"] == "pool_toggle_disabled"
      assert metadata["routing"]["routing_locality_status"] == "disabled"
    end

    test "diagnostic precedence is transport, key or route, absent key, policy, count, continuity" do
      setup = routing_setup(2)
      session = %CodexSession{id: Ecto.UUID.generate()}

      for strategy <- RoutingStrategy.ids() do
        for {key, opts, reason} <- [
              {42, [websocket: true], "websocket_transport"},
              {" ", [], "prompt_cache_key_blank"},
              {String.duplicate("x", 257), [], "prompt_cache_key_oversized"},
              {42, [], "prompt_cache_key_invalid"},
              {"valid", [endpoint: "/backend-api/codex/responses/compact"], "route_excluded"},
              {"valid", [request_method: "GET"], "route_excluded"},
              {nil, [], "prompt_cache_key_absent"}
            ] do
          plan = plan_for_prompt_cache(setup, strategy, "diagnostic", key, Keyword.merge([candidates: [], codex_session: session], opts))
          assert plan.locality.status == "unavailable"
          assert plan.locality.unhonored_reason == reason
        end

        for {candidates, reason} <- [{[], "no_eligible_candidates"}, {Enum.take(setup.candidates, 1), "single_eligible_candidate"}, {setup.candidates, "codex_session_continuity"}] do
          plan = plan_for_prompt_cache(setup, strategy, "diagnostic", "valid", candidates: candidates, codex_session: session)
          assert plan.locality.unhonored_reason == if(strategy == "bridge_ring", do: reason, else: "routing_strategy_policy")
          refute plan.locality.applied?
        end
      end
    end

    test "cache seed remains stable and separate between API keys and Pools" do
      setup = routing_setup(3)
      other_key = active_api_key_fixture(setup.pool)
      other_key_setup = %{setup | auth: %{setup.auth | api_key: other_key.api_key}}
      other_pool_setup = routing_setup(3)
      key = "synthetic-shared-cache"

      plans = Enum.map([setup, other_key_setup, other_pool_setup], &plan_for_prompt_cache(&1, "bridge_ring", "tenant-request", key))
      assert length(Enum.uniq(Enum.map(plans, & &1.locality.seed_fingerprint))) == 3

      for {tenant, plan} <- Enum.zip([setup, other_key_setup, other_pool_setup], plans) do
        assert candidate_ids(plan.candidates) == prompt_cache_order_ids(tenant, tenant.candidates, key)
        repeated = plan_for_prompt_cache(tenant, "bridge_ring", "other-request", key)
        assert candidate_ids(repeated.candidates) == candidate_ids(plan.candidates)
      end
    end

    test "cache preference and durable affinity cannot bypass demotion or ring size" do
      setup = routing_setup(3)
      [preferred | _] = setup.assignments
      {assignment, identity} = candidate_by_id!(setup.candidates, preferred.id)
      key = prompt_cache_key_preferring_assignment(setup, candidate_ids(setup.candidates), preferred.id)
      assert hd(prompt_cache_order_ids(setup, setup.candidates, key)) == preferred.id
      insert_affinity!(setup, assignment, identity, "durable-request")
      insert_demotion!(setup, assignment, identity, "upstream_5xx")

      for strategy <- RoutingStrategy.ids() do
        for request_id <- [nil, "durable-request"] do
          plan = plan_for_prompt_cache(setup, strategy, "demotion", key, ring_size: 1, request_id: request_id)
          assert length(plan.candidates) == 1
          refute plan.selected_assignment_id == preferred.id
        end

        remaining = Enum.reject(setup.candidates, &(elem(&1, 0).id == preferred.id))
        plan = plan_for_prompt_cache(setup, strategy, "excluded", key, candidates: remaining, request_id: "durable-request", codex_session: %CodexSession{id: Ecto.UUID.generate(), pool_upstream_assignment_id: preferred.id})
        assert Enum.sort(candidate_ids(plan.candidates)) == Enum.sort(candidate_ids(remaining))
        assert plan.request_metadata["session_preference_status"] == "candidate_unavailable"
      end
    end
  end

  describe "plan_route/1 prompt-cache locality" do
    @tag :encrypted_reasoning_continuity
    test "encrypted reasoning uses soft prompt-cache locality without continuity state across instances" do
      # Given: a durable session already owned by a distinct gateway instance.
      setup = routing_setup(3)
      update_routing_settings!(setup.pool, "bridge_ring", length(setup.candidates))

      session_options =
        RequestOptions.for_websocket(%{
          accepted_turn_state: "ring-selection-existing-session",
          owner_instance_id: "ring-selection-node-a"
        })

      assert {:ok, %CodexSession{}} =
               SessionContinuity.start_codex_session(setup.auth, session_options)

      continuity_before = continuity_persistence_state(setup.auth)
      prompt_cache_key = "ring-selection-cache-#{System.unique_integer([:positive, :monotonic])}"
      encrypted_content = Base.encode64(:crypto.strong_rand_bytes(32))
      encrypted_content_fingerprint = sha256_fingerprint(encrypted_content)
      prompt_cache_key_fingerprint = sha256_fingerprint(prompt_cache_key)

      payload = %{
        "model" => setup.model.exposed_model_id,
        "prompt_cache_key" => prompt_cache_key,
        "input" => [
          %{
            "type" => "reasoning",
            "content" => nil,
            "encrypted_content" => encrypted_content
          }
        ]
      }

      request_options =
        Enum.map(
          [
            {"ring-selection-node-b", "ring-selection-request-b"},
            {"ring-selection-node-c", "ring-selection-request-c"}
          ],
          fn {
               owner_instance_id,
               request_id
             } ->
            RequestOptions.build(
              %{owner_instance_id: owner_instance_id, request_id: request_id},
              "/backend-api/codex/responses",
              payload
            )
          end
        )

      # When: each instance normalizes and offers the same current encrypted reasoning request.
      Enum.each(request_options, fn options ->
        assert options.routing.prompt_cache_key == prompt_cache_key_fingerprint
        assert options.continuity.previous_response_id == nil
        assert options.continuity.accepted_turn_state == nil
        assert options.continuity.codex_session == nil

        assert {:ok, encoded} =
                 PayloadNormalizer.upstream_payload(
                   payload,
                   setup.model,
                   "/backend-api/codex/responses",
                   options
                 )

        normalized_payload = CodexPooler.JSON.decode!(encoded)

        assert sha256_fingerprint(Map.fetch!(normalized_payload, "prompt_cache_key")) ==
                 prompt_cache_key_fingerprint

        assert [%{"type" => "reasoning", "content" => nil} = reasoning] =
                 Map.fetch!(normalized_payload, "input")

        assert sha256_fingerprint(Map.fetch!(reasoning, "encrypted_content")) ==
                 encrypted_content_fingerprint
      end)

      # Then: continuity does not touch shared persistence or hard-pin the route.
      {{{:ok, attached_on_node_b}, {:ok, attached_on_node_c}}, continuity_queries} =
        capture_repo_queries(fn ->
          [node_b_options, node_c_options] = request_options

          {RoutingSessionContinuity.attach_codex_session(setup.auth, payload, node_b_options), RoutingSessionContinuity.attach_codex_session(setup.auth, payload, node_c_options)}
        end)

      [node_b_options, node_c_options] = request_options
      assert attached_on_node_b == node_b_options
      assert attached_on_node_c == node_c_options
      assert continuity_queries == []

      Enum.each([attached_on_node_b, attached_on_node_c], fn options ->
        refute RoutingSessionContinuity.hard_pinned_continuity?(options, setup.model)

        assert {:ok, candidates} =
                 RoutingSessionContinuity.apply_codex_session_assignment(
                   setup.candidates,
                   options,
                   setup.model
                 )

        assert candidates == setup.candidates
      end)

      [node_b_plan, node_c_plan] =
        Enum.map(request_options, fn options ->
          BridgeRing.plan_route(%{
            auth: setup.auth,
            model: setup.model,
            candidates: setup.candidates,
            route_plan_input: RoutePlanInput.from_request_opts(options),
            request_options: options
          })
        end)

      expected_candidate_ids = prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)

      assert candidate_ids(node_b_plan.candidates) == expected_candidate_ids
      assert candidate_ids(node_c_plan.candidates) == expected_candidate_ids
      assert node_b_plan.selected_assignment_id == node_c_plan.selected_assignment_id
      assert node_b_plan.affinity.kind == "request_correlation"
      assert node_c_plan.affinity.kind == "request_correlation"
      assert node_b_plan.request_metadata["routing_locality_status"] == "applied"
      assert node_c_plan.request_metadata["routing_locality_status"] == "applied"
      assert node_b_plan.request_metadata["routing_locality_applied"] == true
      assert node_c_plan.request_metadata["routing_locality_applied"] == true
      assert continuity_persistence_state(setup.auth) == continuity_before
    end

    test "prompt-cache locality keeps the same selection for the same eligible set and seed" do
      setup = routing_setup(4)
      prompt_cache_key = "synthetic-cache-key-stable"
      expected_ids = prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)

      first_plan = plan_for_prompt_cache(setup, "bridge_ring", "request-a", prompt_cache_key)
      second_plan = plan_for_prompt_cache(setup, "bridge_ring", "request-b", prompt_cache_key)

      assert candidate_ids(first_plan.candidates) == expected_ids
      assert candidate_ids(second_plan.candidates) == expected_ids
      assert first_plan.selected_assignment_id == hd(expected_ids)
      assert second_plan.selected_assignment_id == hd(expected_ids)
      assert_prompt_cache_locality_applied!(first_plan, prompt_cache_key, hd(expected_ids), 4)
    end

    test "prompt-cache locality canonicalizes keys before hashing" do
      setup = routing_setup(4)
      prompt_cache_key = "synthetic-cache-key-canonical"
      expected_ids = prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)

      trimmed_plan = plan_for_prompt_cache(setup, "bridge_ring", "trimmed", prompt_cache_key)

      padded_plan =
        plan_for_prompt_cache(setup, "bridge_ring", "padded", "  #{prompt_cache_key}\n")

      assert candidate_ids(trimmed_plan.candidates) == expected_ids
      assert candidate_ids(padded_plan.candidates) == expected_ids
      assert trimmed_plan.selected_assignment_id == padded_plan.selected_assignment_id

      assert trimmed_plan.request_metadata["routing_locality_seed_fingerprint"] ==
               padded_plan.request_metadata["routing_locality_seed_fingerprint"]

      refute inspect(padded_plan.request_metadata) =~ prompt_cache_key
    end

    test "prompt-cache locality metadata reports unavailable absent typed routing seed" do
      setup = routing_setup(3)
      plan = plan_for(setup, "bridge_ring", "request-without-prompt-cache")

      assert plan.request_metadata["routing_locality_strategy"] == "prompt_cache_routing_locality"
      assert plan.request_metadata["routing_locality_status"] == "unavailable"
      assert plan.request_metadata["routing_locality_applied"] == false
      assert plan.request_metadata["routing_locality_eligible_candidate_count"] == 3

      assert plan.request_metadata["routing_locality_unhonored_reason"] ==
               "prompt_cache_key_absent"

      refute Map.has_key?(plan.request_metadata, "routing_locality_seed_fingerprint")
      refute Map.has_key?(plan.request_metadata, "routing_locality_assignment_fingerprint")
    end

    test "oversized prompt-cache keys are refused as locality seeds and named as oversized" do
      setup = routing_setup(3)
      oversized_key = "oversized-cache-key-" <> String.duplicate("x", 257)

      plan = plan_for_prompt_cache(setup, "bridge_ring", "oversized-request", oversized_key)

      assert plan.request_metadata["routing_locality_status"] == "unavailable"
      assert plan.request_metadata["routing_locality_applied"] == false

      assert plan.request_metadata["routing_locality_unhonored_reason"] ==
               "prompt_cache_key_oversized"

      refute Map.has_key?(plan.request_metadata, "routing_locality_seed_fingerprint")
      refute inspect(plan.request_metadata) =~ oversized_key
    end

    # A key the client sent never reads `prompt_cache_key_absent`: each refusal
    # names its bound, and a keyed request retargeted to a route that takes no
    # seed names the route (findings#255 rows 255-80 and 255-81).
    for {label, key, reason, opts} <- [
          {"blank", "  \t ", "prompt_cache_key_blank", []},
          {"non-string", 42, "prompt_cache_key_invalid", []},
          {"retargeted to compact", "retargeted-cache-key", "route_excluded", [retarget: "/backend-api/codex/responses/compact"]},
          {"sent to a GET", "get-cache-key", "route_excluded", [request_method: "GET"]}
        ] do
      @tag prompt_cache_key: key, expected_reason: reason, plan_opts: opts
      test "a #{label} prompt-cache key reads #{reason}", %{prompt_cache_key: key, expected_reason: reason, plan_opts: opts} do
        setup = routing_setup(3)
        plan = plan_for_prompt_cache(setup, "bridge_ring", "unusable-key-request", key, opts)

        assert plan.request_metadata["routing_locality_status"] == "unavailable"
        assert plan.request_metadata["routing_locality_applied"] == false
        assert plan.request_metadata["routing_locality_unhonored_reason"] == reason
        refute Map.has_key?(plan.request_metadata, "routing_locality_seed_fingerprint")
      end
    end

    test "eligible-set changes deterministically reselect among remaining candidates" do
      setup = routing_setup(4)
      prompt_cache_key = "synthetic-cache-key-reselect"
      full_expected_ids = prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)
      dropped_id = hd(full_expected_ids)

      remaining_candidates =
        Enum.reject(setup.candidates, fn {assignment, _identity} ->
          assignment.id == dropped_id
        end)

      remaining_expected_ids =
        prompt_cache_order_ids(setup, remaining_candidates, prompt_cache_key)

      plan =
        plan_for_prompt_cache(setup, "bridge_ring", "remaining-request", prompt_cache_key, candidates: remaining_candidates)

      refute dropped_id in candidate_ids(plan.candidates)
      assert candidate_ids(plan.candidates) == remaining_expected_ids
      assert plan.selected_assignment_id == hd(remaining_expected_ids)
    end

    test "prompt-cache locality cannot resurrect candidates absent after eligibility filtering" do
      setup = routing_setup(4)
      [filtered_assignment | remaining_assignments] = setup.assignments

      prompt_cache_key =
        prompt_cache_key_preferring_assignment(
          setup,
          candidate_ids(setup.candidates),
          filtered_assignment.id
        )

      remaining_ids = Enum.map(remaining_assignments, & &1.id)

      remaining_candidates =
        Enum.filter(setup.candidates, fn {assignment, _identity} ->
          assignment.id in remaining_ids
        end)

      expected_ids = prompt_cache_order_ids(setup, remaining_candidates, prompt_cache_key)

      plan =
        plan_for_prompt_cache(setup, "bridge_ring", "filtered-request", prompt_cache_key, candidates: remaining_candidates)

      refute filtered_assignment.id in candidate_ids(plan.candidates)
      assert candidate_ids(plan.candidates) == expected_ids
      assert plan.selected_assignment_id == hd(expected_ids)
    end

    test "durable continuity affinity wins over prompt-cache locality" do
      setup = routing_setup(4)
      request_id = "continuity-request-id"
      base_ids = rendezvous_order_ids(setup.candidates, request_id)
      sticky_id = List.last(base_ids)
      {sticky_assignment, sticky_identity} = candidate_by_id!(setup.candidates, sticky_id)

      prompt_cache_key =
        setup.candidates
        |> candidate_ids()
        |> Enum.reject(&(&1 == sticky_id))
        |> then(fn non_sticky_ids ->
          prompt_cache_key_preferring_assignment(
            setup,
            candidate_ids(setup.candidates),
            hd(non_sticky_ids)
          )
        end)

      refute hd(prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)) == sticky_id

      insert_affinity!(setup, sticky_assignment, sticky_identity, request_id)

      plan =
        plan_for_prompt_cache(setup, "bridge_ring", "continuity-request", prompt_cache_key, request_id: request_id)

      assert plan.affinity.status == "hit"
      assert plan.selected_assignment_id == sticky_id
      assert hd(candidate_ids(plan.candidates)) == sticky_id
      assert plan.request_metadata["routing_locality_status"] == "blocked_by_stronger_continuity"
      assert plan.request_metadata["routing_locality_applied"] == false
      assert plan.request_metadata["routing_locality_unhonored_reason"] == "durable_affinity_hit"
      refute plan.request_metadata["routing_locality_assignment_fingerprint"] == sticky_id
    end

    test "legacy disabled prompt-cache locality does not disable the cache profile" do
      setup = routing_setup(4)
      routing_seed = "toggle-disabled-seed"
      base_ids = rendezvous_order_ids(setup.candidates, routing_seed)
      prompt_preferred_id = List.last(base_ids)

      prompt_cache_key =
        prompt_cache_key_preferring_assignment(
          setup,
          candidate_ids(setup.candidates),
          prompt_preferred_id
        )

      assert hd(prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)) ==
               prompt_preferred_id

      refute prompt_preferred_id == hd(base_ids)

      put_legacy_affinity_settings!(setup.pool, false, false, false)
      plan = plan_for_prompt_cache(setup, "bridge_ring", routing_seed, prompt_cache_key)

      assert candidate_ids(plan.candidates) == prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)
      assert plan.selected_assignment_id == prompt_preferred_id
      assert plan.request_metadata["routing_locality_status"] == "applied"
      assert plan.request_metadata["routing_locality_applied"] == true
      refute Map.has_key?(plan.request_metadata, "routing_locality_unhonored_reason")
      refute plan.request_metadata["routing_locality_seed_fingerprint"] == prompt_cache_key
    end

    test "prompt-cache seed excludes route class" do
      setup = routing_setup(4)
      prompt_cache_key = "synthetic-cache-key-route-class"
      expected_ids = prompt_cache_order_ids(setup, setup.candidates, prompt_cache_key)

      http_plan =
        plan_for_prompt_cache(setup, "bridge_ring", "http-request", prompt_cache_key, payload: %{"stream" => false})

      stream_plan =
        plan_for_prompt_cache(setup, "bridge_ring", "stream-request", prompt_cache_key, payload: %{"stream" => true})

      assert http_plan.selected_assignment_id == hd(expected_ids)
      assert stream_plan.selected_assignment_id == hd(expected_ids)
      assert candidate_ids(http_plan.candidates) == expected_ids
      assert candidate_ids(stream_plan.candidates) == expected_ids
    end
  end

  describe "plan_route/1 quota-first edge cases" do
    test "quota_first orders by remaining quota before rendezvous tie-breaking" do
      setup = routing_setup(3)
      [low_remaining, high_remaining, middle_remaining] = setup.assignments
      [_low_identity, high_identity, _middle_identity] = setup.identities
      seed = seed_preferring_assignment([low_remaining.id, high_remaining.id], low_remaining.id)

      prime_account_quota!(setup, low_remaining, Decimal.new("90"))
      prime_account_quota!(setup, high_remaining, Decimal.new("10"))
      prime_account_quota!(setup, middle_remaining, Decimal.new("50"))
      quota_first_plan = plan_for(setup, "quota_first", seed)

      assert quota_first_plan.selected_assignment_id == high_remaining.id
      assert hd(quota_first_plan.candidates) == {high_remaining, high_identity}
    end

    test "quota_first breaks equal remaining-quota ties by rendezvous order" do
      setup = routing_setup(2)
      [first, second] = setup.assignments
      seed = seed_preferring_assignment([first.id, second.id], second.id)

      prime_account_quota!(setup, first, Decimal.new("40"))
      prime_account_quota!(setup, second, Decimal.new("40"))

      quota_first_plan = plan_for(setup, "quota_first", seed)
      expected_ids = rendezvous_order_ids(setup.candidates, seed)

      assert candidate_ids(quota_first_plan.candidates) == expected_ids
      assert quota_first_plan.selected_assignment_id == hd(expected_ids)
    end

    test "quota_first ignores credits when remaining quota ties" do
      setup = routing_setup(2)
      [lower_credit, higher_credit] = setup.assignments
      seed = seed_preferring_assignment([lower_credit.id, higher_credit.id], lower_credit.id)

      prime_account_quota!(setup, lower_credit, Decimal.new("40"), credits: 1)
      prime_account_quota!(setup, higher_credit, Decimal.new("40"), credits: 500)

      quota_first_plan = plan_for(setup, "quota_first", seed)
      expected_ids = rendezvous_order_ids(setup.candidates, seed)

      assert candidate_ids(quota_first_plan.candidates) == expected_ids
      assert quota_first_plan.selected_assignment_id == lower_credit.id
      assert quota_first_plan.selected_assignment_id == hd(expected_ids)
    end

    test "quota_first gives missing usable quota a zero capacity score" do
      setup = routing_setup(3)
      [unknown_quota, high_remaining, low_remaining] = setup.assignments
      seed = seed_preferring_assignment([unknown_quota.id, high_remaining.id], unknown_quota.id)

      prime_account_quota!(setup, high_remaining, Decimal.new("20"))
      prime_account_quota!(setup, low_remaining, Decimal.new("95"))

      quota_first_plan = plan_for(setup, "quota_first", seed)

      assert candidate_ids(quota_first_plan.candidates) == [
               high_remaining.id,
               low_remaining.id,
               unknown_quota.id
             ]

      assert quota_first_plan.selected_assignment_id == high_remaining.id
    end

    test "quota_first scores model-scoped quota with only in-scope usable windows" do
      setup = routing_setup(2)
      [requested_model_remaining, fallback_remaining] = setup.assignments

      seed =
        seed_preferring_assignment(
          [requested_model_remaining.id, fallback_remaining.id],
          fallback_remaining.id
        )

      prime_account_quota!(setup, requested_model_remaining, Decimal.new("5"))
      prime_model_quota!(setup, requested_model_remaining, Decimal.new("30"))

      prime_model_quota!(setup, requested_model_remaining, Decimal.new("99"),
        model: "other-model",
        upstream_model: "other-upstream-model"
      )

      prime_account_quota!(setup, fallback_remaining, Decimal.new("5"))
      prime_model_quota!(setup, fallback_remaining, Decimal.new("40"))

      quota_first_plan = plan_for(setup, "quota_first", seed)

      assert candidate_ids(quota_first_plan.candidates) == [
               requested_model_remaining.id,
               fallback_remaining.id
             ]

      assert quota_first_plan.selected_assignment_id == requested_model_remaining.id
    end

    @tag slow: "persists four quota observations and two routing configurations around the real request snapshot"
    test "quota_first and routing settings consume the request-local route-state snapshot" do
      setup = routing_setup(2)
      [snapshot_best, snapshot_worst] = setup.assignments
      seed = seed_preferring_assignment([snapshot_best.id, snapshot_worst.id], snapshot_worst.id)

      prime_account_quota!(setup, snapshot_best, Decimal.new("10"))
      prime_account_quota!(setup, snapshot_worst, Decimal.new("90"))
      update_routing_settings!(setup.pool, "quota_first", 2)

      request_options =
        RequestOptions.build(%{request_id: seed}, "/backend-api/codex/responses", %{})

      route_state =
        RouteState.new(%{
          visible_model: setup.model,
          candidates: setup.candidates,
          routing_settings: Pools.get_routing_settings(setup.pool)
        })
        |> RouteState.preload_routing_snapshots(setup.auth, setup.model, request_options)

      prime_account_quota!(setup, snapshot_best, Decimal.new("95"))
      prime_account_quota!(setup, snapshot_worst, Decimal.new("5"))
      update_routing_settings!(setup.pool, "bridge_ring", 2)

      request =
        request_fixture(setup.auth, %{
          model_id: setup.model.id,
          requested_model: setup.model.exposed_model_id,
          correlation_id: "#{seed}-snapshot"
        })

      plan =
        BridgeRing.plan_route(%{
          auth: setup.auth,
          model: setup.model,
          candidates: setup.candidates,
          route_plan_input: RoutePlanInput.from_reserved(%{request: request}),
          request_options: request_options,
          route_state: route_state
        })

      assert plan.strategy == "quota_first"
      assert plan.selected_assignment_id == snapshot_best.id
      assert hd(candidate_ids(plan.candidates)) == snapshot_best.id
    end

    test "quota_first excludes a post-snapshot observation until the route snapshot advances" do
      setup = routing_setup(2)
      [first_assignment, second_assignment] = setup.assignments
      [first_identity, second_identity] = setup.identities
      snapshot_at = ~U[2026-07-25 12:00:00.000000Z]
      refreshed_at = ~U[2026-07-25 12:00:00.000001Z]

      snapshots = %{
        first_identity.id => [
          account_window_at(Decimal.new("10"), snapshot_at),
          account_window_at(Decimal.new("95"), refreshed_at)
        ],
        second_identity.id => [
          account_window_at(Decimal.new("20"), snapshot_at)
        ]
      }

      route_state =
        RouteState.new(%{
          visible_model: setup.model,
          candidates: setup.candidates
        })
        |> put_test_quota_snapshots(snapshots, snapshot_at)

      snapshot_plan =
        plan_for(setup, "quota_first", "quota-snapshot-boundary", route_state: route_state)

      assert snapshot_plan.selected_assignment_id == first_assignment.id

      refreshed_route_state =
        put_test_quota_snapshots(route_state, snapshots, refreshed_at)

      refreshed_plan =
        plan_for(setup, "quota_first", "quota-snapshot-boundary", route_state: refreshed_route_state)

      assert refreshed_plan.selected_assignment_id == second_assignment.id
    end

    for {label, stale_used_percent} <- [{"no header row", nil}, {"a header row at 96%", 96}, {"an exhausted header row", 100}] do
      test "quota_first scores a confirmed reset on its new cycle with #{label} left from before the reset" do
        setup = routing_setup(2)
        [{reset_assignment, reset_identity}, {_low_assignment, low_identity} = low] = setup.candidates
        now = DateTime.utc_now()
        consumed_at = DateTime.add(now, -120)
        polled_at = DateTime.add(now, -30)

        reset_identity = confirm_saved_reset!(reset_identity, consumed_at, polled_at)
        candidates = [{reset_assignment, reset_identity}, low]

        fresh = weekly_window_at(polled_at, %{credits: nil, used_percent: Decimal.new(1), metadata: %{"credential_epoch" => 1, "rate_limit_allowed" => true, "rate_limit_reached" => false}})

        stale =
          for used <- List.wrap(unquote(stale_used_percent)),
              do: weekly_window_at(DateTime.add(consumed_at, -5), %{credits: nil, used_percent: Decimal.new(used), source: "codex_response_headers", reset_at: DateTime.add(now, 86_400)})

        nearly_exhausted = weekly_window_at(polled_at, %{credits: nil, used_percent: Decimal.new(90), reset_at: DateTime.add(now, 86_400)})

        route_state =
          RouteState.new(%{visible_model: setup.model, candidates: candidates})
          |> put_test_quota_snapshots(%{reset_identity.id => stale ++ [fresh], low_identity.id => [nearly_exhausted]}, now)

        plan = plan_for(setup, "quota_first", "quota-first-confirmed-reset", candidates: candidates, route_state: route_state)
        assert plan.selected_assignment_id == reset_assignment.id
      end
    end

    test "quota_first excludes nonqualifying exhaustion reports from snapshot capacity scoring" do
      setup = routing_setup(2)
      [reported_assignment, positive_assignment] = setup.assignments
      [reported_identity, positive_identity] = setup.identities
      snapshot_at = ~U[2026-08-07 12:00:00.000000Z]

      seed =
        seed_preferring_assignment(
          [reported_assignment.id, positive_assignment.id],
          reported_assignment.id
        )

      request =
        request_fixture(setup.auth, %{
          model_id: setup.model.id,
          requested_model: setup.model.exposed_model_id,
          correlation_id: "quota-first-exhaustion-controls"
        })

      route_plan_input = RoutePlanInput.from_reserved(%{request: request})
      update_routing_settings!(setup.pool, "quota_first", 2)

      excluded_controls = [
        {"stale", %{observed_at: DateTime.add(snapshot_at, -901, :second)}, reported_assignment.id},
        {"resetless", %{reset_at: nil}, reported_assignment.id},
        {"expired", %{reset_at: DateTime.add(snapshot_at, -1, :second)}, reported_assignment.id},
        {"active_limit_zero", %{active_limit: 0}, reported_assignment.id},
        {"used_percent_missing", %{used_percent: nil}, reported_assignment.id},
        {"credits_zero", %{credits: 0}, reported_assignment.id}
      ]

      Enum.each(excluded_controls, fn {label, attrs, expected_assignment_id} ->
        reported_windows = [
          account_window_at(Decimal.new("20"), snapshot_at),
          weekly_window_at(snapshot_at, attrs)
        ]

        route_state =
          RouteState.new(%{visible_model: setup.model, candidates: setup.candidates})
          |> put_test_quota_snapshots(
            %{
              reported_identity.id => reported_windows,
              positive_identity.id => [account_window_at(Decimal.new("40"), snapshot_at)]
            },
            snapshot_at
          )

        plan =
          quota_first_plan(setup, setup.candidates, route_plan_input, "#{seed}-#{label}", route_state: route_state)

        assert plan.selected_assignment_id == expected_assignment_id,
               "#{label} must stay out of capacity scoring"
      end)

      monthly_primary =
        quota_window_at(snapshot_at, %{
          window_kind: "primary",
          window_minutes: 43_200,
          used_percent: Decimal.new("100"),
          credits: 3
        })

      assert QuotaWindows.usable_window?(monthly_primary, snapshot_at)

      monthly_route_state =
        RouteState.new(%{visible_model: setup.model, candidates: setup.candidates})
        |> put_test_quota_snapshots(
          %{
            reported_identity.id => [monthly_primary],
            positive_identity.id => [account_window_at(Decimal.new("40"), snapshot_at)]
          },
          snapshot_at
        )

      monthly_plan =
        quota_first_plan(setup, setup.candidates, route_plan_input, "#{seed}-monthly-primary", route_state: monthly_route_state)

      assert monthly_plan.selected_assignment_id == positive_assignment.id
    end
  end

  describe "plan_route/1 affinity/demotion recovery" do
    test "affinity cannot resurrect a filtered assignment that is absent from eligible candidates" do
      setup = routing_setup(3)
      seed = "filtered-affinity-seed"
      filtered = active_upstream_assignment_fixture(setup.pool)

      insert_affinity!(setup, filtered.assignment, filtered.identity, seed)

      plan = plan_for(setup, "bridge_ring", seed)

      assert plan.affinity.status == "hit"
      assert filtered.assignment.id not in candidate_ids(plan.candidates)
      assert candidate_ids(plan.candidates) == rendezvous_order_ids(setup.candidates, seed)
    end

    test "affinity promotes an eligible sticky hit after strategy ordering" do
      setup = routing_setup(3)
      seed = "eligible-affinity-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      sticky_id = List.last(base_ids)
      {sticky_assignment, sticky_identity} = candidate_by_id!(setup.candidates, sticky_id)

      insert_affinity!(setup, sticky_assignment, sticky_identity, seed)

      plan = plan_for(setup, "bridge_ring", seed)

      assert plan.affinity.status == "hit"

      assert candidate_ids(plan.candidates) == [
               sticky_id | Enum.reject(base_ids, &(&1 == sticky_id))
             ]

      assert plan.selected_assignment_id == sticky_id
    end

    test "active demotion pushes an affinity hit behind non-demoted alternatives" do
      setup = routing_setup(3)
      seed = "affinity-then-demotion-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      sticky_id = List.last(base_ids)
      {sticky_assignment, sticky_identity} = candidate_by_id!(setup.candidates, sticky_id)

      insert_affinity!(setup, sticky_assignment, sticky_identity, seed)
      insert_demotion!(setup, sticky_assignment, sticky_identity, "upstream_5xx")

      plan = plan_for(setup, "bridge_ring", seed)

      assert plan.affinity.status == "hit"
      assert Map.has_key?(plan.demotions, sticky_id)

      assert candidate_ids(plan.candidates) ==
               Enum.reject(base_ids, &(&1 == sticky_id)) ++ [sticky_id]

      assert plan.selected_assignment_id == hd(Enum.reject(base_ids, &(&1 == sticky_id)))
    end

    test "active demotion overrides an eligible codex session preference" do
      setup = routing_setup(3)
      preferred_assignment = List.last(setup.assignments)

      {_assignment, preferred_identity} =
        candidate_by_id!(setup.candidates, preferred_assignment.id)

      insert_demotion!(setup, preferred_assignment, preferred_identity, "upstream_5xx")

      plan =
        plan_for(setup, "bridge_ring", "session-preference-demotion", session_assignment_id: preferred_assignment.id)

      assert List.last(candidate_ids(plan.candidates)) == preferred_assignment.id
      refute plan.selected_assignment_id == preferred_assignment.id
    end

    test "another process observes demotion only for the exact API key model assignment lane" do
      setup = in_db_observer(fn -> routing_setup(3) end)
      cleanup_unboxed_fixture(setup.pool.id, Enum.map(setup.identities, & &1.id))
      seed = "persisted-exact-demotion-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      demoted_id = hd(base_ids)
      {demoted_assignment, demoted_identity} = candidate_by_id!(setup.candidates, demoted_id)
      initial_plan = in_db_observer(fn -> plan_for(setup, "bridge_ring", seed) end)

      assert "upstream_model_unavailable" =
               in_db_observer(fn ->
                 BridgeRing.record_failure(
                   initial_plan,
                   demoted_assignment,
                   demoted_identity,
                   "upstream_model_unavailable"
                 )
               end)

      observed_plan = in_db_observer(fn -> plan_for(setup, "bridge_ring", seed) end)

      assert Map.has_key?(observed_plan.demotions, demoted_id)
      assert candidate_ids(observed_plan.candidates) == tl(base_ids) ++ [demoted_id]

      sibling_model =
        in_db_observer(fn ->
          model_fixture(setup.pool, %{
            exposed_model_id: "gpt-example-demotion-sibling",
            upstream_model_id: "upstream-gpt-example-demotion-sibling"
          })
        end)

      sibling_plan =
        in_db_observer(fn ->
          setup
          |> Map.put(:model, sibling_model)
          |> plan_for("bridge_ring", seed)
        end)

      assert sibling_plan.demotions == %{}
      assert candidate_ids(sibling_plan.candidates) == base_ids
      assert sibling_plan.selected_assignment_id == demoted_id
    end

    test "expired demotion is ignored when ordering candidates" do
      setup = routing_setup(3)
      seed = "expired-demotion-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      selected_id = hd(base_ids)
      {selected_assignment, selected_identity} = candidate_by_id!(setup.candidates, selected_id)

      insert_demotion!(setup, selected_assignment, selected_identity, "upstream_5xx",
        demoted_until: ~U[2026-05-09 10:00:00.000000Z],
        now: ~U[2026-05-09 09:59:00.000000Z]
      )

      plan = plan_for(setup, "bridge_ring", seed)

      assert plan.demotions == %{}
      assert candidate_ids(plan.candidates) == base_ids
      assert plan.selected_assignment_id == selected_id
    end

    test "record_success resolves active demotions for the successful assignment" do
      setup = routing_setup(3)
      seed = "success-resolves-demotion-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      demoted_id = hd(base_ids)
      {demoted_assignment, demoted_identity} = candidate_by_id!(setup.candidates, demoted_id)

      insert_demotion!(setup, demoted_assignment, demoted_identity, "upstream_5xx",
        demoted_until: nil,
        now: ~U[2026-05-09 10:00:00.000000Z]
      )

      demoted_plan = plan_for(setup, "bridge_ring", seed)

      assert Map.has_key?(demoted_plan.demotions, demoted_id)
      assert candidate_ids(demoted_plan.candidates) == tl(base_ids) ++ [demoted_id]

      assert :ok = BridgeRing.record_success(demoted_plan, demoted_assignment, demoted_identity)

      assert [] = active_demotions(setup, demoted_assignment)

      resolved_demotions = all_demotions(setup, demoted_assignment)
      assert [%BridgeDemotion{} = resolved_demotion] = resolved_demotions
      assert resolved_demotion.status == "resolved"

      recovered_plan = plan_for(setup, "bridge_ring", seed)

      assert recovered_plan.demotions == %{}
      assert candidate_ids(recovered_plan.candidates) == base_ids
      assert recovered_plan.selected_assignment_id == demoted_id
    end

    # A success is only counter-evidence for the demotion state that existed
    # when its own turn started. Production saw long turns clear rows written
    # after they began, one of them 61 s after its own start, which would cut a
    # 120 s repeat-overload window down to a fraction of its length
    # (icoretech/codex-pooler-findings#158).
    test "a success that began before a demotion existed leaves that demotion active" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "in-flight-success-key")
      {assignment, identity} = hd(plan.candidates)

      # One captured clock, taken after this turn planned its route, so the
      # demotion below is demonstrably younger than the turn that succeeds.
      after_planning = DateTime.utc_now()

      demotion =
        insert_demotion!(setup, assignment, identity, "upstream_5xx", now: DateTime.add(after_planning, 1, :millisecond))

      assert DateTime.compare(demotion.updated_at, after_planning) == :gt

      assert :ok = BridgeRing.record_success(plan, assignment, identity)

      assert [%BridgeDemotion{} = still_demoted] = active_demotions(setup, assignment)
      assert still_demoted.id == demotion.id
      assert still_demoted.status == "active"
      assert still_demoted.demoted_until == demotion.demoted_until
    end

    test "bridge_ring_size truncates candidates after strategy ordering affinity and demotion" do
      setup = routing_setup(4)
      seed = "ring-size-truncation-seed"
      base_ids = rendezvous_order_ids(setup.candidates, seed)
      sticky_id = List.last(base_ids)
      demoted_id = Enum.at(base_ids, 1)
      {sticky_assignment, sticky_identity} = candidate_by_id!(setup.candidates, sticky_id)
      {demoted_assignment, demoted_identity} = candidate_by_id!(setup.candidates, demoted_id)

      insert_affinity!(setup, sticky_assignment, sticky_identity, seed)
      insert_demotion!(setup, demoted_assignment, demoted_identity, "upstream_5xx")

      plan = plan_for(setup, "bridge_ring", seed, ring_size: 2)

      affinity_order = [sticky_id | Enum.reject(base_ids, &(&1 == sticky_id))]
      expected_ids = Enum.reject(affinity_order, &(&1 == demoted_id)) ++ [demoted_id]

      assert plan.bridge_ring_size == 2
      assert candidate_ids(plan.candidates) == Enum.take(expected_ids, 2)
      assert length(plan.candidates) == 2
      assert plan.selected_assignment_id == hd(expected_ids)
    end
  end

  # The windowless provider-availability tier is a quota tier, and demotion is
  # an ordering penalty inside it: ordinary_active ++ ordinary_demoted ++
  # windowless_active ++ windowless_demoted, each group in strategy order.
  describe "plan_route/1 windowless tier and demotion precedence" do
    test "weekly-only and precise ordinary capacity retain strategy and demotion order" do
      %{setup: setup, candidates: [weekly, ordinary], route_state: route_state} =
        tiered_setup([:weekly, :ordinary])

      plan = tiered_plan(setup, [weekly, ordinary], route_state)
      assert candidate_ids(plan.candidates) == candidate_ids([weekly, ordinary])

      demote!(setup, weekly)
      demoted_plan = tiered_plan(setup, [weekly, ordinary], route_state)
      assert candidate_ids(demoted_plan.candidates) == candidate_ids([ordinary, weekly])
    end

    test "credits follow independent non-credit capacity and precede legacy windowless capacity" do
      %{setup: setup, candidates: [legacy, credit, windowless, ordinary], route_state: route_state} =
        tiered_setup([:legacy_windowless, :credits, :windowless, :ordinary])

      demote!(setup, ordinary)
      demote!(setup, windowless)
      demote!(setup, credit)

      plan = tiered_plan(setup, [legacy, credit, windowless, ordinary], route_state)

      assert candidate_ids(plan.candidates) == candidate_ids([ordinary, windowless, credit, legacy])
      assert plan.selected_assignment_id == candidate_id(ordinary)
    end

    test "legacy windowless capacity remains behind ordinary capacity before truncation" do
      %{setup: setup, candidates: [legacy, ordinary], route_state: route_state} =
        tiered_setup([:legacy_windowless, :ordinary])

      demote!(setup, ordinary)
      plan = tiered_plan(setup, [legacy, ordinary], route_state, ring_size: 1)

      assert candidate_ids(plan.candidates) == candidate_ids([ordinary])
    end

    test "a demoted ordinary candidate stays ahead of an active windowless candidate" do
      %{setup: setup, candidates: [windowless, ordinary], route_state: route_state} =
        tiered_setup([:windowless, :ordinary])

      demote!(setup, ordinary)

      plan = tiered_plan(setup, [windowless, ordinary], route_state)

      assert Map.keys(plan.demotions) == candidate_ids([ordinary])
      assert candidate_ids(plan.candidates) == candidate_ids([ordinary, windowless])
      assert plan.selected_assignment_id == candidate_id(ordinary)
    end

    test "a demoted windowless candidate falls behind an active windowless candidate" do
      %{setup: setup, candidates: [demoted, active, ordinary], route_state: route_state} =
        tiered_setup([:windowless, :windowless, :ordinary])

      demote!(setup, demoted)

      plan = tiered_plan(setup, [demoted, active, ordinary], route_state)

      assert candidate_ids(plan.candidates) == candidate_ids([ordinary, active, demoted])
      assert plan.selected_assignment_id == candidate_id(ordinary)
    end

    test "when every candidate is demoted the tier and strategy order still decide" do
      %{setup: setup, candidates: candidates, route_state: route_state} =
        tiered_setup([:windowless, :ordinary, :windowless, :ordinary])

      [windowless_a, ordinary_a, windowless_b, ordinary_b] = candidates
      Enum.each(candidates, &demote!(setup, &1))

      plan = tiered_plan(setup, candidates, route_state)

      assert map_size(plan.demotions) == 4

      assert candidate_ids(plan.candidates) ==
               candidate_ids([ordinary_a, ordinary_b, windowless_a, windowless_b])

      assert plan.selected_assignment_id == candidate_id(ordinary_a)
    end

    test "ring truncation keeps tiers and demotion order, so healthy windowless or demoted candidates can fall outside the ring" do
      %{setup: setup, candidates: candidates, route_state: route_state} =
        tiered_setup([:windowless, :ordinary, :ordinary, :windowless])

      [windowless_active, ordinary_demoted, ordinary_active, windowless_demoted] = candidates
      demote!(setup, ordinary_demoted)
      demote!(setup, windowless_demoted)

      full_order = [ordinary_active, ordinary_demoted, windowless_active, windowless_demoted]

      three_plan = tiered_plan(setup, candidates, route_state, ring_size: 3)

      assert three_plan.bridge_ring_size == 3
      assert candidate_ids(three_plan.candidates) == candidate_ids(Enum.take(full_order, 3))
      refute candidate_id(windowless_demoted) in candidate_ids(three_plan.candidates)

      # The ring is truncated after ordering: a demoted ordinary candidate keeps
      # its ring slot while the healthy windowless candidate is dropped.
      two_plan = tiered_plan(setup, candidates, route_state, ring_size: 2)

      assert candidate_ids(two_plan.candidates) ==
               candidate_ids([ordinary_active, ordinary_demoted])

      refute candidate_id(windowless_active) in candidate_ids(two_plan.candidates)
      assert two_plan.selected_assignment_id == candidate_id(ordinary_active)

      # Demotion lookup still covers the whole eligible set, not only the ring.
      assert Enum.sort(Map.keys(two_plan.demotions)) ==
               Enum.sort(candidate_ids([ordinary_demoted, windowless_demoted]))
    end
  end

  describe "record_success/3 concurrency" do
    test "concurrent first successes for the same affinity key leave one active affinity" do
      setup = routing_setup(2)
      seed = "concurrent-affinity-key"
      plan = plan_for(setup, "bridge_ring", seed)
      {assignment, identity} = hd(plan.candidates)
      concurrency = 8

      assert plan.affinity.status == "miss"

      assert List.duplicate(:ok, concurrency) ==
               run_concurrently(concurrency, fn ->
                 BridgeRing.record_success(plan, assignment, identity)
               end)

      active_affinities = active_affinities(setup, seed)
      assert [%BridgeAffinity{} = affinity] = active_affinities
      assert affinity.pool_upstream_assignment_id == assignment.id
      assert affinity.upstream_identity_id == identity.id
      assert affinity.metadata == %{"source" => "gateway_success"}
      refute is_nil(affinity.last_hit_at)
      assert DateTime.compare(affinity.created_at, affinity.updated_at) in [:lt, :eq]
    end

    test "prompt-cache locality is not persisted as durable affinity" do
      setup = routing_setup(3)
      prompt_cache_key = "synthetic-cache-key-stateless"
      plan = plan_for_prompt_cache(setup, "bridge_ring", "stateless-request", prompt_cache_key)
      {assignment, identity} = hd(plan.candidates)

      assert plan.affinity.status == "disabled"
      assert :ok = BridgeRing.record_success(plan, assignment, identity)
      assert [] = all_affinities(setup)
    end
  end

  # The affinity row is one event record under one ordering key, so these assert
  # the whole tuple -- assignment, identity, metadata, both timestamps -- rather
  # than one field, and they drive `record_success/3` and `record_failure/5`
  # rather than the upsert, because the ordering rule is only worth anything
  # where the real success and failure paths reach it.
  describe "affinity event ordering" do
    test "the later completion of two overlapping turns owns the whole tuple" do
      setup = routing_setup(2)
      seed = "affinity-overlap-ordering-key"
      [{early_assignment, early_identity}, {late_assignment, late_identity}] = setup.candidates

      # Both turns plan before either finishes: one key, two turns in flight.
      early_plan = plan_for(setup, "bridge_ring", seed)
      late_plan = plan_for(setup, "bridge_ring", seed)

      assert early_plan.affinity.status == "miss"
      assert late_plan.affinity.status == "miss"

      assert :ok = BridgeRing.record_success(early_plan, early_assignment, early_identity)
      assert [%BridgeAffinity{} = after_early] = active_affinities(setup, seed)
      assert after_early.pool_upstream_assignment_id == early_assignment.id

      assert :ok = BridgeRing.record_success(late_plan, late_assignment, late_identity)

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == after_early.id
      assert row.pool_upstream_assignment_id == late_assignment.id
      assert row.upstream_identity_id == late_identity.id
      assert row.metadata == %{"source" => "gateway_success"}
      assert row.updated_at == row.last_hit_at
      assert DateTime.compare(row.last_hit_at, after_early.last_hit_at) == :gt
      assert is_nil(row.last_miss_at)
    end

    test "a completion older than the stored event moves no part of the tuple" do
      setup = routing_setup(2)
      seed = "affinity-stale-completion-key"

      [{stored_assignment, stored_identity}, {stale_assignment, stale_identity}] =
        setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 stored_assignment,
                 stored_identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)

      # The clock model is each writer's own wall clock at the moment its
      # outcome lands, so the out-of-order writer is a node whose clock runs
      # ahead: its event is already stamped in this writer's future. Only the
      # stored row is posed; what is asserted is what the real success path
      # does to it afterwards.
      skewed = DateTime.add(stored.updated_at, 5, :second)

      assert {1, nil} =
               BridgeAffinity
               |> where([row], row.id == ^stored.id)
               |> Repo.update_all(set: [last_hit_at: skewed, updated_at: skewed])

      stale_plan = plan_for(setup, "bridge_ring", seed)
      assert stale_plan.affinity.status == "hit"

      assert :ok = BridgeRing.record_success(stale_plan, stale_assignment, stale_identity)

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == stored.id
      assert row.pool_upstream_assignment_id == stored_assignment.id
      assert row.upstream_identity_id == stored_identity.id
      assert row.last_hit_at == skewed
      assert row.updated_at == skewed
      assert row.metadata == %{"source" => "gateway_success"}

      # The hint the ring reads is the one the stale completion failed to move.
      replanned = plan_for(setup, "bridge_ring", seed)
      {promoted_assignment, _identity} = hd(replanned.candidates)

      assert replanned.affinity.status == "hit"
      assert replanned.affinity.row.pool_upstream_assignment_id == stored_assignment.id
      assert promoted_assignment.id == stored_assignment.id
    end

    test "a failure older than the stored event moves no part of the tuple" do
      setup = routing_setup(2)
      seed = "affinity-stale-miss-key"

      [{stored_assignment, stored_identity}, {stale_assignment, stale_identity}] =
        setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 stored_assignment,
                 stored_identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)
      skewed = DateTime.add(stored.updated_at, 5, :second)

      assert {1, nil} =
               BridgeAffinity
               |> where([row], row.id == ^stored.id)
               |> Repo.update_all(set: [last_miss_at: skewed, updated_at: skewed])

      stale_plan = plan_for(setup, "bridge_ring", seed)
      assert stale_plan.affinity.status == "hit"

      assert "upstream_5xx" ==
               BridgeRing.record_failure(
                 stale_plan,
                 stale_assignment,
                 stale_identity,
                 "upstream_5xx"
               )

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == stored.id
      assert row.last_miss_at == skewed
      assert row.updated_at == skewed
      assert row.last_hit_at == stored.last_hit_at
      assert row.pool_upstream_assignment_id == stored_assignment.id
      assert row.upstream_identity_id == stored_identity.id
    end

    # The positive half of the miss rule: fencing that refused everything would
    # satisfy the stale case above and record nothing at all.
    test "a failure newer than the stored event records the miss" do
      setup = routing_setup(2)
      seed = "affinity-ordered-miss-key"
      [{assignment, identity} | _rest] = setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 assignment,
                 identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)
      assert is_nil(stored.last_miss_at)

      assert "upstream_5xx" ==
               BridgeRing.record_failure(
                 plan_for(setup, "bridge_ring", seed),
                 assignment,
                 identity,
                 "upstream_5xx"
               )

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == stored.id
      assert row.last_miss_at == row.updated_at
      assert DateTime.compare(row.last_miss_at, stored.updated_at) == :gt
      assert row.last_hit_at == stored.last_hit_at
      assert row.pool_upstream_assignment_id == assignment.id
      assert row.upstream_identity_id == identity.id
    end
  end

  # The fence from #163 refuses by applying no row, and both writers returned
  # `:ok` either way, so a replica whose clock ran backwards lost every affinity
  # write it attempted and nothing recorded it. These cover the counter that
  # makes the refusal visible, and — more importantly than the counter — that
  # the refusal still cannot fail a turn whose work is already finalized.
  describe "affinity stale-write signal" do
    test "a fenced success upsert is counted and still returns :ok" do
      setup = routing_setup(2)
      seed = "affinity-stale-write-success-key"

      [{stored_assignment, stored_identity}, {stale_assignment, stale_identity}] =
        setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 stored_assignment,
                 stored_identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)
      pose_event_clock_ahead(stored, last_hit_at: 5)

      stale_plan = plan_for(setup, "bridge_ring", seed)
      capture_stale_writes()

      assert :ok = BridgeRing.record_success(stale_plan, stale_assignment, stale_identity)

      assert_receive {:affinity_stale_write, _event, %{count: 1}, metadata}
      assert metadata.operation == "success_upsert"
      # Pinned to the kind the planner actually produced, so a new affinity kind
      # that the telemetry vocabulary does not know fails here rather than
      # silently exporting `unknown`.
      assert metadata.affinity_kind == stale_plan.affinity.kind
      assert metadata.affinity_kind in AffinityTelemetry.affinity_kinds()
      refute Map.has_key?(metadata, :node)
      refute_stale_write()

      # Observability only: the row the fence protected is untouched.
      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == stored.id
      assert row.pool_upstream_assignment_id == stored_assignment.id
    end

    test "a fenced miss update is counted and still returns its reason code" do
      setup = routing_setup(2)
      seed = "affinity-stale-write-miss-key"

      [{stored_assignment, stored_identity}, {stale_assignment, stale_identity}] =
        setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 stored_assignment,
                 stored_identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)
      pose_event_clock_ahead(stored, last_miss_at: 5)

      stale_plan = plan_for(setup, "bridge_ring", seed)
      assert stale_plan.affinity.status == "hit"
      capture_stale_writes()

      assert "upstream_5xx" ==
               BridgeRing.record_failure(
                 stale_plan,
                 stale_assignment,
                 stale_identity,
                 "upstream_5xx"
               )

      assert_receive {:affinity_stale_write, _event, %{count: 1}, metadata}
      assert metadata.operation == "miss_update"
      assert metadata.affinity_kind == stale_plan.affinity.kind
      assert metadata.affinity_kind in AffinityTelemetry.affinity_kinds()
      refute_stale_write()
    end

    # Without this a counter wired to fire on every write would satisfy both
    # cases above. It also fixes the meaning of the first write on a key: there
    # is no stored event to be older than, so it is not a stale write.
    test "an in-order write is not counted, and neither is the first write on a key" do
      setup = routing_setup(2)
      seed = "affinity-in-order-key"
      [{assignment, identity} | _rest] = setup.candidates

      capture_stale_writes()

      # First success: an insert, with no stored event to be fenced against.
      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 assignment,
                 identity
               )

      refute_stale_write()

      # First failure on a key with no row at all: nothing is written, and a
      # write that never happened is not a refused one.
      assert "upstream_5xx" ==
               BridgeRing.record_failure(
                 plan_for(setup, "bridge_ring", "affinity-in-order-rowless-key"),
                 assignment,
                 identity,
                 "upstream_5xx"
               )

      refute_stale_write()

      # A later success and a later failure on the stored key both apply.
      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 assignment,
                 identity
               )

      assert "upstream_5xx" ==
               BridgeRing.record_failure(
                 plan_for(setup, "bridge_ring", seed),
                 assignment,
                 identity,
                 "upstream_5xx"
               )

      refute_stale_write()
      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.last_miss_at == row.updated_at
    end

    # Two processes, one key, deliberately ordered event clocks: the writer
    # whose clock runs ahead lands, the writer behind it is refused. Only the
    # second is counted, which is what makes this a stale-write signal rather
    # than a generic affinity miss.
    test "only the writer behind the stored event is counted" do
      setup = routing_setup(2)
      seed = "affinity-two-writer-key"

      [{ahead_assignment, ahead_identity}, {behind_assignment, behind_identity}] =
        setup.candidates

      ahead_plan = plan_for(setup, "bridge_ring", seed)
      behind_plan = plan_for(setup, "bridge_ring", seed)

      capture_stale_writes()

      ahead =
        Task.async(fn ->
          :ok = BridgeRing.record_success(ahead_plan, ahead_assignment, ahead_identity)

          # This writer's own clock is the one that runs ahead of its peer's.
          [stored] = active_affinities(setup, seed)
          pose_event_clock_ahead(stored, last_hit_at: 5)
          stored.id
        end)

      stored_id = Task.await(ahead, 5_000)
      refute_stale_write()

      behind =
        Task.async(fn ->
          BridgeRing.record_success(behind_plan, behind_assignment, behind_identity)
        end)

      assert :ok = Task.await(behind, 5_000)

      assert_receive {:affinity_stale_write, _event, %{count: 1}, metadata}
      assert metadata.operation == "success_upsert"
      assert metadata.affinity_kind == behind_plan.affinity.kind
      refute_stale_write()

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.id == stored_id
      assert row.pool_upstream_assignment_id == ahead_assignment.id
    end

    # The property that outranks the metric: the turn has already settled, so a
    # broken handler must cost nothing.
    test "a handler that raises does not fail the settled turn" do
      setup = routing_setup(2)
      seed = "affinity-raising-handler-key"

      [{stored_assignment, stored_identity}, {stale_assignment, stale_identity}] =
        setup.candidates

      assert :ok =
               BridgeRing.record_success(
                 plan_for(setup, "bridge_ring", seed),
                 stored_assignment,
                 stored_identity
               )

      assert [%BridgeAffinity{} = stored] = active_affinities(setup, seed)
      pose_event_clock_ahead(stored, last_hit_at: 5)

      handler_id = "affinity-stale-write-raising-#{System.unique_integer([:positive])}"

      :ok =
        :telemetry.attach(
          handler_id,
          AffinityTelemetry.event(),
          fn _event, _measurements, _metadata, _config ->
            raise "handler exploded"
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      stale_plan = plan_for(setup, "bridge_ring", seed)

      ExUnit.CaptureLog.capture_log(fn ->
        assert :ok =
                 BridgeRing.record_success(stale_plan, stale_assignment, stale_identity)
      end)

      assert [%BridgeAffinity{} = row] = active_affinities(setup, seed)
      assert row.pool_upstream_assignment_id == stored_assignment.id
    end
  end

  describe "record_overload/4" do
    test "writes an ordering-only demotion and leaves affinity alone" do
      setup = routing_setup(2)
      seed = "overload-demotion-key"
      plan = plan_for(setup, "bridge_ring", seed)
      {assignment, identity} = hd(plan.candidates)

      assert "provider_overloaded" == BridgeRing.record_overload(plan, assignment, identity)

      assert [%BridgeDemotion{} = demotion] = active_demotions(setup, assignment)
      assert demotion.reason_code == "provider_overloaded"
      assert demotion.upstream_identity_id == identity.id
      assert demotion.metadata == %{"source" => "gateway_overload"}
      assert demotion.attempt_count == 1
      assert DateTime.diff(demotion.demoted_until, demotion.created_at, :second) == 20

      # The session's prompt cache has to survive one overload, so unlike an
      # ordinary failure this records no affinity miss at all.
      assert [] == all_affinities(setup)
    end

    test "a second overload while the window is open extends it" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "overload-repeat-key")
      {assignment, identity} = hd(plan.candidates)

      assert "provider_overloaded" == BridgeRing.record_overload(plan, assignment, identity)
      assert "provider_overloaded" == BridgeRing.record_overload(plan, assignment, identity)

      assert [%BridgeDemotion{} = demotion] = active_demotions(setup, assignment)
      assert demotion.attempt_count == 2
      assert DateTime.diff(demotion.demoted_until, demotion.created_at, :second) == 120
    end

    test "an ordinary failure demotion is not a repeat, and its longer window survives" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "overload-after-failure-key")
      {assignment, identity} = hd(plan.candidates)

      assert "upstream_5xx" ==
               BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")

      assert "provider_overloaded" == BridgeRing.record_overload(plan, assignment, identity)

      # One row: both write the same conflict target. The overload is a first
      # one, because the open window belongs to a different reason, and the
      # conflict clause keeps the later expiry rather than cutting it short.
      assert [%BridgeDemotion{} = demotion] = active_demotions(setup, assignment)
      assert demotion.reason_code == "provider_overloaded"
      assert DateTime.diff(demotion.demoted_until, demotion.created_at, :second) == 60
    end

    # An overload is a claim about the provider's capacity at one moment, not
    # about this route's health, so one success is not counter-evidence for it.
    # The window is the whole penalty and it expires on its own.
    test "a success does not clear a live overload window" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "overload-live-window-key")
      {assignment, identity} = hd(plan.candidates)

      assert "provider_overloaded" == BridgeRing.record_overload(plan, assignment, identity)
      assert [%BridgeDemotion{} = overload] = active_demotions(setup, assignment)

      # One captured clock: after the overload row exists and before the next
      # turn plans, so that turn demonstrably begins after the demotion and the
      # window is demonstrably still live when it succeeds. Only the overload
      # rule can spare this row; the start fence cannot.
      after_overload = DateTime.utc_now()
      assert DateTime.compare(after_overload, overload.updated_at) == :gt
      assert DateTime.compare(overload.demoted_until, after_overload) == :gt

      later_plan = plan_for(setup, "bridge_ring", "overload-live-window-key")

      assert :ok = BridgeRing.record_success(later_plan, assignment, identity)

      assert [%BridgeDemotion{} = still_demoted] = active_demotions(setup, assignment)
      assert still_demoted.id == overload.id
      assert still_demoted.reason_code == "provider_overloaded"
      assert still_demoted.demoted_until == overload.demoted_until
    end

    # Nothing is left to truncate once the window has lapsed: routing and repeat
    # escalation both already ignore it, so resolving keeps the operator-visible
    # active count honest at no behavioral cost.
    test "two concurrent first overloads escalate through their shared database row" do
      setup = in_db_observer(fn -> routing_setup(2) end)
      cleanup_unboxed_fixture(setup.pool.id, Enum.map(setup.identities, & &1.id))
      plan = in_db_observer(fn -> plan_for(setup, "bridge_ring", "overload-two-backends") end)
      {assignment, identity} = hd(plan.candidates)
      parent = self()
      ref = make_ref()
      handler_id = {__MODULE__, ref}
      on_exit(fn -> :telemetry.detach(handler_id) end)

      :ok =
        :telemetry.attach(
          handler_id,
          [:codex_pooler, :repo, :query],
          fn _event, _measurements, metadata, _config ->
            query = String.upcase(Map.get(metadata, :query, ""))

            if Process.get({__MODULE__, :overload_read_barrier}) == ref and
                 String.starts_with?(query, "SELECT TRUE") and
                 String.contains?(query, "BRIDGE_DEMOTIONS") do
              Process.delete({__MODULE__, :overload_read_barrier})
              send(parent, {:overload_read_done, ref, self()})

              receive do
                {:release_overload_write, ^ref} -> :ok
              after
                15_000 -> raise "overload write barrier was not released"
              end
            end
          end,
          nil
        )

      tasks =
        for _ <- 1..2 do
          Task.async(fn ->
            Sandbox.unboxed_run(Repo, fn ->
              %{rows: [[backend]]} = Repo.query!("SELECT pg_backend_pid()")
              send(parent, {:overload_backend, ref, backend})
              Process.put({__MODULE__, :overload_read_barrier}, ref)
              BridgeRing.record_overload(plan, assignment, identity)
            end)
          end)
        end

      on_exit(fn ->
        Enum.each(tasks, fn task ->
          if Process.alive?(task.pid), do: Process.exit(task.pid, :kill)
        end)
      end)

      assert_receive {:overload_backend, ^ref, first_backend}, 15_000
      assert_receive {:overload_backend, ^ref, second_backend}, 15_000
      refute first_backend == second_backend
      assert_receive {:overload_read_done, ^ref, first}, 15_000
      assert_receive {:overload_read_done, ^ref, second}, 15_000
      send(first, {:release_overload_write, ref})
      send(second, {:release_overload_write, ref})

      assert Enum.map(tasks, &Task.await(&1, 15_000)) == [
               "provider_overloaded",
               "provider_overloaded"
             ]

      demotion =
        in_db_observer(fn ->
          Repo.one!(from d in BridgeDemotion, where: d.pool_id == ^setup.pool.id)
        end)

      assert demotion.attempt_count == 2
      assert DateTime.diff(demotion.demoted_until, demotion.updated_at, :second) == 120
    end

    test "an ordinary failure extends a first overload without making it resolvable" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "overload-first-mixed")
      {assignment, identity} = hd(plan.candidates)
      assert "provider_overloaded" = BridgeRing.record_overload(plan, assignment, identity)
      assert [first] = active_demotions(setup, assignment)
      assert DateTime.diff(first.demoted_until, first.created_at, :second) == 20

      assert "upstream_5xx" =
               BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")

      assert [extended] = active_demotions(setup, assignment)
      assert extended.reason_code == "provider_overloaded"
      assert DateTime.diff(extended.demoted_until, extended.updated_at, :second) == 60
      later_plan = plan_for(setup, "bridge_ring", "overload-first-mixed")
      assert :ok = BridgeRing.record_success(later_plan, assignment, identity)
      assert [retained] = active_demotions(setup, assignment)
      assert retained.demoted_until == extended.demoted_until
    end

    test "an older ordinary failure cannot shorten or relabel newer overload evidence" do
      setup = routing_setup(2)
      {assignment, identity} = hd(setup.candidates)
      peer_event = DateTime.add(DateTime.utc_now(), 30, :second)

      overload =
        insert_demotion!(setup, assignment, identity, "provider_overloaded",
          now: peer_event,
          demoted_until: DateTime.add(peer_event, 120, :second)
        )

      plan = plan_for(setup, "bridge_ring", "overload-newer-peer")
      assert DateTime.compare(plan.planned_at, peer_event) == :lt

      assert "upstream_5xx" =
               BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")

      retained = Repo.reload!(overload)
      assert retained.reason_code == "provider_overloaded"
      assert retained.updated_at == peer_event
      assert retained.demoted_until == overload.demoted_until
      assert :ok = BridgeRing.record_success(plan, assignment, identity)
      assert Repo.reload!(overload).status == "active"
    end

    test "an expired overload does not make the next ordinary failure sticky" do
      setup = routing_setup(2)
      {assignment, identity} = hd(setup.candidates)
      captured = DateTime.utc_now()

      insert_demotion!(setup, assignment, identity, "provider_overloaded",
        now: DateTime.add(captured, -60, :second),
        demoted_until: DateTime.add(captured, -40, :second)
      )

      plan = plan_for(setup, "bridge_ring", "expired-overload-health")

      assert "upstream_5xx" =
               BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")

      assert [health] = active_demotions(setup, assignment)
      assert health.reason_code == "upstream_5xx"
      later_plan = plan_for(setup, "bridge_ring", "expired-overload-health")
      assert :ok = BridgeRing.record_success(later_plan, assignment, identity)
      assert [] == active_demotions(setup, assignment)
    end

    test "an ordinary failure cannot make a live overload window resolvable by success" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "overload-mixed-failure")
      {assignment, identity} = hd(plan.candidates)

      assert "provider_overloaded" = BridgeRing.record_overload(plan, assignment, identity)
      assert "provider_overloaded" = BridgeRing.record_overload(plan, assignment, identity)
      assert [overload] = active_demotions(setup, assignment)

      assert "upstream_5xx" =
               BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")

      later_plan = plan_for(setup, "bridge_ring", "overload-mixed-failure")
      assert :ok = BridgeRing.record_success(later_plan, assignment, identity)

      assert DateTime.compare(overload.demoted_until, DateTime.utc_now()) == :gt
      assert [retained] = active_demotions(setup, assignment)
      assert retained.demoted_until == overload.demoted_until
    end

    test "a success clears an overload row whose window already lapsed" do
      setup = routing_setup(2)
      captured = DateTime.utc_now()
      {assignment, identity} = hd(setup.candidates)

      lapsed =
        insert_demotion!(setup, assignment, identity, "provider_overloaded",
          now: DateTime.add(captured, -60, :second),
          demoted_until: DateTime.add(captured, -40, :second)
        )

      # The window lapsed before the captured clock, and the turn below plans
      # after it, so the window is already over when the success lands.
      assert DateTime.compare(lapsed.demoted_until, captured) == :lt

      plan = plan_for(setup, "bridge_ring", "overload-lapsed-window-key")

      assert :ok = BridgeRing.record_success(plan, assignment, identity)

      assert [] == active_demotions(setup, assignment)
      assert [%BridgeDemotion{status: "resolved"}] = all_demotions(setup, assignment)
    end
  end

  describe "overload demotion ordering" do
    test "an overloaded candidate sinks to the back but stays in the ring" do
      setup = routing_setup(3)
      plan = plan_for(setup, "bridge_ring", "overload-order-key")
      {assignment, identity} = hd(plan.candidates)

      BridgeRing.record_overload(plan, assignment, identity)

      replanned = plan_for(setup, "bridge_ring", "overload-order-key")
      ring_ids = Enum.map(replanned.candidates, fn {candidate, _identity} -> candidate.id end)

      assert length(ring_ids) == 3
      assert assignment.id in ring_ids
      assert List.last(ring_ids) == assignment.id
    end

    test "truncation drops an overloaded candidate only when the ring is already full of others" do
      setup = routing_setup(4)
      plan = plan_for(setup, "bridge_ring", "overload-truncation-key", ring_size: 3)
      {assignment, identity} = hd(plan.candidates)

      BridgeRing.record_overload(plan, assignment, identity)

      replanned = plan_for(setup, "bridge_ring", "overload-truncation-key", ring_size: 3)
      ring_ids = Enum.map(replanned.candidates, fn {candidate, _identity} -> candidate.id end)

      # The penalty is ordering, never exclusion of something needed: a demoted
      # candidate leaves the window only when three others already precede it,
      # which is exactly when it is not wanted as a fallback.
      assert length(ring_ids) == 3
      refute assignment.id in ring_ids
    end

    test "when every candidate is overloaded the ring is unchanged" do
      setup = routing_setup(3)
      plan = plan_for(setup, "bridge_ring", "overload-all-key")
      before_ids = Enum.map(plan.candidates, fn {candidate, _identity} -> candidate.id end)

      Enum.each(plan.candidates, fn {assignment, identity} ->
        BridgeRing.record_overload(plan, assignment, identity)
      end)

      replanned = plan_for(setup, "bridge_ring", "overload-all-key")
      after_ids = Enum.map(replanned.candidates, fn {candidate, _identity} -> candidate.id end)

      assert after_ids == before_ids
    end
  end

  describe "session preference metadata" do
    test "a pinned session records the preference it asked for" do
      setup = routing_setup(3)
      preferred = Enum.at(setup.assignments, 2)

      plan =
        plan_for(setup, "bridge_ring", "preference-pinned-key", session_assignment_id: preferred.id)

      assert plan.request_metadata["session_preference_kind"] == "pinned"
      assert plan.request_metadata["session_preference_status"] == "applied"
      assert plan.selected_assignment_id == preferred.id
    end

    test "a recreated session records the closed session's account" do
      setup = routing_setup(3)
      preferred = Enum.at(setup.assignments, 1)

      plan =
        plan_for(setup, "bridge_ring", "preference-recreated-key", recreated_from_assignment_id: preferred.id)

      # This is the shape that shipped as a no-op once and stayed invisible:
      # a replacement session carries its predecessor's account in memory only,
      # with no durable pin to read back.
      assert plan.request_metadata["session_preference_kind"] == "recreated"
      assert plan.request_metadata["session_preference_status"] == "applied"
      assert plan.selected_assignment_id == preferred.id
    end

    test "a preference for an ineligible account is recorded as unavailable, not as applied" do
      setup = routing_setup(3)
      absent_assignment_id = Ecto.UUID.generate()

      plan =
        plan_for(setup, "bridge_ring", "preference-absent-key", session_assignment_id: absent_assignment_id)

      # The distinction the whole key exists for: hoisting nothing must not read
      # the same as being honoured.
      assert plan.request_metadata["session_preference_kind"] == "pinned"
      assert plan.request_metadata["session_preference_status"] == "candidate_unavailable"
      refute plan.selected_assignment_id == absent_assignment_id
    end

    test "a turn with no session records no preference at all" do
      setup = routing_setup(2)
      plan = plan_for(setup, "bridge_ring", "preference-absent-session-key")

      refute Map.has_key?(plan.request_metadata, "session_preference_kind")
      refute Map.has_key?(plan.request_metadata, "session_preference_status")
    end
  end

  describe "record_failure/5 concurrency" do
    test "concurrent first failures for the same assignment leave one active demotion" do
      setup = routing_setup(2)
      seed = "concurrent-demotion-key"
      plan = plan_for(setup, "bridge_ring", seed)
      {assignment, identity} = hd(plan.candidates)
      concurrency = 8

      assert List.duplicate("upstream_5xx", concurrency) ==
               run_concurrently(concurrency, fn ->
                 BridgeRing.record_failure(plan, assignment, identity, "upstream_5xx")
               end)

      active_demotions = active_demotions(setup, assignment)
      assert [%BridgeDemotion{} = demotion] = active_demotions
      assert demotion.pool_upstream_assignment_id == assignment.id
      assert demotion.upstream_identity_id == identity.id
      assert demotion.reason_code == "upstream_5xx"
      assert demotion.metadata == %{"source" => "gateway_failure"}
      assert demotion.attempt_count == concurrency
      assert DateTime.compare(demotion.created_at, demotion.updated_at) in [:lt, :eq]
      assert DateTime.compare(demotion.updated_at, demotion.demoted_until) == :lt
    end
  end

  defp assert_prompt_cache_locality_applied!(plan, raw_prompt_cache_key, assignment_id, count) do
    assert plan.request_metadata["routing_locality_strategy"] == "prompt_cache_routing_locality"
    assert plan.request_metadata["routing_locality_status"] == "applied"
    assert plan.request_metadata["routing_locality_applied"] == true
    assert plan.request_metadata["routing_locality_eligible_candidate_count"] == count

    assert plan.request_metadata["routing_locality_seed_basis_class"] ==
             "pool_api_key_model_prompt_cache"

    assert plan.request_metadata["routing_locality_seed_fingerprint"] =~ ~r/\A[0-9a-f]{16}\z/

    assert plan.request_metadata["routing_locality_assignment_fingerprint"] =~
             ~r/\A[0-9a-f]{16}\z/

    refute plan.request_metadata["routing_locality_seed_fingerprint"] == raw_prompt_cache_key
    refute plan.request_metadata["routing_locality_assignment_fingerprint"] == assignment_id
    refute inspect(plan.request_metadata) =~ raw_prompt_cache_key
    refute inspect(plan.request_metadata) =~ "cache_hit"
    refute inspect(plan.request_metadata) =~ "provider_cache"
  end

  defp routing_setup(candidate_count) do
    pool =
      pool_fixture(%{
        slug: "bridge-pool-#{System.unique_integer([:positive, :monotonic])}-#{System.os_time(:nanosecond)}"
      })

    auth = active_api_key_fixture(pool)

    assignments_with_identities =
      Enum.map(1..candidate_count, fn index ->
        unique =
          "#{System.os_time(:nanosecond)}-#{System.unique_integer([:positive, :monotonic])}"

        active_upstream_assignment_fixture(pool, %{
          chatgpt_account_id: "acct_bridge_#{index}_#{unique}",
          assignment_label: "Bridge assignment #{index}",
          account_label: "Bridge identity #{index}",
          metadata: %{
            "quota_remaining_pct" => Integer.to_string(100 - index * 10),
            "quota_bucket" => "bucket-#{index}"
          }
        })
      end)

    assignment_ids = Enum.map(assignments_with_identities, & &1.assignment.id)

    model =
      model_fixture(pool, %{
        metadata: %{"source_assignment_ids" => assignment_ids},
        source_assignment_count: candidate_count
      })

    %{
      pool: pool,
      auth: %{pool: pool, api_key: auth.api_key},
      model: model,
      assignments: Enum.map(assignments_with_identities, & &1.assignment),
      identities: Enum.map(assignments_with_identities, & &1.identity),
      candidates: Enum.map(assignments_with_identities, &{&1.assignment, &1.identity})
    }
  end

  defp plan_for(setup, strategy, seed, opts \\ []) do
    candidates = Keyword.get(opts, :candidates, setup.candidates)
    ring_size = Keyword.get(opts, :ring_size, length(candidates))
    update_routing_settings!(setup.pool, strategy, ring_size)

    request =
      request_fixture(setup.auth, %{
        model_id: setup.model.id,
        requested_model: setup.model.exposed_model_id,
        correlation_id: "#{seed}-#{System.unique_integer([:positive])}"
      })

    request_options =
      RequestOptions.build(
        %{
          request_id: seed,
          idempotency_key: Keyword.get(opts, :idempotency_key)
        },
        "/backend-api/codex/responses",
        %{}
      )

    request_options =
      case Keyword.fetch(opts, :session_assignment_id) do
        {:ok, assignment_id} ->
          RequestOptions.put_continuity(request_options,
            codex_session: %CodexSession{pool_upstream_assignment_id: assignment_id}
          )

        :error ->
          request_options
      end

    request_options =
      case Keyword.fetch(opts, :recreated_from_assignment_id) do
        {:ok, assignment_id} ->
          RequestOptions.put_continuity(request_options,
            codex_session: %CodexSession{
              pool_upstream_assignment_id: nil,
              recreated_from_assignment_id: assignment_id
            }
          )

        :error ->
          request_options
      end

    BridgeRing.plan_route(%{
      auth: setup.auth,
      model: setup.model,
      candidates: candidates,
      route_plan_input: RoutePlanInput.from_reserved(%{request: request}),
      request_options: request_options,
      route_state: Keyword.get(opts, :route_state)
    })
  end

  defp account_window_at(used_percent, observed_at) do
    %AccountQuotaWindow{
      quota_key: "account",
      window_kind: "primary",
      window_minutes: 300,
      used_percent: used_percent,
      reset_at: DateTime.add(observed_at, 300, :second),
      source: "codex_usage_api",
      source_precision: "observed",
      quota_scope: "account",
      quota_family: "account",
      freshness_state: "fresh",
      observed_at: observed_at
    }
  end

  defp continuity_persistence_state(auth) do
    %{
      sessions:
        Repo.all(
          from session in CodexSession,
            where: session.pool_id == ^auth.pool.id and session.api_key_id == ^auth.api_key.id,
            order_by: [asc: session.id],
            select: {session.id, session.status, session.owner_instance_id, session.owner_lease_expires_at, session.updated_at}
        ),
      aliases:
        Repo.all(
          from alias_record in BridgeSessionAlias,
            where:
              alias_record.pool_id == ^auth.pool.id and
                alias_record.api_key_id == ^auth.api_key.id,
            order_by: [asc: alias_record.id],
            select: {alias_record.id, alias_record.alias_kind, alias_record.status, alias_record.updated_at}
        ),
      owner_leases:
        Repo.all(
          from lease in BridgeOwnerLease,
            where: lease.pool_id == ^auth.pool.id and lease.api_key_id == ^auth.api_key.id,
            order_by: [asc: lease.id],
            select: {lease.id, lease.owner_instance_id, lease.status, lease.renewed_at, lease.expires_at, lease.updated_at}
        )
    }
  end

  defp sha256_fingerprint(value) when is_binary(value) do
    value
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp capture_repo_queries(fun) when is_function(fun, 0) do
    parent = self()
    handler_id = {__MODULE__, System.unique_integer([:positive, :monotonic])}

    # Also on_exit: a linked crash or the ExUnit timeout kills the test before `after` runs.
    on_exit(fn -> :telemetry.detach(handler_id) end)

    :ok =
      :telemetry.attach(
        handler_id,
        [:codex_pooler, :repo, :query],
        fn _event, _measurements, metadata, _config ->
          if metadata[:repo] == Repo do
            send(parent, {handler_id, Map.get(metadata, :query, "")})
          end
        end,
        nil
      )

    try do
      {fun.(), drain_repo_queries(handler_id, [])}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_repo_queries(handler_id, queries) do
    receive do
      {^handler_id, query} -> drain_repo_queries(handler_id, [query | queries])
    after
      0 -> Enum.reverse(queries)
    end
  end

  # The state a redeemed saved reset leaves on its identity once a usage poll
  # after the consume confirmed it.
  defp confirm_saved_reset!(identity, consumed_at, polled_at) do
    facts = %CapacityFacts{observed_at: polled_at, credential_epoch: 1, included_permission: :available, credit_permission: :unavailable, denial_category: :none, source_kind: :wham_usage}

    redemption = %{
      "version" => 1,
      "phase" => "confirmed_by_quota",
      "status" => "succeeded",
      "generation" => 1,
      "attempt_id" => Ecto.UUID.generate(),
      "credential_epoch" => 1,
      "consumed_at" => DateTime.to_iso8601(consumed_at),
      "finished_at" => consumed_at |> DateTime.add(3) |> DateTime.to_iso8601(),
      "result" => %{"applied" => true, "code" => "reset"},
      "provider_replay" => %{"version" => 1, "provider_dispatches" => 1},
      "included_window_descriptors" => [%{"window_kind" => "secondary", "window_minutes" => 10_080}]
    }

    metadata = identity.metadata |> Map.put("credential_epoch", 1) |> CapacityFactsStore.transition(facts, 1) |> Map.put("saved_reset_redemption", redemption)
    identity |> Ecto.Changeset.change(metadata: metadata) |> Repo.update!()
  end

  defp weekly_window_at(observed_at, attrs) do
    quota_window_at(
      observed_at,
      Map.merge(
        %{
          quota_key: "account",
          window_kind: "secondary",
          window_minutes: 10_080,
          used_percent: Decimal.new("100"),
          credits: 3,
          reset_at: DateTime.add(observed_at, 604_800, :second)
        },
        attrs
      )
    )
  end

  defp quota_window_at(observed_at, attrs) do
    struct(
      AccountQuotaWindow,
      %{
        quota_key: "account",
        window_kind: "primary",
        window_minutes: 300,
        reset_at: DateTime.add(observed_at, 300, :second),
        source: "codex_usage_api",
        source_precision: "observed",
        quota_scope: "account",
        quota_family: "account",
        freshness_state: "fresh",
        observed_at: observed_at
      }
      |> Map.merge(attrs)
    )
  end

  defp quota_first_plan(setup, candidates, route_plan_input, seed, opts) do
    request_options =
      RequestOptions.build(%{request_id: seed}, "/backend-api/codex/responses", %{})

    BridgeRing.plan_route(%{
      auth: setup.auth,
      model: setup.model,
      candidates: candidates,
      route_plan_input: route_plan_input,
      request_options: request_options,
      route_state: Keyword.get(opts, :route_state)
    })
  end

  defp seed_avoiding_assignment(candidates, assignment_id) do
    Enum.find_value(1..100, fn index ->
      seed = "session-preference-seed-#{index}"

      if hd(rendezvous_order_ids(candidates, seed)) != assignment_id, do: seed
    end) || raise "could not find a seed avoiding assignment #{assignment_id}"
  end

  defp plan_for_prompt_cache(setup, strategy, seed, prompt_cache_key, opts \\ []) do
    candidates = Keyword.get(opts, :candidates, setup.candidates)
    ring_size = Keyword.get(opts, :ring_size, max(length(candidates), 1))
    update_routing_settings!(setup.pool, strategy, ring_size)

    payload =
      %{"prompt_cache_key" => prompt_cache_key}
      |> Map.merge(Keyword.get(opts, :payload, %{}))

    request_options =
      %{
        request_method: Keyword.get(opts, :request_method, "POST"),
        request_id: Keyword.get(opts, :request_id),
        idempotency_key: Keyword.get(opts, :idempotency_key)
      }
      |> RequestOptions.build(
        Keyword.get(opts, :endpoint, "/backend-api/codex/responses"),
        payload
      )

    request_options =
      case Keyword.fetch(opts, :retarget) do
        {:ok, endpoint} -> RequestOptions.retarget(request_options, endpoint, payload)
        :error -> request_options
      end

    request_options =
      if Keyword.get(opts, :websocket, false), do: RequestOptions.for_websocket(request_options), else: request_options

    request_options = RequestOptions.put_continuity(request_options, codex_session: Keyword.get(opts, :codex_session))

    BridgeRing.plan_route(%{
      auth: setup.auth,
      model: setup.model,
      candidates: candidates,
      route_plan_input: %RoutePlanInput{correlation_id: seed},
      request_options: request_options
    })
  end

  defp update_routing_settings!(pool, strategy, ring_size) do
    attrs = %{
      routing_strategy: strategy,
      bridge_ring_size: ring_size,
      updated_at: DateTime.utc_now() |> DateTime.truncate(:microsecond)
    }

    pool
    |> Pools.ensure_routing_settings()
    |> Ecto.Changeset.change(attrs)
    |> Repo.update!()
  end

  defp put_legacy_affinity_settings!(pool, websocket, http, cache) do
    Pools.ensure_routing_settings(pool)
    assert %{num_rows: 1} = Repo.query!("UPDATE pool_routing_settings SET sticky_websocket_sessions = $1, sticky_http_sessions = $2, prompt_cache_affinity_enabled = $3 WHERE pool_id = $4", [websocket, http, cache, Ecto.UUID.dump!(pool.id)])
  end

  defp candidate_ids(candidates),
    do: Enum.map(candidates, fn {assignment, _identity} -> assignment.id end)

  defp candidate_by_id!(candidates, assignment_id) do
    Enum.find(candidates, fn {assignment, _identity} -> assignment.id == assignment_id end) ||
      raise "missing candidate #{assignment_id}"
  end

  defp insert_affinity!(setup, assignment, identity, request_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:microsecond)

    %BridgeAffinity{
      pool_id: setup.pool.id,
      api_key_id: setup.auth.api_key.id,
      model_identifier: setup.model.exposed_model_id,
      affinity_kind: "request_correlation",
      affinity_key_hash: affinity_hash(setup, "request_correlation", request_id),
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      status: "active",
      last_hit_at: now,
      metadata: %{"source" => "test_affinity"},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp insert_demotion!(setup, assignment, identity, reason_code, opts \\ []) do
    now =
      opts
      |> Keyword.get_lazy(:now, fn -> DateTime.utc_now() end)
      |> DateTime.truncate(:microsecond)

    demoted_until =
      case Keyword.get_lazy(opts, :demoted_until, fn -> DateTime.add(now, 60, :second) end) do
        nil -> nil
        value -> DateTime.truncate(value, :microsecond)
      end

    %BridgeDemotion{
      pool_id: setup.pool.id,
      api_key_id: setup.auth.api_key.id,
      model_identifier: setup.model.exposed_model_id,
      pool_upstream_assignment_id: assignment.id,
      upstream_identity_id: identity.id,
      reason_code: reason_code,
      status: "active",
      demoted_until: demoted_until,
      attempt_count: 1,
      metadata: %{"source" => "test_demotion"},
      created_at: now,
      updated_at: now
    }
    |> Repo.insert!()
  end

  defp prime_account_quota!(setup, assignment, used_percent, attrs \\ []) do
    setup
    |> prime_quota_window!(
      assignment,
      Map.merge(
        %{
          quota_key: "account",
          window_kind: "primary",
          window_minutes: 300,
          quota_scope: "account",
          quota_family: "account",
          used_percent: used_percent
        },
        Map.new(attrs)
      )
    )
  end

  defp prime_model_quota!(setup, assignment, used_percent, opts \\ []) do
    model = Keyword.get(opts, :model, setup.model.exposed_model_id)
    upstream_model = Keyword.get(opts, :upstream_model, setup.model.upstream_model_id)

    prime_quota_window!(setup, assignment, %{
      quota_key: "codex_model",
      window_kind: "primary",
      window_minutes: 300,
      quota_scope: "model",
      quota_family: "codex_model",
      model: model,
      upstream_model: upstream_model,
      used_percent: used_percent
    })
  end

  defp prime_quota_window!(setup, assignment, attrs) do
    {_assignment, identity} = candidate_by_id!(setup.candidates, assignment.id)

    reset_at =
      DateTime.utc_now()
      |> DateTime.add(900, :second)
      |> DateTime.truncate(:second)

    attrs =
      Map.merge(
        %{
          reset_at: reset_at,
          source: "codex_response_headers",
          source_precision: "observed",
          freshness_state: "fresh"
        },
        attrs
      )

    assert {:ok, [_window]} = QuotaWindows.upsert_quota_windows(identity, [attrs])
  end

  defp affinity_hash(setup, kind, key_value) do
    [setup.pool.id, setup.auth.api_key.id, setup.model.exposed_model_id, kind, key_value]
    |> Enum.join(":")
    |> then(&:crypto.hash(:sha256, &1))
  end

  defp active_affinities(setup, seed) do
    Repo.all(
      from affinity in BridgeAffinity,
        where:
          affinity.pool_id == ^setup.pool.id and affinity.api_key_id == ^setup.auth.api_key.id and
            affinity.model_identifier == ^setup.model.exposed_model_id and
            affinity.affinity_kind == "request_correlation" and
            affinity.affinity_key_hash == ^affinity_hash(setup, "request_correlation", seed) and
            affinity.status == "active"
    )
  end

  defp all_affinities(setup) do
    Repo.all(
      from affinity in BridgeAffinity,
        where:
          affinity.pool_id == ^setup.pool.id and affinity.api_key_id == ^setup.auth.api_key.id and
            affinity.model_identifier == ^setup.model.exposed_model_id
    )
  end

  defp active_demotions(setup, assignment) do
    Repo.all(
      from demotion in BridgeDemotion,
        where:
          demotion.pool_id == ^setup.pool.id and demotion.api_key_id == ^setup.auth.api_key.id and
            demotion.model_identifier == ^setup.model.exposed_model_id and
            demotion.pool_upstream_assignment_id == ^assignment.id and
            demotion.status == "active"
    )
  end

  defp all_demotions(setup, assignment) do
    Repo.all(
      from demotion in BridgeDemotion,
        where:
          demotion.pool_id == ^setup.pool.id and demotion.api_key_id == ^setup.auth.api_key.id and
            demotion.model_identifier == ^setup.model.exposed_model_id and
            demotion.pool_upstream_assignment_id == ^assignment.id,
        order_by: [asc: demotion.created_at]
    )
  end

  defp capture_stale_writes do
    parent = self()
    handler_id = "affinity-stale-write-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        AffinityTelemetry.event(),
        fn event, measurements, metadata, _config ->
          send(parent, {:affinity_stale_write, event, measurements, metadata})
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
    :ok
  end

  defp refute_stale_write do
    refute_receive {:affinity_stale_write, _event, _measurements, _metadata}, 50
  end

  # Poses the stored row as the work of a peer whose clock runs ahead of this
  # writer's. Only the stored row is posed; what the tests assert is what the
  # real success and failure paths do to it afterwards.
  defp pose_event_clock_ahead(%BridgeAffinity{} = affinity, [{column, seconds}]) do
    skewed = DateTime.add(affinity.updated_at, seconds, :second)

    {1, nil} =
      BridgeAffinity
      |> where([row], row.id == ^affinity.id)
      |> Repo.update_all(set: [{column, skewed}, {:updated_at, skewed}])

    skewed
  end

  defp run_concurrently(count, callback) do
    parent = self()
    barrier = make_ref()

    tasks =
      Enum.map(1..count, fn _index ->
        Task.async(fn ->
          send(parent, {:bridge_ring_concurrency_ready, barrier, self()})

          receive do
            {:bridge_ring_concurrency_go, ^barrier} -> callback.()
          after
            5_000 -> raise "timed out waiting for concurrency release"
          end
        end)
      end)

    ready_pids =
      Enum.map(tasks, fn _task ->
        assert_receive {:bridge_ring_concurrency_ready, ^barrier, task_pid}
        task_pid
      end)

    assert Enum.sort(ready_pids) == Enum.sort(Enum.map(tasks, & &1.pid))

    Enum.each(tasks, fn task ->
      send(task.pid, {:bridge_ring_concurrency_go, barrier})
    end)

    Enum.map(tasks, &Task.await(&1, 10_000))
  end

  defp in_db_observer(callback) do
    task = Task.async(fn -> Sandbox.unboxed_run(Repo, callback) end)

    Task.await(task, 5_000)
  end

  defp cleanup_unboxed_fixture(pool_id, upstream_identity_ids) do
    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn -> cleanup_fixture(pool_id, upstream_identity_ids) end)
    end)
  end

  defp cleanup_fixture(pool_id, upstream_identity_ids) do
    CodexPooler.PoolerFixtures.delete_committed_pools!([pool_id])

    Repo.delete_all(
      from identity in UpstreamIdentity,
        where: identity.id in ^upstream_identity_ids
    )
  end

  defp rotated_ids(candidate_ids, _seed) when length(candidate_ids) <= 1, do: candidate_ids

  defp rotated_ids(candidate_ids, seed) do
    {head, tail} = Enum.split(candidate_ids, :erlang.phash2(seed, length(candidate_ids)))
    tail ++ head
  end

  defp rendezvous_order_ids(candidates, seed) do
    candidates
    |> Enum.sort_by(fn {assignment, _identity} -> -rendezvous_score(seed, assignment.id) end)
    |> candidate_ids()
  end

  defp prompt_cache_order_ids(setup, candidates, prompt_cache_key) do
    seed = prompt_cache_seed(setup, prompt_cache_key)

    candidates
    |> Enum.sort_by(fn {assignment, _identity} ->
      {-rendezvous_score(seed, assignment.id), assignment.id}
    end)
    |> candidate_ids()
  end

  defp seed_rotating_to_index(rotation_index, candidate_count) do
    Enum.find(1..500, fn index ->
      :erlang.phash2("rotation-distribution-#{index}", candidate_count) == rotation_index
    end)
    |> then(&"rotation-distribution-#{&1}")
  end

  defp seeds_preferring_assignment(assignment_ids, desired_assignment_id, count) do
    1..2_000
    |> Enum.reduce_while([], fn index, seeds ->
      seed = "bridge-ring-distribution-seed-#{index}"

      selected_assignment_id = Enum.max_by(assignment_ids, &rendezvous_score(seed, &1))

      seeds = if selected_assignment_id == desired_assignment_id, do: [seed | seeds], else: seeds

      if length(seeds) == count, do: {:halt, Enum.reverse(seeds)}, else: {:cont, seeds}
    end)
  end

  defp seed_preferring_assignment(assignment_ids, desired_assignment_id) do
    Enum.find(1..500, fn index ->
      seed = "bridge-ring-seed-#{index}"

      assignment_ids
      |> Enum.max_by(&rendezvous_score(seed, &1))
      |> Kernel.==(desired_assignment_id)
    end)
    |> then(&"bridge-ring-seed-#{&1}")
  end

  defp prompt_cache_key_preferring_assignment(setup, assignment_ids, desired_assignment_id) do
    Enum.find(1..1_000, fn index ->
      prompt_cache_key = "synthetic-cache-key-#{index}"
      seed = prompt_cache_seed(setup, prompt_cache_key)

      assignment_ids
      |> Enum.max_by(&rendezvous_score(seed, &1))
      |> Kernel.==(desired_assignment_id)
    end)
    |> then(&"synthetic-cache-key-#{&1}")
  end

  defp prompt_cache_seed(setup, prompt_cache_key) do
    [
      setup.pool.id,
      setup.auth.api_key.id,
      setup.model.exposed_model_id,
      "prompt_cache",
      normalized_prompt_cache_routing_key(prompt_cache_key)
    ]
    |> Enum.join(":")
  end

  defp normalized_prompt_cache_routing_key(value) do
    value
    |> String.trim()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  defp rendezvous_score(seed, assignment_id) do
    :crypto.hash(:sha256, [to_string(seed), ?:, assignment_id])
    |> :binary.decode_unsigned()
  end

  # Builds candidates in the given tier order: `:windowless` identities carry a
  # fresh provider-attested availability observation and no account windows,
  # `:ordinary` identities carry a fresh reset-bearing account window.
  defp tiered_setup(tiers) do
    setup = routing_setup(length(tiers))
    snapshot_at = DateTime.utc_now() |> DateTime.truncate(:second)

    candidates =
      setup.candidates
      |> Enum.zip(tiers)
      |> Enum.map(fn
        {{assignment, identity}, tier} when tier in [:windowless, :legacy_windowless, :credits] ->
          availability = AccountAvailabilityStore.encode!(:available, snapshot_at, 1)

          metadata =
            Map.put(identity.metadata, AccountAvailabilityStore.metadata_key(), availability)

          metadata =
            if tier == :legacy_windowless do
              metadata
            else
              facts = %CapacityFacts{observed_at: snapshot_at, included_permission: if(tier == :credits, do: :exhausted, else: :available), credit_permission: if(tier == :credits, do: :available, else: :unknown), denial_category: if(tier == :credits, do: :included_limit, else: :none), balance: if(tier == :credits, do: "1"), has_credits: tier == :credits, account_windows: [], source_kind: :wham_usage}
              CapacityFactsStore.transition(metadata, facts, 1)
            end

          identity = identity |> Ecto.Changeset.change(metadata: metadata, allow_provider_credits: true) |> Repo.update!()
          {assignment, identity}

        {candidate, tier} when tier in [:ordinary, :weekly] ->
          candidate
      end)

    windows_by_identity_id =
      candidates
      |> Enum.zip(tiers)
      |> Map.new(fn
        {{_assignment, identity}, tier} when tier in [:windowless, :legacy_windowless, :credits] ->
          {identity.id, []}

        {{_assignment, identity}, :ordinary} ->
          {identity.id, [account_window_at(Decimal.new("20"), snapshot_at)]}

        {{_assignment, identity}, :weekly} ->
          window = %{account_window_at(Decimal.new("20"), snapshot_at) | window_kind: "secondary", window_minutes: 10_080}
          {identity.id, [window]}
      end)

    route_state =
      RouteState.new(%{visible_model: setup.model, candidates: candidates})
      |> put_test_quota_snapshots(windows_by_identity_id, snapshot_at)

    expected_bases = %{ordinary: :included_window, weekly: :included_window, windowless: :windowless_provider_permission, legacy_windowless: :unknown_legacy, credits: :provider_credits}

    Enum.each(Enum.zip(candidates, tiers), fn {{_assignment, identity}, tier} ->
      snapshot = RouteState.quota_snapshot_for_identity(route_state, identity)
      context = Map.merge(ProviderCredits.request_context(setup.model), %{serving_mode: :full, transport: :http_sse})
      eligibility = ProviderCredits.eligibility(snapshot, context)
      assert eligibility.eligible?
      assert eligibility.capacity_basis == Map.fetch!(expected_bases, tier)
      if tier == :weekly, do: assert(eligibility.routing_state == :weekly_only_probe)
    end)

    %{setup: setup, candidates: candidates, route_state: route_state}
  end

  # deterministic_rotation at rotation index 0 keeps the input order, so the
  # expected order is readable from the candidate list itself.
  defp tiered_plan(setup, candidates, route_state, opts \\ []) do
    plan_for(setup, "deterministic_rotation", seed_rotating_to_index(0, length(candidates)),
      candidates: candidates,
      ring_size: Keyword.get(opts, :ring_size, length(candidates)),
      route_state: route_state
    )
  end

  defp demote!(setup, {assignment, identity}),
    do: insert_demotion!(setup, assignment, identity, "upstream_5xx")

  defp candidate_id({assignment, _identity}), do: assignment.id

  defp put_test_quota_snapshots(route_state, windows_by_identity_id, as_of) do
    identities =
      Map.new(route_state.candidates, fn {_assignment, identity} -> {identity.id, identity} end)

    snapshots =
      Map.new(windows_by_identity_id, fn {identity_id, windows} ->
        {identity_id, RoutingQuotaSnapshot.from_identity(Map.fetch!(identities, identity_id), windows, as_of)}
      end)

    RouteState.put_quota_snapshots(route_state, snapshots)
  end
end
