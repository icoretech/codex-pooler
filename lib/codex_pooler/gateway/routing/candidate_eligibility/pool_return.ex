defmodule CodexPooler.Gateway.Routing.CandidateEligibility.PoolReturn do
  @moduledoc """
  When the rest of a Pool returns, seen from a provider usage-limit refusal on
  its last eligible candidate (findings#206 row 206-545).

  The refused account's own reset is not the Pool's: another candidate that
  routing excluded before dispatch, or that refused earlier in the same
  request, can return sooner. Every other candidate route filtering
  classified is classified again the way routing classifies it, under the
  same trusted request options and against quota evidence read now, so a
  refusal an earlier attempt recorded counts. The
  answer follows routing's own rule (`UsageLimit.earliest_reset/2`, rows
  206-508 and 206-522): the soonest reset when every other candidate is
  exhausted with a known reset, and `:unknown` as soon as one of them has no
  known return (it is still quota-eligible, its evidence is stale or
  resetless, a saved-reset probe is pending). Nothing here redeems, refreshes
  or writes.
  """

  alias CodexPooler.Catalog.Model
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Routing.CandidateEligibility.{UsageCap, UsageLimit}
  alias CodexPooler.Gateway.Routing.CircuitState
  alias CodexPooler.Gateway.Runtime.Dispatch.RouteState

  @type candidate :: {map(), map()}

  @doc """
  The earliest return of the candidates other than `refused_assignment_id`:
  `:none` when there are none, `{:ok, usage_limit}` when each of them is
  exhausted with a known reset, `:unknown` otherwise.
  """
  @spec others(Model.t(), [candidate()], Ecto.UUID.t(), DateTime.t(), RequestOptions.t()) :: :none | {:ok, UsageLimit.t()} | :unknown
  def others(%Model{} = model, candidates, refused_assignment_id, %DateTime{} = now, %RequestOptions{} = request_options) when is_list(candidates) do
    case Enum.reject(candidates, fn {assignment, _identity} -> assignment.id == refused_assignment_id end) do
      [] ->
        :none

      others ->
        route_state = %{visible_model: model, candidates: others} |> RouteState.new() |> RouteState.put_quota_snapshots(RouteState.load_quota_snapshots(others))
        exclusions = Enum.map(others, &UsageCap.return_exclusion(model, &1, route_state, request_options))

        if Enum.all?(exclusions, &is_map/1), do: UsageLimit.earliest_reset(exclusions, now), else: :unknown
    end
  end

  @doc """
  True when one of `candidates` can serve `model` now: neither quota nor a
  workspace denial excludes it against quota evidence read now, and its
  circuit for the request's route class admits a request (findings#206 row 206-586).
  """
  @spec any_routable?(map(), Model.t(), [candidate()], RequestOptions.t()) :: boolean()
  def any_routable?(auth, %Model{} = model, candidates, %RequestOptions{} = request_options) when is_list(candidates) do
    route_state = %{visible_model: model, candidates: candidates} |> RouteState.new() |> RouteState.put_quota_snapshots(RouteState.load_quota_snapshots(candidates))
    circuits = CircuitState.eligibility_snapshots(auth, model, candidates, RequestOptions.route_class(request_options))

    Enum.any?(candidates, fn {assignment, _identity} = candidate ->
      is_nil(UsageCap.return_exclusion(model, candidate, route_state, request_options)) and circuit_eligible?(Map.get(circuits, assignment.id))
    end)
  end

  def any_routable?(_auth, _model, _candidates, _request_options), do: false

  defp circuit_eligible?(%{eligible?: false}), do: false
  defp circuit_eligible?(_snapshot), do: true
end
