defmodule CodexPoolerWeb.Runtime.BackendCodexController do
  use CodexPoolerWeb, :controller

  alias CodexPooler.Gateway
  alias CodexPooler.Gateway.Metadata
  alias CodexPooler.Gateway.OpenAICompatibility.{Chat, ChatCompletions}
  alias CodexPooler.Gateway.Payloads.{CompactionTrigger, RequestOptions}
  alias CodexPooler.Gateway.Payloads.RequestOptions.CompactionProjectionContext
  alias CodexPooler.RouteClass
  alias CodexPoolerWeb.GatewayControllerHelpers, as: GatewayHelpers
  alias CodexPoolerWeb.PublicGatewayDispatch

  # The Codex turn routes, whose Pool-exhausted refusal the Codex Desktop app
  # reads as `GatewayHelpers.native_usage_limit_answer/2` renders it
  # (findings#279 point 2).
  @codex_turn_endpoints ["/backend-api/codex/responses", "/backend-api/codex/v1/responses", "/backend-api/codex/responses/compact", "/backend-api/codex/v1/responses/compact"]

  def models(conn, _params) do
    serve_models(conn, "/backend-api/codex/models", "/backend-api/codex/models")
  end

  def v1_models(conn, _params) do
    serve_models(conn, "/backend-api/codex/v1/models", "/backend-api/codex/models")
  end

  def search(conn, _params) do
    proxy(conn, "/backend-api/codex/alpha/search", "/backend-api/codex/alpha/search")
  end

  def image_generations(conn, _params) do
    proxy(
      conn,
      "/backend-api/codex/images/generations",
      "/backend-api/codex/images/generations",
      native_image_request?: true,
      image_generation_permission_required?: true
    )
  end

  def image_edits(conn, _params) do
    proxy(
      conn,
      "/backend-api/codex/images/edits",
      "/backend-api/codex/images/edits",
      native_image_request?: true,
      image_generation_permission_required?: true
    )
  end

  def responses(conn, _params) do
    proxy(conn, "/backend-api/codex/responses", "/backend-api/codex/responses")
  end

  def v1_responses(conn, _params) do
    proxy(
      conn,
      "/backend-api/codex/v1/responses",
      "/backend-api/codex/responses",
      "/backend-api/codex/responses"
    )
  end

  def compact_responses(conn, _params) do
    proxy(conn, "/backend-api/codex/responses/compact", "/backend-api/codex/responses/compact")
  end

  def v1_compact_responses(conn, _params) do
    proxy(
      conn,
      "/backend-api/codex/v1/responses/compact",
      "/backend-api/codex/responses/compact",
      "/backend-api/codex/responses/compact"
    )
  end

  def v1_chat_completions(conn, params) do
    chat_completions(
      conn,
      params,
      "/backend-api/codex/v1/chat/completions",
      "/backend-api/codex/responses"
    )
  end

  def transcribe(conn, _params) do
    with {:ok, auth} <- GatewayHelpers.authenticate(conn),
         {:ok, payload} <- GatewayHelpers.read_multipart_body(conn) do
      result =
        GatewayHelpers.admit(
          conn,
          RouteClass.audio_transcription(),
          %{endpoint: "/backend-api/transcribe"},
          fn ->
            opts =
              conn
              |> GatewayHelpers.request_opts()
              |> Map.put(:upstream_endpoint, "/backend-api/transcribe")
              |> Map.put(:forced_transcription_model, Gateway.backend_transcription_model())
              |> RequestOptions.from_conn_metadata("/backend-api/transcribe", payload)

            Gateway.execute_multipart(auth, "/backend-api/transcribe", payload, opts)
          end
        )

      GatewayHelpers.send_or_error(conn, result)
    else
      {:error, reason} -> GatewayHelpers.send_error(conn, reason)
    end
  end

  def responses_stream(conn, _params) do
    PublicGatewayDispatch.websocket(
      conn,
      &GatewayHelpers.upgrade_responses_websocket(conn, &1),
      authenticator: &GatewayHelpers.authenticate/1
    )
  end

  defp proxy(conn, local_endpoint, upstream_endpoint) do
    proxy(conn, local_endpoint, upstream_endpoint, local_endpoint, [])
  end

  defp proxy(conn, local_endpoint, upstream_endpoint, private_opts) when is_list(private_opts) do
    proxy(conn, local_endpoint, upstream_endpoint, local_endpoint, private_opts)
  end

  defp proxy(conn, local_endpoint, upstream_endpoint, accounting_endpoint)
       when is_binary(accounting_endpoint) do
    proxy(conn, local_endpoint, upstream_endpoint, accounting_endpoint, [])
  end

  defp proxy(conn, local_endpoint, upstream_endpoint, accounting_endpoint, private_opts) do
    result =
      with {:ok, auth} <- GatewayHelpers.authenticate(conn),
           {:ok, payload} <- GatewayHelpers.read_json_body(conn) do
        proxy_json_payload(
          conn,
          local_endpoint,
          upstream_endpoint,
          accounting_endpoint,
          auth,
          payload,
          private_opts
        )
      end

    result = if local_endpoint in @codex_turn_endpoints, do: GatewayHelpers.native_usage_limit_answer(conn, result), else: result
    GatewayHelpers.send_or_error(conn, result)
  end

  defp proxy_json_payload(
         conn,
         local_endpoint,
         upstream_endpoint,
         accounting_endpoint,
         auth,
         payload,
         private_opts
       ) do
    opts =
      conn
      |> GatewayHelpers.request_opts()
      |> Map.merge(Map.new(private_opts))

    case CompactionTrigger.prepare_bridge(local_endpoint, payload) do
      :passthrough ->
        PublicGatewayDispatch.dispatch_json_payload(
          conn,
          auth,
          local_endpoint,
          upstream_endpoint,
          accounting_endpoint,
          payload,
          request_opts: opts
        )

      {:ok, compact_payload} ->
        proxy_compaction_trigger_bridge(
          conn,
          local_endpoint,
          auth,
          payload,
          compact_payload,
          opts,
          CompactionTrigger.compaction_result_transport(payload)
        )

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp proxy_compaction_trigger_bridge(
         conn,
         local_endpoint,
         auth,
         downstream_payload,
         compact_payload,
         opts,
         result_transport
       ) do
    compact_endpoint = "/backend-api/codex/responses/compact"
    compact_payload = CompactionTrigger.put_client_fields(compact_payload, downstream_payload)

    conn
    |> PublicGatewayDispatch.dispatch_json_payload(
      auth,
      compact_endpoint,
      "/backend-api/codex/responses",
      compact_endpoint,
      compact_payload,
      admission_endpoint: local_endpoint,
      request_opts:
        opts
        |> Map.put(:compaction_trigger_bridge?, true)
        |> Map.put(:compaction_result_transport, result_transport)
        |> Map.put(
          :compaction_projection_context,
          CompactionProjectionContext.new(downstream_payload, compact_payload)
        )
    )
    |> CompactionTrigger.adapt_gateway_result()
  end

  defp serve_models(conn, endpoint, accounting_endpoint) do
    case GatewayHelpers.authenticate(conn) do
      {:ok, auth} ->
        result =
          GatewayHelpers.admit(
            conn,
            RouteClass.proxy_http(),
            %{endpoint: endpoint},
            fn ->
              Metadata.serve_codex_models(auth, metadata_request_options(conn, accounting_endpoint))
            end
          )

        GatewayHelpers.send_or_error(conn, result)

      {:error, reason} ->
        GatewayHelpers.send_error(conn, reason)
    end
  end

  defp chat_completions(conn, params, local_endpoint, accounting_endpoint) do
    PublicGatewayDispatch.coerced(
      conn,
      fn ->
        with {:ok, payload} <- GatewayHelpers.read_json_body(conn) do
          Chat.coerce(payload, chat_request_opts(conn, params))
        end
      end,
      fn decoded, %{chat_payload: chat_payload} ->
        ChatCompletions.normalize_response(decoded, chat_payload)
      end,
      authenticator: &GatewayHelpers.authenticate/1,
      local_endpoint: local_endpoint,
      accounting_endpoint: accounting_endpoint
    )
  end

  defp chat_request_opts(conn, params) do
    conn
    |> GatewayHelpers.request_opts()
    |> Map.put(:upstream_endpoint, "/backend-api/codex/responses")
    |> maybe_mark_chat_stream(params)
  end

  defp maybe_mark_chat_stream(opts, %{"stream" => true} = params),
    do: opts |> Map.put(:public_openai_chat_stream, true) |> Map.put(:openai_chat_payload, params)

  defp maybe_mark_chat_stream(opts, params),
    do:
      opts
      |> Map.put(:collect_openai_response_stream, true)
      |> Map.put(:openai_chat_payload, params)

  defp metadata_request_options(conn, endpoint) do
    conn
    |> GatewayHelpers.request_opts()
    |> RequestOptions.from_conn_metadata(endpoint, %{})
  end
end
