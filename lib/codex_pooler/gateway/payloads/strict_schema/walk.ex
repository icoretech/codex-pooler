defmodule CodexPooler.Gateway.Payloads.StrictSchema.Walk do
  @moduledoc false

  # Validates a schema depth first and stops at the first error, naming the path
  # that led there. Each node is worked through once however many refs lead to it.
  #
  # An open node keeps the children it still has to validate, and lies on a
  # stack above the node that holds it. A ref to an open node completes that
  # node from the top of its stack, so nothing done before is walked again, and
  # whoever opened it finds it done.
  #
  # `passed` holds what a ref has already led to with success.
  #
  # Everything is held per node, and for a node that is itself a `$ref` per
  # position, because what it leads to may be allowed at one position only.
  # That way the order of the refs never matters.

  alias CodexPooler.Gateway.OpenAICompatibility.Error
  alias CodexPooler.Gateway.Payloads.StrictSchema.Node

  @type mode :: :strict | :strict_acyclic | :public_types

  @spec document(map(), String.t(), mode()) :: :ok | {:error, Error.reason()}
  def document(schema, path, mode) do
    {{root_id, _schema, _fields} = root, _next_id} = Node.index(schema, 0)
    context = %{root: root, recursive?: mode != :strict_acyclic, tool?: String.starts_with?(path, "tools."), vocabulary: if(mode == :public_types, do: :public_types, else: :strict)}

    # The root is under validation from the first step, so a ref to it is recursive.
    with {:error, {below, detail}} <- run(root, %{position: :root, entered: %{root_id => 0}, alias_start: 0}, context) do
      {:error, Node.reason([path, below], detail)}
    end
  end

  defp run(node, visit, context) do
    with {:ok, _state} <- visit(node, visit, %{nodes: %{}, stacks: %{}, passed: MapSet.new()}, context), do: :ok
  end

  # Completes one node; an error names its place relative to that node.
  # `entered` numbers the nodes that refs led to on the way here, and those from
  # `alias_start` on are aliases, bare refs that each lead to the next.
  defp visit({_id, schema, _fields} = node, visit, state, context) do
    key = key(node, visit.position, context)

    with :ok <- Node.check_position(schema, visit.position),
         {:ok, state} <- open_new(node, key, visit.position, state, context) do
      complete(key, visit, state, context)
    end
  end

  # A ref to the root is recursion into the document, whatever the root is.
  defp key({id, _schema, _fields}, _position, %{root: {id, _root_schema, _root_fields}}), do: id
  defp key(node, position, _context), do: Node.position_key(node, position)

  defp open_new(_node, key, _position, %{nodes: nodes} = state, _context) when is_map_key(nodes, key), do: {:ok, state}
  defp open_new(node, key, position, state, context), do: open(node, key, key, "", position, state, context)

  # A stack is named after the node at its bottom.
  defp open({_id, schema, _fields} = node, key, stack, suffix, position, state, context) do
    with :ok <- Node.check(schema, context.vocabulary, position),
         {:ok, children} <- Node.children(node, context.vocabulary, context.root, context.tool?) do
      frames = [{key, suffix, position} | Map.get(state.stacks, stack, [])]
      {:ok, %{state | nodes: Map.put(state.nodes, key, {stack, children}), stacks: Map.put(state.stacks, stack, frames)}}
    end
  end

  defp complete(key, visit, state, context) do
    case state.nodes[key] do
      :done -> {:ok, state}
      {stack, _children} -> advance(key, stack, visit, state, context)
    end
  end

  defp advance(key, stack, visit, state, context) do
    [{top, _suffix, position} | below] = frames = state.stacks[stack]

    case state.nodes[top] do
      {_stack, []} ->
        complete(key, visit, %{state | nodes: %{state.nodes | top => :done}, stacks: %{state.stacks | stack => below}}, context)

      {_stack, [child | _rest]} ->
        # Only the visited node itself can continue the aliases that led to it.
        from = %{visit | position: position, alias_start: if(top == key, do: visit.alias_start, else: :none)}

        case visit_child(child, top, stack, from, state, context) do
          {:ok, state} ->
            complete(key, visit, state, context)

          {:error, {below, detail}} ->
            # Refs back into open levels repeat the levels above them. Each part of
            # the path is therefore spelled out only when the error names it.
            {:error, {[fn -> path_below(key, frames) end, below], detail}}
        end
    end
  end

  defp visit_child({:invalid, suffix, detail}, _parent, _stack, _from, _state, _context), do: {:error, {suffix, detail}}

  defp visit_child({:node, suffix, position, {_id, schema, _fields} = node}, parent, stack, from, state, context) do
    key = key(node, position, context)

    result =
      if is_map_key(state.nodes, key) do
        visit(node, %{from | position: position, alias_start: :none}, state, context)
      else
        # A new node goes on top of its parent instead of on the call stack.
        with :ok <- Node.check_position(schema, position), do: open(node, key, stack, suffix, position, state, context)
      end

    case result do
      {:ok, state} -> {:ok, drop_child(parent, state)}
      {:error, {below, detail}} -> {:error, {[suffix, below], detail}}
    end
  end

  defp visit_child({:ref, target}, parent, _stack, from, state, context) do
    depth = map_size(from.entered)
    key = key(target, from.position, context)

    cond do
      key in state.passed ->
        {:ok, drop_child(parent, state)}

      is_map_key(from.entered, key) ->
        # Recursion is productive when a real schema node lies on the cycle.
        if context.recursive? and from.entered[key] < from.alias_start,
          do: {:ok, drop_child(parent, state)},
          else: {:error, {".$ref", "circular local $ref is not supported"}}

      true ->
        visit = %{from | entered: Map.put(from.entered, key, depth), alias_start: min(from.alias_start, depth)}

        with {:ok, state} <- visit(target, visit, state, context) do
          {:ok, drop_child(parent, %{state | passed: MapSet.put(state.passed, key)})}
        end
    end
  end

  # A ref below the child may have led back to the parent and completed it.
  defp drop_child(parent, state) do
    case state.nodes[parent] do
      :done -> state
      {stack, [_child | rest]} -> %{state | nodes: %{state.nodes | parent => {stack, rest}}}
    end
  end

  # The path from a node to the top of its stack.
  defp path_below(key, frames) do
    Enum.reduce_while(frames, [], fn
      {^key, _suffix, _position}, path -> {:halt, path}
      {_key, suffix, _position}, path -> {:cont, [suffix | path]}
    end)
  end
end
