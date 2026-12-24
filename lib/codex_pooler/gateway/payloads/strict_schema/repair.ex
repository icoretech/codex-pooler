defmodule CodexPooler.Gateway.Payloads.StrictSchema.Repair do
  @moduledoc false

  # Inserts a missing `type` where the evidence is unambiguous and the typed
  # node is valid. Repair works bottom up, and each step also returns the status
  # of the node it leaves behind, so an outer candidate is judged from its
  # children instead of being validated again as a whole.

  alias CodexPooler.Gateway.Payloads.StrictSchema.Node
  alias CodexPooler.Gateway.Payloads.StrictSchema.Verdicts

  @opaque_keys ~w($ref anyOf oneOf allOf)
  @object_evidence_keys ~w(properties required additionalProperties)

  @spec repair(map()) :: map()
  def repair(%{"tools" => tools} = payload) when is_list(tools), do: %{payload | "tools" => Enum.map(tools, &repair_tool/1)}
  def repair(payload), do: payload

  defp repair_tool(%{"type" => "namespace", "tools" => tools} = tool) when is_list(tools), do: %{tool | "tools" => Enum.map(tools, &repair_function_tool/1)}
  defp repair_tool(tool), do: repair_function_tool(tool)

  defp repair_function_tool(%{"type" => "function", "name" => name, "strict" => true, "parameters" => parameters} = tool)
       when is_binary(name) and name != "" and is_map(parameters) do
    if repairable_child?(parameters), do: %{tool | "parameters" => repair_parameters(parameters)}, else: tool
  end

  defp repair_function_tool(tool), do: tool

  defp repairable?(schema) when is_map(schema), do: missing_type(schema) != nil or repairable_child?(schema)
  defp repairable?(_schema), do: false

  defp repairable_child?(schema) do
    properties = Map.get(schema, "properties")
    not opaque?(schema) and ((is_map(properties) and Enum.any?(properties, fn {_name, child} -> repairable?(child) end)) or repairable?(Map.get(schema, "items")))
  end

  defp repair_parameters(parameters) do
    {root, _next_id} = Node.index(parameters, 0)
    {repaired, _status, _state} = repair_children(root, %{root: root, verdicts: Verdicts.new(root)})
    repaired
  end

  defp repair_node({:node, _suffix, _position, {_id, schema, _fields} = node} = child, state) do
    if opaque?(schema) do
      {status, state} = verdict(child, state)
      {schema, status, state}
    else
      {repaired, status, state} = repair_children(node, state)
      repair_type(repaired, status, state)
    end
  end

  # Returns the status of the children alone; the node's own checks come after.
  defp repair_children({id, schema, fields}, state) do
    {schema, statuses, state} = repair_properties(schema, fields["properties"], state)
    {schema, items_status, state} = repair_items(schema, fields["items"], state)
    repaired_keys = for {key, value} <- [{"properties", fields["properties"]}, {"items", fields["items"]}], is_tuple(value), do: key

    {:ok, others} = Node.children({id, schema, Map.drop(fields, repaired_keys)}, :strict, state.root, true)
    {other_statuses, state} = Enum.map_reduce(others, state, &verdict/2)
    {schema, worst([items_status | statuses] ++ other_statuses), state}
  end

  defp repair_properties(schema, {_id, properties, fields}, state) do
    {properties, statuses, state} =
      Enum.reduce(fields, {properties, [], state}, fn
        {name, {_id, _schema, _fields} = child}, {properties, statuses, state} ->
          {repaired, status, state} = repair_node({:node, "", Node.position(name, true), child}, state)
          {%{properties | name => repaired}, [status | statuses], state}

        {_name, _not_a_schema}, {properties, statuses, state} ->
          {properties, [:refused | statuses], state}
      end)

    {%{schema | "properties" => properties}, statuses, state}
  end

  defp repair_properties(schema, _properties, state), do: {schema, [], state}

  defp repair_items(schema, {_id, _schema, _fields} = child, state) do
    {repaired, status, state} = repair_node({:node, "", :nested, child}, state)
    {%{schema | "items" => repaired}, status, state}
  end

  defp repair_items(schema, _items, state), do: {schema, :ok, state}

  defp repair_type(schema, status, state) do
    case missing_type(schema) do
      nil ->
        {schema, worst([status, own_status(schema)]), state}

      type ->
        candidate = Map.put(schema, "type", type)
        status = worst([status, own_status(candidate)])
        {if(status == :refused, do: schema, else: candidate), status, state}
    end
  end

  defp own_status(schema), do: if(Node.check(schema, :strict, :nested) == :ok, do: :ok, else: :refused)

  defp verdict(child, state) do
    {status, verdicts} = Verdicts.nested(child, state.verdicts)
    {status, %{state | verdicts: verdicts}}
  end

  defp worst(statuses), do: if(:refused in statuses, do: :refused, else: :ok)

  # The type to insert, or nil when the node has one or its evidence is ambiguous.
  defp missing_type(schema) when is_map_key(schema, "type"), do: nil
  defp missing_type(schema), do: if(opaque?(schema), do: nil, else: inferred_type(schema))

  defp inferred_type(schema) do
    object_evidence? = Enum.any?(@object_evidence_keys, &Map.has_key?(schema, &1))
    array_evidence? = Map.has_key?(schema, "items")

    case {object_evidence?, array_evidence?} do
      {true, false} -> if strict_object_evidence?(schema), do: "object"
      {false, true} -> if is_map(Map.get(schema, "items")), do: "array"
      _evidence -> nil
    end
  end

  defp strict_object_evidence?(schema) do
    properties = Map.get(schema, "properties")
    required = Map.get(schema, "required")

    is_map(properties) and unique_string_list?(required) and
      MapSet.equal?(MapSet.new(Map.keys(properties)), MapSet.new(required)) and
      Map.get(schema, "additionalProperties") == false
  end

  defp unique_string_list?(values) when is_list(values) do
    Enum.all?(values, &is_binary/1) and MapSet.size(MapSet.new(values)) == length(values)
  end

  defp unique_string_list?(_values), do: false

  defp opaque?(schema), do: Enum.any?(@opaque_keys, &Map.has_key?(schema, &1))
end
