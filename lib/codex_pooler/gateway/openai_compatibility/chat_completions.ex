defmodule CodexPooler.Gateway.OpenAICompatibility.ChatCompletions do
  @moduledoc false

  alias CodexPooler.Gateway.OpenAICompatibility.ChatCompletions.ToolArguments
  alias CodexPooler.Gateway.OpenAICompatibility.PublicResponse
  alias CodexPooler.Gateway.Runtime.Streaming.BufferTelemetry
  alias CodexPooler.Gateway.Transports.Streaming.StreamProtocol

  @prompt_token_detail_fields ~w(audio_tokens cache_write_tokens cached_tokens image_tokens text_tokens)
  @completion_token_detail_fields ~w(accepted_prediction_tokens audio_tokens reasoning_tokens rejected_prediction_tokens text_tokens)

  @spec normalize_response(map(), map()) :: map()
  def normalize_response(decoded, chat_payload) when is_map(decoded) do
    message = %{"role" => "assistant", "content" => output_text(decoded)}
    calls = output_tool_calls(decoded)
    calls = if calls, do: Enum.map(calls, &flat_custom_call(&1, flat_custom_names(chat_payload)))
    message = put_if_present(message, "tool_calls", calls)

    %{
      "id" => response_id(decoded),
      "object" => "chat.completion",
      "created" => created(decoded),
      "model" => model(decoded, chat_payload),
      "choices" => [
        %{
          "index" => 0,
          "message" => message,
          "finish_reason" => finish_reason(decoded)
        }
      ]
    }
    |> put_if_present("usage", usage(decoded))
    |> put_if_present("service_tier", service_tier(response_map(decoded)))
  end

  @type stream_state :: %{
          required(:buffer) => binary(),
          required(:sse_block_state) => StreamProtocol.sse_block_state(),
          required(:id) => String.t(),
          required(:created) => integer(),
          required(:model) => String.t() | nil,
          required(:service_tier) => String.t() | nil,
          required(:role_sent?) => boolean(),
          required(:visible_seen?) => boolean(),
          required(:tool_call_seen?) => boolean(),
          required(:tool_indexes) => %{optional(integer()) => non_neg_integer()},
          required(:tool_arguments) => ToolArguments.t(),
          required(:reconciliation_failed?) => boolean(),
          required(:flat_custom_names) => MapSet.t(String.t()),
          required(:flat_custom_indexes) => MapSet.t(non_neg_integer()),
          required(:terminal_seen?) => boolean(),
          required(:terminal_outcome) => StreamProtocol.terminal_outcome() | nil,
          required(:include_usage?) => boolean(),
          required(:discarding_oversized?) => boolean(),
          required(:discard_carry) => binary()
        }

  @spec stream_state(map()) :: stream_state()
  def stream_state(chat_payload), do: initial_state(chat_payload)

  @spec visible_seen?(stream_state()) :: boolean()
  def visible_seen?(%{visible_seen?: visible_seen?}) when is_boolean(visible_seen?),
    do: visible_seen?

  def visible_seen?(_state), do: false

  @spec terminal_seen?(stream_state()) :: boolean()
  def terminal_seen?(%{terminal_seen?: terminal_seen?}) when is_boolean(terminal_seen?),
    do: terminal_seen?

  def terminal_seen?(_state), do: false

  @doc "The outcome of the accepted upstream terminal; a synthetic terminal records none."
  @spec terminal_outcome(stream_state()) :: StreamProtocol.terminal_outcome() | nil
  def terminal_outcome(state), do: state.terminal_outcome

  @spec reconciliation_failed?(stream_state()) :: boolean()
  def reconciliation_failed?(state), do: state.reconciliation_failed?

  @spec synthetic_terminal_failure_chunk(stream_state(), String.t()) ::
          {binary(), stream_state()}
  def synthetic_terminal_failure_chunk(state, message) when is_binary(message) do
    payload = %{
      "error" => %{
        "message" => message,
        "type" => "server_error",
        "code" => "server_error",
        "param" => nil
      }
    }

    chunk = ["data: ", CodexPooler.JSON.encode!(payload), "\n\n"] |> IO.iodata_to_binary()

    {chunk, %{state | terminal_seen?: true}}
  end

  @spec normalize_stream_data(binary(), stream_state()) :: {binary(), stream_state()}
  def normalize_stream_data(data, %{discarding_oversized?: true} = state) when is_binary(data) do
    discard_oversized_data(data, state)
  end

  def normalize_stream_data(data, state) when is_binary(data) and is_map(state) do
    buffered_size = byte_size(state.buffer) + byte_size(data)

    {blocks, sse_block_state} =
      StreamProtocol.complete_sse_blocks(state.sse_block_state, data, bounded?: false)

    buffer = sse_block_state.buffer
    state = %{state | buffer: buffer, sse_block_state: sse_block_state}

    limit = StreamProtocol.incomplete_sse_block_limit(buffer)

    if byte_size(buffer) > limit do
      BufferTelemetry.record_oversized_incomplete("public_openai_chat_sse", buffered_size, limit)

      {iodata, state, _terminal_in_batch?} =
        normalize_complete_blocks(
          blocks,
          %{state | buffer: "", sse_block_state: StreamProtocol.new_sse_block_state()}
        )

      {oversized_iodata, state} = oversized_incomplete_prefix_chunk(buffer, state)

      {
        [iodata, oversized_iodata] |> IO.iodata_to_binary(),
        %{
          state
          | buffer: "",
            sse_block_state: StreamProtocol.new_sse_block_state(),
            discarding_oversized?: true,
            discard_carry: StreamProtocol.trailing_line_ending(buffer)
        }
      }
    else
      normalize_stream_blocks(blocks, buffer, state)
    end
  end

  def normalize_stream_data(data, state), do: {data, state}

  defp discard_oversized_data(data, state) do
    data = state.discard_carry <> data

    case sse_block_separator(data) do
      {index, separator_size, skip_leading_lf?} ->
        discard_size = index + separator_size
        rest = binary_part(data, discard_size, byte_size(data) - discard_size)

        sse_block_state = %{
          StreamProtocol.new_sse_block_state()
          | skip_leading_lf?: skip_leading_lf?
        }

        state = %{
          state
          | discarding_oversized?: false,
            discard_carry: "",
            buffer: "",
            sse_block_state: sse_block_state
        }

        {normalized_rest, state} = normalize_stream_data(rest, state)

        {normalized_rest, state}

      nil ->
        {"", %{state | discard_carry: StreamProtocol.trailing_line_ending(data)}}
    end
  end

  defp normalize_stream_blocks(blocks, buffer, state) do
    {iodata, state, terminal_in_batch?} =
      normalize_complete_blocks(blocks, %{state | buffer: buffer})

    state =
      if terminal_in_batch? do
        %{state | buffer: "", sse_block_state: StreamProtocol.new_sse_block_state()}
      else
        state
      end

    {IO.iodata_to_binary(iodata), state}
  end

  defp normalize_complete_blocks(blocks, state) do
    Enum.reduce(blocks, {[], state, false}, fn block, {iodata, stream_state, terminal?} ->
      {normalized, stream_state, terminal_in_block?} =
        normalize_stream_block(block, stream_state)

      {[iodata, normalized], stream_state, terminal? or terminal_in_block?}
    end)
  end

  defp normalize_stream_block("data: [DONE]", state), do: {[], state, true}

  defp normalize_stream_block(block, state) do
    event_type =
      block
      |> StreamProtocol.sse_field("event")
      |> StreamProtocol.normalize_sse_event_label()

    decoded = block |> StreamProtocol.sse_field("data") |> StreamProtocol.decode_sse_data()
    type = effective_stream_type(event_type, decoded_string(decoded, "type"))
    terminal_in_block? = terminal_event?(type)

    if state.terminal_seen? do
      {[], state, terminal_in_block?}
    else
      {normalized, state} = normalize_stream_event(type, decoded, state)
      {normalized, state, terminal_in_block?}
    end
  end

  defp normalize_stream_event("response.created", decoded, state) do
    state
    |> sync_response_state(decoded)
    |> maybe_role_chunk()
  end

  defp normalize_stream_event("response.output_text.delta", decoded, state) do
    state = sync_response_state(state, decoded)
    text_delta_chunk(decoded_string(decoded, "delta") || "", state)
  end

  defp normalize_stream_event("response.output_item.added", decoded, state) do
    state = sync_response_state(state, decoded)
    tool_call_item_chunk(decoded["item"], decoded, state)
  end

  defp normalize_stream_event("response.output_item.done", decoded, state) do
    reconcile_tool_item(decoded["item"], decoded, sync_response_state(state, decoded))
  end

  defp normalize_stream_event("response.function_call_arguments.done", decoded, state) do
    reconcile_tool_arguments(decoded, "function_call", "arguments", state)
  end

  defp normalize_stream_event("response.custom_tool_call_input.done", decoded, state) do
    reconcile_tool_arguments(decoded, "custom_tool_call", "input", state)
  end

  defp normalize_stream_event("response.function_call_arguments.delta", decoded, state) do
    state = sync_response_state(state, decoded)
    tool_call_arguments_chunk(decoded, state)
  end

  defp normalize_stream_event("response.custom_tool_call_input.delta", decoded, state) do
    state = sync_response_state(state, decoded)
    custom_tool_call_input_chunk(decoded, state)
  end

  defp normalize_stream_event(type, decoded, state) when is_binary(type) do
    cond do
      codex_event?(type) ->
        {[], state}

      terminal_event?(type) ->
        state = sync_response_state(state, decoded)
        {snapshots, state} = reconcile_completed_tools(type, decoded, state)

        if state.reconciliation_failed? do
          {snapshots, state}
        else
          {data, state} = terminal_stream_chunk(type, decoded, state)
          {[snapshots, data], %{state | terminal_seen?: true, terminal_outcome: accepted_terminal_outcome(type, decoded)}}
        end

      moderation = moderation_metadata(decoded) ->
        moderation_stream_chunk(moderation, sync_response_state(state, decoded))

      true ->
        {[], state}
    end
  end

  defp normalize_stream_event(_type, _decoded, state), do: {[], state}

  defp accepted_terminal_outcome(type, decoded) do
    case StreamProtocol.terminal_outcome(type, decoded) do
      {:ok, outcome} -> outcome
      nil -> nil
    end
  end

  defp oversized_incomplete_prefix_chunk(buffer, state) do
    if response_created_prefix?(buffer) do
      maybe_role_chunk(state)
    else
      {[], state}
    end
  end

  defp response_created_prefix?(buffer) do
    String.starts_with?(buffer, "event: response.created\n") or
      String.starts_with?(buffer, "event: response.created\r\n") or
      String.contains?(buffer, "\"type\":\"response.created\"") or
      String.contains?(buffer, "\"type\": \"response.created\"")
  end

  defp maybe_role_chunk(%{role_sent?: true} = state), do: {[], state}

  defp maybe_role_chunk(state) do
    state = %{state | role_sent?: true}
    {chat_sse_chunk(%{"role" => "assistant"}, nil, state), mark_visible(state)}
  end

  defp text_delta_chunk("", state), do: {[], state}

  defp text_delta_chunk(delta, %{role_sent?: false} = state) do
    {prefix, state} = maybe_role_chunk(state)
    {[prefix, chat_sse_chunk(%{"content" => delta}, nil, state)], mark_visible(state)}
  end

  defp text_delta_chunk(delta, state),
    do: {chat_sse_chunk(%{"content" => delta}, nil, state), mark_visible(state)}

  defp tool_call_item_chunk(%{"type" => "function_call"} = item, context, state) do
    state = %{state | tool_call_seen?: true}
    {index, state} = chat_tool_index(tool_call_index(item, context), state)
    state = track_tool_item(state, index, item, "arguments")

    delta = %{
      "tool_calls" => [
        %{
          "index" => index,
          "id" => tool_call_id(item, context, index),
          "type" => "function",
          "function" => %{
            "name" => decoded_string(item, "name") || "tool",
            "arguments" => decoded_string(item, "arguments") || ""
          }
        }
      ]
    }

    {chat_sse_chunk(delta, nil, state), mark_visible(state)}
  end

  defp tool_call_item_chunk(%{"type" => "custom_tool_call"} = item, context, state) do
    state = %{state | tool_call_seen?: true}
    {index, state} = chat_tool_index(tool_call_index(item, context), state)
    state = track_tool_item(state, index, item, "input")

    state =
      if MapSet.member?(state.flat_custom_names, item["name"]),
        do: %{state | flat_custom_indexes: MapSet.put(state.flat_custom_indexes, index)},
        else: state

    delta = %{
      "tool_calls" => [
        %{
          "index" => index,
          "id" => tool_call_id(item, context, index),
          "type" => "custom",
          "custom" => %{
            "name" => decoded_string(item, "name") || "tool",
            "input" => decoded_string(item, "input") || ""
          }
        }
      ]
    }

    {chat_sse_chunk(delta, nil, state), mark_visible(state)}
  end

  defp tool_call_item_chunk(_item, _context, state), do: {[], state}

  defp track_tool_item(state, index, item, field) do
    tracked = ToolArguments.register(state.tool_arguments, index, item, decoded_string(item, field) || "")
    %{state | tool_arguments: tracked}
  end

  defp track_tool_delta(state, index, delta),
    do: %{state | tool_arguments: ToolArguments.append(state.tool_arguments, index, delta)}

  defp reconcile_tool_arguments(%{"output_index" => output_index, "item_id" => item_id} = decoded, type, field, state)
       when is_integer(output_index) and output_index >= 0 and is_binary(item_id) and item_id != "" do
    with {:ok, index} <- Map.fetch(state.tool_indexes, output_index),
         value when is_binary(value) <- decoded[field] do
      reconcile_tool_snapshot(index, %{"type" => type, "id" => item_id}, value, state)
    else
      _unidentified -> {[], state}
    end
  end

  defp reconcile_tool_arguments(_decoded, _type, _field, state), do: {[], state}

  defp reconcile_tool_item(%{"type" => type} = item, %{"output_index" => output_index} = context, state)
       when type in ["function_call", "custom_tool_call"] and is_integer(output_index) and output_index >= 0 do
    field = if type == "function_call", do: "arguments", else: "input"

    case {Map.fetch(state.tool_indexes, output_index), decoded_string(item, field)} do
      {{:ok, index}, value} when is_binary(value) ->
        reconcile_tool_snapshot(index, Map.take(item, ~w(type id call_id name)), value, state)

      {:error, value} when is_binary(value) ->
        if complete_tool_identity?(item), do: tool_call_item_chunk(item, context, state), else: {[], state}

      _incomplete ->
        {[], state}
    end
  end

  defp reconcile_tool_item(_item, _context, state), do: {[], state}

  defp complete_tool_identity?(item),
    do: Enum.all?(~w(id call_id name), &(is_binary(item[&1]) and item[&1] != ""))

  defp reconcile_tool_snapshot(index, identity, value, state) do
    case ToolArguments.reconcile(state.tool_arguments, index, identity, value) do
      {:ok, "", tracked} ->
        {[], %{state | tool_arguments: tracked}}

      {:ok, suffix, tracked} ->
        state = %{state | tool_arguments: tracked}
        field = if identity["type"] == "function_call", do: "function", else: "custom"
        argument = if field == "function", do: "arguments", else: "input"
        delta = %{"tool_calls" => [%{"index" => index, field => %{argument => suffix}}]}
        {chat_sse_chunk(delta, nil, state), mark_visible(state)}

      :unknown ->
        {[], state}

      {:error, :inconsistent_snapshot} ->
        synthetic_terminal_failure_chunk(%{state | reconciliation_failed?: true}, "upstream tool call snapshot is inconsistent")
    end
  end

  defp reconcile_completed_tools("response.completed", decoded, state) do
    case response_map(decoded)["output"] do
      output when is_list(output) ->
        output
        |> Enum.with_index()
        |> Enum.reduce_while({[], state}, &reconcile_completed_tool/2)

      _no_output ->
        {[], state}
    end
  end

  defp reconcile_completed_tools(_type, _decoded, state), do: {[], state}

  defp reconcile_completed_tool({item, index}, {chunks, state}) do
    {chunk, state} = reconcile_tool_item(item, %{"output_index" => index}, state)
    result = {[chunks, chunk], state}
    if state.reconciliation_failed?, do: {:halt, result}, else: {:cont, result}
  end

  defp tool_call_arguments_chunk(decoded, state) do
    state = %{state | tool_call_seen?: true}
    {index, state} = chat_tool_index(Map.get(decoded, "output_index") || 0, state)
    state = track_tool_delta(state, index, decoded_string(decoded, "delta") || "")

    delta = %{
      "tool_calls" => [
        %{
          "index" => index,
          "function" => %{"arguments" => decoded_string(decoded, "delta") || ""}
        }
      ]
    }

    {chat_sse_chunk(delta, nil, state), mark_visible(state)}
  end

  defp custom_tool_call_input_chunk(decoded, state) do
    state = %{state | tool_call_seen?: true}
    {index, state} = chat_tool_index(Map.get(decoded, "output_index") || 0, state)
    state = track_tool_delta(state, index, decoded_string(decoded, "delta") || "")

    delta = %{
      "tool_calls" => [
        %{
          "index" => index,
          "custom" => %{"input" => decoded_string(decoded, "delta") || ""}
        }
      ]
    }

    {chat_sse_chunk(delta, nil, state), mark_visible(state)}
  end

  defp terminal_stream_chunk(type, decoded, state)
       when type in ["response.failed", "error"] do
    state = sync_response_state(state, decoded)
    {["data: ", CodexPooler.JSON.encode!(%{"error" => public_error(decoded)}), "\n\n"], state}
  end

  defp terminal_stream_chunk(_type, decoded, state), do: terminal_stream_chunk(decoded, state)

  defp terminal_stream_chunk(decoded, %{role_sent?: false} = state) do
    {prefix, state} = maybe_role_chunk(state)
    {[prefix, terminal_stream_chunk(decoded, state) |> elem(0)], state}
  end

  defp terminal_stream_chunk(decoded, state) do
    response = response_map(decoded)
    finish_reason = finish_reason(response, state.tool_call_seen?)

    {[
       chat_sse_chunk(%{}, finish_reason, state),
       usage_stream_chunk(response, state),
       "data: [DONE]\n\n"
     ], state}
  end

  defp moderation_stream_chunk(moderation, state) do
    payload =
      %{
        "id" => state.id,
        "object" => "chat.completion.chunk",
        "created" => state.created,
        "model" => state.model,
        "choices" => [],
        "moderation" => moderation
      }
      |> put_if_present("service_tier", state.service_tier)

    {["data: ", CodexPooler.JSON.encode!(payload), "\n\n"], mark_visible(state)}
  end

  defp chat_sse_chunk(delta, finish_reason, state) do
    delta =
      case delta do
        %{"tool_calls" => calls} ->
          Map.put(
            delta,
            "tool_calls",
            Enum.map(calls, &stream_custom_call(&1, state))
          )

        _ ->
          delta
      end

    payload =
      %{
        "id" => state.id,
        "object" => "chat.completion.chunk",
        "created" => state.created,
        "model" => state.model,
        "choices" => [
          %{
            "index" => 0,
            "delta" => delta,
            "finish_reason" => finish_reason
          }
        ]
      }
      |> put_if_present("service_tier", state.service_tier)

    ["data: ", CodexPooler.JSON.encode!(payload), "\n\n"]
  end

  defp initial_state(chat_payload) do
    %{
      buffer: "",
      sse_block_state: StreamProtocol.new_sse_block_state(),
      id: "chatcmpl_" <> Ecto.UUID.generate(),
      created: System.system_time(:second),
      model: Map.get(chat_payload, "model"),
      service_tier: nil,
      role_sent?: false,
      visible_seen?: false,
      tool_call_seen?: false,
      tool_indexes: %{},
      tool_arguments: %{},
      reconciliation_failed?: false,
      flat_custom_names: flat_custom_names(chat_payload),
      flat_custom_indexes: MapSet.new(),
      terminal_seen?: false,
      terminal_outcome: nil,
      include_usage?: get_in(chat_payload, ["stream_options", "include_usage"]) == true,
      discarding_oversized?: false,
      discard_carry: ""
    }
  end

  defp usage_stream_chunk(decoded, %{include_usage?: true} = state) do
    case usage(decoded) do
      usage when is_map(usage) and usage != %{} ->
        payload =
          %{
            "id" => state.id,
            "object" => "chat.completion.chunk",
            "created" => state.created,
            "model" => state.model,
            "choices" => [],
            "usage" => usage
          }
          |> put_if_present("service_tier", state.service_tier)

        ["data: ", CodexPooler.JSON.encode!(payload), "\n\n"]

      _usage ->
        []
    end
  end

  defp usage_stream_chunk(_decoded, _state), do: []

  defp mark_visible(state), do: %{state | visible_seen?: true}

  defp sync_response_state(state, decoded) do
    response = response_map(decoded)

    %{
      state
      | id: decoded_string(response, "id") || state.id,
        created: created(response, state.created),
        model: model(response, state),
        service_tier: service_tier(decoded) || service_tier(response) || state.service_tier
    }
  end

  defp response_id(decoded),
    do: decoded_string(decoded, "id") || "chatcmpl_" <> Ecto.UUID.generate()

  defp created(decoded, fallback) do
    case decoded do
      %{"created" => created} when is_integer(created) -> created
      %{"created_at" => created} when is_integer(created) -> created
      _decoded -> fallback
    end
  end

  defp created(%{"created" => created}) when is_integer(created), do: created
  defp created(%{"created_at" => created}) when is_integer(created), do: created
  defp created(_decoded), do: System.system_time(:second)

  defp model(decoded, %{"model" => model}) when is_binary(model),
    do: decoded_string(decoded, "model") || model

  defp model(decoded, %{model: model}) when is_binary(model),
    do: decoded_string(decoded, "model") || model

  defp model(decoded, _fallback), do: decoded_string(decoded, "model") || "unknown"

  defp output_text(decoded) do
    parts =
      for %{"type" => "message", "content" => content} <- output_items(decoded),
          is_list(content),
          %{"type" => "output_text", "text" => text} <- content,
          is_binary(text),
          do: text

    IO.iodata_to_binary(parts)
  end

  defp output_tool_calls(decoded) do
    decoded
    |> output_items()
    |> Enum.filter(&(Map.get(&1, "type") in ["function_call", "custom_tool_call"]))
    |> Enum.with_index()
    |> Enum.flat_map(fn
      {%{"type" => "function_call"} = item, index} ->
        [
          %{
            "id" => tool_call_id(item),
            "type" => "function",
            "function" => %{
              "name" => decoded_string(item, "name") || "tool",
              "arguments" => decoded_string(item, "arguments") || ""
            },
            "index" => index
          }
        ]

      {%{"type" => "custom_tool_call"} = item, index} ->
        [
          %{
            "id" => tool_call_id(item),
            "type" => "custom",
            "custom" => %{
              "name" => decoded_string(item, "name") || "tool",
              "input" => decoded_string(item, "input") || ""
            },
            "index" => index
          }
        ]

      {_item, _index} ->
        []
    end)
    |> case do
      [] -> nil
      tool_calls -> tool_calls
    end
  end

  defp flat_custom_names(payload) do
    payload
    |> Map.get("tools", [])
    |> Enum.flat_map(fn
      %{"type" => "custom", "name" => name} when is_binary(name) -> [name]
      _ -> []
    end)
    |> MapSet.new()
  end

  defp flat_custom_call(call, names, force? \\ false)

  defp flat_custom_call(%{"custom" => custom} = call, names, force?) do
    if force? or MapSet.member?(names, custom["name"]) do
      function = custom |> Map.take(["name"]) |> Map.put("arguments", custom["input"] || "")
      call = call |> Map.delete("custom") |> Map.put("function", function)
      if Map.has_key?(call, "type"), do: Map.put(call, "type", "function"), else: call
    else
      call
    end
  end

  defp flat_custom_call(call, _names, _force?), do: call

  defp stream_custom_call(call, state) do
    if MapSet.member?(state.flat_custom_indexes, call["index"]),
      do: flat_custom_call(call, state.flat_custom_names, true),
      else: call
  end

  defp output_items(decoded) do
    decoded
    |> response_map()
    |> case do
      %{"output" => output} -> List.wrap(output)
      _response -> []
    end
  end

  defp usage(decoded) do
    usage = Map.get(decoded, "usage") || get_in(decoded, ["response", "usage"])

    case usage do
      %{} ->
        prompt_tokens = Map.get(usage, "prompt_tokens") || Map.get(usage, "input_tokens")
        completion_tokens = Map.get(usage, "completion_tokens") || Map.get(usage, "output_tokens")

        %{
          "prompt_tokens" => prompt_tokens,
          "prompt_tokens_details" => token_details(usage["prompt_tokens_details"], usage["input_tokens_details"], @prompt_token_detail_fields),
          "completion_tokens" => completion_tokens,
          "completion_tokens_details" => token_details(usage["completion_tokens_details"], usage["output_tokens_details"], @completion_token_detail_fields),
          "total_tokens" => Map.get(usage, "total_tokens") || total_tokens(prompt_tokens, completion_tokens)
        }
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
        |> Map.new()
        |> maybe_put_compute_units(usage)

      _usage ->
        nil
    end
  end

  defp token_details(%{} = details, _fallback, fields) do
    details
    |> Map.take(fields)
    |> Map.filter(fn {_key, value} -> is_integer(value) and value >= 0 end)
  end

  defp token_details(_details, %{} = fallback, fields), do: token_details(fallback, nil, fields)
  defp token_details(_details, _fallback, _fields), do: nil

  defp maybe_put_compute_units(projected, usage) do
    case Map.fetch(usage, "compute_units") do
      {:ok, nil} ->
        Map.put(projected, "compute_units", nil)

      {:ok, value} when is_integer(value) and value >= 0 ->
        Map.put(projected, "compute_units", value)

      _ ->
        projected
    end
  end

  defp total_tokens(prompt_tokens, completion_tokens)
       when is_integer(prompt_tokens) and is_integer(completion_tokens),
       do: prompt_tokens + completion_tokens

  defp total_tokens(_prompt_tokens, _completion_tokens), do: nil

  defp finish_reason(decoded, tool_call_seen? \\ false) do
    status = decoded_string(decoded, "status")
    tool_call_seen? = tool_call_seen? or not is_nil(output_tool_calls(decoded))

    cond do
      status in [nil, "completed"] and tool_call_seen? -> "tool_calls"
      status in [nil, "completed", "in_progress"] -> "stop"
      status == "incomplete" -> incomplete_finish_reason(decoded)
      status == "failed" -> "stop"
      true -> "stop"
    end
  end

  defp incomplete_finish_reason(decoded) do
    case incomplete_reason(decoded) do
      reason when reason in ["content_filter", "content-filter"] -> "content_filter"
      _reason -> "length"
    end
  end

  defp incomplete_reason(%{"incomplete_details" => %{} = details}),
    do: decoded_string(details, "reason")

  defp incomplete_reason(_decoded), do: nil

  defp moderation_metadata(%{"moderation" => %{} = moderation}), do: moderation
  defp moderation_metadata(_decoded), do: nil

  defp response_map(%{"response" => %{} = response}), do: response
  defp response_map(%{} = decoded), do: decoded

  defp public_error(decoded) do
    error = response_map(decoded)["error"] || Map.get(decoded, "error") || %{}
    status = PublicResponse.terminal_error_status(error)

    PublicResponse.normalize_error(error, status: status)
  end

  defp tool_call_id(item, context, index) do
    decoded_string(item, "call_id") || decoded_string(item, "id") ||
      decoded_string(context, "item_id") || "call_#{index}"
  end

  defp tool_call_id(item), do: decoded_string(item, "call_id") || decoded_string(item, "id")

  defp tool_call_index(%{"output_index" => index}, _context) when is_integer(index), do: index
  defp tool_call_index(_item, %{"output_index" => index}) when is_integer(index), do: index
  defp tool_call_index(_item, _context), do: 0

  defp chat_tool_index(output_index, state) do
    case Map.fetch(state.tool_indexes, output_index) do
      {:ok, index} ->
        {index, state}

      :error ->
        index = map_size(state.tool_indexes)
        {index, %{state | tool_indexes: Map.put(state.tool_indexes, output_index, index)}}
    end
  end

  defp effective_stream_type(event_type, data_type)
       when is_binary(event_type) and is_binary(data_type) and event_type != data_type,
       do: nil

  defp effective_stream_type(event_type, data_type), do: event_type || data_type

  defp terminal_event?(type),
    do: type in ["response.completed", "response.failed", "response.incomplete", "error"]

  defp codex_event?(type) when is_binary(type), do: String.starts_with?(type, "codex.")

  defp sse_block_separator(data) do
    ["\r\n\r\n", "\n\r\n", "\r\r\n", "\r\n\n", "\r\n\r", "\n\n", "\n\r", "\r\r"]
    |> Enum.map(fn separator -> {separator, :binary.match(data, separator)} end)
    |> Enum.flat_map(fn
      {separator, {index, _size}} -> [{index, separator}]
      {_separator, :nomatch} -> []
    end)
    |> Enum.min_by(fn {index, separator} -> {index, -byte_size(separator)} end, fn -> nil end)
    |> case do
      {index, separator} ->
        separator_size = byte_size(separator)
        discard_size = index + separator_size
        skip_leading_lf? = String.ends_with?(separator, "\r") and discard_size == byte_size(data)
        {index, separator_size, skip_leading_lf?}

      nil ->
        nil
    end
  end

  defp decoded_string(decoded, key) when is_map(decoded) do
    case Map.get(decoded, key) do
      value when is_binary(value) -> value
      _value -> nil
    end
  end

  defp service_tier(decoded), do: decoded_string(decoded, "service_tier")

  defp put_if_present(map, _key, nil), do: map
  defp put_if_present(map, key, value), do: Map.put(map, key, value)
end
