defmodule Alternera.Plugins.ScriptStarterTest do
  @moduledoc """
  `Script.Starter`: the starter script written from a sample JSON body
  (decode the body into `input`, rebuild it into `output`, return
  `json.encode(output)`, no content type),
  its rules (dot or bracket reads, locals for nested objects, `map` over
  arrays of objects, values read as they are) and, for each shape, that the
  script run through the plugin gives the sample back unchanged, key order
  included; the XML starter (`xml.decode`, the structure spelled out with
  `xml.element`, `xml.encode`) and its round trip to the normalised
  document; and `starter/3` for any other body that is not empty, `return
  res.body`, and the default source, `return res.body`.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugins.Script.Settings
  alias Alternera.Plugins.Script.Starter
  alias Alternera.Plugins.Script.Xml
  alias Alternera.ScriptStep
  alias Jason.OrderedObject

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "starter",
    step: 1,
    phase: :response_body
  }

  # A starter returns what its input was, so the content type stays: the
  # result is the body alone.
  @json_context Map.put(@context, :content_type, "application/json")
  @xml_context Map.put(@context, :content_type, "application/xml")

  # The starter for `body` in the mode it reads best in: Stream for a
  # root array of objects (a record script), Full body otherwise.
  defp starter!(body) do
    mode =
      case JsonPath.decode(body) do
        {:ok, [_ | _] = list} ->
          if Enum.all?(list, &is_struct(&1, OrderedObject)), do: :stream, else: :full_body

        _other ->
          :full_body
      end

    assert {:ok, %{source: source}} = Starter.starter(body, :response, mode)
    source
  end

  defp source(body, mode \\ :full_body) do
    case Starter.starter(body, :response, mode) do
      {:ok, %{source: source}} -> {:ok, source}
      :error -> :error
    end
  end

  # Runs the starter for `body` on `body` and checks the result is the body
  # as the plugin writes it: the same keys, in the same order.
  defp assert_round_trip(body) do
    source = starter!(body)

    assert {:ok, opts} =
             ScriptStep.init(%{
               "direction" => "response",
               "language" => "lua",
               "source" => source
             })

    assert {:ok, out, _meta} = ScriptStep.run(body, opts, @json_context)
    {:ok, json} = JsonPath.decode(body)
    assert out == Jason.encode!(json)
    source
  end

  test "the example: scalars, a nested object and an array of objects" do
    body =
      ~s({"latitude": 1.5, "current_units": {"time": "x"}, "items": [{"id": 1, "name": "a"}]})

    assert starter!(body) == """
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
                 "id", item.id,
                 "name", item.name
               )
             end)
           )

           return json.encode(output, { omit_nulls = "none", omit_empty = false })
           """

    assert_round_trip(body)
  end

  test "a sample over 100 KiB is decoded as it is read, a smaller one at once" do
    eager = "local input = json.decode(res.body, { lazy = false })\n"
    plain = "local input = json.decode(res.body)\n"
    # An object's starter holds its helpers in locals first; an array's,
    # which runs per record, does not.
    helpers = "local obj = obj -- locals are quicker to reach than globals\n"

    for {open, close, first} <- [{~s({"a": "), ~s("}), helpers}, {~s([{"a": "), ~s("}]), ""}] do
      fill = 102_400 - byte_size(open <> close)
      eager = first <> eager
      plain = first <> plain
      assert {:ok, ^eager <> _rest} = source(open <> String.duplicate("x", fill) <> close)
      assert {:ok, ^plain <> _rest} = source(open <> String.duplicate("x", fill + 1) <> close)
    end
  end

  test "a Full body starter for an array of objects still runs per record" do
    body = ~s([{"id": 1, "m": {"k": 1}}, {"id": 2, "m": {"k": 2}}])
    assert {:ok, source} = source(body)
    assert source =~ "{ lazy = false }"

    assert {:ok, %{auto_stream: %{source: _per_record}} = opts} =
             ScriptStep.init(%{
               "direction" => "response",
               "language" => "lua",
               "source" => source
             })

    assert {:ok, ~s([{"id":1,"m":{"k":1}},{"id":2,"m":{"k":2}}]), _meta} =
             ScriptStep.run(body, opts, @json_context)
  end

  test "a part nested deeper than json.encode takes goes through as it came" do
    source = starter!(~s({"a": {"b": 1}}))
    assert source =~ "{ lazy = false }"

    assert {:ok, opts} =
             ScriptStep.init(%{
               "direction" => "response",
               "language" => "lua",
               "source" => source
             })

    for depth <- [200, 255, 256, 511, 600, 5_000] do
      body = ~s({"a":{"b":#{String.duplicate("[", depth)}#{String.duplicate("]", depth)}}})
      assert {:ok, ^body, _summary} = ScriptStep.run(body, opts, @json_context)
    end
  end

  test "a flat object keeps its key order" do
    source = assert_round_trip(~s({"z": 1, "a": "two", "m": null, "b": true, "f": 2.25}))
    assert source =~ ~s("z", input.z,\n  "a", input.a)
  end

  test "deep nesting reads each object once into a local, parents first" do
    body = ~s({"a": {"b": {"c": {"d": 1}}, "e": [1, 2]}, "f": {}})
    source = assert_round_trip(body)

    assert source =~
             "local input = json.decode(res.body, { lazy = false })\nlocal a = input.a or {}\n" <>
               "local b = a.b or {}\nlocal c = b.c or {}\n\nlocal output = obj("

    # An empty object and an array of scalars are read as they are.
    assert source =~ ~s("f", input.f)
    assert source =~ ~s("e", a.e)
  end

  test "an array of objects maps over the union of its elements' keys" do
    body = ~s({"rows": [{"id": 1, "x": 2}, {"id": 3, "y": 4}]})
    source = starter!(body)
    assert source =~ ~s("id", item.id,\n      "x", item.x,\n      "y", item.y)

    assert {:ok, opts} = ScriptStep.init(%{"direction" => "response", "source" => source})
    assert {:ok, out, _meta} = ScriptStep.run(body, opts, @json_context)
    assert out == ~s({"rows":[{"id":1,"x":2,"y":null},{"id":3,"x":null,"y":4}]})
  end

  test "a key the first element lacks goes where the later elements have it" do
    body =
      ~s({"deps": [{"name": "a", "status": "UP"}, {"name": "b", "host": "h", "status": "UP"}]})

    source = starter!(body)
    assert source =~ ~s("name", item.name,\n      "host", item.host,\n      "status", item.status)

    # Keys of an element in another order keep the first one's.
    source = starter!(~s({"rows": [{"a": 1, "b": 2}, {"b": 3, "a": 4}]}))
    assert source =~ ~s("a", item.a,\n      "b", item.b)

    # Several new keys before one placed key keep their own order.
    source = starter!(~s({"rows": [{"z": 1}, {"x": 1, "y": 2, "z": 3}]}))
    assert source =~ ~s("x", item.x,\n      "y", item.y,\n      "z", item.z)

    # A first key nothing before it has placed goes first.
    source = starter!(~s({"rows": [{"a": 1, "b": 2}, {"z": 0, "a": 1}]}))
    assert source =~ ~s("z", item.z,\n      "a", item.a,\n      "b", item.b)
  end

  test "an object with many keys is merged in linear time" do
    keys = for i <- 1..20_000, do: ~s("k#{i}": #{i})
    body = ~s({"rows": [{) <> Enum.join(keys, ",") <> "}]}"
    # Its script is over the size a step takes, but that is checked after
    # the shape is merged, which used to be quadratic in the key count.
    {micros, source} = :timer.tc(fn -> starter!(body) end)
    assert source == "return res.body\n"
    assert micros < 5_000_000
  end

  test "nested arrays of objects and objects inside elements" do
    body =
      ~s({"orders": [{"id": 1, "customer": {"name": "a"}, "lines": [{"sku": "x", "qty": 2}]},) <>
        ~s( {"id": 2, "customer": {"name": "b"}, "lines": []}]})

    source = assert_round_trip(body)
    assert source =~ "map(input.orders or {}, function(item)\n"
    assert source =~ "    local customer = item.customer or {}\n"
    assert source =~ "map(item.lines or {}, function(item_2)\n"
  end

  # A record script (`each`): the same output, and the step streams.
  test "a root array of objects becomes a record script" do
    source =
      assert_round_trip(
        ~s([{"id": 1, "tags": ["a", "b"], "meta": {"k": 1}}, {"id": 2, "tags": [], "meta": {"k": 2}}])
      )

    assert source == """
           stream { from = "$", omit_nulls = "none", omit_empty = false }

           -- Streams the body, a JSON array: never held whole. each(item) gets
           -- every element as it arrives, decoded, and returns its replacement,
           -- encoded for you; nil leaves the element out. res.body is
           -- not available in a stream.
           function each(item)
             local meta = item.meta or {}

             return obj(
               "id", item.id,
               "tags", item.tags,
               "meta", obj(
                 "k", meta.k
               )
             )
           end
           """

    assert {:ok, %{records: true}} =
             ScriptStep.init(%{
               "direction" => "response",
               "language" => "lua",
               "source" => source
             })
  end

  test "keys that are not Lua names are read with brackets and escaped" do
    body =
      ~s({"temperature 2m": 1, "end": 2, "a\\"b": 3, "back\\\\slash": 4, "new\\nline": 5,) <>
        ~s( "tab\\u0001": 6, "é": 7, "9lives": {"x": 1}, "": 8, "ok_1": 9})

    source = assert_round_trip(body)
    assert source =~ ~s("temperature 2m", input["temperature 2m"])
    assert source =~ ~s("end", input["end"])
    assert source =~ ~s("a\\"b", input["a\\"b"])
    assert source =~ ~s("back\\\\slash", input["back\\\\slash"])
    assert source =~ ~s("new\\nline", input["new\\nline"])
    assert source =~ ~s("tab\\001", input["tab\\001"])
    assert source =~ ~s("é", input["é"])
    assert source =~ ~s(local v_9lives = input["9lives"] or {})
    assert source =~ ~s("ok_1", input.ok_1)
  end

  test "local names never shadow the helpers or repeat" do
    body = ~s({"map": {"x": 1}, "json": {"x": 1}, "a": {"map": {"y": 2}}})
    source = assert_round_trip(body)
    assert source =~ "local map_2 = input.map or {}"
    assert source =~ "local json_2 = input.json or {}"
    assert source =~ "local map_3 = a.map or {}"
  end

  test "a missing parent gives nulls, not an error" do
    source = starter!(~s({"a": {"b": 1}, "list": [{"c": 1}]}))
    assert {:ok, opts} = ScriptStep.init(%{"direction" => "response", "source" => source})
    assert {:ok, out, _meta} = ScriptStep.run(~s({"other": true}), opts, @json_context)
    assert out == ~s({"a":{"b":null},"list":[]})
  end

  test "a body with nothing to spell out returns body" do
    for body <- [~s({}), ~s([]), ~s([1, 2]), ~s([{}]), ~s([{"a": 1}, 2])] do
      assert source(body) == {:ok, "return res.body\n"}
    end
  end

  test "a starter decodes the body itself and returns no content type" do
    source = starter!(~s({"a": 1}))

    assert source ==
             "local obj = obj -- locals are quicker to reach than globals\n" <>
               "local input = json.decode(res.body, { lazy = false })\n\nlocal output = obj(\n  \"a\", input.a\n)\n" <>
               "\nreturn json.encode(output, { omit_nulls = \"none\", omit_empty = false })\n"
  end

  test "a step without a sample starts with return res.body, which changes no byte" do
    assert Starter.default_source() == "return res.body\n"

    assert {:ok, opts} =
             ScriptStep.init(%{"direction" => "response", "source" => Starter.default_source()})

    for body <- [~s({ "b" : 1, "a" : [ 1 ] }), "plain text", <<0, 255, 1>>] do
      assert {:ok, ^body, _meta} = ScriptStep.run(body, opts, @context)
    end
  end

  test "the JSON starter for JSON, return res.body for any other body" do
    assert {:ok, "local obj = obj" <> _rest} = source(~s({"a": {"b": 1}}))

    for body <- ["not json", "a=1&b=2", "42", ~s("text"), "null", <<0, 255, 254>>] do
      assert source(body) == {:ok, "return res.body\n"}
    end

    assert source("") == :error
    assert source(nil) == :error
  end

  test "a JSON body whose starter would be larger than a step takes gets return res.body" do
    keys = Enum.map_join(1_000..4_999, ",", &~s("k#{&1}":0))
    body = "{" <> keys <> "}"
    assert byte_size(body) < Settings.max_source_bytes()
    assert source(body) == {:ok, "return res.body\n"}
  end

  describe "XML" do
    # Runs `source` on `body` through the plugin and answers the new body.
    defp run_starter(source, body) do
      assert {:ok, opts} =
               ScriptStep.init(%{
                 "direction" => "response",
                 "language" => "lua",
                 "source" => source
               })

      assert {:ok, out, _meta} = ScriptStep.run(body, opts, @xml_context)
      out
    end

    defp xml_starter!(body) do
      assert {:ok, source} = Starter.from_xml(body)
      assert source(body) == {:ok, source}
      source
    end

    # The guarantee: the starter gives back `xml.encode` of the input's
    # tree with the whitespace-only text dropped from every element whose
    # children it spells out, an element with element children only and
    # its same-named children side by side. Any other element (text among
    # its elements, a name repeated apart) is copied as it is, whitespace
    # included.
    defp normalised(body, opts) do
      {:ok, root} = Xml.decode(body)
      {:ok, iodata} = root |> normalise() |> Xml.encode(opts)
      IO.iodata_to_binary(iodata)
    end

    defp normalise(%OrderedObject{values: values} = element) do
      {"children", children} = List.keyfind(values, "children", 0)
      {elements, texts} = Enum.split_with(children, &is_struct(&1, OrderedObject))
      names = elements |> Enum.chunk_by(&name/1) |> Enum.map(&name(hd(&1)))

      if elements != [] and Enum.all?(texts, &(String.trim(&1) == "")) and
           names == Enum.uniq(names) do
        %{
          element
          | values:
              List.keystore(values, "children", 0, {"children", Enum.map(elements, &normalise/1)})
        }
      else
        element
      end
    end

    defp name(%OrderedObject{values: values}), do: values |> List.keyfind("name", 0) |> elem(1)

    defp assert_xml_round_trip(body, opts \\ []) do
      source = xml_starter!(body)
      assert run_starter(source, body) == normalised(body, opts)
      source
    end

    test "spells out attributes, single children, repeats and text" do
      body = """
      <order id="7" status="new">
        <customer><name>Ann</name><email/></customer>
        <items>
          <item sku="a" qty="1">x</item>
          <item sku="b">y</item>
        </items>
        <flag/>
      </order>
      """

      assert assert_xml_round_trip(body) == """
             local input = xml.decode(res.body)
             local customer = xml.find(input, "customer")
             local name = customer and xml.find(customer, "name")
             local items = xml.find(input, "items")

             local output = xml.element("order", obj(
               "id", xml.attr(input, "id"),
               "status", xml.attr(input, "status")
             ), {
               customer and xml.element("customer", nil, {
                 name and xml.element("name", nil, { xml.text(name) }),
                 xml.find(customer, "email") and xml.element("email")
               }),
               items and xml.element("items", nil, map(xml.findall(items, "item"), function(item)
                 return xml.element("item", obj(
                   "sku", xml.attr(item, "sku"),
                   "qty", xml.attr(item, "qty")
                 ), { xml.text(item) })
               end)),
               xml.find(input, "flag") and xml.element("flag")
             })

             return xml.encode(output)
             """

      assert run_starter(xml_starter!(body), body) ==
               ~s(<order id="7" status="new"><customer><name>Ann</name><email/></customer>) <>
                 ~s(<items><item sku="a" qty="1">x</item><item sku="b">y</item></items><flag/></order>)
    end

    test "repeats map over the union of their shapes; nested repeats get item_2" do
      body =
        ~s(<r><row id="1"><v>1</v></row><row id="2" k="x"><v>2</v><v>3</v><w>4</w></row></r>)

      assert assert_xml_round_trip(body) == """
             local input = xml.decode(res.body)

             local output = xml.element("r", nil, map(xml.findall(input, "row"), function(item)
               local w = xml.find(item, "w")
               return xml.element("row", obj(
                 "id", xml.attr(item, "id"),
                 "k", xml.attr(item, "k")
               ), {
                 map(xml.findall(item, "v"), function(item_2)
                   return xml.element("v", nil, { xml.text(item_2) })
                 end),
                 w and xml.element("w", nil, { xml.text(w) })
               })
             end))

             return xml.encode(output)
             """
    end

    test "a child missing from a later body is left out, without an error" do
      source = xml_starter!("<r><a><b>1</b></a><c x=\"1\"/></r>")
      assert run_starter(source, "<r/>") == "<r/>"
      assert run_starter(source, "<r><c/></r>") == "<r><c/></r>"
    end

    test "mixed content and a name repeated apart are copied as they are, with a comment" do
      body = "<r>\n  <p>Hi <b>you</b> there</p>\n  <q><a/> <b/> <a/></q>\n</r>"
      source = assert_xml_round_trip(body)
      assert source =~ "-- <p>: text among the elements, its children are copied as they are\n"
      assert source =~ "-- <q>: a name repeated apart, its children are copied as they are\n"
      assert source =~ "p and xml.element(\"p\", nil, p.children)"
      assert run_starter(source, body) == "<r><p>Hi <b>you</b> there</p><q><a/> <b/> <a/></q></r>"
    end

    test "repeats whose children come in different orders are copied" do
      body = "<r><i><a/><b/></i><i><b/><a/></i></r>"
      source = assert_xml_round_trip(body)
      assert source =~ "the children's order differs between the elements"
      assert source =~ "item.children"
    end

    test "round trips: namespaces, CDATA, escapes, a declaration" do
      assert_xml_round_trip(
        ~s(<soap:Envelope xmlns:soap="urn:s"><soap:Body><m:op xmlns:m="urn:m" a="&lt;&quot;&amp;">1 &amp; 2</m:op></soap:Body></soap:Envelope>)
      )

      assert_xml_round_trip("<a><b><![CDATA[<x> & y]]></b><c>\r\n</c></a>")

      body = ~s(<?xml version="1.0" encoding="utf-8"?>\n<a k="1">\n  <b>t</b>\n</a>\n)
      source = assert_xml_round_trip(body, declaration: true)
      assert source =~ "return xml.encode(output, {declaration = true})
"
    end

    test "names that are not Lua names make Lua names for locals and literals for strings" do
      source =
        assert_xml_round_trip(~s(<r><soap:Body x-y="1"><in>2</in></soap:Body><end>3</end></r>))

      assert source =~ ~s|local soap_Body = xml.find(input, "soap:Body")|
      assert source =~ ~s|local in_2 = soap_Body and xml.find(soap_Body, "in")|
      assert source =~ ~s|local end_2 = xml.find(input, "end")|
      assert source =~ ~s|"x-y", xml.attr(soap_Body, "x-y")|
    end

    test "over the size a step takes: the tree as it is" do
      children = Enum.map_join(1..3_000, "", &~s(<e#{&1} a="1">x</e#{&1}>))
      body = "<r>" <> children <> "</r>"

      assert {:ok, source} = Starter.from_xml(body)

      assert source ==
               "local input = xml.decode(res.body)\n\nlocal output = input\n\n" <>
                 "return xml.encode(output)
"

      assert run_starter(source, body) == body
    end

    test "JSON first; a body that is not XML is return res.body" do
      assert {:ok, "local obj = obj" <> _rest} = source(~s({"a": 1}))

      assert Starter.from_xml("not xml") == :error
      assert Starter.from_xml("<!DOCTYPE a><a/>") == :error
      assert source("<!DOCTYPE a><a/>") == {:ok, "return res.body\n"}
      assert source("<a>") == {:ok, "return res.body\n"}
      assert Starter.from_xml(nil) == :error
    end
  end

  # The one array of objects inside an object: the same record script over
  # it, its stream line naming the array.
  test "an object holding one array of objects streams that array" do
    body = ~s({"meta":{"n":1},"customers":[{"id":1,"name":"a"}],"total":1})

    assert {:ok, %{source: source, mode: :stream}} = Starter.starter(body, :response, :stream)

    assert source =~
             ~s(stream { from = "$.customers", as = "customers", omit_nulls = "none", omit_empty = false }\n)

    assert source =~ "--   tail(t, stats, h)   keys after the array, once\n"
    assert source =~ "-- res.body is not available in a stream: use h, item and t.\n"

    # The keys around the array: before rebuilds meta, after total.
    assert source =~ "function head(h)\n  local meta = h.meta or {}\n"
    assert source =~ "function tail(t, stats, h)\n"
    assert source =~ "  local outer = merge(h, t) -- every key outside the array\n"
    assert source =~ "  return obj(\n    \"total\", outer.total\n  )\nend\n"

    deeper = ~s({"data":{"items":[{"id":1}]}})
    assert {:ok, %{source: source}} = Starter.starter(deeper, :response, :stream)

    assert source =~
             ~s(stream { from = "$.data.items", as = "items", omit_nulls = "none", omit_empty = false })

    # Nothing around the array: no hooks.
    refute source =~ "function head"
    # after is always there, so its arguments are in view; with no keys
    # after the array it returns nil, leaving them out.
    assert source =~ "function tail(t, stats, h)\n"
    assert source =~ "  return nil -- nil: the keys after the array are left out\n"
  end

  # As generated, the script gives the body back as it came, held and
  # streamed.
  test "the generated hooks return the body unchanged" do
    body =
      ~s({"company_code":"162","amount":3091.11,"meta":{"a":1},"rows":[{"account":"011100","amount":2552.43}],"total":2})

    {:ok, %{source: source}} = Starter.starter(body, :response, :stream)

    {:ok, opts} =
      ScriptStep.init(%{"direction" => "response", "source" => source})

    assert opts.hooks == ["head", "tail"]
    assert {:ok, out, _summary} = ScriptStep.run(body, opts, @json_context)
    assert Jason.decode!(out) == Jason.decode!(body)
  end

  test "Stream without one array of objects to stream gives the template; Full body rebuilds" do
    two = ~s({"a":[{"id":1}],"b":[{"id":2}]})

    for body <- [two, ~s({"a":[1,2]})] do
      assert {:ok, %{mode: :stream, source: template}} = Starter.starter(body, :response, :stream)
      assert template =~ ~s(stream { from = "$", omit_nulls = "none", omit_empty = false })
      assert template =~ "function each(item)\n  return item\nend\n"
    end

    assert {:ok, %{mode: :full_body, source: source}} = Starter.starter(two)
    assert source =~ "json.decode(res.body, { lazy = false })"

    assert {:ok, %{mode: :stream, source: root}} =
             Starter.starter(~s([{"id":1}]), :response, :stream)

    assert root =~ ~s(stream { from = "$", omit_nulls = "none", omit_empty = false })
    assert root =~ ~s("id", item.id)

    # Full body maps a root array in the script.
    assert {:ok, %{source: mapped}} = Starter.starter(~s([{"id":1}]))
    assert mapped =~ "local output = map(input, function(item)"
  end
end
