defmodule CodexPooler.Upstreams.Quota.Windows.EvidenceStore do
  @moduledoc false

  import Ecto.Query

  require Logger

  alias CodexPooler.Quotas.Evidence
  alias CodexPooler.Repo

  alias CodexPooler.Upstreams.Quota
  alias CodexPooler.Upstreams.Quota.Windows.AppliedResetProgress
  alias CodexPooler.Upstreams.Quota.Windows.CycleConfirmation
  alias CodexPooler.Upstreams.Quota.Windows.PinnedCreditReset
  alias CodexPooler.Upstreams.Quota.Windows.RelativeLiveness
  alias CodexPooler.Upstreams.Quota.Windows.RuntimeCoherence
  alias CodexPooler.Upstreams.Quota.Windows.UsageCoherence
  alias CodexPooler.Upstreams.SavedResets.AutomaticConfirmation
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  @runtime_quota_sources ~w(codex_rate_limit_event codex_response_headers codex_rate_limit_error)
  @historical_spark_quota_keys ~w(gpt_5_3_codex_spark codex_bengalfox codex_other)
  @spark_quota_keys ["codex_spark" | @historical_spark_quota_keys]
  @usage_reset_forward_tolerance_seconds 5 * 60
  @model_weekly_immediate_elapsed_floor_seconds 60
  @model_weekly_immediate_elapsed_ceiling_seconds 120
  @weekly_restart_anchor_margin_seconds 60 * 60
  @weekly_restart_confirmation_span_seconds 3 * 60
  @weekly_restart_sliding_tolerance_seconds 2 * 60
  @usage_reset_reanchor_min_shift_seconds 60 * 60
  @restart_corroboration_reset_tolerance_seconds 5 * 60
  @relative_reset_refresh_tolerance_seconds 5
  @equivalent_anchor_max_shift_seconds 5 * 60
  @account_snapshot_reset_tolerance_seconds 5
  @candidate_metadata_key "__quota_confirmed_candidate_v1"
  @primary_idle_display_key "__quota_primary_idle_display_v1"
  @primary_idle_confirmation_seconds 180
  @candidate_version 1
  @candidate_provider_status_metadata_key "__quota_candidate_provider_status_v1"
  @candidate_provider_status_version 1

  @type identity_ref :: UpstreamIdentity.t() | Ecto.UUID.t()
  @type candidate :: %{
          required(:used_percent) => Decimal.t(),
          required(:reset_at) => DateTime.t(),
          required(:observed_at) => DateTime.t()
        }
  @type candidate_provider_status :: %{
          required(:allowed) => boolean(),
          required(:limit_reached) => boolean(),
          required(:observed_at) => DateTime.t()
        }

  @spec evidence_changeset(identity_ref(), map(), DateTime.t()) ::
          {:ok, Ecto.Changeset.t()} | {:error, Evidence.errors() | map()}
  def evidence_changeset(identity_or_id, attrs, observed_at) do
    with {:ok, evidence} <- Evidence.new(attrs, observed_at),
         identity_id when is_binary(identity_id) <- evidence_identity_id(identity_or_id, attrs) do
      %Quota.AccountQuotaWindow{}
      |> Quota.AccountQuotaWindow.changeset(
        evidence
        |> Evidence.to_window_attrs()
        |> Map.update!(:metadata, &(AppliedResetProgress.clear(&1) |> PinnedCreditReset.clear_input()))
        |> Map.put(:upstream_identity_id, identity_id)
        |> put_timestamps()
      )
      |> then(&{:ok, &1})
    else
      {:error, _errors} = error -> error
      _missing_identity -> {:error, %{upstream_identity_id: ["can't be blank"]}}
    end
  end

  @spec record_evidence(identity_ref(), map(), DateTime.t()) ::
          {:ok, Quota.AccountQuotaWindow.t()}
          | {:error, Ecto.Changeset.t() | Evidence.errors() | map()}
  def record_evidence(identity_or_id, attrs, observed_at) do
    record_evidence(identity_or_id, attrs, observed_at, now())
  end

  @spec record_evidence(identity_ref(), map(), DateTime.t(), DateTime.t()) ::
          {:ok, Quota.AccountQuotaWindow.t()}
          | {:error, Ecto.Changeset.t() | Evidence.errors() | map()}
  def record_evidence(identity_or_id, attrs, observed_at, timestamp), do: record_evidence(identity_or_id, attrs, observed_at, timestamp, nil)

  @spec record_evidence(identity_ref(), map(), DateTime.t(), DateTime.t(), AppliedResetProgress.receipt_capacity()) ::
          {:ok, Quota.AccountQuotaWindow.t()} | {:error, Ecto.Changeset.t() | Evidence.errors() | map()}
  def record_evidence(identity_or_id, attrs, observed_at, timestamp, receipt_capacity) do
    if Repo.in_transaction?() do
      record_evidence_in_transaction(identity_or_id, attrs, observed_at, timestamp, receipt_capacity)
    else
      record_evidence_in_new_transaction(identity_or_id, attrs, observed_at, timestamp, receipt_capacity)
    end
  end

  defp record_evidence_in_new_transaction(identity_or_id, attrs, observed_at, timestamp, receipt_capacity) do
    Repo.transaction(fn ->
      identity_or_id
      |> record_evidence_in_transaction(attrs, observed_at, timestamp, receipt_capacity)
      |> unwrap_record_evidence_transaction()
    end)
  end

  defp unwrap_record_evidence_transaction({:ok, window}), do: window
  defp unwrap_record_evidence_transaction({:error, reason}), do: Repo.rollback(reason)

  defp record_evidence_in_transaction(identity_or_id, attrs, observed_at, timestamp, receipt_capacity) do
    with {:ok, evidence} <- Evidence.new(attrs, observed_at),
         identity_id when is_binary(identity_id) <- evidence_identity_id(identity_or_id, attrs) do
      reset_context = (lock_evidence_context!(identity_id) || %{}) |> Map.put(:receipt_capacity, receipt_capacity)

      attrs =
        evidence
        |> Evidence.to_window_attrs()
        |> Map.update!(:metadata, &(AppliedResetProgress.clear(&1) |> PinnedCreditReset.clear_input()))
        |> Map.put(:upstream_identity_id, identity_id)
        |> PinnedCreditReset.prepare(evidence, reset_context, timestamp)

      with {:ok, existing} <- get_existing_evidence(identity_id, evidence),
           :ok <- validate_initial_relative_weekly_observation(existing, evidence, timestamp) do
        timestamped_attrs =
          merge_attrs(existing, attrs, evidence, timestamp, reset_context)
          |> Map.delete(:credit_receipt)
          |> retain_spark_permission_observation(existing, evidence)
          |> AutomaticConfirmation.retain(existing)
          |> UsageCoherence.observe(evidence, timestamp)
          |> RuntimeCoherence.observe(evidence, timestamp)

        result =
          existing
          |> Quota.AccountQuotaWindow.changeset(timestamped_attrs)
          |> Repo.insert_or_update()

        clear_provider_candidates_after_runtime(result, evidence, existing, identity_id, reset_context)
      end
    else
      {:error, _errors} = error -> error
      _missing_identity -> {:error, %{upstream_identity_id: ["can't be blank"]}}
    end
  end

  defp retain_spark_permission_observation(attrs, existing, %Evidence{
         source: "codex_usage_api",
         raw_metered_feature: "codex_bengalfox",
         metadata: metadata,
         observed_at: observed_at
       }) do
    permission =
      if current_spark_observation?(existing, observed_at),
        do: metadata,
        else: existing.metadata || %{}

    keys =
      ~w(independent_spark_permission independent_spark_permission_observed_at independent_spark_permission_reset_at rate_limit_allowed rate_limit_reached)

    Map.update!(attrs, :metadata, fn retained ->
      retained |> Map.drop(keys) |> Map.merge(Map.take(permission, keys))
    end)
  end

  defp retain_spark_permission_observation(attrs, _existing, _evidence), do: attrs

  defp current_spark_observation?(existing, observed_at) do
    previous = (existing.metadata || %{})["independent_spark_permission_observed_at"]

    previous_at =
      case previous && DateTime.from_iso8601(previous) do
        {:ok, at, 0} -> at
        _missing -> existing.observed_at
      end

    is_nil(previous_at) or DateTime.compare(observed_at, previous_at) != :lt
  end

  @doc """
  Takes the locks every evidence writer holds for an identity, in the order
  they must be taken: the identity advisory mutex first, then `FOR KEY SHARE`
  on the identity row. Import and lifecycle paths use the same order; taking
  FOR KEY SHARE first can deadlock with a writer that already owns the
  advisory lock and then waits for FOR UPDATE. Must run inside a transaction:
  both locks are released when it ends.
  """
  @spec lock_evidence_identity!(Ecto.UUID.t()) :: :ok
  def lock_evidence_identity!(identity_id) when is_binary(identity_id) do
    _context = lock_evidence_context!(identity_id)
    :ok
  end

  defp lock_evidence_context!(identity_id) do
    advisory_lock_evidence_identity(identity_id)

    Repo.one(
      from identity in UpstreamIdentity,
        where: identity.id == ^identity_id,
        select: %{credential_epoch: fragment("?->'credential_epoch'", identity.metadata), redemption: fragment("?->'saved_reset_redemption'", identity.metadata)},
        lock: "FOR KEY SHARE"
    )
  end

  defp advisory_lock_evidence_identity(identity_id) do
    _result =
      Repo.query!("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))", [identity_id])

    :ok
  end

  @spec list_evidence(identity_ref()) :: [Quota.AccountQuotaWindow.t()]
  def list_evidence(identity_or_id) do
    case evidence_identity_id(identity_or_id, %{}) do
      identity_id when is_binary(identity_id) ->
        Repo.all(
          from window in Quota.AccountQuotaWindow,
            where: window.upstream_identity_id == ^identity_id,
            order_by: [
              asc: window.quota_scope,
              asc: window.quota_family,
              asc: window.quota_key,
              asc: window.window_kind,
              desc: window.merge_precedence,
              desc: window.observed_at
            ]
        )

      nil ->
        []
    end
  end

  @spec put_candidate(map(), Evidence.t()) :: map()
  def put_candidate(metadata, %Evidence{
        used_percent: %Decimal{} = used_percent,
        reset_at: %DateTime{} = reset_at,
        observed_at: %DateTime{} = observed_at,
        metadata: evidence_metadata
      })
      when is_map(metadata) do
    metadata
    |> Map.put(@candidate_metadata_key, %{
      "version" => @candidate_version,
      "used_percent" => canonical_decimal_string(used_percent),
      "reset_at" => DateTime.to_iso8601(reset_at),
      "observed_at" => DateTime.to_iso8601(observed_at),
      "count" => 1
    })
    |> put_candidate_provider_status_from_metadata(evidence_metadata, observed_at)
  end

  @spec parse_candidate(map()) :: {:ok, candidate()} | :none
  def parse_candidate(metadata) when is_map(metadata) do
    with %{
           "version" => @candidate_version,
           "used_percent" => used_percent,
           "reset_at" => reset_at,
           "observed_at" => observed_at,
           "count" => 1
         } = encoded <- Map.get(metadata, @candidate_metadata_key),
         true <- map_size(encoded) == 5,
         {:ok, decimal} <- parse_decimal(used_percent),
         {:ok, parsed_reset_at} <- parse_datetime(reset_at),
         {:ok, parsed_observed_at} <- parse_datetime(observed_at) do
      {:ok, %{used_percent: decimal, reset_at: parsed_reset_at, observed_at: parsed_observed_at}}
    else
      _invalid -> :none
    end
  end

  @spec parse_candidate_provider_status(map()) :: {:ok, candidate_provider_status()} | :none
  def parse_candidate_provider_status(metadata) when is_map(metadata) do
    with {:ok, %{observed_at: candidate_observed_at}} <- parse_candidate(metadata),
         %{
           "version" => @candidate_provider_status_version,
           "allowed" => allowed,
           "limit_reached" => limit_reached,
           "observed_at" => observed_at
         } = encoded <- Map.get(metadata, @candidate_provider_status_metadata_key),
         true <- map_size(encoded) == 4,
         true <- is_boolean(allowed) and is_boolean(limit_reached),
         false <- allowed and limit_reached,
         {:ok, parsed_observed_at} <- parse_datetime(observed_at),
         :eq <- DateTime.compare(parsed_observed_at, candidate_observed_at) do
      {:ok, %{allowed: allowed, limit_reached: limit_reached, observed_at: parsed_observed_at}}
    else
      _invalid -> :none
    end
  end

  def parse_candidate_provider_status(_metadata), do: :none

  @spec candidate_provider_status_safe?(map()) :: boolean()
  def candidate_provider_status_safe?(metadata) do
    match?(
      {:ok, %{allowed: true, limit_reached: false}},
      parse_candidate_provider_status(metadata)
    )
  end

  @spec candidate_equivalent?(candidate(), Evidence.t()) :: boolean()
  def candidate_equivalent?(
        %{used_percent: candidate_percent, reset_at: candidate_reset},
        %Evidence{
          used_percent: %Decimal{} = incoming_percent,
          reset_at: %DateTime{} = incoming_reset
        }
      ) do
    valid_percent?(candidate_percent) and
      valid_percent?(incoming_percent) and
      Decimal.compare(Decimal.normalize(candidate_percent), Decimal.normalize(incoming_percent)) ==
        :eq and
      reset_times_equivalent?(candidate_reset, incoming_reset)
  end

  def candidate_equivalent?(_candidate, _evidence), do: false

  @spec candidate_valid?(candidate(), DateTime.t()) :: boolean()
  def candidate_valid?(
        %{reset_at: %DateTime{} = reset_at, observed_at: %DateTime{} = observed_at},
        %DateTime{} = timestamp
      ) do
    DateTime.compare(reset_at, timestamp) == :gt and
      DateTime.diff(timestamp, observed_at, :second) <= Evidence.freshness_ttl_seconds() and
      DateTime.diff(observed_at, timestamp, :second) <= Evidence.future_observed_skew_seconds()
  end

  def candidate_valid?(_candidate, _timestamp), do: false

  @spec clear_candidate(map()) :: map()
  def clear_candidate(metadata) when is_map(metadata) do
    metadata
    |> Map.delete(@candidate_metadata_key)
    |> Map.delete(@candidate_provider_status_metadata_key)
    |> RelativeLiveness.clear_candidate_metadata()
  end

  defp get_existing_evidence(identity_id, %Evidence{} = evidence) do
    with {:ok, nil} <- exact_existing_evidence(identity_id, evidence),
         {:ok, nil} <- alias_existing_evidence(identity_id, evidence),
         {:ok, nil} <- fallback_existing_evidence(identity_id, evidence) do
      {:ok, %Quota.AccountQuotaWindow{}}
    else
      {:ok, %Quota.AccountQuotaWindow{} = window} -> {:ok, window}
      {:error, _reason} = error -> error
    end
  end

  defp exact_existing_evidence(identity_id, %Evidence{} = evidence) do
    Repo.all(
      from window in Quota.AccountQuotaWindow,
        where: window.upstream_identity_id == ^identity_id,
        where: window.quota_scope == ^evidence.quota_scope,
        where: window.quota_family == ^evidence.quota_family,
        where: fragment("COALESCE(lower(?), '')", window.model) == ^lower_string(evidence.model),
        where:
          fragment("COALESCE(lower(?), '')", window.upstream_model) ==
            ^lower_string(evidence.upstream_model),
        where: window.quota_key == ^evidence.quota_key,
        where: window.window_kind == ^evidence.window_kind,
        where: window.window_minutes == ^evidence.window_minutes,
        where: window.source == ^evidence.source,
        where:
          fragment("COALESCE(?, '')", window.raw_limit_id) ==
            ^optional_string(evidence.raw_limit_id),
        where:
          fragment("COALESCE(?, '')", window.raw_limit_name) ==
            ^optional_string(evidence.raw_limit_name),
        where:
          fragment("COALESCE(?, '')", window.raw_metered_feature) ==
            ^optional_string(evidence.raw_metered_feature),
        limit: 2
    )
    |> unambiguous_existing(:ambiguous_quota_window_identity)
  end

  defp alias_existing_evidence(identity_id, %Evidence{quota_key: "codex_spark"} = evidence) do
    Repo.all(
      from window in Quota.AccountQuotaWindow,
        where: window.upstream_identity_id == ^identity_id,
        where: window.quota_key in ^@spark_quota_keys,
        where: window.quota_scope == ^evidence.quota_scope,
        where: window.quota_family == ^evidence.quota_family,
        where: fragment("COALESCE(lower(?), '')", window.model) == ^lower_string(evidence.model),
        where:
          fragment("COALESCE(lower(?), '')", window.upstream_model) ==
            ^lower_string(evidence.upstream_model),
        where: window.window_kind == ^evidence.window_kind,
        where: window.window_minutes == ^evidence.window_minutes,
        where: window.source == ^evidence.source,
        limit: 2
    )
    |> resolve_alias_existing(evidence)
  end

  defp alias_existing_evidence(_identity_id, _evidence), do: {:ok, nil}

  defp fallback_existing_evidence(identity_id, %Evidence{} = evidence) do
    case stable_additional_meter_token(evidence) do
      nil ->
        {:ok, nil}

      token ->
        Repo.all(
          from window in Quota.AccountQuotaWindow,
            where: window.upstream_identity_id == ^identity_id,
            where: window.window_kind == ^evidence.window_kind,
            where: window.window_minutes == ^evidence.window_minutes,
            where: window.source == ^evidence.source,
            where: fragment("COALESCE(?, '')", window.raw_limit_id) == ^token,
            where: fragment("COALESCE(?, '')", window.raw_metered_feature) == ^token,
            limit: 2
        )
        |> unambiguous_existing(:ambiguous_quota_window_meter)
    end
  end

  defp stable_additional_meter_token(%Evidence{quota_scope: "account"}), do: nil
  defp stable_additional_meter_token(%Evidence{quota_key: "codex_spark"}), do: nil

  defp stable_additional_meter_token(%Evidence{} = evidence) do
    raw_metered_feature = optional_string(evidence.raw_metered_feature)
    raw_limit_id = optional_string(evidence.raw_limit_id)

    if raw_metered_feature != "" and raw_metered_feature == raw_limit_id,
      do: raw_metered_feature
  end

  defp unambiguous_existing([], _code), do: {:ok, nil}
  defp unambiguous_existing([window], _code), do: {:ok, window}

  defp unambiguous_existing([_first, _second], code) do
    {:error, %{code: code, message: "quota window lookup was ambiguous"}}
  end

  defp resolve_alias_existing([], _evidence), do: {:ok, nil}

  defp resolve_alias_existing([window], %Evidence{} = evidence) do
    if alias_raw_identity_matches?(window, evidence), do: {:ok, window}, else: {:ok, nil}
  end

  defp resolve_alias_existing([_first, _second], _evidence) do
    {:error, %{code: :ambiguous_quota_window_alias, message: "quota window lookup was ambiguous"}}
  end

  defp alias_raw_identity_matches?(window, evidence) do
    optional_string(window.raw_limit_id) == optional_string(evidence.raw_limit_id) and
      optional_string(window.raw_limit_name) == optional_string(evidence.raw_limit_name) and
      optional_string(window.raw_metered_feature) == optional_string(evidence.raw_metered_feature)
  end

  defp merge_attrs(%Quota.AccountQuotaWindow{id: nil} = existing, attrs, evidence, timestamp, _reset_context) do
    attrs
    |> put_timestamps(existing)
    |> put_accepted_positive_weekly_barrier(evidence, existing, timestamp)
    |> put_primary_idle_display(existing, evidence, timestamp)
  end

  defp merge_attrs(
         %Quota.AccountQuotaWindow{} = existing,
         attrs,
         %Evidence{} = evidence,
         timestamp,
         reset_context
       ) do
    merged_attrs =
      case AppliedResetProgress.decide(existing, evidence, timestamp, reset_context) do
        {:accept, marker} -> existing |> accepted_snapshot_attrs(attrs, timestamp) |> AppliedResetProgress.put_accepted(marker)
        {:hold, metadata} -> candidate_snapshot_attrs(existing, metadata, timestamp)
        :ordinary -> merge_ordinary_attrs(AppliedResetProgress.discard_interrupted(existing, evidence, reset_context), attrs, evidence, timestamp)
      end

    merged_attrs
    |> maybe_upgrade_explicit_zero_capacity(evidence, existing, timestamp)
    |> put_accepted_positive_weekly_barrier(evidence, existing, timestamp)
    |> put_primary_idle_display(existing, evidence, timestamp)
  end

  defp merge_ordinary_attrs(existing, attrs, evidence, timestamp) do
    cond do
      unproven_model_weekly_zero_observation?(evidence, existing) ->
        rejected_snapshot_without_sync_attrs(existing, timestamp)

      invalid_relative_weekly_observation?(evidence, existing, timestamp) ->
        rejected_snapshot_without_sync_attrs(existing, timestamp)

      non_candidate_weekly_zero_observation?(evidence, existing) ->
        rejected_snapshot_attrs(existing, evidence, timestamp)

      equivalent_account_anchor_maintenance?(evidence, existing, timestamp) ->
        equivalent_account_anchor_attrs(existing, attrs, evidence, timestamp)

      runtime_corroborated_weekly_restart?(evidence, existing, timestamp) ->
        runtime_corroborated_weekly_restart_attrs(existing, attrs, evidence, timestamp)

      unconfirmed_weekly_zero_observation?(evidence, existing, timestamp) ->
        sliding_restart_attrs(existing, attrs, evidence, timestamp)

      floating_model_weekly_attempt?(evidence, existing, timestamp) ->
        floating_model_weekly_attrs(existing, attrs, evidence, timestamp)

      true ->
        merge_attrs_by_decision(existing, attrs, evidence, timestamp)
    end
  end

  # A confirmed idle primary is a display fact, not a new quota cycle. Keep
  # this proof separate from canonical reset/observation and restart markers:
  # denied receipts may prove a rolling clock without refreshing admission.
  defp put_primary_idle_display(attrs, existing, %Evidence{source: "codex_usage_api", quota_key: "account", quota_scope: "account", quota_family: "account", window_kind: "primary", window_minutes: 300, used_percent: %Decimal{}} = evidence, timestamp) do
    previous = (existing.metadata || %{})[@primary_idle_display_key]

    cond do
      accepted_primary_countdown_or_use?(attrs, evidence, timestamp) ->
        clear_primary_idle_display(attrs, previous)

      primary_idle_display_evidence?(attrs, evidence, timestamp) ->
        observe_primary_idle_display(attrs, previous, evidence, timestamp)

      is_map(previous) and previous["state"] == "floating" and zero_percent?(attrs.used_percent) ->
        mark_floating_reset(attrs)

      true ->
        attrs
    end
  end

  defp put_primary_idle_display(attrs, _existing, _evidence, _timestamp), do: attrs

  defp accepted_primary_countdown_or_use?(attrs, evidence, timestamp) do
    same_datetime?(attrs.observed_at, evidence.observed_at) and
      same_datetime?(attrs.reset_at, evidence.reset_at) and
      is_struct(attrs.used_percent, Decimal) and Decimal.equal?(attrs.used_percent, evidence.used_percent) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      (positive_percent?(evidence.used_percent) or
         (RelativeLiveness.provider_proof_valid?(evidence, timestamp) and
            match?({:ok, %{limit_window_seconds: 18_000, elapsed_seconds: seconds}} when seconds > 60, RelativeLiveness.countdown_timing(evidence.metadata))))
  end

  defp primary_idle_display_evidence?(attrs, evidence, timestamp) do
    primary_idle_percent_only?(attrs, evidence) and full_window_idle_primary?(evidence) and
      RelativeLiveness.countdown_timing(evidence.metadata) == {:ok, %{limit_window_seconds: 18_000, reset_after_seconds: 18_000, elapsed_seconds: 0}} and
      RelativeLiveness.provider_proof_valid?(evidence, timestamp) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      {evidence.metadata["rate_limit_allowed"], evidence.metadata["rate_limit_reached"]} in [{true, false}, {false, true}]
  end

  defp primary_idle_percent_only?(attrs, evidence),
    do: zero_percent?(attrs.used_percent) and zero_percent?(evidence.used_percent) and evidence.source_precision in ["observed", "authoritative"] and evidence.active_limit in [nil, 0] and evidence.credits in [nil, 0]

  defp observe_primary_idle_display(attrs, previous, evidence, timestamp) do
    {:ok, provider_at} = RelativeLiveness.provider_observed_at(evidence)

    case primary_idle_display_proof(previous, timestamp) do
      {:ok, first_at, last_at, last_observed_at} ->
        advance_primary_idle_display(attrs, previous, evidence.observed_at, provider_at, first_at, last_at, last_observed_at)

      :error ->
        attrs
        |> clear_primary_idle_display(previous)
        |> put_primary_idle_display_proof(provider_at, provider_at, evidence.observed_at, "candidate")
    end
  end

  defp advance_primary_idle_display(attrs, previous, observed_at, provider_at, first_at, last_at, last_observed_at) do
    cond do
      DateTime.compare(provider_at, last_at) == :gt and DateTime.compare(observed_at, last_observed_at) == :gt ->
        state = if DateTime.diff(provider_at, first_at, :second) >= @primary_idle_confirmation_seconds, do: "floating", else: "candidate"
        put_primary_idle_display_proof(attrs, first_at, provider_at, observed_at, state)

      previous["state"] == "floating" ->
        mark_floating_reset(attrs)

      true ->
        attrs
    end
  end

  defp primary_idle_display_proof(%{"state" => state, "first_provider_at" => first, "last_provider_at" => last, "last_observed_at" => observed}, timestamp) when state in ["candidate", "floating"] do
    with {:ok, first_at} <- parse_datetime(first),
         {:ok, last_at} <- parse_datetime(last),
         {:ok, observed_at} <- parse_datetime(observed),
         true <- DateTime.compare(first_at, last_at) != :gt,
         true <- DateTime.compare(last_at, timestamp) != :gt,
         true <- DateTime.diff(timestamp, last_at, :second) <= Evidence.freshness_ttl_seconds() do
      {:ok, first_at, last_at, observed_at}
    else
      _invalid -> :error
    end
  end

  defp primary_idle_display_proof(_previous, _timestamp), do: :error

  defp put_primary_idle_display_proof(attrs, first_at, last_at, observed_at, state) do
    proof = %{"state" => state, "first_provider_at" => DateTime.to_iso8601(first_at), "last_provider_at" => DateTime.to_iso8601(last_at), "last_observed_at" => DateTime.to_iso8601(observed_at)}
    attrs = Map.update!(attrs, :metadata, &Map.put(&1, @primary_idle_display_key, proof))
    if state == "floating", do: mark_floating_reset(attrs), else: attrs
  end

  defp clear_primary_idle_display(attrs, previous) when is_map(previous) do
    Map.update!(attrs, :metadata, fn metadata ->
      metadata = Map.delete(metadata, @primary_idle_display_key)
      if previous["state"] == "floating" and metadata["reset_state"] == "floating", do: Map.delete(metadata, "reset_state"), else: metadata
    end)
  end

  defp clear_primary_idle_display(attrs, _previous), do: attrs

  defp maybe_upgrade_explicit_zero_capacity(attrs, evidence, existing, timestamp) do
    if explicit_zero_capacity_upgrade?(evidence, existing, timestamp) do
      attrs
      |> Map.put(:active_limit, 0)
      |> Map.put(:credits, 0)
    else
      attrs
    end
  end

  defp put_accepted_positive_weekly_barrier(attrs, evidence, existing, timestamp) do
    if accepted_positive_weekly_observation?(attrs, evidence, existing) do
      attrs
      |> clear_candidate_attrs()
      |> RelativeLiveness.put_canonical_metadata(evidence, existing, timestamp)
      |> put_model_weekly_anchored_state(evidence)
      |> CycleConfirmation.observe_positive(existing, evidence, timestamp)
    else
      attrs
    end
  end

  # Model and upstream-model anchors are presentation/routing vocabulary only.
  # Positive and countdown observations persist reset_state = "anchored" but
  # deliberately do not mint __quota_cycle_confirmation_v1, so account-cycle
  # selectors remain invalid for these model rows.
  defp put_model_weekly_anchored_state(attrs, %Evidence{quota_scope: scope})
       when scope in ["model", "upstream_model"],
       do: mark_anchored_reset(attrs)

  defp put_model_weekly_anchored_state(attrs, _evidence), do: attrs

  defp validate_initial_relative_weekly_observation(
         %Quota.AccountQuotaWindow{id: nil},
         %Evidence{} = evidence,
         timestamp
       ) do
    if invalid_relative_weekly_timing?(evidence, timestamp) do
      {:error,
       %{
         code: :invalid_relative_weekly_timing,
         message: "weekly quota evidence has invalid relative timing"
       }}
    else
      :ok
    end
  end

  defp validate_initial_relative_weekly_observation(_existing, _evidence, _timestamp), do: :ok

  defp clear_candidate_attrs(attrs),
    do: Map.update!(attrs, :metadata, &clear_candidate/1)

  defp accepted_positive_weekly_observation?(
         attrs,
         %Evidence{
           source: "codex_usage_api",
           used_percent: %Decimal{} = used_percent,
           observed_at: %DateTime{} = observed_at
         } = evidence,
         %Quota.AccountQuotaWindow{} = existing
       ) do
    weekly_account_or_model_evidence?(evidence) and
      positive_percent?(used_percent) and
      accepted_evidence_identity?(evidence, existing) and
      accepted_event_time?(attrs, observed_at, existing)
  end

  defp accepted_positive_weekly_observation?(_attrs, _evidence, _existing), do: false

  defp accepted_evidence_identity?(_evidence, %Quota.AccountQuotaWindow{id: nil}), do: true

  defp accepted_evidence_identity?(evidence, existing),
    do: same_model_weekly_identity?(evidence, existing)

  defp accepted_event_time?(attrs, observed_at, %Quota.AccountQuotaWindow{id: nil}),
    do: same_datetime?(Map.get(attrs, :observed_at), observed_at)

  defp accepted_event_time?(
         attrs,
         observed_at,
         %Quota.AccountQuotaWindow{observed_at: existing_observed_at}
       ) do
    newer_observation?(observed_at, existing_observed_at) and
      same_datetime?(Map.get(attrs, :observed_at), observed_at)
  end

  defp same_datetime?(%DateTime{} = left, %DateTime{} = right),
    do: DateTime.compare(left, right) == :eq

  defp same_datetime?(_left, _right), do: false

  # A zero-use model window can be unanchored: the provider reports a
  # full relative reset on every live observation until first use starts the
  # actual cycle. Preserve the routing-required reset-bearing shape, but only
  # label it floating after the sliding proof shows reset_at advancing with
  # observed_at for the full confirmation span. A replay keeps its provider
  # instant fixed and cannot pass RelativeLiveness.advances?/3; an older event
  # cannot rewind the canonical row, and one qualifying-looking zero cannot
  # erase positive or exhausted model pressure.
  defp floating_model_weekly_attempt?(
         %Evidence{
           source: "codex_usage_api",
           quota_scope: scope,
           window_minutes: minutes,
           used_percent: %Decimal{}
         } = evidence,
         %Quota.AccountQuotaWindow{reset_at: %DateTime{}, used_percent: %Decimal{}} = existing,
         timestamp
       )
       when scope in ["model", "upstream_model"] and is_integer(minutes) and minutes > 0 do
    zero_percent?(evidence.used_percent) and
      relative_reset_metadata?(evidence.metadata) and
      RelativeLiveness.valid?(evidence, timestamp) and
      same_model_weekly_identity?(evidence, existing) and
      newer_observation?(evidence.observed_at, existing.observed_at) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh"
  end

  defp floating_model_weekly_attempt?(_evidence, _existing, _timestamp), do: false

  defp floating_model_weekly_attrs(existing, attrs, evidence, timestamp) do
    metadata = existing.metadata || %{}

    case floating_model_weekly_decision(metadata, existing, evidence, timestamp) do
      {:anchor, reason} ->
        log_cycle_decision(
          :anchored_confirmed,
          reason,
          existing,
          evidence,
          metadata
        )

        existing
        |> accepted_snapshot_attrs(attrs, timestamp)
        |> RelativeLiveness.put_canonical_metadata(evidence, existing, timestamp)
        |> mark_anchored_reset()

      :accept ->
        log_cycle_decision(:floating_confirmed, "confirmation", existing, evidence, metadata)

        existing
        |> accepted_snapshot_attrs(attrs, timestamp)
        |> RelativeLiveness.put_metadata(evidence, timestamp)
        |> mark_floating_reset()

      :keep ->
        log_cycle_decision(:rejected, "candidate_not_ready", existing, evidence, metadata)
        candidate_snapshot_attrs(existing, metadata, timestamp)

      :restart ->
        log_cycle_decision(:candidate, "candidate_restarted", existing, evidence, metadata)

        candidate_snapshot_attrs(
          existing,
          put_relative_candidate(clear_candidate(metadata), evidence, timestamp),
          timestamp
        )
    end
  end

  defp floating_model_weekly_decision(metadata, existing, evidence, timestamp) do
    cond do
      not RelativeLiveness.advances?(evidence, existing, timestamp) ->
        :keep

      bounded_immediate_model_weekly_anchor?(evidence, existing) ->
        {:anchor, "relative_countdown_immediate"}

      started_model_weekly_countdown?(evidence) ->
        confirmed_fixed_anchor_candidate_decision(metadata, existing, evidence, timestamp)

      floating_reset?(metadata) ->
        floating_rebase_candidate_decision(metadata, existing, evidence, timestamp)

      true ->
        floating_model_candidate_decision(metadata, existing, evidence, timestamp)
    end
  end

  # The bounded proof is intentionally narrow: zero over zero, an exact
  # matching provider window duration, elapsed 61..120 seconds, proven non-future
  # provider advancement, and no more than 300 seconds of reset displacement.
  # This captures the first live anchored countdown without treating every
  # reset_after_seconds value below one week as proof.
  defp bounded_immediate_model_weekly_anchor?(
         %Evidence{
           reset_at: %DateTime{} = incoming_reset,
           metadata: metadata,
           window_minutes: minutes
         },
         %Quota.AccountQuotaWindow{
           used_percent: %Decimal{} = existing_percent,
           reset_at: %DateTime{} = existing_reset
         }
       ) do
    zero_percent?(existing_percent) and
      bounded_immediate_countdown?(RelativeLiveness.countdown_timing(metadata), minutes * 60) and
      abs(DateTime.diff(incoming_reset, existing_reset, :second)) <=
        @usage_reset_forward_tolerance_seconds
  end

  defp bounded_immediate_countdown?(
         {:ok,
          %{
            limit_window_seconds: seconds,
            elapsed_seconds: elapsed_seconds
          }},
         seconds
       ) do
    elapsed_seconds > @model_weekly_immediate_elapsed_floor_seconds and
      elapsed_seconds <= @model_weekly_immediate_elapsed_ceiling_seconds
  end

  defp bounded_immediate_countdown?(_timing, _seconds), do: false

  defp started_model_weekly_countdown?(%Evidence{
         metadata: metadata,
         window_minutes: minutes
       }) do
    started_model_weekly_countdown_timing?(
      RelativeLiveness.countdown_timing(metadata),
      minutes * 60
    )
  end

  defp started_model_weekly_countdown_timing?(
         {:ok,
          %{
            limit_window_seconds: seconds,
            elapsed_seconds: elapsed_seconds
          }},
         seconds
       ),
       do: elapsed_seconds > @model_weekly_immediate_elapsed_floor_seconds

  defp started_model_weekly_countdown_timing?(_timing, _seconds), do: false

  # A fixed far-back countdown cannot satisfy the sliding proof because its
  # reset is supposed to remain stable. Keep that proof in a separate candidate
  # lane: equivalent zero/reset evidence plus advancing provider time must hold
  # for at least 180 seconds. An equal-or-older incoming replay is kept without
  # refreshing the row; a candidate behind the canonical, invalid pairing, or
  # reset/percent mismatch restarts the candidate. Confirmation may accept a
  # reset behind the floating canonical; before confirmation the canonical
  # percent/reset remains untouched.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp confirmed_fixed_anchor_candidate_decision(metadata, existing, evidence, timestamp) do
    case parse_candidate(metadata) do
      {:ok, candidate} ->
        cond do
          not candidate_valid?(candidate, timestamp) ->
            :restart

          not zero_candidate?(candidate) ->
            :restart

          not newer_observation?(candidate.observed_at, existing.observed_at) ->
            :restart

          not newer_observation?(evidence.observed_at, candidate.observed_at) ->
            :keep

          not RelativeLiveness.candidate_pair_valid?(metadata, evidence, timestamp) ->
            :restart

          not candidate_equivalent?(candidate, evidence) ->
            :restart

          not RelativeLiveness.candidate_advances?(metadata, evidence, timestamp) ->
            :keep

          confirmation_span_reached?(candidate, evidence) ->
            {:anchor, "relative_countdown_confirmed"}

          true ->
            :keep
        end

      :none ->
        :restart
    end
  end

  defp floating_rebase_candidate_decision(metadata, existing, evidence, timestamp) do
    if sliding_live_reset?(existing, evidence) do
      :accept
    else
      floating_model_candidate_decision(metadata, existing, evidence, timestamp)
    end
  end

  defp floating_model_candidate_decision(metadata, existing, evidence, timestamp) do
    case parse_candidate(metadata) do
      {:ok, candidate} ->
        cond do
          not newer_observation?(candidate.observed_at, existing.observed_at) -> :restart
          not newer_observation?(evidence.observed_at, candidate.observed_at) -> :keep
          not RelativeLiveness.candidate_pair_valid?(metadata, evidence, timestamp) -> :restart
          not consistent_sliding_candidate?(candidate, evidence, metadata, timestamp) -> :restart
          confirmation_span_reached?(candidate, evidence) -> :accept
          true -> :keep
        end

      :none ->
        :restart
    end
  end

  defp floating_reset?(metadata) when is_map(metadata),
    do: Map.get(metadata, "reset_state") == "floating"

  defp mark_floating_reset(attrs) do
    Map.update!(attrs, :metadata, &Map.put(&1, "reset_state", "floating"))
  end

  defp mark_anchored_reset(attrs) do
    Map.update!(attrs, :metadata, &Map.put(&1, "reset_state", "anchored"))
  end

  # While the provider's anchored 5h windows are suspended (announced as
  # temporary on 2026-07-13), a restarted weekly account arrives from the usage
  # endpoint as a weak zero whose full-window relative reset is recomputed at
  # response time, so reset_at slides forward in step with each observation. A
  # blocked account receives no traffic, so the runtime corroboration demanded
  # above can never materialize — quarantining genuine restarts (and
  # post-redemption resets) forever; an idle partially-used account has the
  # same problem when the provider resets its cycle mid-window. Distinct live
  # responses are still distinguishable from a cached or replayed body: the
  # floating reset advances with observation time, while a cached body keeps a
  # fixed reset. Accept the zero only when a stored candidate and the incoming
  # observation prove that sliding-live shape across the confirmation span;
  # otherwise keep the canonical row and let the candidate age or restart.
  # Anchored resets (the 5h shape, should it return) never slide, so they keep
  # taking the pre-existing anchored + corroboration path untouched.
  defp sliding_restart_attrs(existing, attrs, evidence, timestamp) do
    metadata = existing.metadata || %{}
    decision = restart_candidate_decision(metadata, existing, evidence, timestamp)
    log_restart_decision(decision, existing, evidence, metadata, timestamp)

    case decision do
      :accept ->
        accepted_attrs =
          existing
          |> accepted_restart_snapshot_attrs(attrs, timestamp)
          |> RelativeLiveness.put_canonical_metadata(evidence, existing, timestamp)

        if anchored_restart_confirmed?(metadata, evidence, existing, timestamp) do
          CycleConfirmation.confirm(accepted_attrs, evidence, timestamp)
        else
          accepted_attrs
        end

      :keep ->
        candidate_snapshot_attrs(existing, metadata, timestamp)

      :restart ->
        candidate_snapshot_attrs(
          existing,
          put_relative_candidate(clear_candidate(metadata), evidence, timestamp),
          timestamp
        )
    end
  end

  defp restart_candidate_decision(metadata, existing, evidence, timestamp) do
    if RelativeLiveness.advances?(evidence, existing, timestamp) do
      restart_candidate_decision_after_canonical(metadata, existing, evidence, timestamp)
    else
      :keep
    end
  end

  defp restart_candidate_decision_after_canonical(metadata, existing, evidence, timestamp) do
    case parse_candidate(metadata) do
      {:ok, candidate} ->
        cond do
          not newer_observation?(candidate.observed_at, existing.observed_at) ->
            :restart

          not newer_observation?(evidence.observed_at, candidate.observed_at) ->
            :keep

          restart_confirmed?(candidate, evidence, existing, metadata, timestamp) ->
            :accept

          restart_candidate_progressing?(candidate, evidence, existing, metadata, timestamp) ->
            # Consistent but still inside the confirmation span: keep the
            # original candidate so minute-by-minute observations cannot reset
            # the clock and starve the confirmation forever.
            :keep

          true ->
            :restart
        end

      :none ->
        :restart
    end
  end

  defp restart_confirmed?(candidate, evidence, existing, metadata, timestamp) do
    restart_candidate_progressing?(candidate, evidence, existing, metadata, timestamp) and
      confirmation_span_reached?(candidate, evidence) and
      restart_confirmation_advances?(evidence, existing, metadata, timestamp)
  end

  defp restart_confirmation_advances?(evidence, existing, metadata, timestamp) do
    not bounded_idle_zero_forward_anchor?(evidence, existing) or
      RelativeLiveness.candidate_advances?(metadata, evidence, timestamp)
  end

  # The three restart proofs, each evidence-driven and cache-safe: a live
  # floating reset slides with observation time, an expired canonical declared
  # its own cycle over, and a forward anchor can only be minted by the provider
  # after the new cycle genuinely began.
  defp restart_candidate_progressing?(candidate, evidence, existing, metadata, timestamp) do
    RelativeLiveness.candidate_pair_valid?(metadata, evidence, timestamp) and
      (consistent_sliding_candidate?(candidate, evidence, metadata, timestamp) or
         expired_cycle_zero_candidate?(candidate, existing, timestamp) or
         forward_anchor_zero_candidate?(candidate, evidence, existing, timestamp) or
         fixed_forward_anchor_candidate?(candidate, evidence, existing, metadata, timestamp) or
         exhausted_same_anchor_candidate?(candidate, evidence, existing, metadata, timestamp))
  end

  defp anchored_restart_confirmed?(metadata, evidence, existing, timestamp) do
    {:ok, candidate} = parse_candidate(metadata)

    (fixed_forward_anchor_candidate?(candidate, evidence, existing, metadata, timestamp) or
       exhausted_same_anchor_candidate?(candidate, evidence, existing, metadata, timestamp)) and
      confirmation_span_reached?(candidate, evidence)
  end

  defp fixed_forward_anchor_candidate?(candidate, evidence, existing, metadata, timestamp) do
    candidate_valid?(candidate, timestamp) and zero_candidate?(candidate) and
      candidate_equivalent?(candidate, evidence) and
      RelativeLiveness.candidate_advances?(metadata, evidence, timestamp) and
      forward_of_existing_cycle?(evidence, existing)
  end

  defp exhausted_same_anchor_candidate?(
         candidate,
         %Evidence{
           source: "codex_usage_api",
           quota_key: "account",
           quota_scope: "account",
           quota_family: "account",
           window_kind: "secondary",
           window_minutes: 10_080,
           model: nil,
           upstream_model: nil,
           used_percent: %Decimal{},
           reset_at: %DateTime{},
           observed_at: %DateTime{},
           metadata: evidence_metadata
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           quota_key: "account",
           quota_scope: "account",
           quota_family: "account",
           window_kind: "secondary",
           window_minutes: 10_080,
           model: nil,
           upstream_model: nil,
           reset_at: %DateTime{} = existing_reset,
           observed_at: %DateTime{}
         } = existing,
         metadata,
         timestamp
       ) do
    exhausted_same_anchor_state_valid?(candidate, existing, metadata, timestamp) and
      exhausted_same_anchor_observation_valid?(
        candidate,
        evidence,
        existing,
        existing_reset,
        evidence_metadata
      ) and
      exhausted_same_anchor_liveness_valid?(candidate, evidence, metadata, timestamp)
  end

  defp exhausted_same_anchor_candidate?(
         _candidate,
         _evidence,
         _existing,
         _metadata,
         _timestamp
       ),
       do: false

  defp exhausted_same_anchor_state_valid?(candidate, existing, metadata, timestamp) do
    exhausted_by_used_percent?(existing) and candidate_valid?(candidate, timestamp) and
      zero_candidate?(candidate) and candidate_provider_status_safe?(metadata)
  end

  defp exhausted_same_anchor_observation_valid?(
         candidate,
         evidence,
         existing,
         existing_reset,
         evidence_metadata
       ) do
    zero_percent?(evidence.used_percent) and candidate_equivalent?(candidate, evidence) and
      reset_times_equivalent?(candidate.reset_at, existing_reset) and
      reset_times_equivalent?(evidence.reset_at, existing_reset) and
      provider_status_safe?(evidence_metadata) and same_evidence_identity?(evidence, existing)
  end

  defp exhausted_same_anchor_liveness_valid?(candidate, evidence, metadata, timestamp) do
    newer_observation?(evidence.observed_at, candidate.observed_at) and
      DateTime.compare(evidence.observed_at, timestamp) != :gt and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      RelativeLiveness.candidate_advances?(metadata, evidence, timestamp)
  end

  defp provider_status_safe?(%{
         "rate_limit_allowed" => true,
         "rate_limit_reached" => false
       }),
       do: true

  defp provider_status_safe?(_metadata), do: false

  defp put_relative_candidate(metadata, evidence, timestamp) do
    metadata
    |> put_candidate(evidence)
    |> RelativeLiveness.put_candidate_metadata(evidence, timestamp)
  end

  defp put_candidate_provider_status_from_metadata(metadata, evidence_metadata, observed_at) do
    case candidate_provider_status_from_metadata(evidence_metadata, observed_at) do
      {:ok, status} -> Map.put(metadata, @candidate_provider_status_metadata_key, status)
      :none -> Map.delete(metadata, @candidate_provider_status_metadata_key)
    end
  end

  defp candidate_provider_status_from_metadata(metadata, %DateTime{} = observed_at)
       when is_map(metadata) do
    with allowed when is_boolean(allowed) <- Map.get(metadata, "rate_limit_allowed"),
         limit_reached when is_boolean(limit_reached) <- Map.get(metadata, "rate_limit_reached"),
         false <- allowed and limit_reached do
      {:ok,
       %{
         "version" => @candidate_provider_status_version,
         "allowed" => allowed,
         "limit_reached" => limit_reached,
         "observed_at" => DateTime.to_iso8601(observed_at)
       }}
    else
      _invalid -> :none
    end
  end

  defp candidate_provider_status_from_metadata(_metadata, _observed_at), do: :none

  defp log_restart_decision(decision, existing, evidence, metadata, timestamp) do
    {cycle_decision, reason} =
      case decision do
        :accept ->
          if exhausted_same_anchor_confirmed?(metadata, evidence, existing, timestamp) do
            {:anchored_confirmed, "same_anchor_allowed_confirmation"}
          else
            {:anchored_confirmed, "confirmation"}
          end

        :keep ->
          {:rejected, "candidate_not_ready"}

        :restart ->
          {:candidate, "candidate_restarted"}
      end

    log_cycle_decision(cycle_decision, reason, existing, evidence, metadata)
  end

  defp exhausted_same_anchor_confirmed?(metadata, evidence, existing, timestamp) do
    {:ok, candidate} = parse_candidate(metadata)

    exhausted_same_anchor_candidate?(candidate, evidence, existing, metadata, timestamp) and
      confirmation_span_reached?(candidate, evidence)
  end

  defp log_cycle_decision(decision, reason, _existing, evidence, metadata) do
    candidate_age =
      case parse_candidate(metadata) do
        {:ok, %{observed_at: observed_at}} ->
          DateTime.diff(evidence.observed_at, observed_at, :second)

        :none ->
          nil
      end

    :telemetry.execute(
      [:codex_pooler, :quota, :cycle, :decision],
      %{count: 1},
      %{scope: quota_scope(evidence), decision: decision, source: source_class(evidence)}
    )

    Logger.info(
      "quota_cycle_decision decision=#{decision} reason=#{reason} " <>
        "scope=#{quota_scope(evidence)} source=#{source_class(evidence)} " <>
        "candidate_age_s=#{inspect(candidate_age)}"
    )
  end

  defp quota_scope(%Evidence{quota_scope: scope}) when scope in ["model", "upstream_model"],
    do: "model"

  defp quota_scope(%Evidence{}), do: "account"

  defp source_class(%Evidence{source: "codex_usage_api"}), do: "provider_usage"

  defp source_class(%Evidence{source: source}) when source in @runtime_quota_sources,
    do: "runtime"

  defp source_class(%Evidence{}), do: "unknown"

  # A floating window anchors as soon as the new cycle sees its first request —
  # often from another deployment sharing the same provider account — and an
  # anchored reset never slides, so the sliding proof cannot fire. The anchor
  # itself is the evidence instead: a reset lying beyond the canonical's own
  # reset can only be minted by the provider after the new cycle genuinely
  # began (a body cached inside the old cycle still carries that cycle's
  # reset), so a zero holding the same forward anchor across the confirmation
  # span converges. Zeros carrying the old cycle's reset stay quarantined no
  # matter how often they repeat.
  defp forward_anchor_zero_candidate?(candidate, evidence, existing, timestamp) do
    candidate_valid?(candidate, timestamp) and
      zero_candidate?(candidate) and
      reset_times_equivalent?(candidate.reset_at, evidence.reset_at) and
      (exhausted_by_used_percent?(existing) or
         bounded_idle_zero_forward_anchor?(evidence, existing)) and
      forward_of_existing_cycle?(evidence, existing)
  end

  defp bounded_idle_zero_forward_anchor?(
         %Evidence{reset_at: %DateTime{} = incoming_reset} =
           evidence,
         %Quota.AccountQuotaWindow{
           reset_at: %DateTime{} = existing_reset,
           used_percent: %Decimal{} = existing
         } = window
       ) do
    zero_percent?(existing) and
      anchored_forward_weekly_cycle?(evidence, window) and
      DateTime.diff(incoming_reset, existing_reset, :second) <=
        @usage_reset_reanchor_min_shift_seconds
  end

  defp bounded_idle_zero_forward_anchor?(_evidence, _existing), do: false

  defp forward_of_existing_cycle?(
         %Evidence{reset_at: %DateTime{} = incoming_reset},
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing_reset}
       ) do
    DateTime.diff(incoming_reset, existing_reset, :second) >
      @usage_reset_forward_tolerance_seconds
  end

  defp forward_of_existing_cycle?(_evidence, _existing), do: false

  defp expired_cycle_zero_candidate?(candidate, existing, timestamp) do
    Evidence.expired?(existing, timestamp) and
      candidate_valid?(candidate, timestamp) and
      zero_candidate?(candidate)
  end

  defp confirmation_span_reached?(candidate, evidence) do
    DateTime.diff(evidence.observed_at, candidate.observed_at, :second) >=
      @weekly_restart_confirmation_span_seconds
  end

  defp consistent_sliding_candidate?(candidate, evidence, metadata, timestamp) do
    candidate_valid?(candidate, timestamp) and
      zero_candidate?(candidate) and
      RelativeLiveness.candidate_advances?(metadata, evidence, timestamp) and
      sliding_live_reset?(candidate, evidence)
  end

  # parse_candidate/1 guarantees a Decimal used_percent on success.
  defp zero_candidate?(%{used_percent: %Decimal{} = percent}), do: zero_percent?(percent)

  defp sliding_live_reset?(
         %{
           reset_at: %DateTime{} = candidate_reset,
           observed_at: %DateTime{} = candidate_observed
         },
         %Evidence{
           reset_at: %DateTime{} = incoming_reset,
           observed_at: %DateTime{} = incoming_observed
         }
       ) do
    delta_observed = DateTime.diff(incoming_observed, candidate_observed, :second)
    delta_reset = DateTime.diff(incoming_reset, candidate_reset, :second)

    abs(delta_reset - delta_observed) <= @weekly_restart_sliding_tolerance_seconds
  end

  defp unproven_model_weekly_zero_observation?(
         %Evidence{
           source: "codex_usage_api",
           quota_scope: scope,
           window_kind: "secondary",
           window_minutes: 10_080,
           used_percent: %Decimal{}
         } = evidence,
         %Quota.AccountQuotaWindow{} = existing
       )
       when scope in ["model", "upstream_model"] do
    zero_percent?(evidence.used_percent) and
      same_model_weekly_identity?(evidence, existing) and
      not relative_reset_metadata?(evidence.metadata)
  end

  defp unproven_model_weekly_zero_observation?(_evidence, _existing), do: false

  defp invalid_relative_weekly_observation?(
         %Evidence{} = evidence,
         %Quota.AccountQuotaWindow{} = existing,
         timestamp
       ) do
    invalid_relative_weekly_timing?(evidence, timestamp) and
      same_model_weekly_identity?(evidence, existing)
  end

  defp invalid_relative_weekly_timing?(
         %Evidence{
           source: "codex_usage_api",
           used_percent: %Decimal{},
           reset_at: %DateTime{}
         } = evidence,
         timestamp
       ) do
    weekly_account_or_model_evidence?(evidence) and
      relative_reset_timing_present?(evidence.metadata) and
      not RelativeLiveness.valid?(evidence, timestamp)
  end

  defp invalid_relative_weekly_timing?(_evidence, _timestamp), do: false

  defp weekly_account_or_model_evidence?(evidence) do
    account_weekly_evidence?(evidence) or
      (Map.get(evidence, :quota_scope) in ["model", "upstream_model"] and
         is_integer(Map.get(evidence, :window_minutes)) and
         Map.get(evidence, :window_minutes) > 0)
  end

  # A usage-endpoint zero must never rewrite recorded weekly account usage on
  # its own: without this chokepoint guard, an expired or stale canonical
  # takes the `:incoming` fast paths, and capacity- or credit-bearing shapes
  # exit the weak-capacity quarantine as `:continue` into the generic merge —
  # all single-observation routes around the corroboration requirement. The
  # guard covers every zero that would change recorded usage, plus zero-over-zero
  # observations that cannot safely prove current-cycle liveness. A coherent
  # anchored idle response keeps using the same-cycle sync; moving floating
  # resets require the sliding proof, while cached relative timing cannot keep
  # the row fresh. Resetless or out-of-order evidence never enters candidate
  # handling, which requires a future reset and strictly newer event time.
  defp unconfirmed_weekly_zero_observation?(
         %Evidence{
           source: "codex_usage_api",
           used_percent: %Decimal{},
           reset_at: %DateTime{},
           observed_at: %DateTime{}
         } = evidence,
         %Quota.AccountQuotaWindow{
           used_percent: %Decimal{} = existing_percent,
           observed_at: %DateTime{}
         } = existing,
         timestamp
       ) do
    account_weekly_evidence?(evidence) and
      zero_percent?(evidence.used_percent) and
      same_evidence_identity?(evidence, existing) and
      newer_observation?(evidence.observed_at, existing.observed_at) and
      (positive_percent?(existing_percent) or
         not same_cycle_sync_refresh?(evidence, existing, timestamp)) and
      not runtime_corroborated_weekly_restart?(evidence, existing, timestamp) and
      not (anchored_forward_weekly_cycle?(evidence, existing) and
             runtime_weekly_restart_corroborated?(evidence, existing, timestamp))
  end

  defp unconfirmed_weekly_zero_observation?(_evidence, _existing, _timestamp), do: false

  defp non_candidate_weekly_zero_observation?(
         %Evidence{
           source: "codex_usage_api",
           used_percent: %Decimal{},
           observed_at: %DateTime{}
         } = evidence,
         %Quota.AccountQuotaWindow{
           used_percent: %Decimal{},
           observed_at: %DateTime{}
         } = existing
       ) do
    account_weekly_evidence?(evidence) and
      zero_percent?(evidence.used_percent) and
      same_evidence_identity?(evidence, existing) and
      (not match?(%DateTime{}, evidence.reset_at) or
         not newer_observation?(evidence.observed_at, existing.observed_at))
  end

  defp non_candidate_weekly_zero_observation?(_evidence, _existing), do: false

  defp account_weekly_evidence?(evidence) do
    account_quota_identity?(evidence) and Map.get(evidence, :window_kind) == "secondary" and
      Map.get(evidence, :window_minutes) == 10_080
  end

  defp merge_attrs_by_decision(existing, attrs, evidence, timestamp) do
    case confirmed_snapshot_decision(evidence, existing, timestamp) do
      :incoming ->
        accepted_snapshot_attrs(existing, attrs, timestamp)

      :same_cycle ->
        existing
        |> same_cycle_snapshot_attrs(attrs, evidence, timestamp)
        |> PinnedCreditReset.record(existing, evidence, @usage_reset_reanchor_min_shift_seconds)

      {:candidate, metadata} ->
        candidate_snapshot_attrs(existing, metadata, timestamp)

      :existing ->
        rejected_snapshot_attrs(existing, evidence, timestamp)

      :continue ->
        merge_attrs_by_quality(existing, attrs, evidence, timestamp)
    end
  end

  defp merge_attrs_by_quality(existing, attrs, evidence, timestamp) do
    if incoming_explicit_reset_corrects_relative_existing?(evidence, existing, timestamp) do
      merge_explicit_reset_correction_attrs(existing, attrs, evidence, timestamp)
    else
      merge_attrs_by_remaining_quality(existing, attrs, evidence, timestamp)
    end
  end

  defp merge_attrs_by_remaining_quality(existing, attrs, evidence, timestamp) do
    cond do
      usage_reset_reanchor?(evidence, existing, timestamp) ->
        reanchor_attrs_by_shape(existing, attrs, evidence, timestamp)

      incoming_updates_usage_with_existing_reset?(evidence, existing, timestamp) ->
        merge_usage_with_existing_reset_attrs(existing, attrs, evidence, timestamp)

      incoming_updates_usage_with_existing_capacity?(evidence, existing) ->
        merge_ordinary_usage_capacity(existing, attrs, evidence, timestamp)

      incoming_relative_usage_extends_existing_reset?(evidence, existing, timestamp) ->
        merge_weak_usage_with_existing_reset_attrs(existing, attrs, timestamp)

      incoming_weak_usage_extends_existing_reset?(evidence, existing, timestamp) ->
        merge_weak_usage_with_existing_reset_attrs(existing, attrs, timestamp)

      incoming_refreshes_existing?(evidence, existing, timestamp) ->
        refresh_existing_attrs(existing, attrs, timestamp)

      true ->
        supersede_or_keep_attrs(existing, attrs, evidence, timestamp)
    end
  end

  defp supersede_or_keep_attrs(existing, attrs, evidence, timestamp) do
    if incoming_supersedes?(evidence, existing, timestamp) do
      put_timestamps(attrs, existing)
    else
      existing
      |> window_attrs()
      |> Map.put(:updated_at, timestamp)
    end
  end

  @spec confirmed_snapshot_decision(
          Evidence.t(),
          Quota.AccountQuotaWindow.t(),
          DateTime.t()
        ) :: :incoming | :same_cycle | :existing | :continue | {:candidate, map()}
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp confirmed_snapshot_decision(
         %Evidence{
           source: "codex_usage_api",
           source_precision: incoming_precision,
           reset_at: %DateTime{},
           used_percent: %Decimal{}
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           source_precision: existing_precision,
           reset_at: %DateTime{},
           used_percent: %Decimal{}
         } = existing,
         timestamp
       )
       when incoming_precision in ["observed", "authoritative"] and
              existing_precision in ["observed", "authoritative"] do
    cond do
      Evidence.identity_key(evidence) != Evidence.identity_key(existing) ->
        :continue

      not weak_capacity?(evidence) or not weak_capacity?(existing) ->
        :continue

      not newer_observation?(evidence.observed_at, existing.observed_at) ->
        :existing

      Evidence.current_freshness_state(evidence, timestamp) != "fresh" ->
        :existing

      same_cycle_reset?(evidence, existing) and
        relative_reset_timing_present?(evidence.metadata) and
        not weak_zero_percent_evidence?(evidence) and
          not stale_same_cycle_exhausted_snapshot?(evidence, existing, timestamp) ->
        if safe_lower_same_cycle_observation?(evidence, existing) do
          lower_snapshot_decision(evidence, existing, timestamp)
        else
          :same_cycle
        end

      Evidence.expired?(existing, timestamp) ->
        :incoming

      Evidence.current_freshness_state(existing, timestamp) != "fresh" and
          forward_reset_cycle?(evidence, existing) ->
        :incoming

      weak_zero_percent_evidence?(evidence) ->
        weak_zero_snapshot_decision(evidence, existing, timestamp)

      relative_reset_metadata?(evidence.metadata) and
          relative_reset_metadata?(existing.metadata) ->
        relative_snapshot_decision(evidence, existing)

      relative_reset_metadata?(evidence.metadata) ->
        if higher_used_percent?(evidence.used_percent, existing.used_percent),
          do: :continue,
          else: :existing

      forward_reset_cycle?(evidence, existing) ->
        :incoming

      stale_same_cycle_exhausted_snapshot?(evidence, existing, timestamp) and
          relative_reset_timing_present?(evidence.metadata) ->
        :existing

      stale_same_cycle_exhausted_snapshot?(evidence, existing, timestamp) ->
        lower_snapshot_decision(evidence, existing, timestamp)

      true ->
        compare_confirmed_snapshot(evidence, existing, timestamp)
    end
  end

  defp confirmed_snapshot_decision(
         %Evidence{source: "codex_usage_api", used_percent: %Decimal{}} = evidence,
         %Quota.AccountQuotaWindow{source: "codex_usage_api"} = existing,
         timestamp
       ) do
    same_confirmed_identity? = Evidence.identity_key(evidence) == Evidence.identity_key(existing)

    cond do
      not same_confirmed_identity? or not weak_capacity?(evidence) or not weak_capacity?(existing) ->
        :continue

      relative_reset_metadata?(evidence.metadata) and
          Evidence.current_freshness_state(existing, timestamp) != "fresh" ->
        :existing

      relative_reset_metadata?(evidence.metadata) ->
        :continue

      true ->
        :existing
    end
  end

  defp confirmed_snapshot_decision(_evidence, _existing, _timestamp), do: :continue

  defp safe_lower_same_cycle_observation?(
         %Evidence{used_percent: %Decimal{} = incoming_percent, metadata: metadata},
         %Quota.AccountQuotaWindow{used_percent: %Decimal{} = existing_percent}
       ) do
    Decimal.compare(incoming_percent, existing_percent) == :lt and
      provider_status_safe?(metadata)
  end

  @spec compare_confirmed_snapshot(
          Evidence.t(),
          Quota.AccountQuotaWindow.t(),
          DateTime.t()
        ) :: :incoming | {:candidate, map()}
  defp compare_confirmed_snapshot(
         %Evidence{used_percent: incoming_percent} = evidence,
         %Quota.AccountQuotaWindow{
           used_percent: existing_percent
         } = existing,
         timestamp
       ) do
    case compare_percent(incoming_percent, existing_percent) do
      comparison when comparison in [:gt, :eq] -> :incoming
      :lt -> lower_snapshot_decision(evidence, existing, timestamp)
    end
  end

  @spec lower_snapshot_decision(Evidence.t(), Quota.AccountQuotaWindow.t(), DateTime.t()) ::
          :incoming | {:candidate, map()}
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp lower_snapshot_decision(%Evidence{} = evidence, existing, timestamp) do
    case parse_candidate(existing.metadata || %{}) do
      {:ok, candidate} ->
        cond do
          not newer_observation?(evidence.observed_at, candidate.observed_at) ->
            {:candidate, existing.metadata || %{}}

          candidate_valid?(candidate, timestamp) and
            newer_observation?(candidate.observed_at, existing.observed_at) and
              candidate_equivalent?(candidate, evidence) ->
            :incoming

          true ->
            {:candidate, put_candidate(clear_candidate(existing.metadata || %{}), evidence)}
        end

      :none ->
        {:candidate, put_candidate(clear_candidate(existing.metadata || %{}), evidence)}
    end
  end

  defp compare_percent(%Decimal{} = left, %Decimal{} = right),
    do: Decimal.compare(Decimal.normalize(left), Decimal.normalize(right))

  defp newer_observation?(%DateTime{} = incoming, %DateTime{} = existing),
    do: DateTime.compare(incoming, existing) == :gt

  defp forward_reset_cycle?(
         %Evidence{window_kind: "primary", reset_at: %DateTime{} = incoming},
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing}
       ),
       do: DateTime.diff(incoming, existing, :second) > @usage_reset_forward_tolerance_seconds

  defp forward_reset_cycle?(_evidence, _existing), do: false

  # The provider can re-anchor a window's reset earlier than the canonical
  # snapshot mid-cycle (observed with the 2026-07 provider usage reset: the
  # free-plan monthly window jumped from ~19% used / reset in 27 days to 100%
  # used / reset in 11 days). The reset-rollback guard rightly rejects a
  # single such observation — an old cached decaying-window snapshot has the
  # same shape (higher percent, earlier reset) — but each rejected same-cycle
  # refresh keeps the canonical row fresh, so the guard alone deadlocks on
  # the stale values forever. Route the divergent complete usage pair through
  # the two-observation candidate confirmation instead: two consecutive
  # matching snapshots (equal percent, resets within seconds) re-anchor the
  # window; inconsistent or one-off observations keep being rejected. The
  # shift must exceed one hour so ordinary same-cycle countdown drift never
  # qualifies.
  defp usage_reset_reanchor?(
         %Evidence{
           source: "codex_usage_api",
           source_precision: precision,
           reset_at: %DateTime{} = incoming_reset,
           used_percent: %Decimal{}
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           reset_at: %DateTime{} = existing_reset,
           used_percent: %Decimal{}
         } = existing,
         timestamp
       )
       when precision in ["observed", "authoritative"] do
    same_evidence_identity?(evidence, existing) and
      newer_observation?(evidence.observed_at, existing.observed_at) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      DateTime.diff(existing_reset, incoming_reset, :second) >
        @usage_reset_reanchor_min_shift_seconds
  end

  defp usage_reset_reanchor?(_evidence, _existing, _timestamp), do: false

  # Credit-only incomplete snapshots (exhausted percent beside a positive
  # credit balance with no capacity — the degenerate free-plan shape) keep the
  # capacity-preserving credit flow for their values: the known capacity is
  # preserved and the percent is derived from the incoming credit balance.
  # Complete pairs take the plain candidate re-anchor instead.
  defp reanchor_attrs_by_shape(existing, attrs, evidence, timestamp) do
    if credit_only_incomplete_usage?(evidence) do
      credit_only_reanchor_attrs(existing, attrs, evidence, timestamp)
    else
      reanchor_snapshot_attrs(existing, attrs, evidence, timestamp)
    end
  end

  # The credit flow alone would keep the later stored reset forever
  # (`latest_reset_at`), freezing a reset the provider stopped asserting. Run
  # the capacity-preserving merge on every observation, and track the
  # divergent earlier reset as a candidate: two consecutive observations
  # carrying the same earlier reset (within seconds) adopt it, while the
  # percent stays credit-derived and the capacity stays preserved. The
  # standard candidate confirmation cannot be reused verbatim here because
  # the credit merge advances the canonical observed_at on every tick.
  defp credit_only_reanchor_attrs(existing, attrs, evidence, timestamp) do
    merged = merge_usage_with_existing_capacity_attrs(existing, attrs, evidence, timestamp)
    merged_metadata = Map.get(merged, :metadata) || %{}

    case parse_candidate(existing.metadata || %{}) do
      {:ok, candidate} ->
        if candidate_valid?(candidate, timestamp) and
             newer_observation?(evidence.observed_at, candidate.observed_at) and
             candidate_equivalent?(candidate, evidence) do
          merged
          |> Map.put(:reset_at, evidence.reset_at)
          |> Map.put(:metadata, clear_candidate(merged_metadata))
        else
          Map.put(merged, :metadata, put_candidate(clear_candidate(merged_metadata), evidence))
        end

      :none ->
        Map.put(merged, :metadata, put_candidate(clear_candidate(merged_metadata), evidence))
    end
  end

  defp reanchor_snapshot_attrs(existing, attrs, evidence, timestamp) do
    case lower_snapshot_decision(evidence, existing, timestamp) do
      :incoming ->
        put_timestamps(attrs, existing)

      {:candidate, metadata} ->
        existing
        |> window_attrs()
        |> Map.put(:metadata, metadata)
        |> Map.put(:updated_at, timestamp)
    end
  end

  defp credit_only_incomplete_usage?(evidence) do
    positive_credits?(evidence) and missing_active_limit?(evidence) and
      exhausted_by_used_percent?(evidence)
  end

  # The provider can restart the weekly cycle in place (observed as a
  # zero-usage snapshot whose reset anchors one window ahead of the restart
  # instant, stable across samples and paths). A genuine restart is
  # distinguishable from the idle-rolling usage artifact (zero percent with a
  # reset floating a full window ahead of every observation): the restarted
  # window's reset sits well inside the window duration. The anchor margin is
  # deliberately wide — a rolling value that a provider cache keeps serving
  # for minutes would otherwise drift inside the window and start looking
  # anchored — so only resets at least one hour inside the window qualify.
  # Even then the shape is only admitted into the two-observation candidate
  # confirmation flow (matching percent, resets within seconds); a single
  # observation never demotes the canonical weekly snapshot.
  defp anchored_forward_weekly_cycle?(
         %Evidence{
           window_minutes: 10_080,
           reset_at: %DateTime{} = incoming_reset,
           observed_at: %DateTime{} = observed_at
         },
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing_reset}
       ) do
    window_seconds = 10_080 * 60
    remaining_seconds = DateTime.diff(incoming_reset, observed_at, :second)

    DateTime.diff(incoming_reset, existing_reset, :second) >
      @usage_reset_forward_tolerance_seconds and
      remaining_seconds > 0 and
      remaining_seconds <= window_seconds - @weekly_restart_anchor_margin_seconds
  end

  defp anchored_forward_weekly_cycle?(_evidence, _existing), do: false

  # Two coherent samples of the same cached usage response are not enough to
  # zero out an exhausted weekly: the restart must also be corroborated by an
  # independent provider surface. Runtime evidence (response headers,
  # rate-limit events, rate-limit errors) comes from real dispatched traffic
  # rather than the usage endpoint, so a persisted runtime row proves the
  # provider asserted the new cycle on a second surface — but only when it
  # carries the same logical identity (key, scope, family, model, upstream
  # model, kind, minutes), is fresh and not from the future at the merge
  # timestamp, reports a non-exhausted percent compatible with a restart, and
  # its reset matches the claimed anchor. Stale, contradictory (100 percent),
  # or partial-identity runtime rows corroborate nothing. Without
  # corroboration the zero snapshot stays quarantined — which also fails
  # closed: while quota is genuinely exhausted, requests fail and no fresh
  # runtime weekly with the restarted reset can appear.
  defp runtime_weekly_restart_corroborated?(
         %Evidence{reset_at: %DateTime{} = anchored_reset} = evidence,
         %Quota.AccountQuotaWindow{upstream_identity_id: identity_id},
         %DateTime{} = timestamp
       )
       when is_binary(identity_id) do
    reset_floor = DateTime.add(anchored_reset, -@restart_corroboration_reset_tolerance_seconds)
    reset_ceiling = DateTime.add(anchored_reset, @restart_corroboration_reset_tolerance_seconds)
    observed_floor = DateTime.add(timestamp, -Evidence.freshness_ttl_seconds(), :second)
    # strictly non-future: a corroborating runtime row must have been observed
    # at or before the merge instant
    observed_ceiling = timestamp

    Repo.exists?(
      from window in Quota.AccountQuotaWindow,
        where: window.upstream_identity_id == ^identity_id,
        where: window.source in ^@runtime_quota_sources,
        where: window.quota_key == ^evidence.quota_key,
        where: fragment("COALESCE(?, 'account')", window.quota_scope) == ^evidence.quota_scope,
        where: fragment("COALESCE(?, 'account')", window.quota_family) == ^evidence.quota_family,
        where: fragment("COALESCE(lower(?), '')", window.model) == ^lower_string(evidence.model),
        where:
          fragment("COALESCE(lower(?), '')", window.upstream_model) ==
            ^lower_string(evidence.upstream_model),
        where: window.window_kind == ^evidence.window_kind,
        where: window.window_minutes == ^evidence.window_minutes,
        where: window.used_percent < 100,
        where: window.freshness_state == "fresh",
        where: window.observed_at >= ^observed_floor and window.observed_at <= ^observed_ceiling,
        where: window.reset_at >= ^reset_floor and window.reset_at <= ^reset_ceiling
    )
  end

  defp runtime_corroborated_weekly_restart?(
         %Evidence{used_percent: %Decimal{}, metadata: metadata} = evidence,
         %Quota.AccountQuotaWindow{used_percent: %Decimal{}} = existing,
         timestamp
       ) do
    runtime_restart_evidence_valid?(evidence, existing, metadata, timestamp) and
      runtime_weekly_restart_corroborated?(evidence, existing, timestamp)
  end

  defp runtime_corroborated_weekly_restart?(_evidence, _existing, _timestamp), do: false

  defp runtime_restart_evidence_valid?(evidence, existing, metadata, timestamp) do
    account_weekly_evidence?(evidence) and exhausted_by_used_percent?(existing) and
      zero_percent?(evidence.used_percent) and provider_status_safe?(metadata) and
      same_evidence_identity?(evidence, existing) and
      reset_times_equivalent?(evidence.reset_at, existing.reset_at) and
      newer_observation?(evidence.observed_at, existing.observed_at) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      RelativeLiveness.advances?(evidence, existing, timestamp)
  end

  defp runtime_corroborated_weekly_restart_attrs(existing, attrs, evidence, timestamp) do
    existing
    |> accepted_restart_snapshot_attrs(attrs, timestamp)
    |> RelativeLiveness.put_canonical_metadata(evidence, existing, timestamp)
    |> CycleConfirmation.confirm(evidence, timestamp)
  end

  defp stale_same_cycle_exhausted_snapshot?(evidence, existing, timestamp) do
    Evidence.current_freshness_state(existing, timestamp) != "fresh" and
      not exhausted_by_used_percent?(existing) and exhausted_by_used_percent?(evidence)
  end

  defp reset_times_equivalent?(%DateTime{} = left, %DateTime{} = right) do
    abs(DateTime.diff(left, right, :second)) <= @account_snapshot_reset_tolerance_seconds
  end

  defp reset_times_equivalent?(_left, _right), do: false

  # A same-cycle reset can drift earlier than the stored reset by countdown
  # rounding, fetch latency, or the provider interleaving two claims of the
  # same window whose resets differ by minutes. Any claim whose reset falls
  # within the window's own duration behind the stored reset still describes
  # the same running window, so its usage must be merged (fail-closed via
  # highest percent) instead of rejected. Anything later than the stored reset
  # beyond a few seconds is a new cycle handled by the forward paths.
  defp same_cycle_reset?(
         %Evidence{reset_at: %DateTime{} = incoming, window_minutes: window_minutes},
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing}
       ) do
    diff = DateTime.diff(incoming, existing, :second)

    diff <= @account_snapshot_reset_tolerance_seconds and
      diff >= -same_cycle_backward_tolerance_seconds(window_minutes)
  end

  defp same_cycle_backward_tolerance_seconds(window_minutes)
       when is_integer(window_minutes) and window_minutes > 0 do
    window_minutes * 60 + @usage_reset_forward_tolerance_seconds
  end

  defp accepted_snapshot_attrs(existing, attrs, timestamp) do
    metadata =
      existing.metadata
      |> Kernel.||(%{})
      |> Map.merge(Map.get(attrs, :metadata, %{}))
      |> clear_inherited_relative_reset_metadata(attrs)
      |> clear_inherited_reset_state(attrs)
      |> clear_candidate()

    attrs
    |> Map.put(
      :active_limit,
      preserved_active_limit(existing, Map.get(attrs, :active_limit), attrs)
    )
    |> Map.put(:credits, preserved_credits(existing, Map.get(attrs, :credits)))
    |> Map.put(:metadata, metadata)
    |> Map.put_new(:created_at, existing.created_at || timestamp)
    |> Map.put(:updated_at, timestamp)
  end

  defp accepted_restart_snapshot_attrs(existing, attrs, timestamp) do
    {active_limit, credits} = restart_capacity(attrs)

    existing
    |> accepted_snapshot_attrs(attrs, timestamp)
    |> Map.put(:active_limit, active_limit)
    |> Map.put(:credits, credits)
  end

  defp restart_capacity(%{active_limit: active_limit, credits: credits})
       when is_integer(active_limit) and active_limit > 0 and is_integer(credits) and credits >= 0 and
              credits <= active_limit,
       do: {active_limit, credits}

  defp restart_capacity(_attrs), do: {nil, nil}

  defp clear_inherited_reset_state(metadata, attrs) do
    incoming_metadata = Map.get(attrs, :metadata, %{})

    if Map.has_key?(incoming_metadata, "reset_state") do
      metadata
    else
      metadata
      |> Map.delete("reset_state")
      |> Map.delete("__quota_cycle_confirmation_v1")
    end
  end

  defp clear_inherited_relative_reset_metadata(metadata, attrs) do
    incoming_metadata = Map.get(attrs, :metadata, %{})

    if Map.get(attrs, :source_precision) in ["observed", "authoritative"] and
         match?(%DateTime{}, Map.get(attrs, :reset_at)) and
         not relative_reset_timing_present?(incoming_metadata) do
      Map.delete(metadata, "reset_after_seconds")
    else
      metadata
    end
  end

  defp same_cycle_snapshot_attrs(existing, attrs, evidence, timestamp) do
    existing
    |> accepted_snapshot_attrs(attrs, timestamp)
    |> Map.put(:reset_at, existing.reset_at)
    |> Map.put(:used_percent, highest_used_percent(existing.used_percent, evidence.used_percent))
    |> pinned_reset_countdown_metadata(existing, evidence)
  end

  # The canonical reset stays pinned, so the merged metadata must not adopt the
  # incoming claim's relative countdown verbatim: it was measured against the
  # incoming reset, which may be the rejected one and would misdescribe the
  # pinned reset. The countdown is measured again against the pinned reset
  # from the incoming claim's own provider observation (`reset_at -
  # reset_after_seconds`), which is exact when the two resets are equal.
  # Copying the stored countdown instead kept the first countdown of a cycle
  # for the whole window, since every same-reset poll is pinned (findings#206
  # row 206-555). A claim without a countdown, or without a reset to measure
  # it from, keeps the stored one.
  defp pinned_reset_countdown_metadata(merged_attrs, existing, %Evidence{} = evidence) do
    with %DateTime{} = pinned_reset_at <- existing.reset_at,
         {:ok, provider_at} <- RelativeLiveness.provider_observed_at(evidence) do
      countdown = max(DateTime.diff(pinned_reset_at, provider_at, :second), 0)
      Map.update(merged_attrs, :metadata, %{"reset_after_seconds" => countdown}, &Map.put(&1, "reset_after_seconds", countdown))
    else
      _no_countdown -> preserve_existing_relative_reset_metadata(merged_attrs, existing)
    end
  end

  defp preserve_existing_relative_reset_metadata(merged_attrs, existing) do
    existing_metadata = existing.metadata || %{}

    Map.update(merged_attrs, :metadata, existing_metadata, fn metadata ->
      case Map.fetch(existing_metadata, "reset_after_seconds") do
        {:ok, existing_reset_after} ->
          Map.put(metadata, "reset_after_seconds", existing_reset_after)

        :error ->
          Map.delete(metadata, "reset_after_seconds")
      end
    end)
  end

  defp candidate_snapshot_attrs(existing, metadata, timestamp) do
    existing
    |> window_attrs()
    |> Map.put(:metadata, metadata)
    |> Map.put(:updated_at, timestamp)
  end

  defp rejected_snapshot_without_sync_attrs(existing, timestamp) do
    existing
    |> window_attrs()
    |> Map.put(:metadata, clear_invalid_candidate(existing.metadata || %{}, timestamp))
    |> Map.put(:updated_at, timestamp)
  end

  defp rejected_snapshot_attrs(existing, evidence, timestamp) do
    existing
    |> window_attrs()
    |> Map.put(:metadata, clear_invalid_candidate(existing.metadata || %{}, timestamp))
    |> Map.put(:updated_at, timestamp)
    |> maybe_refresh_same_cycle_sync(existing, evidence, timestamp)
  end

  # Rejected or candidate same-cycle snapshots must still advance the sync
  # bookkeeping: the provider re-confirmed the current window even when the
  # canonical values win. Without this, rejected refreshes leave the row
  # permanently stale within a cycle, quota admission fails closed, and the
  # whole instance deadlocks into 503s until the next real reset.
  defp maybe_refresh_same_cycle_sync(merged_attrs, existing, evidence, timestamp) do
    if same_cycle_sync_refresh?(evidence, existing, timestamp) do
      merged_attrs
      |> Map.put(:observed_at, evidence.observed_at)
      |> Map.put(:last_sync_at, evidence.observed_at)
      |> Map.put(:freshness_state, "fresh")
      |> put_relative_liveness_metadata(evidence, timestamp)
    else
      merged_attrs
    end
  end

  # Value merging deliberately accepts broad backward reset drift to remain
  # fail-closed across provider surfaces. Account-weekly zero freshness uses a
  # stronger, latency-independent proof: reset_at - reset_after_seconds is the
  # provider's own observation instant. A live response advances it regardless
  # of local probe/enrichment duration; replaying a fixed body does not. Other
  # quota shapes retain the broad same-cycle sync semantics.
  defp same_cycle_sync_refresh?(
         %Evidence{
           source_precision: incoming_precision,
           observed_at: %DateTime{},
           reset_at: %DateTime{}
         } = evidence,
         %Quota.AccountQuotaWindow{observed_at: %DateTime{}, reset_at: %DateTime{}} = existing,
         timestamp
       )
       when incoming_precision in ["observed", "authoritative"] do
    newer_observation?(evidence.observed_at, existing.observed_at) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      not Evidence.expired?(existing, timestamp) and
      same_cycle_reset?(evidence, existing) and
      relative_reset_observation_consistent?(evidence, existing, timestamp)
  end

  defp same_cycle_sync_refresh?(_evidence, _existing, _timestamp), do: false

  defp relative_reset_observation_consistent?(
         %Evidence{} = evidence,
         %Quota.AccountQuotaWindow{} = existing,
         timestamp
       ) do
    if account_weekly_zero_observation?(evidence) do
      RelativeLiveness.advances?(evidence, existing, timestamp)
    else
      true
    end
  end

  defp put_relative_liveness_metadata(attrs, evidence, timestamp) do
    if account_weekly_zero_observation?(evidence) do
      RelativeLiveness.put_metadata(attrs, evidence, timestamp)
    else
      attrs
    end
  end

  defp account_weekly_zero_observation?(%Evidence{used_percent: %Decimal{} = used_percent} = evidence) do
    account_weekly_evidence?(evidence) and zero_percent?(used_percent)
  end

  defp equivalent_account_anchor_maintenance?(
         %Evidence{used_percent: %Decimal{} = incoming_percent} = evidence,
         %Quota.AccountQuotaWindow{used_percent: %Decimal{} = existing_percent} = existing,
         timestamp
       ) do
    reset_shift = reset_shift_seconds(evidence, existing)

    account_weekly_evidence?(evidence) and zero_percent?(incoming_percent) and
      zero_percent?(existing_percent) and
      Evidence.identity_key(evidence) == Evidence.identity_key(existing) and
      reset_shift > @account_snapshot_reset_tolerance_seconds and
      reset_shift <= @equivalent_anchor_max_shift_seconds and
      newer_observation?(evidence.observed_at, existing.observed_at) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      RelativeLiveness.advances?(evidence, existing, timestamp)
  end

  defp equivalent_account_anchor_maintenance?(_evidence, _existing, _timestamp), do: false

  defp equivalent_account_anchor_attrs(existing, attrs, evidence, timestamp) do
    log_cycle_decision(
      :same_cycle_refreshed,
      "equivalent_live_anchor",
      existing,
      evidence,
      existing.metadata || %{}
    )

    metadata =
      existing.metadata
      |> Kernel.||(%{})
      |> Map.merge(Map.get(attrs, :metadata, %{}))
      |> clear_candidate()

    existing
    |> window_attrs()
    |> Map.put(:reset_at, evidence.reset_at)
    |> Map.put(:observed_at, evidence.observed_at)
    |> Map.put(:last_sync_at, evidence.observed_at)
    |> Map.put(:freshness_state, "fresh")
    |> Map.put(:metadata, metadata)
    |> Map.put(:updated_at, timestamp)
    |> RelativeLiveness.put_canonical_metadata(evidence, existing, timestamp)
    |> CycleConfirmation.maintain(existing, evidence, timestamp)
  end

  defp reset_shift_seconds(
         %Evidence{reset_at: %DateTime{} = incoming_reset},
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing_reset}
       ),
       do: DateTime.diff(incoming_reset, existing_reset, :second)

  defp reset_shift_seconds(_evidence, _existing), do: 0

  defp clear_provider_candidates_after_runtime(
         {:ok, window},
         %Evidence{source: source} = evidence,
         existing,
         identity_id,
         reset_context
       )
       when source in @runtime_quota_sources do
    ordinary_pressure? = runtime_pressure_accepted?(window, existing)

    if ordinary_pressure? or AppliedResetProgress.check_runtime?(reset_context, evidence) do
      clear_matching_provider_candidates(evidence, identity_id, ordinary_pressure?)
    end

    {:ok, window}
  end

  defp clear_provider_candidates_after_runtime(result, _evidence, _existing, _identity_id, _reset_context),
    do: result

  defp clear_matching_provider_candidates(evidence, identity_id, ordinary_pressure?) do
    {scope, family, model, upstream_model, quota_key, kind, minutes} =
      Evidence.logical_window_key(evidence)

    quota_keys = provider_candidate_quota_keys(quota_key)

    provider_rows =
      Repo.all(
        from provider in Quota.AccountQuotaWindow,
          where: provider.upstream_identity_id == ^identity_id,
          where: provider.source == "codex_usage_api",
          where: provider.quota_scope == ^scope,
          where: provider.quota_family == ^family,
          where: fragment("COALESCE(lower(?), '')", provider.model) == ^lower_string(model),
          where:
            fragment("COALESCE(lower(?), '')", provider.upstream_model) ==
              ^lower_string(upstream_model),
          where: provider.quota_key in ^quota_keys,
          where: provider.window_kind == ^kind,
          where: provider.window_minutes == ^minutes
      )

    Enum.each(provider_rows, fn provider ->
      metadata = provider.metadata || %{}

      cleared_metadata =
        case AppliedResetProgress.runtime_action(metadata, evidence) do
          :keep -> metadata
          :clear -> metadata |> AppliedResetProgress.clear() |> clear_candidate()
          :ordinary when ordinary_pressure? -> maybe_clear_runtime_compatible_candidate(metadata, evidence)
          :ordinary -> metadata
        end

      if cleared_metadata != provider.metadata do
        provider
        |> Ecto.Changeset.change(metadata: cleared_metadata, updated_at: now())
        |> Repo.update!()
      end
    end)

    :ok
  end

  defp provider_candidate_quota_keys("codex_spark"), do: @spark_quota_keys
  defp provider_candidate_quota_keys(quota_key), do: [quota_key]

  defp maybe_clear_runtime_compatible_candidate(metadata, evidence) do
    case parse_candidate(metadata) do
      {:ok, candidate} ->
        if runtime_compatible_with_candidate?(evidence, candidate) and
             runtime_not_older_than_candidate?(evidence, candidate) and
             not runtime_preserves_weekly_zero_candidate?(metadata, evidence, candidate) do
          clear_candidate(metadata)
        else
          metadata
        end

      :none ->
        clear_candidate(metadata)
    end
  end

  # A matching runtime zero supports the pending provider reset; it must not
  # erase the provider's observation span. Positive or denying runtime evidence
  # still invalidates it. Only subsequent Usage API observations can accept it.
  defp runtime_preserves_weekly_zero_candidate?(%{"credential_epoch" => epoch} = metadata, %Evidence{quota_key: "account", quota_scope: "account", quota_family: "account", window_kind: "secondary", window_minutes: 10_080, model: nil, upstream_model: nil, metadata: runtime_metadata} = evidence, candidate)
       when is_integer(epoch) and epoch > 0 and is_map(runtime_metadata) do
    Map.get(runtime_metadata, "credential_epoch", epoch) == epoch and zero_candidate?(candidate) and
      zero_percent?(evidence.used_percent) and candidate_provider_status_safe?(metadata) and
      runtime_zero_not_denied?(evidence, runtime_metadata) and
      candidate_valid?(candidate, evidence.observed_at) and
      abs(DateTime.diff(evidence.reset_at, candidate.reset_at, :second)) <= @restart_corroboration_reset_tolerance_seconds
  end

  defp runtime_preserves_weekly_zero_candidate?(_metadata, _evidence, _candidate), do: false

  defp runtime_zero_not_denied?(evidence, metadata) do
    evidence.source != "codex_rate_limit_error" and is_nil(metadata["rate_limit_reached_type"]) and
      is_nil(metadata["rate_limit_error_code"]) and metadata["rate_limit_allowed"] != false and
      metadata["rate_limit_reached"] != true
  end

  defp runtime_compatible_with_candidate?(
         %Evidence{reset_at: %DateTime{} = runtime_reset},
         %{reset_at: %DateTime{} = candidate_reset}
       ) do
    DateTime.diff(runtime_reset, candidate_reset, :second) >=
      -@restart_corroboration_reset_tolerance_seconds
  end

  defp runtime_compatible_with_candidate?(_evidence, _candidate), do: false

  defp runtime_not_older_than_candidate?(
         %Evidence{observed_at: %DateTime{} = runtime_observed_at},
         %{observed_at: %DateTime{} = candidate_observed_at}
       ),
       do: DateTime.compare(runtime_observed_at, candidate_observed_at) != :lt

  defp runtime_pressure_accepted?(window, %Quota.AccountQuotaWindow{id: nil}),
    do: not is_nil(window.id)

  defp runtime_pressure_accepted?(window, existing) do
    higher_used_percent?(window.used_percent, existing.used_percent) or
      later_reset?(window.reset_at, existing.reset_at) or
      window.source != existing.source
  end

  defp later_reset?(%DateTime{} = incoming, %DateTime{} = existing),
    do: DateTime.compare(incoming, existing) == :gt

  defp later_reset?(_incoming, _existing), do: false

  defp clear_invalid_candidate(metadata, timestamp) do
    case parse_candidate(metadata) do
      {:ok, candidate} ->
        if candidate_valid?(candidate, timestamp), do: metadata, else: clear_candidate(metadata)

      :none ->
        clear_candidate(metadata)
    end
  end

  defp incoming_supersedes?(
         %Evidence{} = evidence,
         %Quota.AccountQuotaWindow{} = existing,
         timestamp
       ) do
    if runtime_percent_rollback?(evidence, existing, timestamp) do
      false
    else
      case zero_percent_only_merge_decision(evidence, existing, timestamp) do
        {:ok, decision} ->
          decision

        :continue ->
          quality_supersedes?(evidence, existing, timestamp)
      end
    end
  end

  defp zero_percent_only_merge_decision(%Evidence{} = evidence, existing, timestamp) do
    cond do
      stronger_quota_information?(evidence) and weak_zero_percent_evidence?(existing) and
          not reset_bearing_rollback?(evidence, existing, timestamp) ->
        {:ok, same_evidence_identity?(evidence, existing)}

      weak_zero_percent_evidence?(evidence) and
          stronger_current_quota_information?(existing, timestamp) ->
        {:ok, false}

      true ->
        :continue
    end
  end

  defp runtime_percent_rollback?(
         %Evidence{source: source, used_percent: %Decimal{} = incoming_percent} = evidence,
         %Quota.AccountQuotaWindow{
           source: existing_source,
           used_percent: %Decimal{} = existing_percent
         } =
           existing,
         timestamp
       )
       when source in @runtime_quota_sources and
              existing_source in ["codex_usage_api" | @runtime_quota_sources] do
    rollback_guarded_quota_identity?(evidence) and same_evidence_identity?(evidence, existing) and
      weak_capacity?(evidence) and stronger_current_quota_information?(existing, timestamp) and
      Decimal.compare(incoming_percent, existing_percent) != :gt and
      not exhausted_by_used_percent?(evidence) and
      not confirmed_provider_cycle_matches?(evidence, existing, timestamp)
  end

  defp runtime_percent_rollback?(_evidence, _existing, _timestamp), do: false

  defp confirmed_provider_cycle_matches?(
         %Evidence{reset_at: %DateTime{}} = evidence,
         %Quota.AccountQuotaWindow{upstream_identity_id: identity_id},
         timestamp
       )
       when is_binary(identity_id) do
    Repo.all(
      from provider in Quota.AccountQuotaWindow,
        where: provider.upstream_identity_id == ^identity_id,
        where: provider.source == "codex_usage_api"
    )
    |> Enum.any?(fn provider ->
      same_evidence_identity?(evidence, provider) and
        reset_times_equivalent?(evidence.reset_at, provider.reset_at) and
        CycleConfirmation.selector_valid?(provider, timestamp)
    end)
  end

  defp confirmed_provider_cycle_matches?(_evidence, _existing, _timestamp), do: false

  defp incoming_weak_usage_extends_existing_reset?(
         %Evidence{source: "codex_usage_api", reset_at: %DateTime{} = incoming_reset} =
           evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           reset_at: %DateTime{} = existing_reset
         } = existing,
         timestamp
       ) do
    rollback_guarded_quota_identity?(evidence) and same_evidence_identity?(evidence, existing) and
      weak_capacity?(evidence) and stronger_current_quota_information?(existing, timestamp) and
      DateTime.diff(incoming_reset, existing_reset, :second) >
        @usage_reset_forward_tolerance_seconds
  end

  defp incoming_weak_usage_extends_existing_reset?(_evidence, _existing, _timestamp),
    do: false

  defp incoming_relative_usage_extends_existing_reset?(
         %Evidence{source: "codex_usage_api", reset_at: %DateTime{} = incoming_reset} =
           evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           reset_at: %DateTime{} = existing_reset
         } = existing,
         timestamp
       ) do
    rollback_guarded_quota_identity?(evidence) and same_evidence_identity?(evidence, existing) and
      weak_capacity?(evidence) and relative_reset_metadata?(evidence.metadata) and
      Evidence.current_freshness_state(existing, timestamp) == "fresh" and
      DateTime.diff(incoming_reset, existing_reset, :second) >
        @relative_reset_refresh_tolerance_seconds
  end

  defp incoming_relative_usage_extends_existing_reset?(_evidence, _existing, _timestamp),
    do: false

  defp quality_supersedes?(
         %Evidence{} = evidence,
         %Quota.AccountQuotaWindow{} = existing,
         timestamp
       ) do
    incoming_quality = quality_key(evidence, timestamp)
    existing_quality = quality_key(existing, timestamp)

    higher_precedence_rate_limit_event_supersedes?(evidence, existing) or
      (not reset_bearing_rollback?(evidence, existing, timestamp) and
         (resetless_weekly_rate_limit_supersedes?(evidence, existing) ||
            incoming_quality >= existing_quality))
  end

  defp higher_precedence_rate_limit_event_supersedes?(
         %Evidence{source: "codex_rate_limit_event", reset_at: %DateTime{}} = evidence,
         %Quota.AccountQuotaWindow{} = existing
       ) do
    same_evidence_identity?(evidence, existing) and
      merge_precedence(evidence) > merge_precedence(existing)
  end

  defp higher_precedence_rate_limit_event_supersedes?(_evidence, _existing), do: false

  defp reset_bearing_rollback?(
         %Evidence{reset_at: %DateTime{} = reset_at} = evidence,
         %Quota.AccountQuotaWindow{reset_at: %DateTime{} = existing_reset_at} = existing,
         timestamp
       ) do
    same_evidence_identity?(evidence, existing) and
      Evidence.current_freshness_state(existing, timestamp) == "fresh" and
      DateTime.compare(reset_at, existing_reset_at) == :lt and
      not same_source_weak_zero_to_stronger_evidence?(evidence, existing) and
      not explicit_reset_corrects_relative_existing?(evidence, existing)
  end

  defp reset_bearing_rollback?(_evidence, _existing, _timestamp), do: false

  defp explicit_reset_corrects_relative_existing?(
         %Evidence{source_precision: precision},
         %Quota.AccountQuotaWindow{metadata: metadata}
       )
       when precision in ["observed", "authoritative"] do
    relative_reset_metadata?(metadata)
  end

  defp explicit_reset_corrects_relative_existing?(_evidence, _existing), do: false

  defp relative_reset_metadata?(%{} = metadata),
    do:
      Map.get(metadata, "reset_at_source") != "explicit" and
        Map.get(metadata, :reset_at_source) != "explicit" and
        not is_nil(Map.get(metadata, "reset_after_seconds") || Map.get(metadata, :reset_after_seconds))

  defp relative_reset_metadata?(_metadata), do: false

  defp relative_reset_timing_present?(%{} = metadata),
    do:
      Map.has_key?(metadata, "reset_after_seconds") or
        Map.has_key?(metadata, :reset_after_seconds)

  defp same_source_weak_zero_to_stronger_evidence?(
         %Evidence{} = evidence,
         %Quota.AccountQuotaWindow{} = existing
       ) do
    evidence.source == existing.source and weak_zero_percent_evidence?(existing) and
      stronger_quota_information?(evidence)
  end

  defp resetless_weekly_rate_limit_supersedes?(
         %Evidence{
           source: "codex_rate_limit_event",
           window_minutes: 10_080,
           observed_at: %DateTime{} = observed_at
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_rate_limit_event",
           window_minutes: 10_080,
           observed_at: %DateTime{} = existing_observed_at
         } = existing
       ) do
    not Evidence.reset_bearing?(evidence) and
      DateTime.compare(observed_at, existing_observed_at) != :lt and
      same_evidence_identity?(evidence, existing)
  end

  defp resetless_weekly_rate_limit_supersedes?(_evidence, _existing), do: false

  defp same_evidence_identity?(%Evidence{} = evidence, %Quota.AccountQuotaWindow{} = existing) do
    Evidence.logical_window_key(evidence) == Evidence.logical_window_key(existing)
  end

  defp same_model_weekly_identity?(%Evidence{} = evidence, %Quota.AccountQuotaWindow{} = existing) do
    same_evidence_identity?(evidence, existing) or spark_alias_identity?(evidence, existing)
  end

  defp spark_alias_identity?(
         %Evidence{quota_key: "codex_spark"} = evidence,
         %Quota.AccountQuotaWindow{quota_key: existing_quota_key} = existing
       )
       when existing_quota_key in @historical_spark_quota_keys do
    evidence.quota_scope == existing.quota_scope and
      evidence.quota_family == existing.quota_family and
      lower_string(evidence.model) == lower_string(existing.model) and
      lower_string(evidence.upstream_model) == lower_string(existing.upstream_model) and
      evidence.window_kind == existing.window_kind and
      evidence.window_minutes == existing.window_minutes and
      evidence.source == existing.source and
      alias_raw_identity_matches?(existing, evidence)
  end

  defp spark_alias_identity?(_evidence, _existing), do: false

  defp canonical_decimal_string(%Decimal{} = value),
    do: value |> Decimal.normalize() |> Decimal.to_string(:normal)

  defp parse_decimal(value) when is_binary(value) do
    case Decimal.parse(value) do
      {%Decimal{} = decimal, ""} -> if valid_percent?(decimal), do: {:ok, decimal}, else: :error
      _invalid -> :error
    end
  end

  defp parse_decimal(_value), do: :error

  defp valid_percent?(%Decimal{} = value) do
    not Decimal.nan?(value) and not Decimal.inf?(value) and
      Decimal.compare(value, Decimal.new(0)) != :lt and
      Decimal.compare(value, Decimal.new(100)) != :gt
  end

  defp valid_percent?(_value), do: false

  defp parse_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, 0} -> {:ok, datetime}
      _invalid -> :error
    end
  end

  defp parse_datetime(_value), do: :error

  defp optional_string(value) when is_binary(value), do: String.trim(value)
  defp optional_string(_value), do: ""

  defp rollback_guarded_quota_identity?(%{quota_key: "account", quota_scope: "account"}),
    do: true

  defp rollback_guarded_quota_identity?(%{quota_scope: scope})
       when scope in ["model", "upstream_model"],
       do: true

  defp rollback_guarded_quota_identity?(_evidence_or_window), do: false

  defp account_quota_identity?(%{quota_key: "account", quota_scope: "account"}), do: true
  defp account_quota_identity?(_evidence_or_window), do: false

  defp weak_zero_snapshot_decision(evidence, existing, timestamp) do
    cond do
      account_quota_identity?(evidence) and anchored_forward_weekly_cycle?(evidence, existing) and
          runtime_weekly_restart_corroborated?(evidence, existing, timestamp) ->
        lower_snapshot_decision(evidence, existing, timestamp)

      bounded_safe_primary_zero_refresh?(evidence, existing, timestamp) ->
        :same_cycle

      account_quota_identity?(evidence) ->
        :existing

      evidence.quota_scope in ["model", "upstream_model"] ->
        :continue

      true ->
        compare_confirmed_snapshot(evidence, existing, timestamp)
    end
  end

  # Provider usage can correct an idle primary window's reset by a few minutes
  # while continuing to report zero percent and no absolute capacity. Keeping
  # the older values is correct, but freezing their observation time is not:
  # after the freshness TTL routing rejects an account the provider just
  # reaffirmed. Refresh only the same permitted zero window and keep its
  # canonical reset pinned; a real later cycle still takes the normal forward
  # reset path once the current reset expires.
  defp bounded_safe_primary_zero_refresh?(
         %Evidence{
           source: "codex_usage_api",
           quota_scope: "account",
           window_kind: "primary",
           used_percent: %Decimal{} = incoming_percent,
           reset_at: %DateTime{} = incoming_reset,
           observed_at: %DateTime{} = incoming_observed,
           metadata: metadata
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           quota_scope: "account",
           window_kind: "primary",
           used_percent: %Decimal{} = existing_percent,
           reset_at: %DateTime{} = existing_reset,
           observed_at: %DateTime{} = existing_observed
         } = existing,
         timestamp
       ) do
    reset_shift = DateTime.diff(incoming_reset, existing_reset, :second)

    same_evidence_identity?(evidence, existing) and zero_percent?(incoming_percent) and
      zero_percent?(existing_percent) and provider_status_safe?(metadata) and
      newer_observation?(incoming_observed, existing_observed) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      not Evidence.expired?(existing, timestamp) and
      safe_primary_zero_reset_shift?(evidence, reset_shift)
  end

  defp bounded_safe_primary_zero_refresh?(_evidence, _existing, _timestamp), do: false

  defp safe_primary_zero_reset_shift?(evidence, reset_shift) do
    reset_shift > @account_snapshot_reset_tolerance_seconds and
      (reset_shift <= @usage_reset_forward_tolerance_seconds or
         full_window_idle_primary?(evidence))
  end

  # An unused 5h window may roll with every provider observation. Its reset
  # stays one full window ahead of that observation, even after cumulative
  # drift exceeds the small correction bound. Keep the canonical reset pinned
  # while refreshing only the explicitly permitted zero-over-zero evidence.
  defp full_window_idle_primary?(%Evidence{
         window_minutes: 300,
         reset_at: %DateTime{} = reset_at,
         observed_at: %DateTime{} = observed_at,
         metadata: %{"reset_after_seconds" => 18_000}
       }) do
    abs(DateTime.diff(reset_at, observed_at, :second) - 18_000) <=
      @account_snapshot_reset_tolerance_seconds
  end

  defp full_window_idle_primary?(_evidence), do: false

  defp explicit_zero_capacity_upgrade?(
         %Evidence{
           source: "codex_usage_api",
           active_limit: 0,
           credits: 0,
           observed_at: %DateTime{} = observed_at
         } = evidence,
         %Quota.AccountQuotaWindow{
           source: "codex_usage_api",
           active_limit: existing_active_limit,
           credits: existing_credits,
           observed_at: %DateTime{} = existing_observed_at
         } = existing,
         timestamp
       ) do
    account_weekly_zero_observation?(evidence) and same_evidence_identity?(evidence, existing) and
      existing_active_limit in [nil, 0] and existing_credits in [nil, 0] and
      (is_nil(existing_active_limit) or is_nil(existing_credits)) and
      newer_observation?(observed_at, existing_observed_at) and
      same_cycle_sync_refresh?(evidence, existing, timestamp)
  end

  defp explicit_zero_capacity_upgrade?(_evidence, _existing, _timestamp), do: false

  defp relative_snapshot_decision(evidence, existing) do
    if account_quota_identity?(evidence) do
      if later_reset?(evidence.reset_at, existing.reset_at), do: :incoming, else: :existing
    else
      :continue
    end
  end

  defp incoming_refreshes_existing?(
         %Evidence{source: "codex_usage_api"} = evidence,
         %Quota.AccountQuotaWindow{source: "codex_usage_api"} = existing,
         timestamp
       ) do
    same_evidence_identity?(evidence, existing) and weak_zero_percent_evidence?(evidence) and
      stronger_current_quota_information?(existing, timestamp) and
      not exhausted_by_used_percent?(existing)
  end

  defp incoming_refreshes_existing?(
         %Evidence{source: source, used_percent: %Decimal{} = incoming_percent} = evidence,
         %Quota.AccountQuotaWindow{
           source: existing_source,
           used_percent: %Decimal{} = existing_percent
         } = existing,
         timestamp
       )
       when source in @runtime_quota_sources and
              existing_source in ["codex_usage_api" | @runtime_quota_sources] do
    rollback_guarded_quota_identity?(evidence) and same_evidence_identity?(evidence, existing) and
      weak_capacity?(evidence) and stronger_current_quota_information?(existing, timestamp) and
      Decimal.compare(incoming_percent, existing_percent) == :eq and
      not exhausted_by_used_percent?(evidence)
  end

  defp incoming_refreshes_existing?(_evidence, _existing, _timestamp), do: false

  defp incoming_updates_usage_with_existing_capacity?(
         %Evidence{used_percent: %Decimal{} = used_percent} = evidence,
         %Quota.AccountQuotaWindow{} = existing
       ) do
    same_evidence_identity?(evidence, existing) and positive_percent?(used_percent) and
      (missing_active_limit?(evidence) or codex_usage_account_evidence?(evidence)) and
      active_limit_bearing?(existing) and
      (weak_capacity?(evidence) or positive_credits?(evidence))
  end

  defp incoming_updates_usage_with_existing_capacity?(_evidence, _existing), do: false

  defp incoming_explicit_reset_corrects_relative_existing?(
         %Evidence{reset_at: %DateTime{}, observed_at: %DateTime{} = observed_at} = evidence,
         %Quota.AccountQuotaWindow{observed_at: %DateTime{} = existing_observed_at} = existing,
         timestamp
       ) do
    same_evidence_identity?(evidence, existing) and
      explicit_reset_corrects_relative_existing?(evidence, existing) and
      not relative_reset_metadata?(evidence.metadata) and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      DateTime.compare(observed_at, existing_observed_at) == :gt
  end

  defp incoming_explicit_reset_corrects_relative_existing?(
         _evidence,
         _existing,
         _timestamp
       ),
       do: false

  defp incoming_updates_usage_with_existing_reset?(
         %Evidence{
           source_precision: source_precision,
           used_percent: %Decimal{}
         } = evidence,
         %Quota.AccountQuotaWindow{
           reset_at: %DateTime{},
           source_precision: existing_precision,
           used_percent: %Decimal{}
         } = existing,
         timestamp
       )
       when source_precision in ["inferred", "observed", "authoritative"] and
              existing_precision in ["observed", "authoritative"] do
    same_evidence_identity?(evidence, existing) and
      Evidence.current_freshness_state(existing, timestamp) == "fresh" and
      Evidence.current_freshness_state(evidence, timestamp) == "fresh" and
      (source_precision == "inferred" or relative_reset_metadata?(evidence.metadata))
  end

  defp incoming_updates_usage_with_existing_reset?(_evidence, _existing, _timestamp),
    do: false

  defp merge_explicit_reset_correction_attrs(
         %Quota.AccountQuotaWindow{} = existing,
         attrs,
         %Evidence{} = evidence,
         timestamp
       ) do
    active_limit = canonical_active_limit(existing, Map.get(attrs, :active_limit), evidence)
    credits = usage_credits(existing, evidence, active_limit, Map.get(attrs, :credits))

    existing
    |> accepted_snapshot_attrs(attrs, timestamp)
    |> Map.put(:active_limit, active_limit)
    |> Map.put(:credits, credits)
  end

  defp merge_ordinary_usage_capacity(existing, attrs, evidence, timestamp) do
    if PinnedCreditReset.older_than_pin?(attrs, existing) do
      window_attrs(existing)
    else
      existing
      |> merge_usage_with_existing_capacity_attrs(attrs, evidence, timestamp)
      |> PinnedCreditReset.record(existing, evidence, @usage_reset_reanchor_min_shift_seconds)
    end
  end

  defp merge_usage_with_existing_capacity_attrs(
         %Quota.AccountQuotaWindow{} = existing,
         attrs,
         %Evidence{} = evidence,
         timestamp
       ) do
    active_limit = preserved_active_limit(existing, Map.get(attrs, :active_limit), evidence)
    credits = usage_credits(existing, evidence, active_limit, Map.get(attrs, :credits))

    attrs
    |> Map.put(:active_limit, active_limit)
    |> Map.put(:credits, credits)
    |> Map.put(:reset_at, latest_reset_at(existing.reset_at, Map.get(attrs, :reset_at)))
    |> Map.put_new(:created_at, existing.created_at || timestamp)
    |> Map.put(:updated_at, timestamp)
  end

  defp merge_usage_with_existing_reset_attrs(
         %Quota.AccountQuotaWindow{} = existing,
         attrs,
         %Evidence{} = evidence,
         timestamp
       ) do
    active_limit = canonical_active_limit(existing, Map.get(attrs, :active_limit), evidence)
    credits = usage_credits(existing, evidence, active_limit, Map.get(attrs, :credits))

    existing
    |> window_attrs()
    |> Map.merge(%{
      active_limit: active_limit,
      credits: credits,
      used_percent: highest_used_percent(existing.used_percent, Map.get(attrs, :used_percent)),
      last_sync_at: latest_datetime(existing.last_sync_at, Map.get(attrs, :last_sync_at)),
      observed_at: latest_datetime(existing.observed_at, Map.get(attrs, :observed_at)),
      freshness_state: Map.get(attrs, :freshness_state, existing.freshness_state),
      metadata: Map.merge(existing.metadata || %{}, Map.get(attrs, :metadata, %{})),
      updated_at: timestamp
    })
    |> newer_pinned_reset_countdown_metadata(existing, evidence)
  end

  # This merge keeps the existing reset for a relative claim but, unlike the
  # same-cycle merge, does not require the claim to be newer than the row: an
  # older claim's countdown would move the stored one back in time, so only a
  # claim observed after the row measures it again against the kept reset.
  # An inferred claim (a countdown the provider reports as the whole window,
  # not a measurement) never replaces the stored countdown, which keeps the
  # explicit reset's provenance. Copying the stored countdown on every claim
  # froze it (findings#206 row 206-563, the same defect as row 206-555).
  defp newer_pinned_reset_countdown_metadata(
         merged_attrs,
         %Quota.AccountQuotaWindow{observed_at: %DateTime{} = existing_observed_at} = existing,
         %Evidence{observed_at: %DateTime{} = incoming_observed_at, source_precision: precision} = evidence
       )
       when precision in ["observed", "authoritative"] do
    if DateTime.compare(incoming_observed_at, existing_observed_at) == :gt,
      do: pinned_reset_countdown_metadata(merged_attrs, existing, evidence),
      else: preserve_existing_relative_reset_metadata(merged_attrs, existing)
  end

  defp newer_pinned_reset_countdown_metadata(merged_attrs, existing, _evidence),
    do: preserve_existing_relative_reset_metadata(merged_attrs, existing)

  defp merge_weak_usage_with_existing_reset_attrs(
         %Quota.AccountQuotaWindow{} = existing,
         attrs,
         timestamp
       ) do
    active_limit = preserved_active_limit(existing, Map.get(attrs, :active_limit), attrs)
    credits = preserved_credits(existing, Map.get(attrs, :credits))

    existing
    |> window_attrs()
    |> Map.merge(%{
      active_limit: active_limit,
      credits: credits,
      used_percent: highest_used_percent(existing.used_percent, Map.get(attrs, :used_percent)),
      last_sync_at: latest_datetime(existing.last_sync_at, Map.get(attrs, :last_sync_at)),
      observed_at: latest_datetime(existing.observed_at, Map.get(attrs, :observed_at)),
      freshness_state: Map.get(attrs, :freshness_state, existing.freshness_state),
      metadata: Map.merge(existing.metadata || %{}, Map.get(attrs, :metadata, %{})),
      updated_at: timestamp
    })
  end

  defp refresh_existing_attrs(%Quota.AccountQuotaWindow{} = existing, attrs, timestamp) do
    existing
    |> window_attrs()
    |> Map.merge(%{
      last_sync_at: latest_datetime(existing.last_sync_at, Map.get(attrs, :last_sync_at)),
      observed_at: latest_datetime(existing.observed_at, Map.get(attrs, :observed_at)),
      freshness_state: Map.get(attrs, :freshness_state, existing.freshness_state),
      metadata: Map.merge(existing.metadata || %{}, Map.get(attrs, :metadata, %{})),
      updated_at: timestamp
    })
  end

  defp latest_datetime(%DateTime{} = existing, %DateTime{} = incoming) do
    if DateTime.compare(incoming, existing) == :gt, do: incoming, else: existing
  end

  defp latest_reset_at(%DateTime{} = existing, %DateTime{} = incoming) do
    if DateTime.compare(incoming, existing) == :lt, do: existing, else: incoming
  end

  defp latest_reset_at(nil, %DateTime{} = incoming), do: incoming
  defp latest_reset_at(existing, _incoming), do: existing

  defp weak_zero_percent_evidence?(evidence_or_window) do
    zero_percent?(Map.get(evidence_or_window, :used_percent)) and
      weak_capacity?(evidence_or_window)
  end

  defp stronger_quota_information?(evidence_or_window),
    do: information_quality_rank(evidence_or_window) > 1

  defp stronger_current_quota_information?(evidence_or_window, timestamp) do
    stronger_quota_information?(evidence_or_window) and
      Evidence.current_freshness_state(evidence_or_window, timestamp) == "fresh"
  end

  defp weak_capacity?(evidence_or_window) do
    Map.get(evidence_or_window, :active_limit) in [nil, 0] and
      Map.get(evidence_or_window, :credits) in [nil, 0]
  end

  defp missing_active_limit?(evidence_or_window),
    do: Map.get(evidence_or_window, :active_limit) in [nil, 0]

  defp active_limit_bearing?(evidence_or_window) do
    active_limit = Map.get(evidence_or_window, :active_limit)
    is_integer(active_limit) and active_limit > 0
  end

  defp preserved_active_limit(existing, incoming, evidence_or_attrs) do
    if codex_usage_account_evidence?(evidence_or_attrs) do
      codex_usage_active_limit(existing, incoming, Map.get(evidence_or_attrs, :used_percent))
    else
      preserved_active_limit(existing, incoming)
    end
  end

  defp preserved_active_limit(%Quota.AccountQuotaWindow{active_limit: existing}, incoming)
       when incoming in [nil, 0] and is_integer(existing) and existing > 0,
       do: existing

  defp preserved_active_limit(_existing, incoming), do: incoming

  defp canonical_active_limit(existing, incoming, evidence) do
    if codex_usage_account_evidence?(evidence) do
      codex_usage_active_limit(existing, incoming, Map.get(evidence, :used_percent))
    else
      canonical_active_limit(existing, incoming)
    end
  end

  defp canonical_active_limit(%Quota.AccountQuotaWindow{active_limit: existing}, _incoming)
       when is_integer(existing) and existing > 0,
       do: existing

  defp canonical_active_limit(existing, incoming), do: preserved_active_limit(existing, incoming)

  defp codex_usage_active_limit(existing, incoming, %Decimal{} = used_percent) do
    if Decimal.compare(used_percent, Decimal.new(100)) == :lt do
      if is_integer(incoming) and incoming > 0 do
        incoming
      else
        preserved_active_limit(existing, incoming)
      end
    else
      max_positive_integer(Map.get(existing, :active_limit), incoming)
    end
  end

  defp codex_usage_active_limit(existing, nil, nil),
    do: preserved_active_limit(existing, nil)

  defp codex_usage_active_limit(_existing, incoming, _used_percent), do: incoming

  defp max_positive_integer(left, right)
       when is_integer(left) and left > 0 and is_integer(right) and right > 0,
       do: max(left, right)

  defp max_positive_integer(left, _right) when is_integer(left) and left > 0, do: left
  defp max_positive_integer(_left, right) when is_integer(right) and right > 0, do: right
  defp max_positive_integer(_left, _right), do: nil

  defp preserved_credits(%Quota.AccountQuotaWindow{credits: existing}, incoming)
       when incoming in [nil, 0] and is_integer(existing) and existing > 0,
       do: existing

  defp preserved_credits(_existing, incoming), do: incoming

  defp usage_credits(
         _existing,
         %Evidence{source: "codex_usage_api"} = evidence,
         active_limit,
         incoming
       )
       when is_integer(active_limit) and active_limit > 0 and is_integer(incoming) and
              incoming >= 0 and incoming <= active_limit do
    if account_quota_identity?(evidence), do: incoming, else: nil
  end

  defp usage_credits(
         %Quota.AccountQuotaWindow{} = existing,
         %Evidence{},
         active_limit,
         _incoming
       )
       when is_integer(active_limit) and active_limit > 0 do
    valid_existing_credits(existing.credits, active_limit)
  end

  defp usage_credits(_existing, _evidence, active_limit, incoming)
       when not (is_integer(active_limit) and active_limit > 0) and is_integer(incoming) and
              incoming >= 0,
       do: incoming

  defp usage_credits(_existing, _evidence, _active_limit, _incoming), do: nil

  defp valid_existing_credits(credits, active_limit)
       when is_integer(credits) and credits >= 0 and credits <= active_limit,
       do: credits

  defp valid_existing_credits(_credits, _active_limit), do: nil

  defp codex_usage_account_evidence?(%{
         source: "codex_usage_api",
         quota_key: "account",
         quota_scope: "account"
       }),
       do: true

  defp codex_usage_account_evidence?(_evidence_or_attrs), do: false

  defp zero_percent?(%Decimal{} = percent), do: Decimal.compare(percent, Decimal.new(0)) == :eq
  defp zero_percent?(_percent), do: false

  defp positive_percent?(%Decimal{} = percent),
    do: Decimal.compare(percent, Decimal.new(0)) == :gt

  defp higher_used_percent?(%Decimal{} = incoming, %Decimal{} = existing),
    do: Decimal.compare(incoming, existing) == :gt

  defp higher_used_percent?(%Decimal{} = incoming, _existing), do: positive_percent?(incoming)
  defp higher_used_percent?(_incoming, _existing), do: false

  defp highest_used_percent(%Decimal{} = existing, %Decimal{} = incoming) do
    if higher_used_percent?(incoming, existing), do: incoming, else: existing
  end

  defp highest_used_percent(nil, %Decimal{} = incoming), do: incoming
  defp highest_used_percent(existing, _incoming), do: existing

  defp positive_credits?(%{credits: credits}) when is_integer(credits), do: credits > 0
  defp positive_credits?(_evidence_or_window), do: false

  defp exhausted_by_used_percent?(%{used_percent: %Decimal{} = percent}),
    do: Decimal.compare(percent, Decimal.new(100)) != :lt

  defp exhausted_by_used_percent?(_evidence_or_window), do: false

  defp quality_key(evidence_or_window, timestamp) do
    {
      freshness_rank(Evidence.current_freshness_state(evidence_or_window, timestamp)),
      reset_rank(Evidence.reset_bearing?(evidence_or_window)),
      information_quality_rank(evidence_or_window),
      merge_precedence(evidence_or_window),
      observed_rank(evidence_or_window)
    }
  end

  defp freshness_rank("fresh"), do: 2
  defp freshness_rank("stale"), do: 1
  defp freshness_rank(_state), do: 0

  defp reset_rank(true), do: 1
  defp reset_rank(false), do: 0

  defp merge_precedence(%Evidence{} = evidence), do: evidence.merge_precedence || 0

  defp merge_precedence(%Quota.AccountQuotaWindow{merge_precedence: precedence}),
    do: precedence || 0

  defp observed_rank(%Evidence{observed_at: %DateTime{} = observed_at}),
    do: DateTime.to_unix(observed_at, :microsecond)

  defp observed_rank(%Quota.AccountQuotaWindow{observed_at: %DateTime{} = observed_at}),
    do: DateTime.to_unix(observed_at, :microsecond)

  defp information_quality_rank(%{active_limit: active_limit})
       when is_integer(active_limit) and active_limit > 0,
       do: 4

  defp information_quality_rank(%{credits: credits}) when is_integer(credits) and credits > 0,
    do: 3

  defp information_quality_rank(%{used_percent: %Decimal{} = used_percent}) do
    if positive_percent?(used_percent), do: 2, else: 1
  end

  defp information_quality_rank(_evidence_or_window), do: 0

  defp evidence_identity_id(%UpstreamIdentity{id: id}, _attrs), do: id
  defp evidence_identity_id(id, _attrs) when is_binary(id), do: id

  defp evidence_identity_id(_identity_or_id, attrs),
    do: Map.get(attrs, :upstream_identity_id) || Map.get(attrs, "upstream_identity_id")

  defp lower_string(value) when is_binary(value), do: String.downcase(value)
  defp lower_string(_value), do: ""

  defp put_timestamps(attrs, existing \\ %Quota.AccountQuotaWindow{}) do
    timestamp = now()

    attrs
    |> Map.put_new(:created_at, existing.created_at || timestamp)
    |> Map.put(:updated_at, timestamp)
  end

  defp window_attrs(%Quota.AccountQuotaWindow{} = window) do
    window
    |> Map.from_struct()
    |> Map.take(Quota.AccountQuotaWindow.__schema__(:fields))
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:microsecond)
end
