defmodule Alternera.Plugins.ScriptTest do
  @moduledoc """
  The Script plugin: settings, the inputs (`body`, `content_type`, no
  `payload`), the result (a string as it is, nil for no change, anything
  else the step's failure), the JSON ↔ Lua mapping behind `json.decode`
  and `json.encode` (each row of the table in `Script.Lua` round-trips),
  the helpers, errors with their line,
  and the sandbox — the removed globals, the time limit, the memory limit
  and the size guards, no state carried from one call to the next, the
  prepared-state cache, and many calls at once.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.Pipelines.PluginRegistry
  alias Alternera.Plugin.JsonPath
  alias Alternera.Plugin.Provisional.StepHeap
  alias Alternera.Plugins.Script
  alias Alternera.Plugins.Script.Cache
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.Plugins.Script.Settings
  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 2,
    phase: :response_body
  }

  # A JSON body coming in: a body `json.encode` makes leaves the header as
  # it was, so the result is the body alone.
  @json_context Map.put(@context, :content_type, "application/json")

  defp init!(source, direction \\ "response") do
    assert {:ok, opts} =
             ScriptStep.init(%{"direction" => direction, "language" => "lua", "source" => source})

    opts
  end

  defp run(source, body \\ "{}", limits \\ []),
    do: ScriptStep.run(body, init!(source), @json_context, limits)

  # The new body the script returns. A `json.decode(s)` builds a small
  # text at once, and these bodies are small: the script runs again with
  # every such call asking for the lazy decode, which must give the same.
  defp result(source, body \\ "{}") do
    assert {:ok, out, %{time_us: time}} = run(source, body)
    assert is_integer(time) and time >= 0

    case Alternera.ScriptConformance.lazy_form(source) do
      ^source -> :ok
      lazy -> assert {:ok, ^out, _summary} = run(lazy, body)
    end

    out
  end

  # The JSON form a script takes, spelled out: decode the body into the
  # local `payload`, encode `expression` as the new body.
  defp encode(expression, body \\ "{}"),
    do: result("local payload = json.decode(res.body)\nreturn json.encode(#{expression})", body)

  describe "settings" do
    test "is registered under the id script, free" do
      assert {:ok, Script} = PluginRegistry.fetch("script")
      assert %{id: "script", name: "Script"} = Script.__plugin__()
    end

    test "prepare into plain data: direction, source, its hash, target, reads and records" do
      source = "return req.body"
      opts = init!(source, "request")

      assert Map.delete(opts, :settings) == %{
               direction: :request,
               # Whether the step answers a pivotless flow (spec 056); a request
               # step does not.
               answer?: false,
               source: source,
               hash: :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower),
               target: %{in: :request_body, path: nil},
               target_row?: false,
               outputs: [],
               reads: %{fields: ["req.body"], unknown: false},
               records: false,
               records_at: [],
               records_as: nil,
               omit: %{nulls: nil, empty: false},
               hooks: [],
               keep_head: false,
               mode: :full_body,
               auto_stream: nil,
               # What a run's limits take from the source, found here once.
               source_claim_factor: 6,
               source_presize: false
             }

      assert %{source_claim_factor: 22, source_presize: true} =
               init!("return json.encode(json.decode(req.body, {lazy = false}))", "request")

      assert %{source_claim_factor: 52, source_presize: false} =
               init!("return string.upper(req.body)", "request")

      # A plain `json.decode` builds a small body at once: sized then only.
      assert %{source_claim_factor: 22, source_presize: :small_body} =
               init!("return json.encode(json.decode(req.body))", "request")

      assert ScriptStep.requirements(opts) == [:request_body]
      assert ScriptStep.requirements(init!("return res.body", "response")) == [:response_body]
    end

    test "a one-row To list is the target it names; two Result rows are refused" do
      to = %{"in" => "vars", "name" => "out"}
      base = %{"direction" => "response", "source" => "return res.body"}

      assert {:ok, %{target: %{in: :vars, name: "out"}, target_row?: true}} =
               Script.init(Map.put(base, "targets", [%{"output" => "body", "to" => to}]))

      assert Script.init(Map.put(base, "targets", [%{"output" => "body", "to" => to}])) ==
               Script.init(Map.put(base, "target", to))

      row = %{"output" => "body", "to" => to}

      assert {:error, ["To row 2: writes where row 1 writes" <> _]} =
               Script.init(Map.put(base, "targets", [row, row]))

      assert {:error, ["To row 1: a script writes a whole body" <> _]} =
               Script.init(
                 Map.put(base, "targets", [
                   %{"output" => "body", "to" => %{"in" => "response_body", "path" => "a"}}
                 ])
               )

      # A lenient load that skipped a bad row before the body row keys the
      # body row's error by its stored index, so that row is skipped too.
      assert {:ok, %{target: nil}, skipped} =
               Script.load(
                 Map.put(base, "targets", [
                   %{"output" => "body", "to" => %{"in" => "nowhere"}},
                   %{"output" => "body", "to" => %{"in" => "response_body", "path" => "a"}}
                 ])
               )

      assert [
               "skipped: To row 1: unknown location" <> _,
               "skipped: To row 2: a script writes" <> _
             ] =
               skipped

      assert [%{name: "body", default?: true}, %{name: "outputs", keyed?: true}] =
               Script.outputs()
    end

    # A step that touches nothing runs in its side's head phase (`Plugin.Signature`).
    test "a step without a source runs on its side's head and skips" do
      assert {:ok, %{source: nil} = opts} = ScriptStep.init(%{"direction" => "response"})
      assert ScriptStep.requirements(opts) == [:response]
      assert {:skip, :no_script} = ScriptStep.run("{}", opts, @context)
      assert {:ok, %{source: nil}} = Script.init(%{"direction" => "request", "source" => "  "})
    end

    test "refuse another language, a missing direction, unknown keys" do
      assert {:error, ["language must be lua"]} =
               Script.init(%{"direction" => "request", "language" => "js", "source" => "x=1"})

      assert {:error, ["direction is required"]} =
               Script.init(%{"language" => "lua"})

      assert {:error, ["code is not a setting"]} =
               Script.init(%{"direction" => "request", "code" => "x"})
    end

    test "refuse a source over 64 KiB" do
      source = "return 1 --" <> String.duplicate("x", 64 * 1024)

      assert {:error, [message]} =
               Script.init(%{"direction" => "request", "source" => source})

      assert message =~ "at most 65536"
    end

    test "refuse a syntax error with its line" do
      assert {:error, ["Script does not compile: line 3: syntax error before: '='"]} =
               Script.init(%{
                 "direction" => "response",
                 "source" => "local a = 1\nlocal b = 2\nx = = 3\nreturn a"
               })

      assert {:error, [message]} =
               Script.init(%{"direction" => "response", "source" => "if x then\nreturn 1"})

      assert message =~ ~r/^Script does not compile: line 2: /
    end

    test "settings_schema/0 lists the keys init/1 takes, with its values" do
      schema = Script.settings_schema()

      assert Enum.map(schema, & &1.key) ==
               ~w(direction language source mode outputs target targets)

      by_key = Map.new(schema, &{&1.key, &1})

      for direction <- by_key["direction"].allows, language <- by_key["language"].values do
        assert {:ok, _} =
                 Script.init(%{
                   "direction" => Atom.to_string(direction),
                   "language" => language,
                   "source" => "return res.body"
                 })
      end

      assert by_key["source"].description =~ "64 KiB"
    end

    test "describe/1 counts the lines" do
      assert Script.describe(%{"direction" => "response", "source" => "local a = 1\nreturn a\n"}) ==
               "Response: Lua, 2 lines"

      assert Script.describe(%{"direction" => "request"}) == "Request: Lua, no source"
      assert Script.describe(%{}) == "No direction: Lua, no source"
    end
  end

  describe "inputs and results" do
    test "body is the body as a string, JSON or not" do
      assert result("return res.body", "plain text") == "plain text"
      assert result("return string.upper(res.body)", "plain text") == "PLAIN TEXT"
      assert result("return res.body", ~s({"a": 1})) == ~s({"a": 1})
      assert result("return tostring(#res.body)", "") == "0"
    end

    test "a returned string is sent byte for byte, never quoted or re-encoded" do
      assert result("return 'text'") == "text"
      assert result("return 'åäö ✓'") == "åäö ✓"
      assert result(~s|return '{"b":2,  "a":1}'|) == ~s({"b":2,  "a":1})
      assert result("return ''") == ""

      # A JSON body passed through as a string keeps its spacing; decoded
      # and encoded it is written again.
      body = ~s({ "z" : 1,\n  "a" : [ 1, 2 ] })
      assert result("return res.body", body) == body
      assert encode("payload", body) == ~s({"z":1,"a":[1,2]})
    end

    test "bytes that are not UTF-8 round-trip unchanged" do
      bytes = <<0, 1, 2, 255, 254, 0xC3, 0x28, ?a, 0>>
      assert result("return res.body", bytes) == bytes
      assert result("return res.body .. '!'", bytes) == bytes <> "!"
      assert result("return tostring(#res.body)", bytes) == "#{byte_size(bytes)}"
      assert result("return tostring(string.byte(res.body, 4))", bytes) == "255"
    end

    test "there is no payload global: the body is never decoded for the script" do
      assert result("return tostring(payload == nil)", ~s({"a": 1})) == "true"
      assert result("return tostring(rawget(_G, 'payload') == nil)", ~s({"a": 1})) == "true"
      # A body that is not JSON runs like any other.
      assert result("return res.body", "<xml/>") == "<xml/>"
    end

    test "a text body can be turned into JSON, and JSON into text" do
      assert result("return json.encode(obj('length', #res.body))", "abc") == ~s({"length":3})
      assert result("return json.decode(res.body).name", ~s({"name": "Ada"})) == "Ada"
    end

    test "a form body is edited as text" do
      source = ~s{return (string.gsub(res.body, "qty=%d+", "qty=5"))}
      assert result(source, "sku=a&qty=2&note=x") == "sku=a&qty=5&note=x"
    end

    test "a CSV body is edited line by line" do
      source = ~S"""
      return (string.gsub(res.body, "([^,\n]*),(%d+)", function(name, n)
        return name .. "," .. string.format("%d", tonumber(n) * 2)
      end))
      """

      assert result(source, "name,n\na,1\nb,2\n") == "name,n\na,2\nb,4\n"
    end

    test "res.content_type is the context's Content-Type, or nil" do
      opts = init!("return json.encode(arr(res.content_type == nil, res.content_type))")

      context = Map.put(@context, :content_type, "text/csv; charset=utf-8")
      # The body json.encode made is JSON, whatever came in.
      assert {:ok, ~s([false,"text/csv; charset=utf-8"]), _, %{content_type: "application/json"}} =
               ScriptStep.run("x", opts, context)

      assert {:ok, ~s([true,null]), _, _} = ScriptStep.run("x", opts, @context)

      assert {:ok, ~s([true,null]), _, _} =
               ScriptStep.run("x", opts, Map.put(@context, :content_type, nil))
    end

    test "changing res.content_type in the script changes only the script's table" do
      opts = init!("res.content_type = 'application/json'; return res.content_type")
      context = Map.put(@context, :content_type, "text/plain")
      assert {:ok, "application/json", _} = ScriptStep.run("x", opts, context)
      assert context.content_type == "text/plain"
    end

    test "nothing or nil leaves any body unchanged" do
      assert {:skip, :no_result} = run("local x = 1")
      assert {:skip, :no_result} = run("return nil", "plain text")
      assert {:skip, :no_result} = run("local x = #res.body", <<255, 0>>)
    end

    test "any other result is the step's failure, with what it was" do
      for {source, kind} <- [
            {"return {}", "a table"},
            {"return json.decode(res.body)", "a table"},
            {"return obj('a', 1)", "a table"},
            {"return 42", "a number"},
            {"return 1.5", "a number"},
            {"return true", "a boolean"},
            {"return json.null", "json.null"},
            {"return function() end", "a function"},
            {"return string.upper", "a function"}
          ] do
        assert {:error, :invalid_result,
                "script must return a string (use json.encode(...) for JSON) or nil; " <>
                  "got " <> ^kind} = run(source)
      end
    end

    test "a second value sets the content type" do
      assert {:ok, "{}", %{time_us: _, content_type: "application/json"},
              %{content_type: "application/json"}} =
               ScriptStep.run("a=1", init!(~s|return "{}", "application/json"|), @context)

      # nil, or no second value: no change, the three-element result.
      assert {:ok, "x", %{time_us: _} = summary} =
               ScriptStep.run("x", init!("return res.body, nil"), @context)

      refute Map.has_key?(summary, :content_type)
    end

    test "the guide's CSV and XML to JSON examples" do
      csv = ~S"""
      local rows = {}
      string.gsub(res.body, "([^,\n]+),(%d+)", function(name, count)
        rows[#rows + 1] = obj("name", name, "count", math.tointeger(tonumber(count)))
      end)
      return json.encode(rows), "application/json"
      """

      assert {:ok, ~s([{"name":"a","count":1},{"name":"b","count":22}]), _summary,
              %{content_type: "application/json"}} =
               ScriptStep.run("a,1\nb,22\n", init!(csv), @context)

      xml = ~S"""
      local prices = {}
      string.gsub(res.body, "<price>([^<]*)</price>", function(price)
        prices[#prices + 1] = price
      end)
      return json.encode(obj("prices", prices)), "application/json"
      """

      assert {:ok, ~s({"prices":["1.50","2"]}), _summary, %{content_type: "application/json"}} =
               ScriptStep.run("<r><price>1.50</price><price>2</price></r>", init!(xml), @context)
    end

    test "a body json.encode or xml.encode made sets its content type" do
      xml_in = Map.put(@context, :content_type, "application/xml")

      assert {:ok, ~s({"a":1}),
              %{content_type: "application/json", content_type_from: "json.encode"},
              %{content_type: "application/json"}} =
               ScriptStep.run("<a>1</a>", init!(~s|return json.encode(obj("a", 1))|), xml_in)

      assert {:ok, "<a>1</a>",
              %{content_type: "application/xml", content_type_from: "xml.encode"},
              %{content_type: "application/xml"}} =
               ScriptStep.run(
                 "a,1",
                 init!(~s|return xml.encode(xml.element("a", nil, { "1" }))|),
                 Map.put(@context, :content_type, "text/csv")
               )

      # No incoming type, and on the request side.
      assert {:ok, "1", _summary, %{content_type: "application/json"}} =
               ScriptStep.run("x", init!("return json.encode(1)"), @context)

      assert {:ok, "1", _summary, %{content_type: "application/json"}} =
               ScriptStep.run(
                 "x",
                 init!("return json.encode(1)", "request"),
                 Map.put(@context, :content_type, "text/plain")
               )

      # Any string an encode returned in the call, not only the last.
      assert {:ok, "1", _summary, %{content_type: "application/json"}} =
               ScriptStep.run(
                 "x",
                 init!("local a = json.encode(1)\nlocal b = json.encode(obj())\nreturn a"),
                 xml_in
               )
    end

    test "an incoming type of the encode's kind, a body edited after the encode, or a second value wins" do
      for type <- ["application/json", "application/vnd.api+json; charset=utf-8", "text/json"] do
        assert {:ok, "1", summary} =
                 ScriptStep.run(
                   "x",
                   init!("return json.encode(1)"),
                   Map.put(@context, :content_type, type)
                 )

        refute Map.has_key?(summary, :content_type)
      end

      assert {:ok, "<a/>", summary} =
               ScriptStep.run(
                 "x",
                 init!(~s|return xml.encode(xml.element("a"))|),
                 Map.put(@context, :content_type, "application/atom+xml")
               )

      refute Map.has_key?(summary, :content_type)

      assert {:ok, "1\n", summary} =
               ScriptStep.run("x", init!(~s|return json.encode(1) .. "\\n"|), @context)

      refute Map.has_key?(summary, :content_type)

      # The body the step got, returned unchanged, is not one the script
      # made, even when an encode gave the same bytes.
      plain = Map.put(@context, :content_type, "text/plain")

      for source <- [
            "local s = json.encode(json.decode(res.body))\nreturn res.body",
            "return json.encode(json.decode(res.body))"
          ] do
        assert {:ok, ~s({"a":1}), summary} = ScriptStep.run(~s({"a":1}), init!(source), plain)
        refute Map.has_key?(summary, :content_type)
      end

      assert {:ok, "1", summary, %{content_type: "text/plain"}} =
               ScriptStep.run("x", init!(~s|return json.encode(1), "text/plain"|), @context)

      refute Map.has_key?(summary, :content_type_from)
    end

    test "a content type without a body, or that is not a string, fails the step" do
      assert {:error, :invalid_result,
              "a content type needs a body string: the script returned nil and a content type"} =
               run(~s|return nil, "text/plain"|)

      for {source, kind} <- [
            {"return res.body, 5", "a number"},
            {"return res.body, {}", "a table"},
            {"return res.body, true", "a boolean"},
            {"return res.body, json.null", "json.null"}
          ] do
        assert {:error, :invalid_result,
                "the content type (the second value) must be a string or nil; got " <> ^kind} =
                 run(source)
      end

      # A table body with a content type is a body failure first.
      assert {:error, :invalid_result, "script must return a string" <> _} =
               run(~s|return {}, "application/json"|)
    end

    test "a string result over the cap is refused" do
      # 3 MiB against a 2 MiB cap (a quarter of 8 MiB).
      source = "local s = string.rep('x', 2^20) return s .. s .. s"

      assert {:error, :script_error, "the script went over its memory limit and was stopped"} =
               capture(fn -> run(source, "{}", max_heap_words: 1024 * 1024) end)
    end

    test "a body as large as the cap allows is usable as a string" do
      # 2 MiB of text, the heap limit at its floor: body and a copy of it
      # are far under the string cap (a quarter of the heap limit).
      body = String.duplicate("abcdefgh", 256 * 1024)
      assert result("return res.body .. res.body", body) == body <> body
      assert result("return string.upper(res.body)", body) == String.upcase(body)
    end
  end

  describe "JSON in Lua and back (json.decode, json.encode)" do
    test "decode then encode round-trips the body, key order and all" do
      body =
        ~s({"z":1,"a":{"y":[],"b":{},"c":[{"k":null}]},"m":-9223372036854775808,) <>
          ~s("M":9223372036854775807,"f":1.5,"e":1.0e300,"s":"åäö – ✓ 😀","t":true,"F":false})

      assert result("return json.encode(json.decode(res.body))", body) == body
    end

    test "objects, arrays and null have their Lua shapes" do
      expression = """
      arr(
        type(payload.o), getmetatable(payload.o) == json.object,
        type(payload.a), getmetatable(payload.a) == json.array, #payload.a,
        payload.n == json.null, payload.n ~= nil, payload.missing == nil,
        math.type(payload.i), math.type(payload.f), tostring(json.null))
      """

      body = ~s({"o": {}, "a": [1, 2, 3], "n": null, "i": 7, "f": 7.5})

      assert encode(expression, body) ==
               ~s(["table",true,"table",true,3,true,true,true,"integer","float","null"])
    end

    test "{} and [] keep their kind, inside and outside the decoded body" do
      assert encode("payload", ~s({"a":{},"b":[]})) == ~s({"a":{},"b":[]})
      assert encode("{}") == "{}"
      assert encode("arr()") == "[]"
      assert encode("setmetatable({}, json.array)") == "[]"
      assert encode("{payload.a, payload.b}", ~s({"a":{},"b":[]})) == "[{},[]]"
    end

    test "plain tables: 1..n is an array, anything else an object" do
      assert encode("{1, 2, 3}") == "[1,2,3]"
      assert encode("{[1] = 'a', [3] = 'c'}") == ~s({"1":"a","3":"c"})
      assert encode("{a = 1}") == ~s({"a":1})
      assert encode("{1, x = 2}") == ~s({"1":1,"x":2})
    end

    test "keys a script adds come after the body's own" do
      source = """
      local payload = json.decode(res.body)
      payload.new = 1
      payload.a = nil
      return json.encode(payload)
      """

      assert result(source, ~s({"c":1,"a":2,"b":3})) == ~s({"c":1,"b":3,"new":1})
    end

    test "64-bit integers, floats and unicode strings" do
      assert encode("9007199254740993") == "9007199254740993"
      assert encode("math.maxinteger") == "9223372036854775807"
      assert encode("math.mininteger") == "-9223372036854775808"
      assert encode("0.1 + 0.2") == "0.30000000000000004"
      assert encode("7 // 2") == "3"
      assert encode("'åäö ✓'") == ~s("åäö ✓")
      assert encode("payload.s .. '!'", ~s({"s": "日本"})) == ~s("日本!")
      assert encode("payload.big + 1", ~s({"big": 9223372036854775806})) == "9223372036854775807"
    end

    test "json.encode writes scalars and null as JSON" do
      assert encode("42") == "42"
      assert encode("false") == "false"
      assert encode("json.null") == "null"
      assert encode("'text'") == ~s("text")
    end

    test "the guide's examples: a weather reduction, and pcall around json.decode" do
      weather = """
      local payload = json.decode(res.body)
      local hourly = payload.hourly or {}

      return json.encode(obj(
        "latitude", payload.latitude,
        "longitude", payload.longitude,
        "times", hourly.time,
        "temperatures", hourly["temperature_2m"]
      ))
      """

      body =
        ~s({"latitude": 59.3, "longitude": 18.1, "hourly": ) <>
          ~s({"time": ["t0", "t1"], "temperature_2m": [1.5, 2]}})

      assert result(weather, body) ==
               ~s({"latitude":59.3,"longitude":18.1,"times":["t0","t1"],"temperatures":[1.5,2]})

      either = """
      local ok, payload = pcall(json.decode, res.body)
      if not ok then return res.body end
      payload.seen = true
      return json.encode(payload)
      """

      assert result(either, ~s({"a":1})) == ~s({"a":1,"seen":true})
      assert result(either, "plain text") == "plain text"
    end

    test "a JSON object with a key twice keeps its first value" do
      assert encode("payload.a", ~s({"a": 1, "a": 2})) == "1"
    end
  end

  describe "helpers" do
    test "obj keeps argument order and a nil value as null, trailing nils included" do
      assert encode(~s{obj("b", 1, "a", nil, "c", 3)}) == ~s({"b":1,"a":null,"c":3})
      assert encode(~s{obj("a", 1, "b", nil, "c", nil)}) == ~s({"a":1,"b":null,"c":null})
      assert result(~s{local x return json.encode(obj("only", x))}) == ~s({"only":null})
      assert encode("obj()") == "{}"
      assert encode(~s{obj(1, "one")}) == ~s({"1":"one"})
    end

    test "obj with a missing source field keeps the key, as Map does" do
      assert encode(~s{obj("id", payload.Id, "name", payload.Name)}, ~s({"Id": 1})) ==
               ~s({"id":1,"name":null})
    end

    test "obj refuses an odd number of arguments and a table key" do
      assert {:error, :script_error, "line 1: obj: keys and values must come in pairs" <> _} =
               capture(fn -> run(~s{return obj("a", 1, "b")}) end)

      assert {:error, :script_error, "line 1: obj: a key must be a string"} =
               capture(fn -> run("return obj({}, 1)") end)
    end

    test "merge: the first table's keys in order, then the others'; later values win in place" do
      assert encode(~s{merge(obj("b", 1, "a", 2), obj("a", 3, "c", 4))}) ==
               ~s({"b":1,"a":3,"c":4})

      # Decoded objects keep their order too, and the tables are untouched.
      body = ~s({"z": 1, "y": {"k": 1}})

      assert encode(~s{arr(merge(payload, obj("x", 2)), payload)}, body) ==
               ~s([{"z":1,"y":{"k":1},"x":2},{"z":1,"y":{"k":1}}])

      assert encode(~s{merge(nil, obj("a", 1), nil)}) == ~s({"a":1})
      assert encode("merge()") == "{}"
    end

    test "merge merges objects deep; arrays and scalars are replaced" do
      assert encode(
               ~s{merge(obj("data", obj("n", 1, "l", arr(1, 2)), "x", 1), obj("data", obj("y", 2, "l", arr(3)), "x", obj("o", 1)))}
             ) == ~s({"data":{"n":1,"l":[3],"y":2},"x":{"o":1}})
    end

    test "json.encode leaves out nulls and empty values on request" do
      body = ~s({"status": "UP", "error": {"type": null, "message": null}, "l": [null, 1]})

      assert encode(~s{payload}, body) ==
               ~s({"status":"UP","error":{"type":null,"message":null},"l":[null,1]})

      assert result(~s|return json.encode(json.decode(res.body), {omit_nulls = "objects"})|, body) ==
               ~s({"status":"UP","error":{},"l":[null,1]})

      assert result(
               ~s|return json.encode(json.decode(res.body), {omit_nulls = "all", omit_empty = true})|,
               body
             ) == ~s({"status":"UP","l":[1]})

      assert result(~s|return json.encode(obj("a", nil), {omit_nulls = "none"})|) ==
               ~s({"a":null})

      assert {:error, :script_error, "line 1: json.encode: omit_nulls must be" <> _} =
               capture(fn -> run(~s|return json.encode({}, {omit_nulls = "some"})|) end)
    end

    test "omit_blank leaves a blank value's key out of obj and its element out of arr" do
      body = ~s({"a": "", "b": null, "c": "  \\t", "d": "x", "e": false, "f": 0})

      assert encode(
               ~s{obj("a", omit_blank(payload.a), "b", omit_blank(payload.b), "c", omit_blank(payload.c), "z", omit_blank(payload.z), "d", omit_blank(payload.d), "e", omit_blank(payload.e), "f", omit_blank(payload.f))},
               body
             ) == ~s({"d":"x","e":false,"f":0})

      assert encode(~s{arr(1, omit_blank(""), omit_blank(nil), 2)}) == "[1,2]"
      assert encode(~s{obj("a", omit_blank(""))}) == "{}"
    end

    test "blank is true for nil, json.null and whitespace-only strings" do
      assert result(
               ~s{return json.encode(arr(blank(nil), blank(json.null), blank(""), blank(" \\n"), blank("x"), blank(false), blank(0), blank(obj())))}
             ) == "[true,true,true,true,false,false,false,false]"
    end

    test "an omitted value outside obj, arr and a written table fails the step, saying so" do
      for table <- [~s|{ omit_blank("") }|, ~s|{ ["a" .. "b"] = omit_blank("") }|] do
        assert {:error, :script_error, message} =
                 capture(fn -> run("return json.encode(#{table})") end)

        assert message =~
                 "omit_blank(...) leaves a value out of obj(...), arr(...) or { name = ... } only"
      end
    end

    test "merge refuses what is not a table" do
      assert {:error, :script_error, "line 1: merge: every argument must be a table (or nil)"} =
               capture(fn -> run(~s{return merge(obj(), "x")}) end)
    end

    test "arr builds an array, nil as null, trailing nils included" do
      assert encode("arr(1, 'two', 3.5)") == ~s([1,"two",3.5])
      assert encode("arr(1, nil, nil)") == "[1,null,null]"
      assert encode("arr(nil)") == "[null]"
    end

    test "map calls fn with element and index, and drops nil results" do
      expression = """
      map(payload, function(x, i)
        if x % 2 == 0 then return nil end
        return obj("x", x, "i", i)
      end)
      """

      assert encode(expression, "[1, 2, 3, 4, 5]") ==
               ~s([{"x":1,"i":1},{"x":3,"i":3},{"x":5,"i":5}])

      assert encode("map(payload, function(x) return nil end)", "[1, 2]") == "[]"
      assert encode("map(payload, function(x) return x end)", "[]") == "[]"
    end

    test "map refuses what is not a table and a function" do
      assert {:error, :script_error, "line 1: map: expects a table and a function"} =
               capture(fn -> run("return map(1, 2)") end)
    end

    test "json.decode and json.encode, for string fields holding JSON" do
      body = ~s({"inner": "{\\"b\\": [1, {}], \\"a\\": null}"})

      assert encode("json.decode(payload.inner)", body) == ~s({"b":[1,{}],"a":null})
      assert encode("arr(json.encode(payload))", ~s({"a":[]})) == ~s(["{\\"a\\":[]}"])

      assert {:error, :script_error, "line 1: json.decode: " <> _} =
               capture(fn -> run("return json.decode('{nope')") end)

      assert {:error, :script_error, "line 1: json.decode: " <> _} =
               capture(fn -> run("return json.encode(json.decode(res.body))", "<xml/>") end)
    end

    test "json.decode keeps key order, the first of a repeated key, nulls and scalars" do
      text =
        ~s({"z": 1, "a": [1.5, -2, "é ✓", null, true, {}], "z": 9, "n": null, ) <>
          ~s("o": {"y": [], "x": {"w": "\\u0041\\n"}}} \n )

      assert encode("json.decode(res.body)", text) ==
               ~s({"z":1,"a":[1.5,-2,"é ✓",null,true,{}],"n":null,"o":{"y":[],"x":{"w":"A\\n"}}})

      assert encode("arr(json.decode(' 42 '), json.decode('\"s\"'), json.decode('null'))") ==
               ~s([42,"s",null])

      assert encode("arr(json.decode('null') == json.null)") == "[true]"
    end

    test "json.encode writes from the tables what the JSON term would encode to" do
      text =
        ~s({"z": 1, "a": [1.5, -2, "é ✓", null, true, {}, [], {"k": [null]}], "z": 9, ) <>
          ~s("n": null, "o": {"y": [], "x": {"w": "\\u0041\\n</"}}, "b": false, "big": 12345678901234567890})

      {:ok, prepared} = Lua.prepare("return 1")
      markers = Lua.markers(prepared.state)
      {:ok, value, st} = Lua.decode_to_lua(text, prepared.state, markers)

      assert Lua.encode_lua(value, st, markers, 1_000_000) ==
               value |> Lua.from_lua(st, markers, 1_000_000) |> JsonPath.encode!()

      assert catch_throw(Lua.encode_lua(value, st, markers, 10)) == {:too_large, 10}

      # Keys a script adds come after the recorded ones; a sparse array
      # fills its holes with null.
      source = """
      local t = json.decode(res.body)
      t.added = {3, 4}
      t.z = nil
      t.a[12] = "far"
      return json.encode(t)
      """

      assert result(source, text) ==
               ~s({"a":[1.5,-2,"é ✓",null,true,{},[],{"k":[null]},null,null,null,"far"],) <>
                 ~s("n":null,"o":{"y":[],"x":{"w":"A\\n</"}},"b":false,"big":12345678901234567890,) <>
                 ~s("added":[3,4]})
    end

    test "json.decode builds a table's level only when the script touches it" do
      {:ok, prepared} = Lua.prepare("return 1")
      markers = Lua.markers(prepared.state)
      long = String.duplicate("x", 1_024)

      text =
        ~s({"a": [3, 1, "#{long}"], "o": {"x": 1, "y": {"z": "#{long}"}}, "s": "t", "b": [1]})

      {:ok, root, st} = Lua.decode_lazy(text, prepared.state, markers)

      assert map_size(:luerl.get_private(:json_lazy, st)) == 1
      assert {["t"], st} = Lua.lua_lazy_index([root, "s"], st)
      # The root is built, and "b", under 1,024 bytes, with it; "a" and "o"
      # are still text.
      assert map_size(:luerl.get_private(:json_lazy, st)) == 2

      assert Lua.encode_lua(root, st, markers, 10_000) ==
               ~s({"a":[3,1,"#{long}"],"o":{"x":1,"y":{"z":"#{long}"}},"s":"t","b":[1]})
    end

    test "an array of small records builds the records touched, then the rest at once" do
      {:ok, prepared} = Lua.prepare("return 1")
      markers = Lua.markers(prepared.state)
      text = records_text(40)

      {:ok, root, st} = Lua.decode_lazy(text, prepared.state, markers)
      {[first], st} = Lua.lua_lazy_index([root, 1], st)
      # The array's level is built with all 40 records still text.
      assert map_size(:luerl.get_private(:json_lazy, st)) == 40
      assert {[1], st} = Lua.lua_lazy_index([first, "id"], st)
      assert map_size(:luerl.get_private(:json_lazy, st)) == 39

      st =
        Enum.reduce(2..15, st, fn i, st ->
          record = :luerl_heap.raw_get_table_key(root, i, st)
          {[^i], st} = Lua.lua_lazy_index([record, "id"], st)
          st
        end)

      assert map_size(:luerl.get_private(:json_lazy, st)) == 25
      record = :luerl_heap.raw_get_table_key(root, 16, st)
      assert {[16], st} = Lua.lua_lazy_index([record, "id"], st)
      # The sixteenth touch builds every record left.
      assert :luerl.get_private(:json_lazy, st) == %{}
      assert Lua.encode_lua(root, st, markers, 100_000) == text
    end

    test "records built at once keep the tables the script holds, its edits and key order" do
      source = """
      local t = json.decode(res.body)
      local r20 = t[20]
      t[2].name = "x"
      local n = 0
      for i = 1, 16 do n = n + t[i].id end
      local same = r20 == t[20]
      r20.id = 2000
      return json.encode(arr(n, same, t[2], t[20], t[40]))
      """

      assert result(source, records_text(40)) ==
               ~s([136,true,{"id":2,"name":"x","tags":["a"],"z":1,"a":2},) <>
                 ~s({"id":2000,"name":"n 20","tags":["a"],"z":1,"a":2},) <>
                 ~s({"id":40,"name":"n 40","tags":["a"],"z":1,"a":2}])
    end

    test "records built at once inside a pcall that fails keep its edits, as Lua does" do
      source = """
      local t = json.decode(res.body)
      pcall(function()
        for i = 1, 16 do t[i].id = 0 end
        error("no")
      end)
      t[3].name = "y"
      return json.encode(t)
      """

      expected =
        Enum.reduce(1..16, records_text(40), fn i, text ->
          String.replace(text, ~s({"id":#{i},), ~s({"id":0,))
        end)

      assert result(source, records_text(40)) ==
               String.replace(expected, ~s("name":"n 3"), ~s("name":"y"))
    end

    test "json.decode with lazy = false builds every table at once, and reads the same" do
      body = ~s({"a": [3, 1, 2], "o": {"x": 1, "y": {"z": 2}}, "s": "t"})

      for lazy <- ["true", "false"] do
        source = """
        local t = json.decode(res.body, {lazy = #{lazy}})
        t.o.y.z = 5
        return json.encode(arr(#t.a, t, rawget(t.o, 'x')))
        """

        assert result(source, body) == ~s([3,{"a":[3,1,2],"o":{"x":1,"y":{"z":5}},"s":"t"},1]),
               lazy
      end

      assert {:error, :script_error, "line 1: json.decode: lazy must be true or false"} =
               capture(fn -> run("return json.decode(res.body, {lazy = 'no'})", body) end)
    end

    test "a lazy table is read whole by os.time and as options, and counted as a built one" do
      pad = String.duplicate(" ", 1_024)
      date = ~s({"year": 2026, "month": 11, "day": 20, "hour": 0#{pad}})

      assert result("return tostring(os.time(json.decode(res.body, {lazy = true})))", date) ==
               "1795132800"

      opts = ~s({"omit_nulls": "objects", "omit_empty": true#{pad}})

      source = """
      local opts = json.decode(res.body, {lazy = true})
      return json.encode(obj("a", json.null, "b", obj()), opts)
      """

      assert result(source, opts) == "{}"

      assert {:error, :script_error, "line 1: json.decode: the option lazy cannot be a table"} =
               capture(fn ->
                 run(
                   "return json.decode('[1]', json.decode(res.body, {lazy = true}))",
                   ~s({"lazy": [1, 2#{pad}]})
                 )
               end)

      # Spacing and numbers in the text are not counted against the string
      # cap; only strings and keys are, as in tables.
      {:ok, prepared} = Lua.prepare("return 1")
      markers = Lua.markers(prepared.state)
      text = ~s({"k": [#{Enum.join(1..200, ", ")}]})
      {:ok, value, st} = Lua.decode_lazy(text, prepared.state, markers)
      {:ok, eager, eager_st} = Lua.decode_to_lua(text, prepared.state, markers)
      assert Lua.encode_lua(value, st, markers, 1) == Lua.encode_lua(eager, eager_st, markers, 1)
      assert Lua.from_lua(value, st, markers, 1) == Lua.from_lua(eager, eager_st, markers, 1)
    end

    test "a decoded table reads the same however the script reaches it" do
      body = ~s({"a": [3, 1, 2], "o": {"x": 1, "y": {"z": 2}}, "s": "t"})

      cases = [
        {"arr(#t.a, t.o.y.z, t.s, t.missing == nil)", ~s([3,2,"t",true])},
        {"(function() local ks = {} for k in pairs(t.o) do ks[#ks + 1] = k end " <>
           "table.sort(ks) return ks end)()", ~s(["x","y"])},
        {"(function() local s = 0 for _, v in ipairs(t.a) do s = s + v end return s end)()", "6"},
        {"arr(next(t.o) ~= nil, rawget(t.o, 'x'), rawlen(t.a), \#{table.unpack(t.a)})",
         "[true,1,3,3]"},
        {"(function() table.sort(t.a) table.insert(t.a, 9) table.remove(t.a, 1) " <>
           "return table.concat(t.a, ',') end)()", ~s("2,3,9")},
        {"merge(t.o, {w = 1})", ~s({"x":1,"y":{"z":2},"w":1})},
        {"(function() setmetatable(t.o, {}) return t.o.x end)()", "1"},
        {"arr(getmetatable(t.o) == json.object, getmetatable(t.a) == json.array)", "[true,true]"},
        {"map(t.a, function(v) return v * 2 end)", "[6,2,4]"},
        {"(function() t.o.y.z = 5 t.n = 1 return t end)()",
         ~s({"a":[3,1,2],"o":{"x":1,"y":{"z":5}},"s":"t","n":1})},
        {"(function() pcall(function() local _ = t.o.x error('boom') end) return t end)()",
         ~s({"a":[3,1,2],"o":{"x":1,"y":{"z":2}},"s":"t"})},
        {"(function() t.s = nil return t end)()", ~s({"a":[3,1,2],"o":{"x":1,"y":{"z":2}}})}
      ]

      for {expression, expected} <- cases do
        source = "local t = json.decode(res.body)\nreturn json.encode(#{expression})"
        assert result(source, body) == expected, expression
      end
    end

    test "json.decode refuses text after the value, a cut value and a bad byte" do
      for text <- ["[1] x", "{\"a\": [1, 2", "[1, ]", "{\"a\" 1}", <<?", 0xFF, ?">>] do
        assert {:error, :script_error, "line 1: json.decode: " <> _} =
                 capture(fn -> run("return json.decode(res.body)", text) end),
               inspect(text)
      end
    end
  end

  describe "errors" do
    test "goto and labels are refused at save with their line, never a crash" do
      for source <- [
            "local i = 0\n::top:: i = i + 1\nif i < 3 then goto top end",
            "for i = 1, 2 do\n  goto continue\n  ::continue::\nend"
          ] do
        assert {:error, [message]} =
                 Script.init(%{
                   "direction" => "response",
                   "language" => "lua",
                   "source" => source
                 })

        assert message =~ "line 2: goto and labels are not supported"
      end

      assert Lua.check("local goto_count = 1") == :ok
    end

    test "a runtime error skips with its line" do
      assert {:error, :script_error, "line 3: " <> message} =
               capture(fn -> run("local a = 1\nlocal t = nil\nreturn t.field") end)

      assert message =~ "field"
    end

    test "calling an undefined function names the line of the call, not line 1" do
      assert {:error, :script_error,
              "line 3: attempt to call a nil value (a function that is not defined: " <>
                "is its name misspelled?)"} =
               capture(fn -> run("local a = 1\n\nreturn mapddd(a)") end)

      source = "local function f(x)\n  local y = 1\n  return nofn(x)\nend\n\nreturn f(1)"
      assert {:error, :script_error, "line 3: " <> _} = capture(fn -> run(source) end)

      assert {:error, :script_error, "line 3: " <> _} =
               capture(fn -> run("local n = 5\n\nreturn n(1)") end)
    end

    test "error() inside a function names the function's line" do
      source =
        "local function check(x)\n  if not x then\n    error('no x')\n  end\nend\ncheck(nil)"

      assert {:error, :script_error, "line 3: no x"} = capture(fn -> run(source) end)
    end

    test "a table json.encode cannot write is an error in the script" do
      for {expression, message} <- [
            {"{f = function() end}", "a function cannot be written as JSON"},
            {"(function() local t = {} t.self = t return t end)()", "nesting deeper than 512"},
            {"{[true] = 1}", "boolean cannot be a JSON object key"}
          ] do
        assert {:error, :script_error, "line 1: json.encode: " <> got} =
                 capture(fn -> run("return json.encode(#{expression})") end)

        assert got =~ message
      end
    end
  end

  describe "sandbox" do
    test "the removed globals are nil, and os holds only its date functions" do
      for path <- Lua.removed_globals(), path != ["os"] do
        expression = Enum.join(path, ".")

        assert result("return tostring(#{expression} == nil)") == "true",
               "#{expression} is not nil"
      end

      assert result(
               "local ks = {} for k in pairs(os) do ks[#ks + 1] = k end table.sort(ks) return table.concat(ks, \",\")"
             ) == "clock,date,difftime,time"

      for name <- ~w(execute exit getenv remove rename tmpname) do
        assert result("return tostring(os.#{name} == nil)") == "true", "os.#{name} is not nil"
      end

      assert result(~s{return tostring(("x").dump == nil)}) == "true"
      assert result("return tostring(rawget(_G, 'print') == nil)") == "true"
      # Luerl's eprint writes to the node's standard output.
      assert result("return tostring(rawget(_G, 'eprint') == nil)") == "true"
    end

    test "string.gmatch iterates matches; Luerl's own refuses every call" do
      # A set with ^, an escaped -, a class, captures, positions and
      # empty matches, as Lua 5.4 gives them.
      assert encode(
               ~s|(function() local t = {} for w in string.gmatch("a-b/c", "[^-/]+") do t[#t + 1] = w end return t end)()|
             ) ==
               ~s(["a","b","c"])

      assert encode(
               ~s|(function() local t = {} for w in ("2026-10-21"):gmatch("[^%-]+") do t[#t + 1] = w end return t end)()|
             ) ==
               ~s(["2026","10","21"])

      assert encode(
               ~s|(function() local t = {} for k, v in string.gmatch("a=1, b=2", "(%w+)=(%w+)") do t[#t + 1] = k .. v end return t end)()|
             ) ==
               ~s(["a1","b2"])

      assert encode(
               ~s|(function() local t = {} for p in string.gmatch("abc", "()b") do t[#t + 1] = p end return t end)()|
             ) ==
               ~s([2])

      assert encode(
               ~s|(function() local t = {} for w in string.gmatch("a,,b", "[^,]*") do t[#t + 1] = w end return t end)()|
             ) ==
               ~s(["a","","b"])

      assert encode(
               ~s|(function() local t = {} for w in string.gmatch("^a^b", "^%a") do t[#t + 1] = w end return t end)()|
             ) ==
               ~s(["^a","^b"])

      assert {:error, :script_error, "line 1: bad argument" <> _} =
               capture(fn -> run("return string.gmatch({}, 'a')") end)
    end

    test "a local function can call itself" do
      # Luerl compiles `local function f` as two `local f`s, the body
      # seeing the first, nil one; `Lua.prepare/1` compiles it as Lua does.
      assert encode(
               """
               (function()
                 local function depth(v)
                   if type(v) ~= "table" then return 0 end
                   local deepest = 0
                   for _, child in pairs(v) do
                     deepest = math.max(deepest, depth(child))
                   end
                   return deepest + 1
                 end
                 return depth(payload)
               end)()
               """,
               ~s({"a": {"b": {"c": 1}}, "d": [1]})
             ) == "3"

      assert result(
               "local function f(n) if n > 0 then return f(n - 1) end return 'done' end return f(3)"
             ) ==
               "done"
    end

    test "what is left is the safe library" do
      assert encode("arr(string.upper('a'), math.floor(2.5), table.concat({1, 2}, '-'))") ==
               ~s(["A",2,"1-2"])
    end

    test "the step's time left in its context is the sandbox's limit" do
      opts = init!("while true do end")

      {elapsed, result} =
        :timer.tc(fn ->
          capture(fn -> ScriptStep.run("{}", opts, Map.put(@context, :time_left_ms, 500)) end)
        end)

      assert {:error, :timeout, message} = result
      assert message =~ "500 ms"
      assert elapsed >= 500_000 and elapsed < 1_500_000
    end

    test "a Script step can be stopped" do
      assert ScriptStep.flag(:stoppable?, init!("return 1"))
    end

    test "while true do end fails with timeout near the limit" do
      {elapsed, result} =
        :timer.tc(fn -> capture(fn -> run("while true do end", "{}", timeout_ms: 300) end) end)

      assert {:error, :timeout, _} = result
      assert elapsed >= 300_000 and elapsed < 1_000_000
      assert Sandbox.timeout_ms() == 10_000
    end

    # A small heap and a long timeout, so the memory limit is what stops
    # them however loaded the machine is.
    @bomb_limits [max_heap_words: 4 * 1024 * 1024, timeout_ms: 30_000]

    test "a string bomb is killed by the memory limit" do
      assert {:error, :script_error, "the script went over its memory limit and was stopped"} =
               capture(fn ->
                 run("local s = 'x' while true do s = s .. s end", "{}", @bomb_limits)
               end)
    end

    test "a table bomb is killed by the memory limit" do
      source = "local t = {} local i = 0 while true do i = i + 1 t[i] = {i, i, i} end"

      assert {:error, :script_error, "the script went over its memory limit and was stopped"} =
               capture(fn -> run(source, "{}", @bomb_limits) end)
    end

    test "library calls that would build one huge string are refused before they do" do
      for {source, name} <- [
            {"return string.rep('x', 1e12)", "string.rep"},
            {"return ('x'):rep(1e12)", "string.rep"},
            {"return string.rep('', 1e12)", "string.rep"},
            # A count written as a string is read as Luerl reads it, every
            # Lua numeral form included.
            {"return string.rep('x', '1e12')", "string.rep"},
            {"return string.rep('x', ' 1e12 ')", "string.rep"},
            {"return string.rep('x', '1000000000000.0')", "string.rep"},
            {"return string.rep('x', '0x10000000000')", "string.rep"},
            {"return ('x'):rep('1e12')", "string.rep"},
            {"local s = string.rep('x', 2^20) local t = {} for i = 1, 100 do t[i] = s end " <>
               "return table.concat(t, '', '1.0')", "table.concat"},
            {"local s = string.rep('x', 2^20) local t = {} for i = 1, 100 do t[i] = s end " <>
               "return table.concat(t)", "table.concat"},
            {"local s = string.rep('x', 2^16) return string.gsub(s, '', s)", "string.gsub"},
            {"local s = string.rep('x', 2^16) " <>
               "return string.gsub(s, '.', function() return s end)", "string.gsub"},
            {"local s = string.rep('x', 2^20) local t = {} for i = 1, 100 do t[i] = s end " <>
               "return string.format(string.rep('%s', 100), table.unpack(t))", "string.format"},
            {"local s = string.rep('x', 2^20) local t = {} for i = 1, 100 do t[i] = s end " <>
               "return json.encode(t)", "json.encode"}
          ] do
        assert {:error, :script_error, "" <> message} =
                 capture(fn -> run(source, "{}", max_heap_words: 4 * 1024 * 1024) end)

        assert message =~ name, "#{source}: #{message}"
      end

      # Below the cap they work as Lua's own.
      assert result("return string.rep('ab', 3, ',')") == "ab,ab,ab"
      assert result("return string.rep('ab', '3.0')") == "ababab"
      assert result("return string.rep('ab', '0x2')") == "abab"
      assert result("return table.concat({'a', 'b', 'c'}, '', '2.0')") == "bc"
      assert result("return (string.gsub('hello', 'l', {l = 'L'}))") == "heLLo"
      assert result("return (string.gsub('abc', '%w', '%0%0'))") == "aabbcc"
      assert result("return string.format('%s=%d', 'a', 1)") == "a=1"
    end

    test "a global one call sets is gone in the next" do
      source =
        "counter = (counter or 0) + 1\nseen = seen or json.decode(res.body).v\n" <>
          "return json.encode(arr(counter, seen))"

      opts = init!(source)

      for v <- ["first", "second"] do
        assert {:ok, out, _} = ScriptStep.run(~s({"v": "#{v}"}), opts, @json_context)
        assert out == ~s([1,"#{v}"])
      end
    end

    test "a script cannot change what the next call's helpers or library do" do
      opts =
        init!("""
        if json.decode(res.body).poison then string.upper = nil; obj = nil; return 'poisoned' end
        return json.encode(obj('upper', string.upper('a')))
        """)

      assert {:ok, "poisoned", _} = ScriptStep.run(~s({"poison": true}), opts, @context)
      assert {:ok, ~s({"upper":"A"}), _} = ScriptStep.run(~s({}), opts, @json_context)
    end

    test "many calls at once each get their own answer" do
      opts =
        init!(
          "local payload = json.decode(res.body)\n" <>
            "return json.encode(map(payload.items, function(x) " <>
            "return obj('n', x * 2, 'who', payload.who) end))"
        )

      results =
        1..64
        |> Task.async_stream(
          fn i ->
            body = Jason.encode!(%{"who" => i, "items" => Enum.to_list(1..i)})
            {i, ScriptStep.run(body, opts, @context)}
          end,
          max_concurrency: 32,
          timeout: :infinity
        )
        |> Enum.map(fn {:ok, result} -> result end)

      for {i, {:ok, out, _summary}} <- results do
        assert Jason.decode!(out) == Enum.map(1..i, &%{"n" => &1 * 2, "who" => i})
      end

      assert length(results) == 64
    end

    test "the heap limit scales with the body and has a floor" do
      # The limit is sized from the bodies and the variables a call gets.
      assert Sandbox.input_bytes(%{req: %{body: "abc"}, res: nil, vars: %{}}) == 3

      assert Sandbox.input_bytes(%{
               req: %{body: "abc"},
               res: %{body: "de"},
               vars: %{"big" => String.duplicate("x", 1_000), "n" => 1}
             }) == 3 + 2 + 1_000 + :erlang.external_size(1)

      # The step outputs, input and context a call gets count too: a
      # script that decodes a large earlier step's output is sized to it.
      big = String.duplicate("y", 800_000)

      assert Sandbox.input_bytes(%{
               req: %{body: nil},
               res: nil,
               vars: %{},
               steps: %{"lookup" => %{"body" => big, "status" => 200}},
               input: %{"id" => "abc"},
               context: %{"request_id" => "r1"}
             }) == 800_000 + :erlang.external_size(200) + 3 + 2

      assert StepHeap.max_words(
               Sandbox.input_bytes(%{steps: %{"s" => %{"body" => big <> big <> big}}})
             ) ==
               2_400_000 * 16

      assert StepHeap.max_words(0) == 16 * 1024 * 1024
      assert StepHeap.max_words(2_000_000) == 32_000_000
      assert Sandbox.min_heap_words(10, 1_000_000) == 32_768
      assert Sandbox.min_heap_words(400_000, 1_000_000) == 100_000
      assert Sandbox.min_heap_words(10_000_000, 1_000_000) == 500_000
      # Built up front: a word per two bytes between the floor and
      # 1,048,576 words, a word per four bytes once that is more.
      # A small body: twelve words per byte between the two floors.
      assert Sandbox.presized_words(10) == 32_768
      assert Sandbox.presized_words(5_000) == 60_000
      assert Sandbox.presized_words(9_000) == 98_304
      assert Sandbox.presized_words(500_000) == 250_000
      assert Sandbox.presized_words(2_097_152) == 1_048_576
      assert Sandbox.presized_words(4_000_000) == 1_048_576
      assert Sandbox.presized_words(10_000_000) == 2_500_000

      # No step down where one rule hands over to the next: at the floor
      # (2,730 bytes), at 8 KB and at 2 MB and 4 MB.
      for edge <- [2_730, 8_192, 2_097_152, 4_194_304], bytes <- (edge - 2)..(edge + 2) do
        assert Sandbox.presized_words(bytes + 1) >= Sandbox.presized_words(bytes)
        assert Sandbox.presized_words(bytes + 1) - Sandbox.presized_words(bytes) <= 12
      end

      assert Sandbox.min_heap_words(10, 40_000) == 20_000
    end
  end

  describe "cache" do
    setup do
      name = :"script_cache_#{System.unique_integer([:positive])}"
      # A stamp per use, so the order of uses within the test counts.
      start_supervised!({Cache, name: name, max_entries: 2, stamp_interval_ms: 0})
      %{cache: name}
    end

    defp sandbox(source, body, cache),
      do:
        Sandbox.run(
          source,
          Settings.hash(source),
          %{req: %{}, res: %{body: body}, vars: %{}, mode: :string},
          cache: cache
        )

    test "a script is prepared once and its state reused", %{cache: cache} do
      source = "return 'prepared'"
      hash = Settings.hash(source)

      assert {:ok, "prepared", nil} = sandbox(source, "{}", cache)
      assert Cache.hashes(cache) == [hash]

      # Swap the cached state for another script's: the next call runs the
      # cached one, so it is not prepared again.
      {:ok, other} = Lua.prepare("return 'from the cache'")
      :persistent_term.put(Cache.key(cache, hash), other)
      assert {:ok, "from the cache", nil} = sandbox(source, "{}", cache)
    end

    test "the least recently used entries are evicted above the bound", %{cache: cache} do
      [a, b, c] = for n <- 1..3, do: "return '#{n}'"

      assert {:ok, "1", nil} = sandbox(a, "{}", cache)
      assert {:ok, "2", nil} = sandbox(b, "{}", cache)
      # Use a again, so b is now the least recently used.
      assert {:ok, "1", nil} = sandbox(a, "{}", cache)
      assert {:ok, "3", nil} = sandbox(c, "{}", cache)
      _ = :sys.get_state(cache)

      hashes = Cache.hashes(cache)
      assert length(hashes) == 2
      assert Settings.hash(a) in hashes
      assert Settings.hash(c) in hashes
    end

    test "an evicted state, and a cleared cache's, leave no persistent term", %{cache: cache} do
      [a, b, c] = for n <- 1..3, do: "return '#{n}'"
      for source <- [a, b, c], do: sandbox(source, "{}", cache)
      _ = :sys.get_state(cache)

      kept = for {{Cache, ^cache, hash}, _} <- :persistent_term.get(), is_binary(hash), do: hash
      assert Enum.sort(kept) == Enum.sort(Cache.hashes(cache))
      assert length(kept) == 2

      Cache.clear(cache)

      assert for({{Cache, ^cache, hash}, _} <- :persistent_term.get(), is_binary(hash), do: hash) ==
               []
    end

    test "a stopped cache takes its states with it", %{cache: cache} do
      sandbox("return 'kept'", "{}", cache)
      _ = :sys.get_state(cache)
      stop_supervised!(Cache)

      assert for({{Cache, ^cache, hash}, _} <- :persistent_term.get(), is_binary(hash), do: hash) ==
               []
    end

    test "without the cache process a script still runs, uncached" do
      assert {:ok, "5", nil} = sandbox("return '5'", "{}", :no_such_script_cache)
    end
  end

  describe "cache per tenant" do
    setup do
      name = :"script_cache_#{System.unique_integer([:positive])}"
      limits = %{"a" => 1, "b" => 2}

      start_supervised!(
        {Cache, name: name, max_entries: &Map.get(limits, &1, 3), stamp_interval_ms: 0}
      )

      %{cache: name}
    end

    defp fetch(source, cache, owner) do
      {:ok, _prepared} = Cache.fetch(Settings.hash(source), source, cache, owner)
      _ = :sys.get_state(cache)
      :ok
    end

    defp states(cache),
      do: for({{Cache, ^cache, hash}, _} <- :persistent_term.get(), is_binary(hash), do: hash)

    test "a tenant evicts only its own entries, under its own limit", %{cache: cache} do
      [x, y, z] = for n <- 1..3, do: "return '#{n}'"

      fetch(x, cache, "b")
      fetch(y, cache, "b")
      fetch(x, cache, "a")
      fetch(y, cache, "a")
      fetch(z, cache, "a")

      assert Cache.hashes(cache, "a") == [Settings.hash(z)]

      assert Enum.sort(Cache.hashes(cache, "b")) ==
               Enum.sort([Settings.hash(x), Settings.hash(y)])
    end

    test "a state two tenants share stays until the last of them drops it", %{cache: cache} do
      [x, y] = for n <- 1..2, do: "return '#{n}'"

      fetch(x, cache, "a")
      fetch(x, cache, "c")
      fetch(y, cache, "a")

      # Evicted for a, still named by c.
      assert Cache.hashes(cache, "a") == [Settings.hash(y)]
      assert Settings.hash(x) in states(cache)

      for n <- 3..5, do: fetch("return '#{n}'", cache, "c")
      refute Settings.hash(x) in states(cache)
      assert Enum.sort(states(cache)) == Enum.sort(Cache.hashes(cache))
    end

    test "a step's run is kept under its tenant", %{cache: cache} do
      opts = init!("return 'mine'")

      assert {:ok, "mine", _} =
               ScriptStep.run("{}", opts, Map.put(@context, :tenant_id, "b"), cache: cache)

      _ = :sys.get_state(cache)

      assert Cache.hashes(cache, "b") == [opts.hash]
      assert Cache.hashes(cache, nil) == []
    end
  end

  defp capture(fun) do
    {result, _log} = with_log(fun)
    result
  end

  # Records of a few fields, keys out of alphabetical order, the whole over
  # 1,024 bytes so that json.decode leaves the array lazy.
  defp records_text(count) do
    records =
      Enum.map_join(1..count, ",", fn i ->
        ~s({"id":#{i},"name":"n #{i}","tags":["a"],"z":1,"a":2})
      end)

    "[" <> records <> "]"
  end
end
