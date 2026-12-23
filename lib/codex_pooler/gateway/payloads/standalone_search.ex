defmodule CodexPooler.Gateway.Payloads.StandaloneSearch do
  @moduledoc false

  alias CodexPooler.Gateway.Contracts
  alias CodexPooler.Gateway.Payloads.{RequestOptions, TransportEnvelope}

  @fields ~w(id model input commands settings max_output_tokens reasoning)

  @spec prepare(CodexPooler.Access.auth_context(), map(), RequestOptions.t()) ::
          {:ok, map(), RequestOptions.t()} | {:error, Contracts.gateway_error()}
  def prepare(auth, payload, %RequestOptions{} = options) do
    scope = %{pool_id: auth.pool.id, api_key_id: auth.api_key.id}
    id = TransportEnvelope.search_session_id(scope, payload["id"])

    with :ok <- validate(payload, id) do
      # Search uses its own provider references. It must not attach to, claim
      # or settle the caller's concurrent Responses turn.
      options =
        options
        |> RequestOptions.put_continuity(accepted_turn_state: nil, previous_response_id: nil, session_header: nil, session_header_source: nil)
        |> RequestOptions.put_routing(search_session_id: id)

      {:ok, Map.put(payload, "id", id), options}
    end
  end

  defp validate(_payload, nil), do: invalid("id")

  defp validate(payload, _id) do
    cond do
      String.trim(payload["id"]) == "" -> invalid("id")
      not valid_input?(payload["input"]) -> invalid("input")
      not optional_object?(payload["commands"]) -> invalid("commands")
      not optional_object?(payload["settings"]) -> invalid("settings")
      not optional_object?(payload["reasoning"]) -> invalid("reasoning")
      not valid_limit?(payload["max_output_tokens"]) -> invalid("max_output_tokens")
      Map.drop(payload, @fields) != %{} -> {:error, %{status: 400, code: "unsupported_parameter", message: "unsupported search parameter"}}
      true -> :ok
    end
  end

  defp valid_input?(input) when is_nil(input) or is_binary(input), do: true
  defp valid_input?(input) when is_list(input), do: Enum.all?(input, &is_map/1)
  defp valid_input?(_input), do: false

  defp optional_object?(value), do: is_nil(value) or is_map(value)
  defp valid_limit?(value), do: is_nil(value) or (is_integer(value) and value in 0..18_446_744_073_709_551_615)

  defp invalid(field), do: {:error, %{status: 400, code: "invalid_request", param: field, message: "invalid standalone search #{field}"}}

  # Codex consumes the output string and passes the result variants through
  # opaquely. A successful HTML response or malformed envelope is not a search.
  @spec decode_response(binary()) :: {:ok, map()} | :error
  def decode_response(body) do
    with {:ok, %{"output" => output} = response} when is_binary(output) <- CodexPooler.JSON.decode(body),
         nil <- response["error"],
         encrypted when is_nil(encrypted) or is_binary(encrypted) <- response["encrypted_output"],
         results when is_nil(results) or is_list(results) <- response["results"] do
      {:ok, response}
    else
      _other -> :error
    end
  end
end
