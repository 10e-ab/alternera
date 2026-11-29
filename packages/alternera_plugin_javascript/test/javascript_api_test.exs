defmodule AlterneraProxy.Plugins.JavascriptApiTest do
  @moduledoc """
  What the JavaScript API promises beyond the framework's language
  contract (`docs/javascript.md`): cases as data, one runner. Each case is
  a source, where it runs and what the step must answer. Language
  semantics (number text, string methods) are the engine's and have no
  case here.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugin.Test, as: PluginTest
  alias AlterneraProxy.Plugins.Javascript

  @tenant "javascript-api-test"
  @got %{"in" => "vars", "name" => "got"}

  # {name, source, options, expectation}. Options: :settings (merged over
  # a request step on the body "kit body"), :phase, :message, :body_mib (a
  # body of that many MiB instead), :context. Each test runs in a tenant of
  # its own, so the store keys a case writes start missing.
  # The expectation is a pattern-checking function of the result, or
  # {:body, text} (the request body written), {:got, value} (the variable
  # `got` written), :unchanged (nothing written), :skip.
  @cases [
    # Results
    {"a string replaces the body", ~s|return "new"|, [], {:body, "new"}},
    {"an early return in a branch", "if (req.body.length > 3) return \"long\"\nreturn \"short\"",
     [], {:body, "long"}},
    {"undefined leaves the target", "return undefined", [], :skip},
    {"null leaves the target", "return null", [], :skip},
    {"a number for a body is refused, naming JSON.stringify", "return 42", [],
     {:fun, :invalid_naming_stringify}},
    {"an object for a body is refused", "return { a: 1 }", [],
     {:fun, :invalid_naming_stringify}},
    {"{ body, contentType } with another key is refused",
     ~s|return { body: "x", contentType: "text/plain", extra: 1 }|, [],
     {:fun, :invalid_naming_stringify}},
    {"a variable takes any JSON value", "return { a: [1, true, null], b: \"two\" }",
     [settings: %{"target" => @got}],
     {:got, %Jason.OrderedObject{values: [{"a", [1, true, nil]}, {"b", "two"}]}}},
    {"key order is the order the script built", "return { z: 1, a: 2 }",
     [settings: %{"target" => @got}],
     {:got, %Jason.OrderedObject{values: [{"z", 1}, {"a", 2}]}}},
    {"a function is not JSON", "return () => 1", [settings: %{"target" => @got}],
     {:fun, :invalid}},
    {"a cycle is not JSON", "const a = {}\na.a = a\nreturn a", [settings: %{"target" => @got}],
     {:fun, :invalid}},

    # Bodies
    {"non-ASCII text round-trips", ~s|return req.body + " ✓"|, [message: "grüße"],
     {:body, "grüße ✓"}},
    {"the body returned unchanged is its very bytes, even when not UTF-8", "return req.body",
     [message: <<"bad ", 0xFF, 0xFE, " bytes">>], :unchanged},
    {"a body the script set and returned is the new one",
     ~s|req.body = "set"\nreturn req.body|, [], {:body, "set"}},
    {"a body read takes its size once more, not twice", "return String(req.body.length)",
     [body_mib: 4, settings: %{"memory_limit" => %{"mode" => "flat", "mib" => 12}}],
     {:body, "4194304"}},
    {"a head-only step reads no body", "return String(req.body)",
     [phase: :request, settings: %{"reads_body" => false, "target" => @got}], {:got, "null"}},

    # Errors
    {"a thrown error names its line", "const a = 1\n\nthrow new TypeError(\"bad\")", [],
     {:error, :script_error, "line 3: TypeError: bad"}},
    {"an error on the first line says line 1", "undefinedFunction()", [],
     {:error, :script_error, "line 1: ReferenceError: undefinedFunction is not defined"}},
    {"a thrown value that is no Error", "throw \"plain\"", [],
     {:error, :script_error, "uncaught plain"}},
    {"deep recursion is a RangeError, not a crash", "function f() { return f() }\nreturn f()", [],
     {:fun, :range_error}},
    {"fail without a status", ~s|fail("kit", "no status")|, [],
     {:fun, :failed_without_status}},
    {"a store failure is caught by its type",
     "try { store.get(1, \"k\") } catch (e) { return e.type }", [],
     {:body, "store_invalid_value"}},
    {"a store failure not caught fails the step", ~s|store.get(1, "k")|, [],
     {:error, "store_invalid_value", "a store name is text, got 1"}},

    # Store
    {"put with if_absent on a key that is there is false",
     ~s|store.put("s", "k", 1)\nreturn String(store.put("s", "k", 2, { if_absent: true }))|, [],
     {:body, "false"}},
    {"update increments",
     ~s|return String(store.update("s", "n", { mode: "increment", by: 2, create_if_missing: true }))|,
     [], {:body, "2"}},
    {"update of a missing key is false", ~s|return String(store.update("s", "none", { mode: "increment" }))|,
     [], {:body, "false"}},
    {"delete answers whether it deleted",
     ~s|store.put("s", "d", 1)\nreturn [store.delete("s", "d"), store.delete("s", "d")].join()|, [],
     {:body, "true,false"}},
    {"list gives entries and more",
     ~s|store.put("l", "a", 1)\nstore.put("l", "b", 2)\nconst r = store.list("l", { limit: 1 })\nreturn r.entries.length + " " + r.more|,
     [], {:body, "1 true"}},
    {"get gives the default for a miss", ~s|return store.get("s", "missing", "dflt")|, [],
     {:body, "dflt"}},

    # The rest of the globals
    {"err in a catch", "return err.type", [context: %{error: %{type: "upstream_failed"}}],
     {:fun, :err_type}},
    {"log and console.log answer nothing", ~s|log("a", 1)\nconsole.log("b")\nreturn "logged"|,
     [], {:body, "logged"}},
    {"Math.random differs between calls", "return String(Math.random())", [],
     {:fun, :random}},
    {"Date.now is the time of the call", "return String(Date.now())", [],
     {:fun, :now}},
    {"no top-level await or import", "await 1", [], {:fun, :syntax}}
  ]

  for {name, source, options, expectation} <- @cases do
    @source source
    @options options
    @expectation expectation
    test name do
      options = Keyword.put(@options, :tenant, "#{@tenant}-#{System.unique_integer([:positive])}")
      check(run(@source, options), @expectation, @source, options)
    end
  end

  test "a syntax error is refused on save with its line" do
    assert {:error, [message]} =
             Javascript.init(%{"direction" => "request", "source" => "const a = 1\n\nlet = = 2"})

    assert message =~ "JavaScript does not compile: line 3: SyntaxError"
  end

  test "the check answers the line and message for the editor" do
    language = Javascript.language()
    assert :ok = AlterneraProxy.PluginWasmFramework.Language.check(language, "return 1")

    assert {:error, [line]} =
             AlterneraProxy.PluginWasmFramework.Language.check(language, "return 1\n)")

    assert line =~ ~r/^line 2: SyntaxError/
  end

  # The guest wraps the source in a function whose closing line comes after
  # the source's last: an error at the end of input would name that line,
  # one the editor does not have.
  test "an error at the end of the source names its last line" do
    language = Javascript.language()

    for source <- ["return 1\nreq.", "if (true) {\n  return 1"] do
      assert {:error, [line]} = AlterneraProxy.PluginWasmFramework.Language.check(language, source)
      assert line =~ ~r/^line 2: SyntaxError/, "#{inspect(source)}: #{line}"
    end
  end

  test "pipeline.call: the callee's body is the step's own from then on" do
    run = fn target, state, _time_left ->
      send(self(), {:called, target})
      {{:ok, %{view: %{}, current: "from callee", result: "done"}}, state}
    end

    source = """
    const before = req.body
    const result = pipeline.call("c", { n: 1 })
    return before + "/" + result + "/" + req.body
    """

    result = run(source, context: %{call_pipeline: %{run: run, state: nil}})

    assert_received {:called, {"c", %{"n" => 1}}}
    check(result, {:body, "kit body/done/from callee"}, source, [])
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

    step = PluginTest.step!(Javascript, settings)
    PluginTest.run_step(step, phase, message, context)
  end

  defp body(options) do
    case options[:body_mib] do
      nil -> options[:message] || "kit body"
      mib -> String.duplicate("a", mib * 1024 * 1024)
    end
  end

  defp check(result, {:body, expected}, _source, _options) do
    assert {:ok, _body, _summary, %{writes: writes}} = result
    assert Enum.any?(writes, &match?({%{in: :request_body}, ^expected}, &1)), inspect(result)
  end

  defp check(result, {:got, expected}, _source, _options) do
    writes =
      case result do
        {:ok, _body, _summary, %{writes: writes}} -> writes
        {:cont, _head, %{writes: writes}} -> writes
        other -> flunk("expected a write, got #{inspect(other)}")
      end

    assert Enum.any?(writes, &match?({%{in: :vars, name: "got"}, ^expected}, &1)),
           inspect(result)
  end

  defp check(result, :unchanged, _source, _options) do
    assert match?({:ok, _body, _summary, %{writes: []}}, result) or
             match?({:ok, _body, _summary}, result),
           inspect(result)
  end

  defp check(result, :skip, _source, _options),
    do: assert(match?({:skip, _reason}, result), inspect(result))

  defp check(result, {:error, type, message}, _source, _options),
    do: assert({:error, ^type, ^message} = result)

  defp check(result, {:fun, name}, _source, _options), do: apply(__MODULE__, name, [result])

  def invalid_naming_stringify(result) do
    assert {:error, :invalid_result, message} = result
    assert message =~ "JSON.stringify"
  end

  def invalid(result) do
    assert {:error, :invalid_result, message} = result
    assert message =~ "not JSON"
  end

  def range_error(result) do
    assert {:error, :script_error, message} = result
    assert message =~ "RangeError"
  end

  def failed_without_status(result) do
    assert {:error, "kit", "no status", extra} = result
    assert extra[:on_purpose] == true
    assert extra[:status] == nil
  end

  def err_type(result), do: assert({:ok, _body, _summary, _extras} = result)

  def random(result) do
    assert {:ok, _body, _summary, %{writes: [{_target, first}]}} = result

    assert {:ok, _body, _summary, %{writes: [{_target, second}]}} =
             run("return String(Math.random())", [])

    refute first == second
  end

  def now(result) do
    assert {:ok, _body, _summary, %{writes: [{_target, text}]}} = result
    assert abs(String.to_integer(text) - System.system_time(:millisecond)) < 60_000
  end

  def syntax(result) do
    assert {:error, :script_error, "line 1: SyntaxError" <> _rest} = result
  end
end
