defmodule CodexPooler.Upstreams.Lifecycle.IdentityLifecycleTest do
  use ExUnit.Case, async: true

  alias CodexPooler.Upstreams.Lifecycle.IdentityLifecycle
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  # The later date has the smaller day, so an order over the struct fields would pick the newer identity.
  @older ~U[2026-01-31 00:00:00.000000Z]
  @newer ~U[2026-02-01 00:00:00.000000Z]

  test "an account conflict describes the oldest stored identity" do
    older = identity(1, "pro", @older, chatgpt_user_id: "user-1")
    newer = identity(2, "free", @newer, chatgpt_user_id: "user-2")

    assert {:error, {:identity_conflict, _message, %{stored_plan_family: "pro"}}} =
             IdentityLifecycle.select_upsert_identity_from_candidates(%{chatgpt_account_id: "acct", workspace_id: "ws"}, [newer, older])
  end

  test "an email conflict describes the oldest stored identity" do
    older = identity(1, "pro", @older, account_email: "synthetic@example.com")
    newer = identity(2, "free", @newer, account_email: "synthetic@example.com")

    assert {:error, {:identity_conflict, _message, %{stored_plan_family: "pro"}}} =
             IdentityLifecycle.select_upsert_identity_from_candidates(%{account_email: "synthetic@example.com", workspace_id: "ws"}, [newer, older])
  end

  test "a workspace-less email match reports the oldest sibling slot of the account" do
    candidate = identity(1, "plus", @older, account_email: "synthetic@example.com", workspace_id: nil)
    older = identity(2, "pro", @older, [])
    newer = identity(3, "free", @newer, [])

    assert {:error, {:identity_conflict, _message, %{stored_plan_family: "pro"}}} =
             IdentityLifecycle.select_upsert_identity_from_candidates(%{account_email: "synthetic@example.com"}, [candidate, newer, older])
  end

  defp identity(index, plan_family, created_at, attrs) do
    struct!(%UpstreamIdentity{id: "00000000-0000-0000-0000-00000000000#{index}", chatgpt_account_id: "acct", workspace_id: "ws", plan_family: plan_family, created_at: created_at}, attrs)
  end
end
