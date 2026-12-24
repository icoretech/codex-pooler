defmodule CodexPooler.Gateway.Payloads.RequestOptions do
  @moduledoc """
  Normalized request metadata, transport, continuity, routing, and timeout options.
  """

  alias __MODULE__.Continuity
  alias __MODULE__.FileBridgeContext
  alias __MODULE__.NativeCompactionAdmission, as: NativeCompactionAdmissionContext
  alias __MODULE__.Normalization
  alias __MODULE__.OpenAICompatibility
  alias __MODULE__.PayloadContext
  alias __MODULE__.RequestMetadata
  alias __MODULE__.ResetProbe
  alias __MODULE__.Routing
  alias __MODULE__.RuntimeContext
  alias __MODULE__.TimeoutConfig
  alias __MODULE__.Transport
  alias __MODULE__.UsageAuthentication
  alias CodexPooler.Accounting.ClientRetry.OriginalWitness
  alias CodexPooler.Gateway.Payloads.CompactionTrigger
  alias CodexPooler.Gateway.Payloads.ContinuityPayload
  alias CodexPooler.Gateway.Persistence.CodexSession
  alias CodexPooler.Gateway.Persistence.SessionContinuity.OwnerWitness
  alias CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerAdmissionControlV1
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder
  alias CodexPooler.RouteClass

  @enforce_keys [
    :request_metadata,
    :transport,
    :continuity,
    :routing,
    :timeout_config,
    :payload_context,
    :runtime,
    :openai_compatibility,
    :usage_authentication,
    :file_bridge
  ]
  defstruct request_metadata: nil,
            transport: nil,
            continuity: nil,
            routing: nil,
            timeout_config: nil,
            payload_context: nil,
            runtime: nil,
            openai_compatibility: nil,
            usage_authentication: nil,
            file_bridge: nil,
            native_compaction_admission: nil,
            native_compaction_reservation: nil,
            native_client_retry_witness: nil,
            first_compact_collection: nil,
            extra: %{}

  @type t :: %__MODULE__{
          request_metadata: RequestMetadata.t(),
          transport: Transport.t(),
          continuity: Continuity.t(),
          routing: Routing.t(),
          timeout_config: TimeoutConfig.t(),
          payload_context: PayloadContext.t(),
          runtime: RuntimeContext.t(),
          openai_compatibility: OpenAICompatibility.t(),
          usage_authentication: UsageAuthentication.t(),
          file_bridge: FileBridgeContext.t(),
          native_compaction_admission: NativeCompactionAdmissionContext.t() | nil,
          native_compaction_reservation: map() | nil,
          native_client_retry_witness: OriginalWitness.t() | nil,
          first_compact_collection: NativeCompactionAdmission.FirstCompactCollection.t() | nil,
          extra: map()
        }

  @websocket_responses_endpoint "/backend-api/codex/responses"

  @prompt_cache_key_routes [
    "/v1/responses",
    "/v1/chat/completions",
    "/backend-api/codex/responses",
    "/backend-api/codex/v1/responses",
    "/backend-api/codex/v1/chat/completions"
  ]

  @prompt_cache_key_max_bytes 256

  @known_opt_keys [
    :accepted_turn_state,
    :authenticated_owner_attach,
    :api_key_policy,
    :api_key_runtime_epoch,
    :authorization_header,
    :client_ip,
    :codex_session,
    :codex_turn_id,
    :semantic_turn_key,
    :turn_claim_key,
    :request_claim_key,
    :replay_claim_digest,
    :collect_openai_image_stream,
    :collect_openai_response_stream,
    :chatgpt_account_id,
    :compaction_trigger_bridge?,
    :compaction_input_mode,
    :compaction_projection_context,
    :compaction_result_mode,
    :compaction_result_transport,
    :connect_timeout,
    :connect_timeout_ms,
    :bridge_owner_lease_ttl_seconds,
    :defer_file_create_request,
    :effective_model,
    :endpoint,
    :file_affinity_assignment_id,
    :file_bridge_endpoint,
    :file_bridge_operation,
    :file_bridge_route_metadata,
    :finalize_retry_interval_ms,
    :finalize_retry_timeout_ms,
    :forced_transcription_model,
    :forwarded_headers,
    :gateway_debug_payload,
    :image_generation_permission_required?,
    :idempotency_key,
    :interrupt_reason,
    :media_upload,
    :model_serving_mode,
    :model_serving_mode_configured,
    :model_serving_mode_source,
    :native_image_request?,
    :masked_image_request?,
    :now,
    :openai_source_endpoint,
    :openai_translated_endpoint,
    :openai_chat_payload,
    :owner_instance_id,
    :pool_timeout,
    :pool_timeout_ms,
    :reasoning_effort_snapshot,
    :replay_authorization_binding,
    :replay_lifecycle_binding,
    :replay_generation,
    :native_replay_binding,
    :replay_provisional_token,
    :pool_upstream_assignment_id,
    :previous_response_id,
    :prompt_cache_controls_downgraded,
    :prompt_cache_key,
    :public_openai_chat_stream,
    :public_openai_responses_stream,
    :quota_decision,
    :reset_probe,
    :reasoning_effort_decision,
    :supports_reasoning_summary_parameter?,
    :receive_timeout,
    :receive_timeout_ms,
    :reconnect_window_seconds,
    :reason,
    :request_bytes,
    :client_request_id,
    :request_content_type,
    :request_id,
    :request_method,
    :requested_model,
    :response_id,
    :routing_attempt_metadata,
    :routing_circuit_state,
    :use_responses_lite?,
    :session_header,
    :session_header_source,
    :session_key,
    :session_owner_witness,
    :tenant_scope,
    :timeout,
    :transport,
    :upload_bytes,
    :upstream_endpoint,
    :upstream_identity_id,
    :upstream_previous_response_id?,
    :upstream_websocket_session,
    :websocket_owner,
    :websocket_owner_downstream_epoch,
    :websocket_owner_downstream,
    :websocket_owner_forwarding_enabled?,
    :websocket_owner_forwarder_opts,
    :websocket_owner_instance_id,
    :websocket_owner_lease_token,
    :websocket_owner_proxy_instance_id,
    :websocket_owner_session,
    :websocket_delivery_mode,
    :user_agent,
    :websocket_writer,
    "authorization_header",
    "chatgpt_account_id",
    "compaction_input_mode",
    "prompt_cache_controls_downgraded",
    "prompt_cache_key",
    "request_method",
    "session_owner_witness",
    "tenant_scope",
    "transport",
    "websocket_delivery_mode"
  ]

  @spec build(t() | map() | keyword(), String.t(), map()) :: t()
  def build(%__MODULE__{} = options, endpoint, payload) when is_map(payload) do
    for_payload(options, endpoint, payload)
  end

  def build(opts, endpoint, payload) when is_map(payload) do
    opts = Map.new(opts)

    %__MODULE__{
      request_metadata: request_metadata(opts, endpoint, payload),
      transport: Transport.build(opts, endpoint, payload),
      continuity: Continuity.build(opts),
      routing: routing(opts, endpoint, payload),
      timeout_config: TimeoutConfig.build(opts),
      payload_context: payload_context(opts, payload),
      runtime: RuntimeContext.build(opts),
      openai_compatibility: OpenAICompatibility.build(opts),
      usage_authentication: usage_authentication(opts),
      file_bridge: FileBridgeContext.build(opts),
      extra: extra(opts)
    }
  end

  @spec from_conn_metadata(t() | map() | keyword(), String.t(), map()) :: t()
  def from_conn_metadata(opts, endpoint, payload) when is_map(payload) do
    build(opts, endpoint, payload)
  end

  @spec for_websocket(t() | map() | keyword(), map()) :: t()
  def for_websocket(opts, payload \\ %{})

  def for_websocket(%__MODULE__{} = options, payload) when is_map(payload) do
    options
    |> put_transport(transport: "websocket")
    |> retarget(@websocket_responses_endpoint, payload)
    |> put_routing(prompt_cache_key: nil)
  end

  def for_websocket(opts, payload) when is_map(payload) do
    opts
    |> Map.new()
    |> Map.put(:transport, "websocket")
    |> build(@websocket_responses_endpoint, payload)
  end

  @spec for_file_bridge(t() | map() | keyword(), String.t(), map(), keyword()) :: t()
  def for_file_bridge(opts, endpoint, payload, updates \\ [])

  def for_file_bridge(%__MODULE__{} = options, endpoint, payload, updates)
      when is_map(payload) and is_list(updates) do
    options
    |> retarget(endpoint, payload)
    |> apply_file_bridge_updates(updates)
  end

  def for_file_bridge(opts, endpoint, payload, updates)
      when is_map(payload) and is_list(updates) do
    opts
    |> build(endpoint, payload)
    |> apply_file_bridge_updates(updates)
  end

  @spec for_payload(t(), String.t(), map()) :: t()
  def for_payload(%__MODULE__{} = options, endpoint, payload) when is_map(payload) do
    %{
      options
      | request_metadata: request_metadata(options, endpoint, payload),
        payload_context: %{
          options.payload_context
          | portable_full_history?: portable_full_history?(payload)
        }
    }
  end

  @doc """
  `for_payload/3` for options that `build/3` made for this exact payload: the
  known encoded size is kept instead of encoding the whole request again.

  A caller that changed the payload after `build/3` must call `for_payload/3`,
  or the request is recorded and reserved with a stale size. An upload's size is
  not its payload's, so options with one are always sized again.
  """
  @spec for_built_payload(t(), String.t(), map()) :: t()
  def for_built_payload(%__MODULE__{request_metadata: %RequestMetadata{request_bytes: bytes, upload_bytes: nil}} = options, _endpoint, payload) when is_integer(bytes) and is_map(payload),
    do: %{options | payload_context: %{options.payload_context | portable_full_history?: portable_full_history?(payload)}}

  def for_built_payload(%__MODULE__{} = options, endpoint, payload), do: for_payload(options, endpoint, payload)

  @doc false
  @spec native_websocket_size_recovery_history?(t(), map()) :: boolean()
  def native_websocket_size_recovery_history?(%__MODULE__{payload_context: %{portable_full_history?: true}}, _payload), do: true

  # This only permits the existing preclaim transport refusal. It does not
  # make encrypted tool state portable between accounts or alter the payload.
  def native_websocket_size_recovery_history?(
        %__MODULE__{continuity: %{codex_session: %CodexSession{id: id, status: "active", pool_upstream_assignment_id: nil, recreated_from_assignment_id: nil, previous_window_assignment_id: nil}}},
        %{"input" => input} = payload
      )
      when is_binary(id) and is_list(input) do
    CompactionTrigger.compaction_input_mode(payload) == :full_history and
      Enum.all?(input, &size_recovery_input?/1)
  end

  def native_websocket_size_recovery_history?(%__MODULE__{}, _payload), do: false

  defp size_recovery_input?(%{"status" => "completed", "encrypted_content" => cipher} = item) when is_binary(cipher) do
    if String.trim(cipher) != "" and completed_tool_replay?(item),
      do: not upstream_bound_input?(Map.delete(item, "encrypted_content")),
      else: not upstream_bound_input?(item)
  end

  defp size_recovery_input?(item), do: not upstream_bound_input?(item)

  defp completed_tool_replay?(%{"type" => "function_call", "name" => name, "call_id" => call_id, "arguments" => arguments}) when is_binary(arguments),
    do: nonblank_tool_field?(name) and nonblank_tool_field?(call_id)

  defp completed_tool_replay?(%{"type" => "custom_tool_call", "name" => name, "call_id" => call_id, "input" => input}) when is_binary(input),
    do: nonblank_tool_field?(name) and nonblank_tool_field?(call_id)

  defp completed_tool_replay?(%{"type" => "web_search_call", "action" => action}), do: completed_search_action?(action)
  defp completed_tool_replay?(_item), do: false

  defp completed_search_action?(%{"type" => "search", "query" => query}), do: nonblank_tool_field?(query)
  defp completed_search_action?(%{"type" => "open_page", "url" => url}), do: nonblank_tool_field?(url)
  defp completed_search_action?(%{"type" => "find_in_page", "url" => url, "pattern" => pattern}), do: nonblank_tool_field?(url) and nonblank_tool_field?(pattern)
  defp completed_search_action?(_action), do: false

  defp nonblank_tool_field?(value), do: is_binary(value) and String.trim(value) != ""

  @spec retarget(t(), String.t(), map()) :: t()
  def retarget(%__MODULE__{} = options, endpoint, payload) when is_map(payload) do
    %{
      options
      | request_metadata: request_metadata(options, endpoint, payload),
        payload_context: %{
          options.payload_context
          | portable_full_history?: portable_full_history?(payload)
        },
        transport: retargeted_transport(options.transport, endpoint, payload),
        routing: Routing.update(options.routing, prompt_cache_key: nil, prompt_cache_key_state: :route_excluded)
    }
  end

  @spec put_request_metadata(t(), keyword()) :: t()
  def put_request_metadata(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | request_metadata: struct!(options.request_metadata, updates)}
  end

  @spec server_correlation_id(t()) :: String.t()
  @spec server_correlation_id(t(), map()) :: String.t()
  def server_correlation_id(%__MODULE__{} = options, payload) when is_map(payload),
    do: server_correlation_id(options)

  def server_correlation_id(%__MODULE__{
        transport: %{transport: "websocket"},
        continuity: %{
          request_claim_key: request_claim_key,
          turn_claim_key: turn_claim_key
        }
      }) do
    request_claim_key || turn_claim_key || Ecto.UUID.generate()
  end

  def server_correlation_id(%__MODULE__{}), do: Ecto.UUID.generate()

  @spec websocket_request_correlation_id(t()) :: Ecto.UUID.t() | String.t()
  def websocket_request_correlation_id(%__MODULE__{
        request_metadata: %{request_id: request_id},
        transport: %{transport: "websocket"},
        continuity: %{
          request_claim_key: request_claim_key,
          turn_claim_key: turn_claim_key
        }
      }) do
    request_claim_key || turn_claim_key || request_id || Ecto.UUID.generate()
  end

  def websocket_request_correlation_id(%__MODULE__{} = options),
    do: server_correlation_id(options)

  @spec websocket_denial_correlation_id(t(), CodexPooler.Accounting.Request.t() | nil) ::
          Ecto.UUID.t() | String.t()
  def websocket_denial_correlation_id(
        %__MODULE__{},
        %CodexPooler.Accounting.Request{correlation_id: correlation_id}
      )
      when is_binary(correlation_id) and correlation_id != "",
      do: correlation_id

  def websocket_denial_correlation_id(
        %__MODULE__{} = options,
        %CodexPooler.Accounting.Request{}
      ),
      do: websocket_request_correlation_id(options)

  # A refusal recorded without a turn claim was made before the request was
  # claimed, so it never takes a durable claim: the same request resent once
  # the refusal's cause is gone would meet it and get `409 duplicate_turn` for
  # good. It takes the socket's handshake request id, or a fresh id when none
  # is present. Reservation.record_denied_request/3 retries a duplicate id
  # under a fresh UUID (findings#206 rows 206-361 and 206-429).
  def websocket_denial_correlation_id(
        %__MODULE__{
          request_metadata: %{request_id: request_id},
          transport: %{transport: "websocket"}
        },
        nil
      )
      when is_binary(request_id),
      do: request_id

  def websocket_denial_correlation_id(%__MODULE__{transport: %{transport: "websocket"}}, nil),
    do: Ecto.UUID.generate()

  def websocket_denial_correlation_id(%__MODULE__{} = options, nil),
    do: websocket_request_correlation_id(options)

  @spec put_native_compaction_admission(
          t(),
          CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Capability.t(),
          NativeCompactionAdmissionContext.owner(),
          NativeCompactionAdmissionContext.lifecycle()
        ) :: t()
  def put_native_compaction_admission(%__MODULE__{} = options, capability, owner, lifecycle) do
    case NativeCompactionAdmissionContext.new(capability, owner, lifecycle) do
      {:ok, admission} -> %{options | native_compaction_admission: admission}
      {:error, :invalid_input} -> options
    end
  end

  # `unwrap/1` revalidates the carried admission and answers
  # `{:error, :invalid_input}` when it no longer holds; every caller must treat
  # that as no usable admission, never as `:none` (findings#225).
  @spec native_compaction_admission(t()) ::
          {:ok, CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Capability.t(), NativeCompactionAdmissionContext.owner(), NativeCompactionAdmissionContext.lifecycle()}
          | :none
          | {:error, :invalid_input}
  def native_compaction_admission(%__MODULE__{
        native_compaction_admission: %NativeCompactionAdmissionContext{} = admission
      }),
      do: NativeCompactionAdmissionContext.unwrap(admission)

  def native_compaction_admission(%__MODULE__{}), do: :none

  @spec put_first_compact_collection(t(), NativeCompactionAdmission.FirstCompactCollection.t()) ::
          t()
  def put_first_compact_collection(
        %__MODULE__{} = options,
        %NativeCompactionAdmission.FirstCompactCollection{} = provenance
      ),
      do: %{options | first_compact_collection: provenance}

  # How a step of a compaction's confirmation ended when its owner did not
  # confirm it: `:unknown` when the owner did not answer within its call budget
  # (`owner_forward_timeout`, or `timeout` from the connection's session with
  # owner forwarding off) or the call to it failed in transit (`owner_crashed`),
  # so it may still apply the step once it answers; `:not_applied` when the
  # owner is gone (exited, drained, replaced, or its lease is no longer this
  # socket's) and never will; `:refused` when it answered with a refusal of
  # the admission's own (`binding_mismatch`, `stale_downstream`,
  # `invalid_transition`, ...). Only a refusal proves the compaction
  # inconsistent with the owner's admission (findings#270 row 270-249).
  @unanswered_confirmation_reasons [:owner_forward_timeout, :timeout, :owner_crashed]
  @gone_owner_confirmation_reasons [:owner_unavailable, :stale_owner, :owner_drained, :unavailable]

  @spec compact_confirmation_outcome(term()) :: :unknown | :not_applied | :refused
  def compact_confirmation_outcome(reason) when reason in @unanswered_confirmation_reasons, do: :unknown
  def compact_confirmation_outcome(reason) when reason in @gone_owner_confirmation_reasons, do: :not_applied
  def compact_confirmation_outcome(_reason), do: :refused

  @spec acknowledge_native_compact_finalization(
          t(),
          <<_::256>>,
          NativeCompactionAdmission.Binding.t(),
          non_neg_integer()
        ) :: :ok | {:error, atom()}
  def acknowledge_native_compact_finalization(
        %__MODULE__{} = options,
        digest,
        %NativeCompactionAdmission.Binding{} = binding,
        expires_at_ms
      ) do
    with {:ok, source_phase, control_ref, owner} <- compact_confirmation_source(options),
         :ok <- recorded_unless_refused(record_first_compact_collection_if_needed(options, owner)) do
      confirmation = %NativeCompactionAdmission.Confirmation{
        source_phase: source_phase,
        source_control_ref: control_ref,
        binding: binding
      }

      acknowledge_compact_owner(owner, digest, confirmation, expires_at_ms)
    end
  end

  # A first full-history compaction's collection the owner did not confirm is
  # still followed by its acknowledgement. The owner handles its calls in
  # order, so one that applies the collection late applies the acknowledgement
  # right after it and arms the final, instead of keeping a
  # `collected_unconfirmed` admission that no acknowledgement follows; one
  # that is gone answers the acknowledgement the same way. A refusal ends the
  # confirmation there (findings#270 row 270-249).
  defp recorded_unless_refused({:error, reason} = refused) do
    if compact_confirmation_outcome(reason) == :refused, do: refused, else: :ok
  end

  defp recorded_unless_refused(:ok), do: :ok

  defp record_first_compact_collection_if_needed(
         %__MODULE__{
           first_compact_collection:
             %NativeCompactionAdmission.FirstCompactCollection{} =
               provenance
         },
         {:direct, owner}
       ),
       do: UpstreamWebsocketSession.record_first_compact_collected(owner, provenance)

  defp record_first_compact_collection_if_needed(
         %__MODULE__{
           first_compact_collection:
             %NativeCompactionAdmission.FirstCompactCollection{} =
               provenance
         },
         {:forwarded, session, lease_token, downstream, opts}
       ) do
    attrs = %{
      version: 1,
      action: :record_first_compact_collected,
      downstream: Map.take(downstream, [:pid, :epoch, :correlation_id]),
      binding: nil,
      phase: nil,
      control_ref: nil,
      capability: nil,
      disposition: nil,
      success?: nil,
      compaction_item_digest: nil,
      confirmation: nil,
      first_compact_collection: provenance,
      expires_at_ms: nil,
      now_ms: nil
    }

    with {:ok, control} <- WebsocketOwnerAdmissionControlV1.new(attrs),
         {:ok, _result} <-
           WebsocketOwnerForwarder.admission_control(session, lease_token, control, opts) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp record_first_compact_collection_if_needed(%__MODULE__{}, _owner), do: :ok

  defp compact_confirmation_source(%__MODULE__{
         native_compaction_admission: %NativeCompactionAdmissionContext{} = admission
       }) do
    with {:ok, capability, owner, _lifecycle} <-
           NativeCompactionAdmissionContext.unwrap(admission) do
      {:ok, :compact, NativeCompactionAdmission.control_ref(capability), owner}
    end
  end

  defp compact_confirmation_source(
         %__MODULE__{
           first_compact_collection: %NativeCompactionAdmission.FirstCompactCollection{} = provenance
         } = options
       ) do
    {:ok, :first_full_history_compact, provenance.control_ref, first_compact_owner(options)}
  end

  # A request with neither provenance never reaches the owner: nothing it
  # could confirm was reserved or collected, so it is refused as such, never
  # as an owner that is gone.
  defp compact_confirmation_source(%__MODULE__{}), do: {:error, :missing_confirmation_provenance}

  defp first_compact_owner(%__MODULE__{
         transport: %{upstream_websocket_session: owner, websocket_owner: %{enabled?: false}}
       })
       when is_pid(owner),
       do: {:direct, owner}

  defp first_compact_owner(%__MODULE__{transport: %{websocket_owner: owner}})
       when is_map(owner) and owner.enabled? == true,
       do: {:forwarded, owner.session, owner.lease_token, owner.downstream, owner.forwarder_opts}

  defp acknowledge_compact_owner({:direct, owner}, digest, confirmation, expires_at_ms),
    do:
      UpstreamWebsocketSession.acknowledge_compact_finalization(
        owner,
        {:success, digest, confirmation, expires_at_ms}
      )

  defp acknowledge_compact_owner(
         {:forwarded, session, lease_token, downstream, opts},
         digest,
         confirmation,
         expires_at_ms
       ) do
    attrs = %{
      version: 1,
      action: :finalization_ack,
      downstream: Map.take(downstream, [:pid, :epoch, :correlation_id]),
      binding: nil,
      phase: nil,
      control_ref: nil,
      capability: nil,
      disposition: nil,
      success?: true,
      compaction_item_digest: digest,
      confirmation: confirmation,
      first_compact_collection: nil,
      expires_at_ms: expires_at_ms,
      now_ms: nil
    }

    with {:ok, control} <- WebsocketOwnerAdmissionControlV1.new(attrs),
         {:ok, _result} <-
           WebsocketOwnerForwarder.admission_control(session, lease_token, control, opts) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @spec native_compaction_admission_digest(t(), atom()) ::
          {:ok, <<_::256>>} | :none | {:error, :invalid_input}
  def native_compaction_admission_digest(
        %__MODULE__{
          native_compaction_admission: %NativeCompactionAdmissionContext{} = admission,
          continuity: %{semantic_turn_key: semantic_turn_key, turn_claim_key: turn_claim_key}
        } = options,
        variant
      ) do
    with {:ok, serving_mode} <- admission_serving_mode(options),
         {:ok, topology} <- admission_topology(options) do
      NativeCompactionAdmissionContext.binding_digest(
        admission,
        semantic_turn_key,
        turn_claim_key,
        variant,
        serving_mode,
        topology
      )
    end
  end

  def native_compaction_admission_digest(%__MODULE__{}, _variant), do: :none

  defp admission_serving_mode(%__MODULE__{
         routing: %{model_serving_mode: nil},
         native_compaction_admission: %NativeCompactionAdmissionContext{} = admission
       }) do
    with {:ok, capability, _owner, _lifecycle} <-
           NativeCompactionAdmissionContext.unwrap(admission) do
      {:ok, capability.binding.serving_mode}
    end
  end

  defp admission_serving_mode(%__MODULE__{} = options) do
    case model_serving_mode(options) do
      "full" -> {:ok, :full}
      "lite" -> {:ok, :lite}
      _other -> {:error, :invalid_input}
    end
  end

  defp admission_topology(%__MODULE__{
         transport: %{
           upstream_websocket_session: pid,
           websocket_owner: %{enabled?: false}
         }
       })
       when is_pid(pid),
       do: {:ok, :direct}

  defp admission_topology(%__MODULE__{
         transport: %{
           upstream_websocket_session: nil,
           websocket_owner: %{
             enabled?: true,
             session: %CodexSession{},
             lease_token: lease_token,
             downstream: downstream,
             downstream_epoch: epoch,
             owner_instance_id: owner_instance_id
           }
         }
       })
       when is_binary(lease_token) and is_map(downstream) and is_integer(epoch) and epoch > 0 and
              is_binary(owner_instance_id),
       do: {:ok, :forwarded}

  defp admission_topology(%__MODULE__{}), do: {:error, :invalid_input}

  @spec mark_native_compaction_accounting_started(t(), non_neg_integer()) ::
          :ok | {:error, atom()}
  def mark_native_compaction_accounting_started(%__MODULE__{} = options, now_ms) do
    case native_compaction_admission(options) do
      {:ok, capability, owner, _lifecycle} ->
        owner_admission_action(owner, :mark_accounting_started, capability, now_ms)

      :none ->
        :ok

      {:error, :invalid_input} = error ->
        error
    end
  end

  @spec cancel_native_compaction_reservation(t(), non_neg_integer()) ::
          :ok | {:error, atom()}
  def cancel_native_compaction_reservation(%__MODULE__{} = options, now_ms) do
    case native_compaction_admission(options) do
      {:ok, capability, owner, _lifecycle} ->
        owner_admission_action(owner, :cancel, capability, now_ms)

      :none ->
        :ok

      {:error, :invalid_input} = error ->
        error
    end
  end

  @spec clear_native_compaction_admission(t()) :: :ok | {:error, atom()}
  def clear_native_compaction_admission(%__MODULE__{} = options) do
    case native_compaction_admission(options) do
      {:ok, capability, {:direct, owner}, _lifecycle} ->
        UpstreamWebsocketSession.clear_compaction_admission(owner, capability)

      {:ok, capability, {:forwarded, session, lease_token, downstream, opts}, _lifecycle} ->
        forwarded_admission_action(
          session,
          lease_token,
          downstream,
          opts,
          :clear,
          capability,
          nil
        )

      :none ->
        :ok

      {:error, :invalid_input} = error ->
        error
    end
  end

  defp owner_admission_action({:direct, owner}, :mark_accounting_started, capability, now_ms),
    do: UpstreamWebsocketSession.mark_compaction_accounting_started(owner, capability, now_ms)

  defp owner_admission_action({:direct, owner}, :cancel, capability, now_ms),
    do: UpstreamWebsocketSession.cancel_compaction_reservation(owner, capability, now_ms)

  defp owner_admission_action(
         {:forwarded, session, lease_token, downstream, opts},
         action,
         capability,
         now_ms
       ),
       do:
         forwarded_admission_action(
           session,
           lease_token,
           downstream,
           opts,
           action,
           capability,
           now_ms
         )

  defp forwarded_admission_action(
         session,
         lease_token,
         downstream,
         opts,
         action,
         capability,
         now_ms
       ) do
    attrs = %{
      version: 1,
      action: action,
      downstream: Map.take(downstream, [:pid, :epoch, :correlation_id]),
      binding: nil,
      phase: nil,
      control_ref: nil,
      capability: capability,
      disposition: if(action == :cancel, do: :pre_accounting),
      success?: nil,
      compaction_item_digest: nil,
      confirmation: nil,
      first_compact_collection: nil,
      expires_at_ms: nil,
      now_ms: now_ms
    }

    with {:ok, control} <- WebsocketOwnerAdmissionControlV1.new(attrs),
         {:ok, _result} <-
           WebsocketOwnerForwarder.admission_control(session, lease_token, control, opts) do
      :ok
    else
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The client's own `originator` header on a native Codex route, which decides
  how the Pool-exhausted refusal reads to that client
  (`Contracts.native_usage_limit_answer/2`, findings#279 point 2); `nil` on a
  public `/v1` route or a route translated from one, whose answers never
  depend on it.
  """
  @spec native_originator(t() | term()) :: String.t() | nil
  def native_originator(%__MODULE__{
        openai_compatibility: %OpenAICompatibility{public_openai_responses_stream: false, source_endpoint: nil},
        request_metadata: %RequestMetadata{originator: originator}
      }),
      do: originator

  def native_originator(_options), do: nil

  @spec client_request_metadata(t()) :: map()
  def client_request_metadata(%__MODULE__{} = options) do
    case safe_client_request_id(options.request_metadata.client_request_id) do
      nil -> %{}
      client_request_id -> %{"client_request_id" => client_request_id}
    end
  end

  @spec put_routing(t(), keyword()) :: t()
  def put_routing(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | routing: Routing.update(options.routing, updates)}
  end

  @spec put_model_serving_mode(t(), Routing.model_serving_mode_snapshot() | keyword()) :: t()
  def put_model_serving_mode(%__MODULE__{} = options, snapshot)
      when is_map(snapshot) or is_list(snapshot) do
    %{options | routing: Routing.put_model_serving_mode(options.routing, snapshot)}
  end

  @spec model_serving_mode_snapshot(t()) :: Routing.model_serving_mode_snapshot() | nil
  def model_serving_mode_snapshot(%__MODULE__{routing: routing}) do
    Routing.model_serving_mode_snapshot(routing)
  end

  @spec model_serving_mode_configured(t()) :: Routing.configured_model_serving_mode() | nil
  def model_serving_mode_configured(%__MODULE__{routing: routing}),
    do: routing.model_serving_mode_configured

  @spec model_serving_mode(t()) :: Routing.effective_model_serving_mode()
  def model_serving_mode(%__MODULE__{routing: %{model_serving_mode: nil}}), do: "full"
  def model_serving_mode(%__MODULE__{routing: routing}), do: routing.model_serving_mode

  @spec model_serving_mode_source(t()) :: Routing.model_serving_mode_source() | nil
  def model_serving_mode_source(%__MODULE__{routing: routing}),
    do: routing.model_serving_mode_source

  @spec use_responses_lite?(t()) :: boolean()
  def use_responses_lite?(%__MODULE__{routing: routing} = options) do
    case Routing.model_serving_mode_snapshot(routing) do
      nil -> routing.use_responses_lite? == true
      _snapshot -> model_serving_mode(options) == "lite"
    end
  end

  @spec put_transport(t(), keyword()) :: t()
  def put_transport(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | transport: Transport.update(options.transport, updates)}
  end

  @doc """
  Whether the upstream request streams. A websocket turn always streams
  upstream whatever its `stream` flag; any other transport follows the flag.
  """
  @spec upstream_streaming?(t(), map()) :: boolean()
  def upstream_streaming?(%__MODULE__{transport: %{transport: "websocket"}}, _payload), do: true

  def upstream_streaming?(%__MODULE__{}, payload) when is_map(payload),
    do: RouteClass.streaming?(payload)

  @spec connection_bound_compaction?(t()) :: boolean()
  def connection_bound_compaction?(%__MODULE__{
        payload_context: %{
          compaction_trigger_bridge?: true
        },
        transport: %{
          transport: "websocket",
          websocket_delivery_mode: mode
        }
      })
      when mode in [:collect_compaction, :collect_full_history],
      do: true

  def connection_bound_compaction?(%__MODULE__{}), do: false

  @spec put_continuity(t(), keyword()) :: t()
  def put_continuity(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | continuity: Continuity.update(options.continuity, updates)}
  end

  @spec put_file_bridge(t(), keyword()) :: t()
  def put_file_bridge(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | file_bridge: FileBridgeContext.update(options.file_bridge, updates)}
  end

  @spec put_runtime_context(t(), keyword()) :: t()
  def put_runtime_context(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | runtime: RuntimeContext.update(options.runtime, updates)}
  end

  @spec put_session_owner_witness(t(), OwnerWitness.t()) :: t()
  def put_session_owner_witness(%__MODULE__{} = options, %OwnerWitness{} = witness) do
    %{options | runtime: %{options.runtime | session_owner_witness: witness}}
  end

  @spec put_native_client_retry_witness(t(), OriginalWitness.t()) :: t()
  def put_native_client_retry_witness(%__MODULE__{} = options, %OriginalWitness{} = witness),
    do: %{options | native_client_retry_witness: witness}

  @spec capture_api_key_runtime_epoch(t(), CodexPooler.Access.auth_context()) :: t()
  def capture_api_key_runtime_epoch(
        %__MODULE__{runtime: %{api_key_runtime_epoch: nil}} = options,
        %{api_key: %{runtime_revocation_epoch: epoch}}
      )
      when is_integer(epoch) and epoch >= 0 do
    put_runtime_context(options, api_key_runtime_epoch: epoch)
  end

  def capture_api_key_runtime_epoch(%__MODULE__{} = options, _auth), do: options

  @doc """
  Captures the trusted Pool and API key ids of the authenticated runtime
  principal. They scope the provider `session-id` synthesized for public `/v1`
  prompt-cache keys, so the ids only ever come from the authenticated auth
  context and never from controller opts, params, headers, or the body. An
  auth context without both ids clears the scope, which suppresses the header.
  """
  @spec capture_tenant_scope(t(), CodexPooler.Access.auth_context()) :: t()
  def capture_tenant_scope(
        %__MODULE__{runtime: %RuntimeContext{} = runtime} = options,
        %{pool: %{id: pool_id}, api_key: %{id: api_key_id}}
      )
      when is_binary(pool_id) and byte_size(pool_id) > 0 and is_binary(api_key_id) and
             byte_size(api_key_id) > 0 do
    %{options | runtime: %{runtime | tenant_scope: %{pool_id: pool_id, api_key_id: api_key_id}}}
  end

  def capture_tenant_scope(%__MODULE__{runtime: %RuntimeContext{} = runtime} = options, _auth),
    do: %{options | runtime: %{runtime | tenant_scope: nil}}

  def capture_tenant_scope(%__MODULE__{} = options, _auth), do: options

  @spec put_payload_context(t(), keyword()) :: t()
  def put_payload_context(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | payload_context: PayloadContext.update(options.payload_context, updates)}
  end

  @spec put_openai_compatibility(t(), keyword()) :: t()
  def put_openai_compatibility(%__MODULE__{} = options, updates) when is_list(updates) do
    %{options | openai_compatibility: struct!(options.openai_compatibility, updates)}
  end

  @spec mark_openai_compatibility_origin(t(), String.t(), String.t()) :: t()
  def mark_openai_compatibility_origin(
        %__MODULE__{} = options,
        source_endpoint,
        translated_endpoint
      )
      when is_binary(source_endpoint) and is_binary(translated_endpoint) do
    %{
      options
      | openai_compatibility:
          OpenAICompatibility.mark_origin(
            options.openai_compatibility,
            source_endpoint,
            translated_endpoint
          )
    }
  end

  @spec openai_compatibility_metadata(t()) :: map()
  def openai_compatibility_metadata(%__MODULE__{openai_compatibility: compatibility}) do
    OpenAICompatibility.metadata(compatibility)
  end

  @spec reasoning_effort_attempt_metadata(t() | map() | term()) :: map()
  def reasoning_effort_attempt_metadata(%__MODULE__{
        runtime: %{reasoning_effort_snapshot: snapshot}
      }),
      do: reasoning_effort_metadata_envelope(snapshot)

  def reasoning_effort_attempt_metadata(%{runtime: %{reasoning_effort_snapshot: snapshot}}),
    do: reasoning_effort_metadata_envelope(snapshot)

  def reasoning_effort_attempt_metadata(%{reasoning_effort_snapshot: snapshot}),
    do: reasoning_effort_metadata_envelope(snapshot)

  def reasoning_effort_attempt_metadata(_opts), do: %{}

  @type prompt_cache_controls_attempt_metadata :: %{optional(String.t()) => true}

  @spec prompt_cache_controls_attempt_metadata(t() | map() | term()) ::
          prompt_cache_controls_attempt_metadata()
  def prompt_cache_controls_attempt_metadata(%__MODULE__{
        runtime: %{prompt_cache_controls_downgraded: true}
      }) do
    %{"prompt_cache_controls_downgraded" => true}
  end

  def prompt_cache_controls_attempt_metadata(%{
        runtime: %{prompt_cache_controls_downgraded: true}
      }) do
    %{"prompt_cache_controls_downgraded" => true}
  end

  def prompt_cache_controls_attempt_metadata(_opts), do: %{}

  @spec route_class(t()) :: String.t() | nil
  def route_class(%__MODULE__{transport: %{route_class: route_class}})
      when is_binary(route_class),
      do: route_class

  def route_class(%__MODULE__{transport: %{route_class: nil}}), do: nil

  @spec default_transport(String.t(), map()) :: String.t()
  def default_transport(endpoint, payload), do: Transport.default(endpoint, payload)

  @spec timeout_config(map() | keyword()) :: TimeoutConfig.t()
  def timeout_config(opts), do: TimeoutConfig.build(opts)

  @spec json_request_bytes(term()) :: non_neg_integer() | nil
  def json_request_bytes(payload) when is_map(payload) do
    CodexPooler.JSON.encoded_byte_size!(payload)
  rescue
    _error in [ArgumentError, ErlangError, Protocol.UndefinedError] -> nil
  end

  def json_request_bytes(_payload), do: nil

  defp request_metadata(
         %__MODULE__{request_metadata: %RequestMetadata{} = metadata},
         _endpoint,
         payload
       ) do
    %RequestMetadata{metadata | request_bytes: json_request_bytes(payload)}
  end

  defp request_metadata(opts, _endpoint, payload) do
    %RequestMetadata{
      request_id: Map.get(opts, :request_id),
      client_request_id: Map.get(opts, :client_request_id),
      idempotency_key: Map.get(opts, :idempotency_key),
      client_ip: Map.get(opts, :client_ip),
      user_agent: Map.get(opts, :user_agent),
      originator: Map.get(opts, :originator),
      request_bytes: Map.get(opts, :request_bytes) || json_request_bytes(payload),
      upload_bytes: Map.get(opts, :upload_bytes),
      request_content_type: Map.get(opts, :request_content_type)
    }
  end

  defp retargeted_transport(%Transport{} = transport, endpoint, payload) do
    Transport.retarget(transport, endpoint, payload)
  end

  defp routing(opts, endpoint, payload) do
    {prompt_cache_key, prompt_cache_key_state} = prompt_cache_key(opts, endpoint, payload)

    %Routing{
      requested_model: Map.get(opts, :requested_model),
      effective_model: Map.get(opts, :effective_model),
      api_key_policy: Map.get(opts, :api_key_policy),
      file_affinity_assignment_id: Map.get(opts, :file_affinity_assignment_id),
      prompt_cache_key: prompt_cache_key,
      prompt_cache_key_state: prompt_cache_key_state,
      quota_decision: Map.get(opts, :quota_decision),
      reset_probe: reset_probe(Map.get(opts, :reset_probe)),
      reasoning_effort_decision: Map.get(opts, :reasoning_effort_decision),
      supports_reasoning_summary_parameter?: Map.get(opts, :supports_reasoning_summary_parameter?, true) != false,
      routing_attempt_metadata: Map.get(opts, :routing_attempt_metadata),
      routing_circuit_state: Map.get(opts, :routing_circuit_state),
      model_serving_mode_configured: Map.get(opts, :model_serving_mode_configured),
      model_serving_mode: Map.get(opts, :model_serving_mode),
      model_serving_mode_source: Map.get(opts, :model_serving_mode_source),
      use_responses_lite?: Map.get(opts, :use_responses_lite?, false) == true
    }
    |> validate_routing_model_serving_mode!()
  end

  defp reset_probe(%ResetProbe{} = reset_probe), do: reset_probe
  defp reset_probe(_value), do: nil

  defp validate_routing_model_serving_mode!(%Routing{} = routing) do
    case Routing.model_serving_mode_snapshot(routing) do
      nil ->
        routing

      snapshot ->
        routing
        |> Map.put(:model_serving_mode_configured, nil)
        |> Map.put(:model_serving_mode, nil)
        |> Map.put(:model_serving_mode_source, nil)
        |> Map.put(:use_responses_lite?, false)
        |> Routing.put_model_serving_mode(snapshot)
    end
  end

  defp payload_context(opts, payload) do
    PayloadContext.build(opts, CompactionTrigger.compaction_input_mode(payload))
    |> Map.put(:portable_full_history?, portable_full_history?(payload))
  end

  # A full history is portable when another account can serve it. Measured
  # directly against the provider, another account reads a `compaction`
  # checkpoint (findings#320) but drops a `reasoning` item's
  # `encrypted_content` without an error (findings#318): a move keeps the
  # compacted context and costs the model only its earlier reasoning. A request
  # that must keep that reasoning is pinned after reservation
  # (`Runtime.Dispatch.ContentFilterRetryPin`).
  defp portable_full_history?(%{"input" => input} = payload) do
    CompactionTrigger.compaction_input_mode(payload) == :full_history and
      (is_binary(input) or is_list(input)) and portable_history_input?(input)
  end

  defp portable_full_history?(_payload), do: false

  defp portable_history_input?(input) when is_binary(input), do: true
  defp portable_history_input?(input) when is_list(input), do: Enum.all?(input, &portable_history_item?/1)

  # Completed native collaboration calls replay on either account with their
  # client-authored result. Only the outer ciphertext is exempt: the recursive
  # ownership scan still refuses constraints in any additional field.
  defp portable_history_item?(%{"type" => "function_call", "namespace" => "collaboration", "name" => name, "status" => "completed", "encrypted_content" => cipher} = item)
       when name in ["send_message", "spawn_agent", "followup_task"] and is_binary(cipher) do
    if nonblank_tool_field?(cipher) and completed_tool_replay?(item),
      do: not upstream_bound_input?(Map.delete(item, "encrypted_content")),
      else: not upstream_bound_input?(item)
  end

  defp portable_history_item?(item), do: not upstream_bound_input?(item)

  # The provider's `compaction` checkpoint is portable: another account reads it.
  # A direct probe counted the same input tokens for a checkpoint on the
  # producing and on another account, and the other account recalled a fact
  # planted only in it (findings#320); production served the same checkpoint on
  # two accounts of one Pool, over the released client's HTTPS fallback, after
  # the websocket had pinned it to the exhausted one (findings#206 row
  # 206-357). Only what it wraps besides its own encrypted payload can still
  # bind it.
  defp upstream_bound_input?(%{"type" => "compaction"} = item),
    do: item |> Map.drop(["type", "id", "encrypted_content"]) |> Map.values() |> upstream_bound_input?()

  # Recognized agent handoffs travel with full history across accounts, just
  # as they do on the client's HTTP fallback. Exempt only the known cipher;
  # extra fields on the envelope or either content part retain their fences.
  defp upstream_bound_input?(%{"type" => "agent_message"} = item) do
    if ContinuityPayload.v2_encrypted_handoff?(item) do
      [header, cipher] = item["content"]
      upstream_bound_fields?(Map.put(item, "content", [header, Map.delete(cipher, "encrypted_content")]))
    else
      upstream_bound_fields?(item)
    end
  end

  defp upstream_bound_input?(%{} = item) do
    upstream_bound_fields?(item)
  end

  defp upstream_bound_input?(items) when is_list(items),
    do: Enum.any?(items, &upstream_bound_input?/1)

  defp upstream_bound_input?(_value), do: false

  # A `reasoning` item's `encrypted_content` binds nothing: another account
  # accepts the item and drops it (input tokens as without it, and the model
  # reasons again; findings#318), so a move loses that reasoning but never
  # fails the request. Any other encrypted content stays bound.
  defp upstream_bound_fields?(item) do
    Map.get(item, "type") in ["item_reference", "compaction_trigger"] or
      Map.has_key?(item, "file_id") or
      (Map.has_key?(item, "encrypted_content") and Map.get(item, "type") != "reasoning") or
      Enum.any?(Map.values(item), &upstream_bound_input?/1)
  end

  defp usage_authentication(opts) do
    %UsageAuthentication{
      authorization_header: Map.get(opts, :authorization_header) || Map.get(opts, "authorization_header"),
      chatgpt_account_id: Map.get(opts, :chatgpt_account_id) || Map.get(opts, "chatgpt_account_id")
    }
  end

  defp extra(opts) do
    Map.drop(opts, @known_opt_keys)
  end

  defp apply_file_bridge_updates(%__MODULE__{} = options, updates) do
    {transport_updates, file_bridge_updates} = Keyword.split(updates, [:route_class])

    options
    |> maybe_put_transport(transport_updates)
    |> maybe_put_file_bridge(file_bridge_updates)
  end

  defp maybe_put_transport(%__MODULE__{} = options, []), do: options
  defp maybe_put_transport(%__MODULE__{} = options, updates), do: put_transport(options, updates)

  defp maybe_put_file_bridge(%__MODULE__{} = options, []), do: options

  defp maybe_put_file_bridge(%__MODULE__{} = options, updates),
    do: put_file_bridge(options, updates)

  defp safe_client_request_id(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.slice(0, 160)
    |> case do
      "" -> nil
      value -> value
    end
  end

  defp safe_client_request_id(_value), do: nil

  # The routing copy is the key's digest or nil; the state keeps why it is nil,
  # so a key the client sent is never reported as absent (findings#255 rows
  # 255-80 and 255-81): a route outside `@prompt_cache_key_routes` (compact,
  # file, GET, websocket) and every retarget take no seed whatever the body
  # carries. Only the state crosses into metadata, never the key.
  defp prompt_cache_key(opts, endpoint, payload) do
    if prompt_cache_key_route?(opts, endpoint, payload) do
      payload
      |> Map.get("prompt_cache_key")
      |> normalized_prompt_cache_key()
    else
      {nil, :route_excluded}
    end
  end

  defp prompt_cache_key_route?(opts, endpoint, payload) do
    route_endpoint =
      Normalization.safe_endpoint(Map.get(opts, :openai_source_endpoint)) || endpoint

    route_endpoint in @prompt_cache_key_routes and
      post_request?(Map.get(opts, :request_method) || Map.get(opts, "request_method")) and
      Transport.route_class(opts, endpoint, payload) != "proxy_websocket"
  end

  defp post_request?(nil), do: true

  defp post_request?(method) when is_atom(method),
    do: method |> Atom.to_string() |> post_request?()

  defp post_request?(method) when is_binary(method), do: String.upcase(method) == "POST"
  defp post_request?(_method), do: false

  defp normalized_prompt_cache_key(nil), do: {nil, :absent}

  defp normalized_prompt_cache_key(value) when is_binary(value) do
    canonical = String.trim(value)

    cond do
      canonical == "" ->
        {nil, :blank}

      byte_size(canonical) > @prompt_cache_key_max_bytes ->
        {nil, :oversized}

      true ->
        {:crypto.hash(:sha256, canonical) |> Base.encode16(case: :lower), :present}
    end
  end

  defp normalized_prompt_cache_key(_value), do: {nil, :invalid}

  defp reasoning_effort_metadata_envelope(snapshot) when is_map(snapshot) do
    snapshot =
      snapshot
      |> Map.take(~w(policy_mode configured_effort requested_effort applied_effort effective_effort source rewrite))
      |> Enum.reject(fn {_key, value} ->
        is_nil(value) or (is_binary(value) and String.trim(value) == "")
      end)
      |> Map.new()

    if snapshot == %{}, do: %{}, else: %{"reasoning" => snapshot}
  end

  defp reasoning_effort_metadata_envelope(_snapshot), do: %{}
end
