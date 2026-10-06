defmodule ReactiveProxy.Plugins.Script.Starter do
  @moduledoc """
  Writes a starter script for a Script step from a sample body, so there is
  something to edit. The pipeline editor (`PipelinesLive.Editor`) makes one
  from a Script step's input (the preview exchange's body as the earlier
  steps leave it, `Pipelines.Preview.step_input/4`) for a new Script step
  and for the step editor's "Generate from step input" (`from_body/1`):

    * a JSON object or array gets a Lua chunk that decodes the body into
      `input` (`json.decode(body)`), rebuilds it as it is into `output`,
      every key in its place and in its order, and returns
      `json.encode(output)` with the incoming `content_type`, so the header
      stays as it was and the place to change it is in view
      (`from_json/1`);
    * any other body that is not empty (text, a JSON scalar, bytes that
      are not UTF-8, a JSON body whose starter would be over the size a
      step takes) gets `return body`, which sends it on byte for byte.

  Only the shape goes into the script: key names, never values.

      {"latitude": 1, "current_units": {"time": "x"}, "items": [{"id": 1}]}

  becomes

      local input = json.decode(body)
      local current_units = input.current_units or {}

      local output = obj(
        "latitude", input.latitude,
        "current_units", obj(
          "time", current_units.time
        ),
        "items", map(input.items or {}, function(item)
          return obj(
            "id", item.id
          )
        end)
      )

      return json.encode(output), content_type

  The rules:

    * An object is `obj(...)` with its keys in order (a key that appears
      twice is written once, as the script reads its first value).
    * A key that is a Lua name is read with a dot (`input.time`), any
      other with brackets (`input["temperature 2m"]`); key strings are
      written as Lua string literals, escaped.
    * A nested object is read once into a local, `or {}`, at the top of its
      scope (the chunk, or the `map` function), so a body without it gives
      nulls instead of an error. Locals are named after their key, made a
      Lua name and unique (`_2`, `_3`, …).
    * An array of objects is `map(... or {}, function(item) ... end)` over
      the union of its elements' keys, first seen first; nested arrays of
      objects get `item_2`, `item_3`, ….
    * Anything else (a scalar, null, an array of scalars, a mixed array, an
      empty object or array) is read as it is.
    * A root array of objects is `local output = map(input,
      function(item) ... end)`; a root that is empty or holds no objects
      is `return body`.

  `from_json/1` answers `:error` for a body that is not a JSON object or
  array, and for a script that would be larger than a step takes
  (`Script.Settings.max_source_bytes/0`); `from_body/1` only for an empty
  body.

  A step without a sample starts with `default_source/0`, `return body`:
  the body as it is, JSON or not, byte for byte.
  """

  alias Jason.OrderedObject
  alias ReactiveProxy.Plugins.JsonPath
  alias ReactiveProxy.Plugins.Script.Settings

  @default_source "return body\n"

  @decode "local input = json.decode(body)\n"

  @return "\nreturn json.encode(output), content_type\n"

  @keywords ~w(and break do else elseif end false for function goto if in local nil not or
               repeat return then true until while)

  # Names a local must not take: the keywords, the script's own globals and
  # the standard ones a user may still want after editing.
  @reserved MapSet.new(
              @keywords ++
                ~w(body input output payload content_type obj arr map json string table math utf8 coroutine type pairs
                   ipairs next select tostring tonumber error assert pcall xpcall rawget
                   rawset rawequal rawlen setmetatable getmetatable unpack _G _ENV)
            )

  @max_name_length 40

  @doc "The source a Script step starts with without a sample: the body as it is."
  @spec default_source() :: String.t()
  def default_source, do: @default_source

  @doc """
  The starter script for a step whose input is `body`: the JSON rebuild of
  `from_json/1` when there is one, `return body` for any other body that
  is not empty, `:error` for an empty one.
  """
  @spec from_body(binary() | nil) :: {:ok, String.t()} | :error
  def from_body(body) when is_binary(body) and body != "" do
    case from_json(body) do
      {:ok, source} -> {:ok, source}
      :error -> {:ok, @default_source}
    end
  end

  def from_body(_body), do: :error

  @doc "The starter script for `body`, or `:error` when there is none."
  @spec from_json(binary() | nil) :: {:ok, String.t()} | :error
  def from_json(body) when is_binary(body) do
    case JsonPath.decode(body) do
      {:ok, json} when is_list(json) or is_struct(json, OrderedObject) ->
        source = [json] |> merge() |> render()

        if byte_size(source) <= Settings.max_source_bytes(), do: {:ok, source}, else: :error

      _not_an_object_or_array ->
        :error
    end
  end

  def from_json(_body), do: :error

  ## The shape

  # The shape of the values one place holds (one value, or the values of a
  # key across the elements of an array): `{:object, fields}`,
  # `{:map, fields}` (an array of objects) or `:value` (read as it is).
  defp merge(values) do
    cond do
      Enum.all?(values, &is_struct(&1, OrderedObject)) ->
        values |> Enum.map(& &1.values) |> fields(:object)

      Enum.all?(values, &is_list/1) ->
        elements = Enum.concat(values)

        if elements != [] and Enum.all?(elements, &is_struct(&1, OrderedObject)),
          do: elements |> Enum.map(& &1.values) |> fields(:map),
          else: :value

      true ->
        :value
    end
  end

  # The union of the objects' keys, first seen first, each with the shape
  # of its values; the first value of a key an object has twice.
  defp fields(objects, kind) do
    {order, by_key} =
      Enum.reduce(objects, {[], %{}}, fn pairs, acc ->
        pairs
        |> Enum.uniq_by(&elem(&1, 0))
        |> Enum.reduce(acc, fn {key, value}, {order, by_key} ->
          case by_key do
            %{^key => values} -> {order, Map.put(by_key, key, [value | values])}
            _new -> {[key | order], Map.put(by_key, key, [value])}
          end
        end)
      end)

    case order do
      [] ->
        :value

      _keys ->
        {kind,
         order
         |> Enum.reverse()
         |> Enum.map(&{&1, by_key |> Map.fetch!(&1) |> Enum.reverse() |> merge()})}
    end
  end

  ## The script

  defp render({:object, fields}) do
    {body, st} = obj(fields, "input", 0, new_state())

    locals =
      case Enum.reverse(st.locals) do
        [] -> ""
        lines -> Enum.map_join(lines, "", &(&1 <> "\n")) <> "\n"
      end

    @decode <> locals_block(locals) <> "local output = " <> body <> "\n" <> @return
  end

  defp render({:map, fields}) do
    {body, _st} = map_call(fields, "input", 0, new_state())
    @decode <> "\nlocal output = " <> body <> "\n" <> @return
  end

  defp render(:value), do: @default_source

  # The locals after the decode line, then a blank line before the encode.
  defp locals_block(""), do: "\n"
  defp locals_block(locals), do: locals

  defp new_state, do: %{taken: @reserved, locals: []}

  # `obj(` with one `"key", value` line per field, `)` at `indent`.
  defp obj(fields, source, indent, st) do
    pad = spaces(indent + 2)

    {lines, st} =
      Enum.map_reduce(fields, st, fn {key, shape}, st ->
        {value, st} = value(shape, read(source, key), key, indent + 2, st)
        {pad <> literal(key) <> ", " <> value, st}
      end)

    {"obj(\n" <> Enum.join(lines, ",\n") <> "\n" <> spaces(indent) <> ")", st}
  end

  defp value(:value, read, _key, _indent, st), do: {read, st}

  defp value({:object, fields}, read, key, indent, st) do
    {name, st} = fresh(key, st)
    st = %{st | locals: ["local #{name} = #{read} or {}" | st.locals]}
    obj(fields, name, indent, st)
  end

  defp value({:map, fields}, read, _key, indent, st),
    do: map_call(fields, read <> " or {}", indent, st)

  # `map(list, function(item) ... end)`, the function's locals at its top.
  defp map_call(fields, list, indent, st) do
    {item, st} = fresh("item", st)
    outer = st.locals
    {body, st} = obj(fields, item, indent + 2, %{st | locals: []})
    pad = spaces(indent + 2)
    locals = st.locals |> Enum.reverse() |> Enum.map_join("", &(pad <> &1 <> "\n"))

    text =
      "map(#{list}, function(#{item})\n" <>
        locals <> pad <> "return " <> body <> "\n" <> spaces(indent) <> "end)"

    {text, %{st | locals: outer}}
  end

  defp read(source, key) do
    if lua_name?(key), do: source <> "." <> key, else: source <> "[" <> literal(key) <> "]"
  end

  defp lua_name?(key),
    do: Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_]*\z/, key) and key not in @keywords

  # A local's name: the key made a Lua name, unique in the script.
  defp fresh(key, st) do
    base =
      key
      |> String.replace(~r/[^A-Za-z0-9_]+/, "_")
      |> String.trim("_")
      |> String.slice(0, @max_name_length)

    base =
      cond do
        base == "" -> "value"
        Regex.match?(~r/\A[0-9]/, base) -> "v_" <> base
        true -> base
      end

    name =
      [base]
      |> Stream.concat(Stream.map(Stream.iterate(2, &(&1 + 1)), &"#{base}_#{&1}"))
      |> Enum.find(&(not MapSet.member?(st.taken, &1)))

    {name, %{st | taken: MapSet.put(st.taken, name)}}
  end

  # A Lua string literal: `\`, `"` and control bytes escaped, the rest
  # (UTF-8 included) as it is.
  defp literal(key) do
    escaped = for <<byte <- key>>, into: "", do: escape(byte)
    "\"" <> escaped <> "\""
  end

  defp escape(?\\), do: "\\\\"
  defp escape(?"), do: "\\\""
  defp escape(?\n), do: "\\n"
  defp escape(?\r), do: "\\r"
  defp escape(?\t), do: "\\t"

  defp escape(byte) when byte < 0x20 or byte == 0x7F,
    do: "\\" <> String.pad_leading(Integer.to_string(byte), 3, "0")

  defp escape(byte), do: <<byte>>

  defp spaces(n), do: String.duplicate(" ", n)
end
