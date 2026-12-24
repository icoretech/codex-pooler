defmodule CodexPooler.Gateway.Payloads.StrictSchema.Verdicts do
  @moduledoc false

  # Says for the nodes of one function tool's parameters whether they are valid,
  # keeping every answer, refusals included, so that all questions about a tool
  # together visit each node once.
  #
  # Nodes that lead back to each other share one answer, so a node is settled as
  # valid when no node it leads to is older and still open (Tarjan's strongly
  # connected components). Every open node leads to the one being visited, so a
  # refusal settles them all.

  alias CodexPooler.Gateway.Payloads.StrictSchema.Node

  @type status :: :ok | :refused
  @opaque t :: %{root: Node.t(), settled: map(), open: list(), count: non_neg_integer()}

  # Repair candidates lie below a root that is not a ref, so a ref to the root
  # is recursion through a real node and always accepted.
  @spec new(Node.t()) :: t()
  def new({root_id, _schema, _fields} = root), do: %{root: root, settled: %{root_id => :ok}, open: [], count: 0}

  @spec nested(Node.child(), t()) :: {status(), t()}
  def nested(child, verdicts) do
    {status, _oldest, verdicts} = visit_child(child, :nested, :none, verdicts)
    {status, verdicts}
  end

  defp visit_child({:invalid, _suffix, _detail}, _position, _alias_start, verdicts), do: refuse_open(verdicts)
  defp visit_child({:ref, target}, position, alias_start, verdicts), do: visit(target, position, alias_start, verdicts)

  defp visit_child({:node, _suffix, position, {_id, schema, _fields} = node}, _position, _alias_start, verdicts) do
    case Node.check_position(schema, position) do
      :ok -> visit(node, position, :none, verdicts)
      {:error, _reason} -> refuse_open(verdicts)
    end
  end

  # Returns the status and, for a valid node, the oldest open node it leads to.
  defp visit(node, position, alias_start, %{settled: settled} = verdicts) do
    key = Node.position_key(node, position)

    case settled do
      %{^key => age} when is_integer(age) and age < alias_start -> {:ok, age, verdicts}
      %{^key => age} when is_integer(age) -> refuse_open(verdicts)
      %{^key => :ok} -> {:ok, :none, verdicts}
      %{^key => :refused} -> refuse_open(verdicts)
      _new -> open(node, key, position, alias_start, verdicts)
    end
  end

  defp open({_id, schema, _fields} = node, key, position, alias_start, verdicts) do
    age = verdicts.count
    verdicts = %{verdicts | settled: Map.put(verdicts.settled, key, age), open: [key | verdicts.open], count: age + 1}
    alias_start = if is_map_key(schema, "$ref"), do: min(alias_start, age), else: :none

    with :ok <- Node.check_position(schema, position),
         :ok <- Node.check(schema, :strict, position),
         {:ok, children} <- Node.children(node, :strict, verdicts.root, true) do
      children |> visit_children(position, alias_start, verdicts) |> close(key, age)
    else
      {:error, _reason} -> refuse_open(verdicts)
    end
  end

  defp visit_children(children, position, alias_start, verdicts) do
    Enum.reduce_while(children, {:ok, :none, verdicts}, fn child, {:ok, oldest, verdicts} ->
      case visit_child(child, position, alias_start, verdicts) do
        {:ok, reached, verdicts} -> {:cont, {:ok, min(oldest, reached), verdicts}}
        refused -> {:halt, refused}
      end
    end)
  end

  # `:none` sorts after every age.
  defp close({:ok, oldest, verdicts}, key, age) when oldest >= age do
    {component, [^key | open]} = Enum.split_while(verdicts.open, &(&1 != key))
    {:ok, :none, %{verdicts | open: open, settled: Enum.reduce([key | component], verdicts.settled, &Map.put(&2, &1, :ok))}}
  end

  defp close(result, _key, _age), do: result

  defp refuse_open(verdicts) do
    {:refused, :none, %{verdicts | open: [], settled: Enum.reduce(verdicts.open, verdicts.settled, &Map.put(&2, &1, :refused))}}
  end
end
