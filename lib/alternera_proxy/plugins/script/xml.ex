defmodule AlterneraProxy.Plugins.Script.Xml do
  @max_depth 256

  @moduledoc """
  XML for the Script plugin's `xml` helpers (`Script.Lua`): a parser that
  builds an element tree, the writer that turns one back into a string,
  and the reads the helpers do on a tree.

  ## The tree

  An element is a node of the shape `json.decode` hands Lua, so
  `Script.Lua.to_lua/3` builds its tables and `Script.Lua.from_lua/4`
  reads them back:

      %Jason.OrderedObject{values: [
        {"name", "soap:Envelope"},
        {"attrs", %Jason.OrderedObject{values: [{"xmlns:soap", "urn:x"}]}},
        {"children", [element_or_text, ...]}
      ]}

    * `name` and attribute names are as written, prefix included; there is
      no namespace resolution. A namespace declaration (`xmlns`,
      `xmlns:x`) is an ordinary attribute, and the declarations come
      first, in the order written, before the element's other attributes.
    * `children` holds the child elements and the text in document order.
      Text is a string; adjacent character data, CDATA sections and
      references included, is one string, and whitespace-only text
      between elements is kept, so a document comes back as it was.
    * Comments and processing instructions are dropped; a CDATA section is
      its text. The XML declaration and anything else outside the root
      element are not part of the tree: `decode/1` answers the root.
    * Every string is UTF-8, whatever the document's encoding was.

  ## Parsing

  `decode/1` reads the document with `:xmerl_sax_parser`, event by event,
  and builds the tree from the events. Names stay strings, so no atom is
  created, whatever the document holds; `:xmerl_scan`, which makes every
  name an atom, is not used (`AlterneraProxy.SafeXml` is the guarded way to
  it, for XPath). As in `SafeXml`, the parser is told to fetch nothing
  (`external_entities: :none`) and to allow no entity declarations
  (`:disallow_entities`), and a `DOCTYPE` is refused outright, so nothing
  is fetched and no entity is expanded. A document nested deeper than
  #{@max_depth} elements is refused, and so is one with anything but
  whitespace after its root. An error names a line, never the document's
  content.

  ## Writing

  `encode/2` writes `<name attr="value">children</name>`, an element
  without children as `<name/>`, attributes in their order, double-quoted.
  Text escapes `&`, `<`, `>` and carriage return (`&#13;`); an attribute
  value `&`, `<`, `>`, `"`, tab, line feed and carriage return
  (`&#9;`, `&#10;`, `&#13;`). Element and attribute names must be XML
  names, and text and values UTF-8 without the control characters XML
  forbids. A nil or empty child is left out, and a child that is an array
  (what `map` gives) is spliced in where it stands. With `declaration: true` the output starts with
  `<?xml version="1.0" encoding="UTF-8"?>` and a line feed.
  """

  require Logger

  alias Jason.OrderedObject

  @declaration ~s(<?xml version="1.0" encoding="UTF-8"?>\n)

  # XML 1.0 (fifth edition) NameStartChar and NameChar.
  @name_start ":A-Z_a-z\\x{C0}-\\x{D6}\\x{D8}-\\x{F6}\\x{F8}-\\x{2FF}\\x{370}-\\x{37D}" <>
                "\\x{37F}-\\x{1FFF}\\x{200C}-\\x{200D}\\x{2070}-\\x{218F}\\x{2C00}-\\x{2FEF}" <>
                "\\x{3001}-\\x{D7FF}\\x{F900}-\\x{FDCF}\\x{FDF0}-\\x{FFFD}\\x{10000}-\\x{EFFFF}"
  @name_char @name_start <> "\\-.0-9\\x{B7}\\x{300}-\\x{36F}\\x{203F}-\\x{2040}"
  @name_regex Regex.compile!("\\A[#{@name_start}][#{@name_char}]*\\z", "u")

  # Characters XML 1.0 does not allow anywhere in a document.
  @invalid_chars_regex Regex.compile!("[\\x00-\\x08\\x0B\\x0C\\x0E-\\x1F\\x{FFFE}\\x{FFFF}]", "u")

  @type element :: OrderedObject.t()

  @doc "The deepest nesting `decode/1` accepts, in elements."
  @spec max_depth() :: pos_integer()
  def max_depth, do: @max_depth

  @doc "The declaration `encode/2` writes with `declaration: true`."
  @spec declaration() :: String.t()
  def declaration, do: @declaration

  ## Parsing

  @doc """
  Parses `text` into the root element, or answers a short reason: a
  `DOCTYPE`, nesting deeper than #{@max_depth}, content after the root, or
  not well-formed (with its line). No reason quotes the document.
  """
  @spec decode(binary()) :: {:ok, element()} | {:error, String.t()}
  def decode(text) when is_binary(text) do
    options = [
      {:event_fun, &event/3},
      {:event_state, %{stack: [], depth: 0, text: [], prefixes: [], root: nil}},
      {:external_entities, :none},
      :disallow_entities
    ]

    case :xmerl_sax_parser.stream(text, options) do
      {:ok, %{root: nil}, _rest} ->
        {:error, "no root element"}

      {:ok, %{root: root}, rest} ->
        if trailing_whitespace?(rest),
          do: {:ok, root},
          else: {:error, "content after the root element"}

      {:refused, location, reason, _end_tags, _state} ->
        {:error, refused(reason, line(location))}

      {:fatal_error, location, _reason, _end_tags, _state} ->
        {:error, not_well_formed(line(location))}

      _other ->
        {:error, not_well_formed(nil)}
    end
  rescue
    error ->
      Logger.warning("[Script.Xml] the XML parser raised #{inspect(error.__struct__)}")
      {:error, not_well_formed(nil)}
  catch
    kind, _reason ->
      Logger.warning("[Script.Xml] the XML parser stopped with a #{kind}")
      {:error, not_well_formed(nil)}
  end

  # A throw of `{tag, reason}` stops the parser, which returns it as
  # `{tag, location, reason, end_tags, state}`.
  defp event({:startDTD, _name, _public_id, _system_id}, _location, _state),
    do: throw({:refused, :doctype})

  # `<!DOCTYPE r>` (no subset, no external id) has no `startDTD`.
  defp event(:endDTD, _location, _state), do: throw({:refused, :doctype})

  defp event({:startPrefixMapping, prefix, uri}, _location, state) do
    attribute = if prefix == [], do: "xmlns", else: "xmlns:" <> string(prefix)
    %{state | prefixes: [{attribute, string(uri)} | state.prefixes]}
  end

  defp event({:startElement, _uri, _local, qname, attributes}, _location, state) do
    if state.depth >= @max_depth, do: throw({:refused, :too_deep})

    state = flush(state)

    attrs =
      Enum.reverse(state.prefixes) ++
        Enum.map(attributes, fn {_uri, prefix, name, value} ->
          {qualified({prefix, name}), string(value)}
        end)

    frame = {qualified(qname), attrs, []}
    %{state | stack: [frame | state.stack], depth: state.depth + 1, prefixes: []}
  end

  defp event({:endElement, _uri, _local, _qname}, _location, state) do
    %{stack: [{name, attrs, children} | stack]} = state = flush(state)

    node = %OrderedObject{
      values: [
        {"name", name},
        {"attrs", %OrderedObject{values: attrs}},
        {"children", Enum.reverse(children)}
      ]
    }

    case stack do
      [] ->
        %{state | stack: [], depth: 0, root: node}

      [{parent, parent_attrs, siblings} | rest] ->
        %{
          state
          | stack: [{parent, parent_attrs, [node | siblings]} | rest],
            depth: state.depth - 1
        }
    end
  end

  defp event({kind, chars}, _location, %{stack: [_open | _rest]} = state)
       when kind in [:characters, :ignorableWhitespace],
       do: %{state | text: [chars | state.text]}

  defp event(_event, _location, state), do: state

  # The character data read since the last tag, as one text child of the
  # open element.
  defp flush(%{text: []} = state), do: state

  defp flush(%{text: text, stack: [{name, attrs, children} | rest]} = state) do
    case text |> Enum.reverse() |> string() do
      "" -> %{state | text: []}
      text -> %{state | text: [], stack: [{name, attrs, [text | children]} | rest]}
    end
  end

  defp qualified({[], local}), do: string(local)
  defp qualified({prefix, local}), do: string(prefix) <> ":" <> string(local)

  defp string(chars), do: :unicode.characters_to_binary(chars)

  defp trailing_whitespace?(rest) when is_binary(rest),
    do: Regex.match?(~r/\A[ \t\r\n]*\z/, rest)

  defp trailing_whitespace?(rest) when is_list(rest),
    do: rest |> to_string() |> trailing_whitespace?()

  defp line({_location, _entity, line}) when is_integer(line), do: line
  defp line(_location), do: nil

  defp refused(:doctype, _line),
    do: "a DOCTYPE is not allowed (no DTD, no entity declarations, nothing fetched)"

  defp refused(:too_deep, line),
    do: "elements nested deeper than #{@max_depth} levels#{at_line(line)}"

  defp not_well_formed(line), do: "not well-formed XML#{at_line(line)}"

  defp at_line(nil), do: ""
  defp at_line(line), do: " (line #{line})"

  ## Writing

  @doc """
  Writes `node` as XML. `{:error, reason}` when it is not an element tree
  this module can write: a missing or invalid name, an attribute value
  that is not a string or a number, a child that is not an element or a
  string, or text that is not valid XML characters.
  """
  @spec encode(term(), keyword()) :: {:ok, iodata()} | {:error, String.t()}
  def encode(node, opts \\ []) do
    xml = write(node)
    {:ok, if(Keyword.get(opts, :declaration, false), do: [@declaration, xml], else: xml)}
  catch
    {:invalid, message} -> {:error, message}
  end

  defp write(node) do
    {name, attrs, children} = parts!(node)

    open = [
      ?<,
      name
      | Enum.map(attrs, fn {key, value} -> [?\s, key, ~s(="), escape_attribute(value), ?"] end)
    ]

    case children do
      [] -> [open, "/>"]
      _ -> [open, ?>, Enum.map(children, &write_child/1), "</", name, ?>]
    end
  end

  defp write_child(text) when is_binary(text), do: escape_text(text)
  defp write_child(element), do: write(element)

  defp escape_text(text) do
    String.replace(text, ["&", "<", ">", "\r"], fn
      "&" -> "&amp;"
      "<" -> "&lt;"
      ">" -> "&gt;"
      "\r" -> "&#13;"
    end)
  end

  defp escape_attribute(value) do
    String.replace(value, ["&", "<", ">", "\"", "\t", "\n", "\r"], fn
      "&" -> "&amp;"
      "<" -> "&lt;"
      ">" -> "&gt;"
      "\"" -> "&quot;"
      "\t" -> "&#9;"
      "\n" -> "&#10;"
      "\r" -> "&#13;"
    end)
  end

  ## Reading a tree

  @doc "Whether `name` is an XML name (`Name` in XML 1.0)."
  @spec name?(term()) :: boolean()
  def name?(name) when is_binary(name),
    do: String.valid?(name) and Regex.match?(@name_regex, name)

  def name?(_name), do: false

  @doc """
  The text of `node`: a string as it is, an element's descendant text
  concatenated in document order.
  """
  @spec text(term()) :: {:ok, String.t()} | {:error, String.t()}
  def text(node) do
    {:ok, node |> collect_text() |> IO.iodata_to_binary()}
  catch
    {:invalid, message} -> {:error, message}
  end

  defp collect_text(text) when is_binary(text), do: text

  defp collect_text(node) do
    {_name, _attrs, children} = parts!(node)
    Enum.map(children, &collect_text/1)
  end

  @doc """
  The JSON-friendly form of `node`, `%{name => value}` as ordered objects:

    * an element with neither attributes nor child elements is its text
      (`""` when it has none);
    * otherwise an object: each attribute as `"@name"`, then `"#text"`
      with the element's text when it is not whitespace only, then each
      child element's name with its value, in the order the names first
      appear. A name that appears once is one value, a name that appears
      more than once an array of them, and a name in `opts[:arrays]` is
      always an array.

  Mixed content loses where the text stood among the elements: its
  pieces are concatenated into `"#text"`.
  """
  @spec totable(term(), keyword()) :: {:ok, OrderedObject.t()} | {:error, String.t()}
  def totable(node, opts \\ []) do
    arrays = opts |> Keyword.get(:arrays, []) |> MapSet.new()
    {name, _attrs, _children} = parts!(node)
    {:ok, %OrderedObject{values: [{name, table_value(node, arrays)}]}}
  catch
    {:invalid, message} -> {:error, message}
  end

  defp table_value(node, arrays) do
    {_name, attrs, children} = parts!(node)
    {elements, texts} = Enum.split_with(children, &(not is_binary(&1)))
    text = IO.iodata_to_binary(texts)

    if attrs == [] and elements == [] do
      text
    else
      text_entry = if String.trim(text) == "", do: [], else: [{"#text", text}]

      %OrderedObject{
        values:
          Enum.map(attrs, fn {key, value} -> {"@" <> key, value} end) ++
            text_entry ++ grouped(elements, arrays)
      }
    end
  end

  # The child elements by name, in the order the names first appear.
  defp grouped(elements, arrays) do
    {order, by_name} =
      Enum.reduce(elements, {[], %{}}, fn element, {order, by_name} ->
        {name, _attrs, _children} = parts!(element)
        value = table_value(element, arrays)

        case by_name do
          %{^name => values} -> {order, Map.put(by_name, name, [value | values])}
          _new -> {[name | order], Map.put(by_name, name, [value])}
        end
      end)

    order
    |> Enum.reverse()
    |> Enum.map(fn name ->
      case Enum.reverse(Map.fetch!(by_name, name)) do
        [one] -> if MapSet.member?(arrays, name), do: {name, [one]}, else: {name, one}
        many -> {name, many}
      end
    end)
  end

  # An element's name, attributes (`{name, value}`, null ones left out,
  # numbers as strings) and children (elements and strings, nulls left
  # out), checked; throws `{:invalid, message}`.
  defp parts!(%OrderedObject{values: values}) do
    name =
      case List.keyfind(values, "name", 0) do
        {"name", name} when is_binary(name) -> name
        _missing -> invalid("an element needs a name, a string")
      end

    if not name?(name), do: invalid("an element name is not a valid XML name")

    {name, values |> field("attrs") |> attributes(), values |> field("children") |> children()}
  end

  defp parts!(_node),
    do: invalid("expects an element: a table with name, attrs and children")

  defp field(values, key) do
    case List.keyfind(values, key, 0) do
      {^key, value} -> value
      nil -> nil
    end
  end

  defp attributes(nil), do: []
  defp attributes([]), do: []

  defp attributes(%OrderedObject{values: values}) do
    Enum.flat_map(values, fn
      {_key, nil} ->
        []

      {key, value} ->
        if not name?(key), do: invalid("an attribute name is not a valid XML name")
        [{key, characters(value, "an attribute value")}]
    end)
  end

  defp attributes(_attrs), do: invalid("attrs must be a table of names to values")

  defp children(nil), do: []
  defp children(%OrderedObject{values: []}), do: []

  # A nil or empty child is left out, an array child (what `map` gives) is
  # spliced in.
  defp children(children) when is_list(children) do
    Enum.flat_map(children, fn
      nil -> []
      "" -> []
      list when is_list(list) -> children(list)
      %OrderedObject{} = element -> [element]
      text -> [characters(text, "a child")]
    end)
  end

  defp children(_children), do: invalid("children must be an array of elements and strings")

  defp characters(value, what) when is_binary(value) do
    if String.valid?(value) and not Regex.match?(@invalid_chars_regex, value),
      do: value,
      else:
        invalid("#{what} holds characters XML does not allow (not UTF-8, or a control character)")
  end

  defp characters(value, _what) when is_integer(value), do: Integer.to_string(value)
  defp characters(value, _what) when is_float(value), do: :erlang.float_to_binary(value, [:short])

  defp characters(_value, "a child"),
    do: invalid("a child must be an element or a string")

  defp characters(_value, what), do: invalid("#{what} must be a string or a number")

  defp invalid(message), do: throw({:invalid, message})
end
