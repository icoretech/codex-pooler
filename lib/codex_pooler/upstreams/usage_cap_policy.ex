defmodule CodexPooler.Upstreams.UsageCapPolicy do
  @moduledoc """
  Identity-wide usage cap with scoped, transactional operator updates.

  Each cap is an independent share used (1 to 99 percent), on the five-hour
  or long (weekly, otherwise 30-day) account window. Nil disables that cap.
  Either threshold holds back new work in every Pool using this account.
  """

  alias CodexPooler.Accounts.{Scope, User}
  alias CodexPooler.Events
  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Lifecycle.{AccountAudit, AccountLifecycle, IdentitySlotLock}
  alias CodexPooler.Upstreams.Schemas.{PoolUpstreamAssignment, UpstreamIdentity}
  alias CodexPooler.Upstreams.Secrets

  @audit_action "upstream_account.usage_cap_policy_update"
  @broadcast_reason "upstream_account_usage_cap_policy_updated"

  @type lifecycle_error :: %{required(:code) => atom(), required(:message) => String.t()}
  @type identity_ref :: UpstreamIdentity.t() | Ecto.UUID.t()
  @type policy_result :: %{
          required(:status) => :usage_cap_policy_updated | :usage_cap_policy_unchanged,
          required(:identity) => UpstreamIdentity.t(),
          required(:assignments) => [PoolUpstreamAssignment.t()],
          required(:secret_status) => :present | :missing | :expired | :refresh_due | :reauth_required
        }
  @type policy :: %{usage_cap_percent: 1..99 | nil, five_hour_usage_cap_percent: 1..99 | nil}
  @type update_result :: {:ok, policy_result()} | {:error, Ecto.Changeset.t() | lifecycle_error()}

  @doc false
  @spec audit_action() :: String.t()
  def audit_action, do: @audit_action

  @doc """
  Updates the cap only when the persisted identity is operable across its Pools.

  This auto-publishing boundary rejects caller-owned transactions so subscribers
  cannot observe a change that a surrounding transaction later rolls back.
  """
  @spec update_for_scope(Scope.t(), identity_ref(), map(), :any | policy()) :: update_result()
  def update_for_scope(scope, identity_or_id, attrs, expected \\ :any)

  def update_for_scope(%Scope{user: %User{}} = scope, identity_or_id, attrs, expected) when is_map(attrs) do
    if Repo.in_transaction?() do
      {:error,
       lifecycle_error(
         :transaction_not_allowed,
         "auto-publishing usage cap updates are not allowed inside a caller-owned transaction"
       )}
    else
      update_outside_transaction(scope, identity_or_id, attrs, expected)
    end
  end

  def update_for_scope(_scope, _identity_or_id, _attrs, _expected),
    do: {:error, lifecycle_error(:invalid_request, "user scope and usage cap are required")}

  defp update_outside_transaction(scope, identity_or_id, attrs, expected) do
    with {:ok, identity_id} <- identity_id(identity_or_id) do
      Repo.transact(fn -> update_locked_policy(scope, identity_id, attrs, expected) end)
      |> publish_policy_change()
    end
  end

  defp update_locked_policy(scope, identity_id, attrs, expected) do
    %{identities: identities, assignments: assignments} = IdentitySlotLock.lock_identity_rows!([identity_id])

    with [identity] <- identities,
         {:ok, persisted_identity} <- AccountLifecycle.authorize(scope, identity.id),
         :ok <- check_expected_policy(persisted_identity, expected) do
      changeset = UpstreamIdentity.usage_cap_policy_changeset(persisted_identity, attrs)

      apply_policy_change(Ecto.Changeset.apply_action(changeset, :update), scope, persisted_identity, assignments, changeset)
    else
      [] -> {:error, lifecycle_error(:upstream_identity_not_found, "upstream identity was not found")}
      {:error, _reason} = error -> error
    end
  end

  # Compare under the identity lock. A form from another node can arrive
  # before its LiveView sees the first operator's post-commit broadcast.
  defp check_expected_policy(_identity, :any), do: :ok

  defp check_expected_policy(identity, expected) do
    if Map.take(identity, [:usage_cap_percent, :five_hour_usage_cap_percent]) == expected,
      do: :ok,
      else: {:error, lifecycle_error(:stale_usage_cap_policy, "the usage cap changed while the form was open")}
  end

  defp apply_policy_change({:ok, requested}, scope, identity, assignments, changeset) do
    if requested.usage_cap_percent == identity.usage_cap_percent and requested.five_hour_usage_cap_percent == identity.five_hour_usage_cap_percent do
      {:ok, result(:usage_cap_policy_unchanged, identity, assignments)}
    else
      persist_policy_change(scope, identity, assignments, changeset)
    end
  end

  defp apply_policy_change({:error, changeset}, _scope, _identity, _assignments, _original), do: {:error, changeset}

  defp persist_policy_change(scope, identity, assignments, changeset) do
    with {:ok, updated_identity} <-
           changeset
           |> Ecto.Changeset.put_change(:updated_at, now())
           |> Repo.update() do
      updated_result = result(:usage_cap_policy_updated, updated_identity, assignments)

      AccountAudit.record_change_strict({:ok, updated_result}, scope, @audit_action, usage_cap_change: {identity, updated_identity})
    end
  end

  defp result(status, identity, assignments) do
    %{
      status: status,
      identity: identity,
      assignments: assignments,
      secret_status: Secrets.secret_status(identity)
    }
  end

  defp publish_policy_change({:ok, %{status: :usage_cap_policy_updated} = result} = ok) do
    result.assignments
    |> Enum.uniq_by(& &1.pool_id)
    |> Enum.each(fn assignment ->
      Events.broadcast_upstreams(assignment.pool_id, @broadcast_reason, %{
        upstream_identity_id: result.identity.id
      })
    end)

    ok
  end

  defp publish_policy_change(result), do: result

  defp identity_id(%UpstreamIdentity{id: id}), do: identity_id(id)

  defp identity_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, lifecycle_error(:upstream_identity_not_found, "upstream identity was not found")}
    end
  end

  defp lifecycle_error(code, message), do: %{code: code, message: message}
  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
