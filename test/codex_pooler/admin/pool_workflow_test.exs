defmodule CodexPooler.Admin.PoolWorkflowTest do
  use CodexPooler.DataCase, async: false

  alias CodexPooler.Accounts.Scope
  alias CodexPooler.Admin.PoolWorkflow
  alias CodexPooler.Audit.AuditEvent
  alias CodexPooler.Catalog
  alias CodexPooler.Events
  alias CodexPooler.FakeUpstream
  alias CodexPooler.Jobs.CatalogSyncWorker
  alias CodexPooler.Pools
  alias CodexPooler.Pools.Pool
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams
  alias CodexPooler.Upstreams.Schemas.PoolUpstreamAssignment
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  alias CodexPoolerWeb.Admin.PoolForm

  import CodexPooler.AccountsFixtures
  import CodexPooler.PoolerFixtures

  setup do
    Repo.delete_all(Oban.Job)
    :ok
  end

  describe "whole-editor save against the editor's routing snapshot" do
    test "writes only the routing controls that differ from the snapshot" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
      scope = Scope.for_user(owner, ["instance_owner"])
      assert {:ok, pool} = PoolWorkflow.create_pool_with_related_settings(scope, %{"name" => "Snapshot Save", "routing_strategy" => "bridge_ring"})
      base = PoolForm.edit_base(PoolForm.edit_form(pool))
      assert base["allow_image_generation"] and base["allow_audio_transcription"]

      assert {:ok, _settings} = Pools.update_routing_settings(scope, pool, %{"allow_image_generation" => false, "bridge_ring_size" => 5})
      posted = base |> Map.new(fn {field, value} -> {field, to_string(value)} end) |> Map.merge(%{"name" => "Snapshot Saved", "status" => "active", "allow_audio_transcription" => "false"})

      assert {:ok, saved} = PoolWorkflow.update_pool_with_related_settings(scope, pool.id, posted, edit_base: base)
      assert saved.name == "Snapshot Saved"
      settings = Pools.get_routing_settings(pool.id)
      refute settings.allow_image_generation
      refute settings.allow_audio_transcription
      assert settings.bridge_ring_size == 5

      # Control: without a snapshot every posted routing control is written, as a caller that owns the whole state expects.
      assert {:ok, _saved} = PoolWorkflow.update_pool_with_related_settings(scope, pool.id, Map.put(posted, "allow_audio_transcription", "true"))
      settings = Pools.get_routing_settings(pool.id)
      assert settings.allow_image_generation
      assert settings.bridge_ring_size == base["bridge_ring_size"]
    end
  end

  describe "whole-editor save of an unedited name" do
    for status <- ["active", "disabled"] do
      test "keeps a rename made since the snapshot when the Pool is saved as #{status}" do
        %{user: owner} = bootstrap_owner_fixture(%{"email" => unique_user_email()})
        scope = Scope.for_user(owner, ["instance_owner"])
        assert {:ok, pool} = PoolWorkflow.create_pool_with_related_settings(scope, %{"name" => "Old Name"})
        base = PoolForm.edit_base(PoolForm.edit_form(pool))
        assert {:ok, _pool} = Pools.update_pool(scope, pool, %{name: "New Name"})
        posted = Map.merge(base, %{"name" => " Old Name ", "status" => unquote(status)})

        assert {:ok, saved} = PoolWorkflow.update_pool_with_related_settings(scope, pool.id, posted, edit_base: base)
        assert %Pool{name: "New Name", status: unquote(status)} = saved
        assert Pools.get_pool(pool.id).name == "New Name"

        assert {:error, %{message: "name can't be blank"}} = PoolWorkflow.update_pool_with_related_settings(scope, pool.id, Map.put(posted, "name", " "), edit_base: base)
      end
    end
  end

  describe "pool workflow broadcasts" do
    test "broadcasts one pool event after coordinated creation commits" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      assert :ok = Events.subscribe_all_pools()

      assert {:ok, pool} =
               publish_from_task(fn ->
                 PoolWorkflow.create_pool_with_related_settings(scope, %{
                   "name" => "Workflow Commit",
                   "routing_strategy" => "bridge_ring"
                 })
               end)

      assert Pools.get_pool(pool.id)
      assert_receive {Events, event}
      assert event.pool_id == pool.id
      assert event.reason == "pool_created"
      assert event.payload["status"] == "active"
      refute_receive {Events, _event}
    end

    test "does not broadcast when a later coordinated creation step rolls back" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      missing_api_key_id = Ecto.UUID.generate()
      assert :ok = Events.subscribe_all_pools()

      assert {:error, %{message: "selected API keys are not available"}} =
               publish_from_task(fn ->
                 PoolWorkflow.create_pool_with_related_settings(scope, %{
                   "name" => "Workflow Rollback",
                   "api_key_ids" => [missing_api_key_id],
                   "routing_strategy" => "bridge_ring"
                 })
               end)

      refute Repo.get_by(Pool, slug: "workflow-rollback")
      refute_receive {Events, _event}
    end

    test "update accepts upstream identity ids for target-pool sync and preserves detached identities" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      source_pool = pool_fixture(%{slug: "workflow-source", name: "Workflow Source"})
      target_pool = pool_fixture(%{slug: "workflow-target", name: "Workflow Target"})
      assert :ok = Events.subscribe_all_pools()

      %{identity: moved_identity, assignment: source_assignment} =
        upstream_assignment_fixture(source_pool, %{chatgpt_account_id: "acct_workflow_move"})

      %{identity: detached_identity, assignment: target_assignment} =
        upstream_assignment_fixture(target_pool, %{chatgpt_account_id: "acct_workflow_detach"})

      assert {:ok, updated_pool} =
               publish_from_task(fn ->
                 PoolWorkflow.update_pool_with_related_settings(scope, target_pool, %{
                   "name" => "Workflow Target Updated",
                   "status" => "active",
                   "routing_strategy" => "bridge_ring",
                   "upstream_identity_ids" => [moved_identity.id],
                   "api_key_ids" => []
                 })
               end)

      assert updated_pool.id == target_pool.id
      assert updated_pool.name == "Workflow Target Updated"

      target_assignments =
        target_pool
        |> Upstreams.list_pool_assignments()
        |> Map.new(&{&1.upstream_identity_id, &1.status})

      assert target_assignments == %{
               detached_identity.id => "deleted",
               moved_identity.id => "active"
             }

      assert Repo.get!(PoolUpstreamAssignment, source_assignment.id).status == "active"
      assert Repo.get!(PoolUpstreamAssignment, target_assignment.id).status == "deleted"
      assert Repo.get!(UpstreamIdentity, detached_identity.id).status == "active"
      assert_receive {Events, event}
      assert event.pool_id == target_pool.id
      assert event.reason == "pool_updated"
      assert_receive {Events, job_event}
      assert job_event.pool_id == target_pool.id
      assert job_event.reason == "job_status_updated"
      assert job_event.payload["worker"] == "catalog_sync"
      assert job_event.payload["status"] == "scheduled"
      refute_receive {Events, _event}
    end
  end

  describe "pool assignment audit" do
    test "an edit audits each upstream account it assigns or unassigns, in the same transaction" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "assignment-audit-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "assignment-audit", name: "Assignment Audit"})

      %{identity: kept_identity} = upstream_assignment_fixture(pool, %{chatgpt_account_id: "acct_audit_kept"})
      %{identity: removed_identity, assignment: removed_assignment} = upstream_assignment_fixture(pool, %{chatgpt_account_id: "acct_audit_removed"})
      added_identity = active_upstream_identity_fixture(%{chatgpt_account_id: "acct_audit_added"})

      assert {:ok, _pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Assignment Audit",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [kept_identity.id, added_identity.id],
                 "api_key_ids" => []
               })

      assert Repo.get!(PoolUpstreamAssignment, removed_assignment.id).status == "deleted"

      assert [removed] = assignment_audit_events(pool, "pool.assignment_remove")
      assert removed.actor_user_id == owner.id
      assert removed.target_type == "upstream_identity"
      assert removed.target_id == removed_identity.id
      assert removed.details["pool_upstream_assignment_id"] == removed_assignment.id

      assert [added] = assignment_audit_events(pool, "pool.assignment_add")
      assert added.target_id == added_identity.id

      assert {:ok, _pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Assignment Audit",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [kept_identity.id, added_identity.id],
                 "api_key_ids" => []
               })

      assert length(assignment_audit_events(pool, "pool.assignment_add")) == 1
      assert length(assignment_audit_events(pool, "pool.assignment_remove")) == 1
    end

    test "a rolled back edit leaves no assignment audit event" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "assignment-audit-rollback@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "assignment-audit-rollback", name: "Assignment Audit Rollback"})
      %{assignment: assignment} = upstream_assignment_fixture(pool, %{chatgpt_account_id: "acct_audit_rollback"})

      assert {:error, _reason} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Assignment Audit Rollback",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [],
                 "api_key_ids" => [Ecto.UUID.generate()]
               })

      assert Repo.get!(PoolUpstreamAssignment, assignment.id).status != "deleted"
      assert assignment_audit_events(pool, "pool.assignment_remove") == []
    end
  end

  describe "pool assignment catalog sync enqueue" do
    test "creation with upstream identity selection enqueues an immediate catalog sync" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "catalog-create-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      identity = active_upstream_identity_fixture(%{chatgpt_account_id: "acct_catalog_create"})

      assert {:ok, pool} =
               PoolWorkflow.create_pool_with_related_settings(scope, %{
                 "name" => "Catalog Create Sync",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [identity.id],
                 "api_key_ids" => []
               })

      assert [job] = all_enqueued(worker: CatalogSyncWorker)
      assert job.args == %{"pool_id" => pool.id, "trigger_kind" => "manual"}
    end

    test "active assignment edit enqueues one immediate catalog sync" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "catalog-edit-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "catalog-edit-sync", name: "Catalog Edit Sync"})
      %{assignment: assignment} = upstream_assignment_fixture(pool)

      assert {:ok, updated_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Catalog Edit Sync Updated",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "upstream_assignment_ids" => [assignment.id],
                 "api_key_ids" => []
               })

      assert updated_pool.id == pool.id
      assert [job] = all_enqueued(worker: CatalogSyncWorker)
      assert job.args == %{"pool_id" => pool.id, "trigger_kind" => "manual"}
    end

    test "rolled back assignment edit enqueues no catalog sync" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "catalog-rollback-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      missing_api_key_id = Ecto.UUID.generate()
      identity = active_upstream_identity_fixture(%{chatgpt_account_id: "acct_catalog_rollback"})

      assert {:error, %{message: "selected API keys are not available"}} =
               PoolWorkflow.create_pool_with_related_settings(scope, %{
                 "name" => "Catalog Rollback Sync",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [identity.id],
                 "api_key_ids" => [missing_api_key_id]
               })

      refute Repo.get_by(Pool, slug: "catalog-rollback-sync")
      assert [] = all_enqueued(worker: CatalogSyncWorker)
    end

    test "edit without assignment selection enqueues no catalog sync" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "catalog-noop-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "catalog-noop-sync", name: "Catalog Noop Sync"})

      assert {:ok, updated_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Catalog Noop Sync Updated",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "api_key_ids" => []
               })

      assert updated_pool.id == pool.id
      assert [] = all_enqueued(worker: CatalogSyncWorker)
    end

    test "final inactive pool assignment edit enqueues no catalog sync" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "catalog-inactive-owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "catalog-inactive-sync", name: "Catalog Inactive Sync"})
      %{assignment: assignment} = upstream_assignment_fixture(pool)

      assert {:ok, updated_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Catalog Inactive Sync Updated",
                 "status" => "disabled",
                 "routing_strategy" => "bridge_ring",
                 "upstream_assignment_ids" => [assignment.id],
                 "api_key_ids" => []
               })

      assert updated_pool.status == "disabled"
      assert [] = all_enqueued(worker: CatalogSyncWorker)
    end

    test "drained assignment edit sync refreshes model source metadata for new upstream" do
      %{user: owner} =
        bootstrap_owner_fixture(%{"email" => "catalog-freshness-owner@example.com"})

      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "catalog-freshness-sync", name: "Catalog Freshness Sync"})

      first_upstream =
        start_upstream(FakeUpstream.json_response(%{"data" => [%{"id" => "gpt-immediate-sync"}]}))

      second_upstream =
        start_upstream(FakeUpstream.json_response(%{"data" => [%{"id" => "gpt-immediate-sync"}]}))

      first =
        active_upstream_assignment_fixture(pool, %{
          chatgpt_account_id: "acct_immediate_first",
          metadata: %{"base_url" => FakeUpstream.url(first_upstream)}
        })

      assert {:ok, %{models: [initial_model]}} = Catalog.sync_pool_catalog(pool)
      assert initial_model.metadata["source_assignment_ids"] == [first.assignment.id]

      second_identity =
        active_upstream_identity_fixture(%{
          chatgpt_account_id: "acct_immediate_second",
          metadata: %{"base_url" => FakeUpstream.url(second_upstream)}
        })

      assert {:ok, _secret} =
               Upstreams.store_encrypted_secret(second_identity, %{
                 secret_kind: "access_token",
                 plaintext: "catalog-test-token-second"
               })

      assert {:ok, _updated_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Catalog Freshness Sync Updated",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "upstream_identity_ids" => [first.identity.id, second_identity.id],
                 "api_key_ids" => []
               })

      assignments_by_identity =
        pool
        |> Upstreams.list_pool_assignments()
        |> Map.new(&{&1.upstream_identity_id, &1})

      second_assignment = Map.fetch!(assignments_by_identity, second_identity.id)
      assert second_assignment.status == "active"
      assert [job] = all_enqueued(worker: CatalogSyncWorker)
      assert job.args == %{"pool_id" => pool.id, "trigger_kind" => "manual"}
      assert %{success: 1, failure: 0} = Oban.drain_queue(queue: :jobs)

      refreshed_model = Catalog.get_model_by_exposed_id(pool, "gpt-immediate-sync")
      expected_assignment_ids = Enum.sort([first.assignment.id, second_assignment.id])

      assert refreshed_model.source_assignment_count == 2
      assert refreshed_model.metadata["source_assignment_ids"] == expected_assignment_ids
    end
  end

  describe "pool routing settings workflow" do
    test "creation ignores retired routing attributes" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])

      assert {:ok, pool} =
               PoolWorkflow.create_pool_with_related_settings(scope, %{
                 "name" => "Compression Workflow Create",
                 "routing_strategy" => "bridge_ring",
                 "request_compression_enabled" => "true"
               })

      settings = Pools.get_routing_settings(pool)

      refute Map.has_key?(settings, :request_compression_enabled)
      assert [[false]] = Repo.query!("SELECT request_compression_enabled FROM pool_routing_settings WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)]).rows
      refute Map.has_key?(settings, :prompt_cache_affinity_enabled)
      assert settings.v1_compatibility_enabled == true
    end

    test "update ignores retired routing attributes while persisting compatibility toggles" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "compression-workflow-edit", name: "Compression Workflow Edit"})

      assert {:ok, _settings} =
               Pools.update_routing_settings(scope, pool, %{
                 "request_compression_enabled" => true
               })

      Repo.query!("UPDATE pool_routing_settings SET request_compression_enabled = true WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)])

      assert {:ok, updated_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Compression Workflow Updated",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "prompt_cache_affinity_enabled" => "false",
                 "v1_compatibility_enabled" => "false",
                 "request_compression_enabled" => "false",
                 "upstream_identity_ids" => [],
                 "api_key_ids" => []
               })

      settings = Pools.get_routing_settings(updated_pool)

      assert updated_pool.id == pool.id
      refute Map.has_key?(settings, :request_compression_enabled)
      assert [[true]] = Repo.query!("SELECT request_compression_enabled FROM pool_routing_settings WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)]).rows
      refute Map.has_key?(settings, :prompt_cache_affinity_enabled)
      assert settings.v1_compatibility_enabled == false
    end

    test "stale forms omit retired attrs and failed workflows preserve settings and historical audit" do
      %{user: owner} = bootstrap_owner_fixture()
      scope = Scope.for_user(owner, ["instance_owner"])
      assert {:ok, pool} = PoolWorkflow.create_pool_with_related_settings(scope, %{"name" => "Legacy Workflow"})
      assert {:ok, settings} = Pools.update_routing_settings(scope, pool, %{"bridge_ring_size" => 7, "allow_image_generation" => false, "allow_audio_transcription" => false, "v1_compatibility_enabled" => false})
      Repo.query!("UPDATE pool_routing_settings SET sticky_websocket_sessions = false, sticky_http_sessions = true, prompt_cache_affinity_enabled = false WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)])
      legacy = %{"sticky_websocket_sessions" => false, "sticky_http_sessions" => true, "prompt_cache_affinity_enabled" => false}
      prior_audits = assignment_audit_events(pool, "pool.routing_update")
      historical = List.last(prior_audits)
      historical = historical |> Ecto.Changeset.change(details: Map.merge(historical.details, legacy)) |> Repo.update!()
      stale = Map.new(legacy, fn {key, _value} -> {key, "invalid"} end)

      for form <- [PoolForm.create_form(stale), PoolForm.edit_form(pool, stale)] do
        assert Map.take(form.params, Map.keys(legacy)) == %{}
      end

      assert :ok = Events.subscribe_all_pools()
      attrs = Map.merge(stale, %{"name" => "Changed", "status" => "active", "routing_strategy" => "quota_first", "bridge_ring_size" => 9, "api_key_ids" => [Ecto.UUID.generate()]})
      assert {:error, %{message: "selected API keys are not available"}} = publish_from_task(fn -> PoolWorkflow.update_pool_with_related_settings(scope, pool, attrs) end)
      assert Pools.get_pool(pool.id).name == pool.name
      assert Pools.get_routing_settings(pool) == settings
      assert Repo.get!(AuditEvent, historical.id) == historical
      assert [[false, true, false]] = Repo.query!("SELECT sticky_websocket_sessions, sticky_http_sessions, prompt_cache_affinity_enabled FROM pool_routing_settings WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)]).rows
      refute_receive {Events, _event}

      attrs = Map.merge(stale, %{"name" => pool.name, "status" => "active", "routing_strategy" => "quota_first", "bridge_ring_size" => 7, "v1_compatibility_enabled" => false, "allow_image_generation" => false, "allow_audio_transcription" => false})
      assert {:ok, _pool} = publish_from_task(fn -> PoolWorkflow.update_pool_with_related_settings(scope, pool, attrs) end)
      assert_receive {Events, %{reason: "pool_updated"}}
      refute_receive {Events, _event}
      updated = Pools.get_routing_settings(pool)
      assert updated.routing_strategy == "quota_first"
      assert updated.bridge_ring_size == 7
      refute updated.v1_compatibility_enabled
      refute updated.allow_image_generation
      refute updated.allow_audio_transcription
      assert Repo.get!(AuditEvent, historical.id) == historical
      assert [[false, true, false]] = Repo.query!("SELECT sticky_websocket_sessions, sticky_http_sessions, prompt_cache_affinity_enabled FROM pool_routing_settings WHERE pool_id = $1", [Ecto.UUID.dump!(pool.id)]).rows
      assert [new_audit] = Enum.reject(assignment_audit_events(pool, "pool.routing_update"), &(&1.id in Enum.map(prior_audits, fn audit -> audit.id end)))
      assert Map.take(new_audit.details, Map.keys(legacy)) == %{}
    end

    test "creation defaults image generation permission on" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])

      assert {:ok, pool} =
               PoolWorkflow.create_pool_with_related_settings(scope, %{
                 "name" => "Image Generation Workflow Create",
                 "routing_strategy" => "bridge_ring"
               })

      assert Pools.get_routing_settings(pool).allow_image_generation == true
      assert Pools.allow_image_generation?(pool)
      assert Pools.get_routing_settings(pool).allow_audio_transcription == true
      assert Pools.allow_audio_transcription?(pool)
    end

    test "update toggles image generation permission both ways" do
      %{user: owner} = bootstrap_owner_fixture(%{"email" => "owner@example.com"})
      scope = Scope.for_user(owner, ["instance_owner"])
      pool = pool_fixture(%{slug: "image-workflow-edit", name: "Image Workflow Edit"})

      assert {:ok, disabled_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, pool, %{
                 "name" => "Image Workflow Disabled",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "allow_image_generation" => "false",
                 "upstream_identity_ids" => [],
                 "api_key_ids" => []
               })

      assert Pools.get_routing_settings(disabled_pool).allow_image_generation == false
      refute Pools.allow_image_generation?(disabled_pool)

      assert {:ok, enabled_pool} =
               PoolWorkflow.update_pool_with_related_settings(scope, disabled_pool, %{
                 "name" => "Image Workflow Enabled",
                 "status" => "active",
                 "routing_strategy" => "bridge_ring",
                 "allow_image_generation" => "true",
                 "upstream_identity_ids" => [],
                 "api_key_ids" => []
               })

      assert Pools.get_routing_settings(enabled_pool).allow_image_generation == true
      assert Pools.allow_image_generation?(enabled_pool)
    end
  end

  defp publish_from_task(fun) when is_function(fun, 0) do
    fun
    |> Task.async()
    |> Task.await(5_000)
  end

  defp start_upstream(mode) do
    {:ok, upstream} = FakeUpstream.start_link(mode)
    on_exit(fn -> FakeUpstream.stop(upstream) end)
    upstream
  end

  defp assignment_audit_events(pool, action) do
    Repo.all(
      from event in AuditEvent,
        where: event.pool_id == ^pool.id and event.action == ^action,
        order_by: [asc: event.occurred_at]
    )
  end
end
