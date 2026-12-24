defmodule CodexPooler.Alerts.Evaluation.Evaluator do
  @moduledoc """
  Metadata-only alert rule evaluator built from persisted pool, upstream, and quota evidence.
  """

  import Ecto.Query

  alias CodexPooler.Alerts.Evaluation.{
    EvaluationCandidate,
    EvaluationProjection,
    SavedResetFirstSeenEvaluator
  }

  alias CodexPooler.Alerts.Incidents.IncidentLifecycle
  alias CodexPooler.Alerts.Schemas.AlertRule
  alias CodexPooler.Pools
  alias CodexPooler.Repo

  @upstream_rule_kinds ~w(
    upstream_quota_threshold
    upstream_auth_state
    upstream_saved_reset_banked_first_seen
  )

  @type action :: :match | :clear
  @type candidate :: %{
          required(:action) => action(),
          required(:dedupe_key) => String.t(),
          required(:rule_id) => Ecto.UUID.t(),
          required(:rule_kind) => AlertRule.rule_kind(),
          optional(:match_attrs) => IncidentLifecycle.match_attrs(),
          optional(:clear_attrs) => IncidentLifecycle.clear_attrs()
        }

  @type evaluation_opts :: keyword() | map()
  @type projection_cache :: EvaluationProjection.projection_cache()

  @spec evaluate_rule(AlertRule.t(), evaluation_opts()) :: [candidate()]
  def evaluate_rule(%AlertRule{} = rule, opts \\ []) do
    context = evaluation_context(opts)
    {candidates, _projection_cache} = evaluate_for_pool(rule, context, %{})

    candidates
  end

  @spec evaluate_active_rules(evaluation_opts()) :: [candidate()]
  def evaluate_active_rules(opts \\ []) do
    context = evaluation_context(opts)

    {candidate_groups, _projection_cache} =
      AlertRule
      |> where([rule], rule.state == "active")
      |> order_by([rule], asc: rule.created_at, asc: rule.id)
      |> Repo.all()
      |> Enum.map_reduce(%{}, fn rule, projection_cache ->
        evaluate_for_pool(rule, context, projection_cache)
      end)

    List.flatten(candidate_groups)
  end

  # Nothing refreshes the evidence of a Pool that is turned off, and nobody can
  # manage its rules or incidents. Its rules therefore only emit clears, which
  # also releases incidents they share with rules of active Pools.
  defp evaluate_for_pool(rule, context, projection_cache) do
    if rule.state == "disabled" or Pools.get_active_pool(rule.pool_id),
      do: evaluate_rule_with_projection_cache(rule, context, projection_cache),
      else: clear_inactive_pool_rule(rule, context, projection_cache)
  end

  defp clear_inactive_pool_rule(%AlertRule{rule_kind: rule_kind} = rule, context, projection_cache) when rule_kind in @upstream_rule_kinds do
    {assignments, projection_cache} = EvaluationProjection.assigned_identities_from_cache(rule.pool_id, rule.model, projection_context(rule, context), false, projection_cache)

    {Enum.map(assignments, &clear_assignment(rule, &1, context.at)), projection_cache}
  end

  defp clear_inactive_pool_rule(rule, context, projection_cache), do: {[clear_rule(rule, candidate_timestamp(rule, context))], projection_cache}

  defp evaluate_rule_with_projection_cache(
         %AlertRule{state: "disabled"} = rule,
         context,
         projection_cache
       ) do
    timestamp = candidate_timestamp(rule, context)

    candidate =
      rule
      |> EvaluationCandidate.dedupe_key_for_rule(nil)
      |> then(&EvaluationCandidate.clear(rule, &1, timestamp))

    {[candidate], projection_cache}
  end

  defp evaluate_rule_with_projection_cache(
         %AlertRule{rule_kind: "pool_no_usable_assignments"} = rule,
         context,
         projection_cache
       ) do
    {projection, projection_cache} =
      EvaluationProjection.pool_from_cache(
        rule.pool_id,
        rule.model,
        projection_context(rule, context),
        true,
        projection_cache
      )

    candidates =
      if projection.usable_assignment_count == 0 do
        [
          EvaluationCandidate.pool_match(
            rule,
            projection,
            "no_usable_assignments",
            context.circuit_observed_at
          )
        ]
      else
        [clear_rule(rule, context.circuit_observed_at)]
      end

    {candidates, projection_cache}
  end

  defp evaluate_rule_with_projection_cache(
         %AlertRule{rule_kind: "pool_low_usable_assignments"} = rule,
         context,
         projection_cache
       ) do
    min_usable = rule.min_usable_assignments || 1

    {projection, projection_cache} =
      EvaluationProjection.pool_from_cache(
        rule.pool_id,
        rule.model,
        projection_context(rule, context),
        true,
        projection_cache
      )

    candidates =
      if projection.usable_assignment_count > 0 and
           projection.usable_assignment_count < min_usable do
        [
          EvaluationCandidate.pool_match(
            rule,
            projection,
            "low_usable_assignments",
            context.circuit_observed_at
          )
        ]
      else
        [clear_rule(rule, context.circuit_observed_at)]
      end

    {candidates, projection_cache}
  end

  defp evaluate_rule_with_projection_cache(
         %AlertRule{rule_kind: "pool_all_assignments_in_state"} = rule,
         context,
         projection_cache
       ) do
    {projection, projection_cache} =
      EvaluationProjection.pool_from_cache(
        rule.pool_id,
        rule.model,
        projection_context(rule, context),
        true,
        projection_cache
      )

    candidates =
      if (rule.target_state && projection.enabled_assignment_count > 0) and
           EvaluationProjection.all_in_state?(projection, rule.target_state) do
        [EvaluationCandidate.pool_match(rule, projection, rule.target_state, context.at)]
      else
        [clear_rule(rule, context.at)]
      end

    {candidates, projection_cache}
  end

  defp evaluate_rule_with_projection_cache(
         %AlertRule{rule_kind: rule_kind} = rule,
         context,
         projection_cache
       )
       when rule_kind in @upstream_rule_kinds do
    {assignments, projection_cache} =
      EvaluationProjection.assigned_identities_from_cache(
        rule.pool_id,
        rule.model,
        projection_context(rule, context),
        false,
        projection_cache
      )

    # An account that left the Pool still needs a clear, because the rule may
    # hold an unresolved target that nothing else would ever retire.
    candidates =
      Enum.flat_map(assignments, fn assignment ->
        if EvaluationProjection.enabled_assignment?(assignment),
          do: upstream_candidates(rule, assignment, context.at),
          else: [clear_assignment(rule, assignment, context.at)]
      end)

    {candidates, projection_cache}
  end

  defp upstream_candidates(
         %AlertRule{rule_kind: "upstream_quota_threshold"} = rule,
         assignment,
         timestamp
       ) do
    [EvaluationCandidate.threshold(rule, assignment, timestamp)]
  end

  defp upstream_candidates(
         %AlertRule{rule_kind: "upstream_auth_state"} = rule,
         assignment,
         timestamp
       ) do
    [EvaluationCandidate.auth_state(rule, assignment, timestamp)]
  end

  defp upstream_candidates(
         %AlertRule{rule_kind: "upstream_saved_reset_banked_first_seen"} = rule,
         assignment,
         timestamp
       ) do
    SavedResetFirstSeenEvaluator.candidates(rule, assignment, timestamp)
  end

  defp clear_assignment(%AlertRule{rule_kind: "upstream_saved_reset_banked_first_seen"} = rule, assignment, timestamp),
    do: SavedResetFirstSeenEvaluator.clear(rule, assignment, timestamp)

  defp clear_assignment(rule, assignment, timestamp) do
    dedupe_key = EvaluationCandidate.dedupe_key_for_rule(rule, assignment.upstream_identity_id)
    EvaluationCandidate.clear(rule, dedupe_key, timestamp)
  end

  defp clear_rule(rule, timestamp) do
    dedupe_key = EvaluationCandidate.dedupe_key_for_rule(rule, nil)
    EvaluationCandidate.clear(rule, dedupe_key, timestamp)
  end

  defp evaluation_context(opts) do
    opts = Map.new(opts)
    at = Map.get(opts, :at) || Map.get(opts, "at") || now()

    %{
      at: at,
      circuit_observed_at: Map.get(opts, :circuit_observed_at) || Map.get(opts, "circuit_observed_at") || at
    }
  end

  defp projection_context(rule, context), do: Map.put(context, :route_class, rule.route_class)

  defp candidate_timestamp(
         %AlertRule{rule_kind: rule_kind},
         context
       )
       when rule_kind in ["pool_no_usable_assignments", "pool_low_usable_assignments"],
       do: context.circuit_observed_at

  defp candidate_timestamp(_rule, context), do: context.at

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
