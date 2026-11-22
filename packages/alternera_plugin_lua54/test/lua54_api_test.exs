defmodule AlterneraProxy.Plugins.Lua54ApiTest do
  @moduledoc """
  What the Lua 5.4 API promises beyond the framework's language contract
  (`docs/lua54.md`): cases as data, one runner. Each case is a source,
  where it runs and what the step must answer. How close the API is to
  Script's is measured by the Script conformance list in the proxy's
  tests (`test/alternera_proxy/plugins/lua54_conformance_test.exs`).
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Lua54
  alias AlterneraProxy.PluginWasmFramework.Language

  @tenant "lua54-api-test"
  @got %{"in" => "vars", "name" => "got"}
  @steps %{
    view:
      Map.merge(Location.empty_view(), %{
        steps: %{"auth" => %{"user" => "ann", "roles" => ["a", "b"]}}
      })
  }

  # {name, source, options, expectation}. Options: :settings (merged over
  # a request step on the body "kit body"), :phase, :message, :body_mib (a
  # body of that many MiB instead), :context. Each test runs in a tenant of
  # its own, so the store keys a case writes start missing.
  # The expectation is {:body, text} (the request body written), {:typed,
  # text, type} (written with that content type), {:got, value} (the
  # variable `got` written), :unchanged (nothing written), :skip, {:error,
  # type, message}, or {:fun, name}, a function of the result below.
  @cases [
    # Results
    {"a string replaces the body", ~s|return "new"|, [], {:body, "new"}},
    {"nil leaves the target", "return nil", [], :skip},
    {"a number for a body is refused, naming json.encode", "return 42", [],
     {:error, :invalid_result,
      "script must return a string (use json.encode(...) for JSON) or nil; got a number"}},
    {"a table for a body is refused", "return {}", [],
     {:error, :invalid_result,
      "script must return a string (use json.encode(...) for JSON) or nil; got a table"}},
    {"a second value sets the content type", ~s|return "x", "text/plain"|, [],
     {:typed, "x", "text/plain"}},
    {"a content type must be a string", ~s|return "x", 5|, [],
     {:error, :invalid_result,
      "the content type (the second value) must be a string or nil; got a number"}},
    {"a content type without a body is refused", ~s|return nil, "text/plain"|, [],
     {:error, :invalid_result,
      "a content type needs a body string: the script returned nil and a content type"}},
    {"json.encode's text is sent as JSON", ~s|return json.encode(obj("a", 1))|, [],
     {:typed, ~s({"a":1}), "application/json"}},
    {"json.encode's text on a JSON message keeps its type", ~s|return json.encode(obj("a", 1))|,
     [context: %{content_type: "application/vnd.kit+json"}], {:body, ~s({"a":1})}},
    {"a variable takes a table as JSON", ~s|return obj("a", arr(1, true, json.null), "b", "two")|,
     [settings: %{"target" => @got}],
     {:got, %Jason.OrderedObject{values: [{"a", [1, true, nil]}, {"b", "two"}]}}},
    {"a variable takes a string as it is", ~s|return "text"|, [settings: %{"target" => @got}],
     {:got, "text"}},
    {"a variable takes a number", "return 7", [settings: %{"target" => @got}], {:got, 7}},
    {"a function is not JSON", "return function() end", [settings: %{"target" => @got}],
     {:error, :invalid_result, "the returned value is not JSON: json.encode: a function cannot be written as JSON"}},
    {"outputs that are not a table are refused", "outputs = 5", [],
     {:error, :invalid_result, "outputs must be a table of names to values"}},

    # Bodies
    {"non-ASCII text round-trips", ~s|return req.body .. " ✓"|, [message: "grüße"],
     {:body, "grüße ✓"}},
    {"the body returned unchanged writes nothing, even when not UTF-8", "return req.body",
     [message: <<"bad ", 0xFF, 0xFE, " bytes">>], :unchanged},
    {"a body read is its size", "return tostring(#req.body)",
     [body_mib: 4, settings: %{"memory_limit" => %{"mode" => "flat", "mib" => 12}}],
     {:body, "4194304"}},
    {"a head-only step reads no body", "return tostring(req.body)",
     [phase: :request, settings: %{"reads_body" => false, "target" => @got}], {:got, "nil"}},

    # JSON and the builders
    {"decode then encode keeps key order", ~S|return json.encode(json.decode('{"z":1,"a":[1,2],"m":null}'))|,
     [], {:typed, ~S({"z":1,"a":[1,2],"m":null}), "application/json"}},
    {"floats are written as Script writes them", "return json.encode(arr(1.0, 0.1, 1e20, 2^53))",
     [], {:typed, "[1.0,0.1,1.0e20,9.007199254740992e15]", "application/json"}},
    {"an empty decoded array stays an array", ~S|return json.encode(json.decode('{"a":[],"b":{}}'))|,
     [], {:typed, ~S({"a":[],"b":{}}), "application/json"}},
    {"a bad JSON text names where", ~S|return json.decode('{"a":')|, [],
     {:error, :script_error, "line 1: json.decode: unexpected end of input"}},
    {"merge, map and omit_blank",
     ~S|return json.encode(merge(obj("a", 1), obj("b", map({1, 2}, function(x) return x * 2 end), "c", omit_blank(""))))|,
     [], {:typed, ~S({"a":1,"b":[2,4]}), "application/json"}},
    {"pairs walks keys in a fixed order",
     ~S|local t = {b = 1, a = 2, [2] = "x", [1] = "y"} local out = {} for k in pairs(t) do out[#out + 1] = tostring(k) end return table.concat(out, ",")|,
     [], {:body, "1,2,a,b"}},
    {"getmetatable of a decoded object is json.object",
     ~S|return tostring(getmetatable(json.decode('{"a":1}')) == json.object)|, [],
     {:body, "true"}},

    # Lua 5.4 itself
    {"numbers read as Lua 5.4 writes them", "return tostring(10 / 2) .. ' ' .. tostring(2^63) .. ' ' .. math.type(3)",
     [], {:body, "5.0 9.2233720368548e+18 integer"}},
    {"integers wrap at 64 bits", "return tostring(math.maxinteger + 1 == math.mininteger)", [],
     {:body, "true"}},
    {"load, io, os and string.dump are not there",
     "return tostring(load) .. tostring(io) .. tostring(os) .. tostring(string.dump) .. tostring(require)",
     [], {:body, "nilnilnilnilnil"}},

    # Errors
    {"an error names its line", "local a = 1\n\nerror(\"bad\")", [],
     {:error, :script_error, "line 3: bad"}},
    {"a call of nil names its line and the name", "local a = 1\n\nreturn nofn(a)", [],
     {:error, :script_error, "line 3: attempt to call a nil value (global 'nofn')"}},
    {"an API error in a tail call names the script's line", "local x = 1\nreturn map(1, 2)", [],
     {:error, :script_error, "line 2: map: expects a table and a function"}},
    {"a table as the error has no message of its own", "error({code = 1})", [],
     {:error, :script_error, "line 1: (error object is a table value)"}},
    {"fail without a status", ~s|fail("kit", "no status")|, [], {:fun, :failed_without_status}},
    {"pcall catches fail and reads its type",
     ~s|local ok, e = pcall(fail, "kit", "why") return tostring(ok) .. " " .. e.type .. " " .. e.message|,
     [], {:body, "false kit why"}},
    {"a store failure is caught by its type",
     ~s|local ok, e = pcall(store.get, 1, "k") return e.type|, [],
     {:body, "store_invalid_value"}},
    {"a store failure not caught fails the step", ~s|store.get(1, "k")|, [],
     {:error, "store_invalid_value", "a store name is text, got 1"}},
    {"deep recursion is a stack overflow when the memory limit leaves room for it",
     "local function f() return 1 + f() end return f()",
     [settings: %{"memory_limit" => %{"mode" => "flat", "mib" => 128}}],
     {:error, :script_error, "line 1: stack overflow"}},
    {"deep recursion under a small limit stops at the limit",
     "local function f() return 1 + f() end return f()", [], {:fun, :memory_limit}},

    # Store
    {"put with if_absent on a key that is there is false",
     ~s|store.put("s", "k", 1)\nlocal ok, why = store.put("s", "k", 2, obj("if_absent", true)) return tostring(ok) .. " " .. why|,
     [], {:body, "false store_key_exists"}},
    {"update increments",
     ~s|return tostring(store.update("s", "n", obj("mode", "increment", "by", 2, "create_if_missing", true)))|,
     [], {:body, "2"}},
    {"delete answers whether it deleted",
     ~s|store.put("s", "d", 1)\nreturn tostring(store.delete("s", "d")) .. "," .. tostring(store.delete("s", "d"))|,
     [], {:body, "true,false"}},
    {"list gives entries and whether more matched",
     ~s|store.put("l", "a", 1)\nstore.put("l", "b", 2)\nlocal entries, more = store.list("l", obj("limit", 1))\nreturn #entries .. " " .. tostring(more)|,
     [], {:body, "1 true"}},
    {"get gives the default for a miss", ~s|return store.get("s", "missing", "dflt")|, [],
     {:body, "dflt"}},
    {"get gives nil for a miss", ~s|return tostring(store.get("s", "missing"))|, [],
     {:body, "nil"}},
    {"a table survives the store, its keys in the store's order",
     ~s|store.put("s", "t", obj("b", 1, "a", arr(1, 2)))\nreturn json.encode(store.get("s", "t"))|,
     [], {:typed, ~s({"a":[1,2],"b":1}), "application/json"}},

    # Time, identifiers and random
    {"now is ISO 8601 in UTC", "return now()", [], {:fun, :iso_now}},
    {"now('ms') is the time of the call", "return tostring(now('ms'))", [], {:fun, :now_ms}},
    {"now with another format is refused", "return now('x')", [],
     {:error, :script_error, ~s|line 1: now: the format is "iso", "ms" or "unix"; got "x"|}},
    {"time.add moves ISO text", ~s|return time.add("2026-01-31T23:00:00+01:00", 90)|, [],
     {:body, "2026-01-31T22:01:30Z"}},
    {"time.add keeps milliseconds", ~s|return time.add("2026-01-01T00:00:00Z", 1.5)|, [],
     {:body, "2026-01-01T00:00:01.500Z"}},
    {"time.add moves a Unix number", "return tostring(time.add(1000, 60))", [], {:body, "1060"}},
    {"time.add refuses a Unix number past 64 bits", "return time.add(math.maxinteger, 1)", [],
     {:error, :script_error, "line 1: time.add: the number of seconds is out of range"}},
    {"time.add refuses a time without an offset", ~s|return time.add("2026-01-01T00:00:00", 1)|,
     [],
     {:error, :script_error,
      ~s|line 1: time.add: "2026-01-01T00:00:00" is not an ISO 8601 time (missing_offset)|}},
    {"uuid is a version 4 UUID", "return uuid()", [], {:fun, :uuid}},
    {"random.int stays in its range", "local n = random.int(3, 5) return tostring(n >= 3 and n <= 5)",
     [], {:body, "true"}},
    {"random.string uses its alphabet", ~s|return random.string(12, "ab")|, [],
     {:fun, :alphabet}},
    {"random.int refuses a range the wrong way round", "return random.int(5, 3)", [],
     {:error, :script_error, "line 1: random.int: expects two integers, min <= max"}},
    {"math.random differs between calls", "return tostring(math.random())", [], {:fun, :random}},

    # The rest of the globals
    {"err in a catch", "return err.type", [context: %{error: %{type: "upstream_failed"}}],
     {:body, "upstream_failed"}},
    {"steps are read only", ~s|steps.x = 1|, [],
     {:error, :script_error, "line 1: steps is read only: it holds what the earlier steps left"}},
    {"steps are read only at every level", ~s|local x = 1\nsteps.auth.roles[1] = "x"|,
     [context: @steps],
     {:error, :script_error, "line 2: steps is read only: it holds what the earlier steps left"}},
    {"steps read as data: pairs, #, ipairs and json.encode",
     ~S|local n = 0 for _ in pairs(steps.auth) do n = n + 1 end
     local r = {} for _, v in ipairs(steps.auth.roles) do r[#r + 1] = v end
     return n .. " " .. #steps.auth.roles .. " " .. table.concat(r, ",") .. " " .. json.encode(steps)|,
     [context: @steps], {:body, ~s(2 2 a,b {"auth":{"roles":["a","b"],"user":"ann"}})}},
    {"map and merge read through steps",
     ~S|return json.encode(merge(steps.auth, obj("roles", map(steps.auth.roles, function(r) return r:upper() end))))|,
     [context: @steps], {:typed, ~s({"roles":["A","B"],"user":"ann"}), "application/json"}},
    {"a script's own memory error is a script error", ~s|error("not enough memory", 0)|, [],
     {:error, :script_error, "not enough memory"}},
    {"log answers nothing", ~s|log("a", 1)\nreturn "logged"|, [], {:body, "logged"}},
    {"json.encode's options are not here yet", ~s|return json.encode({}, {})|, [],
     {:error, :script_error,
      "line 1: json.encode: options are not available in Lua 5.4 yet; encode the value as it is"}}
  ]

  for {name, source, options, expectation} <- @cases do
    @source source
    @options options
    @expectation expectation
    test name do
      options = Keyword.put(@options, :tenant, "#{@tenant}-#{System.unique_integer([:positive])}")
      check(run(@source, options), @expectation)
    end
  end

  test "a syntax error is refused on save with its line" do
    assert {:error, [message]} =
             Lua54.init(%{"direction" => "request", "source" => "local a = 1\n\nlocal = 2"})

    assert message =~ "Lua 5.4 does not compile: line 3: <name> expected near '='"
  end

  test "the check answers the line and message for the editor" do
    language = Lua54.language()
    assert :ok = Language.check(language, "return 1")
    assert {:error, [line]} = Language.check(language, "return 1\n)")
    assert line =~ ~r/^line 2: /
  end

  test "pipeline.call: the callee's body is the step's own from then on" do
    run = fn target, state, _time_left ->
      send(self(), {:called, target})
      {{:ok, %{view: %{}, current: "from callee", result: "done"}}, state}
    end

    source = """
    local before = req.body
    local result = pipeline.call("c", obj("n", 1))
    return before .. "/" .. result .. "/" .. req.body
    """

    result = run(source, context: %{call_pipeline: %{run: run, state: nil}})

    assert_received {:called, {"c", %{"n" => 1}}}
    check(result, {:body, "kit body/done/from callee"})
  end

  ## Running and checking

  defp run(source, options) do
    settings =
      Map.merge(%{"direction" => "request", "source" => source}, options[:settings] || %{})

    phase = options[:phase] || :request_body

    message =
      case phase do
        :request -> %{method: "GET", path: "/kit", headers: [], query_string: ""}
        _body -> body(options)
      end

    context =
      PluginTest.context(
        Map.merge(
          %{
            phase: phase,
            side: PluginTest.side_of(phase),
            tenant_id: options[:tenant] || @tenant,
            tenant_vars: %{}
          },
          options[:context] || %{}
        )
      )

    step = PluginTest.step!(Lua54, settings)
    PluginTest.run_step(step, phase, message, context)
  end

  defp body(options) do
    case options[:body_mib] do
      nil -> options[:message] || "kit body"
      mib -> String.duplicate("a", mib * 1024 * 1024)
    end
  end

  defp check(result, {:body, expected}) do
    assert {:ok, _body, _summary, %{writes: writes}} = result
    assert Enum.any?(writes, &match?({%{in: :request_body}, ^expected}, &1)), inspect(result)
  end

  defp check(result, {:typed, expected, type}) do
    check(result, {:body, expected})
    assert {:ok, _body, _summary, %{content_type: ^type}} = result
  end

  defp check(result, {:got, expected}) do
    writes =
      case result do
        {:ok, _body, _summary, %{writes: writes}} -> writes
        {:cont, _head, %{writes: writes}} -> writes
        other -> flunk("expected a write, got #{inspect(other)}")
      end

    assert Enum.any?(writes, &match?({%{in: :vars, name: "got"}, ^expected}, &1)),
           inspect(result)
  end

  defp check(result, :unchanged) do
    assert match?({:ok, _body, _summary, %{writes: []}}, result) or
             match?({:ok, _body, _summary}, result),
           inspect(result)
  end

  defp check(result, :skip), do: assert(match?({:skip, _reason}, result), inspect(result))
  defp check(result, {:error, type, message}), do: assert({:error, ^type, ^message} = result)
  defp check(result, {:fun, name}), do: apply(__MODULE__, name, [result])

  defp written({:ok, _body, _summary, %{writes: [{_target, value}]}}), do: value
  defp written(other), do: flunk("expected one write, got #{inspect(other)}")

  def failed_without_status(result) do
    assert {:error, "kit", "no status", extra} = result
    assert extra[:on_purpose] == true
    assert extra[:status] == nil
  end

  def memory_limit(result), do: assert({:error, :memory_limit, _message} = result)

  def iso_now(result) do
    text = written(result)
    assert text =~ ~r/^\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ$/
    {:ok, time, 0} = DateTime.from_iso8601(text)
    assert abs(DateTime.diff(time, DateTime.utc_now())) < 60
  end

  def now_ms(result),
    do: assert(abs(String.to_integer(written(result)) - System.system_time(:millisecond)) < 60_000)

  def uuid(result),
    do: assert(written(result) =~ ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/)

  def alphabet(result), do: assert(written(result) =~ ~r/^[ab]{12}$/)

  def random(result) do
    first = written(result)
    second = written(run("return tostring(math.random())", []))
    refute first == second
  end
end
