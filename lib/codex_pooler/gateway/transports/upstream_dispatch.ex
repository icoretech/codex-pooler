defmodule CodexPooler.Gateway.Transports.UpstreamDispatch do
  @moduledoc false

  import Ecto.Query

  require Logger

  alias CodexPooler.Accounting.{ClientRetry, ModelObservation}
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Runtime.Finalization.{ExpiredOwnerGenerationCleanup, ResponseUsage, SettlementRetry}

  alias CodexPooler.Gateway.Payloads.{
    CompactionTrigger,
    RequestOptions
  }

  alias CodexPooler.Gateway.Payloads.PayloadNormalizer.HTTPBody
  alias CodexPooler.Gateway.Payloads.RequestOptions.{ResetProbe, TimeoutConfig}
  alias CodexPooler.Gateway.Payloads.TransportEnvelope
  alias CodexPooler.Gateway.Persistence.{CodexSession, CodexTurn}
  alias CodexPooler.Gateway.Persistence.SessionContinuity, as: PersistenceSessionContinuity
  alias CodexPooler.Gateway.Transports.BoundedResponseBody
  alias CodexPooler.Gateway.Transports.MisalignmentPolicyViolation
  alias CodexPooler.Gateway.Transports.ProviderCreditsAdmission
  alias CodexPooler.Gateway.Transports.RejectionBody
  alias CodexPooler.Gateway.Transports.RetryAfter
  alias CodexPooler.Gateway.Transports.Streaming.RuntimeAdmissionProof
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol
  alias CodexPooler.Gateway.Transports.TransportFailureReason
  alias CodexPooler.Gateway.Transports.UpstreamConnectionProbe
  alias CodexPooler.Gateway.Transports.Websocket.DiagnosticTaxonomy
  alias CodexPooler.Gateway.Transports.Websocket.NativeReplayAdmission
  alias CodexPooler.Gateway.Transports.Websocket.UpstreamWebsocketSession
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerContract
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerForwarder
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequest
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV2
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV3
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV4
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV5
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV6
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV7
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV8
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketOwnerRequestV9
  alias CodexPooler.Gateway.Transports.Websocket.WebsocketRequestCallbacks
  alias CodexPooler.Gateway.Websocket.DirectCleanup
  alias CodexPooler.Platform.OutboundHTTP
  alias CodexPooler.Repo
  alias CodexPooler.RouteClass
  alias CodexPooler.Upstreams.CloudflareCookies
  alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

  # Every field an owner success reply must carry, taken from what the local
  # producer emits (`UpstreamWebsocketSession` request_success) and what the
  # consumers destructure without a default: `mark_upstream_websocket_body_visible/3`
  # needs `:body`, `WebsocketAttempt` dispatches on `:terminal`, and
  # `Finalization.Websocket` destructures `:status` and `:headers`. Extend this
  # list whenever a consumer starts requiring another field.
  @owner_success_fields [:body, :terminal, :status, :headers, :provider_credits_admission]

  @regular_runtime_metadata_endpoints [
    "/backend-api/codex/responses",
    "/backend-api/codex/responses/compact"
  ]
  # The closed client metadata header allowlist and its value bounds live in
  # `TransportEnvelope` (findings#240); this module only gates them by endpoint.
  @responses_lite_header_name "x-openai-internal-codex-responses-lite"
  @routing_hint_header_name "x-codex-routing-hint"
  @stable_downstream_keys [:active_turn_reconnect?, :correlation_id, :epoch, :pid]
  @public_per_call_downstream_keys [:owner_turn_id | @stable_downstream_keys]

  @type header :: {String.t(), String.t()}
  @type owner_transport ::
          {:ok, CodexSession.t(), String.t(), map(), keyword()}
          | :local
          | {:error, WebsocketOwnerContract.owner_error()}
  @type websocket_request_data :: %{
          required(:url) => String.t(),
          required(:headers) => [header()],
          required(:payload) => binary(),
          required(:timeouts) => TimeoutConfig.t(),
          required(:mapper) => WebsocketOwnerRequest.mapper(),
          required(:identity) => UpstreamIdentity.t(),
          required(:observation) => WebsocketOwnerRequest.observation(),
          required(:reset_probe) => ResetProbe.t() | nil,
          required(:provider_credits_context) => ProviderCreditsAdmission.Context.t(),
          required(:native_codex_response_control) => CodexPooler.Gateway.Transports.NativeCodexResponseControl.TurnSnapshot.t() | nil,
          required(:assignment_advertised?) => boolean(),
          required(:connection_bound_continuation?) => boolean(),
          required(:websocket_delivery_mode) => :relay | :collect_compaction | :collect_full_history,
          required(:native_compaction_metadata) => CodexPooler.Gateway.Payloads.NativeCodexTurnMetadata.t() | nil,
          required(:effective_serving_mode) => String.t(),
          required(:request_id) => Ecto.UUID.t() | nil,
          required(:attempt_id) => Ecto.UUID.t() | nil,
          required(:native_replay_binding) => NativeReplayAdmission.Binding.t() | nil,
          required(:native_replay_proof) => RuntimeAdmissionProof.t() | nil,
          required(:provisional_token) => <<_::256>> | nil,
          required(:native_compaction_capability) =>
            CodexPooler.Gateway.Transports.Websocket.NativeCompactionAdmission.Capability.t()
            | nil,
          required(:expected_connection_lifecycle) => map() | nil,
          required(:forward_error_body?) => boolean(),
          required(:native_client_retry_observation) => ClientRetry.Observation.t() | nil,
          required(:client_retry_dispatch_authority) => ClientRetry.DispatchAuthority.t() | nil,
          optional(:native_response_steering) => pid() | nil
        }

  defmodule Request do
    @moduledoc false

    alias CodexPooler.Accounting.Attempt, as: AccountingAttempt
    alias CodexPooler.Accounting.Request, as: AccountingRequest
    alias CodexPooler.Gateway.Payloads.RequestOptions
    alias CodexPooler.Gateway.Payloads.RequestOptions.Transport
    alias CodexPooler.Gateway.Transports.NativeCodexResponseControl.TurnSnapshot
    alias CodexPooler.Gateway.Transports.ProviderCreditsAdmission
    alias CodexPooler.Upstreams.Schemas.UpstreamIdentity

    defstruct [
      :url,
      :token,
      :upstream_payload,
      :original_payload,
      :identity,
      :provider_credits_context,
      :routing_hint_authorized?,
      :accounting_request,
      :accounting_attempt,
      :writer,
      :assignment_advertised?,
      :native_codex_response_control,
      :request_options,
      :client_retry_dispatch_authority,
      :native_response_steering
    ]

    @type t :: %__MODULE__{
            url: String.t(),
            token: String.t(),
            upstream_payload: binary() | CodexPooler.Gateway.Payloads.PayloadNormalizer.HTTPBody.t() | {:multipart, list()},
            original_payload: map() | nil,
            identity: UpstreamIdentity.t(),
            provider_credits_context: ProviderCreditsAdmission.Context.t() | nil,
            routing_hint_authorized?: boolean(),
            accounting_request: AccountingRequest.t() | nil,
            accounting_attempt: AccountingAttempt.t() | nil,
            writer: Transport.websocket_writer(),
            assignment_advertised?: boolean(),
            native_codex_response_control: TurnSnapshot.t() | nil,
            request_options: RequestOptions.t(),
            client_retry_dispatch_authority: ClientRetry.DispatchAuthority.t() | nil,
            native_response_steering: pid() | nil
          }
  end

  defimpl Inspect, for: Request do
    def inspect(_request, _opts) do
      "#CodexPooler.Gateway.Transports.UpstreamDispatch.Request<redacted>"
    end
  end

  defmodule RejectionDrain do
    @moduledoc false

    @max_bytes 65_536
    @timeout_ms 2_000

    # `:timeout_ms` is a test-facing knob for the single absolute drain
    # deadline; production callers use the 2 s default.
    @spec drain(Req.Response.t(), keyword()) :: binary()
    def drain(%Req.Response{body: %Req.Response.Async{ref: ref}} = response, opts \\ []) do
      timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)
      deadline = System.monotonic_time(:millisecond) + timeout_ms
      drain(response, ref, deadline, [], 0)
    end

    defp drain(response, ref, deadline, chunks, seen_bytes) do
      timeout = max(deadline - System.monotonic_time(:millisecond), 0)

      receive do
        {^ref, _part} = message ->
          case Req.parse_message(response, message) do
            {:ok, parts} when is_list(parts) ->
              drain_parts(response, ref, deadline, parts, chunks, seen_bytes)

            {:error, _reason} ->
              cancel(response)
              ""

            :unknown ->
              cancel(response)
              raise "unexpected Req async rejection message"

            _other ->
              cancel(response)
              raise "unexpected Req async rejection message"
          end
      after
        timeout ->
          cancel(response)
          ""
      end
    end

    defp drain_parts(response, ref, deadline, [], chunks, seen_bytes) do
      drain(response, ref, deadline, chunks, seen_bytes)
    end

    defp drain_parts(response, ref, deadline, [{:data, data} | parts], chunks, seen_bytes)
         when is_binary(data) do
      next_seen_bytes = seen_bytes + byte_size(data)

      if next_seen_bytes > @max_bytes do
        cancel(response)
        ""
      else
        drain_parts(response, ref, deadline, parts, [data | chunks], next_seen_bytes)
      end
    end

    defp drain_parts(
           response,
           ref,
           deadline,
           [{:trailers, _trailers} | parts],
           chunks,
           seen_bytes
         ) do
      drain_parts(response, ref, deadline, parts, chunks, seen_bytes)
    end

    defp drain_parts(_response, _ref, _deadline, [:done | _parts], chunks, _seen_bytes) do
      chunks |> Enum.reverse() |> IO.iodata_to_binary()
    end

    defp drain_parts(response, _ref, _deadline, [_part | _parts], _chunks, _seen_bytes) do
      cancel(response)
      raise "unexpected Req async rejection message"
    end

    defp cancel(response) do
      Req.cancel_async_response(response)
    rescue
      _exception -> :ok
    catch
      _kind, _reason -> :ok
    end
  end

  alias __MODULE__.RejectionDrain
  alias __MODULE__.Request, as: DispatchRequest

  @doc false
  @spec regular_runtime_headers(
          UpstreamIdentity.t(),
          String.t(),
          RequestOptions.t(),
          [header()],
          keyword()
        ) :: [header()]
  def regular_runtime_headers(
        identity,
        token,
        %RequestOptions{} = request_options,
        headers,
        opts \\ []
      )
      when is_list(headers) and is_list(opts) do
    {payload, opts} = Keyword.pop(opts, :payload)

    envelope_opts =
      opts
      |> Keyword.put(:include_codex_identity?, true)
      |> Keyword.put(
        :forwarded_headers,
        regular_runtime_forwarded_metadata_headers(request_options, payload)
      )

    headers = maybe_put_responses_lite_header(headers, request_options)
    headers = maybe_put_routing_hint_header(headers, Keyword.get(opts, :routing_hint))

    TransportEnvelope.headers(identity, token, headers, envelope_opts)
  end

  @doc false
  @spec regular_runtime_forwarded_metadata_headers(RequestOptions.t()) :: [header()]
  def regular_runtime_forwarded_metadata_headers(%RequestOptions{} = request_options),
    do: regular_runtime_forwarded_metadata_headers(request_options, nil)

  # Native Codex-backend origin: the client's own bounded metadata headers go
  # upstream as they are, and a usable client `session-id` is never replaced.
  # When none survives the bounds (a client that names its conversation only
  # through a Pooler-local alias such as `session_id` or `x-session-id`, or not
  # at all), the provider gets the same Pool- and key-scoped `session-id` the
  # `/v1` clause below derives from the request's `prompt_cache_key`, so a
  # full-history HTTP turn still reaches the replica holding the warm prefix.
  # The alias itself stays local: it keys the CodexSession but carries no
  # tenant scope, so forwarding it raw would let two keys that send the same
  # alias share one provider session. The released Codex client always sends
  # `session-id` (equal to its `prompt_cache_key` for a root agent), so it
  # never reaches the derivation (findings#206 row 206-557).
  #
  # Precedence: a usable client `session-id`, then the `prompt_cache_key`
  # derivation, then a derivation from the accepted local continuity alias
  # (`continuity.session_header`, whichever of `session_id`, `x-session-id`,
  # `x-session-affinity`, `x-codex-session-id`, `x-codex-conversation-id` or
  # `x-codex-window-id` keyed the local session) under its own Pool- and
  # key-scoped namespace. The alias rung serves clients that name their
  # conversation with an alias and send no `prompt_cache_key` at all, such as
  # cline's `openai-codex` provider (findings#206 row 206-606). Neither the
  # alias nor the derived value is ever logged or stored.
  @doc false
  @spec regular_runtime_forwarded_metadata_headers(RequestOptions.t(), map() | nil) ::
          [header()]
  def regular_runtime_forwarded_metadata_headers(
        %RequestOptions{transport: %{upstream_endpoint: "/backend-api/codex/alpha/search", forwarded_metadata_headers: headers}},
        _payload
      ) do
    headers
    |> TransportEnvelope.bounded_forwarded_metadata_headers()
    |> Enum.filter(fn {name, _} -> name == "x-codex-turn-metadata" end)
  end

  def regular_runtime_forwarded_metadata_headers(
        %RequestOptions{
          transport: %{
            upstream_endpoint: endpoint,
            forwarded_metadata_headers: forwarded_headers
          },
          openai_compatibility: %{source_endpoint: nil, openai_chat_payload: nil}
        } = request_options,
        payload
      )
      when endpoint in @regular_runtime_metadata_endpoints and is_list(forwarded_headers) do
    forwarded = TransportEnvelope.bounded_forwarded_metadata_headers(forwarded_headers)

    if List.keymember?(forwarded, "session-id", 0),
      do: forwarded,
      else: forwarded ++ derived_native_session_header(request_options, payload)
  end

  # Public `/v1` origin: the client's continuity headers stay local, and the
  # only provider session header sent upstream is the Pooler-derived
  # `session-id` synthesized from the request's `prompt_cache_key`, scoped to
  # the authenticated Pool and API key captured in the runtime context so two
  # tenants that send the same key never share a provider session. Without a
  # captured tenant scope nothing is synthesized. It goes through the same
  # `forwarded_metadata_header/2` bounds as a client header.
  # `websocket_provider_session_headers/2` applies the same policy to the `/v1`
  # websocket handshake, where the derived id survives an owner reconnect.
  def regular_runtime_forwarded_metadata_headers(
        %RequestOptions{
          transport: %{upstream_endpoint: endpoint},
          openai_compatibility: %{source_endpoint: source_endpoint}
        } = request_options,
        payload
      )
      when endpoint in @regular_runtime_metadata_endpoints and is_binary(source_endpoint) do
    prompt_cache_session_header(request_options, payload)
  end

  def regular_runtime_forwarded_metadata_headers(%RequestOptions{}, _payload), do: []

  defp prompt_cache_session_header(%RequestOptions{} = request_options, %{"prompt_cache_key" => prompt_cache_key}) do
    case TransportEnvelope.prompt_cache_session_id(
           prompt_cache_tenant_scope(request_options),
           prompt_cache_key
         ) do
      session_id when is_binary(session_id) -> forwarded_metadata_header("session-id", session_id)
      nil -> []
    end
  end

  defp prompt_cache_session_header(%RequestOptions{}, _payload), do: []

  defp derived_native_session_header(%RequestOptions{} = request_options, payload) do
    case prompt_cache_session_header(request_options, payload) do
      [] -> continuity_alias_session_header(request_options)
      header -> header
    end
  end

  defp continuity_alias_session_header(%RequestOptions{continuity: %{session_header: alias}} = request_options)
       when is_binary(alias) do
    case TransportEnvelope.continuity_alias_session_id(prompt_cache_tenant_scope(request_options), alias) do
      session_id when is_binary(session_id) -> forwarded_metadata_header("session-id", session_id)
      nil -> []
    end
  end

  defp continuity_alias_session_header(%RequestOptions{}), do: []

  defp prompt_cache_tenant_scope(%RequestOptions{runtime: %{tenant_scope: scope}}), do: scope
  defp prompt_cache_tenant_scope(%RequestOptions{}), do: nil

  # Runtime lookup only: the envelope owns the allowlist, the provider session
  # names and every value bound, and a compile-time reference to it would add
  # a forbidden xref edge. `name` must already be lowercase.
  defp forwarded_metadata_header(name, value),
    do: TransportEnvelope.bounded_forwarded_metadata_header(name, value)

  @spec http_request(DispatchRequest.t()) :: {:ok, Req.Response.t()} | {:error, map()}
  def http_request(
        %DispatchRequest{
          url: url,
          token: token,
          upstream_payload: {:multipart, fields},
          identity: identity,
          request_options: %RequestOptions{} = opts
        } = dispatch_request
      ) do
    timeouts = configured_timeouts(opts)

    request_options =
      [
        form_multipart: fields,
        decode_body: false,
        retry: false,
        into: BoundedResponseBody.collector(BoundedResponseBody.default_max_bytes()),
        headers:
          CloudflareCookies.request_headers(
            url,
            upstream_headers(identity, token, [
              {"accept", "application/json"}
            ])
          )
      ]
      |> Keyword.merge(TransportEnvelope.req_timeout_options(timeouts, url))

    with {:ok, receipt} <- admit_http(dispatch_request) do
      result = OutboundHTTP.post(url, request_options)
      CloudflareCookies.store_from_result(url, result)

      result
      |> RetryAfter.capture()
      |> maybe_drain_rejection_body(opts)
      |> normalize_upstream_transport_result(identity, opts)
      |> ProviderCreditsAdmission.attach_http_receipt(receipt)
    end
  rescue
    exception in [
      Req.TransportError,
      Req.HTTPError,
      Finch.TransportError,
      Finch.HTTPError,
      Mint.TransportError,
      Mint.HTTPError
    ] ->
      log_upstream_transport_exception(exception, identity, opts)
      {:error, upstream_transport_error(exception)}
  end

  def http_request(
        %DispatchRequest{
          url: url,
          token: token,
          upstream_payload: body,
          original_payload: payload,
          identity: identity,
          routing_hint_authorized?: routing_hint_authorized?,
          request_options: %RequestOptions{} = opts
        } = dispatch_request
      ) do
    timeouts = configured_timeouts(opts)

    upstream_header_list =
      CloudflareCookies.request_headers(
        url,
        regular_runtime_headers(
          identity,
          token,
          opts,
          [
            {"content-type", "application/json"},
            {"accept",
             if(streaming_request?(payload, opts),
               do: "text/event-stream",
               else: "application/json"
             )}
          ],
          routing_hint: routing_hint_header(body, routing_hint_authorized?, opts),
          payload: payload
        )
      )

    emit_egress_observation(:http, upstream_header_list, opts, :none)

    request_options =
      [
        body: http_body(body),
        decode_body: false,
        retry: false,
        headers: upstream_header_list
      ]
      |> Keyword.merge(TransportEnvelope.req_timeout_options(timeouts, url))

    streaming? = streaming_request?(payload, opts)

    request_options =
      if streaming? do
        Keyword.put(request_options, :into, :self)
      else
        Keyword.put(
          request_options,
          :into,
          BoundedResponseBody.collector(BoundedResponseBody.default_max_bytes())
        )
      end

    with {:ok, receipt} <- admit_http(dispatch_request) do
      {result, connection} = post_observing_connection(url, request_options, streaming?)
      result = UpstreamConnectionProbe.put_connection(result, connection)
      CloudflareCookies.store_from_result(url, result)

      result
      |> RetryAfter.capture()
      |> maybe_drain_rejection_body(opts)
      |> normalize_upstream_transport_result(identity, opts)
      |> ProviderCreditsAdmission.attach_http_receipt(receipt)
    end
  rescue
    # Finch.async_request/3 raises Finch.Error when the pool lookup times out before SSE headers.
    exception in [
      Finch.Error,
      Req.TransportError,
      Req.HTTPError,
      Finch.TransportError,
      Finch.HTTPError,
      Mint.TransportError,
      Mint.HTTPError
    ] ->
      log_upstream_transport_exception(exception, identity, opts)
      {:error, upstream_transport_error(exception)}
  end

  # A streamed request also learns whether it opened its connection or reused a pooled one, for the stream timing of
  # its attempt; a collected body has no use for it.
  defp post_observing_connection(url, request_options, true) do
    UpstreamConnectionProbe.observe(fn probe_options -> OutboundHTTP.post(url, request_options ++ probe_options) end)
  end

  defp post_observing_connection(url, request_options, false), do: {OutboundHTTP.post(url, request_options), nil}

  defp admit_http(%DispatchRequest{provider_credits_context: context, url: url}) do
    if not is_nil(context) or ProviderCreditsAdmission.generation_endpoint?(URI.parse(url).path),
      do: ProviderCreditsAdmission.admit(context),
      else: {:ok, nil}
  end

  @spec websocket_request(DispatchRequest.t()) :: {:ok, map()} | {:error, map()}
  def websocket_request(%DispatchRequest{
        url: url,
        token: token,
        upstream_payload: payload_body,
        identity: identity,
        provider_credits_context: provider_credits_context,
        routing_hint_authorized?: routing_hint_authorized?,
        accounting_request: request,
        accounting_attempt: attempt,
        writer: writer,
        assignment_advertised?: assignment_advertised?,
        native_codex_response_control: native_codex_response_control,
        request_options: %RequestOptions{} = request_options,
        client_retry_dispatch_authority: client_retry_dispatch_authority,
        native_response_steering: native_response_steering
      }) do
    request_options = drop_spent_final_admission(request_options, attempt)

    # The final upstream body is read twice on a websocket handshake — for the
    # routing hint and for the `/v1` derived provider session id — so decode it
    # once per turn.
    decoded_payload = decoded_upstream_payload(payload_body)

    headers =
      websocket_headers(
        identity,
        token,
        routing_hint_header(decoded_payload, routing_hint_authorized?, request_options),
        request_options,
        decoded_payload
      )

    emit_egress_observation(:websocket, headers, request_options, payload_body)

    timeouts = request_options.timeout_config
    observation = multi_agent_round_observation_context(request, attempt, request_options)

    request_data = %{
      url: url,
      headers: headers,
      payload: payload_body,
      timeouts: timeouts,
      mapper: websocket_message_mapper(request_options),
      identity: identity,
      provider_credits_context: provider_credits_context,
      observation: observation,
      reset_probe: request_options.routing.reset_probe,
      native_codex_response_control: native_codex_response_control,
      assignment_advertised?: assignment_advertised? == true,
      connection_bound_continuation?: connection_bound_continuation?(request_options),
      websocket_delivery_mode:
        if(collect_compaction_result?(request_options),
          do: request_options.transport.websocket_delivery_mode,
          else: :relay
        ),
      effective_serving_mode: RequestOptions.model_serving_mode(request_options),
      request_id: observation.request_id,
      attempt_id: observation.attempt_id,
      native_compaction_capability: native_compaction_capability(request_options),
      native_replay_binding: request_options.runtime.native_replay_binding,
      native_replay_proof: request_options.runtime.native_replay_proof,
      provisional_token: request_options.runtime.replay_provisional_token,
      native_compaction_metadata:
        if(request_options.transport.websocket_delivery_mode == :collect_full_history,
          do: request_options.payload_context.native_codex_turn_metadata
        ),
      expected_connection_lifecycle: native_compaction_lifecycle(request_options),
      forward_error_body?: false,
      native_client_retry_observation: native_client_retry_observation(request_options),
      client_retry_dispatch_authority: client_retry_dispatch_authority,
      native_response_steering: native_response_steering
    }

    with :ok <- validate_client_retry_dispatch(request_data) do
      dispatch_validated_websocket_request(
        request_data,
        request_options,
        identity,
        request,
        attempt,
        writer
      )
    end
  end

  # The first attempt of a compaction's final spent its single-use admission, so
  # a later attempt goes out as an ordinary turn instead of being refused on its
  # new connection.
  defp drop_spent_final_admission(%RequestOptions{native_compaction_admission: %{capability: %{phase: :final}}} = options, %{attempt_number: number}) when is_integer(number) and number > 1,
    do: %{options | native_compaction_admission: nil}

  defp drop_spent_final_admission(options, _attempt), do: options

  defp dispatch_validated_websocket_request(
         request_data,
         request_options,
         identity,
         request,
         attempt,
         writer
       ) do
    case owner_transport(request_options) do
      {:ok, session, owner_lease_token, downstream, forwarder_opts} ->
        dispatch_owner_websocket_request(
          request_data,
          request_options,
          identity,
          request,
          attempt,
          session,
          owner_lease_token,
          downstream,
          forwarder_opts
        )

      :local ->
        request_data
        |> direct_websocket_request_data(writer, request_options)
        |> direct_websocket_request(request_options, identity, request, attempt)

      {:error, reason} ->
        owner_request_result({:error, reason}, identity, request, attempt, request_options)
    end
  end

  # credo:disable-for-next-line Credo.Check.Refactor.FunctionArity
  defp dispatch_owner_websocket_request(
         request_data,
         request_options,
         identity,
         request,
         attempt,
         session,
         owner_lease_token,
         downstream,
         forwarder_opts
       ) do
    case maybe_prepare_replay_descriptor(
           session,
           owner_lease_token,
           downstream,
           request_options,
           request,
           attempt,
           forwarder_opts
         ) do
      :ok ->
        request_data
        |> owner_websocket_request(request_options)
        |> submit_owner_websocket_request(
          session,
          owner_lease_token,
          downstream,
          owner_request_forwarder_opts(forwarder_opts, request_options),
          request_options
        )
        |> owner_request_result(identity, request, attempt, request_options, request_data.provider_credits_context)

      {:error, reason} ->
        owner_request_result({:error, reason}, identity, request, attempt, request_options)
    end
  end

  defp maybe_prepare_replay_descriptor(
         session,
         token,
         downstream,
         %RequestOptions{
           runtime: %{replay_authorization_binding: authorization},
           continuity: %{semantic_turn_key: semantic, replay_claim_digest: replay}
         } = request_options,
         request,
         attempt,
         forwarder_opts
       )
       when is_map(authorization) and is_binary(semantic) and is_binary(replay) and
              is_map(request) and is_map(attempt) do
    lifecycle = request_options.runtime.replay_lifecycle_binding || %{}

    codex_turn_id =
      Map.get(lifecycle, :codex_turn_id) ||
        Repo.one(from turn in CodexTurn, where: turn.request_id == ^request.id, select: turn.id)

    descriptor = %{
      semantic_turn_key: semantic,
      replay_claim_digest: replay,
      authorization_snapshot: authorization,
      request_id: Map.get(lifecycle, :request_id, request.id),
      codex_turn_id: codex_turn_id,
      model_id: request.model_id,
      endpoint: request.endpoint,
      attempt_id:
        if(Map.get(attempt, :replay_generation, 0) == 1,
          do: Map.get(lifecycle, :replay_attempt_id, attempt.id),
          else: Map.get(lifecycle, :eligible_attempt_id, attempt.id)
        ),
      replay_generation: Map.get(attempt, :replay_generation, Map.get(lifecycle, :replay_generation, 0))
    }

    WebsocketOwnerForwarder.prepare_next_replay_descriptor(
      session,
      token,
      downstream,
      descriptor,
      forwarder_opts
    )
  end

  defp maybe_prepare_replay_descriptor(
         _session,
         _token,
         _downstream,
         _options,
         _request,
         _attempt,
         _opts
       ),
       do: :ok

  @egress_observation_flag :permanent_full_mode_egress_observation_enabled

  @egress_observation_event [
    :codex_pooler,
    :gateway,
    :upstream,
    :permanent_full_mode_egress_observation
  ]

  # Metadata-only egress observation for the permanent Full-mode dev observer.
  # Emits upstream header *names* and websocket `client_metadata` *keys* only —
  # never values, payloads, tokens, or frames — and only while the dev observer
  # has armed the flag; production emits nothing. Observation must never affect
  # dispatch, so every failure path collapses to :ok.
  defp emit_egress_observation(transport, headers, %RequestOptions{} = opts, payload) do
    if Application.get_env(:codex_pooler, @egress_observation_flag, false) do
      :telemetry.execute(@egress_observation_event, %{count: 1}, %{
        transport: transport,
        client_request_id: egress_client_request_id(opts),
        header_names: Enum.map(headers, fn {name, _value} -> to_string(name) end),
        websocket_client_metadata: egress_websocket_client_metadata(payload)
      })
    end

    :ok
  rescue
    _error -> :ok
  end

  defp egress_client_request_id(%RequestOptions{
         request_metadata: %{client_request_id: client_request_id}
       }),
       do: client_request_id

  defp egress_client_request_id(%RequestOptions{}), do: nil

  defp egress_websocket_client_metadata(:none), do: :none

  defp egress_websocket_client_metadata(payload) do
    case CodexPooler.JSON.decode(IO.iodata_to_binary(payload)) do
      {:ok, %{"client_metadata" => client_metadata}} when is_map(client_metadata) ->
        {:keys, Map.keys(client_metadata)}

      {:ok, _decoded} ->
        {:keys, []}

      {:error, _reason} ->
        :unparseable
    end
  end

  defp websocket_message_mapper(%RequestOptions{
         openai_compatibility: %{public_openai_responses_stream: true}
       }),
       do: :public_openai_responses

  defp websocket_message_mapper(%RequestOptions{
         openai_compatibility: %{
           source_endpoint: nil,
           public_openai_responses_stream: false
         }
       }),
       do: :native_codex_responses

  defp websocket_message_mapper(%RequestOptions{}), do: :codex_responses

  defp connection_bound_continuation?(%RequestOptions{
         continuity: %{upstream_previous_response_id?: true},
         transport: %{transport: "websocket"},
         openai_compatibility: %{
           source_endpoint: nil,
           public_openai_responses_stream: false
         }
       }),
       do: true

  # A public `/v1` HTTP turn bridged onto its session's upstream websocket is
  # bound to that connection the same way when it is anchored: the provider
  # resolves `previous_response_id` only on the connection that produced the
  # response and answers `Invalid previous_response_id` on any other, including
  # a fresh one (findings#232 row 232-277, live probe 2026-09-23).
  defp connection_bound_continuation?(%RequestOptions{
         continuity: %{upstream_previous_response_id?: true},
         transport: %{transport: "websocket"},
         openai_compatibility: %{public_openai_responses_stream: true}
       }),
       do: true

  defp connection_bound_continuation?(%RequestOptions{
         continuity: %{upstream_previous_response_id?: true},
         transport: %{upstream_websocket_bridge?: true},
         openai_compatibility: %{public_openai_responses_stream: true}
       }),
       do: true

  defp connection_bound_continuation?(%RequestOptions{}), do: false

  # A remote turn waits a finite total budget (findings#206 rows 206-305,
  # 206-317): a local submission waits `:infinity` on the owner process, but a
  # remote owner that stalls is noticed only when this budget expires, and the
  # turn abandon (and the client's error) hang on that. An override must be a
  # positive integer too; `:infinity` is refused here, before any owner call,
  # instead of failing the erpc client's guard and reading as a lost owner.
  @doc false
  @spec owner_request_forwarder_opts(keyword(), RequestOptions.t()) :: keyword()
  def owner_request_forwarder_opts(forwarder_opts, %RequestOptions{} = request_options) do
    derived_timeout =
      max(
        request_options.timeout_config.receive_timeout_ms + 1_000,
        OperationalSettings.current().websocket_idle_timeout_ms + 1_000
      )

    request_timeout = forwarder_opts |> Keyword.get(:request_timeout, derived_timeout) |> finite_remote_turn_budget!()

    forwarder_opts
    |> Keyword.delete(:request_timeout)
    |> Keyword.put(:timeout, request_timeout)
  end

  defp finite_remote_turn_budget!(timeout) when is_integer(timeout) and timeout > 0, do: timeout

  defp finite_remote_turn_budget!(timeout),
    do: raise(ArgumentError, "a remote owner turn needs a positive integer request_timeout, got: #{inspect(timeout)}")

  @spec direct_websocket_request_data(
          websocket_request_data(),
          UpstreamWebsocketSession.Request.writer(),
          RequestOptions.t()
        ) :: UpstreamWebsocketSession.Request.t()
  defp direct_websocket_request_data(request_data, writer, request_options) do
    {:ok, message_mapper} = WebsocketRequestCallbacks.mapper(request_data.mapper)

    struct!(
      UpstreamWebsocketSession.Request,
      request_data
      |> Map.drop([:mapper, :identity, :observation])
      |> Map.merge(%{
        writer: WebsocketRequestCallbacks.observing_writer(writer, request_data.observation),
        message_mapper: message_mapper,
        frame_observer:
          WebsocketRequestCallbacks.frame_observer(
            request_data.identity,
            request_data.observation
          ),
        submission_observer: request_options.transport.websocket_owner_submission_observer,
        compaction_pending_observer: direct_compaction_pending_observer(request_data, request_options)
      })
    )
  end

  defp direct_compaction_pending_observer(request_data, %RequestOptions{runtime: %{direct_cleanup: %DirectCleanup{parent: parent, task: task, ref: ref}}, transport: %{upstream_websocket_session: upstream}}) do
    request_id = request_data.request_id
    attempt_id = request_data.attempt_id

    fn
      %{request_id: ^request_id, attempt_id: ^attempt_id, upstream_pid: pid} = event when is_pid(pid) ->
        if is_nil(upstream) or upstream == pid, do: send(parent, {:native_compaction_pending, task, ref, :direct, event})

      _other ->
        :ok
    end
  end

  defp direct_compaction_pending_observer(_request_data, _options), do: nil

  @spec owner_websocket_request(websocket_request_data(), RequestOptions.t()) ::
          {:ok, WebsocketOwnerContract.upstream_request()}
          | {:error, WebsocketOwnerRequest.validation_error()}
  defp owner_websocket_request(request_data, request_options) do
    case request_data.identity.id do
      upstream_identity_id when is_binary(upstream_identity_id) ->
        attrs = %{
          url: request_data.url,
          headers: request_data.headers,
          payload: request_data.payload,
          timeouts: request_data.timeouts,
          mapper: request_data.mapper,
          upstream_identity_id: upstream_identity_id,
          observation: request_data.observation,
          reset_probe: request_data.reset_probe,
          native_codex_response_control: request_data.native_codex_response_control,
          assignment_advertised?: request_data.assignment_advertised?,
          connection_bound_continuation?: request_data.connection_bound_continuation?,
          forward_error_body?: request_data.forward_error_body?,
          submission_notification?: is_function(request_options.transport.websocket_owner_submission_observer, 0)
        }

        with {:ok, request} <- owner_request_envelope(attrs, request_data, request_options),
             {:ok, envelope} <- WebsocketOwnerRequestV8.new(%{version: 8, request: request, provider_credits_context: request_data.provider_credits_context}) do
          owner_native_steering_envelope(envelope, Map.get(request_data, :native_response_steering))
        end

      _invalid_identity ->
        {:error, {:invalid_field, :upstream_identity_id}}
    end
  end

  defp owner_native_steering_envelope(envelope, lane) when is_pid(lane),
    do: WebsocketOwnerRequestV9.new(%{version: 9, request: envelope, native_response_steering: lane})

  defp owner_native_steering_envelope(envelope, nil), do: {:ok, envelope}

  defp owner_request_envelope(attrs, request_data, request_options) do
    admission = RequestOptions.native_compaction_admission(request_options)

    case {request_data.websocket_delivery_mode, request_data.client_retry_dispatch_authority} do
      {:collect_full_history, %ClientRetry.DispatchAuthority{}} when admission == :none ->
        owner_full_history_envelope(attrs, request_data, request_options)

      {:collect_full_history, %ClientRetry.DispatchAuthority{}} ->
        {:error, {:invalid_field, :client_retry_dispatch_authority}}

      {_delivery_mode, %ClientRetry.DispatchAuthority{} = authority} ->
        attrs
        |> Map.merge(%{version: 5, client_retry_dispatch_authority: authority})
        |> WebsocketOwnerRequestV5.new()

      {_delivery_mode, nil} ->
        owner_request_envelope_without_client_retry(
          attrs,
          request_data,
          request_options,
          admission
        )
    end
  end

  defp owner_request_envelope_without_client_retry(
         attrs,
         request_data,
         request_options,
         admission
       ) do
    case request_options.runtime do
      %{
        native_replay_binding: %NativeReplayAdmission.Binding{} = binding,
        native_replay_proof: %RuntimeAdmissionProof{} = proof,
        replay_provisional_token: token
      }
      when is_binary(token) and byte_size(token) == 32 ->
        attrs
        |> Map.merge(%{
          version: 4,
          websocket_delivery_mode: request_data.websocket_delivery_mode,
          effective_serving_mode: String.to_existing_atom(request_data.effective_serving_mode),
          native_replay_binding: binding,
          native_replay_proof: proof,
          provisional_token: token
        })
        |> WebsocketOwnerRequestV4.new()

      _no_replay ->
        owner_request_envelope_without_replay(attrs, request_data, request_options, admission)
    end
  end

  defp validate_client_retry_dispatch(%{
         request_id: request_id,
         attempt_id: attempt_id,
         client_retry_dispatch_authority: %ClientRetry.DispatchAuthority{} = authority
       }) do
    ClientRetry.validate_dispatch_attempt(request_id, attempt_id, authority)
  end

  defp validate_client_retry_dispatch(%{client_retry_dispatch_authority: nil}), do: :ok

  defp validate_client_retry_dispatch(_request_data), do: {:error, :stale_owner}

  defp owner_request_envelope_without_replay(attrs, request_data, request_options, admission) do
    case {request_data.websocket_delivery_mode, admission} do
      {delivery_mode, {:ok, capability, {:forwarded, _session, _lease, _downstream, _opts}, _lifecycle}}
      when delivery_mode in [:relay, :collect_compaction] ->
        owner_request_v3(attrs, delivery_mode, request_data.effective_serving_mode, capability)

      {:collect_full_history, :none} ->
        owner_full_history_envelope(attrs, request_data, request_options)

      # Full-history delivery carries no admission; one that is present, or
      # that no longer validates, cannot be dispatched as if it were absent.
      {:collect_full_history, _unusable_admission} ->
        {:error, {:invalid_field, :native_compaction_admission}}

      {:collect_compaction, _no_owner_capability} ->
        owner_collect_envelope(attrs, request_data, request_options)

      {:relay, _admission} ->
        WebsocketOwnerRequest.new(Map.put(attrs, :version, 1))
    end
  end

  defp owner_full_history_envelope(attrs, request_data, request_options) do
    attrs =
      Map.merge(attrs, %{
        version: 6,
        websocket_delivery_mode: :collect_full_history,
        native_compaction_metadata: request_data.native_compaction_metadata,
        effective_serving_mode: String.to_existing_atom(request_data.effective_serving_mode)
      })

    case request_data.client_retry_dispatch_authority do
      nil ->
        WebsocketOwnerRequestV6.new(attrs)

      %ClientRetry.DispatchAuthority{} = authority ->
        attrs
        |> Map.merge(%{
          version: 7,
          client_retry_dispatch_authority: authority,
          compaction_retry_submit_hold: Map.get(request_options.runtime, :compaction_retry_submit_hold)
        })
        |> WebsocketOwnerRequestV7.new()
    end
  end

  # A collected compaction without an owner capability carries no admission:
  # the owner authorizes a first full-history compaction's collection only
  # after the exchange, from the upstream session's result receipt
  # (findings#270 row 270-204).
  defp owner_collect_envelope(attrs, request_data, request_options) do
    if collect_compaction_result?(request_options) do
      attrs
      |> Map.put(:version, 2)
      |> Map.put(:websocket_delivery_mode, :collect_compaction)
      |> Map.put(
        :effective_serving_mode,
        String.to_existing_atom(request_data.effective_serving_mode)
      )
      |> WebsocketOwnerRequestV2.new()
    else
      WebsocketOwnerRequest.new(Map.put(attrs, :version, 1))
    end
  end

  defp owner_request_v3(attrs, delivery_mode, serving_mode, capability) do
    attrs
    |> Map.put(:version, 3)
    |> Map.put(:websocket_delivery_mode, delivery_mode)
    |> Map.put(:effective_serving_mode, String.to_existing_atom(serving_mode))
    |> Map.put(:owner_admission_capability, capability)
    |> Map.put(:first_compact_collection, nil)
    |> WebsocketOwnerRequestV3.new()
  end

  defp native_compaction_capability(%RequestOptions{} = request_options) do
    case RequestOptions.native_compaction_admission(request_options) do
      {:ok, capability, {:direct, _owner}, _lifecycle} -> capability
      _other -> nil
    end
  end

  defp collect_compaction_result?(
         %RequestOptions{
           payload_context: %{compaction_result_mode: mode}
         } = request_options
       )
       when mode in [:native_websocket, :public_websocket],
       do: RequestOptions.connection_bound_compaction?(request_options)

  defp collect_compaction_result?(%RequestOptions{}), do: false

  defp native_compaction_lifecycle(%RequestOptions{} = request_options) do
    case RequestOptions.native_compaction_admission(request_options) do
      {:ok, _capability, {:direct, _owner}, lifecycle} ->
        lifecycle

      _other ->
        nil
    end
  end

  defp submit_owner_websocket_request(
         {:ok, owner_request},
         session,
         owner_lease_token,
         downstream,
         forwarder_opts,
         request_options
       ) do
    WebsocketOwnerForwarder.submit_request(
      session,
      owner_lease_token,
      downstream,
      owner_request,
      forwarder_opts
    )
    |> observe_owner_request_submission(request_options, owner_request)
  end

  # The public outcome stays `owner_unavailable`; the log keeps which envelope
  # field refused, so a refusal is never indistinguishable from a lost owner.
  defp submit_owner_websocket_request(
         {:error, validation_error},
         _session,
         _owner_lease_token,
         _downstream,
         _forwarder_opts,
         request_options
       ) do
    Logger.warning(
      "websocket owner request refused before submission " <>
        "reason=#{owner_request_validation_reason(validation_error)} " <>
        "request_id=#{DiagnosticTaxonomy.safe_correlator(owner_request_id(request_options))}"
    )

    {:error, :owner_unavailable}
  end

  defp owner_request_validation_reason({:invalid_field, field}) when is_atom(field),
    do: "invalid_field:#{DiagnosticTaxonomy.reason_code(field)}"

  defp owner_request_validation_reason({:unknown_fields, _fields}), do: "unknown_fields"

  # The upstream request runs inside the direct cleanup's upstream-wait span,
  # the one point where a closing socket may stop this task (findings#206 row
  # 206-110).
  defp direct_websocket_request(upstream_request, request_options, _identity, request, attempt) do
    direct_cleanup = request_options.runtime.direct_cleanup

    case request_options.transport.upstream_websocket_session do
      pid when is_pid(pid) ->
        direct_cleanup
        |> DirectCleanup.upstream_wait(fn -> UpstreamWebsocketSession.request(pid, upstream_request) end)
        |> mark_upstream_websocket_body_visible(request, attempt)

      _pid ->
        direct_cleanup
        |> DirectCleanup.upstream_wait(fn -> UpstreamWebsocketSession.request_once(upstream_request) end)
        |> mark_upstream_websocket_body_visible(request, attempt)
    end
  end

  @spec forward_response_processed(map(), RequestOptions.t()) :: :ok | {:error, term()}
  def forward_response_processed(payload, %RequestOptions{} = request_options) do
    with {:ok, _response_id} <- response_processed_response_id(payload) do
      case owner_transport(request_options) do
        {:ok, session, owner_lease_token, downstream, forwarder_opts} ->
          WebsocketOwnerForwarder.submit_frame(
            session,
            owner_lease_token,
            downstream,
            CodexPooler.JSON.encode!(response_processed_upstream_payload(payload)),
            forwarder_opts
          )

        :local ->
          forward_response_processed_direct(payload, request_options)

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp forward_response_processed_direct(payload, request_options) do
    with pid when is_pid(pid) <- request_options.transport.upstream_websocket_session,
         {:ok, :sent} <-
           UpstreamWebsocketSession.send_request_frame(
             pid,
             CodexPooler.JSON.encode!(response_processed_upstream_payload(payload))
           ) do
      :ok
    else
      {:error, reason} -> {:error, reason}
      _not_forwardable -> {:error, :upstream_websocket_session_missing}
    end
  end

  defp response_processed_upstream_payload(payload) when is_map(payload),
    do: Map.drop(payload, ["request_id", :request_id])

  @spec owner_transport(RequestOptions.t()) :: owner_transport()
  defp owner_transport(
         %RequestOptions{
           transport: %{websocket_owner: %{enabled?: true}}
         } = request_options
       ) do
    owner_forwarded_transport(request_options)
  end

  defp owner_transport(%RequestOptions{transport: transport}) do
    if owner_transport_bundle_present?(transport.websocket_owner),
      do: {:error, :owner_forwarding_disabled},
      else: :local
  end

  defp owner_forwarded_transport(%RequestOptions{
         openai_compatibility: openai_compatibility,
         continuity: %{codex_session: continuity_session},
         transport: %{
           upstream_websocket_bridge?: upstream_websocket_bridge?,
           websocket_owner: %{
             session: owner_session,
             lease_token: owner_lease_token,
             downstream: downstream,
             downstream_epoch: downstream_epoch,
             proxy_instance_id: proxy_instance_id,
             owner_instance_id: owner_instance_id,
             forwarder_opts: forwarder_opts
           }
         }
       }) do
    with :ok <- validate_owner_sessions(continuity_session, owner_session, owner_lease_token),
         :ok <-
           validate_owner_downstream(
             downstream,
             downstream_epoch,
             openai_compatibility.public_openai_responses_stream,
             upstream_websocket_bridge?
           ),
         :ok <- validate_owner_instances(proxy_instance_id, owner_instance_id, owner_session),
         :ok <- validate_owner_forwarder_opts(forwarder_opts) do
      {:ok, owner_session, owner_lease_token, downstream, forwarder_opts}
    end
  end

  defp validate_owner_sessions(continuity_session, owner_session, owner_lease_token) do
    cond do
      not match?(%CodexSession{}, continuity_session) ->
        {:error, :stale_owner}

      not match?(%CodexSession{}, owner_session) ->
        {:error, :stale_owner}

      continuity_session.id != owner_session.id ->
        {:error, :stale_owner}

      not clean_binary?(owner_lease_token) ->
        {:error, :stale_owner}

      clean_string(owner_session.owner_lease_token) != clean_string(owner_lease_token) ->
        {:error, :stale_owner}

      true ->
        :ok
    end
  end

  defp validate_owner_downstream(
         downstream,
         downstream_epoch,
         public_responses_stream?,
         upstream_websocket_bridge?
       ) do
    cond do
      not owner_downstream?(downstream) ->
        {:error, :stale_owner}

      not owner_downstream_epoch_matches?(downstream_epoch, downstream) ->
        {:error, :stale_owner}

      true ->
        validate_owner_downstream_contract(
          downstream,
          public_responses_stream?,
          upstream_websocket_bridge?
        )
    end
  end

  defp validate_owner_downstream_contract(_downstream, false, _upstream_websocket_bridge?),
    do: :ok

  defp validate_owner_downstream_contract(downstream, true, true),
    do: valid_owner_downstream_result(valid_bridge_owner_downstream?(downstream))

  defp validate_owner_downstream_contract(downstream, true, false),
    do: valid_owner_downstream_result(valid_public_owner_turn_downstream?(downstream))

  defp valid_owner_downstream_result(true), do: :ok
  defp valid_owner_downstream_result(false), do: {:error, :stale_owner}

  defp validate_owner_instances(proxy_instance_id, owner_instance_id, owner_session) do
    cond do
      not clean_binary?(proxy_instance_id) ->
        {:error, :stale_owner}

      not owner_instance_matches?(owner_instance_id, owner_session) ->
        {:error, :stale_owner}

      true ->
        :ok
    end
  end

  defp validate_owner_forwarder_opts(forwarder_opts) when is_list(forwarder_opts), do: :ok

  defp validate_owner_forwarder_opts(_forwarder_opts), do: {:error, :stale_owner}

  defp owner_transport_bundle_present?(owner) do
    not is_nil(owner.session) or
      clean_binary?(owner.lease_token) or
      is_map(owner.downstream) or
      is_integer(owner.downstream_epoch) or
      clean_binary?(owner.proxy_instance_id) or
      clean_binary?(owner.owner_instance_id)
  end

  defp owner_downstream?(%{pid: pid, correlation_id: correlation_id}),
    do: is_pid(pid) and clean_binary?(correlation_id)

  defp owner_downstream?(_downstream), do: false

  defp owner_downstream_epoch_matches?(epoch, %{epoch: epoch})
       when is_integer(epoch) and epoch > 0,
       do: true

  defp owner_downstream_epoch_matches?(_epoch, _downstream), do: false

  defp valid_public_owner_turn_downstream?(downstream) do
    map_size(downstream) == length(@public_per_call_downstream_keys) and
      Enum.all?(@public_per_call_downstream_keys, &Map.has_key?(downstream, &1)) and
      is_pid(Map.get(downstream, :owner_turn_id)) and
      Map.get(downstream, :owner_turn_id) == self() and
      is_boolean(Map.get(downstream, :active_turn_reconnect?))
  end

  defp valid_bridge_owner_downstream?(downstream) do
    map_size(downstream) == length(@stable_downstream_keys) and
      Enum.all?(@stable_downstream_keys, &Map.has_key?(downstream, &1)) and
      is_boolean(Map.get(downstream, :active_turn_reconnect?))
  end

  defp owner_instance_matches?(owner_instance_id, %CodexSession{
         owner_instance_id: owner_instance_id
       })
       when is_binary(owner_instance_id),
       do: clean_binary?(owner_instance_id)

  defp owner_instance_matches?(_owner_instance_id, _owner_session), do: false

  # An owner success reply crosses a node boundary, so validate the producer's
  # contract before any consumer destructures or combines its values. A bad
  # shape settles as one normal owner-crash failure without logging the reply.
  defp owner_request_result({:ok, result}, identity, request, attempt, request_options, expected_context) do
    case owner_reply_problem(result, expected_context) do
      :unsent_continuation_guard ->
        mark_upstream_websocket_body_visible({:ok, result}, request, attempt)

      :ok ->
        receipt = result.provider_credits_admission

        if receipt.context == expected_context and receipt.context.upstream_identity_id == identity.id and
             receipt.context.request_id == multi_agent_round_request_id(request, request_options) and receipt.context.attempt_id == (attempt && attempt.id),
           do: mark_upstream_websocket_body_visible({:ok, result}, request, attempt),
           else: contain_malformed_owner_reply({:invalid, ["provider_credits_admission"]}, request_options)

      problem ->
        contain_malformed_owner_reply(problem, request_options)
    end
  end

  defp owner_request_result(result, identity, request, attempt, request_options, _expected_context),
    do: owner_request_result(result, identity, request, attempt, request_options)

  # An owner's error reply also crosses a node boundary. The owner's own
  # failure for a turn whose upstream connection process exited carries no
  # response headers, and the failure finalization reads them: give every
  # error reply the empty headers the atom errors get (findings#273).
  defp owner_request_result(
         {:error, %{body: _body, reason: _reason} = response},
         _identity,
         request,
         attempt,
         _request_options
       ) do
    response =
      if ExpiredOwnerGenerationCleanup.stopped_caller?(response, request, attempt),
        do: response,
        else: ExpiredOwnerGenerationCleanup.strip(response)

    {:error, response |> Map.put_new(:headers, []) |> normalize_owner_failure_usage()}
  end

  defp owner_request_result({:error, reason}, _identity, _request, _attempt, _request_options) do
    {:error, %{body: "", reason: reason, headers: [], started: false}}
  end

  defp owner_request_result(:ok, _identity, _request, _attempt, _request_options),
    do: {:error, %{body: "", reason: :owner_unavailable, headers: [], started: false}}

  # Failure receipts cross the same node boundary as successful results. Only
  # validated measured counters and bounded attribution may enter accounting.
  defp normalize_owner_failure_usage(%{response_usage: usage} = response) when is_map(usage) do
    counters = Map.take(usage, [:input_tokens, :cached_input_tokens, :cache_write_tokens, :output_tokens, :reasoning_tokens, :total_tokens])
    required? = Enum.all?([:input_tokens, :output_tokens, :total_tokens], &Map.has_key?(counters, &1))
    integers? = Enum.all?(counters, fn {_key, value} -> is_integer(value) and value >= 0 and value <= 9_223_372_036_854_775_807 end)
    measured? = usage[:status] == "usage_known" and required? and integers?
    envelope = %{"usage" => if(measured?, do: Map.new(counters, fn {key, value} -> {Atom.to_string(key), value} end)), "model" => usage[:served_model], "service_tier" => usage[:service_tier]}
    normalized = ResponseUsage.from_stream_event(if(measured?, do: envelope, else: Map.delete(envelope, "usage")))
    observation = ModelObservation.normalize(usage[:model_observation], normalized[:served_model])
    Map.put(response, :response_usage, Map.put(normalized, :model_observation, observation))
  end

  defp normalize_owner_failure_usage(%{response_usage: _invalid} = response),
    do: Map.put(response, :response_usage, %{status: "usage_unknown", source: "invalid_usage_tokens"})

  defp normalize_owner_failure_usage(response), do: response

  # The observer tells the socket that the owner's `:complete` will follow the
  # result, and the socket waits for it before it releases the response task.
  # The owner sends `:complete` only after relaying a turn's frames: a collected
  # delivery (`collect_compaction`, `collect_full_history`) comes back whole in
  # the owner's reply, and the socket writes it itself, so no `:complete`
  # follows it. On a remote owner the socket then waited for it forever, and
  # every later frame of the connection queued behind the parked task; a local
  # owner hid it because that socket releases on its own accepted terminal
  # (findings#206 row 206-334, two-node run).
  defp observe_owner_request_submission(
         {:websocket_owner_submission_accepted, result},
         %RequestOptions{transport: %{websocket_owner_submission_observer: observer}},
         owner_request
       )
       when is_function(observer, 0) do
    if owner_completion_follows?(owner_request), do: observe_owner_request_submission(observer)
    result
  end

  defp observe_owner_request_submission(
         {:websocket_owner_submission_accepted, result},
         %RequestOptions{},
         _owner_request
       ),
       do: result

  defp observe_owner_request_submission(result, %RequestOptions{}, _owner_request), do: result

  defp owner_completion_follows?(%WebsocketOwnerRequestV8{request: request}), do: owner_completion_follows?(request)
  defp owner_completion_follows?(%WebsocketOwnerRequestV9{request: request}), do: owner_completion_follows?(request)

  defp owner_completion_follows?(owner_request),
    do: Map.get(owner_request, :websocket_delivery_mode, :relay) == :relay

  defp observe_owner_request_submission(observer) do
    observer.()
    :ok
  rescue
    _error -> :ok
  catch
    _kind, _reason -> :ok
  end

  defp contain_malformed_owner_reply(problem, request_options) do
    {reply_shape, detail} = owner_reply_log_detail(problem)

    Logger.warning(
      "websocket owner reply malformed boundary=submit " <>
        "reply_shape=#{reply_shape} " <>
        "#{detail} " <>
        "canonical_error=owner_crashed " <>
        "request_id=#{DiagnosticTaxonomy.safe_correlator(owner_request_id(request_options))}"
    )

    {:error, %{body: "", reason: :owner_crashed, headers: [], started: false}}
  end

  defp owner_reply_problem(%{transport_failure: transport_failure} = reply, _expected_context) do
    if map_size(TransportFailureReason.sanitize_continuation_generation_guard_metadata(transport_failure)) > 0 do
      owner_reply_shape_problem(reply, [:body, :terminal, :status, :headers])
    else
      owner_reply_problem(reply)
    end
  end

  defp owner_reply_problem(reply, _expected_context), do: owner_reply_problem(reply)

  defp owner_reply_shape_problem(reply, fields) do
    case Enum.reject(fields, &Map.has_key?(reply, &1)) do
      [] ->
        invalid = owner_reply_invalid_fields(Map.put(reply, :provider_credits_admission, nil)) -- ["provider_credits_admission"]
        if invalid == [], do: :unsent_continuation_guard, else: {:invalid, invalid}

      missing ->
        {:missing, missing}
    end
  end

  defp owner_reply_problem(reply) when is_map(reply) do
    case Enum.reject(@owner_success_fields, &Map.has_key?(reply, &1)) do
      [] ->
        case owner_reply_invalid_fields(reply) do
          [] -> :ok
          invalid -> {:invalid, invalid}
        end

      missing ->
        {:missing, missing}
    end
  end

  defp owner_reply_problem(_reply), do: :not_a_map

  defp owner_reply_invalid_fields(reply) do
    [
      {:body, not is_binary(reply.body)},
      {:terminal, not clean_binary?(reply.terminal)},
      {:status, reply.status != 200},
      {:headers, not owner_response_headers?(reply.headers)},
      {:provider_credits_admission, not ProviderCreditsAdmission.valid_receipt?(reply.provider_credits_admission)},
      {:response_id, invalid_optional_owner_field?(reply, :response_id, &clean_binary?/1)},
      {:upstream_websocket_connection, invalid_optional_owner_field?(reply, :upstream_websocket_connection, &is_map/1)},
      {:websocket_frame_headers, invalid_optional_owner_field?(reply, :websocket_frame_headers, &is_map/1)},
      {:upstream_error_code, invalid_optional_owner_field?(reply, :upstream_error_code, &nil_or_clean_binary?/1)},
      {:upstream_error_param, invalid_optional_owner_field?(reply, :upstream_error_param, &nil_or_clean_binary?/1)},
      {:transport_failure, invalid_optional_owner_field?(reply, :transport_failure, &is_map/1)}
    ]
    |> Enum.flat_map(fn
      {field, true} -> [Atom.to_string(field)]
      {_field, false} -> []
    end)
  end

  defp invalid_optional_owner_field?(reply, field, valid?) do
    case Map.fetch(reply, field) do
      {:ok, value} -> not valid?.(value)
      :error -> false
    end
  end

  defp owner_response_headers?(headers) when is_list(headers) do
    Enum.all?(headers, fn
      {name, value} -> is_binary(name) and is_binary(value)
      _header -> false
    end)
  end

  defp owner_response_headers?(_headers), do: false

  defp nil_or_clean_binary?(nil), do: true
  defp nil_or_clean_binary?(value), do: clean_binary?(value)

  # `reply_shape` is the classification both containment boundaries emit, so one
  # query finds them; field names carry safe detail without exposing values.
  defp owner_reply_log_detail(:not_a_map), do: {"not_a_map", "missing=not_a_map"}

  defp owner_reply_log_detail({:missing, fields}),
    do: {"map_missing_fields", "missing=#{Enum.join(fields, ",")}"}

  defp owner_reply_log_detail({:invalid, fields}),
    do: {"map_invalid_fields", "invalid=#{Enum.join(fields, ",")}"}

  # The correlator is the upgrade request id the websocket lifecycle and owner
  # diagnostics emit under this key, so the containment warning joins those
  # lines instead of sharing a key name with a different id space. This runs
  # inside the containment warning, which must not raise; a fallback clause is
  # not the way to guarantee that here, because the caller's type makes one
  # unreachable and the Dialyzer gate rejects it. Totality rests on convention
  # rather than on the type: `websocket_request/1` requires a `%RequestOptions{}`
  # and every constructor fills `:request_metadata` with a `%RequestMetadata{}`
  # (`@enforce_keys` requires the key, not a non-nil value). Keep it that way.
  defp owner_request_id(%RequestOptions{request_metadata: %{request_id: request_id}}),
    do: request_id

  defp mark_upstream_websocket_body_visible(result, request, attempt)

  defp mark_upstream_websocket_body_visible(
         {:error,
          %{
            body: _body,
            reason: {:websocket_upgrade_failed, _status, _headers}
          }} = result,
         request,
         attempt
       ) do
    mark_visible_output(request, attempt, result)
    result
  end

  defp mark_upstream_websocket_body_visible(
         {:ok, %{body: _body, websocket_frame_headers: _frame_headers}} = result,
         request,
         attempt
       ) do
    mark_visible_output(request, attempt, result)
    result
  end

  defp mark_upstream_websocket_body_visible(
         {:ok, %{body: _body}} = result,
         request,
         attempt
       ) do
    mark_visible_output(request, attempt, result)
    result
  end

  defp mark_upstream_websocket_body_visible(
         {:error, %{body: _body, websocket_frame_headers: _frame_headers}} = result,
         request,
         attempt
       ) do
    mark_visible_output(request, attempt, result)
    result
  end

  defp mark_upstream_websocket_body_visible(
         {:error, %{body: _body}} = result,
         request,
         attempt
       ) do
    mark_visible_output(request, attempt, result)
    result
  end

  defp multi_agent_round_observation_context(
         request,
         attempt,
         %RequestOptions{} = request_options
       ) do
    %{
      request_id: multi_agent_round_request_id(request, request_options),
      client_request_id: request_options.request_metadata.client_request_id,
      attempt_id: if(is_map(attempt), do: Map.get(attempt, :id)),
      mode: RequestOptions.model_serving_mode(request_options)
    }
  end

  defp native_client_retry_observation(%RequestOptions{native_client_retry_witness: nil}),
    do: nil

  defp native_client_retry_observation(%RequestOptions{}) do
    ClientRetry.new_observation()
  end

  defp multi_agent_round_request_id(%{id: id}, _request_options) when is_binary(id), do: id

  defp multi_agent_round_request_id(_request, %RequestOptions{} = request_options),
    do: request_options.request_metadata.request_id

  defp websocket_headers(
         identity,
         token,
         routing_hint,
         %RequestOptions{} = request_options,
         decoded_payload
       ) do
    upstream_headers(
      identity,
      token,
      maybe_put_routing_hint_header(
        [
          {"openai-beta", "responses_websockets=2026-02-06"}
          | websocket_provider_session_headers(request_options, decoded_payload)
        ],
        routing_hint
      )
    )
  end

  # The Codex client sends `session-id`, `thread-id` and `x-client-request-id`
  # on its websocket handshake exactly as on HTTP (openai/codex main c11ed24c2,
  # core/src/client.rs `build_websocket_headers`, the websocket connect path).
  # That handshake also carries the client's `x-oai-attestation`,
  # `OpenAI-Beta`, `x-responsesapi-include-timing-metrics`,
  # `x-codex-beta-features`, its routing hint and the same compatibility
  # metadata headers as an HTTP turn. The Pooler sets its own `openai-beta`
  # value and derives its own routing hint, and deliberately copies none of
  # the client's per-turn handshake headers onto a reused upstream connection:
  # one owner socket serves many turns, downstream sockets and API keys of a
  # Pool, and the attestation is bound to the client's own account. The frame
  # `client_metadata` carries the per-turn values instead. A native
  # Codex-backend handshake forwards only the three provider session names the
  # authenticated downstream native upgrade carried, under the same bounds as
  # the HTTP route and keeping the first valid value per name. They stay in
  # the upstream websocket reuse key: a connection opened with one client's
  # values never serves a turn carrying other values or none. `/v1` origins
  # (translated, bridged, public websocket) send none.
  defp websocket_provider_session_headers(
         %RequestOptions{
           transport: %{upstream_endpoint: endpoint, forwarded_metadata_headers: headers},
           openai_compatibility: %{
             source_endpoint: nil,
             openai_chat_payload: nil,
             public_openai_responses_stream: false
           }
         },
         _decoded_payload
       )
       when endpoint in @regular_runtime_metadata_endpoints and is_list(headers) do
    names = TransportEnvelope.provider_session_header_names()

    headers
    |> Enum.flat_map(fn
      {name, value} when is_binary(name) and is_binary(value) ->
        name = String.downcase(name)
        if name in names, do: forwarded_metadata_header(name, value), else: []

      _other ->
        []
    end)
    |> Enum.uniq_by(fn {name, _value} -> name end)
  end

  # Public `/v1` origin (bridged HTTP turn and public websocket alike): the
  # caller's own session headers stay local, and the only provider session
  # header on the handshake is the Pooler-derived `session-id`, synthesized the
  # same way as on the `/v1` HTTP path from the raw `prompt_cache_key` of the
  # final upstream body and the authenticated tenant scope. The routing copy is
  # nulled for websocket and the stored form is hashed, so the body is the only
  # source of the production key. Without a tenant scope or a usable key the
  # handshake sends nothing, exactly as on HTTP.
  #
  # The header raises the chance that a turn on a fresh upstream connection
  # lands on a replica still holding the warm prefix. It is a probability, not
  # a guarantee, and the earlier local figures here (0.0 without, 0.9856 with)
  # overstated it. Measured on production over 12 interleaved triples, each on
  # a provably fresh connection with its own generated prefix: a stable derived
  # id hit 7 of 9 turns, no `prompt_cache_key` at all hit 2 of 12, and a key
  # present but changed between turns hit 1 of 12 (Fisher 0.0092 and 0.0022;
  # changed-key versus no-key is p = 1.0, so it is the *stability* of the id
  # that does the work, not the presence of a key). Every hit recovered exactly
  # 11,008 of ~11,900 input tokens and every miss exactly zero, so the hit rate
  # is the statistic and a mean ratio hides the behaviour. Hits also crossed
  # upstream accounts in 5 of 7 cases, so the provider's cache is not scoped to
  # the credential that warmed it. See codex-pooler-findings#133.
  #
  # Like every other handshake header except the routing hint it enters
  # `UpstreamWebsocketSession.request_key/1`, so a later turn that changes or
  # drops `prompt_cache_key` opens its own connection rather than riding one
  # whose handshake carried another conversation's id.
  defp websocket_provider_session_headers(
         %RequestOptions{
           transport: %{upstream_endpoint: endpoint},
           openai_compatibility: %{source_endpoint: source_endpoint}
         } = request_options,
         {:ok, %{"prompt_cache_key" => prompt_cache_key}}
       )
       when endpoint in @regular_runtime_metadata_endpoints and is_binary(source_endpoint) do
    case TransportEnvelope.prompt_cache_session_id(
           prompt_cache_tenant_scope(request_options),
           prompt_cache_key
         ) do
      session_id when is_binary(session_id) -> forwarded_metadata_header("session-id", session_id)
      nil -> []
    end
  end

  defp websocket_provider_session_headers(%RequestOptions{}, _decoded_payload), do: []

  defp normalize_upstream_transport_result(
         {:error, %Finch.TransportError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result(
         {:error, %Req.TransportError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result(
         {:error, %Req.HTTPError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result(
         {:error, %Mint.TransportError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result(
         {:error, %Mint.HTTPError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result(
         {:error, %Finch.HTTPError{} = exception},
         identity,
         opts
       ) do
    log_upstream_transport_exception(exception, identity, opts)
    {:error, upstream_transport_error(exception)}
  end

  defp normalize_upstream_transport_result({:ok, %Req.Response{} = response}, _identity, _opts),
    do: {:ok, BoundedResponseBody.finalize(response)}

  defp normalize_upstream_transport_result(result, _identity, _opts), do: result

  # A streaming request's 4xx body is read here, bounded by `RejectionDrain`
  # (64 KiB, one 2 s deadline). A 429 is read too since findings#206 row
  # 206-531: a provider usage limit names the account's reset only in its body,
  # and the last candidate's refusal answers it (`ProviderUsageLimit`).
  defp maybe_drain_rejection_body(
         {:ok,
          %Req.Response{
            status: status,
            body: %Req.Response.Async{}
          } = response},
         %RequestOptions{} = request_options
       )
       when status in 400..499 do
    body = RejectionDrain.drain(response)

    response =
      response
      |> RejectionBody.put(body)
      |> maybe_put_misalignment_policy_violation(status, body, request_options)

    {:ok, response}
  end

  defp maybe_drain_rejection_body(result, %RequestOptions{}), do: result

  defp maybe_put_misalignment_policy_violation(response, status, body, request_options) do
    case MisalignmentPolicyViolation.classify_http(status, body, request_options) do
      {:ok, summary} -> MisalignmentPolicyViolation.put_summary(response, summary)
      :no_match -> response
    end
  end

  defp upstream_transport_error(reason) do
    error = TransportFailureReason.upstream_transport_error(reason, %{phase: :request})

    # Finch can fail before it acquires a connection. Preserve that local origin
    # for route health while we still have the typed exception.
    case reason do
      %Req.TransportError{reason: :pool_checkout_timeout} -> Map.put(error, :failure_origin, :local_http_pool)
      %module{reason: :pool_not_available} when module in [Req.HTTPError, Finch.Error] -> Map.put(error, :failure_origin, :local_http_pool)
      _other -> error
    end
  end

  defp log_upstream_transport_exception(exception, identity, opts) do
    Logger.warning(fn ->
      metadata =
        opts
        |> upstream_transport_exception_metadata(exception, identity)
        |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{value}" end)

      "gateway upstream transport failed #{metadata}"
    end)
  end

  defp upstream_transport_exception_metadata(
         %RequestOptions{} = request_options,
         exception,
         identity
       ) do
    routing_metadata = request_options.routing.routing_attempt_metadata || %{}
    routing = Map.get(routing_metadata, "routing", %{})

    [
      transport: safe_log_value(request_options.transport.transport),
      endpoint: safe_log_value(request_options.transport.upstream_endpoint),
      request_id: safe_log_value(request_options.request_metadata.request_id),
      exception: exception |> TransportFailureReason.safe_exception() |> safe_log_value(),
      reason: exception |> TransportFailureReason.safe_reason() |> safe_log_value(),
      upstream_identity_id: safe_log_value(identity.id),
      pool_upstream_assignment_id: safe_log_value(routing["bridge_candidate_id"]),
      route_class: safe_log_value(request_options.transport.route_class),
      routing_strategy: safe_log_value(routing["routing_strategy"])
    ]
    |> Enum.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  defp safe_log_value(value) when is_atom(value), do: Atom.to_string(value)
  defp safe_log_value(value) when is_binary(value), do: value
  defp safe_log_value(value) when is_integer(value), do: Integer.to_string(value)
  defp safe_log_value(_value), do: nil

  defp upstream_headers(identity, token, headers) do
    TransportEnvelope.headers(identity, token, headers, include_codex_identity?: true)
  end

  defp mark_visible_output(request, attempt, {status, %{body: body} = result})
       when status in [:ok, :error] and is_binary(body) and body != "" do
    if downstream_output_visible?(status, result, body) do
      stage = if status == :ok and Map.get(result, :terminal) in ["response.completed", "response.done"], do: :completed_response_visibility, else: :received_response_visibility
      # Retain the original provider outcome and usage while retrying this
      # post-reply generation fence. Exhaustion keeps exception finalization;
      # a collected response must never escape without its visibility check.
      SettlementRetry.run(stage, request, attempt, fn -> PersistenceSessionContinuity.mark_codex_turn_visible(request, attempt) end, subject: "visible output mark", exhaustion: :raise)
    end
  end

  defp mark_visible_output(_request, _attempt, _result), do: :ok

  defp downstream_output_visible?(
         :error,
         %{transport_failure: %{pre_visible_output: true}},
         _body
       ),
       do: false

  defp downstream_output_visible?(_status, _result, body),
    do: not StreamProtocol.internal_control_event?(body)

  defp maybe_put_responses_lite_header(headers, %RequestOptions{} = request_options) do
    headers =
      Enum.reject(headers, fn
        {name, _value} when is_binary(name) ->
          String.downcase(name) == @responses_lite_header_name

        _header ->
          false
      end)

    if RequestOptions.use_responses_lite?(request_options) and
         regular_responses_endpoint?(request_options) do
      [{@responses_lite_header_name, "true"} | headers]
    else
      headers
    end
  end

  defp maybe_put_routing_hint_header(headers, routing_hint) when is_list(headers) do
    headers =
      Enum.reject(headers, fn
        {name, _value} when is_binary(name) -> String.downcase(name) == @routing_hint_header_name
        _header -> false
      end)

    case routing_hint do
      value when is_binary(value) -> [{@routing_hint_header_name, value} | headers]
      _other -> headers
    end
  end

  # The Codex client (0.148+) sends `model=<slug>[;tier=<tier>]` on every
  # Codex-backend Responses and compact request, HTTP and websocket handshake
  # alike. Native and `/v1`-translated turns derive it the same way: only from
  # the final upstream body (effective model after aliasing, effective tier
  # after policy and `fast` canonicalization). A caller-supplied header is never
  # the source.
  defp routing_hint_header(%HTTPBody{routing: routing}, authorized?, request_options),
    do: routing_hint_header({:ok, routing}, authorized?, request_options)

  defp routing_hint_header(body, routing_hint_authorized?, %RequestOptions{} = request_options)
       when is_binary(body) do
    routing_hint_header(
      decoded_upstream_payload(body),
      routing_hint_authorized?,
      request_options
    )
  end

  defp routing_hint_header(
         {:ok, %{} = payload},
         true,
         %RequestOptions{transport: %{upstream_endpoint: endpoint}}
       )
       when endpoint in @regular_runtime_metadata_endpoints do
    with {:ok, model} <- routing_hint_component(Map.get(payload, "model")),
         {:ok, service_tier} <- routing_hint_service_tier(payload) do
      case service_tier do
        nil -> "model=#{model}"
        tier -> "model=#{model};tier=#{tier}"
      end
    else
      _other -> nil
    end
  end

  defp routing_hint_header(_payload, _routing_hint_authorized?, %RequestOptions{}), do: nil

  # The decoded final upstream body, or `:error` for anything that is not a
  # JSON object. Header derivation reads the body the upstream actually
  # receives, never a caller-supplied value.
  defp decoded_upstream_payload(body) when is_binary(body) do
    case CodexPooler.JSON.decode(body) do
      {:ok, %{} = payload} -> {:ok, payload}
      _other -> :error
    end
  end

  defp decoded_upstream_payload(_body), do: :error

  defp http_body(%HTTPBody{chunks: chunks}), do: chunks
  defp http_body(body), do: body

  defp routing_hint_service_tier(payload) do
    case Map.fetch(payload, "service_tier") do
      :error -> {:ok, nil}
      {:ok, tier} -> routing_hint_component(tier)
    end
  end

  defp routing_hint_component(value) when is_binary(value) do
    if String.valid?(value) and byte_size(value) in 1..128 and
         Regex.match?(~r/\A[a-zA-Z0-9][a-zA-Z0-9._-]*\z/, value) do
      {:ok, value}
    else
      :error
    end
  end

  defp routing_hint_component(_value), do: :error

  defp regular_responses_endpoint?(%RequestOptions{
         transport: %{upstream_endpoint: endpoint}
       }) do
    endpoint in @regular_runtime_metadata_endpoints
  end

  defp response_processed_response_id(payload) do
    case clean_string(Map.get(payload, "response_id")) do
      response_id when is_binary(response_id) -> {:ok, response_id}
      _missing -> {:error, :missing_response_id}
    end
  end

  defp clean_binary?(value), do: is_binary(clean_string(value))

  defp clean_string(value) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: value
  end

  defp clean_string(_value), do: nil

  defp configured_timeouts(%RequestOptions{} = request_options),
    do: request_options.timeout_config

  defp streaming_request?(payload, %RequestOptions{} = request_options) do
    RouteClass.streaming?(payload) or CompactionTrigger.streaming_result?(request_options)
  end
end
