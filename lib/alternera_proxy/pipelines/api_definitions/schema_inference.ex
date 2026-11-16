defmodule AlterneraProxy.Pipelines.ApiDefinitions.SchemaInference do
  @moduledoc """
  A JSON Schema inferred from sample values (decoded JSON bodies), merged
  over every sample, for a definition inferred from traffic (`Infer`).

  It writes types, `properties`, `required` and `items`, nothing more:

    * a value's JSON type (`integer` beside `number` reads as `number`); a
      place seen with more than one type lists them (`["string", "null"]`);
    * an object's `properties`, each merged over the objects that have it,
      and `required` naming those every sample of the object holds;
    * an array's `items`, merged over every element of every sample.

  It never writes `enum`, `const`, `examples`, `default`, `pattern` or
  `format`: those would carry or narrow to the values recorded, which are
  the body, and refuse the next request whose value differs. A string the
  recording masked (`MaskToken.token?/1`) says nothing of its type; a
  place where every value was masked has the empty schema `{}`.

  Built by folding: `new/0`, `add/2` per sample, then `schema/1`.
  """

  alias AlterneraProxy.MaskToken

  @opaque t :: %{count: non_neg_integer(), unknown: non_neg_integer(), types: map()}

  @doc "Nothing seen yet."
  @spec new() :: t()
  def new, do: %{count: 0, unknown: 0, types: %{}}

  @doc "The schema of `values`, in one call."
  @spec infer([term()]) :: map()
  def infer(values), do: values |> Enum.reduce(new(), &add(&2, &1)) |> schema()

  @doc "`acc` with one more sample `value`."
  @spec add(t(), term()) :: t()
  def add(acc, value) do
    acc = %{acc | count: acc.count + 1}

    case kind(value) do
      :unknown ->
        %{acc | unknown: acc.unknown + 1}

      kind ->
        %{acc | types: Map.update(acc.types, kind, seed(kind, value), &grow(kind, &1, value))}
    end
  end

  @doc "Whether anything was seen."
  @spec empty?(t()) :: boolean()
  def empty?(acc), do: acc.count == 0

  @doc "The schema `acc` stands for."
  @spec schema(t()) :: map()
  def schema(%{types: types}) when map_size(types) == 0, do: %{}

  def schema(%{types: types}) do
    types = merge_numbers(types)
    names = types |> Map.keys() |> Enum.sort_by(&order/1)

    base =
      case names do
        [one] -> %{"type" => one}
        many -> %{"type" => many}
      end

    Enum.reduce(names, base, fn name, schema -> Map.merge(schema, detail(name, types[name])) end)
  end

  defp kind(nil), do: "null"
  defp kind(value) when is_boolean(value), do: "boolean"
  defp kind(value) when is_integer(value), do: "integer"
  defp kind(value) when is_float(value), do: "number"

  defp kind(value) when is_binary(value),
    do: if(MaskToken.token?(value), do: :unknown, else: "string")

  defp kind(value) when is_list(value), do: "array"
  defp kind(value) when is_map(value), do: "object"

  defp seed("object", value), do: grow("object", %{count: 0, properties: %{}}, value)
  defp seed("array", value), do: grow("array", %{items: new()}, value)
  defp seed(_scalar, _value), do: true

  defp grow("object", %{count: count, properties: properties}, value) do
    properties =
      Enum.reduce(value, properties, fn {name, member}, properties ->
        Map.update(properties, name, add(new(), member), &add(&1, member))
      end)

    %{count: count + 1, properties: properties}
  end

  defp grow("array", %{items: items}, value),
    do: %{items: Enum.reduce(value, items, &add(&2, &1))}

  defp grow(_scalar, seen, _value), do: seen

  defp merge_numbers(%{"integer" => _, "number" => _} = types), do: Map.delete(types, "integer")
  defp merge_numbers(types), do: types

  defp detail("object", %{count: count, properties: properties}) do
    required =
      properties
      |> Enum.filter(fn {_name, acc} -> acc.count == count end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.sort()

    %{"properties" => Map.new(properties, fn {name, acc} -> {name, schema(acc)} end)}
    |> then(&if(required == [], do: &1, else: Map.put(&1, "required", required)))
  end

  defp detail("array", %{items: items}) do
    if empty?(items), do: %{}, else: %{"items" => schema(items)}
  end

  defp detail(_scalar, _seen), do: %{}

  defp order(name),
    do: Enum.find_index(~w(object array string number integer boolean null), &(&1 == name))
end
