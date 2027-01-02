defmodule Alternera.Plugins.Script.Starter do
  @moduledoc """
  Writes a starter script for a Script step from a sample body, so there is
  something to edit. The pipeline editor (`PipelinesLive.Editor`) makes one
  from a Script step's input (the preview exchange's body as the earlier
  steps leave it, `Pipelines.Preview.step_input/4`) for a new Script step
  and for the step editor's "Generate from step input" (`starter/3`), on the step's side: a request step reads `req`, a
  response step `res` (`Script.Lua`); the examples here are a response
  step's:

    * in Stream mode, a JSON array of objects gets a record script,
      `function each(item)` returning the element rebuilt as it is: the
      step is called per element and streams (`Plugins.Script`); in Full
      body mode, the same rebuild over `map(input, …)`;
    * in Stream mode, a JSON object with exactly one array of objects in it, reached
      through object keys that are plain names (`{"customers": [...]}`,
      `{"data": {"items": [...]}}`), gets the same record script over that
      array, its `stream { from = "$.customers", as = "customers" }` line
      naming where it is and what it is sent as, and `head(h)` and
      `tail(t, stats, h)` for the keys around it: the array streams;
    * any other JSON object, and every one in Full body mode, gets a Lua chunk that decodes the body into
      `input` (`json.decode(res.body, { lazy = false })`), rebuilds it as it is into `output`,
      every key in its place and in its order, and returns
      `json.encode(output)`, with no content type: JSON in, JSON out, the
      header stays as it was (`Plugins.Script`);
    * an XML document gets a chunk that decodes it into `input`
      (`xml.decode(res.body)`), rebuilds its structure with `xml.element`
      into `output` and returns `xml.encode(output)`, the header again as
      it was (`from_xml/2`, rules below);
    * any other body that is not empty (text, a JSON scalar, bytes that
      are not UTF-8, a JSON body whose starter would be over the size a
      step takes) gets `return res.body`, which sends it on byte for byte.

  Only the shape goes into the script: key names, never values.

      {"latitude": 1, "current_units": {"time": "x"}, "items": [{"id": 1}]}

  becomes

      local obj, map = obj, map -- locals are quicker to reach than globals
      local input = json.decode(res.body, { lazy = false })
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

      return json.encode(output)

  How the body is decoded: a starter reads every object of its sample, and
  building them all at once (`lazy = false`) then takes less time than
  building each when it is read: a third less on a 9 KB order. It costs
  more on a body with a large part the script does not read, one the
  sample lacked or whose lines were deleted from the script, and that cost
  grows with the body. So a sample over 100 KiB gets a plain
  `json.decode(res.body)`, which builds only what is read.

  The first line holds the helpers the script calls in locals of its own,
  which a call reaches without the lookup among the globals: 4 % of the
  step on a 9 KB order. An object's starter has it; one that maps a root
  array does not, since such a script runs per record only while its
  function names nothing of the script's outside it (`Script.AutoStream`).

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
      is `return res.body`.

  The XML starter spells out elements the way the JSON one spells out
  keys, names only, never text or values:

      <order id="7"><customer>Ann</customer><item sku="a">1</item><item sku="b">2</item></order>

  becomes

      local input = xml.decode(res.body)
      local customer = xml.find(input, "customer")

      local output = xml.element("order", obj("id", xml.attr(input, "id")), {
        customer and xml.element("customer", nil, { xml.text(customer) }),
        map(xml.findall(input, "item"), function(item)
          return xml.element("item", obj("sku", xml.attr(item, "sku")), { xml.text(item) })
        end)
      })

      return xml.encode(output)

  The rules:

    * Attributes are `obj("name", xml.attr(element, "name"), ...)` in
      document order, namespace declarations included as written; an
      element without attributes passes `nil`.
    * An element with text and no child elements gets
      `{ xml.text(element) }`; one with neither, no children (`nil`).
    * A child element that appears once is read into a local at the top of
      its scope, `local x = xml.find(parent, "x")` (`parent and
      xml.find(...)` when the parent is such a local too), and written as
      `x and xml.element(...)`: in a body without it, it is left out (a
      nil child is), never an error. One without attributes or children
      needs no local: `xml.find(parent, "x") and xml.element("x")`.
    * Same-named siblings are `map(xml.findall(parent, "name"),
      function(item) ... end)`, over the union of their attributes and
      child names, first seen first; nested ones get `item_2`, `item_3`,
      …. `xml.encode` splices the array `map` returns into the children.
      A `map` that is an element's only child is its children.
    * An element whose children cannot be spelled out in their order
      copies them as they are (`element.children`), with a comment
      saying why: text among its elements (mixed content), a name
      repeated apart (`a, b, a`), or, across the elements one `map`
      spells, children in different orders, or text in some and elements
      in others.
    * Names are written as Lua string literals, escaped; locals are named
      after their element, made a Lua name and unique.
    * `{declaration = true}` when the body starts with an XML declaration.

  What it returns as written is `xml.encode` of the input's tree with the
  whitespace-only text dropped from every element it spells out (one with
  element children only, its same-named children side by side); a copied
  element keeps its children, whitespace included. Elements one `map`
  spells are spelled alike, so their attributes come in the union's
  order. Over the size a step takes, the XML starter is `local output =
  input`, the tree as it is.

  A JSON body whose script would be larger than a step takes
  (`Script.Settings.max_source_bytes/0`) gets `default_source/1`;
  `from_xml/2` answers `:error` for a body that is not XML; `starter/3`
  only for an empty body.

  A step without a sample starts with `default_source/1`, `return res.body`:
  the body as it is, JSON or not, byte for byte.
  """

  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugins.Script.Reads
  alias Alternera.Plugins.Script.Settings
  alias Alternera.Plugins.Script.Xml
  alias Jason.OrderedObject

  # The script reads its own side's message: `req` on a request step,
  # `res` on a response step (`Script.Lua`).
  defp base(:request), do: "req"
  defp base(:response), do: "res"

  # Every table built at once for a sample up to this size, as needed for a
  # larger one (the moduledoc's "How the body is decoded").
  @eager_max_bytes 102_400

  defp decode(side, body) do
    options = if byte_size(body) <= @eager_max_bytes, do: ", { lazy = false }", else: ""
    "local input = json.decode(#{base(side)}.body#{options})\n"
  end

  # The options spelled out, so the starter shows what can be left out
  # (`Alternera.Plugin.JsonOmit`).
  @omit_options ~s(omit_nulls = "none", omit_empty = false)

  defp return, do: "\nreturn json.encode(output, { #{@omit_options} })\n"
  defp xml_decode(side), do: "local input = xml.decode(#{base(side)}.body)\n"

  @keywords ~w(and break do else elseif end false for function goto if in local nil not or
               repeat return then true until while)

  # Names a local must not take: the keywords, the script's own globals and
  # the standard ones a user may still want after editing.
  @reserved MapSet.new(
              @keywords ++
                ~w(req res vars body input output payload content_type obj arr map merge blank omit_blank fail stream head tail each json xml string table math utf8 coroutine type pairs
                   ipairs next select tostring tonumber error assert pcall xpcall rawget
                   rawset rawequal rawlen setmetatable getmetatable unpack _G _ENV)
            )

  @max_name_length 40

  # A body that starts with an XML declaration (after a byte order mark).
  @declaration ~r/\A(\x{FEFF})?<\?xml[ \t\r\n]/u

  @doc """
  The source a Script step on `side` starts with without a sample: its
  body as it is (`return req.body` / `return res.body`).
  """
  @spec default_source(:request | :response) :: String.t()
  def default_source(side \\ :response), do: "return #{base(side)}.body\n"

  @doc """
  The starter for a step on `side` whose input is `body`, for a `mode`
  (`Script.Settings`): `{:ok, %{source, mode}}`, `:error` for an empty
  body.

    * `:full_body` (a new step's) writes a script that decodes the whole
      body and rebuilds it, a root array of objects included (`map(input,
      …)`), or the XML one (`from_xml/2`), or `default_source/1` for any
      other body.
    * `:stream` writes the Stream script for the body's array of objects
      (the body itself, or the one array of objects inside an object),
      its `stream` line saying where it is; for a body without one, a
      Stream script that returns each element as it is, saying to set
      `from`.
  """
  @spec starter(binary() | nil, :request | :response, :stream | :full_body) ::
          {:ok, %{source: String.t(), mode: :stream | :full_body}}
          | :error
  def starter(body, side \\ :response, mode \\ :full_body)

  def starter(body, side, mode)
      when is_binary(body) and body != "" and mode in [:stream, :full_body] do
    source = build(body, side, mode)

    if mode == :stream and not Reads.each?(source),
      do: {:ok, %{source: stream_template(side), mode: :stream}},
      else: {:ok, %{source: source, mode: mode}}
  end

  def starter(_body, _side, _mode), do: :error

  @doc """
  The source a step in `mode` starts with without a sample: for Full body,
  `default_source/1`; for Stream, a record script returning each element
  as it is.
  """
  @spec template(:request | :response, :stream | :full_body) :: String.t()
  def template(side, :stream), do: stream_template(side)
  def template(side, :full_body), do: default_source(side)

  defp stream_template(side) do
    "stream { from = \"$\", #{@omit_options} }\n\n" <>
      "-- Streams the array at from ($ is the body itself; $.items for one\n" <>
      "-- inside it): never held whole. each(item) gets every element as it\n" <>
      "-- arrives, decoded, and returns its replacement, encoded for you; nil\n" <>
      "-- leaves the element out. #{base(side)}.body is not available in a stream.\n" <>
      "function each(item)\n  return item\nend\n"
  end

  # The JSON starter for `mode`, else the XML one, else the body as it is.
  defp build(body, side, mode) do
    with :error <- json_starter(body, side, mode),
         :error <- from_xml(body, side) do
      default_source(side)
    end
    |> then(fn
      {:ok, source} -> source
      source -> source
    end)
  end

  # Stream finds the array of objects to stream (the body itself, or the
  # one inside an object); Full body maps a root array in the script.
  # `:error` for a body that is not a JSON object or array, or a script
  # larger than a step takes.
  defp json_starter(body, side, mode) do
    case JsonPath.decode(body) do
      {:ok, json} when is_list(json) or is_struct(json, OrderedObject) ->
        {shape, path} =
          with :stream <- mode,
               {path, list} <- records_path(json),
               {:map, _fields} = shape <- merge([list]) do
            {shape, path}
          else
            _whole_body -> {merge([json]), nil}
          end

        source =
          case {mode, shape} do
            {:full_body, {:map, fields}} -> full_array(fields, decode(side, body))
            {_mode, {:object, fields}} -> full_object(fields, decode(side, body))
            _other -> render(shape, side, path && {path, json})
          end

        if byte_size(source) <= Settings.max_source_bytes(),
          do: {:ok, source},
          else: :error

      _not_an_object_or_array ->
        :error
    end
  end

  # The one array of objects inside a root object, reached through keys
  # that are plain names: `{path, list}`, or nil when there is none or
  # more than one (the whole body is rebuilt then).
  defp records_path(%OrderedObject{} = object) do
    case object_arrays(object, []) do
      [{path, list}] -> {path, list}
      _none_or_several -> nil
    end
  end

  defp records_path(_root), do: nil

  defp object_arrays(%OrderedObject{values: pairs}, path) do
    pairs
    |> Enum.uniq_by(&elem(&1, 0))
    |> Enum.flat_map(fn {key, value} ->
      cond do
        not Regex.match?(~r/\A[A-Za-z_][A-Za-z0-9_-]*\z/, key) -> []
        is_struct(value, OrderedObject) -> object_arrays(value, path ++ [key])
        objects?(value) -> [{path ++ [key], value}]
        true -> []
      end
    end)
  end

  defp objects?([_ | _] = list), do: Enum.all?(list, &is_struct(&1, OrderedObject))
  defp objects?(_value), do: false

  @doc """
  The XML starter for `body`, or `:error` when it is not XML
  (`Script.Xml.decode/1`: a DOCTYPE, not well-formed). The script
  decodes the body into `input`, rebuilds the document's structure with
  `xml.element` into `output` and returns `xml.encode(output)` (with
  `{declaration = true}` when the body has an XML declaration), leaving
  the content type as it was. Over the size a step takes, it is the tree as it
  is: `local output = input`.
  """
  @spec from_xml(binary() | nil, :request | :response) :: {:ok, String.t()} | :error
  def from_xml(body, side \\ :response)

  def from_xml(body, side) when is_binary(body) do
    case Xml.decode(body) do
      {:ok, root} ->
        options = if Regex.match?(@declaration, body), do: ", {declaration = true}", else: ""
        source = render_xml(root, options, side)

        if byte_size(source) <= Settings.max_source_bytes(),
          do: {:ok, source},
          else: {:ok, xml_decode(side) <> "\nlocal output = input\n" <> xml_return(options)}

      {:error, _reason} ->
        :error
    end
  end

  def from_xml(_body, _side), do: :error

  defp xml_return(options),
    do: "\nreturn xml.encode(output" <> options <> ")\n"

  ## The XML shape

  # The shape of the elements one expression spells: the root, or the
  # children of one name across the elements of the parent's shape.
  # `kind` is `:empty`, `:text`, `{:elements, groups}` (each group
  # `{name, :one | :many, shape}`, in document order) or `{:copy, why}`.
  defp xml_shape(elements) do
    attrs =
      elements
      |> Enum.flat_map(&(&1 |> xml_attrs() |> Enum.map(fn {key, _} -> key end)))
      |> Enum.uniq()

    kind = elements |> Enum.map(&xml_kind/1) |> Enum.reduce(:empty, &merge_kind/2)
    %{attrs: attrs, kind: xml_groups(kind, elements)}
  end

  # One element: its children as text, as runs of same-named elements, or
  # to copy (text among the elements, or a name repeated apart).
  defp xml_kind(element) do
    {elements, texts} = element |> xml_children() |> Enum.split_with(&(not is_binary(&1)))

    cond do
      elements == [] and texts == [] ->
        :empty

      elements == [] ->
        :text

      Enum.any?(texts, &(String.trim(&1) != "")) ->
        {:copy, :mixed}

      true ->
        runs = elements |> Enum.chunk_by(&xml_name/1) |> Enum.map(&{xml_name(hd(&1)), length(&1)})
        names = Enum.map(runs, &elem(&1, 0))

        if names == Enum.uniq(names), do: {:runs, [runs]}, else: {:copy, :apart}
    end
  end

  defp merge_kind(kind, :empty), do: kind
  defp merge_kind(:empty, kind), do: kind
  defp merge_kind({:copy, _why} = copy, _kind), do: copy
  defp merge_kind(_kind, {:copy, _why} = copy), do: copy
  defp merge_kind(:text, :text), do: :text
  defp merge_kind({:runs, a}, {:runs, b}), do: {:runs, b ++ a}
  defp merge_kind(_kind, _other), do: {:copy, :text_and_elements}

  # The union of the elements' child names, first seen first; a copy when
  # an element's names do not come in that order, since the rebuild would
  # reorder its children.
  defp xml_groups({:runs, all_runs}, elements) do
    union = all_runs |> Enum.flat_map(fn runs -> Enum.map(runs, &elem(&1, 0)) end) |> Enum.uniq()
    position = union |> Enum.with_index() |> Map.new()

    in_order? =
      Enum.all?(all_runs, fn runs ->
        indexes = Enum.map(runs, &Map.fetch!(position, elem(&1, 0)))
        indexes == Enum.sort(indexes)
      end)

    if in_order? do
      many = for runs <- all_runs, {name, count} <- runs, count > 1, into: MapSet.new(), do: name

      {:elements,
       Enum.map(union, fn name ->
         children =
           Enum.flat_map(elements, fn element ->
             element |> xml_children() |> Enum.filter(&(is_map(&1) and xml_name(&1) == name))
           end)

         {name, if(MapSet.member?(many, name), do: :many, else: :one), xml_shape(children)}
       end)}
    else
      {:copy, :order}
    end
  end

  defp xml_groups(kind, _elements), do: kind

  defp xml_name(%OrderedObject{values: values}), do: values |> List.keyfind("name", 0) |> elem(1)

  defp xml_attrs(%OrderedObject{values: values}) do
    {"attrs", %OrderedObject{values: attrs}} = List.keyfind(values, "attrs", 0)
    attrs
  end

  defp xml_children(%OrderedObject{values: values}),
    do: values |> List.keyfind("children", 0) |> elem(1)

  ## The XML script

  defp render_xml(root, options, side) do
    {body, st} = xml_element(xml_name(root), xml_shape([root]), "input", 0, new_state())

    locals =
      case Enum.reverse(st.locals) do
        [] -> ""
        lines -> Enum.map_join(lines, "", &(&1 <> "\n")) <> "\n"
      end

    xml_decode(side) <>
      locals_block(locals) <> "local output = " <> body <> "\n" <> xml_return(options)
  end

  # `xml.element(name, attrs, children)` for the element in the variable
  # `source`, which is not nil here.
  defp xml_element(name, shape, source, indent, st) do
    attrs = xml_attrs_expression(shape.attrs, source, indent)
    {children, st} = xml_children_expression(shape.kind, name, source, indent, st)
    {"xml.element(" <> literal(name) <> ", " <> attrs <> ", " <> children <> ")", st}
  end

  defp xml_attrs_expression([], _source, _indent), do: "nil"

  defp xml_attrs_expression([key], source, _indent),
    do: "obj(" <> attr_read(key, source) <> ")"

  defp xml_attrs_expression(keys, source, indent) do
    pad = spaces(indent + 2)

    "obj(\n" <>
      Enum.map_join(keys, ",\n", &(pad <> attr_read(&1, source))) <> "\n" <> spaces(indent) <> ")"
  end

  defp attr_read(key, source),
    do: literal(key) <> ", xml.attr(" <> source <> ", " <> literal(key) <> ")"

  defp xml_children_expression(:empty, _name, _source, _indent, st), do: {"nil", st}

  defp xml_children_expression(:text, _name, source, _indent, st),
    do: {"{ xml.text(#{source}) }", st}

  defp xml_children_expression({:copy, why}, name, source, _indent, st) do
    comment =
      "-- <#{comment_name(name)}>: #{copy_reason(why)}, its children are copied as they are"

    {source <> ".children", %{st | locals: [comment | st.locals]}}
  end

  # One `map` alone is the children; anything else is a table of the
  # children, a `map`'s elements spliced in where it stands.
  defp xml_children_expression({:elements, [{name, :many, shape}]}, _parent, source, indent, st),
    do: xml_map(name, shape, source, indent, st)

  defp xml_children_expression({:elements, groups}, _name, source, indent, st) do
    pad = spaces(indent + 2)

    {lines, st} =
      Enum.map_reduce(groups, st, fn {name, count, shape}, st ->
        {expression, st} = xml_child(name, count, shape, source, indent + 2, st)
        {pad <> expression, st}
      end)

    {"{\n" <> Enum.join(lines, ",\n") <> "\n" <> spaces(indent) <> "}", st}
  end

  defp xml_child(name, :many, shape, source, indent, st),
    do: xml_map(name, shape, source, indent, st)

  # An element without attributes or children needs no local.
  defp xml_child(name, :one, %{attrs: [], kind: :empty}, source, _indent, st),
    do: {"xml.find(#{source}, #{literal(name)}) and xml.element(#{literal(name)})", st}

  # A child read once into a local at the top of the scope; it may be
  # missing from another body, so the local may be nil, and so may the
  # ones read from it, and the element is written only when it is there.
  defp xml_child(name, :one, shape, source, indent, st) do
    {local, st} = fresh(name, st)
    find = "xml.find(#{source}, #{literal(name)})"
    read = if MapSet.member?(st.optional, source), do: "#{source} and #{find}", else: find

    st = %{
      st
      | locals: ["local #{local} = #{read}" | st.locals],
        optional: MapSet.put(st.optional, local)
    }

    {element, st} = xml_element(name, shape, local, indent, st)
    {local <> " and " <> element, st}
  end

  # `map(xml.findall(source, name), function(item) ... end)`, the
  # function's locals at its top.
  defp xml_map(name, shape, source, indent, st) do
    {item, st} = fresh("item", st)
    outer = st.locals
    {element, st} = xml_element(name, shape, item, indent + 2, %{st | locals: []})
    pad = spaces(indent + 2)
    locals = st.locals |> Enum.reverse() |> Enum.map_join("", &(pad <> &1 <> "\n"))

    text =
      "map(xml.findall(#{source}, #{literal(name)}), function(#{item})\n" <>
        locals <> pad <> "return " <> element <> "\n" <> spaces(indent) <> "end)"

    {text, %{st | locals: outer}}
  end

  defp copy_reason(:mixed), do: "text among the elements"
  defp copy_reason(:apart), do: "a name repeated apart"
  defp copy_reason(:text_and_elements), do: "text in some, elements in others"
  defp copy_reason(:order), do: "the children's order differs between the elements"

  # An XML name holds no line break; shortened, it stays one comment line.
  defp comment_name(name) do
    if String.length(name) > @max_name_length,
      do: String.slice(name, 0, @max_name_length) <> "...",
      else: name
  end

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

  # The union of the objects' keys, each with the shape of its values; the
  # first value of a key an object has twice. A key the first objects lack
  # goes before the next key after it in its own object that is already
  # placed, and last when there is none: `[name, status]` then `[name,
  # host, status]` is name, host, status; `[id, x]` then `[id, y]` is id,
  # x, y. Each object costs its own keys, plus one pass over the order
  # when it brings a new one.
  defp fields(objects, kind) do
    {order, by_key} =
      Enum.reduce(objects, {[], %{}}, fn pairs, {order, by_key} ->
        pairs = Enum.uniq_by(pairs, &elem(&1, 0))
        new = new_keys(pairs, by_key)

        by_key =
          Enum.reduce(pairs, by_key, fn {key, value}, acc ->
            Map.update(acc, key, [value], &[value | &1])
          end)

        {place(order, new), by_key}
      end)

    case order do
      [] ->
        :value

      _keys ->
        {kind, Enum.map(order, &{&1, by_key |> Map.fetch!(&1) |> Enum.reverse() |> merge()})}
    end
  end

  # The object's keys not yet placed, in its order, each with the next
  # placed key after it in the object (nil for none): one pass from the end.
  defp new_keys(pairs, by_key) do
    pairs
    |> Enum.reverse()
    |> Enum.reduce({[], nil}, fn {key, _value}, {new, next} ->
      if Map.has_key?(by_key, key), do: {new, key}, else: {[{key, next} | new], next}
    end)
    |> elem(0)
  end

  # Each new key just before its next placed key, or last without one.
  defp place(order, []), do: order

  defp place(order, new) do
    before = Enum.group_by(new, &elem(&1, 1), &elem(&1, 0))
    Enum.flat_map(order, &(Map.get(before, &1, []) ++ [&1])) ++ Map.get(before, nil, [])
  end

  ## The script

  # A root array of objects in a Full body script: decoded whole and
  # mapped.
  defp full_array(fields, decode) do
    {text, st} = map_call(fields, "input", 0, new_state())
    locals = st.locals |> Enum.reverse() |> Enum.map_join("", &(&1 <> "\n"))
    decode <> locals_block(locals) <> "local output = " <> text <> "\n" <> return()
  end

  defp full_object(fields, decode) do
    {body, st} = obj(fields, "input", 0, new_state())

    locals =
      case Enum.reverse(st.locals) do
        [] -> ""
        lines -> Enum.map_join(lines, "", &(&1 <> "\n")) <> "\n"
      end

    helpers(body) <>
      decode <> locals_block(locals) <> "local output = " <> body <> "\n" <> return()
  end

  # The helpers the script calls, as locals of its own: a global is looked
  # up among some forty names at every call, a local is at hand. On a 9 KB
  # order that is 4 % of the step. Only this script gets the line: one
  # that maps a root array runs per record when its function names
  # nothing of the script's outside it (`Script.AutoStream`), and a local
  # `obj` would be just that.
  #
  # `map(` is looked for in the script's text, so a key of the sample
  # that holds those characters names `map` too: a local nobody calls.
  defp helpers(body) do
    names = if String.contains?(body, "map("), do: "obj, map", else: "obj"
    "local #{names} = #{names} -- locals are quicker to reach than globals\n"
  end

  # A root array of objects: a record script (`each`), called per element
  # as the array arrives, so the step streams (`Plugins.Script`).
  defp render({:map, _fields} = shape, side), do: records_script(shape, side)

  defp render(:value, side), do: default_source(side)

  # With a path: the Stream script over the array there, with
  # `head` and `tail` rebuilding the keys around it when there are any.
  defp render(shape, side, nil), do: render(shape, side)

  defp render({:map, _fields} = shape, side, {path, root}) do
    dotted = Enum.join(path, ".")
    head_fn = hook("head", "h", "", around(root, path, :head), path)
    tail_fn = tail_hook(around(root, path, :tail), path)

    hooks =
      [head_fn, each_function(shape), tail_fn]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join("\n")

    "stream { from = \"$.#{dotted}\", as = #{literal(List.last(path))}, #{@omit_options} }\n\n" <>
      "-- Streams the array at from, sent under the name in as (\"$\" sends\n" <>
      "-- the array alone): never held whole.\n" <>
      "--   head(h)             keys before the array, once\n" <>
      "--   each(item)          every element, as it arrives\n" <>
      "--   tail(t, stats, h)   keys after the array, once\n" <>
      "-- Each gets its part decoded and returns its replacement, encoded for\n" <>
      "-- you; nil leaves the part out, and so does leaving out head or tail.\n" <>
      "-- head/tail rely on the upstream keeping its field order.\n" <>
      "-- #{base(side)}.body is not available in a stream: use h, item and t.\n" <>
      hooks
  end

  defp records_script(shape, side) do
    "stream { from = \"$\", #{@omit_options} }\n\n" <>
      "-- Streams the body, a JSON array: never held whole. each(item) gets\n" <>
      "-- every element as it arrives, decoded, and returns its replacement,\n" <>
      "-- encoded for you; nil leaves the element out. #{base(side)}.body is\n" <>
      "-- not available in a stream.\n" <>
      each_function(shape)
  end

  defp each_function({:map, fields}) do
    {item, st} = fresh("item", new_state())
    {body, st} = obj(fields, item, 2, st)
    "function each(#{item})\n" <> function_locals(st) <> "  return " <> body <> "\nend\n"
  end

  # `head(h)` returning the keys it got as they are,
  # nothing when there are none on that side.
  defp hook(name, arg, extra, object, path) do
    case keys?(object, path) && merge([object]) do
      {:object, fields} ->
        {arg, st} = fresh(arg, new_state())
        {body, st} = obj(fields, arg, 2, st)

        "function #{name}(#{arg}#{extra})\n" <>
          function_locals(st) <> "  return " <> body <> "\nend\n"

      _no_keys ->
        ""
    end
  end

  # `tail(t, stats, h)`, always, so what it can take is in view: `outer`,
  # `merge(h, t)`, every key outside the array, and the keys after it read
  # from there and returned as they are, or nil (left out) when the sample
  # has none. The comment names its three arguments.
  defp tail_hook(object, path) do
    head =
      "function tail(t, stats, h)\n" <>
        "  -- t: the keys after the array; stats.records, stats.dropped: what\n" <>
        "  -- each did; h: the keys before the array, as head(h) got them.\n" <>
        "  local outer = merge(h, t) -- every key outside the array\n"

    case keys?(object, path) && merge([object]) do
      {:object, fields} ->
        {outer, st} = fresh("outer", new_state())
        {body, st} = obj(fields, outer, 2, st)
        head <> "\n" <> function_locals(st) <> "  return " <> body <> "\nend\n"

      _no_keys ->
        head <> "  return nil -- nil: the keys after the array are left out\nend\n"
    end
  end

  defp function_locals(st) do
    case Enum.reverse(st.locals) do
      [] -> ""
      lines -> Enum.map_join(lines, "", &("  " <> &1 <> "\n")) <> "\n"
    end
  end

  # Whether there is a key on this side other than the objects on the way.
  defp keys?(%OrderedObject{values: pairs}, [key | rest]) do
    Enum.any?(pairs, fn
      {^key, inner} -> rest != [] and keys?(inner, rest)
      _other -> true
    end)
  end

  # The keys of the sample around the array at `path`, as `head` and
  # `after` get them (`JsonPathSeek.head_object/2`, `tail_object/2`):
  # each object on the way with the keys on that side of the path's key.
  defp around(%OrderedObject{values: pairs} = object, [key | rest], side) do
    {head_pairs, [{^key, value} | tail_pairs]} =
      Enum.split_while(pairs, fn {k, _v} -> k != key end)

    tail_pairs = Enum.reject(tail_pairs, fn {k, _v} -> k == key end)
    inner = if rest == [], do: [], else: [{key, around(value, rest, side)}]

    values =
      case side do
        :head -> head_pairs ++ inner
        :tail -> inner ++ tail_pairs
      end

    %{object | values: values}
  end

  # The locals after the decode line, then a blank line before the encode.
  defp locals_block(""), do: "\n"
  defp locals_block(locals), do: locals

  defp new_state, do: %{taken: @reserved, locals: [], optional: MapSet.new()}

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
