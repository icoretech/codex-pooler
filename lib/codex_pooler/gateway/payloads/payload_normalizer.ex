defmodule CodexPooler.Gateway.Payloads.PayloadNormalizer do
  @moduledoc false

  alias CodexPooler.Access.APIKeys.ReasoningEffortPolicy.Decision
  alias CodexPooler.Catalog.Model
  alias CodexPooler.Gateway.OpenAICompatibility.Error
  alias CodexPooler.Gateway.OperationalSettings
  alias CodexPooler.Gateway.Payloads.CompactionTrigger
  alias CodexPooler.Gateway.Payloads.ContinuityPayload
  alias CodexPooler.Gateway.Payloads.DebugPayloadSummary
  alias CodexPooler.Gateway.Payloads.ReasoningEffort
  alias CodexPooler.Gateway.Payloads.RequestOptions
  alias CodexPooler.Gateway.Payloads.RequestOptions.CompactionProjectionContext
  alias CodexPooler.Gateway.Payloads.ToolResultShape
  alias CodexPooler.Gateway.Payloads.ToolSchemaLowering
  alias CodexPooler.Gateway.Routing.ModelMetadata

  defmodule HTTPBody do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:chunks, :routing]
    defstruct @enforce_keys

    @type t :: %__MODULE__{chunks: [binary()], routing: map()}
  end

  defmodule PreparedJSON do
    @moduledoc false
    @derive {Inspect, only: []}
    @enforce_keys [:encoded, :upstream_previous_response_id?, :reasoning_effort_snapshot, :prompt_cache_controls_downgraded, :upstream_input_index_map, :compaction_projection]
    defstruct @enforce_keys

    @type t :: t(binary())
    @type t(body) :: %__MODULE__{
            encoded: body,
            upstream_previous_response_id?: boolean(),
            reasoning_effort_snapshot: map(),
            prompt_cache_controls_downgraded: boolean(),
            upstream_input_index_map: RequestOptions.RuntimeContext.upstream_input_index_map(),
            compaction_projection: CompactionProjectionContext.safe_projection() | nil
          }
  end

  @backend_turn_state_client_metadata_key "x-codex-turn-state"
  @backend_turn_state_param "client_metadata.x-codex-turn-state"
  @backend_turn_state_max_bytes 4_096
  @websocket_responses_lite_client_metadata_key "ws_request_header_x_openai_internal_codex_responses_lite"

  @prompt_cache_adaptation_endpoints [
    "/backend-api/codex/responses",
    "/backend-api/codex/responses/compact"
  ]
  @prompt_cache_breakpoint_types ~w(input_text input_image input_file)
  @prompt_cache_opaque_schema_keys ~w(output_schema parameters schema)
  @schema_definition_keys ~w(properties $defs definitions)
  @schema_list_keys ~w(anyOf oneOf allOf)

  @ultra_rewrite_targets ~w(max xhigh high medium low)

  # Request controls removed on every surface before dispatch. Client-supplied
  # max_output_tokens is forwarded: the provider enforces it in Full and Lite.
  # Removal here does not imply that the backend refuses every other control.
  # `metadata` joined on 2026-10-06: the backend now answers it
  # `400 {"detail": "Unsupported parameter: metadata"}` over HTTP and the same
  # text in a codeless error frame on the websocket, an empty object included,
  # Full and Lite (direct probe, findings#333). It is client bookkeeping that
  # changes nothing the model generates, so dropping it keeps a request the
  # backend would refuse whole; `/v1` still validates it with the public API's
  # shape (`Responses.validate_metadata/1`).
  @unsupported_upstream_fields ~w(
    metadata
    prompt_cache_retention
    safety_identifier
    temperature
    top_p
  )

  @spec upstream_payload(map(), Model.t(), String.t(), RequestOptions.t()) ::
          {:ok, binary() | {:multipart, list()}}
          | {:error, CodexPooler.JSON.encode_error() | Error.reason()}
  def upstream_payload(
        payload,
        %Model{} = model,
        endpoint,
        %RequestOptions{} = request_options,
        opts \\ []
      ) do
    case prepare_upstream_payload(payload, model, endpoint, request_options, opts) do
      {:ok, upstream_payload, _request_options} -> {:ok, upstream_payload}
      {:error, _reason} = error -> error
    end
  end

  @typedoc "`assignment_id:` the selected assignment, so catalog-gated rewrites read its levels."
  @type prepare_option :: {:assignment_id, Ecto.UUID.t() | nil}

  @spec prepare_upstream_payload(map(), Model.t(), String.t(), RequestOptions.t(), [
          prepare_option() | {:http_iodata, boolean()}
        ]) ::
          {:ok, binary() | HTTPBody.t() | {:multipart, list()}, RequestOptions.t()}
          | {:error, CodexPooler.JSON.encode_error() | Error.reason()}
  def prepare_upstream_payload(
        payload,
        %Model{} = model,
        endpoint,
        %RequestOptions{} = request_options,
        opts \\ []
      ) do
    if multipart_endpoint?(endpoint) do
      multipart_payload(payload, model, request_options)
    else
      json_payload(payload, model, endpoint, request_options, opts)
    end
  end

  @spec backend_client_metadata_turn_state(map()) :: String.t() | nil
  def backend_client_metadata_turn_state(%{"client_metadata" => %{} = metadata}) do
    metadata
    |> Map.get(@backend_turn_state_client_metadata_key)
    |> clean_string()
  end

  def backend_client_metadata_turn_state(%{}), do: nil

  @type backend_compaction_turn_state_validation ::
          :passthrough
          | {:ok, String.t() | nil}
          | {:error, CodexPooler.Gateway.Contracts.gateway_error()}

  @spec validate_backend_compaction_turn_state(map()) ::
          backend_compaction_turn_state_validation()
  def validate_backend_compaction_turn_state(%{} = payload) do
    case CompactionTrigger.prepare_bridge("/backend-api/codex/responses", payload) do
      {:ok, _compact_payload} -> validate_backend_compaction_turn_state_value(payload)
      :passthrough -> :passthrough
      {:error, _reason} -> :passthrough
    end
  end

  defp validate_backend_compaction_turn_state_value(payload) do
    case payload do
      %{"client_metadata" => %{} = metadata} ->
        case Map.fetch(metadata, @backend_turn_state_client_metadata_key) do
          :error -> {:ok, nil}
          {:ok, value} -> validate_backend_compaction_turn_state_field(value)
        end

      %{"client_metadata" => _metadata} ->
        {:ok, nil}

      %{} ->
        {:ok, nil}
    end
  end

  defp validate_backend_compaction_turn_state_field(value) when is_binary(value) do
    if ascii_http_field_value?(value) do
      value = trim_ascii_spaces(value)

      if byte_size(value) in 1..@backend_turn_state_max_bytes do
        {:ok, value}
      else
        invalid_backend_compaction_turn_state()
      end
    else
      invalid_backend_compaction_turn_state()
    end
  end

  defp validate_backend_compaction_turn_state_field(_value) do
    invalid_backend_compaction_turn_state()
  end

  defp ascii_http_field_value?(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.all?(&(&1 in 0x20..0x7E))
  end

  defp trim_ascii_spaces(value) do
    value
    |> :binary.bin_to_list()
    |> Enum.drop_while(&(&1 == 0x20))
    |> Enum.reverse()
    |> Enum.drop_while(&(&1 == 0x20))
    |> Enum.reverse()
    |> :binary.list_to_bin()
  end

  defp invalid_backend_compaction_turn_state do
    {:error,
     Error.invalid_request(
       "client_metadata x-codex-turn-state must be a nonblank 1-4096 byte ASCII HTTP field value",
       @backend_turn_state_param
     )}
  end

  @spec normalize(map()) :: {:ok, map()}
  def normalize(%{} = payload) do
    {:ok, normalize_backend_codex_websocket_input(payload, nil)}
  end

  @spec validate(map(), RequestOptions.t()) :: :ok | {:error, Error.reason()}
  def validate(payload, %RequestOptions{} = request_options) do
    with :ok <- validate_compact_projection(payload, request_options),
         :ok <- validate_native_responses_shape(payload, request_options),
         :ok <- validate_programmatic_tool_calling(payload, request_options) do
      validate_tool_choice(payload, request_options)
    end
  end

  # The Codex backend refuses the `programmatic_tool_calling` tool type when the
  # model is served Full (`400 {"detail": "Unsupported tool type:
  # programmatic_tool_calling"}` over HTTP, the same text in a codeless error
  # frame on the websocket) and accepts it in a Lite `additional_tools` manifest
  # (direct probe 2026-10-06, findings#333, both transports). A public `/v1`
  # declaration is refused before dispatch when the resolved serving mode is
  # Full and forwarded in the manifest under Lite; native routes keep relaying
  # the provider's answer.
  defp validate_programmatic_tool_calling(%{"tools" => tools}, %RequestOptions{} = request_options) when is_list(tools) do
    if RequestOptions.OpenAICompatibility.translated_responses_surface?(request_options.openai_compatibility) and
         not RequestOptions.use_responses_lite?(request_options) and
         Enum.any?(tools, &match?(%{"type" => "programmatic_tool_calling"}, &1)),
       do: {:error, Error.invalid_request("programmatic_tool_calling is not supported on a Full Responses backend", "tools")},
       else: :ok
  end

  defp validate_programmatic_tool_calling(_payload, _request_options), do: :ok

  defp validate_native_responses_shape(
         payload,
         %RequestOptions{
           transport: %{upstream_endpoint: "/backend-api/codex/responses"},
           openai_compatibility: %{source_endpoint: nil}
         }
       ) do
    with :ok <- validate_native_responses_input(payload) do
      validate_native_responses_tools(payload)
    end
  end

  defp validate_native_responses_shape(_payload, %RequestOptions{}), do: :ok

  defp validate_native_responses_input(%{"input" => input}) when is_list(input), do: :ok

  defp validate_native_responses_input(%{"input" => _input}),
    do: {:error, Error.invalid_request("input must be an array", "input")}

  defp validate_native_responses_input(%{}), do: :ok

  defp validate_native_responses_tools(%{"tools" => tools}) when is_list(tools), do: :ok

  defp validate_native_responses_tools(%{"tools" => _tools}),
    do: {:error, Error.invalid_request("tools must be an array", "tools")}

  defp validate_native_responses_tools(%{}), do: :ok

  defp validate_compact_projection(
         payload,
         %RequestOptions{transport: %{upstream_endpoint: "/backend-api/codex/responses/compact"}} =
           request_options
       ) do
    case validate_compact_input(payload, request_options) do
      :ok -> CompactionTrigger.validate_projection(payload)
      {:error, _reason} = error -> error
    end
  end

  defp validate_compact_projection(_payload, %RequestOptions{}), do: :ok

  defp validate_compact_input(
         %{"input" => []},
         %RequestOptions{payload_context: %{compaction_trigger_bridge?: true}}
       ),
       do: :ok

  defp validate_compact_input(%{"input" => []}, request_options) do
    if RequestOptions.use_responses_lite?(request_options) do
      :ok
    else
      {:error, Error.invalid_request("input must be a non-empty array", "input")}
    end
  end

  defp validate_compact_input(_payload, _request_options), do: :ok

  defp validate_tool_choice(%{"tool_choice" => tool_choice}, request_options)
       when is_map(tool_choice) do
    if RequestOptions.use_responses_lite?(request_options) and not named_function_choice?(tool_choice),
      do: {:error, Error.unsupported_parameter("tool_choice")},
      else: :ok
  end

  defp validate_tool_choice(_payload, _request_options), do: :ok

  # The provider resolves a named function against Lite's additional_tools manifest.
  defp named_function_choice?(%{"type" => "function", "name" => name} = choice)
       when map_size(choice) == 2 and is_binary(name),
       do: String.trim(name) != ""

  defp named_function_choice?(_choice), do: false

  defp json_payload(payload, model, endpoint, request_options, opts) do
    format = if Keyword.get(opts, :http_iodata, false), do: :http_iodata, else: :binary

    with {:ok, prepared, debug_input, upstream_payload} <- normalize_json_payload(payload, model, endpoint, request_options, opts[:assignment_id], format) do
      debug_payload = maybe_record_gateway_debug_payload(endpoint, debug_input, upstream_payload, request_options)
      {:ok, prepared.encoded, apply_prepared_json_options(prepared, request_options, debug_payload)}
    end
  end

  @doc false
  @spec prepare_json_payload(map(), Model.t(), String.t(), RequestOptions.t(), [prepare_option()]) ::
          {:ok, PreparedJSON.t()} | {:error, CodexPooler.JSON.encode_error() | Error.reason()}
  def prepare_json_payload(payload, model, endpoint, %RequestOptions{} = request_options, opts) do
    with {:ok, prepared, _debug_input, _upstream_payload} <- normalize_json_payload(payload, model, endpoint, request_options, opts[:assignment_id], :binary) do
      {:ok, prepared}
    end
  end

  # The ordinary path already owns these maps. Only the encoded result and
  # derived metadata escape into a candidate cache; decoded variants do not.
  @spec normalize_json_payload(map(), Model.t(), String.t(), RequestOptions.t(), Ecto.UUID.t() | nil, :binary | :http_iodata) ::
          {:ok, PreparedJSON.t(binary() | HTTPBody.t()), map(), map()} | {:error, CodexPooler.JSON.encode_error() | Error.reason()}
  defp normalize_json_payload(payload, model, endpoint, request_options, assignment_id, format) do
    payload =
      payload
      |> Map.new(fn {key, value} -> {to_string(key), value} end)
      |> normalize_reasoning_aliases()
      |> Map.put("model", upstream_model_id(model, endpoint, request_options))

    requested_effort = reasoning_effort(payload)

    payload =
      payload
      |> apply_enforced_payload_policy(request_options)
      |> canonicalize_backend_fast_service_tier()
      |> omit_upstream_auto_default_service_tier()

    applied_effort = reasoning_effort(payload)

    payload = normalize_client_reasoning_effort(payload)

    # The selected assignment's levels, not the Pool-wide union: an `ultra`
    # rewrite must land on a level this assignment's model advertises
    # (findings#221).
    catalog_reasoning_levels =
      ModelMetadata.selected_reasoning_levels(model, assignment_id)

    upstream_payload =
      payload
      |> maybe_strip_unsupported_upstream_fields(endpoint)
      |> remove_client_supplied_responses_lite_metadata()
      |> strip_backend_codex_fields(endpoint, request_options, catalog_reasoning_levels)

    {upstream_payload, prompt_cache_controls_downgraded} =
      adapt_prompt_cache_controls(upstream_payload, request_options)

    upstream_payload =
      maybe_project_compact_payload(upstream_payload, endpoint, request_options)

    upstream_payload =
      finalize_compact_transport_envelope(upstream_payload, endpoint, request_options)

    reasoning_effort_snapshot =
      reasoning_effort_snapshot(
        requested_effort,
        applied_effort,
        reasoning_effort(upstream_payload),
        request_options
      )

    request_options =
      request_options
      |> put_upstream_previous_response_id(upstream_payload)
      |> put_reasoning_effort_snapshot(reasoning_effort_snapshot)
      |> RequestOptions.put_runtime_context(
        prompt_cache_controls_downgraded: prompt_cache_controls_downgraded,
        upstream_input_index_map: upstream_input_index_map(payload, upstream_payload, endpoint, request_options)
      )

    with :ok <- validate(payload, request_options),
         {:ok, encoded} <- encode_upstream(upstream_payload, format) do
      {_compaction_projection, request_options} =
        CompactionProjectionContext.finalize(request_options, upstream_payload)

      {:ok,
       %PreparedJSON{
         encoded: encoded,
         upstream_previous_response_id?: request_options.continuity.upstream_previous_response_id?,
         reasoning_effort_snapshot: reasoning_effort_snapshot,
         prompt_cache_controls_downgraded: prompt_cache_controls_downgraded,
         upstream_input_index_map: request_options.runtime.upstream_input_index_map,
         compaction_projection: request_options.payload_context.compaction_projection
       }, payload, upstream_payload}
    end
  end

  # Keep large unescaped strings (in particular base64 tool results) shared
  # with the decoded request. Coalesce small fragments before handing the
  # vector to Finch. Derive routing from the very same normalized map so
  # reading the two header fields never needs to flatten and decode the body.
  defp encode_upstream(payload, :binary), do: CodexPooler.JSON.encode(payload)

  defp encode_upstream(payload, :http_iodata) do
    chunks = payload |> CodexPooler.JSON.encode_to_iodata!() |> :erlang.iolist_to_iovec()
    {:ok, %HTTPBody{chunks: chunks, routing: Map.take(payload, ["model", "service_tier"])}}
  rescue
    error in [ArgumentError, ErlangError, Protocol.UndefinedError] -> {:error, error}
  end

  @doc false
  @spec apply_prepared_json(PreparedJSON.t(), map(), Model.t(), String.t(), RequestOptions.t()) :: RequestOptions.t()
  def apply_prepared_json(%PreparedJSON{} = prepared, payload, model, endpoint, %RequestOptions{} = request_options) do
    debug_payload =
      if OperationalSettings.current().gateway_debug? do
        debug_input =
          payload
          |> Map.new(fn {key, value} -> {to_string(key), value} end)
          |> normalize_reasoning_aliases()
          |> Map.put("model", upstream_model_id(model, endpoint, request_options))
          |> apply_enforced_payload_policy(request_options)
          |> canonicalize_backend_fast_service_tier()
          |> omit_upstream_auto_default_service_tier()
          |> normalize_client_reasoning_effort()

        maybe_record_gateway_debug_payload(endpoint, debug_input, CodexPooler.JSON.decode!(prepared.encoded), request_options)
      end

    apply_prepared_json_options(prepared, request_options, debug_payload)
  end

  defp apply_prepared_json_options(prepared, request_options, debug_payload) do
    request_options =
      request_options
      |> RequestOptions.put_continuity(upstream_previous_response_id?: prepared.upstream_previous_response_id?)
      |> put_gateway_debug_payload(debug_payload)
      |> put_reasoning_effort_snapshot(prepared.reasoning_effort_snapshot)
      |> RequestOptions.put_runtime_context(
        prompt_cache_controls_downgraded: prepared.prompt_cache_controls_downgraded,
        upstream_input_index_map: prepared.upstream_input_index_map
      )

    if prepared.compaction_projection do
      RequestOptions.put_payload_context(request_options,
        compaction_projection_context: nil,
        compaction_projection: prepared.compaction_projection
      )
    else
      request_options
    end
  end

  # How a provider's `input[N]` maps back to the client's input, so a relayed
  # validation rejection names the item the client sent (findings#254 row
  # 254-61). Between the two lists the Pooler only drops items (unusable
  # encrypted reasoning) or, under Lite on a request that is not anchored on
  # `previous_response_id` (or is anchored on a response served under Full),
  # puts the tool manifest and the instructions message in front
  # (`normalize_backend_codex_responses_lite_input/2`); every other step
  # rewrites items in place. Equal lengths without that prefix are therefore
  # the identity, and a Lite list that grew by exactly the inserted
  # count is a shift. Anything else, including a Lite list that also lost an
  # item, is `:unknown`, and the relayed param then drops the index rather
  # than name another item.
  defp upstream_input_index_map(_payload, _upstream_payload, _endpoint, %RequestOptions{runtime: %{upstream_input_index_map: :unknown}}), do: :unknown

  defp upstream_input_index_map(%{"input" => client} = payload, %{"input" => upstream} = upstream_payload, endpoint, %RequestOptions{} = request_options)
       when is_list(client) and is_list(upstream) do
    cond do
      compact_projection?(endpoint, request_options) ->
        :unknown

      not RequestOptions.use_responses_lite?(request_options) or
          not responses_lite_prefix_sent?(upstream_payload, request_options) ->
        if length(client) == length(upstream), do: :identity, else: :unknown

      anchored_upstream_request?(upstream_payload) ->
        declared_prefix_index_map(payload, client, upstream)

      true ->
        responses_lite_index_map(payload, client, upstream)
    end
  end

  defp upstream_input_index_map(_payload, _upstream_payload, _endpoint, _request_options), do: :unknown

  defp compact_projection?(endpoint, %RequestOptions{} = request_options) do
    endpoint == "/backend-api/codex/responses/compact" or
      request_options.transport.upstream_endpoint == "/backend-api/codex/responses/compact" or
      request_options.payload_context.compaction_trigger_bridge?
  end

  # An anchor served under Full gets only the prefix the client declared at
  # top level (`declared_responses_lite_prefix/3`), in front of its input.
  defp declared_prefix_index_map(payload, client, upstream) do
    {tools_present?, tools, _payload} = pop_responses_lite_tools(payload)
    inserted = length(declared_responses_lite_prefix(tools_present?, tools, Map.get(payload, "instructions")))

    cond do
      length(upstream) != length(client) + inserted -> :unknown
      inserted == 0 -> :identity
      true -> {:shift, 0, inserted}
    end
  end

  defp responses_lite_index_map(payload, client, upstream) do
    {tools_present?, tools, _payload} = pop_responses_lite_tools(payload)
    {prefix, rest} = responses_lite_tools_prefix(client, tools_present?, tools)
    instructions = payload |> Map.get("instructions") |> maybe_responses_lite_instructions() |> length()

    {leading, inserted} =
      if length(rest) < length(client), do: {1, instructions}, else: {0, length(prefix) + instructions}

    if length(upstream) == length(client) + inserted, do: {:shift, leading, inserted}, else: :unknown
  end

  defp multipart_payload(payload, _model, %RequestOptions{} = request_options) do
    upload = request_options.payload_context.media_upload

    with {:ok, array_fields} <- transcription_array_fields(payload, request_options),
         {:ok, stream} <- upload_stream(upload) do
      prompt_fields =
        [{:prompt, Map.get(payload, "prompt")}]
        |> Enum.reject(fn {_key, value} -> blank?(value) end)
        |> Enum.map(fn {key, value} -> {key, to_string(value)} end)

      file_part =
        {:file, {stream, filename: upload.redacted_filename, content_type: upload.content_type, size: upload.size}}

      {:ok, {:multipart, [file_part | prompt_fields ++ array_fields]}, request_options}
    end
  end

  defp adapt_prompt_cache_controls(
         payload,
         %RequestOptions{transport: %{upstream_endpoint: endpoint}}
       )
       when endpoint in @prompt_cache_adaptation_endpoints do
    top_level_removed? = Map.has_key?(payload, "prompt_cache_options")
    payload = Map.delete(payload, "prompt_cache_options")
    {payload, breakpoint_removed?} = remove_supported_prompt_cache_breakpoints(payload)

    {payload, top_level_removed? or breakpoint_removed?}
  end

  defp adapt_prompt_cache_controls(payload, %RequestOptions{}), do: {payload, false}

  defp remove_supported_prompt_cache_breakpoints(value) when is_list(value) do
    Enum.map_reduce(value, false, fn nested, removed? ->
      {nested, nested_removed?} = remove_supported_prompt_cache_breakpoints(nested)
      {nested, removed? or nested_removed?}
    end)
  end

  defp remove_supported_prompt_cache_breakpoints(%{} = value) do
    {value, remove_here?} = remove_own_prompt_cache_breakpoint(value)
    tool_result? = ToolResultShape.tool_result?(value)

    Enum.reduce(value, {%{}, remove_here?}, fn {key, nested}, {result, removed?} ->
      {nested, nested_removed?} = remove_nested_prompt_cache_breakpoints(key, nested, tool_result?)
      {Map.put(result, key, nested), removed? or nested_removed?}
    end)
  end

  defp remove_supported_prompt_cache_breakpoints(value), do: {value, false}

  defp remove_own_prompt_cache_breakpoint(%{"type" => type, "prompt_cache_breakpoint" => _breakpoint} = value)
       when type in @prompt_cache_breakpoint_types,
       do: {Map.delete(value, "prompt_cache_breakpoint"), true}

  defp remove_own_prompt_cache_breakpoint(value), do: {value, false}

  # A tool result is the caller's data and a schema is opaque JSON: only the direct typed content
  # parts of an output list are protocol content, everything else below them is left as received.
  defp remove_nested_prompt_cache_breakpoints(key, nested, _tool_result?) when key in @prompt_cache_opaque_schema_keys, do: {nested, false}

  defp remove_nested_prompt_cache_breakpoints("output", parts, true) when is_list(parts) do
    Enum.map_reduce(parts, false, fn part, removed? ->
      {part, part_removed?} = if is_map(part), do: remove_own_prompt_cache_breakpoint(part), else: {part, false}
      {part, removed? or part_removed?}
    end)
  end

  defp remove_nested_prompt_cache_breakpoints(key, nested, true) when key in ["output", "result"], do: {nested, false}
  defp remove_nested_prompt_cache_breakpoints(_key, nested, _tool_result?), do: remove_supported_prompt_cache_breakpoints(nested)

  defp transcription_array_fields(
         payload,
         %RequestOptions{
           openai_compatibility: %{source_endpoint: "/v1/audio/transcriptions"}
         }
       ) do
    Enum.reduce_while(
      [{"keywords", "keywords[]"}, {"languages", "languages[]"}],
      {:ok, []},
      fn {field, part_name}, {:ok, parts} ->
        case append_transcription_array(payload, parts, field, part_name) do
          {:ok, parts} -> {:cont, {:ok, parts}}
          {:error, _reason} = error -> {:halt, error}
        end
      end
    )
  end

  defp transcription_array_fields(_payload, %RequestOptions{}), do: {:ok, []}

  defp append_transcription_array(payload, parts, field, part_name) do
    case Map.fetch(payload, field) do
      :error ->
        {:ok, parts}

      {:ok, values} when is_list(values) ->
        if Enum.all?(values, &is_binary/1),
          do: {:ok, parts ++ Enum.map(values, &{part_name, &1})},
          else: invalid_transcription_array(field)

      {:ok, _value} ->
        invalid_transcription_array(field)
    end
  end

  defp invalid_transcription_array(field) do
    {:error, Error.reason(400, "invalid_request", "#{field} must be a list of strings", field)}
  end

  defp upstream_model_id(
         %Model{},
         endpoint,
         %RequestOptions{
           payload_context: %{native_image_request?: true},
           routing: %{effective_model: effective_model}
         }
       )
       when endpoint in [
              "/backend-api/codex/images/generations",
              "/backend-api/codex/images/edits"
            ] and is_binary(effective_model) and effective_model != "",
       do: effective_model

  defp upstream_model_id(%Model{} = model, _endpoint, %RequestOptions{}),
    do: model.upstream_model_id

  defp upload_stream(%{path: path}) when is_binary(path) do
    with {:ok, %File.Stat{type: :regular}} <- File.stat(path),
         {:ok, :ok} <- File.open(path, [:read], fn _file -> :ok end) do
      {:ok, File.stream!(path, 2048, [])}
    else
      _reason -> unreadable_upload_error()
    end
  rescue
    _error in File.Error -> unreadable_upload_error()
  end

  defp upload_stream(_upload), do: unreadable_upload_error()

  defp unreadable_upload_error do
    {:error, Error.reason(400, "invalid_request", "file upload is not readable", "file")}
  end

  # Search accepts a reasoning object but rejects a Responses service tier,
  # including one added by an API key's enforced priority policy.
  defp strip_backend_codex_fields(payload, "/backend-api/codex/alpha/search", _opts, _levels),
    do: Map.delete(payload, "service_tier")

  defp strip_backend_codex_fields(
         payload,
         _endpoint,
         %RequestOptions{transport: %{transport: "websocket"}} = request_options,
         catalog_reasoning_levels
       ) do
    payload
    |> Map.drop(["request_id"])
    |> Map.put_new("type", "response.create")
    |> Map.put_new("instructions", "")
    |> normalize_backend_codex_websocket_input(request_options)
    |> normalize_backend_codex_reasoning_effort(catalog_reasoning_levels)
    |> ToolSchemaLowering.lower_backend_non_strict_function_tools()
    |> remove_backend_codex_encrypted_tool_schema_markers()
    |> normalize_backend_codex_responses_lite(request_options)
    |> normalize_backend_codex_responses_lite_input(request_options)
    |> normalize_noncompact_backend_responses_envelope(request_options)
    |> maybe_sanitize_backend_codex_response_item_ids(request_options)
    |> maybe_put_websocket_responses_lite_client_metadata(request_options)
  end

  defp strip_backend_codex_fields(
         payload,
         _endpoint,
         %RequestOptions{
           transport: %{
             upstream_endpoint: "/backend-api/codex/responses/compact"
           }
         } = request_options,
         catalog_reasoning_levels
       ) do
    normalize_backend_codex_compact_payload(payload, request_options, catalog_reasoning_levels)
  end

  defp strip_backend_codex_fields(
         payload,
         "/backend-api/codex/responses/compact",
         %RequestOptions{} = request_options,
         catalog_reasoning_levels
       ) do
    normalize_backend_codex_compact_payload(payload, request_options, catalog_reasoning_levels)
  end

  defp strip_backend_codex_fields(
         payload,
         _endpoint,
         %RequestOptions{
           transport: %{
             upstream_endpoint: "/backend-api/codex/responses"
           }
         } = request_options,
         catalog_reasoning_levels
       ) do
    normalize_backend_codex_http_payload(payload, request_options, catalog_reasoning_levels)
  end

  defp strip_backend_codex_fields(
         payload,
         "/backend-api/codex/responses",
         %RequestOptions{} = request_options,
         catalog_reasoning_levels
       ) do
    normalize_backend_codex_http_payload(payload, request_options, catalog_reasoning_levels)
  end

  defp strip_backend_codex_fields(payload, _endpoint, _opts, _catalog_reasoning_levels),
    do: payload

  defp normalize_backend_codex_http_payload(payload, opts, catalog_reasoning_levels) do
    payload
    |> Map.drop(["type", "generate"])
    |> maybe_drop_backend_codex_previous_response_id(opts)
    |> Map.put_new("instructions", "")
    |> normalize_backend_codex_http_input(opts)
    |> normalize_backend_codex_reasoning_effort(catalog_reasoning_levels)
    |> ToolSchemaLowering.lower_backend_non_strict_function_tools()
    |> remove_backend_codex_encrypted_tool_schema_markers()
    |> normalize_backend_codex_responses_lite(opts)
    |> normalize_backend_codex_responses_lite_input(opts)
    |> normalize_noncompact_backend_responses_envelope(opts)
    |> sanitize_backend_codex_response_item_ids(opts)
  end

  defp normalize_backend_codex_compact_payload(payload, opts, catalog_reasoning_levels) do
    payload
    |> normalize_backend_codex_reasoning_effort(catalog_reasoning_levels)
    |> ToolSchemaLowering.lower_backend_non_strict_function_tools()
    |> remove_backend_codex_encrypted_tool_schema_markers()
    |> normalize_backend_codex_responses_lite(opts)
    |> normalize_backend_codex_responses_lite_input(opts)
  end

  defp normalize_backend_codex_responses_lite(
         payload,
         %RequestOptions{} = request_options
       ) do
    if RequestOptions.use_responses_lite?(request_options) do
      reasoning =
        payload |> Map.get("reasoning") |> reasoning_map() |> Map.put("context", "all_turns")

      payload
      |> Map.put("reasoning", reasoning)
      |> Map.put("parallel_tool_calls", false)
    else
      payload
    end
  end

  defp normalize_backend_codex_responses_lite_input(
         payload,
         %RequestOptions{
           payload_context: %{
             compaction_trigger_bridge?: true,
             compaction_input_mode: :incremental
           }
         } =
           request_options
       ) do
    if RequestOptions.use_responses_lite?(request_options) do
      input = Map.get(payload, "input", [])
      input = if is_list(input), do: input, else: []

      payload
      |> Map.drop(["tools", "instructions"])
      |> Map.put("input", Enum.map(input, &strip_responses_lite_image_details/1))
    else
      payload
    end
  end

  defp normalize_backend_codex_responses_lite_input(
         payload,
         %RequestOptions{} = request_options
       ) do
    if RequestOptions.use_responses_lite?(request_options) do
      {tools_present?, tools, payload} = pop_responses_lite_tools(payload)
      {instructions, payload} = Map.pop(payload, "instructions")
      input = Map.get(payload, "input", [])
      input = if is_list(input), do: input, else: []
      {prefix, input} = responses_lite_prefix(payload, request_options, input, tools_present?, tools, instructions)

      Map.put(payload, "input", Enum.map(prefix ++ input, &strip_responses_lite_image_details/1))
    else
      payload
    end
  end

  # The Lite prefix (tool manifest, then the instructions message) opens the
  # provider-held context. A request anchored on `previous_response_id`
  # continues that context, so the provider already holds the prefix the
  # request that opened it carried: repeating it appends the whole manifest and
  # base instructions to the conversation again on every anchored turn, and an
  # empty manifest built for a client that sent neither was appended after the
  # client's own. The released client sends neither on its own anchored deltas
  # (it only anchors a request whose tools and instructions equal the previous
  # request's, `get_incremental_items`, codex-rs/core/src/client.rs); the
  # compaction bridge's incremental arm above already forwards the input alone
  # (findings#232 row 232-184).
  #
  # The exception is an anchor whose response was served under Full (the
  # dialect recorded on its alias, `Aliases.response_alias_metadata/1`): after
  # the Pool flips the model from Full to Lite, that context holds none of the
  # tools and instructions the client declared at top level, so the first
  # anchored Lite request carries them as the manifest and the instructions
  # message, and every later anchor of the chain is recorded Lite. Only what
  # the client declared is sent: a client that builds Lite-shaped requests
  # itself put its own manifest in the context it opened under Full, and its
  # anchored delta declares nothing, so nothing (not even an empty manifest)
  # is added. Native connection-bound anchors are refused before sending on
  # such a flip (row 232-210); `/v1` anchors, the HTTP bridge and native HTTP
  # tool-output continuations are not tied to a connection, and a `/v1` SDK
  # does not retry `previous_response_not_found`, so they carry the prefix
  # instead (the provider honours a manifest that arrives on an anchored
  # request, row 232-210). The reverse flip needs nothing: a Full request
  # carries its tools and instructions at top level (findings#232 row 232-270).
  defp responses_lite_prefix(payload, request_options, input, tools_present?, tools, instructions) do
    cond do
      not anchored_upstream_request?(payload) ->
        {tools_prefix, input} = responses_lite_tools_prefix(input, tools_present?, tools)
        {tools_prefix ++ maybe_responses_lite_instructions(instructions), input}

      anchor_served_full?(request_options) ->
        {declared_responses_lite_prefix(tools_present?, tools, instructions), input}

      true ->
        {[], input}
    end
  end

  defp declared_responses_lite_prefix(tools_present?, tools, instructions) do
    tools_prefix = if tools_present?, do: [additional_tools(tools)], else: []
    tools_prefix ++ maybe_responses_lite_instructions(instructions)
  end

  defp responses_lite_prefix_sent?(payload, request_options) do
    not anchored_upstream_request?(payload) or anchor_served_full?(request_options)
  end

  defp anchor_served_full?(%RequestOptions{continuity: continuity}), do: continuity.previous_response_serving_mode == "full"

  defp anchored_upstream_request?(%{"previous_response_id" => response_id}) when is_binary(response_id),
    do: String.trim(response_id) != ""

  defp anchored_upstream_request?(_payload), do: false

  defp maybe_project_compact_payload(
         payload,
         "/backend-api/codex/responses/compact",
         %RequestOptions{
           payload_context: %{
             compaction_trigger_bridge?: true,
             compaction_result_transport: result_transport
           }
         } = request_options
       ) do
    project_bridged_compaction(payload, result_transport, request_options)
  end

  defp maybe_project_compact_payload(
         payload,
         _endpoint,
         %RequestOptions{
           transport: %{upstream_endpoint: "/backend-api/codex/responses/compact"},
           payload_context: %{
             compaction_trigger_bridge?: true,
             compaction_result_transport: result_transport
           }
         } = request_options
       ) do
    project_bridged_compaction(payload, result_transport, request_options)
  end

  defp maybe_project_compact_payload(
         payload,
         "/backend-api/codex/responses/compact",
         %RequestOptions{}
       ) do
    CompactionTrigger.project_native_payload(payload)
  end

  defp maybe_project_compact_payload(
         payload,
         _endpoint,
         %RequestOptions{transport: %{upstream_endpoint: "/backend-api/codex/responses/compact"}}
       ) do
    CompactionTrigger.project_native_payload(payload)
  end

  defp maybe_project_compact_payload(payload, _endpoint, %RequestOptions{}), do: payload

  # A native client's compaction keeps its metadata, `include` and
  # `tool_choice` on its way to the provider, normalized as every other
  # request of its turn is (`CompactionTrigger.put_client_fields/2`,
  # findings#270 row 270-368); a public `/v1` compaction keeps only the
  # compaction's own fields.
  defp project_bridged_compaction(payload, result_transport, %RequestOptions{openai_compatibility: %{source_endpoint: nil, public_openai_responses_stream: false}}) do
    payload
    |> CompactionTrigger.project_responses_payload(result_transport)
    |> CompactionTrigger.put_client_fields(payload)
  end

  defp project_bridged_compaction(payload, result_transport, %RequestOptions{}),
    do: CompactionTrigger.project_responses_payload(payload, result_transport)

  defp finalize_compact_transport_envelope(
         payload,
         endpoint,
         %RequestOptions{transport: %{transport: "websocket"}} = request_options
       ) do
    if endpoint == "/backend-api/codex/responses/compact" or
         request_options.transport.upstream_endpoint == "/backend-api/codex/responses/compact" do
      payload
      |> Map.put("type", "response.create")
      |> maybe_put_websocket_responses_lite_client_metadata(request_options)
    else
      payload
    end
  end

  defp finalize_compact_transport_envelope(payload, _endpoint, %RequestOptions{}), do: payload

  defp normalize_noncompact_backend_responses_envelope(payload, %RequestOptions{} = opts) do
    reasoning = payload |> Map.get("reasoning") |> reasoning_map()

    reasoning =
      if opts.routing.supports_reasoning_summary_parameter? == false,
        do: Map.delete(reasoning, "summary"),
        else: reasoning

    payload
    |> Map.put("reasoning", reasoning)
    |> Map.put("include", normalize_backend_responses_include(Map.get(payload, "include")))
  end

  defp normalize_backend_responses_include(include) when is_list(include) do
    encrypted_include = "reasoning.encrypted_content"

    {normalized, found?} =
      Enum.reduce(include, {[], false}, fn
        ^encrypted_include, {entries, false} -> {[encrypted_include | entries], true}
        ^encrypted_include, {entries, true} -> {entries, true}
        entry, {entries, found?} -> {[entry | entries], found?}
      end)

    normalized = Enum.reverse(normalized)
    if found?, do: normalized, else: normalized ++ [encrypted_include]
  end

  defp normalize_backend_responses_include(_include), do: ["reasoning.encrypted_content"]

  defp pop_responses_lite_tools(payload) do
    case Map.pop(payload, "tools") do
      {tools, payload} when is_list(tools) -> {true, tools, payload}
      {nil, payload} -> {false, [], payload}
      {_tools, payload} -> {true, [], payload}
    end
  end

  # Lite carries the developer tool manifest as a leading `additional_tools` input
  # item instead of top-level `tools`. When the client sent `tools`, the prefix is
  # exactly the projection of those tools and stays a pure function of them, so
  # consecutive full-history turns keep a stable upstream prefix; the
  # request-shaped `additional_tools` items a client may also send are
  # non-executable input and are never merged into that projection. When the
  # client sent no `tools` we must not manufacture a second manifest: a manifest
  # the client already supplied anywhere in `input` is the manifest, and is
  # forwarded exactly as sent.
  defp responses_lite_tools_prefix(input, false, _tools) do
    case Enum.split_while(input, &(not canonical_responses_lite_tools_prefix?(&1))) do
      {[], [manifest | rest]} -> {[manifest], rest}
      {_leading, []} -> {[additional_tools([])], input}
      {_leading, _supplied} -> {[], input}
    end
  end

  defp responses_lite_tools_prefix(input, true, tools), do: {[additional_tools(tools)], input}

  defp canonical_responses_lite_tools_prefix?(
         %{
           "type" => "additional_tools",
           "role" => "developer",
           "tools" => tools
         } = item
       )
       when is_list(tools),
       do: canonical_responses_lite_tools_prefix_id?(Map.get(item, "id", :absent))

  defp canonical_responses_lite_tools_prefix?(_item), do: false

  # `id` is optional on the item and must be a nonblank binary when present,
  # matching what the request validator accepts.
  defp canonical_responses_lite_tools_prefix_id?(:absent), do: true

  defp canonical_responses_lite_tools_prefix_id?(id) when is_binary(id),
    do: String.trim(id) != ""

  defp canonical_responses_lite_tools_prefix_id?(_id), do: false

  defp additional_tools(tools),
    do: %{"type" => "additional_tools", "role" => "developer", "tools" => tools}

  defp maybe_responses_lite_instructions(instructions) when is_binary(instructions) do
    if String.trim(instructions) == "" do
      []
    else
      [
        %{
          "type" => "message",
          "role" => "developer",
          "content" => [%{"type" => "input_text", "text" => instructions}]
        }
      ]
    end
  end

  defp maybe_responses_lite_instructions(_instructions), do: []

  defp strip_responses_lite_image_details(%{"type" => "message", "content" => content} = item)
       when is_list(content),
       do: Map.put(item, "content", Enum.map(content, &strip_input_image_detail/1))

  defp strip_responses_lite_image_details(%{"type" => type, "output" => output} = item)
       when type in ["function_call_output", "custom_tool_call_output"] and is_list(output),
       do: Map.put(item, "output", Enum.map(output, &strip_input_image_detail/1))

  defp strip_responses_lite_image_details(%{"type" => type, "output" => %{"content" => content} = output} = item)
       when type in ["function_call_output", "custom_tool_call_output"] and is_list(content) do
    Map.put(
      item,
      "output",
      Map.put(output, "content", Enum.map(content, &strip_input_image_detail/1))
    )
  end

  defp strip_responses_lite_image_details(item), do: item

  defp strip_input_image_detail(%{"type" => "input_image"} = content),
    do: Map.delete(content, "detail")

  defp strip_input_image_detail(content), do: content

  defp remove_backend_codex_encrypted_tool_schema_markers(%{"tools" => tools} = payload)
       when is_list(tools) do
    Map.put(payload, "tools", Enum.map(tools, &remove_backend_tool_encrypted_markers/1))
  end

  defp remove_backend_codex_encrypted_tool_schema_markers(payload), do: payload

  defp remove_backend_tool_encrypted_markers(%{"type" => "namespace"} = tool), do: tool

  defp remove_backend_tool_encrypted_markers(%{"type" => "function"} = tool) do
    if strict_function_tool?(tool), do: tool, else: remove_function_parameter_schema_markers(tool)
  end

  defp remove_backend_tool_encrypted_markers(tool), do: tool

  defp strict_function_tool?(%{"function" => %{} = function} = tool) do
    Map.get(tool, "strict") == true or Map.get(function, "strict") == true
  end

  defp strict_function_tool?(tool), do: Map.get(tool, "strict") == true

  defp remove_function_parameter_schema_markers(%{"function" => %{} = function} = tool) do
    Map.put(tool, "function", remove_function_parameter_schema_markers(function))
  end

  defp remove_function_parameter_schema_markers(%{"parameters" => %{} = parameters} = function) do
    Map.put(function, "parameters", remove_schema_encrypted_markers(parameters))
  end

  defp remove_function_parameter_schema_markers(function), do: function

  defp remove_schema_encrypted_markers(%{} = schema) do
    schema
    |> Enum.reject(fn {key, value} -> key == "encrypted" and value == true end)
    |> Map.new(fn
      {key, value} when key in @schema_definition_keys ->
        {key, remove_named_schema_markers(value)}

      {"items", value} ->
        {"items", remove_schema_value_markers(value)}

      {"additionalProperties", value} ->
        {"additionalProperties", remove_schema_value_markers(value)}

      {key, value} when key in @schema_list_keys ->
        {key, remove_schema_list_markers(value)}

      entry ->
        entry
    end)
  end

  defp remove_schema_encrypted_markers(value), do: value

  defp remove_named_schema_markers(%{} = schemas) do
    Map.new(schemas, fn {name, schema} -> {name, remove_schema_encrypted_markers(schema)} end)
  end

  defp remove_named_schema_markers(value), do: value

  defp remove_schema_value_markers(%{} = schema), do: remove_schema_encrypted_markers(schema)

  defp remove_schema_value_markers(value) when is_list(value),
    do: remove_schema_list_markers(value)

  defp remove_schema_value_markers(value), do: value

  defp remove_schema_list_markers(value) when is_list(value),
    do: Enum.map(value, &remove_schema_encrypted_markers/1)

  defp remove_schema_list_markers(value), do: value

  defp maybe_drop_backend_codex_previous_response_id(payload, _opts) do
    if backend_codex_tool_result_continuation?(payload),
      do: payload,
      else: Map.delete(payload, "previous_response_id")
  end

  defp backend_codex_tool_result_continuation?(%{"previous_response_id" => response_id} = payload)
       when is_binary(response_id) do
    payload
    |> Map.get("input")
    |> backend_codex_tool_result_input?()
  end

  defp backend_codex_tool_result_continuation?(_payload), do: false

  defp backend_codex_tool_result_input?(input) when is_list(input) do
    ToolResultShape.items(input) != []
  end

  defp backend_codex_tool_result_input?(_input), do: false

  defp put_upstream_previous_response_id(
         %RequestOptions{} = request_options,
         %{"previous_response_id" => response_id}
       )
       when is_binary(response_id) do
    RequestOptions.put_continuity(request_options,
      upstream_previous_response_id?: String.trim(response_id) != ""
    )
  end

  defp put_upstream_previous_response_id(%RequestOptions{} = request_options, _upstream_payload) do
    RequestOptions.put_continuity(request_options, upstream_previous_response_id?: false)
  end

  defp normalize_backend_codex_http_input(%{"input" => input} = payload, opts)
       when is_list(input) do
    input =
      Enum.reject(input, fn item ->
        backend_codex_invalid_encrypted_reasoning?(item, opts) or
          (backend_codex_encrypted_only_input_item?(item) and
             not (ContinuityPayload.current_encrypted_reasoning?(item) or
                    public_encrypted_reasoning_replay?(item, opts)))
      end)

    Map.put(payload, "input", input)
  end

  defp normalize_backend_codex_http_input(payload, _opts), do: payload

  defp normalize_backend_codex_websocket_input(%{"input" => input} = payload, opts)
       when is_list(input) do
    input =
      Enum.reject(input, fn item ->
        backend_codex_invalid_encrypted_reasoning?(item, opts) or
          backend_codex_encrypted_agent_message?(item)
      end)

    Map.put(payload, "input", input)
  end

  defp normalize_backend_codex_websocket_input(payload, _opts), do: payload

  defp maybe_sanitize_backend_codex_response_item_ids(
         payload,
         %RequestOptions{
           transport: %{upstream_endpoint: "/backend-api/codex/responses"}
         } = request_options
       ) do
    sanitize_backend_codex_response_item_ids(payload, request_options)
  end

  defp maybe_sanitize_backend_codex_response_item_ids(payload, %RequestOptions{}), do: payload

  @spec sanitize_backend_codex_response_item_ids(map(), RequestOptions.t()) :: map()
  defp sanitize_backend_codex_response_item_ids(
         %{"input" => input} = payload,
         %RequestOptions{} = request_options
       )
       when is_list(input) do
    Map.put(
      payload,
      "input",
      Enum.map(input, &sanitize_backend_codex_response_item_id(&1, request_options))
    )
  end

  defp sanitize_backend_codex_response_item_ids(payload, %RequestOptions{}), do: payload

  @spec sanitize_backend_codex_response_item_id(term(), RequestOptions.t()) :: term()
  defp sanitize_backend_codex_response_item_id(
         %{"type" => "compaction"} = item,
         %RequestOptions{
           openai_compatibility: %{
             source_endpoint: "/v1/responses",
             translated_endpoint: "/backend-api/codex/responses"
           }
         }
       ),
       do: item

  defp sanitize_backend_codex_response_item_id(
         %{"type" => "item_reference"} = item,
         %RequestOptions{}
       ),
       do: item

  defp sanitize_backend_codex_response_item_id(%{"id" => id} = item, %RequestOptions{}) do
    if prefixed_response_item_id?(id), do: item, else: Map.delete(item, "id")
  end

  defp sanitize_backend_codex_response_item_id(item, %RequestOptions{}), do: item

  @spec prefixed_response_item_id?(term()) :: boolean()
  defp prefixed_response_item_id?(id) when is_binary(id) do
    case :binary.match(id, "_") do
      {position, 1} -> position > 0 and position + 1 < byte_size(id)
      :nomatch -> false
    end
  end

  defp prefixed_response_item_id?(_id), do: false

  defp backend_codex_encrypted_agent_message?(
         %{
           "type" => "agent_message",
           "content" => content
         } = item
       )
       when is_list(content) do
    Enum.any?(content, &backend_codex_encrypted_content_marker?/1) and
      not ContinuityPayload.v2_encrypted_handoff?(item)
  end

  defp backend_codex_encrypted_agent_message?(_item), do: false

  defp backend_codex_encrypted_content_marker?(%{} = item) do
    Map.get(item, "type") == "encrypted_content" ||
      Map.get(item, :type) == "encrypted_content" ||
      Map.has_key?(item, "encrypted_content") ||
      Map.has_key?(item, :encrypted_content)
  end

  defp backend_codex_encrypted_content_marker?(_item), do: false

  defp backend_codex_encrypted_only_input_item?(%{"type" => "reasoning"} = item) do
    Map.has_key?(item, "encrypted_content")
  end

  defp backend_codex_encrypted_only_input_item?(%{"content" => nil} = item) do
    Map.has_key?(item, "encrypted_content")
  end

  defp backend_codex_encrypted_only_input_item?(_item), do: false

  defp backend_codex_invalid_encrypted_reasoning?(%{"type" => "reasoning"} = item, opts) do
    Map.has_key?(item, "encrypted_content") and
      not (ContinuityPayload.current_encrypted_reasoning?(item) or
             public_encrypted_reasoning_replay?(item, opts))
  end

  defp backend_codex_invalid_encrypted_reasoning?(_item, _opts), do: false

  defp public_encrypted_reasoning_replay?(
         %{"type" => "reasoning", "encrypted_content" => encrypted_content},
         %RequestOptions{
           openai_compatibility: %{
             source_endpoint: "/v1/responses",
             translated_endpoint: "/backend-api/codex/responses"
           }
         }
       )
       when is_binary(encrypted_content),
       do: String.trim(encrypted_content) != ""

  defp public_encrypted_reasoning_replay?(_item, _opts), do: false

  defp apply_enforced_payload_policy(payload, %RequestOptions{} = request_options) do
    policy = request_options.routing.api_key_policy || %{}

    payload
    |> apply_reasoning_effort_decision(
      request_options.routing.reasoning_effort_decision,
      Map.get(policy, :enforced_reasoning_effort)
    )
    |> apply_enforced_service_tier(Map.get(policy, :enforced_service_tier))
  end

  defp apply_reasoning_effort_decision(payload, %Decision{applied_effort: effort}, _legacy_effort) do
    apply_enforced_reasoning_effort(payload, effort)
  end

  defp apply_reasoning_effort_decision(payload, nil, legacy_effort) do
    apply_enforced_reasoning_effort(payload, legacy_effort)
  end

  defp apply_enforced_reasoning_effort(payload, effort) when is_binary(effort) do
    reasoning = payload |> Map.get("reasoning") |> reasoning_map() |> Map.put("effort", effort)
    Map.put(payload, "reasoning", reasoning)
  end

  defp apply_enforced_reasoning_effort(payload, _effort), do: payload

  defp apply_enforced_service_tier(payload, tier) when is_binary(tier) do
    case tier |> String.trim() |> String.downcase() do
      tier when tier in ["auto", "default"] -> Map.delete(payload, "service_tier")
      _tier -> Map.put(payload, "service_tier", tier)
    end
  end

  defp apply_enforced_service_tier(payload, _tier), do: payload

  defp canonicalize_backend_fast_service_tier(%{"service_tier" => tier} = payload)
       when is_binary(tier) do
    if tier |> String.trim() |> String.downcase() == "fast" do
      Map.put(payload, "service_tier", "priority")
    else
      payload
    end
  end

  defp canonicalize_backend_fast_service_tier(payload), do: payload

  defp omit_upstream_auto_default_service_tier(%{"service_tier" => tier} = payload)
       when is_binary(tier) do
    case tier |> String.trim() |> String.downcase() do
      tier when tier in ["auto", "default"] -> Map.delete(payload, "service_tier")
      _tier -> payload
    end
  end

  defp omit_upstream_auto_default_service_tier(payload), do: payload

  defp normalize_client_reasoning_effort(payload) do
    case payload do
      %{"reasoning" => %{"effort" => effort} = reasoning} when is_binary(effort) ->
        Map.put(
          payload,
          "reasoning",
          Map.put(reasoning, "effort", ReasoningEffort.rewrite_client_upstream(effort))
        )

      _payload ->
        payload
    end
  end

  defp normalize_backend_codex_reasoning_effort(payload, catalog_reasoning_levels) do
    case payload do
      %{"reasoning" => %{"effort" => effort} = reasoning} when is_binary(effort) ->
        effort = ReasoningEffort.rewrite_backend_upstream(effort, catalog_reasoning_levels)
        Map.put(payload, "reasoning", Map.put(reasoning, "effort", effort))

      _payload ->
        payload
    end
  end

  defp reasoning_effort(payload) do
    case payload do
      %{"reasoning" => %{"effort" => effort}} -> ReasoningEffort.normalize_native(effort)
      _payload -> nil
    end
  end

  defp reasoning_effort_snapshot(
         requested_effort,
         applied_effort,
         effective_effort,
         request_options
       ) do
    decision = request_options.routing.reasoning_effort_decision

    %{}
    |> maybe_put_reasoning_snapshot("policy_mode", decision_mode(decision))
    |> maybe_put_reasoning_snapshot("configured_effort", decision_configured_effort(decision))
    |> maybe_put_reasoning_snapshot("requested_effort", requested_effort)
    |> maybe_put_reasoning_snapshot("applied_effort", applied_effort)
    |> maybe_put_reasoning_snapshot("effective_effort", effective_effort)
    |> maybe_put_reasoning_snapshot(
      "source",
      reasoning_effort_source(requested_effort, request_options)
    )
    |> maybe_put_reasoning_snapshot(
      "rewrite",
      reasoning_effort_rewrite(applied_effort, effective_effort)
    )
  end

  defp reasoning_effort_source(requested_effort, %RequestOptions{
         routing: %{reasoning_effort_decision: %Decision{mode: :unrestricted}}
       }) do
    reasoning_effort_client_source(requested_effort)
  end

  defp reasoning_effort_source(_requested_effort, %RequestOptions{
         routing: %{reasoning_effort_decision: %Decision{mode: mode}}
       })
       when mode in [:allow_up_to, :always_use],
       do: "api_key_policy"

  defp reasoning_effort_source(requested_effort, %RequestOptions{} = request_options) do
    policy = request_options.routing.api_key_policy || %{}

    if is_binary(Map.get(policy, :enforced_reasoning_effort)) do
      "api_key_policy"
    else
      reasoning_effort_client_source(requested_effort)
    end
  end

  defp reasoning_effort_client_source(effort) when is_binary(effort) or is_integer(effort), do: "client"
  defp reasoning_effort_client_source(_effort), do: nil

  defp decision_mode(%Decision{mode: mode}), do: Atom.to_string(mode)
  defp decision_mode(nil), do: nil

  defp decision_configured_effort(%Decision{configured_effort: effort}), do: effort
  defp decision_configured_effort(nil), do: nil

  defp reasoning_effort_rewrite(applied_effort, effective_effort) do
    case {normalize_effort_for_compare(applied_effort), normalize_effort_for_compare(effective_effort)} do
      {"minimal", "low"} -> "minimal_to_low"
      {"ultra", target} when target in @ultra_rewrite_targets -> "ultra_to_" <> target
      _efforts -> nil
    end
  end

  defp normalize_effort_for_compare(value) when is_binary(value),
    do: value |> String.trim() |> String.downcase()

  defp normalize_effort_for_compare(_value), do: nil

  defp maybe_put_reasoning_snapshot(snapshot, _key, nil), do: snapshot
  defp maybe_put_reasoning_snapshot(snapshot, key, value), do: Map.put(snapshot, key, value)

  defp maybe_put_websocket_responses_lite_client_metadata(
         payload,
         %RequestOptions{} = request_options
       ) do
    if RequestOptions.use_responses_lite?(request_options) do
      Map.update(
        payload,
        "client_metadata",
        %{@websocket_responses_lite_client_metadata_key => "true"},
        fn
          %{} = metadata ->
            Map.put(metadata, @websocket_responses_lite_client_metadata_key, "true")

          _metadata ->
            %{@websocket_responses_lite_client_metadata_key => "true"}
        end
      )
    else
      payload
    end
  end

  defp remove_client_supplied_responses_lite_metadata(%{"client_metadata" => %{} = metadata} = payload) do
    Map.put(
      payload,
      "client_metadata",
      Map.delete(metadata, @websocket_responses_lite_client_metadata_key)
    )
  end

  defp remove_client_supplied_responses_lite_metadata(payload), do: payload

  defp maybe_strip_unsupported_upstream_fields(payload, "/backend-api/codex/responses") do
    Map.drop(payload, @unsupported_upstream_fields)
  end

  defp maybe_strip_unsupported_upstream_fields(payload, _endpoint), do: payload

  defp normalize_reasoning_aliases(payload) do
    canonical_effort = ReasoningEffort.extract_native(payload)
    {reasoning_effort, payload} = pop_first(payload, ["reasoning_effort", "reasoningEffort"])
    payload = Map.drop(payload, ["reasoning_effort", "reasoningEffort"])
    {reasoning_summary, payload} = pop_first(payload, ["reasoning_summary", "reasoningSummary"])
    {thinking, payload} = Map.pop(payload, "thinking")
    {enable_thinking, payload} = Map.pop(payload, "enable_thinking")

    reasoning =
      payload
      |> Map.get("reasoning")
      |> reasoning_map()
      |> maybe_put_reasoning("effort", clean_string(reasoning_effort))
      |> maybe_put_reasoning("summary", clean_string(reasoning_summary))

    reasoning =
      case normalize_thinking_alias(thinking, enable_thinking) do
        nil -> reasoning
        alias_reasoning -> merge_reasoning_alias(reasoning, alias_reasoning)
      end

    reasoning = put_canonical_reasoning_effort(reasoning, canonical_effort)

    if reasoning == %{},
      do: Map.delete(payload, "reasoning"),
      else: Map.put(payload, "reasoning", reasoning)
  end

  defp put_canonical_reasoning_effort(reasoning, nil), do: Map.delete(reasoning, "effort")

  defp put_canonical_reasoning_effort(reasoning, effort),
    do: Map.put(reasoning, "effort", effort)

  defp pop_first(payload, keys) do
    Enum.reduce_while(keys, {nil, payload}, fn key, {_value, payload} ->
      case Map.pop(payload, key) do
        {nil, payload} -> {:cont, {nil, payload}}
        {value, payload} -> {:halt, {value, payload}}
      end
    end)
  end

  defp reasoning_map(%{} = reasoning),
    do: Map.new(reasoning, fn {key, value} -> {to_string(key), value} end)

  defp reasoning_map(_reasoning), do: %{}

  defp maybe_put_reasoning(reasoning, _key, nil), do: reasoning
  defp maybe_put_reasoning(reasoning, key, value), do: Map.put_new(reasoning, key, value)

  defp merge_reasoning_alias(reasoning, alias_reasoning) do
    alias_reasoning
    |> Enum.reduce(reasoning, fn {key, value}, acc -> Map.put_new(acc, key, value) end)
  end

  defp normalize_thinking_alias(thinking, enable_thinking) do
    cond do
      is_boolean(thinking) ->
        if(thinking, do: %{"effort" => "medium"}, else: nil)

      is_binary(thinking) ->
        normalize_thinking_string(thinking)

      is_map(thinking) ->
        normalize_thinking_map(thinking)

      is_boolean(enable_thinking) ->
        if(enable_thinking, do: %{"effort" => "medium"}, else: nil)

      true ->
        nil
    end
  end

  defp normalize_thinking_string(value) do
    case value |> String.trim() |> String.downcase() do
      effort when effort in ["low", "medium", "high", "xhigh", "max", "ultra"] ->
        %{"effort" => effort}

      enabled when enabled in ["enabled", "true", "on"] ->
        %{"effort" => "medium"}

      disabled when disabled in ["disabled", "false", "off"] ->
        nil

      _unknown ->
        nil
    end
  end

  defp normalize_thinking_map(thinking) do
    thinking = Map.new(thinking, fn {key, value} -> {to_string(key), value} end)

    %{}
    |> maybe_put_reasoning("effort", clean_string(thinking["effort"], &String.downcase/1))
    |> maybe_put_reasoning("summary", clean_string(thinking["summary"]))
    |> case do
      empty when empty == %{} -> normalize_thinking_map_enabled(thinking)
      reasoning -> reasoning
    end
  end

  defp normalize_thinking_map_enabled(%{"type" => type}) when is_binary(type) do
    case type |> String.trim() |> String.downcase() do
      "enabled" -> %{"effort" => "medium"}
      "disabled" -> nil
      _unknown -> nil
    end
  end

  defp normalize_thinking_map_enabled(%{"enabled" => enabled}) when is_boolean(enabled) do
    if(enabled, do: %{"effort" => "medium"}, else: nil)
  end

  defp normalize_thinking_map_enabled(_thinking), do: nil

  # Standalone search carries opaque command, location and history fields.
  # Its request and attempt already retain the bounded routing metadata.
  defp maybe_record_gateway_debug_payload("/backend-api/codex/alpha/search", _payload, _upstream_payload, _opts), do: nil

  defp maybe_record_gateway_debug_payload(
         endpoint,
         payload,
         upstream_payload,
         %RequestOptions{} = request_options
       ) do
    transport =
      request_options.transport.transport || RequestOptions.default_transport(endpoint, payload)

    DebugPayloadSummary.record(
      endpoint,
      payload,
      upstream_payload,
      debug_opts(request_options),
      transport
    )
  end

  defp put_gateway_debug_payload(%RequestOptions{} = request_options, nil), do: request_options

  defp put_gateway_debug_payload(%RequestOptions{} = request_options, debug_payload) do
    RequestOptions.put_runtime_context(request_options, gateway_debug_payload: debug_payload)
  end

  defp put_reasoning_effort_snapshot(%RequestOptions{} = request_options, snapshot)
       when map_size(snapshot) > 0 do
    RequestOptions.put_runtime_context(request_options, reasoning_effort_snapshot: snapshot)
  end

  defp put_reasoning_effort_snapshot(%RequestOptions{} = request_options, _snapshot),
    do: request_options

  defp debug_opts(%RequestOptions{} = request_options) do
    %{
      request_id: request_options.request_metadata.request_id,
      codex_session: request_options.continuity.codex_session
    }
  end

  defp multipart_endpoint?("/backend-api/transcribe"), do: true
  defp multipart_endpoint?(_endpoint), do: false

  defp clean_string(value, mapper \\ fn value -> value end)

  defp clean_string(value, mapper) when is_binary(value) do
    value = String.trim(value)
    if value == "", do: nil, else: mapper.(value)
  end

  defp clean_string(_value, _mapper), do: nil

  defp blank?(value), do: is_nil(value) or (is_binary(value) and String.trim(value) == "")
end
