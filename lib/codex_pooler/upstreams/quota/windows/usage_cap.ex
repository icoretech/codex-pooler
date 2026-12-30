defmodule CodexPooler.Upstreams.Quota.Windows.UsageCap do
  @moduledoc """
  Evaluates independent, identity-wide usage caps on the provider's account
  windows. Five hours means exactly the 300-minute primary window. The long
  cap uses the weekly window, or the 30-day window if no weekly one exists.

  A reported percentage at or above its cap holds until that cycle resets.
  A stale reading still counts within its cycle. The same routing selection
  and reset recovery rules discard future or superseded evidence. Missing
  readings disable only the affected cap. This operator policy does not
  redefine provider exhaustion.
  """

  alias CodexPooler.Upstreams.Quota.AccountQuotaWindow
  alias CodexPooler.Upstreams.Quota.RoutingQuotaSnapshot
  alias CodexPooler.Upstreams.Quota.Windows.ResetRecoverySelection
  alias CodexPooler.Upstreams.Quota.Windows.Routing
  alias CodexPooler.Upstreams.Quota.WindowSelector

  @type period :: :long | :five_hour
  @type long_window_kind :: :weekly | :monthly
  @type window_kind :: long_window_kind() | :primary_5h
  @type t :: %{
          cap_percent: 1..99,
          used_percent: Decimal.t(),
          reset_at: DateTime.t(),
          window_kind: window_kind(),
          window: AccountQuotaWindow.t()
        }
  @type state :: :none | :unmeasurable | {:below, window_kind()} | {:reached, window_kind()}

  @doc """
  An account can return only after every reached cap clears. Report the later
  reset for this account before Pool routing compares different accounts.
  """
  @spec active(RoutingQuotaSnapshot.t() | nil) :: t() | nil
  def active(nil), do: nil
  def active(%RoutingQuotaSnapshot{usage_cap_percent: nil, five_hour_usage_cap_percent: nil}), do: nil

  def active(%RoutingQuotaSnapshot{} = snapshot) do
    windows = routing_windows(snapshot)

    for period <- [:long, :five_hour],
        {:reached, cap} <- [evaluate(snapshot, windows, period)] do
      cap
    end
    |> Enum.max_by(& &1.reset_at, DateTime, fn -> nil end)
  end

  @doc "State of one cap for the corresponding quota meter."
  @spec state(RoutingQuotaSnapshot.t() | nil, period()) :: state()
  def state(snapshot, period \\ :long)
  def state(nil, _period), do: :none
  def state(%RoutingQuotaSnapshot{usage_cap_percent: nil}, :long), do: :none
  def state(%RoutingQuotaSnapshot{five_hour_usage_cap_percent: nil}, :five_hour), do: :none

  def state(%RoutingQuotaSnapshot{} = snapshot, period) do
    case evaluate(snapshot, routing_windows(snapshot), period) do
      {:reached, cap} -> {:reached, cap.window_kind}
      other -> other
    end
  end

  defp routing_windows(snapshot) do
    snapshot
    |> RoutingQuotaSnapshot.time_visible_raw_windows()
    |> ResetRecoverySelection.reject_recovered_prior_cycles(snapshot)
    |> Routing.selection_data_from_windows(at: snapshot.as_of, account_only: true)
    |> Map.fetch!(:routing_windows)
  end

  @doc "The selected weekly account window, or the 30-day one on a plan without a weekly window."
  @spec long_window(RoutingQuotaSnapshot.t()) :: {long_window_kind(), AccountQuotaWindow.t()} | nil
  def long_window(%RoutingQuotaSnapshot{} = snapshot), do: select_window(snapshot, routing_windows(snapshot), :long)

  defp select_window(snapshot, windows, :five_hour) do
    case WindowSelector.best_account_window(windows, :primary_5h, snapshot.as_of) do
      %AccountQuotaWindow{} = window -> {:primary_5h, window}
      nil -> nil
    end
  end

  defp select_window(snapshot, routing_windows, :long) do
    case WindowSelector.best_account_window(routing_windows, :weekly_secondary, snapshot.as_of) do
      %AccountQuotaWindow{} = weekly ->
        {:weekly, weekly}

      nil ->
        case WindowSelector.best_account_window(routing_windows, :monthly_primary, snapshot.as_of) do
          %AccountQuotaWindow{} = monthly -> {:monthly, monthly}
          nil -> nil
        end
    end
  end

  defp evaluate(snapshot, windows, period) do
    cap = if period == :long, do: snapshot.usage_cap_percent, else: snapshot.five_hour_usage_cap_percent

    with true <- cap in 1..99,
         {kind, %AccountQuotaWindow{} = window} <- select_window(snapshot, windows, period),
         %Decimal{} = used_percent <- window.used_percent,
         %DateTime{} = reset_at <- window.reset_at,
         :gt <- DateTime.compare(reset_at, snapshot.as_of) do
      if Decimal.compare(used_percent, Decimal.new(cap)) == :lt,
        do: {:below, kind},
        else: {:reached, %{cap_percent: cap, used_percent: used_percent, reset_at: reset_at, window_kind: kind, window: window}}
    else
      false -> :none
      _unreadable -> :unmeasurable
    end
  end
end
