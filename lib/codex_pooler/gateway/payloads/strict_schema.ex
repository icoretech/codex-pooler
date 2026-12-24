defmodule CodexPooler.Gateway.Payloads.StrictSchema do
  @moduledoc false

  alias CodexPooler.Gateway.OpenAICompatibility.Error
  alias CodexPooler.Gateway.Payloads.StrictSchema.Node
  alias CodexPooler.Gateway.Payloads.StrictSchema.Repair
  alias CodexPooler.Gateway.Payloads.StrictSchema.Walk

  @function_error_code "invalid_function_parameters"

  @spec validate(term()) :: :ok | {:error, Error.reason()}
  def validate(payload), do: validate_targets(payload, &Walk.document(&1, &2, :strict_acyclic))

  @spec validate_public(term()) :: :ok | {:error, Error.reason()}
  def validate_public(payload), do: validate_targets(payload, &Walk.document(&1, &2, :strict))

  @spec validate_public_type_vocabulary(term()) :: :ok | {:error, Error.reason()}
  def validate_public_type_vocabulary(payload), do: validate_targets(payload, &Walk.document(&1, &2, :public_types))

  @spec validate_public_root_contract(term()) :: :ok | {:error, Error.reason()}
  def validate_public_root_contract(payload), do: validate_targets(payload, &validate_public_object_root/2)

  @spec repair_direct_responses_function_tools(map()) ::
          {:ok, map()} | {:error, Error.reason()}
  def repair_direct_responses_function_tools(payload) when is_map(payload) do
    repaired_payload = Repair.repair(payload)
    with :ok <- validate_public(repaired_payload), do: {:ok, repaired_payload}
  end

  defp validate_targets(payload, validate) when is_map(payload) do
    payload
    |> strict_schema_targets()
    |> Enum.reduce_while(:ok, fn target, _acc ->
      case validate_target(target, validate) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
  end

  defp validate_targets(_payload, _validate), do: :ok

  defp strict_schema_targets(payload) do
    [text_format_target(payload), response_format_target(payload)]
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(function_tool_targets(payload))
  end

  defp function_tool_targets(%{"tools" => tools}) when is_list(tools) do
    tools
    |> Enum.with_index()
    |> Enum.reduce([], fn {tool, index}, acc ->
      case function_tool_target(tool, index) do
        nil -> acc
        targets when is_list(targets) -> targets ++ acc
        target -> [target | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp function_tool_targets(_payload), do: []

  defp function_tool_target(%{"type" => "function", "function" => function} = tool, index)
       when is_map(function) do
    name = Map.get(function, "name")
    parameters = Map.get(function, "parameters")

    if strict_function_tool?(name, function, tool) do
      {parameters, "tools." <> Integer.to_string(index) <> ".function.parameters", name}
    else
      nil
    end
  end

  defp function_tool_target(%{"type" => "function", "name" => name} = tool, index) do
    if strict_function_tool?(name, tool, tool) do
      {Map.get(tool, "parameters"), "tools." <> Integer.to_string(index) <> ".parameters", name}
    else
      nil
    end
  end

  defp function_tool_target(%{"type" => "namespace", "tools" => tools}, index)
       when is_list(tools) do
    tools
    |> Enum.with_index()
    |> Enum.flat_map(fn {tool, tool_index} ->
      case namespace_function_tool_target(tool, index, tool_index) do
        nil -> []
        target -> [target]
      end
    end)
  end

  defp function_tool_target(_tool, _index), do: nil

  defp namespace_function_tool_target(
         %{"type" => "function", "name" => name} = tool,
         namespace_index,
         tool_index
       ) do
    if strict_function_tool?(name, tool, tool) do
      path =
        "tools." <>
          Integer.to_string(namespace_index) <>
          ".tools." <> Integer.to_string(tool_index) <> ".parameters"

      {Map.get(tool, "parameters"), path, name}
    else
      nil
    end
  end

  defp namespace_function_tool_target(_tool, _namespace_index, _tool_index), do: nil

  defp strict_function_tool?(name, function, tool) do
    is_binary(name) and name != "" and
      (Map.get(function, "strict") == true or Map.get(tool, "strict") == true)
  end

  defp text_format_target(%{
         "text" => %{"format" => %{"type" => "json_schema", "strict" => true} = format}
       }) do
    {Map.get(format, "schema"), "text.format.schema"}
  end

  defp text_format_target(_payload), do: nil

  defp response_format_target(%{
         "response_format" => %{
           "type" => "json_schema",
           "json_schema" => %{"strict" => true} = format
         }
       }) do
    {Map.get(format, "schema"), "response_format.json_schema.schema"}
  end

  defp response_format_target(_payload), do: nil

  defp validate_target({schema, param}, validate) when is_map(schema), do: validate.(schema, param)
  defp validate_target({_schema, param}, _validate), do: {:error, Node.reason(param, "schema must be an object")}

  defp validate_target({schema, param, function_name}, validate) when is_map(schema) do
    with {:error, reason} <- validate.(schema, param), do: {:error, function_error(reason.param, function_name, reason.message)}
  end

  defp validate_target({_schema, param, function_name}, _validate) do
    {:error, function_error(param, function_name, "schema must be an object")}
  end

  defp validate_public_object_root(schema, path) do
    cond do
      Map.has_key?(schema, "$ref") -> {:error, Node.reason(path, "root schema must not contain $ref")}
      Map.get(schema, "type") != "object" -> {:error, Node.reason(path, "root schema must have type object")}
      Map.has_key?(schema, "anyOf") -> {:error, Node.reason(path, "root schema must not contain anyOf")}
      true -> :ok
    end
  end

  defp function_error(param, function_name, detail) do
    %{status: 400, code: @function_error_code, message: "Invalid schema for function '" <> function_name <> "': " <> detail, param: param}
  end
end
