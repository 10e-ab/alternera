defmodule AlterneraProxy.Plugins.Map.Settings do
  @moduledoc """
  Checks a Map step's settings and compiles them into the plain data
  `Plugins.Map.Mapper` runs (`init/1`), and words them for the pipeline
  list (`describe/1`).

      %{
        "direction" => "response",
        "each" => "resultSet1",
        "output" => "array",
        "missing" => "null",
        "fields" => [
          %{"to" => "company_code", "from" => "CompanyCode"},
          %{"to" => "source", "value" => ~s("erp")},
          %{"to" => "price.list", "from" => "ItemListPrice", "default" => "0"}
        ]
      }

  The compiled form:

      %{
        direction: :response,
        each: ["resultSet1"] | [] | nil,
        output: :array | :in_place,
        missing: :null | :omit,
        fields: 3,
        tree: [{"company_code", {:from, ["CompanyCode"], :none}},
               {"source", {:value, "erp"}},
               {"price", {:object, [{"list", {:from, ["ItemListPrice"], {:default, 0}}}]}}]
      }

  `each` is `nil` when the setting is absent (the root object is mapped)
  and `[]` for `""` or `"$"` (the root is the array). `tree` is the output
  object in key order: every `to` path split into nested objects, the first
  field to name an object fixing its place. Paths and literals are parsed
  here once (`Plugins.JsonPath`), so a request only walks the tree.

  A message names the field by its 1-based position and its `to`
  (`field 3 (price.list): …`); `Pipelines.Changes.ValidateSteps` puts the
  step's position in front of it.
  """

  alias AlterneraProxy.Plugins.JsonPath

  @directions ~w(request response)
  @outputs ~w(array in_place)
  @missing ~w(null omit)
  @setting_keys ~w(direction each output missing fields)
  @field_keys ~w(to from value default)

  @type source ::
          {:from, JsonPath.segments(), :none | {:default, term()}}
          | {:value, term()}

  @type tree :: [{String.t(), source() | {:object, tree()}}]

  @type opts :: %{
          direction: :request | :response,
          each: JsonPath.segments() | nil,
          output: :array | :in_place,
          missing: :null | :omit,
          fields: non_neg_integer(),
          tree: tree()
        }

  @doc "The directions, outputs and missing-field modes a step can have."
  def directions, do: @directions
  def outputs, do: @outputs
  def missing_modes, do: @missing

  @doc "Compiles a step's settings. Returns `{:ok, opts}` or `{:error, [message]}`."
  @spec init(term()) :: {:ok, opts()} | {:error, [String.t()]}
  def init(settings) when is_map(settings) do
    settings = stringify(settings)

    with :ok <- known_keys(settings, @setting_keys, "Map"),
         {:ok, direction} <- direction(settings["direction"]),
         {:ok, each} <- each(settings["each"]),
         {:ok, output} <- choice(settings["output"], @outputs, "output", "array"),
         {:ok, missing} <- choice(settings["missing"], @missing, "missing", "null"),
         {:ok, fields} <- fields(settings["fields"]),
         {:ok, tree} <- tree(fields) do
      {:ok,
       %{
         direction: direction,
         each: each,
         output: output,
         missing: missing,
         fields: length(fields),
         tree: tree
       }}
    else
      {:error, message} -> {:error, [message]}
    end
  end

  def init(_settings), do: {:error, ["Map settings must be an object"]}

  @doc """
  The step in one line: `Response: each of resultSet1 → 30 fields`, or
  `Request: 3 fields` without `each`.
  """
  @spec describe(term()) :: String.t()
  def describe(settings) when is_map(settings) do
    settings = stringify(settings)

    direction =
      case settings["direction"] do
        direction when direction in @directions -> String.capitalize(direction)
        _other -> "No direction"
      end

    count =
      case settings["fields"] do
        list when is_list(list) -> length(list)
        _none -> 0
      end

    fields = "#{count} field#{if count == 1, do: "", else: "s"}"

    case settings["each"] do
      each when is_binary(each) ->
        root = if JsonPath.segments(each) == [], do: "$", else: String.trim(each)
        "#{direction}: each of #{root} → #{fields}"

      _none ->
        "#{direction}: #{fields}"
    end
  end

  def describe(_settings), do: "Map: none"

  ## Settings

  defp known_keys(map, known, where) do
    case map |> Map.keys() |> Kernel.--(known) do
      [] -> :ok
      unknown -> {:error, "Unknown #{where} setting(s): #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp direction("request"), do: {:ok, :request}
  defp direction("response"), do: {:ok, :response}
  # An Implementation of own steps: Map works on the request body.
  defp direction("answer"), do: {:ok, :request}
  defp direction(nil), do: {:error, "Map needs a direction: request or response"}

  defp direction(other),
    do: {:error, "Map direction must be request or response, got #{inspect(other)}"}

  defp each(nil), do: {:ok, nil}
  defp each(each) when is_binary(each), do: {:ok, JsonPath.segments(each)}
  defp each(other), do: {:error, "Map each must be a path, got #{inspect(other)}"}

  @atoms %{"array" => :array, "in_place" => :in_place, "null" => :null, "omit" => :omit}

  defp choice(nil, choices, name, default), do: choice(default, choices, name, default)

  defp choice(value, choices, name, _default) do
    if value in choices,
      do: {:ok, Map.fetch!(@atoms, value)},
      else: {:error, "Map #{name} must be #{Enum.join(choices, " or ")}, got #{inspect(value)}"}
  end

  ## Fields

  defp fields(nil), do: {:ok, []}

  defp fields(list) when is_list(list) do
    list
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, [], %{}}, fn {field, position}, {:ok, acc, seen} ->
      case field(field, position, seen) do
        {:ok, {to, _source} = compiled} ->
          {:cont, {:ok, [compiled | acc], Map.put(seen, to, true)}}

        {:error, message} ->
          {:halt, {:error, message}}
      end
    end)
    |> case do
      {:ok, fields, _seen} -> {:ok, Enum.reverse(fields)}
      {:error, message} -> {:error, message}
    end
  end

  defp fields(other), do: {:error, "Map fields must be a list, got #{inspect(other)}"}

  defp field(field, position, seen) when is_map(field) do
    field = stringify(field)
    name = field_name(field, position)

    with :ok <- field_keys(field, name),
         {:ok, to} <- to(field["to"], name),
         :ok <- unique(to, seen, name),
         {:ok, source} <- source(field, name) do
      {:ok, {to, source}}
    end
  end

  defp field(other, position, _seen),
    do: {:error, "field #{position}: expected an object, got #{inspect(other)}"}

  defp field_name(%{"to" => to}, position) when is_binary(to) and to != "",
    do: "field #{position} (#{to})"

  defp field_name(_field, position), do: "field #{position}"

  defp field_keys(field, name) do
    case field |> Map.keys() |> Kernel.--(@field_keys) do
      [] -> :ok
      unknown -> {:error, "#{name}: unknown key(s) #{Enum.join(Enum.sort(unknown), ", ")}"}
    end
  end

  defp to(to, name) when is_binary(to) do
    case JsonPath.segments(to) do
      [] -> {:error, "#{name}: needs a to"}
      segments -> {:ok, segments}
    end
  end

  defp to(nil, name), do: {:error, "#{name}: needs a to"}
  defp to(other, name), do: {:error, "#{name}: to must be a path, got #{inspect(other)}"}

  defp unique(to, seen, name) do
    if Map.has_key?(seen, to),
      do: {:error, "#{name}: the same to as an earlier field"},
      else: :ok
  end

  defp source(field, name) do
    case {present(field, "from"), present(field, "value")} do
      {nil, nil} ->
        {:error, "#{name}: needs a from or a value"}

      {from, value} when from != nil and value != nil ->
        {:error, "#{name}: has both a from and a value; keep one"}

      {nil, _value} when is_map_key(field, "default") ->
        {:error, "#{name}: a default applies to a from, not to a value"}

      {from, nil} when is_binary(from) ->
        case JsonPath.segments(from) do
          [] -> {:error, "#{name}: needs a from"}
          segments -> {:ok, {:from, segments, default(field)}}
        end

      {from, nil} ->
        {:error, "#{name}: from must be a path, got #{inspect(from)}"}

      {nil, value} ->
        {:ok, {:value, JsonPath.literal(value)}}
    end
  end

  # A blank from or value (an empty editor cell) counts as absent.
  defp present(field, key) do
    case Map.get(field, key) do
      "" -> nil
      value -> value
    end
  end

  defp default(field) do
    case Map.fetch(field, "default") do
      {:ok, default} when default not in [nil, ""] -> {:default, JsonPath.literal(default)}
      _none -> :none
    end
  end

  ## The output tree

  # Inserts every field's `to` path in list order. A path that runs into a
  # field (`price` then `price.list`) or ends on an object other fields
  # fill (`price.list` then `price`) is refused: one key cannot be both.
  defp tree(fields) do
    fields
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, fn {{to, source}, position}, {:ok, tree} ->
      case insert(tree, to, source) do
        {:ok, tree} ->
          {:cont, {:ok, tree}}

        :conflict ->
          name = "field #{position} (#{Enum.join(to, ".")})"
          {:halt, {:error, "#{name}: clashes with another field's to"}}
      end
    end)
  end

  defp insert(tree, [key], source) do
    case List.keyfind(tree, key, 0) do
      nil -> {:ok, tree ++ [{key, source}]}
      _taken -> :conflict
    end
  end

  defp insert(tree, [key | rest], source) do
    case List.keyfind(tree, key, 0) do
      nil ->
        with {:ok, subtree} <- insert([], rest, source),
             do: {:ok, tree ++ [{key, {:object, subtree}}]}

      {^key, {:object, subtree}} ->
        with {:ok, subtree} <- insert(subtree, rest, source),
             do: {:ok, List.keyreplace(tree, key, 0, {key, {:object, subtree}})}

      _leaf ->
        :conflict
    end
  end

  defp stringify(map), do: Map.new(map, fn {k, v} -> {to_string(k), v} end)
end
