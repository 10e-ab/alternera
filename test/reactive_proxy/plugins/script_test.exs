defmodule ReactiveProxy.Plugins.ScriptTest do
  @moduledoc """
  The Script plugin: settings, the JSON ↔ Lua mapping (each row of the
  table in `Script.Lua` round-trips), the helpers, errors with their line,
  and the sandbox — the removed globals, the time limit, the memory limit
  and the size guards, no state carried from one call to the next, the
  prepared-state cache, and many calls at once.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias ReactiveProxy.Plugins
  alias ReactiveProxy.Plugins.Script
  alias ReactiveProxy.Plugins.Script.Cache
  alias ReactiveProxy.Plugins.Script.Lua
  alias ReactiveProxy.Plugins.Script.Sandbox
  alias ReactiveProxy.Plugins.Script.Settings

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "script",
    step: 2,
    phase: :response_body
  }

  defp init!(source, direction \\ "response") do
    assert {:ok, opts} =
             Script.init(%{"direction" => direction, "language" => "lua", "source" => source})

    opts
  end

  defp run(source, body \\ "{}", limits \\ []),
    do: Script.run(body, init!(source), @context, limits)

  # The new body, decoded, so assertions read as JSON.
  defp result(source, body \\ "{}") do
    assert {:ok, out, %{time_us: time}} = run(source, body)
    assert is_integer(time) and time >= 0
    out
  end

  describe "settings" do
    test "is registered under the id script, free" do
      assert {:ok, Script} = Plugins.fetch("script")
      assert %{id: "script", name: "Script", feature: nil} = Script.__plugin__()
    end

    test "prepare into plain data: direction, source and its hash" do
      source = "return payload"
      opts = init!(source, "request")

      assert opts == %{
               direction: :request,
               source: source,
               hash: :sha256 |> :crypto.hash(source) |> Base.encode16(case: :lower)
             }

      assert Script.requirements(opts) == [:request_body]
      assert Script.requirements(init!(source, "response")) == [:response_body]
    end

    test "a step without a source asks for no phase and skips" do
      assert {:ok, %{source: nil} = opts} = Script.init(%{"direction" => "response"})
      assert Script.requirements(opts) == []
      assert {:skip, :no_script} = Script.response_body("{}", opts, @context)
      assert {:ok, %{source: nil}} = Script.init(%{"direction" => "request", "source" => "  "})
    end

    test "refuse another language, a missing direction, unknown keys" do
      assert {:error, [~s(Script language must be "lua", got "js")]} =
               Script.init(%{"direction" => "request", "language" => "js", "source" => "x=1"})

      assert {:error, ["Script needs a direction: request or response"]} =
               Script.init(%{"language" => "lua"})

      assert {:error, ["Unknown Script setting(s): code"]} =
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
      assert Enum.map(schema, & &1.key) == ~w(direction language source)
      by_key = Map.new(schema, &{&1.key, &1})

      for direction <- by_key["direction"].values, language <- by_key["language"].values do
        assert {:ok, _} =
                 Script.init(%{
                   "direction" => direction,
                   "language" => language,
                   "source" => "return payload"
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

  describe "JSON in Lua and back" do
    test "return payload round-trips the body, key order and all" do
      body =
        ~s({"z":1,"a":{"y":[],"b":{},"c":[{"k":null}]},"m":-9223372036854775808,) <>
          ~s("M":9223372036854775807,"f":1.5,"e":1.0e300,"s":"åäö – ✓ 😀","t":true,"F":false})

      assert result("return payload", body) == body
    end

    test "objects, arrays and null have their Lua shapes" do
      source = """
      return arr(
        type(payload.o), getmetatable(payload.o) == json.object,
        type(payload.a), getmetatable(payload.a) == json.array, #payload.a,
        payload.n == json.null, payload.n ~= nil, payload.missing == nil,
        math.type(payload.i), math.type(payload.f), tostring(json.null))
      """

      body = ~s({"o": {}, "a": [1, 2, 3], "n": null, "i": 7, "f": 7.5})

      assert result(source, body) ==
               ~s(["table",true,"table",true,3,true,true,true,"integer","float","null"])
    end

    test "{} and [] keep their kind, inside and outside the payload" do
      assert result("return payload", ~s({"a":{},"b":[]})) == ~s({"a":{},"b":[]})
      assert result("return {}") == "{}"
      assert result("return arr()") == "[]"
      assert result("return setmetatable({}, json.array)") == "[]"
      assert result("return {payload.a, payload.b}", ~s({"a":{},"b":[]})) == "[{},[]]"
    end

    test "plain tables: 1..n is an array, anything else an object" do
      assert result("return {1, 2, 3}") == "[1,2,3]"
      assert result("return {[1] = 'a', [3] = 'c'}") == ~s({"1":"a","3":"c"})
      assert result("return {a = 1}") == ~s({"a":1})
      assert result("return {1, x = 2}") == ~s({"1":1,"x":2})
    end

    test "keys a script adds come after the body's own" do
      assert result("payload.new = 1; payload.a = nil; return payload", ~s({"c":1,"a":2,"b":3})) ==
               ~s({"c":1,"b":3,"new":1})
    end

    test "64-bit integers, floats and unicode strings" do
      assert result("return 9007199254740993") == "9007199254740993"
      assert result("return math.maxinteger") == "9223372036854775807"
      assert result("return math.mininteger") == "-9223372036854775808"
      assert result("return 0.1 + 0.2") == "0.30000000000000004"
      assert result("return 7 // 2") == "3"
      assert result("return 'åäö ✓'") == ~s("åäö ✓")
      assert result("return payload.s .. '!'", ~s({"s": "日本"})) == ~s("日本!")

      assert result("return payload.big + 1", ~s({"big": 9223372036854775806})) ==
               "9223372036854775807"
    end

    test "strings, numbers and booleans are results too" do
      assert result("return 'text'") == ~s("text")
      assert result("return 42") == "42"
      assert result("return false") == "false"
      assert result("return json.null") == "null"
    end

    test "a JSON object with a key twice keeps its first value" do
      assert result("return payload.a", ~s({"a": 1, "a": 2})) == "1"
    end
  end

  describe "helpers" do
    test "obj keeps argument order and a nil value as null, trailing nils included" do
      assert result(~s{return obj("b", 1, "a", nil, "c", 3)}) == ~s({"b":1,"a":null,"c":3})
      assert result(~s{return obj("a", 1, "b", nil, "c", nil)}) == ~s({"a":1,"b":null,"c":null})
      assert result(~s{local x return obj("only", x)}) == ~s({"only":null})
      assert result("return obj()") == "{}"
      assert result(~s{return obj(1, "one")}) == ~s({"1":"one"})
    end

    test "obj with a missing source field keeps the key, as DataWeave does" do
      assert result(~s{return obj("id", payload.Id, "name", payload.Name)}, ~s({"Id": 1})) ==
               ~s({"id":1,"name":null})
    end

    test "obj refuses an odd number of arguments and a table key" do
      assert {:skip, "error: line 1: obj: keys and values must come in pairs" <> _} =
               capture(fn -> run(~s{return obj("a", 1, "b")}) end)

      assert {:skip, "error: line 1: obj: a key must be a string"} =
               capture(fn -> run("return obj({}, 1)") end)
    end

    test "arr builds an array, nil as null, trailing nils included" do
      assert result("return arr(1, 'two', 3.5)") == ~s([1,"two",3.5])
      assert result("return arr(1, nil, nil)") == "[1,null,null]"
      assert result("return arr(nil)") == "[null]"
    end

    test "map calls fn with element and index, and drops nil results" do
      source = """
      return map(payload, function(x, i)
        if x % 2 == 0 then return nil end
        return obj("x", x, "i", i)
      end)
      """

      assert result(source, "[1, 2, 3, 4, 5]") ==
               ~s([{"x":1,"i":1},{"x":3,"i":3},{"x":5,"i":5}])

      assert result("return map(payload, function(x) return nil end)", "[1, 2]") == "[]"
      assert result("return map(payload, function(x) return x end)", "[]") == "[]"
    end

    test "map refuses what is not a table and a function" do
      assert {:skip, "error: line 1: map: expects a table and a function"} =
               capture(fn -> run("return map(1, 2)") end)
    end

    test "json.decode and json.encode, for string fields holding JSON" do
      body = ~s({"inner": "{\\"b\\": [1, {}], \\"a\\": null}"})

      assert result("return json.decode(payload.inner)", body) == ~s({"b":[1,{}],"a":null})

      assert result("return json.encode(payload)", ~s({"z":1,"a":[]})) ==
               ~s("{\\"z\\":1,\\"a\\":[]}")

      assert {:skip, "error: line 1: json.decode: " <> _} =
               capture(fn -> run("return json.decode('{nope')") end)
    end
  end

  describe "errors" do
    test "a runtime error skips with its line" do
      assert {:skip, "error: line 3: " <> message} =
               capture(fn -> run("local a = 1\nlocal t = nil\nreturn t.field") end)

      assert message =~ "field"
    end

    test "error() inside a function names the function's line" do
      source =
        "local function check(x)\n  if not x then\n    error('no x')\n  end\nend\ncheck(payload.x)"

      assert {:skip, "error: line 3: no x"} = capture(fn -> run(source) end)
    end

    test "a body that is not JSON skips before the script runs" do
      assert {:skip, :not_json} = run("error('never')", "<xml/>")
    end

    test "a script that returns nothing leaves the body as it was" do
      assert {:skip, :no_result} = run("local x = 1")
      assert {:skip, :no_result} = run("return nil")
    end

    test "a result that cannot be JSON is the step's failure" do
      assert_raise ArgumentError, ~r/a function cannot be written as JSON/, fn ->
        run("return {f = function() end}")
      end

      assert_raise ArgumentError, ~r/nesting deeper than 512 levels/, fn ->
        run("local t = {} t.self = t return t")
      end

      assert_raise ArgumentError, ~r/boolean cannot be a JSON object key/, fn ->
        run("return {[true] = 1}")
      end
    end
  end

  describe "sandbox" do
    test "the removed globals are nil" do
      for path <- Lua.removed_globals() do
        expression = Enum.join(path, ".")
        assert result("return #{expression} == nil") == "true", "#{expression} is not nil"
      end

      assert result(~s{return ("x").dump == nil}) == "true"
      assert result("return _G.os == nil and rawget(_G, 'print') == nil") == "true"
    end

    test "what is left is the safe library" do
      assert result("return arr(string.upper('a'), math.floor(2.5), table.concat({1, 2}, '-'))") ==
               ~s(["A",2,"1-2"])
    end

    test "while true do end skips with :timeout near the limit" do
      {elapsed, result} =
        :timer.tc(fn -> capture(fn -> run("while true do end", "{}", timeout_ms: 300) end) end)

      assert result == {:skip, :timeout}
      assert elapsed >= 300_000 and elapsed < 1_000_000
      assert Sandbox.timeout_ms() == 1_000
    end

    # A small heap and a long timeout, so the memory limit is what stops
    # them however loaded the machine is.
    @bomb_limits [max_heap_words: 4 * 1024 * 1024, timeout_ms: 30_000]

    test "a string bomb is killed by the memory limit" do
      assert {:skip, :memory_limit} =
               capture(fn ->
                 run("local s = 'x' while true do s = s .. s end", "{}", @bomb_limits)
               end)
    end

    test "a table bomb is killed by the memory limit" do
      source = "local t = {} local i = 0 while true do i = i + 1 t[i] = {i, i, i} end"
      assert {:skip, :memory_limit} = capture(fn -> run(source, "{}", @bomb_limits) end)
    end

    test "library calls that would build one huge string are refused before they do" do
      for {source, name} <- [
            {"return string.rep('x', 1e12)", "string.rep"},
            {"return ('x'):rep(1e12)", "string.rep"},
            {"return string.rep('', 1e12)", "string.rep"},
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
        assert {:skip, "error: " <> message} =
                 capture(fn -> run(source, "{}", max_heap_words: 4 * 1024 * 1024) end)

        assert message =~ name, "#{source}: #{message}"
      end

      # Below the cap they work as Lua's own.
      assert result("return string.rep('ab', 3, ',')") == ~s("ab,ab,ab")
      assert result("return (string.gsub('hello', 'l', {l = 'L'}))") == ~s("heLLo")
      assert result("return (string.gsub('abc', '%w', '%0%0'))") == ~s("aabbcc")
      assert result("return string.format('%s=%d', 'a', 1)") == ~s("a=1")
    end

    test "a result that repeats one long string past the cap is refused" do
      source =
        "local s = string.rep('x', 2^20) local t = {} for i = 1, 100 do t[i] = s end return t"

      assert {:skip, :memory_limit} =
               capture(fn -> run(source, "{}", max_heap_words: 4 * 1024 * 1024) end)
    end

    test "a global one call sets is gone in the next" do
      source = "counter = (counter or 0) + 1\nseen = seen or payload.v\nreturn arr(counter, seen)"
      opts = init!(source)

      for v <- ["first", "second"] do
        assert {:ok, out, _} = Script.response_body(~s({"v": "#{v}"}), opts, @context)
        assert out == ~s([1,"#{v}"])
      end
    end

    test "a script cannot change what the next call's helpers or library do" do
      opts =
        init!("""
        if payload.poison then string.upper = nil; obj = nil; return 'poisoned' end
        return obj('upper', string.upper('a'))
        """)

      assert {:ok, ~s("poisoned"), _} = Script.response_body(~s({"poison": true}), opts, @context)
      assert {:ok, ~s({"upper":"A"}), _} = Script.response_body(~s({}), opts, @context)
    end

    test "many calls at once each get their own answer" do
      opts =
        init!(
          "return map(payload.items, function(x) return obj('n', x * 2, 'who', payload.who) end)"
        )

      results =
        1..64
        |> Task.async_stream(
          fn i ->
            body = Jason.encode!(%{"who" => i, "items" => Enum.to_list(1..i)})
            {i, Script.response_body(body, opts, @context)}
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
      assert Sandbox.max_heap_words(0) == 16 * 1024 * 1024
      assert Sandbox.max_heap_words(2_000_000) == 32_000_000
      assert Sandbox.min_heap_words(10, 1_000_000) == 4_096
      assert Sandbox.min_heap_words(100_000, 1_000_000) == 200_000
      assert Sandbox.min_heap_words(10_000_000, 1_000_000) == 500_000
    end
  end

  describe "cache" do
    setup do
      name = :"script_cache_#{System.unique_integer([:positive])}"
      start_supervised!({Cache, name: name, max_entries: 2})
      %{cache: name}
    end

    defp sandbox(source, body, cache),
      do: Sandbox.run(source, Settings.hash(source), body, cache: cache)

    test "a script is prepared once and its state reused", %{cache: cache} do
      source = "return 'prepared'"
      hash = Settings.hash(source)

      assert {:ok, ~s("prepared")} = sandbox(source, "{}", cache)
      assert Cache.hashes(cache) == [hash]

      # Swap the cached state for another script's: the next call runs the
      # cached one, so it is not prepared again.
      {:ok, other} = Lua.prepare("return 'from the cache'")
      :ets.insert(cache, {hash, other, System.monotonic_time()})
      assert {:ok, ~s("from the cache")} = sandbox(source, "{}", cache)
    end

    test "the least recently used entries are evicted above the bound", %{cache: cache} do
      [a, b, c] = for n <- 1..3, do: "return #{n}"

      assert {:ok, "1"} = sandbox(a, "{}", cache)
      assert {:ok, "2"} = sandbox(b, "{}", cache)
      # Use a again, so b is now the least recently used.
      assert {:ok, "1"} = sandbox(a, "{}", cache)
      assert {:ok, "3"} = sandbox(c, "{}", cache)
      _ = :sys.get_state(cache)

      hashes = Cache.hashes(cache)
      assert length(hashes) == 2
      assert Settings.hash(a) in hashes
      assert Settings.hash(c) in hashes
    end

    test "without the cache process a script still runs, uncached" do
      assert {:ok, "5"} = sandbox("return 5", "{}", :no_such_script_cache)
    end
  end

  defp capture(fun) do
    {result, _log} = with_log(fun)
    result
  end
end
