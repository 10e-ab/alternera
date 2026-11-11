defmodule AlterneraProxy.Plugins.ScriptXmlTest do
  @moduledoc """
  XML in the Script plugin: `Script.Xml` (the SAX-built element tree, the
  DOCTYPE refusal, the depth cap, errors without the document's content,
  no atoms, the writer's escaping and name checks, the round trip and its
  normalisations, `totable`) and the Lua `xml` helpers on top of it,
  run through the plugin.
  """
  use ExUnit.Case, async: true

  # A failing step logs a warning.
  @moduletag :capture_log

  alias AlterneraProxy.Plugins.Script.Xml
  alias AlterneraProxy.ScriptStep
  alias Jason.OrderedObject

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "xml",
    step: 1,
    phase: :response_body
  }

  defp run(source, body, limits \\ []) do
    assert {:ok, opts} =
             ScriptStep.init(%{
               "direction" => "response",
               "language" => "lua",
               "source" => source
             })

    ScriptStep.run(body, opts, @context, limits)
  end

  # The new body; one `json.encode` or `xml.encode` made also sets its
  # content type, which these tests do not look at.
  defp result(source, body) do
    case run(source, body) do
      {:ok, out, _meta} -> out
      {:ok, out, _meta, %{content_type: _}} -> out
      other -> flunk("expected a new body, got #{inspect(other)}")
    end
  end

  defp error(source, body) do
    assert {:error, :script_error, "" <> message} = run(source, body)
    message
  end

  defp decode!(text) do
    assert {:ok, root} = Xml.decode(text)
    root
  end

  defp encode!(node, opts \\ []) do
    assert {:ok, iodata} = Xml.encode(node, opts)
    IO.iodata_to_binary(iodata)
  end

  defp el(name, attrs \\ [], children \\ []),
    do: %OrderedObject{
      values: [
        {"name", name},
        {"attrs", %OrderedObject{values: attrs}},
        {"children", children}
      ]
    }

  describe "decode: the tree" do
    test "names, attributes in order, children and text in document order" do
      assert decode!(~s(<order id="7" b="2" a="1"><item>x</item>tail<total/></order>)) ==
               el("order", [{"id", "7"}, {"b", "2"}, {"a", "1"}], [
                 el("item", [], ["x"]),
                 "tail",
                 el("total")
               ])
    end

    test "whitespace between elements is kept, so the document comes back as it was" do
      text = "<a>\n  <b>1</b>\n  <c/>\n</a>"
      assert decode!(text) == el("a", [], ["\n  ", el("b", [], ["1"]), "\n  ", el("c"), "\n"])
      assert encode!(decode!(text)) == text
    end

    test "names as written, namespace declarations as attributes, first" do
      text =
        ~s(<soap:Envelope a="1" xmlns:soap="urn:s" xmlns="urn:d"><soap:Body/></soap:Envelope>)

      assert decode!(text) ==
               el(
                 "soap:Envelope",
                 [{"xmlns:soap", "urn:s"}, {"xmlns", "urn:d"}, {"a", "1"}],
                 [el("soap:Body")]
               )
    end

    test "CDATA, references and comments: one text, comments and PIs dropped" do
      assert decode!(~s(<a>x &amp; <![CDATA[<y>]]><!-- c --><?pi d?>z&#65;</a>)) ==
               el("a", [], ["x & <y>zA"])

      assert decode!("<a><![CDATA[]]></a>") == el("a")
    end

    test "the declaration and what surrounds the root are not in the tree" do
      assert decode!(~s(<?xml version="1.0"?>\n<!-- c -->\n<a/>\n<!-- d -->\n)) == el("a")
    end

    test "another encoding comes out as UTF-8" do
      latin1 = ~s(<?xml version="1.0" encoding="ISO-8859-1"?><a>) <> <<0xE5>> <> "</a>"
      assert decode!(latin1) == el("a", [], ["å"])
    end

    test "creates no atoms, whatever names the document holds" do
      names = for i <- 1..500, do: "n#{System.unique_integer([:positive])}_#{i}"

      text =
        "<root>" <>
          Enum.map_join(names, "", &~s(<#{&1} #{&1}_attr="v" xmlns:#{&1}_p="urn:#{&1}"/>)) <>
          "</root>"

      assert {:ok, _root} = Xml.decode(text)

      # The node-wide atom count moves with every async test; the names
      # are unique, so none of them may exist as an atom.
      for name <- names,
          atom <- [name, name <> "_attr", name <> "_p", "xmlns:" <> name <> "_p", "urn:" <> name] do
        assert_raise ArgumentError, fn -> String.to_existing_atom(atom) end
      end
    end
  end

  describe "decode: refusals" do
    test "a DOCTYPE is refused: entities are never expanded" do
      laughs = """
      <?xml version="1.0"?>
      <!DOCTYPE lolz [
        <!ENTITY lol "lol">
        <!ENTITY lol2 "&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;&lol;">
        <!ENTITY lol3 "&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;&lol2;">
      ]>
      <lolz>&lol3;</lolz>
      """

      assert {:error, "a DOCTYPE is not allowed" <> _rest} = Xml.decode(laughs)
      assert {:error, "a DOCTYPE" <> _rest} = Xml.decode("<!DOCTYPE a><a/>")
    end

    test "an external entity is refused, and nothing is fetched" do
      path = Path.join(System.tmp_dir!(), "script_xml_#{System.unique_integer([:positive])}")
      File.write!(path, "<!ENTITY secret \"from disk\">")
      on_exit(fn -> File.rm(path) end)

      for text <- [
            ~s(<!DOCTYPE a SYSTEM "file://#{path}"><a/>),
            ~s(<!DOCTYPE a [<!ENTITY e SYSTEM "file://#{path}">]><a>&e;</a>),
            ~s(<!DOCTYPE a [<!ENTITY e SYSTEM "http://127.0.0.1:1/x">]><a>&e;</a>)
          ] do
        assert {:error, "a DOCTYPE is not allowed" <> _rest} = Xml.decode(text)
      end
    end

    test "malformed: a line, never the document's content" do
      assert {:error, message} = Xml.decode("<a>\n<secretname>topsecret</a>")
      assert message == "not well-formed XML (line 2)"
      refute message =~ "secret"

      assert {:error, "not well-formed XML" <> _rest} = Xml.decode("<a>&undeclared;</a>")
      assert {:error, "not well-formed XML" <> _rest} = Xml.decode("not xml at all")
      assert {:error, "not well-formed XML" <> _rest} = Xml.decode("")
      assert {:error, "not well-formed XML" <> _rest} = Xml.decode(~s(<a b="1" b="2"/>))
      assert {:error, "content after the root element"} = Xml.decode("<a/>tail")
      assert {:error, "content after the root element"} = Xml.decode("<a/><b/>")
    end

    test "nesting is capped" do
      depth = Xml.max_depth()
      ok = String.duplicate("<a>", depth) <> String.duplicate("</a>", depth)
      assert {:ok, _root} = Xml.decode(ok)

      deep = String.duplicate("<a>", 100_000) <> String.duplicate("</a>", 100_000)

      assert {:error, "elements nested deeper than 256 levels (line 1)"} = Xml.decode(deep)
    end
  end

  describe "encode" do
    test "escapes text and attribute values" do
      node = el("a", [{"v", ~s(<&>"'\t\n\r)}], [~s(<&>"'\r\n)])

      assert encode!(node) ==
               ~s(<a v="&lt;&amp;&gt;&quot;'&#9;&#10;&#13;">&lt;&amp;&gt;"'&#13;\n</a>)

      # And what it wrote reads back as the same tree.
      assert decode!(encode!(node)) == node
    end

    test "an empty element is <a/>; numbers are written as text; nil attributes and children are left out" do
      node = %OrderedObject{
        values: [
          {"name", "a"},
          {"attrs", %OrderedObject{values: [{"n", 1}, {"f", 1.5}, {"gone", nil}]}},
          {"children", [2, nil, el("b")]}
        ]
      }

      assert encode!(node) == ~s(<a n="1" f="1.5">2<b/></a>)
      assert encode!(%OrderedObject{values: [{"name", "a"}]}) == "<a/>"
    end

    test "the declaration on request" do
      assert encode!(el("a"), declaration: true) ==
               ~s(<?xml version="1.0" encoding="UTF-8"?>\n<a/>)
    end

    test "refuses names that are not XML names, text XML cannot hold, and other shapes" do
      assert {:error, "an element name is not a valid XML name"} = Xml.encode(el("1a"))
      assert {:error, "an element name is not a valid XML name"} = Xml.encode(el("a b"))

      assert {:error, "an element needs a name, a string"} =
               Xml.encode(%OrderedObject{values: []})

      assert {:error, "an attribute name is not a valid XML name"} =
               Xml.encode(el("a", [{"x=y", "1"}]))

      assert {:error, "a child holds characters XML does not allow" <> _rest} =
               Xml.encode(el("a", [], ["\x01"]))

      assert {:error, "an attribute value holds characters" <> _rest} =
               Xml.encode(el("a", [{"v", <<0xFF>>}]))

      assert {:error, "an attribute value must be a string or a number"} =
               Xml.encode(el("a", [{"v", true}]))

      assert {:error, "a child must be an element or a string"} = Xml.encode(el("a", [], [true]))
      assert {:error, "expects an element" <> _rest} = Xml.encode("text")
      assert Xml.name?("soap:Envelope") and Xml.name?("_a-b.c") and Xml.name?("é")
    end

    test "the round trip is exact for documents in the writer's form" do
      for text <- [
            "<a/>",
            ~s(<a x="1" y="&amp;&lt;&gt;&quot;"><b>t &amp; &lt;u&gt;</b>  <c/>\n</a>),
            ~s(<soap:Envelope xmlns:soap="urn:s"><soap:Body><m:op xmlns:m="urn:m">1</m:op></soap:Body></soap:Envelope>),
            "<a>déjà vu &#13; \u{1F600}</a>"
          ] do
        assert encode!(decode!(text)) == text
      end
    end

    test "the normalisations" do
      for {text, written} <- [
            {~s(<?xml version="1.0"?><a/>), "<a/>"},
            {"<a></a>", "<a/>"},
            {"<a x='1'/>", ~s(<a x="1"/>)},
            {"<a ><b /></a >", "<a><b/></a>"},
            {"<a><!-- c --><?pi?></a>", "<a/>"},
            {"<a><![CDATA[<b>]]></a>", "<a>&lt;b&gt;</a>"},
            {"<a>x > y</a>", "<a>x &gt; y</a>"},
            {"<a>&#65;&#x42;</a>", "<a>AB</a>"},
            {"<a>\r\n</a>", "<a>\n</a>"},
            {~s(<a v="1\n2"/>), ~s(<a v="1 2"/>)},
            {~s(<a b="1" xmlns="urn:d"/>), ~s(<a xmlns="urn:d" b="1"/>)},
            {"<a/>\n", "<a/>"}
          ] do
        assert encode!(decode!(text)) == written, "#{inspect(text)}"
      end
    end
  end

  describe "totable" do
    defp totable!(text, opts \\ []) do
      assert {:ok, json} = text |> decode!() |> Xml.totable(opts)
      Jason.encode!(json)
    end

    test "attributes, text-only elements, repeated names as arrays, order kept" do
      text = """
      <order id="7">
        <item sku="a">2</item>
        <note>hi</note>
        <item sku="b">3</item>
        <empty/>
      </order>
      """

      assert totable!(text) ==
               ~s({"order":{"@id":"7","item":[{"@sku":"a","#text":"2"},{"@sku":"b","#text":"3"}],) <>
                 ~s("note":"hi","empty":""}})
    end

    test "one child is a value, arrays forces an array" do
      assert totable!("<r><item>1</item></r>") == ~s({"r":{"item":"1"}})
      assert totable!("<r><item>1</item></r>", arrays: ["item"]) == ~s({"r":{"item":["1"]}})
      assert totable!("<r>x</r>") == ~s({"r":"x"})
    end

    test "mixed content puts its text under #text" do
      assert totable!("<p>Hello <b>you</b> there</p>") ==
               ~s({"p":{"#text":"Hello  there","b":"you"}})
    end
  end

  describe "the Lua helpers" do
    @order ~s(<order id="7"><item sku="a">2</item><item sku="b">3</item><total>5</total></order>)

    test "xml.decode gives the tree, json.encode shows its shape" do
      assert result("return json.encode(xml.decode(res.body))", "<a x=\"1\">t<b/></a>") ==
               ~s({"name":"a","attrs":{"x":"1"},"children":["t",{"name":"b","attrs":{},"children":[]}]})
    end

    test "xml.decode of a non-XML body is a Lua error without the body" do
      message = error("return xml.encode(xml.decode(res.body))", "<a><secret></a>")
      assert message == "line 1: xml.decode: not well-formed XML (line 1)"

      assert error("return xml.decode(res.body)", "<!DOCTYPE a><a/>") =~
               "xml.decode: a DOCTYPE is not allowed"

      assert error("return xml.decode(1)", "x") =~ "xml.decode: expects a string"
    end

    test "decode then encode gives the body back" do
      assert result("return xml.encode(xml.decode(res.body))", @order) == @order

      assert result("return xml.encode(xml.decode(res.body), {declaration = true})", "<a/>") ==
               ~s(<?xml version="1.0" encoding="UTF-8"?>\n<a/>)
    end

    test "find, findall, text and attr" do
      source = """
      local input = xml.decode(res.body)
      local first = xml.find(input, "item")
      local skus = map(xml.findall(input, "item"), function(item) return xml.attr(item, "sku") end)
      return json.encode(obj(
        "first", xml.text(first),
        "skus", skus,
        "total", xml.text(xml.find(input, "total")),
        "any", #xml.findall(input, "*"),
        "missing", xml.find(input, "item/nothing"),
        "no_attr", xml.attr(input, "nothing"),
        "id", xml.attr(input, "id"),
        "all", xml.text(input),
        "string", xml.text("as is")
      ))
      """

      assert result(source, @order) ==
               ~s({"first":"2","skus":["a","b"],"total":"5","any":3,"missing":null,) <>
                 ~s("no_attr":null,"id":"7","all":"235","string":"as is"})
    end

    test "find follows a path of child names, * for any" do
      body = "<r><a><b><c>1</c></b></a><a><x><c>2</c></x></a></r>"

      source = """
      local input = xml.decode(res.body)
      return json.encode(arr(
        xml.text(xml.find(input, "a/b/c")),
        #xml.findall(input, "a/*/c"),
        xml.text(xml.findall(input, "a/*/c")[2])
      ))
      """

      assert result(source, body) == ~s(["1",2,"2"])
      assert error(~s{return xml.find(xml.decode(res.body), "a//b")}, body) =~ "empty step"
    end

    test "edit an attribute, add an element, drop one" do
      source = """
      local input = xml.decode(res.body)
      input.attrs.id = "8"
      input.attrs.status = "paid"
      local total = xml.find(input, "total")
      total.children = { "6" }
      table.insert(input.children, xml.element("note", obj("lang", "en"), { "thanks" }))
      table.remove(input.children, 1)
      return xml.encode(input)
      """

      assert result(source, @order) ==
               ~s(<order id="8" status="paid"><item sku="b">3</item><total>6</total>) <>
                 ~s(<note lang="en">thanks</note></order>)
    end

    test "xml.element checks its name; plain tables are elements too" do
      assert result(~s{return xml.encode(xml.element("a"))}, "") == "<a/>"

      assert result(
               ~s|return xml.encode({ name = "a", children = { "x", { name = "b" } } })|,
               ""
             ) == "<a>x<b/></a>"

      assert error(~s{return xml.element("1a")}, "") =~
               "xml.element: the name is not a valid XML name"

      assert error(~s|return xml.encode({ name = "a b" })|, "") =~
               "xml.encode: an element name is not a valid XML name"

      assert error(~s|return xml.encode(xml.element("a", nil, { true }))|, "") =~
               "xml.encode: a child must be an element or a string"
    end

    test "xml.element children: nil and empty strings left out, a map spliced in" do
      source = """
      local input = xml.decode(res.body)
      return xml.encode(xml.element("out", nil, {
        nil,
        "",
        map(xml.findall(input, "i"), function(i) return xml.element("j", nil, { xml.text(i) }) end),
        xml.find(input, "missing") and xml.element("missing"),
        "end"
      }))
      """

      assert result(source, "<r><i>1</i><i>2</i></r>") == "<out><j>1</j><j>2</j>end</out>"
      assert encode!(el("a", [], [["x", [el("b")]], nil, ""])) == "<a>x<b/></a>"
    end

    test "xml.totable to JSON keeps document order" do
      source = ~s{return json.encode(xml.totable(xml.decode(res.body))), "application/json"}

      assert {:ok, out, _summary, %{content_type: "application/json"}} = run(source, @order)

      assert out ==
               ~s({"order":{"@id":"7","item":[{"@sku":"a","#text":"2"},{"@sku":"b","#text":"3"}],"total":"5"}})

      assert result(
               ~s|return json.encode(xml.totable(xml.decode(res.body), {arrays = {"b"}}))|,
               "<a><b>1</b></a>"
             ) == ~s({"a":{"b":["1"]}})
    end

    test "xml.encode counts against the string cap" do
      body = "<a>" <> String.duplicate("x", 13_000) <> "</a>"

      source = """
      local node = xml.decode(res.body)
      for i = 1, 8 do node = xml.element("w", nil, { node, node }) end
      return xml.encode(node)
      """

      # 13 KB of text 256 times over a 2 MiB cap: the cap stops it before
      # the string is built.
      assert {:error, :script_error, "" <> message} =
               run(source, body, max_heap_words: 1024 * 1024)

      assert message =~ "xml.encode: the tree holds over 2097152 bytes of text"
    end
  end
end
