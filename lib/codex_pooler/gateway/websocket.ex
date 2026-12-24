defmodule CodexPooler.Gateway.Websocket do
  @moduledoc false

  require Logger

  alias CodexPooler.Accounting
  alias CodexPooler.Accounting.Request
  alias CodexPooler.Gateway.Contracts
  alias CodexPooler.Gateway.{OperationalSettings, OperationalStatus}
  alias CodexPooler.Gateway.Payloads.{ContinuityPayload, NativeTurnContinuation, PayloadNormalizer, RequestOptions}
  alias CodexPooler.Gateway.Persistence.{CodexSession, CodexTurn, SessionContinuity}
  alias CodexPooler.Gateway.Persistence.SessionContinuity.OwnerWitness
  alias CodexPooler.Gateway.Routing.CandidateEligibility
  alias CodexPooler.Gateway.Runtime.Finalization.Interruption
  alias CodexPooler.Gateway.Runtime.Service
  alias CodexPooler.Gateway.Runtime.SessionLeaseHeartbeat
  alias CodexPooler.Gateway.Transports.Admission
  alias CodexPooler.Gateway.Transports.Streaming.{PreparedWebsocketFrame, WebsocketCodec}

  alias CodexPooler.Gateway.Transports.Websocket.{
    OwnerErrorDiagnostics,
    ResponseInterrupt,
    UpstreamWebsocketSession,
    WebsocketOwnerContract,
    WebsocketOwnerForwarder,
    WebsocketOwnerSession
  }

  alias CodexPooler.RouteClass

  @stable_downstream_keys [:active_turn_reconnect?, :correlation_id, :epoch, :pid]
  @public_per_call_downstream_keys [:owner_turn_id | @stable_downstream_keys]

  @type auth :: CodexPooler.Access.auth_context()
  @type opts :: map() | keyword() | RequestOptions.t()
  @type session_ref :: CodexSession.t() | Ecto.UUID.t()
  @type request_ref :: Request.t() | Ecto.UUID.t()
  @type payload :: map()
  @type session_result :: {:ok, CodexSession.t()} | {:error, term()}
  @type turn_result :: {:ok, CodexTurn.t()} | {:error, term()}
  @type owner_runtime_retarget_result ::
          {:ok, websocket_runtime()} | {:error, WebsocketOwnerContract.owner_error()}
  @type websocket_runtime :: %{
          required(:codex_session) => CodexSession.t(),
          optional(:upstream_websocket_session) => pid(),
          optional(:websocket_owner_lease_token) => String.t(),
          optional(:websocket_owner_downstream) => WebsocketOwnerSession.downstream(),
          optional(:websocket_owner_active_turn_reconnect?) => boolean()
        }

  @spec websocket_owner_forwarding_enabled?() :: boolean()
  defdelegate websocket_owner_forwarding_enabled?, to: OperationalSettings

  @spec require_websocket_owner_forwarding_enabled() ::
          :ok | {:error, WebsocketOwnerContract.owner_error()}
  def require_websocket_owner_forwarding_enabled do
    if websocket_owner_forwarding_enabled?(),
      do: :ok,
      else: {:error, :owner_forwarding_disabled}
  end

  @spec start_codex_session(auth(), opts()) :: session_result()
  def start_codex_session(auth, opts \\ %{}) do
    opts =
      opts
      |> websocket_request_options()
      |> RequestOptions.capture_api_key_runtime_epoch(auth)

    SessionContinuity.start_codex_session(auth, opts)
  end

  @spec prepare_websocket_session(auth(), opts()) :: {:ok, websocket_runtime()} | {:error, term()}
  def prepare_websocket_session(auth, opts \\ %{}) do
    opts = websocket_request_options(opts)

    with :ok <- reject_if_rollout_draining() do
      if websocket_owner_forwarding_enabled?() and not local_compaction_socket?(opts),
        do: prepare_owner_websocket_session(auth, opts),
        else: prepare_local_websocket_session(auth, opts)
    end
  end

  # A client whose provider is not named `OpenAI` compacts locally: it opens a
  # second websocket for its summarization request, whose handshake carries
  # that request's turn metadata (`request_kind: "compaction"`,
  # `implementation: "responses"`), and resumes the turn on its first
  # websocket once the summary arrived (Codex 0.158.0, findings#282). The
  # session's owner serves one downstream, the socket that attached last: had
  # the compaction's socket attached, the turn's own socket would have met
  # `stale_owner` on the resume. The compaction's socket therefore stays off
  # the owner and serves its frames on an upstream connection of its own, as
  # every socket does with owner forwarding off. The summarization request
  # carries its whole history, so it needs nothing the owner's connection
  # holds; any other frame on that socket is answered as with forwarding off.
  defp local_compaction_socket?(%RequestOptions{openai_compatibility: %{public_openai_responses_stream: false}} = opts),
    do: NativeTurnContinuation.local_compaction_request?(%{}, opts)

  defp local_compaction_socket?(%RequestOptions{}), do: false

  defp reject_if_rollout_draining do
    if OperationalStatus.draining?(),
      do: {:error, :owner_drained},
      else: :ok
  end

  defp prepare_local_websocket_session(auth, opts) do
    with {:ok, session} <- start_codex_session(auth, opts),
         {:ok, upstream_websocket_session} <- UpstreamWebsocketSession.start_link(local_upstream_session_options(opts)) do
      {:ok, %{codex_session: session, upstream_websocket_session: upstream_websocket_session}}
    end
  end

  @spec start_websocket_session_heartbeat(CodexSession.t(), opts()) :: {:ok, pid()} | {:error, term()}
  def start_websocket_session_heartbeat(%CodexSession{} = session, opts) do
    with {:ok, witness} <- OwnerWitness.new(session) do
      opts
      |> RequestOptions.for_websocket()
      |> RequestOptions.put_continuity(codex_session: session, owner_instance_id: session.owner_instance_id, owner_instance_boot_id: session.owner_instance_boot_id)
      |> RequestOptions.put_session_owner_witness(witness)
      |> SessionLeaseHeartbeat.start_websocket()
      |> case do
        :ignore -> {:error, :owner_unavailable}
        result -> result
      end
    end
  end

  # The native socket preparing its session (this runs in the socket process)
  # hears when the session's upstream connection closes between two requests,
  # so it can close the client the way the provider closes a client connected
  # to it directly, and the client's next request goes out whole instead of
  # anchored on a response only the closed connection could resolve
  # (findings#270). A public `/v1` websocket does not subscribe and keeps
  # today's answer to such an anchor: the close is fitted to the released Codex
  # client, whose reconnect and whole resend were probed.
  defp local_upstream_session_options(%RequestOptions{openai_compatibility: %{public_openai_responses_stream: true}}), do: []
  defp local_upstream_session_options(_opts), do: [connection_close_subscriber: self()]

  defp prepare_owner_websocket_session(auth, opts) do
    opts = owner_websocket_opts(opts)

    with {:ok, session} <- start_codex_session(auth, opts) do
      prepare_owner_websocket_session_with_recovery(session, opts, true)
    end
  end

  defp prepare_owner_websocket_session_with_recovery(session, opts, allow_takeover?) do
    case attach_local_owner_websocket_session(session, opts) do
      {:ok, runtime} ->
        {:ok, runtime}

      {:error, :owner_unavailable} when allow_takeover? ->
        log_owner_takeover_attempt(session, opts)
        replace_and_attach_unavailable_owner(session, opts)

      {:error, reason} ->
        owner_attach_error(reason, session, opts)
    end
  end

  defp replace_and_attach_unavailable_owner(%CodexSession{} = session, %RequestOptions{} = opts) do
    case SessionContinuity.replace_unavailable_owner_lease(session, opts) do
      {:ok, replacement_session} ->
        attach_replacement_owner(session, replacement_session, opts)

      {:error, reason} = error ->
        log_owner_takeover_failure(session, opts, reason)
        error
    end
  end

  defp attach_replacement_owner(
         %CodexSession{} = previous_session,
         %CodexSession{} = replacement_session,
         %RequestOptions{} = opts
       ) do
    case prepare_owner_websocket_session_with_recovery(replacement_session, opts, false) do
      {:ok, _runtime} = result ->
        log_owner_takeover_success(previous_session, replacement_session, opts)
        result

      {:error, reason} = error ->
        log_owner_takeover_failure(replacement_session, opts, reason)
        error
    end
  end

  defp log_owner_takeover_attempt(%CodexSession{} = session, %RequestOptions{} = opts) do
    Logger.info(
      "websocket owner takeover attempted " <>
        owner_takeover_log_metadata(session, opts, "attempting", "none")
    )
  end

  defp log_owner_takeover_success(
         %CodexSession{} = previous_session,
         %CodexSession{} = replacement_session,
         %RequestOptions{} = opts
       ) do
    Logger.info(
      "websocket owner takeover succeeded " <>
        owner_takeover_log_metadata(replacement_session, opts, "succeeded", "none") <>
        " previous_owner_instance_id=#{safe_log_token(previous_session.owner_instance_id)}"
    )
  end

  defp log_owner_takeover_failure(%CodexSession{} = session, %RequestOptions{} = opts, reason) do
    Logger.warning(
      "websocket owner takeover failed " <>
        owner_takeover_log_metadata(session, opts, "failed", "investigate") <>
        " failure_reason=#{owner_takeover_reason(reason)}"
    )
  end

  defp owner_takeover_log_metadata(
         %CodexSession{} = session,
         %RequestOptions{} = opts,
         outcome,
         operator_action
       ) do
    [
      "recovery_class=owner_unavailable_takeover",
      "operator_action=#{safe_log_token(operator_action)}",
      "outcome=#{safe_log_token(outcome)}",
      "codex_session_id=#{safe_log_token(session.id)}",
      "request_id=#{safe_log_token(request_id(opts))}",
      "owner_instance_id=#{safe_log_token(session.owner_instance_id)}",
      "proxy_instance_id=#{safe_log_token(Atom.to_string(node()))}",
      "owner_lease_expires_at=#{safe_log_datetime(session.owner_lease_expires_at)}",
      "last_heartbeat_at=#{safe_log_datetime(session.last_heartbeat_at)}",
      "session_status=#{safe_log_token(session.status)}"
    ]
    |> Enum.join(" ")
  end

  defp owner_takeover_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp owner_takeover_reason({reason, _details}) when is_atom(reason), do: Atom.to_string(reason)
  defp owner_takeover_reason(_reason), do: "unavailable"

  defp safe_log_datetime(%DateTime{} = value), do: DateTime.to_iso8601(value)
  defp safe_log_datetime(_value), do: "none"

  defp safe_log_token(value) when is_binary(value) do
    value
    |> String.replace(~r/[^a-zA-Z0-9_.:@-]+/, "_")
    |> String.slice(0, 160)
    |> case do
      "" -> "none"
      value -> value
    end
  end

  defp safe_log_token(_value), do: "none"

  defp attach_local_owner_websocket_session(session, opts) do
    with :ok <- ensure_local_owner_session(session, opts),
         {:ok, downstream} <- attach_owner_downstream(session, opts) do
      {:ok,
       %{
         codex_session: session,
         websocket_owner_lease_token: session.owner_lease_token,
         websocket_owner_downstream: downstream,
         websocket_owner_active_turn_reconnect?: active_turn_reconnect?(downstream)
       }}
    end
  end

  @spec websocket_response_options(opts(), CodexSession.t() | nil, pid() | nil, boolean()) ::
          RequestOptions.t()
  def websocket_response_options(
        opts,
        codex_session,
        upstream_websocket_session,
        reuse_upstream_session?
      ) do
    opts
    |> RequestOptions.for_websocket()
    |> RequestOptions.put_continuity(codex_session: codex_session)
    |> maybe_put_upstream_websocket_session(upstream_websocket_session, reuse_upstream_session?)
  end

  @spec websocket_owner_response_options(
          opts(),
          CodexSession.t() | nil,
          String.t() | nil,
          WebsocketOwnerSession.downstream() | nil
        ) :: RequestOptions.t()
  def websocket_owner_response_options(opts, codex_session, owner_lease_token, downstream) do
    opts
    |> RequestOptions.for_websocket()
    |> RequestOptions.put_continuity(codex_session: codex_session)
    |> RequestOptions.put_transport(
      websocket_owner_forwarding_enabled?: true,
      websocket_owner_session: codex_session,
      websocket_owner_lease_token: owner_lease_token,
      websocket_owner_downstream: downstream,
      websocket_owner_downstream_epoch: downstream_epoch(downstream),
      websocket_owner_proxy_instance_id: Atom.to_string(node()),
      websocket_owner_instance_id: owner_instance_id(codex_session),
      websocket_owner_forwarder_opts: owner_forwarder_opts(opts)
    )
  end

  @doc """
  Prepares (or reuses) the owner websocket session for an HTTP-downstream
  bridged turn: resolves the continuity session, mints or validates the owner
  lease, ensures the owner process, and attaches the given bridge relay as the
  owner downstream. The downstream pid receives the owner frame messages.
  """
  @spec prepare_owner_bridge_session(auth(), RequestOptions.t(), map()) ::
          {:ok, websocket_runtime()} | {:error, term()}
  def prepare_owner_bridge_session(auth, %RequestOptions{} = opts, %{
        pid: pid,
        correlation_id: correlation_id
      })
      when is_pid(pid) and is_binary(correlation_id) do
    opts =
      opts
      |> owner_websocket_opts()
      |> RequestOptions.put_transport(
        websocket_owner_downstream: %{pid: pid, correlation_id: correlation_id},
        websocket_owner_reject_if_busy?: true
      )

    with :ok <- reject_if_rollout_draining(),
         :ok <- require_websocket_owner_forwarding_enabled(),
         {:ok, session} <- start_codex_session(auth, opts) do
      prepare_owner_websocket_session_with_recovery(session, opts, true)
    end
  end

  @doc """
  Applies the prepared owner bundle to an HTTP request's options without
  changing its downstream transport, and marks the attempt as websocket
  bridged for accounting metadata.
  """
  @spec bridge_owner_request_options(RequestOptions.t(), map()) :: RequestOptions.t()
  def bridge_owner_request_options(%RequestOptions{} = opts, runtime) when is_map(runtime) do
    session = Map.fetch!(runtime, :codex_session)
    downstream = Map.fetch!(runtime, :websocket_owner_downstream)

    opts
    |> RequestOptions.put_continuity(codex_session: session)
    |> refresh_session_owner_witness(session)
    |> RequestOptions.put_transport(
      websocket_owner_forwarding_enabled?: true,
      websocket_owner_session: session,
      websocket_owner_lease_token: Map.fetch!(runtime, :websocket_owner_lease_token),
      websocket_owner_downstream: downstream,
      websocket_owner_downstream_epoch: downstream_epoch(downstream),
      websocket_owner_proxy_instance_id: Atom.to_string(node()),
      websocket_owner_instance_id: owner_instance_id(session),
      websocket_owner_forwarder_opts: owner_forwarder_opts(owner_websocket_opts(opts)),
      upstream_websocket_bridge?: true,
      upstream_websocket_bridge_plan: nil
    )
  end

  # The HTTP request's owner witness was taken from the session before the
  # bridge attached. When the attach took an unavailable owner's lease over,
  # the prepared session carries the replacement lease this request now holds;
  # the request's continuity writes must be fenced by that lease, not the one
  # it replaced, or its own registration fails `stale_owner` and its response
  # id never becomes an alias (findings#225 row 225-102).
  defp refresh_session_owner_witness(
         %RequestOptions{runtime: %{session_owner_witness: %OwnerWitness{session_id: session_id}}} = opts,
         %CodexSession{id: session_id} = session
       ) do
    case OwnerWitness.new(session) do
      {:ok, witness} -> RequestOptions.put_session_owner_witness(opts, witness)
      {:error, :invalid_owner_witness} -> opts
    end
  end

  defp refresh_session_owner_witness(%RequestOptions{} = opts, _session), do: opts

  @spec recover_websocket_owner_response_options(RequestOptions.t()) ::
          {:ok, RequestOptions.t()} | {:error, term()}
  def recover_websocket_owner_response_options(
        %RequestOptions{
          continuity: %{codex_session: %CodexSession{} = session}
        } = opts
      ) do
    if session.owner_instance_id == Atom.to_string(node()) do
      opts = owner_websocket_opts(opts)

      session
      |> prepare_owner_websocket_session_with_recovery(opts, true)
      |> recovered_websocket_owner_response_options(opts)
    else
      {:error, :owner_unavailable}
    end
  end

  def recover_websocket_owner_response_options(%RequestOptions{}),
    do: {:error, :owner_unavailable}

  # A connected owner-forwarded socket that stays open after its owner exited
  # (the socket saw it exit) takes the session over the way a new socket on it
  # would when its next request arrives, wherever that owner ran. It used to
  # answer every later request `503 owner_unavailable` until the client
  # reconnected: a remote owner was never monitored, and the recovery before a
  # turn ran only for a local owner, after the native preflight and never for a
  # public `/v1` request (findings#276). The takeover is a compare-and-set on
  # the session's owner and lease this socket still holds: a session another
  # socket took over in the meantime refuses it `stale_owner`, and the request
  # meets the refusal it always met.
  @spec recover_lost_websocket_owner_runtime(RequestOptions.t()) ::
          {:ok, websocket_runtime()} | {:error, term()}
  def recover_lost_websocket_owner_runtime(%RequestOptions{continuity: %{codex_session: %CodexSession{} = session}} = opts) do
    with :ok <- reject_if_rollout_draining() do
      prepare_owner_websocket_session_with_recovery(session, owner_websocket_opts(opts), true)
    end
  end

  def recover_lost_websocket_owner_runtime(%RequestOptions{}), do: {:error, :owner_unavailable}

  @spec retarget_websocket_owner_runtime(auth(), websocket_runtime(), payload(), opts()) ::
          owner_runtime_retarget_result()
  def retarget_websocket_owner_runtime(auth, runtime, payload, opts \\ %{})

  def retarget_websocket_owner_runtime(auth, runtime, payload, opts)
      when is_map(runtime) and is_map(payload) do
    case ContinuityPayload.previous_response_id(payload) do
      nil ->
        retarget_websocket_owner_runtime_from_turn_state(auth, runtime, payload, opts)

      previous_response_id ->
        retarget_websocket_owner_runtime_from_previous_response_id(
          auth,
          runtime,
          previous_response_id,
          opts
        )
    end
  end

  def retarget_websocket_owner_runtime(_auth, runtime, _payload, _opts) when is_map(runtime),
    do: {:ok, runtime}

  @spec retarget_websocket_owner_runtime_from_previous_response_id(
          auth(),
          websocket_runtime(),
          String.t(),
          opts()
        ) :: owner_runtime_retarget_result()
  defp retarget_websocket_owner_runtime_from_previous_response_id(
         auth,
         %{codex_session: %CodexSession{} = current_session} = runtime,
         previous_response_id,
         opts
       )
       when is_binary(previous_response_id) do
    retarget_opts = owner_retarget_websocket_opts(opts, runtime, previous_response_id)

    with :ok <- require_websocket_owner_forwarding_enabled(),
         {:ok, %CodexSession{} = target_session} <-
           start_owner_session_from_previous_response_id(auth, retarget_opts) do
      retarget_owner_runtime_to_session(current_session, runtime, target_session, retarget_opts)
    else
      {:error, :session_not_found} ->
        log_owner_retarget_alias_miss("previous_response_id", current_session, retarget_opts)
        {:ok, runtime}

      {:error, reason} ->
        owner_retarget_error(reason, current_session, retarget_opts)
    end
  end

  defp retarget_websocket_owner_runtime_from_previous_response_id(
         _auth,
         _runtime,
         _previous_response_id,
         _opts
       ),
       do: {:error, :owner_unavailable}

  @spec retarget_websocket_owner_runtime_from_turn_state(
          auth(),
          websocket_runtime(),
          payload(),
          opts()
        ) ::
          owner_runtime_retarget_result()
  defp retarget_websocket_owner_runtime_from_turn_state(
         auth,
         %{codex_session: %CodexSession{} = current_session} = runtime,
         payload,
         opts
       )
       when is_map(payload) do
    with %RequestOptions{openai_compatibility: %{public_openai_responses_stream: false}} = opts <-
           owner_websocket_opts(opts),
         turn_state when is_binary(turn_state) <-
           PayloadNormalizer.backend_client_metadata_turn_state(payload) do
      retarget_opts = RequestOptions.put_continuity(opts, accepted_turn_state: turn_state)

      attach_websocket_owner_runtime_from_turn_state(
        auth,
        current_session,
        runtime,
        retarget_opts
      )
    else
      %RequestOptions{} -> {:ok, runtime}
      nil -> {:ok, runtime}
    end
  end

  defp retarget_websocket_owner_runtime_from_turn_state(_auth, runtime, _payload, _opts)
       when is_map(runtime),
       do: {:ok, runtime}

  @spec attach_websocket_owner_runtime_from_turn_state(
          auth(),
          CodexSession.t(),
          websocket_runtime(),
          RequestOptions.t()
        ) :: owner_runtime_retarget_result()
  defp attach_websocket_owner_runtime_from_turn_state(
         auth,
         %CodexSession{} = current_session,
         runtime,
         %RequestOptions{} = retarget_opts
       ) do
    with :ok <- require_websocket_owner_forwarding_enabled(),
         {:ok, %CodexSession{} = target_session} <-
           start_owner_session_from_turn_state(auth, retarget_opts) do
      retarget_owner_runtime_to_session(current_session, runtime, target_session, retarget_opts)
    else
      {:error, :session_not_found} ->
        log_owner_retarget_alias_miss("turn_state", current_session, retarget_opts)
        {:ok, runtime}

      {:error, reason} ->
        owner_retarget_error(reason, current_session, retarget_opts)
    end
  end

  defp log_owner_retarget_alias_miss(
         alias_kind,
         %CodexSession{} = session,
         %RequestOptions{} = opts
       ) do
    metadata =
      [
        alias_kind: alias_kind,
        outcome: "current_runtime",
        request_id: request_id(opts),
        codex_session_id: session.id,
        owner_instance_id: session.owner_instance_id,
        proxy_instance_id: Atom.to_string(node())
      ]
      |> Enum.reject(fn {_key, value} -> is_nil(value) end)
      |> Enum.map_join(" ", fn {key, value} -> "#{key}=#{safe_log_token(value)}" end)

    Logger.info("websocket owner retarget alias miss " <> metadata)
  end

  @spec retarget_owner_runtime_to_session(
          CodexSession.t(),
          websocket_runtime(),
          CodexSession.t(),
          RequestOptions.t()
        ) :: owner_runtime_retarget_result()
  defp retarget_owner_runtime_to_session(
         %CodexSession{id: session_id},
         runtime,
         %CodexSession{id: session_id},
         %RequestOptions{}
       ) do
    {:ok, runtime}
  end

  defp retarget_owner_runtime_to_session(
         %CodexSession{},
         _runtime,
         %CodexSession{} = target_session,
         %RequestOptions{} = retarget_opts
       ) do
    target_session
    |> prepare_retargeted_owner_websocket_session(retarget_opts)
    |> owner_runtime_retarget_result(target_session, retarget_opts)
  end

  defp prepare_retargeted_owner_websocket_session(
         %CodexSession{} = session,
         %RequestOptions{} = opts
       ) do
    if RequestOptions.connection_bound_compaction?(opts) do
      attach_existing_owner_websocket_session(session, opts)
    else
      prepare_owner_websocket_session_with_recovery(session, opts, true)
    end
  end

  defp attach_existing_owner_websocket_session(%CodexSession{} = session, opts) do
    with {:ok, downstream} <- attach_owner_downstream(session, opts) do
      {:ok,
       %{
         codex_session: session,
         websocket_owner_lease_token: session.owner_lease_token,
         websocket_owner_downstream: downstream,
         websocket_owner_active_turn_reconnect?: active_turn_reconnect?(downstream)
       }}
    end
  end

  @spec owner_retarget_websocket_opts(opts(), websocket_runtime(), String.t()) ::
          RequestOptions.t()
  defp owner_retarget_websocket_opts(opts, _runtime, previous_response_id) do
    opts
    |> owner_websocket_opts()
    |> RequestOptions.put_continuity(previous_response_id: previous_response_id)
  end

  @spec start_owner_session_from_previous_response_id(auth(), RequestOptions.t()) ::
          {:ok, CodexSession.t()}
          | {:error, term()}
  defp start_owner_session_from_previous_response_id(auth, %RequestOptions{} = opts) do
    case SessionContinuity.start_codex_session_from_previous_response_id(auth, opts) do
      {:ok, %CodexSession{} = session} -> {:ok, session}
      {:error, :session_not_found} -> {:error, :session_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec start_owner_session_from_turn_state(auth(), RequestOptions.t()) ::
          {:ok, CodexSession.t()}
          | {:error, term()}
  defp start_owner_session_from_turn_state(auth, %RequestOptions{} = opts) do
    case SessionContinuity.start_codex_session_from_turn_state(auth, opts) do
      {:ok, %CodexSession{} = session} -> {:ok, session}
      {:error, :session_not_found} -> {:error, :session_not_found}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec owner_runtime_retarget_result(
          {:ok, websocket_runtime()} | {:error, term()},
          CodexSession.t(),
          RequestOptions.t()
        ) ::
          owner_runtime_retarget_result()
  defp owner_runtime_retarget_result({:ok, runtime}, _session, _opts), do: {:ok, runtime}

  defp owner_runtime_retarget_result({:error, reason}, session, opts),
    do: owner_retarget_error(reason, session, opts)

  @spec owner_retarget_error(term(), CodexSession.t(), RequestOptions.t()) ::
          {:error, WebsocketOwnerContract.owner_error()}
  defp owner_retarget_error(reason, session, opts),
    do: OwnerErrorDiagnostics.normalize(reason, :retarget, owner_error_context(session, opts))

  # The socket monitors its owner wherever it runs, so a remote owner's exit
  # reaches it as a local one's does (findings#276).
  @spec monitor_websocket_owner(CodexSession.t() | nil, opts()) ::
          {:ok, pid(), reference()} | {:error, :owner_unavailable}
  def monitor_websocket_owner(session, opts \\ %{})

  def monitor_websocket_owner(%CodexSession{owner_instance_id: owner_instance_id, id: id} = session, opts)
      when is_binary(owner_instance_id) and is_binary(id) do
    lookup =
      if owner_instance_id == Atom.to_string(node()),
        do: WebsocketOwnerSession.lookup(id),
        else: WebsocketOwnerForwarder.lookup_remote_owner(session, owner_forwarder_opts(opts))

    with {:ok, owner_pid} <- lookup do
      {:ok, owner_pid, Process.monitor(owner_pid)}
    end
  end

  def monitor_websocket_owner(_session, _opts), do: {:error, :owner_unavailable}

  # A lease that is no longer the session's answers the cleanup's stale
  # reason: `taken_over_owner_cleanup` when a takeover released it (a socket
  # whose owner was killed, findings#270 row 270-313), `stale_owner_cleanup`
  # otherwise.
  @spec release_websocket_owner_lease(
          CodexSession.t() | nil,
          Ecto.UUID.t() | String.t() | nil,
          String.t()
        ) :: :ok | {:error, :stale_owner | :owner_unavailable | :stale_owner_cleanup | :taken_over_owner_cleanup}
  def release_websocket_owner_lease(%CodexSession{} = session, owner_lease_token, reason)
      when is_binary(reason) do
    Interruption.release_owner_cleanup_lease(
      %{
        codex_session_id: session.id,
        owner_instance_id: session.owner_instance_id,
        owner_lease_token: owner_lease_token
      },
      reason,
      nil
    )
  end

  def release_websocket_owner_lease(_session, _owner_lease_token, _reason),
    do: {:error, :owner_unavailable}

  defp recovered_websocket_owner_response_options({:ok, runtime}, %RequestOptions{} = opts) do
    with {:ok, downstream} <-
           recovered_owner_response_downstream(
             opts,
             runtime.websocket_owner_downstream
           ) do
      {:ok,
       websocket_owner_response_options(
         opts,
         runtime.codex_session,
         runtime.websocket_owner_lease_token,
         downstream
       )}
    end
  end

  defp recovered_websocket_owner_response_options({:error, reason}, _opts), do: {:error, reason}

  defp recovered_owner_response_downstream(opts, stable_downstream) do
    with :ok <- require_exact_downstream_keys(stable_downstream, @stable_downstream_keys) do
      recovered_owner_response_downstream(opts, stable_downstream, public_responses_stream?(opts))
    end
  end

  defp recovered_owner_response_downstream(opts, stable_downstream, true) do
    with {:ok, owner_turn_id} <- original_owner_turn_id(opts),
         true <- owner_turn_id == self() do
      {:ok, Map.put(stable_downstream, :owner_turn_id, owner_turn_id)}
    else
      _invalid -> {:error, :owner_unavailable}
    end
  end

  defp recovered_owner_response_downstream(_opts, stable_downstream, false),
    do: {:ok, stable_downstream}

  defp original_owner_turn_id(%RequestOptions{
         transport: %{websocket_owner: %{downstream: downstream}}
       }) do
    with :ok <- require_exact_downstream_keys(downstream, @public_per_call_downstream_keys),
         owner_turn_id when is_pid(owner_turn_id) <- Map.get(downstream, :owner_turn_id) do
      {:ok, owner_turn_id}
    else
      _invalid -> {:error, :owner_unavailable}
    end
  end

  defp original_owner_turn_id(%RequestOptions{}), do: {:error, :owner_unavailable}

  defp require_exact_downstream_keys(downstream, keys) when is_map(downstream) do
    if map_size(downstream) == length(keys) and Enum.all?(keys, &Map.has_key?(downstream, &1)) do
      :ok
    else
      {:error, :owner_unavailable}
    end
  end

  defp require_exact_downstream_keys(_downstream, _keys), do: {:error, :owner_unavailable}

  defp public_responses_stream?(%RequestOptions{
         openai_compatibility: %{public_openai_responses_stream: true}
       }),
       do: true

  defp public_responses_stream?(%RequestOptions{}), do: false

  @spec run_websocket_response(auth(), binary(), opts(), (binary() -> any())) ::
          :ok | {:error, Contracts.gateway_error()}
  def run_websocket_response(auth, payload, opts, push_frame)
      when is_binary(payload) and is_function(push_frame, 1) do
    opts = websocket_request_options(opts)

    with {:ok, prepared} <- prepare_websocket_response(payload, opts, push_frame) do
      run_prepared_websocket_response(auth, prepared, push_frame)
    end
  end

  @spec prepare_websocket_response(binary() | WebsocketCodec.decoded_payload(), RequestOptions.t(), (binary() -> any())) ::
          {:ok, PreparedWebsocketFrame.t()} | {:error, Contracts.gateway_error()}
  def prepare_websocket_response(payload, %RequestOptions{} = opts, push_frame)
      when (is_binary(payload) or elem(payload, 0) in [:ok, :error]) and is_function(push_frame, 1),
      do: Service.prepare_websocket_response(payload, opts, push_frame)

  @spec run_prepared_websocket_response(
          auth(),
          PreparedWebsocketFrame.t(),
          (binary() -> any())
        ) :: :ok | {:error, Contracts.gateway_error()}
  def run_prepared_websocket_response(auth, %PreparedWebsocketFrame{} = prepared, push_frame)
      when is_function(push_frame, 1) do
    if prepared.variant == :prewarm do
      deliver_prepared_websocket_response(auth, prepared, push_frame)
    else
      deliver_prepared_websocket_response(auth, prepared, push_frame, fn execute ->
        Admission.run(
          RouteClass.proxy_websocket(),
          websocket_metadata(prepared.request_options),
          execute
        )
      end)
    end
  end

  @doc false
  @spec run_websocket_response_for_socket(auth(), binary(), opts(), (binary() -> any())) ::
          {:socket_response_result, CodexPooler.Gateway.Runtime.Service.socket_completion_source(), :ok | {:error, Contracts.gateway_error()}}
  def run_websocket_response_for_socket(auth, payload, opts, push_frame)
      when is_binary(payload) and is_function(push_frame, 1) do
    opts = websocket_request_options(opts)

    case prepare_websocket_response(payload, opts, push_frame) do
      {:ok, prepared} ->
        run_prepared_websocket_response_for_socket(auth, prepared, push_frame)

      {:error, reason} ->
        {:socket_response_result, :local_complete, {:error, reason}}
    end
  end

  @doc false
  @spec run_prepared_websocket_response_for_socket(
          auth(),
          PreparedWebsocketFrame.t(),
          (binary() -> any())
        ) ::
          {:socket_response_result, CodexPooler.Gateway.Runtime.Service.socket_completion_source(), :ok | {:error, Contracts.gateway_error()}}
  def run_prepared_websocket_response_for_socket(
        auth,
        %PreparedWebsocketFrame{} = prepared,
        push_frame
      )
      when is_function(push_frame, 1) do
    run_prepared_for_socket(auth, prepared, push_frame)
  end

  defp deliver_prepared_websocket_response(auth, prepared, push_frame),
    do: deliver_prepared_websocket_response(auth, prepared, push_frame, & &1.())

  defp deliver_prepared_websocket_response(auth, prepared, push_frame, execution_wrapper) do
    with {:ok, result} <-
           Service.execute_prepared_websocket_response(auth, prepared, true, execution_wrapper) do
      WebsocketCodec.deliver_result(result, push_frame)
    end
  end

  defp run_prepared_for_socket(
         auth,
         %PreparedWebsocketFrame{variant: :prewarm} = prepared,
         push_frame
       ),
       do: Service.execute_prepared_websocket_response_for_socket(auth, prepared, push_frame)

  defp run_prepared_for_socket(auth, prepared, push_frame) do
    Service.execute_prepared_websocket_response_for_socket(
      auth,
      prepared,
      push_frame,
      fn execute ->
        Admission.run(
          RouteClass.proxy_websocket(),
          websocket_metadata(prepared.request_options),
          execute
        )
      end
    )
  end

  @spec detach_websocket_owner_downstream(
          CodexSession.t() | nil,
          String.t() | nil,
          WebsocketOwnerSession.downstream() | nil,
          opts()
        ) :: WebsocketOwnerContract.detach_result() | :detached_stale_downstream
  def detach_websocket_owner_downstream(
        %CodexSession{} = session,
        owner_lease_token,
        downstream,
        opts
      )
      when is_binary(owner_lease_token) and is_map(downstream) do
    opts = websocket_request_options(opts)

    with :ok <- SessionContinuity.validate_owner_token(session, owner_lease_token),
         {:ok, owner} <-
           WebsocketOwnerForwarder.resolve_owner(session, owner_forwarder_opts(opts)) do
      owner_detach_result(detach_owner(owner, session.id, downstream, opts), session, opts)
    else
      {:error, :stale_owner} -> :ok
      {:error, reason} -> owner_detach_error(reason, session, opts)
    end
  end

  def detach_websocket_owner_downstream(_session, _owner_lease_token, _downstream, _opts), do: :ok

  @doc """
  Arms the replay of a pre-visible owner turn for a closing downstream before
  the socket drains its response tasks (findings#232, 232-100), or, when the
  owner has accepted nothing of it yet, detaches and fences it (`:detached`,
  rows 232-171 and 232-175); answers `:not_previsible` for every other shape,
  which the ordinary detach handles.

  It reads nothing from the database before reaching the owner. The owner
  matches the closing downstream's exact pid, epoch and correlation, and arming
  the replay locks and checks the active owner lease inside its own transaction.
  A lease read in front of that call waited out a database stall while the
  provider's first output reached the owner, which then committed it as
  visible for a client that was already gone: the turn settled
  `client_disconnected` post-visible and every resend was refused (findings#232
  row 232-202, production, a remote owner during a connection-checkout stall).
  """
  @spec detach_previsible_websocket_owner_downstream(
          CodexSession.t() | nil,
          String.t() | nil,
          WebsocketOwnerSession.downstream() | nil,
          opts()
        ) :: :suspended | :detached | :not_previsible
  def detach_previsible_websocket_owner_downstream(
        %CodexSession{} = session,
        owner_lease_token,
        downstream,
        opts
      )
      when is_binary(owner_lease_token) and is_map(downstream) do
    opts = websocket_request_options(opts)

    with {:ok, owner} <- WebsocketOwnerForwarder.resolve_owner(session, owner_forwarder_opts(opts)),
         outcome when outcome in [:suspended, :detached] <- detach_previsible_owner(owner, session.id, downstream, opts) do
      outcome
    else
      _not_suspended -> :not_previsible
    end
  end

  def detach_previsible_websocket_owner_downstream(_session, _owner_lease_token, _downstream, _opts),
    do: :not_previsible

  @doc """
  True when the websocket session's Pool has no routable assignment for the
  turn's model other than the one the session is pinned to (or, unpinned, at
  most one): a refusal that demotes that account then has nowhere else to go,
  so the native client must read it as final instead of resending it
  (findings#254 row 254-93). Any lookup failure answers `false` and keeps the
  retryable refusal.
  """
  @spec sole_routable_assignment?(CodexSession.t() | nil, String.t() | nil) :: boolean()
  def sole_routable_assignment?(%CodexSession{pool_id: pool_id, pool_upstream_assignment_id: pinned}, model)
      when is_binary(pool_id) and is_binary(model) do
    case CandidateEligibility.visible_model_context(pool_id, model) do
      %{candidate_snapshots: candidates} when is_list(candidates) -> other_candidates(candidates, pinned) == []
      _no_context -> false
    end
  rescue
    _error -> false
  end

  def sole_routable_assignment?(_session, _model), do: false

  defp other_candidates(candidates, pinned) when is_binary(pinned),
    do: Enum.reject(candidates, fn {assignment, _identity} -> assignment.id == pinned end)

  defp other_candidates(candidates, _unpinned), do: Enum.drop(candidates, 1)

  # The inherited turn settles once its submitter records the cancel, tens of
  # milliseconds after the owner stops it (P76 measured 27-45 ms after the
  # client's close did the same); the bound only caps a submitter that is gone.
  @inherited_turn_settlement_budget_ms 2_000
  @inherited_turn_settlement_poll_ms 20

  @doc """
  Takes over the running turn this socket inherited at its attach, before the
  socket's next request is judged (findings#206 rows 206-359 and 206-362).

  The owner cancels that turn as the socket's close would, and this waits,
  bounded, until the database shows it settled, so the request meets committed
  state exactly as the client's retry on a new socket used to. `:taken_over`
  when it settled in time, `:unsettled` when the owner cancelled it but the
  settlement did not appear within the bound, `:not_taken_over` when the owner
  refused, was unreachable or predates the take-over; in that last case nothing
  changed and the request meets today's refusal.
  """
  @spec take_over_inherited_websocket_owner_turn(CodexSession.t() | nil, String.t() | nil, map() | nil, opts(), <<_::256>> | nil) ::
          :taken_over | :unsettled | :not_taken_over
  def take_over_inherited_websocket_owner_turn(session, owner_lease_token, downstream, opts, request_turn_digest \\ nil)

  # `request_turn_digest` is the semantic turn of the request the socket is
  # about to send: a resend of the inherited turn names it even when the owner
  # could not key the turn it cancelled (findings#206 row 206-436), so both are
  # waited on.
  def take_over_inherited_websocket_owner_turn(%CodexSession{} = session, owner_lease_token, downstream, opts, request_turn_digest)
      when is_binary(owner_lease_token) and is_map(downstream) do
    opts = websocket_request_options(opts)

    case WebsocketOwnerForwarder.take_over_inherited_turn(session, owner_lease_token, downstream, owner_forwarder_opts(opts)) do
      {:ok, %{semantic_turn_digest: digest}} ->
        inputs =
          for turn_digest <- Enum.uniq([digest, request_turn_digest]), is_binary(turn_digest) and byte_size(turn_digest) == 32, do: %{pool_id: session.pool_id, api_key_id: session.api_key_id, semantic_turn_digest: turn_digest}

        await_inherited_turn_settled(inputs, System.monotonic_time(:millisecond) + @inherited_turn_settlement_budget_ms)

      {:error, _reason} ->
        :not_taken_over
    end
  end

  def take_over_inherited_websocket_owner_turn(_session, _token, _downstream, _opts, _request_turn_digest), do: :not_taken_over

  defp await_inherited_turn_settled(inputs, deadline_ms) do
    cond do
      not Enum.any?(inputs, &Accounting.replay_semantic_turn_in_flight?/1) ->
        :taken_over

      System.monotonic_time(:millisecond) >= deadline_ms ->
        :unsettled

      true ->
        Process.sleep(@inherited_turn_settlement_poll_ms)
        await_inherited_turn_settled(inputs, deadline_ms)
    end
  end

  @spec cancel_websocket_owner_turn(
          CodexSession.t() | nil,
          String.t() | nil,
          WebsocketOwnerSession.downstream() | nil,
          :owner_drained,
          opts()
        ) :: :ok | {:error, WebsocketOwnerContract.owner_error()}
  def cancel_websocket_owner_turn(
        %CodexSession{} = session,
        owner_lease_token,
        downstream,
        :owner_drained = reason,
        opts
      )
      when is_binary(owner_lease_token) and is_map(downstream) do
    opts = websocket_request_options(opts)

    with :ok <- SessionContinuity.validate_owner_token(session, owner_lease_token),
         {:ok, owner} <-
           WebsocketOwnerForwarder.resolve_owner(session, owner_forwarder_opts(opts)) do
      cancel_owner_turn(owner, session.id, downstream, reason, opts)
    else
      {:error, :stale_owner} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  def cancel_websocket_owner_turn(_session, _token, _downstream, _reason, _opts), do: :ok

  @doc """
  Hands a client's `response.interrupt` to the owner that runs the socket's
  turn (`WebsocketOwnerForwarder.interrupt_turn/5`, findings#270 row 270-272).
  `:ok` once the owner took it, which then logs its one line itself;
  otherwise the reason it could not be reached.
  """
  @spec interrupt_websocket_owner_turn(
          CodexSession.t() | nil,
          String.t() | nil,
          WebsocketOwnerSession.downstream() | nil,
          ResponseInterrupt.t(),
          opts()
        ) :: :ok | {:error, WebsocketOwnerContract.owner_error() | :remote_interrupt_v1_unsupported | :stale_owner}
  def interrupt_websocket_owner_turn(%CodexSession{} = session, owner_lease_token, downstream, interrupt, opts)
      when is_binary(owner_lease_token) and is_map(downstream) and is_map(interrupt) do
    opts = websocket_request_options(opts)

    WebsocketOwnerForwarder.interrupt_turn(
      session,
      owner_lease_token,
      downstream,
      interrupt,
      opts
      |> owner_forwarder_opts()
      |> Keyword.put_new(:timeout, WebsocketOwnerContract.default_downstream_send_timeout_ms())
    )
  end

  def interrupt_websocket_owner_turn(_session, _token, _downstream, _interrupt, _opts), do: {:error, :owner_unavailable}

  @spec steer_websocket_owner_turn(CodexSession.t() | nil, String.t() | nil, WebsocketOwnerSession.downstream() | nil, CodexPooler.Gateway.Transports.Websocket.ResponseSteer.t(), opts()) :: :ok | {:error, WebsocketOwnerContract.owner_error() | :remote_steer_v1_unsupported | :stale_owner}
  def steer_websocket_owner_turn(%CodexSession{} = session, token, downstream, steer, opts)
      when is_binary(token) and is_map(downstream) and is_map(steer) do
    opts = websocket_request_options(opts)
    WebsocketOwnerForwarder.steer_turn(session, token, downstream, steer, opts |> owner_forwarder_opts() |> Keyword.put_new(:timeout, WebsocketOwnerContract.default_downstream_send_timeout_ms()))
  end

  def steer_websocket_owner_turn(_session, _token, _downstream, _steer, _opts), do: {:error, :owner_unavailable}

  @spec preflight_websocket_owner_reconnect(
          CodexSession.t(),
          binary(),
          WebsocketOwnerSession.downstream(),
          <<_::256>>,
          reference(),
          opts()
        ) :: WebsocketOwnerSession.reconnect_preflight_result()
  def preflight_websocket_owner_reconnect(
        %CodexSession{} = session,
        owner_lease_token,
        downstream,
        semantic_turn_key,
        control_ref,
        opts \\ %{}
      ) do
    WebsocketOwnerForwarder.preflight_reconnect(
      session,
      owner_lease_token,
      downstream,
      semantic_turn_key,
      control_ref,
      owner_forwarder_opts(opts)
    )
  end

  @spec cancel_websocket_owner_reconnect(
          CodexSession.t(),
          binary(),
          WebsocketOwnerSession.downstream(),
          <<_::256>>,
          reference(),
          opts()
        ) :: :ok | {:error, WebsocketOwnerContract.owner_error()}
  def cancel_websocket_owner_reconnect(
        %CodexSession{} = session,
        owner_lease_token,
        downstream,
        semantic_turn_key,
        control_ref,
        opts \\ %{}
      ) do
    WebsocketOwnerForwarder.cancel_reconnect(
      session,
      owner_lease_token,
      downstream,
      semantic_turn_key,
      control_ref,
      owner_forwarder_opts(opts)
    )
  end

  defp owner_detach_error(reason, session, opts),
    do: OwnerErrorDiagnostics.normalize(reason, :detach, owner_error_context(session, opts))

  defp owner_detach_result(:ok, _session, _opts), do: :ok
  defp owner_detach_result(:reattachable, _session, _opts), do: :reattachable
  defp owner_detach_result(:suspended, _session, _opts), do: :suspended
  defp owner_detach_result({:error, :stale_owner}, _session, _opts), do: :ok

  defp owner_detach_result({:error, reason}, _session, _opts)
       when reason in [:stale_downstream, :duplicate_downstream],
       do: :detached_stale_downstream

  defp owner_detach_result({:error, reason}, session, opts),
    do: owner_detach_error(reason, session, opts)

  # A malformed owner detach reply — the `{:ok, value}` shape that a remote owner
  # can still produce where only `:ok` or `{:error, owner_error}` is allowed — is
  # contained like any other owner failure so socket terminate cleanup keeps
  # running instead of crashing mid-detach, and is announced so the containment
  # stays visible rather than masquerading as a real owner crash.
  defp owner_detach_result(_malformed_reply, session, opts) do
    Logger.warning(
      "websocket owner reply malformed boundary=detach " <>
        "reply_shape=ok_tuple_with_value canonical_error=owner_crashed"
    )

    owner_detach_error(:owner_crashed, session, opts)
  end

  defp active_turn_reconnect?(%{active_turn_reconnect?: true}), do: true
  defp active_turn_reconnect?(_downstream), do: false

  defp owner_attach_error(reason, session, opts),
    do: OwnerErrorDiagnostics.normalize(reason, :attach, owner_error_context(session, opts))

  @spec close_websocket_session(pid() | term()) :: :ok
  def close_websocket_session(pid) when is_pid(pid), do: UpstreamWebsocketSession.close(pid)
  def close_websocket_session(_session), do: :ok

  @spec register_codex_session_continuity(
          CodexSession.t(),
          payload(),
          map() | binary(),
          opts()
        ) :: :ok | {:error, term()}
  def register_codex_session_continuity(session, payload, response_body, opts \\ %{}) do
    SessionContinuity.register_codex_session_continuity(
      session,
      payload,
      response_body,
      websocket_request_options(opts)
    )
  end

  @spec start_codex_turn(CodexSession.t(), Request.t(), opts()) :: turn_result()
  def start_codex_turn(session, request, opts \\ %{}) do
    SessionContinuity.start_codex_turn(session, request, websocket_request_options(opts))
  end

  @spec mark_codex_turn_visible(request_ref()) :: :ok
  defdelegate mark_codex_turn_visible(request), to: SessionContinuity

  @spec interrupt_codex_session(session_ref(), opts()) :: {:ok, term()} | {:error, term()}
  def interrupt_codex_session(session, opts \\ %{}) do
    Interruption.interrupt_codex_session(session, websocket_request_options(opts))
  end

  @spec interrupt_codex_turn(session_ref(), opts()) :: {:ok, term()} | {:error, term()}
  def interrupt_codex_turn(session, opts \\ %{}) do
    Interruption.interrupt_codex_turn(session, websocket_request_options(opts))
  end

  @spec interrupt_detached_codex_turn(session_ref(), opts()) ::
          {:ok, term()} | {:error, term()}
  def interrupt_detached_codex_turn(session, opts \\ %{}) do
    Interruption.interrupt_detached_codex_turn(session, websocket_request_options(opts))
  end

  @spec recover_owner_lifecycle_leftovers(session_ref(), atom() | String.t(), opts()) ::
          {:ok, term()} | {:error, term()}
  def recover_owner_lifecycle_leftovers(session, owner_reason, opts \\ %{}) do
    request_options = websocket_request_options(opts)

    Interruption.recover_owner_lifecycle_leftovers(session, owner_reason, request_options)
  end

  defp maybe_put_upstream_websocket_session(opts, upstream_websocket_session, true) do
    RequestOptions.put_transport(opts, upstream_websocket_session: upstream_websocket_session)
  end

  defp maybe_put_upstream_websocket_session(opts, _upstream_websocket_session, false), do: opts

  defp downstream_epoch(%{epoch: epoch}) when is_integer(epoch) and epoch > 0, do: epoch
  defp downstream_epoch(_downstream), do: nil

  defp owner_instance_id(%CodexSession{owner_instance_id: owner_instance_id})
       when is_binary(owner_instance_id),
       do: owner_instance_id

  defp owner_instance_id(_session), do: nil

  defp owner_websocket_opts(opts) do
    opts
    |> RequestOptions.for_websocket()
    |> RequestOptions.put_continuity(authenticated_owner_attach: true)
  end

  defp ensure_local_owner_session(%CodexSession{} = session, opts) do
    owner_instance_id = Atom.to_string(node())

    if session.owner_instance_id == owner_instance_id do
      start_opts = [
        codex_session_id: session.id,
        pool_id: session.pool_id,
        api_key_id: session.api_key_id,
        owner_lease_token: session.owner_lease_token,
        owner_instance_id: owner_instance_id,
        request_id: request_id(opts),
        idle_shutdown_ms: OperationalSettings.current().websocket_owner_idle_timeout_ms
      ]

      start_opts =
        start_opts
        |> maybe_put_owner_upstream(opts)
        |> maybe_put_owner_handoff_timeouts(opts)

      case WebsocketOwnerSession.start_owner(start_opts) do
        {:ok, _pid} -> :ok
        {:ok, _pid, :existing} -> :ok
        {:error, reason} -> {:error, reason}
      end
    else
      :ok
    end
  end

  defp attach_owner_downstream(%CodexSession{} = session, opts) do
    with :ok <- SessionContinuity.validate_owner_token(session, session.owner_lease_token),
         {:ok, owner} <-
           WebsocketOwnerForwarder.resolve_owner(session, owner_forwarder_opts(opts)) do
      attach_owner(owner, session.id, owner_downstream_target(opts), opts)
    else
      {:error, reason} -> {:error, reason}
    end
  end

  defp owner_attach_opts(%RequestOptions{
         transport: %{websocket_owner: %{reject_if_busy?: true}}
       }),
       do: [reject_if_busy: true]

  defp owner_attach_opts(%RequestOptions{continuity: %{semantic_turn_key: semantic}})
       when is_binary(semantic) and byte_size(semantic) == 32,
       do: [replay_attach?: true]

  defp owner_attach_opts(_opts), do: []

  defp owner_downstream_target(%RequestOptions{
         transport: %{websocket_owner: %{downstream: %{pid: pid, correlation_id: correlation_id}}}
       })
       when is_pid(pid) and is_binary(correlation_id) do
    %{pid: pid, correlation_id: correlation_id}
  end

  defp owner_downstream_target(_opts), do: %{pid: self(), correlation_id: Ecto.UUID.generate()}

  # An owner on this node that does not answer an attach within the owner call
  # budget answers the timeout, as a remote one does, and the attach is
  # abandoned the same way (findings#270 rows 270-284 and 270-248): the call's
  # exit used to reach the socket's control path, which closed the socket
  # `1011 websocket initialization unavailable`, and the owner that took the
  # attach late made the socket that gave up its downstream in place of the
  # live one.
  defp attach_owner({:local, owner_instance_id}, codex_session_id, downstream, opts) do
    with {:ok, pid} <-
           WebsocketOwnerSession.lookup(
             codex_session_id,
             owner_lookup_metadata(owner_instance_id, opts)
           ) do
      attach_local_owner(pid, codex_session_id, downstream, opts)
    end
  end

  # An attach that timed out may still reach the owner, which would then make
  # this socket, gone by then, its downstream in place of the live one
  # (findings#270 row 270-248): the socket abandons it before giving up.
  defp attach_owner({:remote, node, _owner_instance_id}, codex_session_id, downstream, opts) do
    forwarder_opts = owner_forwarder_opts(opts)

    case WebsocketOwnerForwarder.call_remote(
           node,
           :remote_attach_downstream,
           WebsocketOwnerForwarder.remote_attach_args(
             codex_session_id,
             downstream,
             owner_attach_opts(opts)
           ),
           Keyword.put_new(forwarder_opts, :timeout, WebsocketOwnerContract.default_owner_call_timeout_ms())
         ) do
      {:error, :owner_forward_timeout} = timeout ->
        :ok = WebsocketOwnerForwarder.abandon_remote_attach(node, codex_session_id, downstream, forwarder_opts)
        timeout

      result ->
        result
    end
  end

  # A detach an owner on this node does not answer within the owner call
  # budget answers the timeout a remote owner's does, and the turn is left to
  # the owner (findings#270 rows 270-284 and 270-257): the call's exit used to
  # end the socket's cleanup as a control path failure.
  defp detach_owner({:local, owner_instance_id}, codex_session_id, downstream, opts) do
    with {:ok, pid} <-
           WebsocketOwnerSession.lookup(
             codex_session_id,
             owner_lookup_metadata(owner_instance_id, opts)
           ) do
      local_owner_call(fn -> WebsocketOwnerSession.detach_downstream(pid, downstream) end)
    end
  end

  # The remote owner runs the same `detach_downstream` call a local detach
  # makes, under the same owner call budget, and for a pre-visible turn that
  # call arms the replay in a database transaction (a lock wait or a
  # connection-checkout queue on the owner node counts against it). The caller
  # waits as long as the owner may take: with the one-second downstream send
  # budget the closing socket read `owner_forward_timeout` while a slower arm
  # was still running, and its owner-lost recovery interrupted the turn
  # `owner_unavailable` under it, so the arm failed and the resend had nothing
  # to redeem (findings#206 row 206-212). This
  # detach runs in the socket's deferred cleanup task, so the longer wait does
  # not hold the closing socket.
  defp detach_owner({:remote, node, _owner_instance_id}, codex_session_id, downstream, opts) do
    WebsocketOwnerForwarder.call_remote(
      node,
      :remote_cancel_downstream,
      [codex_session_id, downstream],
      opts
      |> owner_forwarder_opts()
      |> Keyword.put_new(:timeout, WebsocketOwnerContract.default_owner_call_timeout_ms())
    )
  end

  # Read as the remote call's failures are: the downstream stays attached for
  # the socket's ordinary detach after its drain, which queues behind this call
  # at the owner (findings#270 row 270-284).
  defp detach_previsible_owner({:local, owner_instance_id}, codex_session_id, downstream, opts) do
    with {:ok, pid} <-
           WebsocketOwnerSession.lookup(
             codex_session_id,
             owner_lookup_metadata(owner_instance_id, opts)
           ) do
      local_owner_call(fn -> WebsocketOwnerSession.detach_previsible_downstream(pid, downstream) end)
    end
  end

  defp detach_previsible_owner({:remote, node, _owner_instance_id}, codex_session_id, downstream, opts) do
    WebsocketOwnerForwarder.detach_previsible_remote_downstream(
      node,
      codex_session_id,
      downstream,
      owner_forwarder_opts(opts)
    )
  end

  defp attach_local_owner(pid, codex_session_id, downstream, opts) do
    case local_owner_call(fn -> WebsocketOwnerSession.attach_downstream(pid, downstream, owner_attach_opts(opts)) end) do
      {:error, :owner_forward_timeout} = timeout ->
        :ok = WebsocketOwnerForwarder.remote_abandon_attach_v1(codex_session_id, Map.take(downstream, [:pid, :correlation_id]))
        timeout

      result ->
        result
    end
  end

  defp local_owner_call(call) do
    call.()
  catch
    :exit, {:timeout, _call} -> {:error, :owner_forward_timeout}
    :exit, _reason -> {:error, :owner_unavailable}
  end

  defp cancel_owner_turn({:local, owner_instance_id}, codex_session_id, downstream, reason, opts) do
    with {:ok, pid} <-
           WebsocketOwnerSession.lookup(
             codex_session_id,
             owner_lookup_metadata(owner_instance_id, opts)
           ) do
      WebsocketOwnerSession.cancel_downstream(pid, downstream, reason)
    end
  end

  # The one-second budget stays on purpose (findings#206 row 206-242): the
  # erpc timeout only abandons the reply, the owner-node process still makes
  # the owner call under the owner's own budget, and the owner cancels and
  # settles the turn whether or not this caller is still waiting. Nothing here
  # reads the answer; the socket awaits the response task, which ends when the
  # owner, having cancelled the turn, answers its pending submission.
  defp cancel_owner_turn(
         {:remote, node, _owner_instance_id},
         codex_session_id,
         downstream,
         reason,
         opts
       ) do
    WebsocketOwnerForwarder.cancel_remote_downstream(
      node,
      codex_session_id,
      downstream,
      reason,
      opts
      |> owner_forwarder_opts()
      |> Keyword.put_new(:timeout, WebsocketOwnerContract.default_downstream_send_timeout_ms())
    )
  end

  defp owner_forwarder_opts(%RequestOptions{
         transport: %{websocket_owner: %{forwarder_opts: opts}}
       })
       when is_list(opts),
       do: opts

  defp owner_forwarder_opts(opts) do
    opts
    |> websocket_request_options()
    |> owner_forwarder_opts()
  end

  defp owner_lookup_metadata(owner_instance_id, opts) do
    [owner_instance_id: owner_instance_id, request_id: request_id(opts)]
  end

  defp owner_error_context(%CodexSession{} = session, %RequestOptions{} = opts) do
    %{
      request_id: request_id(opts),
      codex_session_id: session.id,
      owner_instance_id: session.owner_instance_id,
      proxy_instance_id: Atom.to_string(node())
    }
  end

  defp maybe_put_owner_upstream(start_opts, %RequestOptions{
         transport: %{websocket_owner: %{forwarder_opts: opts}}
       }) do
    case Keyword.get(opts, :upstream) do
      nil -> start_opts
      upstream -> Keyword.put(start_opts, :upstream, upstream)
    end
  end

  @owner_handoff_timeout_keys [:handoff_soft_timeout_ms, :handoff_absolute_timeout_ms]

  # `WebsocketOwnerSession.start_owner/1` reads its handoff timeouts from its
  # own option list, and the forwarder options are the only request-scoped
  # carrier for them, so copy positive integer values through beside the
  # upstream boundary. Absent or malformed values keep the owner defaults.
  defp maybe_put_owner_handoff_timeouts(start_opts, %RequestOptions{
         transport: %{websocket_owner: %{forwarder_opts: opts}}
       }) do
    Enum.reduce(@owner_handoff_timeout_keys, start_opts, fn key, acc ->
      case Keyword.get(opts, key) do
        timeout_ms when is_integer(timeout_ms) and timeout_ms > 0 ->
          Keyword.put(acc, key, timeout_ms)

        _absent_or_invalid ->
          acc
      end
    end)
  end

  defp websocket_metadata(opts) do
    opts = websocket_request_options(opts)

    %{
      request_id: request_id(opts),
      endpoint: "/backend-api/codex/responses",
      transport: "websocket"
    }
  end

  defp request_id(%RequestOptions{} = opts), do: opts.request_metadata.request_id
  defp websocket_request_options(%RequestOptions{} = opts), do: RequestOptions.for_websocket(opts)
  defp websocket_request_options(opts), do: RequestOptions.for_websocket(opts)
end
