defmodule CodexPooler.Upstreams.Quota.AccountDeadline do
  @moduledoc """
  A provider refusal with a deadline but no window descriptor. Keep it
  separate from measured windows, percentages and saved-reset evidence.
  """

  alias CodexPooler.Repo
  alias CodexPooler.Upstreams.Lifecycle.CredentialFencing
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  @key "quota_account_deadline"
  @type t :: {DateTime.t(), DateTime.t()}

  @spec record(UpstreamIdentity.t(), t()) :: :ok | :superseded | {:error, term()}
  def record(identity, {observed_at, reset_at}) do
    epoch = CredentialFencing.credential_epoch(identity)

    case CredentialFencing.guard_active_reconciliation_epoch(identity, epoch, &persist_latest(&1, epoch, observed_at, reset_at)) do
      {:ok, :applied, _, _} -> :ok
      {:ok, :superseded, _, _} -> :superseded
      {:error, _} = error -> error
    end
  end

  defp persist_latest(current, epoch, observed_at, reset_at) do
    with {previous, _} <- load(current.metadata, epoch),
         :gt <- DateTime.compare(previous, observed_at) do
      {:ok, current}
    else
      _ -> persist(current, epoch, observed_at, reset_at)
    end
  end

  defp persist(current, epoch, observed_at, reset_at) do
    value = %{"credential_epoch" => epoch, "observed_at" => DateTime.to_iso8601(observed_at), "reset_at" => DateTime.to_iso8601(reset_at)}
    current |> Ecto.Changeset.change(metadata: Map.put(current.metadata, @key, value)) |> Repo.update()
  end

  @doc """
  Moves the deadline current at `from_epoch` to `to_epoch`, for a token refresh:
  the refreshed credential belongs to the same provider account, so the refusal
  still holds until its reset. Any other value stays as it is.
  """
  @spec carry_forward(map(), pos_integer(), pos_integer()) :: map()
  def carry_forward(metadata, from_epoch, to_epoch) when is_map(metadata) do
    case load(metadata, from_epoch) do
      {_observed_at, _reset_at} -> put_in(metadata, [@key, "credential_epoch"], to_epoch)
      nil -> metadata
    end
  end

  @spec load(map() | nil, pos_integer()) :: t() | nil
  def load(metadata, epoch) do
    with %{"credential_epoch" => ^epoch, "observed_at" => observed, "reset_at" => reset} when is_binary(observed) and is_binary(reset) <- metadata[@key],
         {:ok, observed_at, 0} <- DateTime.from_iso8601(observed),
         {:ok, reset_at, 0} <- DateTime.from_iso8601(reset),
         true <- DateTime.compare(reset_at, observed_at) == :gt do
      {observed_at, reset_at}
    else
      _ -> nil
    end
  end
end
