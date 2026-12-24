defmodule CodexPooler.Gateway.Payloads.StrictSchema.Node do
  @moduledoc false

  # A schema document whose maps are numbered once, so a location has the same
  # identity whichever parent or ref leads to it and work done there is not
  # repeated. Checks look at one node only and never follow a ref; `children/4`
  # says where to go next.

  alias CodexPooler.Gateway.OpenAICompatibility.Error

  @error_code "invalid_json_schema"
  @error_message_prefix "strict json_schema"
  @max_param_bytes 4_096
  @public_types MapSet.new(~w(null boolean object array number integer string))
  @invalid_public_type {:error, {".type", "type must use unique values from null, boolean, object, array, number, integer, and string"}}
  @root_ref_keys ["$ref", "$defs", "definitions"]

  @type t :: {id :: non_neg_integer(), schema :: map(), fields :: map()}
  @type vocabulary :: :strict | :public_types
  # A property or definition whose name reads as a tool's parameters root is
  # allowed what such a root is: definition tables beside a `$ref`.
  @type position :: :root | :parameters | :nested
  # Where, relative to the node that was checked, and what.
  @type error :: {path(), String.t()}
  @type path :: binary() | (-> path()) | [path()]
  @type child :: {:ref, t()} | {:node, iodata(), position(), t()} | {:invalid, iodata(), String.t()}

  @spec index(term(), non_neg_integer()) :: {t() | term(), non_neg_integer()}
  def index(schema, next_id) when is_map(schema) do
    {fields, next} =
      Enum.map_reduce(schema, next_id + 1, fn {key, value}, next ->
        {indexed, next} = index(value, next)
        {{key, indexed}, next}
      end)

    {{next_id, schema, Map.new(fields)}, next}
  end

  def index(values, next_id) when is_list(values), do: Enum.map_reduce(values, next_id, &index/2)
  def index(value, next_id), do: {value, next_id}

  # What a verdict on the node holds for: only what a ref leads to, or allows
  # beside itself, depends on the position.
  @spec position_key(t(), position()) :: non_neg_integer() | {non_neg_integer(), position()}
  def position_key({id, %{"$ref" => _ref}, _fields}, position), do: {id, position}
  def position_key({id, _schema, _fields}, _position), do: id

  @spec check_position(map(), position()) :: :ok | {:error, error()}
  def check_position(%{"$ref" => _ref} = schema, position) do
    if map_size(schema) == 1 or (position != :nested and map_size(Map.drop(schema, @root_ref_keys)) == 0),
      do: :ok,
      else: {:error, {"", "$ref schema nodes must contain only $ref"}}
  end

  def check_position(_schema, _position), do: :ok

  @spec check(map(), vocabulary(), position()) :: :ok | {:error, error()}
  def check(%{"$ref" => _ref}, _vocabulary, _position), do: :ok
  def check(schema, :public_types, _position), do: validate_public_type(schema)

  def check(schema, :strict, position) do
    with :ok <- validate_type(schema, position), do: validate_object_constraints(schema)
  end

  # Children in the order they are validated, a malformed container included.
  @spec children(t(), vocabulary(), t(), boolean()) :: {:ok, [child()]} | {:error, error()}
  def children({_id, %{"$ref" => ref}, fields}, vocabulary, root, tool?) do
    with {:ok, tokens} <- parse_local_ref(ref),
         {:ok, target} <- resolve(root, tokens) do
      tables = if vocabulary == :public_types, do: definition_tables(fields, tool?), else: []
      {:ok, [{:ref, target} | tables]}
    end
  end

  def children({_id, _schema, fields}, _vocabulary, _root, tool?) do
    {:ok,
     named(fields["properties"], ".properties", "properties must be an object", tool?) ++
       definition_tables(fields, tool?) ++
       items(fields["items"]) ++
       listed(fields["anyOf"], ".anyOf", "anyOf must be an array of schemas") ++
       listed(fields["oneOf"], ".oneOf", "oneOf must be an array of schemas") ++
       listed(fields["allOf"], ".allOf", "allOf must be an array of schemas")}
  end

  @spec position(String.t(), boolean()) :: position()
  def position(name, tool?) do
    if tool? and (name == "parameters" or String.ends_with?(name, ".parameters")), do: :parameters, else: :nested
  end

  @spec reason(path(), String.t()) :: Error.reason()
  def reason(param, detail) do
    %{status: 400, code: @error_code, message: @error_message_prefix <> " " <> detail, param: bounded_param(param)}
  end

  # Refs back into open levels repeat those levels in the path, so a crafted
  # schema can name a path many times its own size. Whole segments are kept as
  # long as they fit; the rest is replaced by an ellipsis and never assembled.
  defp bounded_param(param) do
    case take_segments(param, [], 0) do
      {:all, taken, _size} -> taken |> Enum.reverse() |> IO.iodata_to_binary()
      {:cut, taken} -> ["..." | taken] |> Enum.reverse() |> IO.iodata_to_binary()
    end
  end

  defp take_segments([], taken, size), do: {:all, taken, size}
  defp take_segments("", taken, size), do: {:all, taken, size}
  defp take_segments(segment, taken, size) when is_function(segment, 0), do: take_segments(segment.(), taken, size)
  defp take_segments(segment, taken, size) when is_binary(segment) and size + byte_size(segment) > @max_param_bytes, do: {:cut, taken}
  defp take_segments(segment, taken, size) when is_binary(segment), do: {:all, [segment | taken], size + byte_size(segment)}

  defp take_segments([head | tail], taken, size) do
    with {:all, taken, size} <- take_segments(head, taken, size), do: take_segments(tail, taken, size)
  end

  defp definition_tables(fields, tool?) do
    named(fields["$defs"], ".$defs", "definitions must be an object", tool?) ++
      named(fields["definitions"], ".definitions", "definitions must be an object", tool?)
  end

  defp named(nil, _suffix, _detail, _tool?), do: []

  defp named({_id, _schemas, fields}, suffix, _detail, tool?) do
    fields
    |> Enum.sort_by(fn {name, _child} -> name end)
    |> Enum.map(fn {name, child} -> child([suffix, ".", name], position(name, tool?), child) end)
  end

  defp named(_schemas, suffix, detail, _tool?), do: [{:invalid, suffix, detail}]

  defp items({_id, _schema, _fields} = child), do: [child(".items", :nested, child)]
  defp items(schemas), do: listed(schemas, ".items", "items must be a schema or an array of schemas")

  defp listed(nil, _suffix, _detail), do: []

  defp listed(schemas, suffix, _detail) when is_list(schemas) do
    schemas
    |> Enum.with_index()
    |> Enum.map(fn {child, index} -> child([suffix, ".", Integer.to_string(index)], :nested, child) end)
  end

  defp listed(_schemas, suffix, detail), do: [{:invalid, suffix, detail}]

  defp child(suffix, position, {_id, _schema, _fields} = node), do: {:node, suffix, position, node}
  defp child(suffix, _position, _value), do: {:invalid, suffix, "schema node must be an object"}

  defp resolve({_id, _schema, _fields} = node, []), do: {:ok, node}
  defp resolve(_value, []), do: {:error, {".$ref", "$ref target must be a schema object"}}

  defp resolve({_id, _schema, fields}, [token | rest]) when is_map_key(fields, token), do: resolve(Map.fetch!(fields, token), rest)
  defp resolve(_value, _tokens), do: {:error, {".$ref", "$ref target could not be resolved"}}

  defp parse_local_ref("#"), do: {:ok, []}

  defp parse_local_ref(ref) when is_binary(ref) do
    with {"#", fragment} <- String.split_at(ref, 1),
         {:ok, decoded_fragment} <- percent_decode(fragment),
         {:ok, tokens} <- parse_json_pointer(decoded_fragment),
         :ok <- validate_supported_definition_pointer(tokens) do
      {:ok, tokens}
    else
      {:error, detail} ->
        {:error, {".$ref", detail}}

      {_prefix, _fragment} ->
        {:error, {".$ref", "$ref must be a local JSON Pointer fragment"}}
    end
  end

  defp parse_local_ref(_ref) do
    {:error, {".$ref", "$ref must be a string local JSON Pointer"}}
  end

  defp percent_decode(fragment), do: percent_decode(fragment, <<>>)

  defp percent_decode("", acc), do: {:ok, acc}

  defp percent_decode(<<"%", hex::binary-size(2), rest::binary>>, acc) do
    case Integer.parse(hex, 16) do
      {value, ""} -> percent_decode(rest, acc <> <<value>>)
      _other -> {:error, "malformed local $ref fragment"}
    end
  end

  defp percent_decode(<<"%", _rest::binary>>, _acc), do: {:error, "malformed local $ref fragment"}

  defp percent_decode(<<byte, rest::binary>>, acc), do: percent_decode(rest, acc <> <<byte>>)

  defp parse_json_pointer(""), do: {:error, "$ref must point into $defs or definitions"}

  defp parse_json_pointer("/" <> pointer) do
    pointer
    |> String.split("/", trim: false)
    |> Enum.reduce_while({:ok, []}, fn token, {:ok, acc} ->
      case unescape_json_pointer_token(token) do
        {:ok, unescaped_token} -> {:cont, {:ok, [unescaped_token | acc]}}
        {:error, detail} -> {:halt, {:error, detail}}
      end
    end)
    |> case do
      {:ok, tokens} -> {:ok, Enum.reverse(tokens)}
      {:error, detail} -> {:error, detail}
    end
  end

  defp parse_json_pointer(_pointer), do: {:error, "$ref must be a JSON Pointer fragment"}

  defp unescape_json_pointer_token(token) do
    if Regex.match?(~r/~($|[^01])/, token) do
      {:error, "malformed local $ref JSON Pointer"}
    else
      {:ok, token |> String.replace("~1", "/") |> String.replace("~0", "~")}
    end
  end

  defp validate_supported_definition_pointer([table, name | _rest])
       when table in ["$defs", "definitions"] and is_binary(name) and name != "" do
    :ok
  end

  defp validate_supported_definition_pointer(_tokens) do
    {:error, "$ref must point into $defs or definitions"}
  end

  # Strict nullable properties may declare their types only in anyOf branches.
  # The native root still requires type; every branch is checked as a child.
  defp validate_type(%{"anyOf" => [_ | _]} = schema, position) when not is_map_key(schema, "type") do
    if position == :root,
      do: {:error, {".type", "type must be a string or a non-empty array of strings"}},
      else: :ok
  end

  defp validate_type(schema, _position) do
    case Map.get(schema, "type") do
      type when is_binary(type) and type != "" ->
        :ok

      types when is_list(types) ->
        if types != [] and Enum.all?(types, &(is_binary(&1) and &1 != "")) do
          :ok
        else
          {:error, {".type", "type must be a string or a non-empty array of strings"}}
        end

      _other ->
        {:error, {".type", "type must be a string or a non-empty array of strings"}}
    end
  end

  defp validate_public_type(schema) do
    case Map.fetch(schema, "type") do
      :error ->
        :ok

      {:ok, type} when is_binary(type) ->
        if MapSet.member?(@public_types, type),
          do: :ok,
          else: @invalid_public_type

      {:ok, types} when is_list(types) ->
        if valid_public_type_list?(types),
          do: :ok,
          else: @invalid_public_type

      {:ok, _type} ->
        @invalid_public_type
    end
  end

  defp valid_public_type_list?(types) do
    types != [] and Enum.all?(types, &valid_public_type?/1) and
      MapSet.size(MapSet.new(types)) == length(types)
  end

  defp valid_public_type?(type) when is_binary(type), do: MapSet.member?(@public_types, type)
  defp valid_public_type?(_type), do: false

  defp validate_object_constraints(schema) do
    if object_schema?(schema) do
      with :ok <- validate_additional_properties(schema), do: validate_required_properties(schema)
    else
      :ok
    end
  end

  defp validate_additional_properties(schema) do
    if Map.get(schema, "additionalProperties") == false do
      :ok
    else
      {:error, {"", "object schemas must set additionalProperties to false"}}
    end
  end

  defp validate_required_properties(schema) do
    properties = Map.get(schema, "properties")
    required = Map.get(schema, "required", [])

    with :ok <- validate_required_shape(properties, required) do
      validate_required_coverage(properties, required)
    end
  end

  defp validate_required_shape(nil, required) when is_list(required), do: :ok

  defp validate_required_shape(nil, _required) do
    {:error, {".required", "required must be an array of property names"}}
  end

  defp validate_required_shape(properties, _required) when not is_map(properties) do
    {:error, {".properties", "properties must be an object"}}
  end

  defp validate_required_shape(_properties, required) do
    if is_list(required) and Enum.all?(required, &is_binary/1) do
      :ok
    else
      {:error, {".required", "required must be an array of property names"}}
    end
  end

  defp validate_required_coverage(nil, _required), do: :ok

  defp validate_required_coverage(properties, required) do
    property_names = properties |> Map.keys() |> MapSet.new()
    required_names = MapSet.new(required)

    if MapSet.equal?(property_names, required_names) do
      :ok
    else
      missing_property =
        property_names
        |> MapSet.difference(required_names)
        |> Enum.min(fn -> nil end)

      extra_required =
        required_names
        |> MapSet.difference(property_names)
        |> Enum.min(fn -> nil end)

      required_coverage_result(missing_property, extra_required)
    end
  end

  defp required_coverage_result(property, _extra_required) when is_binary(property) do
    {:error, {".required", "object schemas must list every property in required (missing #{property})"}}
  end

  defp required_coverage_result(nil, property) when is_binary(property) do
    {:error, {".required", "object schemas must not list required entries missing from properties (extra #{property})"}}
  end

  defp object_schema?(schema) do
    type_includes_object?(Map.get(schema, "type")) or
      Map.has_key?(schema, "properties") or
      Map.has_key?(schema, "required") or
      Map.has_key?(schema, "additionalProperties")
  end

  defp type_includes_object?("object"), do: true
  defp type_includes_object?(types) when is_list(types), do: "object" in types
  defp type_includes_object?(_type), do: false
end
