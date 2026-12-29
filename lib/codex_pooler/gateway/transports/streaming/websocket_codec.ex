defmodule CodexPooler.Gateway.Transports.Streaming.WebsocketCodec do
  @moduledoc """
  Conversion helpers for Codex public websocket frames and upstream stream data.
  """

  alias CodexPooler.Accounting.ClientRetry
  alias CodexPooler.Gateway.Contracts
  alias CodexPooler.Gateway.OpenAICompatibility.Error
  alias CodexPooler.Gateway.OpenAICompatibility.Responses
  alias CodexPooler.Gateway.Payloads.CompactionTrigger
  alias CodexPooler.Gateway.Payloads.DeterministicDigest
  alias CodexPooler.Gateway.Payloads.InputShape
  alias CodexPooler.Gateway.Payloads.NativeCodexTurnMetadata
  alias CodexPooler.Gateway.Payloads.NativeContentFilterRetry
  alias CodexPooler.Gateway.Payloads.NativeMailboxContinuation
  alias CodexPooler.Gateway.Payloads.NativeTurnContinuation
  alias CodexPooler.Gateway.Payloads.PayloadNormalizer
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Payloads.RequestOptions.CompactionProjectionContext
  alias CodexPooler.Gateway.Payloads.StrictSchema
  alias CodexPooler.Gateway.Payloads.ToolResultShape
  alias CodexPooler.Gateway.Payloads.WebsocketTurnIdentity
  alias CodexPooler.Gateway.Runtime.Streaming.BufferTelemetry
  alias CodexPooler.Gateway.Transports.Streaming.PreparedWebsocketFrame
  alias CodexPooler.Gateway.Transports.Streaming.PreparedWebsocketFrame.Capability
  alias CodexPooler.Gateway.Transports.Streaming.PreparedWebsocketFrame.ValidationClaim
  alias CodexPooler.Gateway.Transports.Streaming.RuntimeAdmissionProof
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.Websocket.NativeReplayAdmission
  alias CodexPooler.RouteClass

  @type decode_error :: :invalid_json | :not_object
  @type decoded_payload :: {:ok, map()} | {:error, decode_error()}
  @type gateway_error :: Contracts.gateway_error()
  @type gateway_call_result :: {:ok, Contracts.gateway_result()} | {:error, gateway_error()}
  @type deliver_result :: :ok | {:error, gateway_error()}
  @type stream_id_result :: :omitted | {:ok, String.t()} | {:error, gateway_error()}
  @type coerced_request :: %{
          required(:endpoint) => String.t(),
          required(:payload) => map(),
          required(:request_options) => RequestOptions.t(),
          optional(:result_adapter) => (gateway_call_result() -> gateway_call_result())
        }
  @type prepared_result :: {:ok, PreparedWebsocketFrame.t()} | {:error, gateway_error()}

  @stream_id_pattern ~r/\A[A-Za-z0-9_.-]+\z/
  @prepared_frame_salt "gateway websocket prepared frame v1"
  @prepared_validation_salt "gateway websocket payload validation v1"
  @validation_claim_version 1
  @native_validation_families [:strict_schema, :input_shape, :payload]
  @canonical_metadata_key "x-codex-turn-metadata"

  @spec decode_payload(binary()) :: decoded_payload()
  def decode_payload(payload) when is_binary(payload) do
    case CodexPooler.JSON.decode(payload) do
      {:ok, decoded} when is_map(decoded) ->
        {:ok, decoded}

      {:ok, _decoded} ->
        {:error, :not_object}

      {:error, _reason} ->
        {:error, :invalid_json}
    end
  end

  @doc """
  Prepares a client frame, given as its text or as what `decode_payload/1`
  made of it, so a caller that already parsed a large frame need not parse it
  again.
  """
  @spec prepare_frame(binary() | decoded_payload(), RequestOptions.t(), (binary() -> any())) :: prepared_result()
  def prepare_frame(raw_payload, %RequestOptions{} = opts, push_frame)
      when is_binary(raw_payload) and is_function(push_frame, 1),
      do: raw_payload |> decode_payload() |> prepare_frame(opts, push_frame)

  def prepare_frame({:ok, payload}, %RequestOptions{} = opts, push_frame)
      when is_map(payload) and is_function(push_frame, 1) do
    with {:ok, prepared} <- prepare_decoded_frame(payload, opts, push_frame),
         {:ok, completed_validations} <- validate_before_seal(prepared),
         {:ok, prepared} <- put_native_request_claim(prepared) do
      prepared = seal_prepared_frame(prepared, completed_validations)
      notify_preparation_observer(prepared.request_options)
      {:ok, prepared}
    end
  end

  def prepare_frame({:error, :not_object}, _opts, _push_frame), do: {:error, Error.invalid_request("websocket message must be a JSON object")}
  def prepare_frame({:error, :invalid_json}, _opts, _push_frame), do: {:error, Error.invalid_request("websocket message must be valid JSON")}

  def prepare_frame(_raw_payload, _opts, _push_frame) do
    {:error, Error.invalid_request("websocket message must be a text JSON frame")}
  end

  defp prepare_decoded_frame(%{"type" => "response.processed"} = payload, opts, _push_frame) do
    with :ok <- validate_response_processed(payload) do
      {:ok,
       %PreparedWebsocketFrame{
         variant: :response_processed,
         endpoint: "/backend-api/codex/responses",
         payload: payload,
         request_options: websocket_request_options(opts, payload)
       }}
    end
  end

  defp prepare_decoded_frame(%{"type" => type}, _opts, _push_frame)
       when type != "response.create" do
    {:error, Error.invalid_request("websocket message type is not supported", "type")}
  end

  defp prepare_decoded_frame(%{"generate" => false} = payload, opts, _push_frame) do
    with :ok <- validate_optional_model(payload) do
      {:ok,
       %PreparedWebsocketFrame{
         variant: :prewarm,
         endpoint: "/backend-api/codex/responses",
         payload: payload,
         request_options: websocket_request_options(opts, payload),
         semantic_turn_key: nil,
         turn_claim_key: nil
       }}
    end
  end

  defp prepare_decoded_frame(%{"type" => "response.create"} = payload, opts, push_frame) do
    with :ok <- validate_native_response_model(payload, opts),
         :ok <- validate_native_stream_flag(payload, opts),
         :ok <- validate_native_compaction_placement(payload, opts),
         {:ok, coerced} <- coerce_request(payload, opts, push_frame) do
      request_options = coerced.request_options

      {:ok,
       %PreparedWebsocketFrame{
         variant: response_create_variant(opts),
         endpoint: coerced.endpoint,
         payload: prepared_payload(coerced.payload, opts),
         request_options: request_options,
         semantic_turn_key: request_options.continuity.semantic_turn_key,
         turn_claim_key: request_options.continuity.turn_claim_key,
         result_adapter: Map.get(coerced, :result_adapter)
       }}
    end
  end

  defp prepare_decoded_frame(
         payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: false}} = opts,
         push_frame
       )
       when not is_map_key(payload, "type") do
    prepare_decoded_frame(Map.put(payload, "type", "response.create"), opts, push_frame)
  end

  defp prepare_decoded_frame(_payload, _opts, _push_frame) do
    {:error, Error.invalid_request("websocket message type is not supported", "type")}
  end

  defp validate_response_processed(%{"response_id" => response_id})
       when is_binary(response_id) do
    if String.trim(response_id) == "" do
      {:error, Error.invalid_request("response.processed requires response_id")}
    else
      :ok
    end
  end

  defp validate_response_processed(_payload),
    do: {:error, Error.invalid_request("response.processed requires response_id")}

  defp validate_native_response_model(
         _payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}
       ),
       do: :ok

  defp validate_native_response_model(%{"model" => model}, %RequestOptions{})
       when is_binary(model) do
    if String.trim(model) == "" do
      {:error, Error.invalid_request("model is required", "model")}
    else
      :ok
    end
  end

  defp validate_native_response_model(_payload, %RequestOptions{}),
    do: {:error, Error.invalid_request("model is required", "model")}

  # The provider websocket answers an explicit `stream: false` with a 400
  # invalid_request_error, so it is rejected before admission or accounting.
  # An omitted flag still relays; compaction frames keep their bridge rules.
  defp validate_native_stream_flag(
         _payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}
       ),
       do: :ok

  defp validate_native_stream_flag(%{"stream" => false} = payload, %RequestOptions{}) do
    if compaction_trigger_frame?(payload) do
      :ok
    else
      {:error, Error.invalid_request("stream must be true for websocket responses", "stream")}
    end
  end

  defp validate_native_stream_flag(_payload, %RequestOptions{}), do: :ok

  defp compaction_trigger_frame?(%{"input" => input}) when is_list(input),
    do: Enum.any?(input, &match?(%{"type" => "compaction_trigger"}, &1))

  defp compaction_trigger_frame?(_payload), do: false

  defp validate_optional_model(payload) do
    case Map.fetch(payload, "model") do
      :error ->
        :ok

      {:ok, model} when is_binary(model) ->
        if String.trim(model) == "",
          do: {:error, Error.invalid_request("model is required", "model")},
          else: :ok

      {:ok, _invalid} ->
        {:error, Error.invalid_request("model is required", "model")}
    end
  end

  defp validate_native_compaction_placement(
         _payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}
       ),
       do: :ok

  defp validate_native_compaction_placement(%{"input" => input} = payload, %RequestOptions{})
       when is_list(input) do
    if Enum.any?(input, &match?(%{"type" => "compaction_trigger"}, &1)) do
      case CompactionTrigger.prepare_bridge(
             "/backend-api/codex/responses",
             Map.put(payload, "stream", true)
           ) do
        {:error, reason} -> {:error, reason}
        _valid -> :ok
      end
    else
      :ok
    end
  end

  defp validate_native_compaction_placement(_payload, %RequestOptions{}), do: :ok

  defp validate_before_seal(%PreparedWebsocketFrame{
         variant: :native_response_create,
         payload: payload,
         request_options: request_options
       }) do
    with :ok <- StrictSchema.validate(payload),
         :ok <- InputShape.validate(payload),
         :ok <- PayloadNormalizer.validate(payload, request_options) do
      {:ok, @native_validation_families}
    end
  end

  defp validate_before_seal(%PreparedWebsocketFrame{}), do: {:ok, []}

  @spec valid_prepared_frame?(PreparedWebsocketFrame.t()) :: boolean()
  def valid_prepared_frame?(
        %PreparedWebsocketFrame{
          provenance: %{
            frame: token,
            validation: %ValidationClaim{} = validation_claim,
            capability: %Capability{server: capability_server, reference: capability_reference} = capability
          }
        } = prepared
      )
      when is_binary(token) and is_pid(capability_server) and is_reference(capability_reference) do
    valid_signed_digest?(
      @prepared_frame_salt,
      token,
      prepared_frame_digest(prepared, validation_claim, capability)
    )
  end

  def valid_prepared_frame?(_prepared), do: false

  @spec validate_prepared_frame(PreparedWebsocketFrame.t()) ::
          :ok | {:error, :consumed | :invalid}
  def validate_prepared_frame(
        %PreparedWebsocketFrame{provenance: %{frame: frame_token, capability: capability}} =
          prepared
      ) do
    if valid_prepared_frame?(prepared) do
      Capability.validate(capability, frame_token)
    else
      {:error, :invalid}
    end
  end

  def validate_prepared_frame(_prepared), do: {:error, :invalid}

  @spec consume_prepared_frame(PreparedWebsocketFrame.t()) ::
          {:ok, RuntimeAdmissionProof.t() | nil} | {:error, :consumed | :invalid}
  def consume_prepared_frame(
        %PreparedWebsocketFrame{
          provenance: %{frame: frame_token, capability: capability}
        } = prepared
      ) do
    if valid_prepared_frame?(prepared) do
      Capability.consume_for_dispatch(capability, frame_token)
    else
      {:error, :invalid}
    end
  end

  def consume_prepared_frame(_prepared), do: {:error, :invalid}

  @doc """
  Marks a prepared frame as legitimately waiting in socket state.

  A parked capability refreshes its reclaim timer instead of stopping, so a
  frame queued behind an in-flight turn or held across an owner handoff still
  verifies when it is finally dequeued (findings#169). It is reclaimed when the
  process that sealed it exits.
  """
  @spec park_prepared_frame(PreparedWebsocketFrame.t()) :: :ok | {:error, :invalid}
  def park_prepared_frame(%PreparedWebsocketFrame{provenance: %{capability: capability}}),
    do: Capability.park(capability)

  def park_prepared_frame(%PreparedWebsocketFrame{}), do: {:error, :invalid}

  @doc """
  Reclaims the capability of a prepared frame the socket will never dispatch.

  Parking suppresses the capability's reclaim timer for as long as the frame is
  reachable from socket state (findings#169), and nothing re-arms it, so a frame
  the socket discards would otherwise keep its capability until the socket exits
  (findings#172). Releasing produces the same terminal state the timer produced
  before parking existed: the frame's digest still verifies while its capability
  is gone, which stays a retryable owner condition rather than a breach
  (findings#168). A consumed capability is left alone; it deliberately outlives
  dispatch.
  """
  @spec release_prepared_frame(PreparedWebsocketFrame.t()) ::
          :ok | {:error, :consumed | :invalid}
  def release_prepared_frame(%PreparedWebsocketFrame{provenance: %{capability: capability}}),
    do: Capability.release(capability)

  def release_prepared_frame(%PreparedWebsocketFrame{}), do: {:error, :invalid}

  @doc false
  @spec attach_native_compaction_admission(
          PreparedWebsocketFrame.t(),
          RequestOptions.NativeCompactionAdmission.t()
        ) ::
          {:ok, PreparedWebsocketFrame.t()}
          | {:error, :already_attached | :consumed | :invalid | :binding_mismatch}
  def attach_native_compaction_admission(
        %PreparedWebsocketFrame{
          native_replay_binding: nil,
          request_options: %RequestOptions{native_compaction_admission: nil}
        } = prepared,
        %RequestOptions.NativeCompactionAdmission{} = admission
      ) do
    request_options =
      prepared.request_options
      |> RequestOptions.put_continuity(request_claim_key: prepared.turn_claim_key)
      |> then(&%{&1 | native_compaction_admission: admission})

    with true <- valid_prepared_frame?(prepared),
         {:ok, _digest} <-
           RequestOptions.native_compaction_admission_digest(request_options, prepared.variant),
         :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
      {:ok,
       seal_prepared_frame(
         %{prepared | request_options: request_options},
         prepared.provenance.validation.completed
       )}
    else
      {:error, :invalid_input} ->
        _consumed = Capability.consume(prepared.provenance.capability, prepared.provenance.frame)
        {:error, :binding_mismatch}

      {:error, reason} ->
        {:error, reason}

      false ->
        {:error, :invalid}
    end
  end

  def attach_native_compaction_admission(
        %PreparedWebsocketFrame{request_options: %RequestOptions{}},
        %RequestOptions.NativeCompactionAdmission{}
      ),
      do: {:error, :already_attached}

  def attach_native_compaction_admission(_prepared, _admission), do: {:error, :invalid}

  @spec attach_native_replay_admission(
          PreparedWebsocketFrame.t(),
          NativeReplayAdmission.Binding.t()
        ) ::
          {:ok, PreparedWebsocketFrame.t()}
          | {:error, :already_attached | :consumed | :invalid | :binding_mismatch}
  def attach_native_replay_admission(
        %PreparedWebsocketFrame{
          variant: :native_response_create,
          native_replay_binding: nil,
          request_options: %RequestOptions{native_compaction_admission: nil}
        } = prepared,
        %NativeReplayAdmission.Binding{} = binding
      ) do
    with true <- valid_prepared_frame?(prepared),
         true <- replay_binding_matches?(prepared, binding),
         {:ok, _digest} <- NativeReplayAdmission.binding_digest(binding),
         :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
      {:ok,
       seal_prepared_frame(
         %{prepared | native_replay_binding: binding},
         prepared.provenance.validation.completed
       )}
    else
      false -> {:error, :binding_mismatch}
      {:error, :invalid_binding} -> {:error, :binding_mismatch}
      {:error, reason} -> {:error, reason}
    end
  end

  def attach_native_replay_admission(%PreparedWebsocketFrame{}, %NativeReplayAdmission.Binding{}),
    do: {:error, :already_attached}

  def attach_native_replay_admission(_prepared, _binding), do: {:error, :invalid}

  @spec attach_replay_intent(PreparedWebsocketFrame.t(), map(), non_neg_integer()) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid}
  def attach_replay_intent(%PreparedWebsocketFrame{} = prepared, authorization, generation)
      when is_map(authorization) and is_integer(generation) and generation >= 0 do
    request_options =
      RequestOptions.put_runtime_context(prepared.request_options,
        replay_authorization_binding: authorization,
        replay_generation: generation
      )

    with true <- valid_prepared_frame?(prepared),
         :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
      {:ok,
       seal_prepared_frame(
         %{prepared | request_options: request_options},
         prepared.provenance.validation.completed
       )}
    else
      false -> {:error, :invalid}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec attach_replay_intent(PreparedWebsocketFrame.t(), map(), map()) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid}
  def attach_replay_intent(%PreparedWebsocketFrame{} = prepared, authorization, lifecycle)
      when is_map(authorization) and is_map(lifecycle) do
    generation = Map.get(lifecycle, :replay_generation)

    if is_integer(generation) and generation >= 0 do
      request_options =
        RequestOptions.put_runtime_context(prepared.request_options,
          replay_authorization_binding: authorization,
          replay_lifecycle_binding: lifecycle,
          replay_generation: generation
        )

      with true <- valid_prepared_frame?(prepared),
           :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
        {:ok,
         seal_prepared_frame(
           %{prepared | request_options: request_options},
           prepared.provenance.validation.completed
         )}
      else
        false -> {:error, :invalid}
        {:error, reason} -> {:error, reason}
      end
    else
      {:error, :invalid}
    end
  end

  def attach_replay_intent(_prepared, _authorization, _generation), do: {:error, :invalid}

  @doc """
  Carries the replay claim of the anchored request a full-history resend
  repeats.

  The runtime preflight found the armed request's anchor-free witness among
  this frame's alternates (`WebsocketTurnIdentity.replay_claim_alternates/2`),
  so the frame is that request resent without its anchor. Every later owner,
  provisional and admission check compares the replay claim byte for byte, so
  the frame takes the armed request's claim before any of them runs
  (findings#232 row 232-160). Only an unanchored frame that has alternates can
  be rebound.
  """
  @spec rebind_replay_claim(PreparedWebsocketFrame.t(), <<_::256>>) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid | :binding_mismatch}
  def rebind_replay_claim(
        %PreparedWebsocketFrame{
          variant: :native_response_create,
          native_replay_binding: nil,
          native_client_retry_witness: %{alternates: [_first | _rest]},
          request_options: %RequestOptions{continuity: %{previous_response_id: nil}} = request_options
        } = prepared,
        replay_claim_digest
      )
      when is_binary(replay_claim_digest) and byte_size(replay_claim_digest) == 32 do
    request_options = RequestOptions.put_continuity(request_options, replay_claim_digest: replay_claim_digest)

    with true <- valid_prepared_frame?(prepared),
         :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
      {:ok,
       seal_prepared_frame(
         %{prepared | replay_claim_digest: replay_claim_digest, request_options: request_options},
         prepared.provenance.validation.completed
       )}
    else
      false -> {:error, :invalid}
      {:error, reason} -> {:error, reason}
    end
  end

  def rebind_replay_claim(_prepared, _replay_claim_digest), do: {:error, :binding_mismatch}

  @doc """
  A native turn frame that derived its turn's bare claim, re-keyed to the
  steered claim of its full-history progress: the gateway found the bare claim
  held by a request of the turn that recorded a DIFFERENT progress, which no
  retry of that request can have, so this frame is a later request of the turn
  the user steered in (findings#206 row 206-412). Only a frame whose own claim
  is still the bare turn claim can be re-keyed.
  """
  @spec steered_turn_claim(PreparedWebsocketFrame.t()) :: {:ok, <<_::256>>, String.t()} | :none
  def steered_turn_claim(%PreparedWebsocketFrame{
        variant: :native_response_create,
        payload: payload,
        semantic_turn_key: <<_::256>> = semantic_turn_key,
        turn_claim_key: turn_claim_key,
        request_options:
          %RequestOptions{
            native_compaction_admission: nil,
            transport: %{transport: "websocket"},
            payload_context: %{compaction_trigger_bridge?: false},
            openai_compatibility: %{public_openai_responses_stream: false},
            continuity: %{request_claim_key: turn_claim_key},
            extra: %{native_turn_progress: <<_::256>> = progress}
          } = request_options
      })
      when is_binary(turn_claim_key) do
    if NativeTurnContinuation.request_kind(payload, request_options) == "turn" and NativeTurnContinuation.turn_role(payload) == :opening,
      do: {:ok, progress, WebsocketTurnIdentity.steered_claim_key(semantic_turn_key, progress)},
      else: :none
  end

  def steered_turn_claim(%PreparedWebsocketFrame{}), do: :none

  @spec rebind_steered_turn_claim(PreparedWebsocketFrame.t(), String.t()) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid | :binding_mismatch}
  def rebind_steered_turn_claim(%PreparedWebsocketFrame{request_options: %RequestOptions{} = request_options} = prepared, steered_claim)
      when is_binary(steered_claim) do
    case steered_turn_claim(prepared) do
      {:ok, _progress, ^steered_claim} ->
        reseal_runtime_frame(prepared, RequestOptions.put_continuity(request_options, request_claim_key: steered_claim))

      _other ->
        {:error, :binding_mismatch}
    end
  end

  def rebind_steered_turn_claim(_prepared, _steered_claim), do: {:error, :binding_mismatch}

  @spec reseal_runtime_frame(PreparedWebsocketFrame.t(), RequestOptions.t()) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, :consumed | :invalid}
  def reseal_runtime_frame(%PreparedWebsocketFrame{} = prepared, %RequestOptions{} = options) do
    with true <- valid_prepared_frame?(prepared),
         :ok <- Capability.consume(prepared.provenance.capability, prepared.provenance.frame) do
      {:ok,
       seal_prepared_frame(
         %{prepared | request_options: options},
         prepared.provenance.validation.completed
       )}
    else
      false -> {:error, :invalid}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec replay_eligible?(PreparedWebsocketFrame.t()) :: boolean()
  def replay_eligible?(%PreparedWebsocketFrame{
        variant: :native_response_create,
        endpoint: endpoint,
        semantic_turn_key: semantic,
        replay_claim_digest: replay,
        payload: payload,
        request_options:
          %RequestOptions{
            transport: %{websocket_owner: %{enabled?: true}, upstream_websocket_bridge?: false},
            openai_compatibility: %{public_openai_responses_stream: false}
          } = options
      })
      when is_binary(semantic) and byte_size(semantic) == 32 and
             is_binary(replay) and byte_size(replay) == 32 do
    if endpoint == "/backend-api/codex/responses/compact" or options.payload_context.compaction_trigger_bridge?,
      do: projected_native_compaction_retry?(endpoint, options),
      else: ordinary_native_tool_continuation?(payload, options) or replay_request_kind?(payload, options)
  end

  def replay_eligible?(%PreparedWebsocketFrame{}), do: false

  # A bridged compaction, and any frame on the compact route, is eligible by
  # its own rule alone: only its
  # full-history form on the native websocket, the form the client resends a
  # compaction it did not complete in (`projected_native_compaction_retry?/2`).
  # An anchored compaction is never eligible (findings#270 row 270-358): its
  # anchor binds it to the connection that produced the response it names,
  # and the owner admits it through its runtime proof. It used to be
  # ineligible only because the bridged frame kept no turn metadata of its
  # own to read a kind from, and a tool output it carried could still make it
  # an ordinary continuation under the kind of the socket's upgrade; with the
  # client's metadata back on the bridged frame (row 270-368) its kind
  # `compaction` would make every compaction eligible.

  @spec prevalidated_request?(
          map(),
          RequestOptions.t(),
          ValidationClaim.t() | term(),
          ValidationClaim.family()
        ) :: boolean()
  def prevalidated_request?(
        payload,
        %RequestOptions{} = request_options,
        %ValidationClaim{
          version: @validation_claim_version,
          completed: completed,
          token: token
        },
        family
      )
      when is_map(payload) and is_list(completed) and is_binary(token) and
             family in @native_validation_families do
    completed == @native_validation_families and family in completed and
      valid_signed_digest?(
        @prepared_validation_salt,
        token,
        validation_claim_digest(payload, request_options, completed)
      )
  end

  def prevalidated_request?(_payload, %RequestOptions{}, _claim, _family), do: false

  defp seal_prepared_frame(%PreparedWebsocketFrame{} = prepared, completed_validations)
       when completed_validations in [[], @native_validation_families] do
    validation_claim = %ValidationClaim{
      version: @validation_claim_version,
      completed: completed_validations,
      token:
        sign_digest(
          @prepared_validation_salt,
          validation_claim_digest(
            prepared.payload,
            prepared.request_options,
            completed_validations
          )
        )
    }

    capability = Capability.issue()

    frame_token =
      sign_digest(
        @prepared_frame_salt,
        prepared_frame_digest(prepared, validation_claim, capability)
      )

    binding_digest = runtime_admission_binding_digest(prepared)

    :ok =
      Capability.seal(capability, frame_token, binding_digest, runtime_admission_kind(prepared))

    %{
      prepared
      | provenance: %{frame: frame_token, validation: validation_claim, capability: capability}
    }
  end

  # `request_options.native_compaction_reservation` is deliberately absent from
  # both signed bases. It is socket-local scheduling state, not admission
  # authority: the socket writes it to itself to remember "re-attempt this
  # reservation once the active turn drains", its only reader re-runs
  # `reserve_owner_capability/5` from scratch, and every authority-bearing part
  # of it is already covered here (the turn metadata and phase are derived from
  # the signed `payload` and `payload_context`; the control ref is a fresh
  # `make_ref/0` used for trace correlation). The authority is
  # `native_compaction_admission`, which the owner issues and which is bound
  # into the capability through `runtime_admission_binding_digest/1` and redeemed
  # at dispatch — that one stays signed. Signing the reservation instead broke
  # the frame's own token, because the write happens after the seal and only the
  # dequeue route unwinds it (findings#168).
  defp prepared_frame_digest(
         %PreparedWebsocketFrame{} = prepared,
         validation_claim,
         capability
       ) do
    {capability_server, capability_reference} = Capability.digest_identity(capability)

    digest_term({
      prepared.variant,
      prepared.endpoint,
      prepared.payload,
      prepared.semantic_turn_key,
      prepared.turn_claim_key,
      prepared.replay_claim_digest,
      prepared.native_replay_binding,
      prepared.native_client_retry_witness,
      prepared.request_options.continuity.request_claim_key,
      prepared.request_options.continuity.replay_claim_digest,
      prepared_session_authorization(prepared.request_options),
      prepared.request_options.runtime.api_key_runtime_epoch,
      prepared.request_options.native_client_retry_witness,
      prepared.request_options.runtime.replay_authorization_binding,
      prepared.request_options.runtime.replay_lifecycle_binding,
      prepared.request_options.runtime.replay_generation,
      prepared.request_options.native_compaction_admission,
      prepared.request_options.transport.websocket_delivery_mode,
      validation_claim,
      capability_server,
      capability_reference,
      is_function(prepared.result_adapter, 1)
    })
  end

  defp prepared_session_authorization(%RequestOptions{
         continuity: %{
           codex_session: %{
             id: session_id,
             pool_id: pool_id,
             api_key_id: api_key_id,
             status: status
           }
         }
       }) do
    {session_id, pool_id, api_key_id, status}
  end

  defp prepared_session_authorization(%RequestOptions{continuity: %{codex_session: nil}}),
    do: nil

  defp prepared_session_authorization(%RequestOptions{continuity: %{codex_session: session}}),
    do: session

  defp validation_claim_digest(payload, %RequestOptions{} = request_options, completed) do
    digest_term({
      @validation_claim_version,
      completed,
      payload,
      request_options.transport.transport,
      request_options.transport.upstream_endpoint,
      request_options.transport.websocket_delivery_mode,
      request_options.payload_context,
      request_options.native_compaction_admission,
      # No `native_compaction_reservation` here either: no validation family
      # reads it, so a deferral cannot change which validations were completed.
      RequestOptions.use_responses_lite?(request_options),
      RequestOptions.OpenAICompatibility.translated_responses_surface?(request_options.openai_compatibility)
    })
  end

  @spec runtime_admission_binding_digest(PreparedWebsocketFrame.t()) :: <<_::256>> | nil
  def runtime_admission_binding_digest(%PreparedWebsocketFrame{} = prepared) do
    case prepared.native_replay_binding do
      %NativeReplayAdmission.Binding{} = binding ->
        case NativeReplayAdmission.binding_digest(binding) do
          {:ok, digest} -> digest
          {:error, :invalid_binding} -> :crypto.hash(:sha256, "invalid_native_replay_admission")
        end

      nil ->
        case RequestOptions.native_compaction_admission_digest(
               prepared.request_options,
               prepared.variant
             ) do
          {:ok, digest} -> digest
          :none -> nil
          {:error, :invalid_input} -> :crypto.hash(:sha256, "invalid_native_compaction_admission")
        end
    end
  end

  defp runtime_admission_kind(%PreparedWebsocketFrame{
         native_replay_binding: %NativeReplayAdmission.Binding{}
       }),
       do: :native_replay

  defp runtime_admission_kind(%PreparedWebsocketFrame{
         request_options: %{native_compaction_admission: admission}
       })
       when not is_nil(admission), do: :native_compaction

  defp runtime_admission_kind(%PreparedWebsocketFrame{}), do: nil

  defp replay_binding_matches?(prepared, binding),
    do:
      digest_match?(prepared.semantic_turn_key, binding.semantic_turn_digest) and
        digest_match?(prepared.replay_claim_digest, binding.replay_claim_digest)

  defp digest_match?(left, right)
       when is_binary(left) and is_binary(right) and byte_size(left) == 32 and
              byte_size(right) == 32,
       do: Plug.Crypto.secure_compare(left, right)

  defp digest_match?(_left, _right), do: false

  # The term holds the whole request, and one turn takes about ten of these.
  defp digest_term(term), do: DeterministicDigest.sha256(term)

  defp sign_digest(salt, digest) do
    :crypto.mac(:hmac, :sha256, provenance_key(salt), digest)
  end

  defp valid_signed_digest?(salt, token, expected_digest) do
    expected_token = sign_digest(salt, expected_digest)

    byte_size(token) == byte_size(expected_token) and
      Plug.Crypto.secure_compare(token, expected_token)
  end

  defp provenance_key(salt) do
    :crypto.hash(:sha256, secret_key_base() <> <<0>> <> salt)
  end

  defp secret_key_base do
    :codex_pooler
    |> Application.fetch_env!(CodexPoolerWeb.Endpoint)
    |> Keyword.fetch!(:secret_key_base)
  end

  defp response_create_variant(%RequestOptions{
         openai_compatibility: %{public_openai_responses_stream: true}
       }),
       do: :public_response_create

  defp response_create_variant(%RequestOptions{}), do: :native_response_create

  defp prepared_payload(
         payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}
       ),
       do: payload

  defp prepared_payload(payload, %RequestOptions{}) do
    payload
    |> Map.drop(["turn_id", "request_id"])
    |> scrub_client_metadata_turn_id()
  end

  defp scrub_client_metadata_turn_id(%{"client_metadata" => client_metadata} = payload)
       when is_map(client_metadata) do
    client_metadata =
      client_metadata
      |> Map.delete("turn_id")
      |> scrub_canonical_metadata_turn_id()

    Map.put(payload, "client_metadata", client_metadata)
  end

  defp scrub_client_metadata_turn_id(payload), do: payload

  defp scrub_canonical_metadata_turn_id(%{"x-codex-turn-metadata" => metadata} = client_metadata)
       when is_map(metadata) do
    Map.put(client_metadata, "x-codex-turn-metadata", Map.delete(metadata, "turn_id"))
  end

  defp scrub_canonical_metadata_turn_id(%{"x-codex-turn-metadata" => encoded} = client_metadata)
       when is_binary(encoded) do
    case CodexPooler.JSON.decode(encoded) do
      {:ok, metadata} when is_map(metadata) ->
        Map.put(
          client_metadata,
          "x-codex-turn-metadata",
          metadata |> Map.delete("turn_id") |> CodexPooler.JSON.encode!()
        )

      _validated_earlier ->
        client_metadata
    end
  end

  defp scrub_canonical_metadata_turn_id(client_metadata), do: client_metadata

  defp websocket_request_options(%RequestOptions{} = opts, payload) do
    opts
    |> RequestOptions.for_payload("/backend-api/codex/responses", payload)
    |> RequestOptions.put_transport(
      transport: "websocket",
      upstream_endpoint: "/backend-api/codex/responses",
      route_class: RouteClass.proxy_websocket()
    )
  end

  defp notify_preparation_observer(%RequestOptions{
         extra: %{websocket_preparation_observer: observer}
       })
       when is_function(observer, 0),
       do: observer.()

  defp notify_preparation_observer(%RequestOptions{}), do: :ok

  @spec stream_id(term()) :: stream_id_result()
  def stream_id(payload) when is_binary(payload) do
    case decode_payload(payload) do
      {:ok, decoded} -> stream_id(decoded)
      {:error, _reason} -> :omitted
    end
  end

  def stream_id(%{} = payload) do
    case Map.fetch(payload, "stream_id") do
      :error -> :omitted
      {:ok, value} -> validate_stream_id(value)
    end
  end

  def stream_id(_payload), do: :omitted

  @spec deliver_result(map(), (binary() -> any())) :: deliver_result()
  def deliver_result(%{stale_generation?: true}, _push_frame), do: :ok

  def deliver_result(%{websocket_stream: stream}, _push_frame) do
    stream.()
    |> normalize_websocket_stream_result()
  end

  def deliver_result(%{websocket_messages: messages}, push_frame) do
    Enum.each(messages, fn message -> push_frame.(CodexPooler.JSON.encode!(message)) end)
    :ok
  end

  def deliver_result(%{raw_body: body}, push_frame) do
    push_frame.(body)
    :ok
  end

  def deliver_result(%{body: body}, push_frame) do
    push_frame.(CodexPooler.JSON.encode!(body))
    :ok
  end

  defp normalize_websocket_stream_result(:ok), do: :ok
  defp normalize_websocket_stream_result({:ok, _result}), do: :ok

  defp normalize_websocket_stream_result({:error, %{status: status, code: code, message: message}} = error)
       when is_integer(status) and status > 0 and (is_binary(code) or is_atom(code)) and
              is_binary(message),
       do: error

  defp normalize_websocket_stream_result(_result) do
    {:error,
     %{
       status: 502,
       code: "websocket_stream_error",
       message: "websocket stream failed"
     }}
  end

  @spec warmup_result() :: map()
  def warmup_result do
    response = %{"id" => "", "usage" => nil, "end_turn" => true}

    %{
      websocket_messages: [
        %{"type" => "response.created", "response" => response},
        %{"type" => "response.completed", "response" => response}
      ]
    }
  end

  @spec ack_result() :: map()
  def ack_result, do: %{websocket_messages: []}

  @spec response_writer(RequestOptions.t(), (binary() -> any())) ::
          nil | (binary() -> any())
  def response_writer(
        %RequestOptions{transport: %{websocket_writer: nil}},
        _push_frame
      ),
      do: nil

  def response_writer(%RequestOptions{} = request_options, push_frame)
      when is_function(push_frame, 1),
      do: namespace_restoring_writer(push_frame, request_options)

  @spec coerce_request(map(), RequestOptions.t(), (binary() -> any())) ::
          {:ok, coerced_request()} | {:error, gateway_error()}
  def coerce_request(payload, %RequestOptions{} = opts, push_frame)
      when is_map(payload) and is_function(push_frame, 1) do
    with {:ok, coerced} <- coerce_response_payload(payload, opts),
         {:ok, turn_identity} <- native_turn_identity(payload, opts) do
      request_options =
        coerced
        |> request_options(push_frame)
        |> maybe_put_backend_turn_state(coerced.endpoint, coerced.payload)
        |> put_native_turn_identity(turn_identity)

      {:ok, %{coerced | request_options: request_options}}
    end
  end

  defp native_turn_identity(
         _payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}
       ),
       do: {:ok, :missing}

  defp native_turn_identity(%{"type" => "response.create"} = payload, %RequestOptions{} = opts) do
    case WebsocketTurnIdentity.resolve(payload, turn_claim_scope(payload, opts)) do
      {:ok, identity} -> {:ok, identity}
      :missing -> {:ok, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  defp native_turn_identity(_payload, %RequestOptions{}), do: {:ok, :missing}

  # A websocket frame always carries the canonical document, so the thread scope
  # is available here whenever the client sends one; a frame without it keeps
  # the session scope, which is what this call passed before findings#250.
  defp turn_claim_scope(payload, %RequestOptions{continuity: %{codex_session: session}} = opts)
       when is_map(session) do
    WebsocketTurnIdentity.claim_scope(session, NativeTurnContinuation.thread_identity(payload, opts))
  end

  defp turn_claim_scope(_payload, %RequestOptions{}), do: nil

  @doc """
  The claim scope this frame's native turn identity is derived under.

  Every other derivation of the same frame's semantic turn key (the native
  compaction admission binding among them) must use this scope, or it names a
  different turn than the continuity key the frame is sealed and persisted
  with (findings#225, row 225-90).
  """
  @spec native_turn_claim_scope(map(), RequestOptions.t()) :: String.t() | nil
  def native_turn_claim_scope(payload, %RequestOptions{} = opts) when is_map(payload),
    do: turn_claim_scope(payload, opts)

  @doc """
  The durable claim of a turn opening or resume admitted after compaction.
  The runtime proof must not replace this identity: an identical resend on
  another connection derives the same claim and is judged by the durable
  successor policy instead of dispatching under an unrelated generated id.
  """
  @spec post_compaction_resume_claim(map(), RequestOptions.t()) :: String.t() | nil
  def post_compaction_resume_claim(
        payload,
        %RequestOptions{continuity: %{semantic_turn_key: semantic_turn_key}} = options
      )
      when is_map(payload) and is_binary(semantic_turn_key) do
    case NativeTurnContinuation.turn_role(payload) do
      :opening ->
        # Runtime dispatch may already have projected client metadata away.
        # Reuse the identity sealed from the original frame before coercion.
        options.continuity.turn_claim_key

      {:post_compaction_resume, anchor} ->
        if post_compaction_resume?(payload, options),
          do: WebsocketTurnIdentity.resume_claim_key(semantic_turn_key, anchor)

      _other ->
        nil
    end
  end

  def post_compaction_resume_claim(_payload, %RequestOptions{}), do: nil

  @doc """
  The durable claim of a native compaction admitted through the owner's
  runtime proof, or nil for any other frame.

  It is the claim the same compaction's full-history resend derives
  (`WebsocketTurnIdentity.remote_compaction_claim_key/3`, bound to the
  compaction's own window from its turn metadata), so a client cut during the
  admitted compaction resends into the predecessor's claim and meets the
  resend policy instead of being served and billed a second time
  (findings#206 row 206-310), while the turn's next compaction, one window
  later, takes a claim of its own (findings#270 row 270-351).
  """
  @spec admitted_compaction_claim(String.t(), map(), RequestOptions.t()) :: String.t() | nil
  def admitted_compaction_claim(
        "/backend-api/codex/responses/compact",
        payload,
        %RequestOptions{
          native_compaction_admission: %RequestOptions.NativeCompactionAdmission{},
          continuity: %{semantic_turn_key: semantic_turn_key},
          payload_context: %{native_codex_turn_metadata: %NativeCodexTurnMetadata{request_kind: :compaction, window_id_digest: <<_::256>> = window}}
        }
      )
      when is_map(payload) and is_binary(semantic_turn_key) and byte_size(semantic_turn_key) == 32,
      do: WebsocketTurnIdentity.remote_compaction_claim_key(semantic_turn_key, window, payload)

  def admitted_compaction_claim(_endpoint, _payload, %RequestOptions{}), do: nil

  defp put_native_turn_identity(%RequestOptions{} = request_options, :missing),
    do: request_options

  defp put_native_turn_identity(%RequestOptions{} = request_options, identity) do
    RequestOptions.put_continuity(request_options,
      semantic_turn_key: identity.semantic_turn_key,
      turn_claim_key: identity.turn_claim_key
    )
  end

  defp put_native_request_claim(
         %PreparedWebsocketFrame{
           variant: :native_response_create,
           payload: payload,
           request_options: %RequestOptions{} = request_options,
           semantic_turn_key: semantic_turn_key,
           turn_claim_key: turn_claim_key
         } = prepared
       )
       when is_binary(semantic_turn_key) and is_binary(turn_claim_key) do
    request_claim_key = native_request_claim(prepared, request_options)

    with {:ok, replay_claim_digest} <-
           WebsocketTurnIdentity.replay_claim_digest(semantic_turn_key, payload),
         {:ok, witness_digest} <-
           resend_witness_digest(semantic_turn_key, payload, replay_claim_digest),
         {:ok, alternates, async_alternates, grown} <- replay_alternates(semantic_turn_key, payload) do
      request_options =
        RequestOptions.put_continuity(request_options,
          request_claim_key: request_claim_key,
          replay_claim_digest: replay_claim_digest
        )

      {request_options, witness} =
        case ClientRetry.original_witness(
               witness_digest,
               request_options.runtime.api_key_runtime_epoch,
               alternates ++ (async_alternates -- [witness_digest | alternates]),
               grown
             ) do
          {:ok, witness} ->
            witness = witness |> NativeMailboxContinuation.attach(semantic_turn_key, payload, request_options) |> NativeContentFilterRetry.attach(semantic_turn_key, payload, request_options)
            {RequestOptions.put_native_client_retry_witness(request_options, witness), witness}

          {:error, :invalid_witness} ->
            {request_options, nil}
        end

      {:ok,
       %{
         prepared
         | request_options: request_options,
           replay_claim_digest: replay_claim_digest,
           native_client_retry_witness: witness
       }}
    end
  end

  defp put_native_request_claim(%PreparedWebsocketFrame{} = prepared), do: {:ok, prepared}

  # The frame's own trailing-slice alternates (an anchored original's witness
  # found in its full-history resend, findings#232 row 232-160) and grown-resend
  # candidates (row 232-232), and those of the frame as it was before the
  # released client filled its asynchronous turn metadata. The client fills
  # `workspaces` in its turn metadata document from a git task it starts for
  # every turn, and nothing on its request path waits for it, so a frame sent
  # after the task finished can repeat one sent before it (findings#314 row
  # 314-2, findings#319 row 2). An unanchored frame whose document carries such
  # a field therefore also names the stripped frame's replay digest (an
  # unanchored original's witness), its trailing-slice digests (an anchored
  # original's) and its grown candidates, under the same bounds as its own;
  # the variants share their input, so its items are hashed once. The claim
  # and the stored witness stay those of the frame as sent, and nothing derived
  # from the stripped frame is persisted or logged.
  defp replay_alternates(semantic_turn_key, payload) do
    case async_metadata_payload(payload) do
      {:ok, earlier} ->
        with {:ok, [alternates, earlier_tails]} <- WebsocketTurnIdentity.replay_claim_alternates_of_variants(semantic_turn_key, [payload, earlier]),
             {:ok, earlier_digest} <- WebsocketTurnIdentity.replay_claim_digest(semantic_turn_key, earlier),
             {:ok, grown} <- WebsocketTurnIdentity.grown_resend_candidates_of_variants(semantic_turn_key, [payload, earlier]) do
          {:ok, alternates, [earlier_digest | earlier_tails], List.flatten(grown)}
        end

      :none ->
        with {:ok, alternates} <- WebsocketTurnIdentity.replay_claim_alternates(semantic_turn_key, payload),
             {:ok, grown} <- WebsocketTurnIdentity.grown_resend_candidates(semantic_turn_key, payload),
             do: {:ok, alternates, [], grown}
    end
  end

  defp async_metadata_payload(%{"previous_response_id" => anchor}) when is_binary(anchor) and anchor != "", do: :none
  defp async_metadata_payload(payload), do: NativeTurnContinuation.without_async_turn_metadata(payload)

  # The digest a failed or replayed predecessor is recognised by when the client
  # resends it. An unanchored request is resent byte-identically, so it is the
  # replay claim itself; an anchored one is resent as full history without its
  # anchor, so its stored witness is the anchor-free digest of its own items,
  # which that resend finds among its trailing items (findings#232 row 232-160).
  defp resend_witness_digest(semantic_turn_key, payload, replay_claim_digest) do
    case WebsocketTurnIdentity.replay_tail_digest(semantic_turn_key, payload) do
      {:ok, tail_digest} -> {:ok, tail_digest}
      :unanchored -> {:ok, replay_claim_digest}
      {:error, _reason} = error -> error
    end
  end

  defp native_request_claim(%PreparedWebsocketFrame{} = prepared, request_options) do
    payload = prepared.payload
    semantic_turn_key = prepared.semantic_turn_key

    cond do
      full_history_native_compaction?(prepared.endpoint, request_options) ->
        %NativeCodexTurnMetadata{window_id_digest: window} = request_options.payload_context.native_codex_turn_metadata
        WebsocketTurnIdentity.remote_compaction_claim_key(semantic_turn_key, window, payload)

      # A local compaction's summarization request (findings#282) carries the
      # turn's own `turn_id` but is not a request of the turn: the turn's opener
      # holds the bare claim, so it takes a compaction claim over its own
      # payload, whose client metadata names its window, which an identical
      # resend and the client's HTTPS fallback of it derive too.
      NativeTurnContinuation.local_compaction_request?(payload, request_options) ->
        WebsocketTurnIdentity.native_compaction_claim_key(semantic_turn_key, payload)

      post_compaction_resume?(payload, request_options) ->
        {:post_compaction_resume, anchor} = NativeTurnContinuation.turn_role(payload)
        WebsocketTurnIdentity.resume_claim_key(semantic_turn_key, anchor)

      ordinary_native_tool_continuation?(payload, request_options) ->
        WebsocketTurnIdentity.request_claim_key(semantic_turn_key, payload)

      # A later request of the turn steered in by the user, anchored on the
      # response its own turn just completed on this socket (findings#206 row
      # 206-409). It takes the steered claim of its full-history progress, the
      # claim its full-history resend on another socket and its HTTPS form
      # derive too, so each of them meets it (row 206-412). Without a known
      # progress it is claimed per payload like a tool-result continuation.
      NativeTurnContinuation.steered_continuation?(payload, request_options, semantic_turn_key) ->
        case request_options.extra do
          %{native_turn_progress: <<_::256>> = progress} -> WebsocketTurnIdentity.steered_claim_key(semantic_turn_key, progress)
          _unknown -> WebsocketTurnIdentity.request_claim_key(semantic_turn_key, payload)
        end

      true ->
        prepared.turn_claim_key
    end
  end

  defp full_history_native_compaction?(
         "/backend-api/codex/responses/compact",
         %RequestOptions{
           native_compaction_admission: nil,
           transport: %{transport: "websocket", websocket_delivery_mode: :collect_full_history},
           continuity: %{previous_response_id: nil},
           payload_context: %{
             compaction_trigger_bridge?: true,
             compaction_input_mode: :full_history,
             compaction_result_mode: :native_websocket,
             native_codex_turn_metadata: %NativeCodexTurnMetadata{request_kind: :compaction, window_id_digest: <<_::256>>}
           }
         }
       ),
       do: true

  defp full_history_native_compaction?(_endpoint, %RequestOptions{}), do: false

  # The turn-vs-continuation discriminator is shared with the native HTTP claim
  # path (findings#212): both transports carry the same `client_metadata`,
  # anchor and tool-result shapes, so both must read one definition.
  defp ordinary_native_tool_continuation?(payload, options),
    do: NativeTurnContinuation.ordinary_tool_continuation?(payload, options)

  defp post_compaction_resume?(payload, options) do
    NativeTurnContinuation.request_kind(payload, options) == "turn" and
      match?({:post_compaction_resume, _anchor}, NativeTurnContinuation.turn_role(payload))
  end

  defp canonical_metadata_map(metadata),
    do: NativeTurnContinuation.canonical_metadata_map(metadata)

  defp replay_request_kind?(
         %{"client_metadata" => %{@canonical_metadata_key => metadata}},
         %RequestOptions{}
       ) do
    case canonical_metadata_map(metadata) do
      %{"request_kind" => kind} when kind in ["turn", "compaction"] ->
        true

      _other ->
        false
    end
  end

  defp replay_request_kind?(_payload, %RequestOptions{}), do: false

  defp projected_native_compaction_retry?(
         "/backend-api/codex/responses/compact",
         %RequestOptions{
           native_compaction_admission: nil,
           transport: %{transport: "websocket", websocket_delivery_mode: :collect_full_history},
           continuity: %{previous_response_id: nil, request_claim_key: request_claim_key},
           payload_context: %{
             compaction_trigger_bridge?: true,
             compaction_input_mode: :full_history,
             compaction_result_mode: :native_websocket,
             native_codex_turn_metadata: %NativeCodexTurnMetadata{request_kind: :compaction}
           }
         }
       )
       when is_binary(request_claim_key),
       do: true

  defp projected_native_compaction_retry?(_endpoint, %RequestOptions{}), do: false

  defp namespace_restoring_writer(
         push_frame,
         %RequestOptions{openai_compatibility: %{tool_namespaces: namespaces}}
       )
       when is_function(push_frame, 1) and map_size(namespaces) > 0 do
    fn data -> push_frame.(restore_tool_call_namespaces(data, namespaces)) end
  end

  defp namespace_restoring_writer(push_frame, %RequestOptions{}), do: push_frame

  defp request_options(%{result_adapter: result_adapter} = coerced, _push_frame)
       when is_function(result_adapter, 1) do
    RequestOptions.for_payload(coerced.request_options, coerced.endpoint, coerced.payload)
  end

  defp request_options(coerced, push_frame) do
    push_frame = namespace_restoring_writer(push_frame, coerced.request_options)

    coerced.request_options
    |> RequestOptions.for_payload(coerced.endpoint, coerced.payload)
    |> RequestOptions.put_transport(
      transport: "websocket",
      upstream_endpoint: coerced.endpoint,
      route_class: RouteClass.proxy_websocket(),
      websocket_writer: push_frame
    )
  end

  defp restore_tool_call_namespaces(data, namespaces) do
    case CodexPooler.JSON.decode(data) do
      {:ok, %{} = decoded} ->
        restored = Responses.restore_tool_call_namespaces(decoded, namespaces)
        if restored === decoded, do: data, else: CodexPooler.JSON.encode!(restored)

      _invalid ->
        data
    end
  end

  @spec response_processed_payload?(map()) :: boolean()
  def response_processed_payload?(%{"type" => "response.processed"}), do: true
  def response_processed_payload?(_payload), do: false

  @spec warmup_payload?(map()) :: boolean()
  def warmup_payload?(%{"generate" => false}), do: true
  def warmup_payload?(_payload), do: false

  @spec request_row_producing_response_payload?(term()) :: boolean()
  def request_row_producing_response_payload?(payload) when is_binary(payload) do
    case decode_payload(payload) do
      {:ok, decoded} -> request_row_producing_response_payload(decoded)
      {:error, _reason} -> false
    end
  end

  def request_row_producing_response_payload?(_payload), do: false

  @spec continuity_ordered_payload?(term()) :: boolean()
  def continuity_ordered_payload?(payload) when is_map(payload), do: continuity_ordered_payload(payload)

  def continuity_ordered_payload?(payload) when is_binary(payload) do
    case decode_payload(payload) do
      {:ok, decoded} -> continuity_ordered_payload(decoded)
      {:error, _reason} -> false
    end
  end

  def continuity_ordered_payload?(_payload), do: false

  @spec stream_messages(Ecto.UUID.t() | %{optional(:id) => Ecto.UUID.t()}, term()) :: [binary()]
  def stream_messages(request, data) do
    {messages, _state} =
      stream_messages(request, data, StreamProtocol.new_sse_block_state())

    messages
  end

  @spec stream_messages(
          Ecto.UUID.t() | %{optional(:id) => Ecto.UUID.t()},
          term(),
          StreamProtocol.sse_block_state()
        ) :: {[binary()], StreamProtocol.sse_block_state()}
  def stream_messages(%{id: request_id}, data, state),
    do: stream_messages(request_id, data, state)

  def stream_messages(request_id, data, %{buffer: buffer} = state)
      when is_binary(request_id) and is_binary(data) and is_binary(buffer) do
    buffered_size = byte_size(buffer) + byte_size(data)
    {blocks, state} = StreamProtocol.complete_sse_blocks(state, data, bounded?: true)

    if oversized_incomplete_sse_prefix?(blocks, state.buffer, buffered_size) do
      BufferTelemetry.record_oversized_incomplete(
        "websocket_sse",
        buffered_size,
        StreamProtocol.max_incomplete_sse_block_bytes()
      )
    end

    messages =
      case messages_from_sse_blocks(blocks) do
        [] -> direct_json_message(data)
        messages -> messages
      end

    {messages, state}
  end

  def stream_messages(_request_id, _data, _state),
    do: {[], StreamProtocol.new_sse_block_state()}

  defp oversized_incomplete_sse_prefix?([], "", buffered_size),
    do: buffered_size > StreamProtocol.max_incomplete_sse_block_bytes()

  defp oversized_incomplete_sse_prefix?(_blocks, _buffer, _buffered_size), do: false

  defp messages_from_sse_blocks(blocks) do
    blocks
    |> Enum.map(&StreamProtocol.sse_field(&1, "data"))
    |> Enum.reject(&(&1 in [nil, "[DONE]"]))
    |> Enum.flat_map(&canonical_sse_data_message/1)
  end

  defp canonical_sse_data_message(data) do
    case CodexPooler.JSON.decode(data) do
      {:ok, %{} = decoded} ->
        {canonical, _decoded} =
          StreamProtocol.canonicalize_codex_responses_json_message(data, decoded)

        [canonical]

      {:ok, _decoded} ->
        [data]

      {:error, _reason} ->
        []
    end
  end

  defp direct_json_message(data) do
    case CodexPooler.JSON.decode(data) do
      {:ok, %{} = decoded} ->
        {canonical, _decoded} =
          StreamProtocol.canonicalize_codex_responses_json_message(data, decoded)

        [canonical]

      {:ok, _decoded} ->
        [data]

      {:error, _reason} ->
        []
    end
  end

  defp coerce_response_payload(
         %{"type" => "response.create"} = payload,
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}} = opts
       ) do
    with {:ok, payload} <- without_stream_id(payload) do
      payload
      |> Map.drop(["type", "generate"])
      |> Responses.coerce_websocket(opts)
      |> case do
        {:ok, coerced} ->
          coerced
          |> Map.update!(:payload, &Map.put(&1, "generate", true))
          |> prepare_public_compaction_bridge()

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp coerce_response_payload(%{"type" => "response.create"} = payload, opts) do
    prepare_native_compaction_bridge(%{
      endpoint: "/backend-api/codex/responses",
      payload: payload,
      request_options: opts
    })
  end

  defp coerce_response_payload(payload, opts) do
    {:ok, %{endpoint: "/backend-api/codex/responses", payload: payload, request_options: opts}}
  end

  defp prepare_native_compaction_bridge(%{payload: payload} = coerced) do
    result_transport = CompactionTrigger.compaction_result_transport(payload)
    coerced = put_native_compaction_input_mode(coerced)

    with {:ok, turn_state} <- validated_native_compaction_turn_state(payload) do
      prepare_native_compaction_bridge(coerced, result_transport, turn_state)
    end
  end

  defp put_native_compaction_input_mode(
         %{
           payload: payload,
           request_options: %RequestOptions{payload_context: payload_context} = request_options
         } = coerced
       ) do
    request_options = %{
      request_options
      | payload_context: %{
          payload_context
          | compaction_input_mode: CompactionTrigger.compaction_input_mode(payload)
        }
    }

    %{coerced | request_options: request_options}
  end

  defp prepare_native_compaction_bridge(coerced, result_transport, turn_state) do
    case CompactionTrigger.prepare_bridge("/backend-api/codex/responses", coerced.payload) do
      :passthrough ->
        {:ok, coerced}

      {:ok, compact_payload} ->
        downstream_payload = coerced.payload

        compact_payload =
          compact_payload
          |> CompactionTrigger.project_responses_payload(if(CompactionTrigger.v2_streaming?(downstream_payload), do: :sse, else: :buffered))
          |> CompactionTrigger.put_client_fields(downstream_payload)

        request_options =
          coerced.request_options
          |> RequestOptions.retarget("/backend-api/codex/responses/compact", compact_payload)
          |> put_native_compaction_transport(CompactionTrigger.v2_streaming?(downstream_payload))
          |> RequestOptions.put_payload_context(
            compaction_trigger_bridge?: true,
            compaction_result_transport: result_transport,
            compaction_result_mode: :native_websocket,
            compaction_projection_context: CompactionProjectionContext.new(downstream_payload, compact_payload)
          )
          |> put_validated_native_compaction_turn_state(turn_state)

        {:ok,
         %{
           coerced
           | endpoint: "/backend-api/codex/responses/compact",
             payload: compact_payload,
             request_options: request_options
         }
         |> Map.put(
           :result_adapter,
           &CompactionTrigger.adapt_gateway_result(&1, :native_websocket)
         )}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_native_compaction_transport(
         %RequestOptions{
           payload_context: %{compaction_input_mode: :incremental}
         } = request_options,
         _result_transport
       ) do
    RequestOptions.put_transport(request_options,
      transport: "websocket",
      upstream_endpoint: "/backend-api/codex/responses",
      route_class: RouteClass.proxy_compact(),
      websocket_writer: nil,
      websocket_delivery_mode: :collect_compaction
    )
  end

  defp put_native_compaction_transport(%RequestOptions{} = request_options, native_v2?) do
    if native_v2? do
      RequestOptions.put_transport(request_options,
        transport: "websocket",
        upstream_endpoint: "/backend-api/codex/responses",
        route_class: RouteClass.proxy_compact(),
        websocket_writer: nil,
        websocket_delivery_mode: :collect_full_history
      )
    else
      RequestOptions.put_transport(request_options,
        transport: "http_compact_json",
        upstream_endpoint: "/backend-api/codex/responses",
        route_class: RouteClass.proxy_compact(),
        websocket_writer: nil
      )
    end
  end

  defp validated_native_compaction_turn_state(payload) do
    case PayloadNormalizer.validate_backend_compaction_turn_state(payload) do
      :passthrough -> {:ok, nil}
      {:ok, turn_state} -> {:ok, turn_state}
      {:error, reason} -> {:error, reason}
    end
  end

  defp put_validated_native_compaction_turn_state(request_options, nil), do: request_options

  defp put_validated_native_compaction_turn_state(request_options, turn_state) do
    forwarded_headers =
      request_options.transport.forwarded_metadata_headers
      |> Enum.reject(fn {name, _value} -> String.downcase(name) == "x-codex-turn-state" end)
      |> then(&[{"x-codex-turn-state", turn_state} | &1])

    request_options
    |> RequestOptions.put_continuity(accepted_turn_state: turn_state)
    |> RequestOptions.put_transport(forwarded_metadata_headers: forwarded_headers)
  end

  defp prepare_public_compaction_bridge(%{payload: payload} = coerced) do
    coerced = put_public_compaction_input_mode(coerced)

    case CompactionTrigger.prepare_public_websocket_bridge(payload) do
      :passthrough ->
        {:ok, coerced}

      {:ok, compact_payload} ->
        downstream_payload = coerced.payload
        compact_payload = project_public_compaction_payload(coerced, compact_payload)

        request_options =
          coerced.request_options
          |> RequestOptions.retarget("/backend-api/codex/responses/compact", compact_payload)
          |> put_public_compaction_transport()
          |> RequestOptions.put_payload_context(
            compaction_trigger_bridge?: true,
            compaction_result_transport: :sse,
            compaction_result_mode: :public_websocket,
            compaction_projection_context: CompactionProjectionContext.new(downstream_payload, compact_payload)
          )

        {:ok,
         %{
           coerced
           | endpoint: "/backend-api/codex/responses/compact",
             payload: compact_payload,
             request_options: request_options
         }
         |> Map.put(:result_adapter, &CompactionTrigger.adapt_gateway_result(&1, :websocket))}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp put_public_compaction_input_mode(
         %{
           payload: payload,
           request_options: %RequestOptions{payload_context: payload_context} = request_options
         } = coerced
       ) do
    request_options = %{
      request_options
      | payload_context: %{
          payload_context
          | compaction_input_mode: CompactionTrigger.compaction_input_mode(payload)
        }
    }

    %{coerced | request_options: request_options}
  end

  defp project_public_compaction_payload(
         %{
           request_options: %RequestOptions{
             payload_context: %{compaction_input_mode: :incremental}
           }
         },
         compact_payload
       ) do
    CompactionTrigger.project_responses_payload(compact_payload, :sse)
  end

  defp project_public_compaction_payload(_coerced, compact_payload), do: compact_payload

  defp put_public_compaction_transport(
         %RequestOptions{payload_context: %{compaction_input_mode: :incremental}} =
           request_options
       ) do
    RequestOptions.put_transport(request_options,
      transport: "websocket",
      upstream_endpoint: "/backend-api/codex/responses",
      route_class: RouteClass.proxy_compact(),
      websocket_writer: nil,
      websocket_delivery_mode: :collect_compaction
    )
  end

  defp put_public_compaction_transport(%RequestOptions{} = request_options) do
    RequestOptions.put_transport(request_options,
      transport: "http_compact_json",
      upstream_endpoint: "/backend-api/codex/responses",
      route_class: RouteClass.proxy_compact(),
      websocket_writer: nil
    )
  end

  defp maybe_put_backend_turn_state(
         %RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}} =
           request_options,
         _endpoint,
         _payload
       ) do
    request_options
  end

  defp maybe_put_backend_turn_state(
         %RequestOptions{} = request_options,
         "/backend-api/codex/responses",
         payload
       ) do
    case PayloadNormalizer.backend_client_metadata_turn_state(payload) do
      nil ->
        request_options

      turn_state ->
        RequestOptions.put_continuity(request_options, accepted_turn_state: turn_state)
    end
  end

  defp maybe_put_backend_turn_state(%RequestOptions{} = request_options, _endpoint, _payload),
    do: request_options

  defp request_row_producing_response_payload(%{"type" => "response.processed"}), do: true
  defp request_row_producing_response_payload(%{"generate" => false}), do: false
  defp request_row_producing_response_payload(%{"type" => "response.create"}), do: true

  defp request_row_producing_response_payload(%{"model" => model}) when is_binary(model),
    do: String.trim(model) != ""

  defp request_row_producing_response_payload(_payload), do: false

  defp continuity_ordered_payload(%{"type" => "response.processed"}), do: true

  defp continuity_ordered_payload(
         %{"type" => "response.create", "previous_response_id" => previous_response_id} =
           payload
       )
       when is_binary(previous_response_id) do
    if String.trim(previous_response_id) == "" do
      false
    else
      case CompactionTrigger.prepare_bridge("/backend-api/codex/responses", payload) do
        {:ok, _compact_payload} ->
          true

        :passthrough ->
          payload
          |> Map.get("input")
          |> ToolResultShape.items()
          |> Enum.any?()

        {:error, _reason} ->
          false
      end
    end
  end

  defp continuity_ordered_payload(_payload), do: false

  defp without_stream_id(payload) do
    case stream_id(payload) do
      :omitted -> {:ok, payload}
      {:ok, _stream_id} -> {:ok, Map.delete(payload, "stream_id")}
      {:error, reason} -> {:error, reason}
    end
  end

  defp validate_stream_id(stream_id) when is_binary(stream_id) do
    if byte_size(stream_id) in 1..256 and Regex.match?(@stream_id_pattern, stream_id) do
      {:ok, stream_id}
    else
      {:error, invalid_stream_id_error()}
    end
  end

  defp validate_stream_id(_stream_id), do: {:error, invalid_stream_id_error()}

  defp invalid_stream_id_error do
    Error.invalid_request(
      "stream_id must be 1-256 ASCII characters matching [A-Za-z0-9_.-]+",
      "stream_id"
    )
  end
end
