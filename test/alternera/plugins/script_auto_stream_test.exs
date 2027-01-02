defmodule Alternera.Plugins.ScriptAutoStreamTest do
  @moduledoc """
  A Full body script that only maps its own body's records runs per record
  (`Script.AutoStream`), with the result the script as written gives: the
  same bytes, content type and errors, and no record counts. Every run
  here is compared with the same step with the derived source taken away.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugin.JsonOmit
  alias Alternera.Plugins.Script.AutoStream
  alias Alternera.Plugins.Script.Lua
  alias Alternera.Plugins.Script.Sandbox
  alias Alternera.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "auto stream",
    step: 0,
    phase: :response_body,
    content_type: "application/json"
  }

  @map """
  local input = json.decode(res.body)
  local output = map(input, function(r)
    if r.drop then return nil end
    local t = {}
    for _, tag in ipairs(r.tags or {}) do t[#t + 1] = string.upper(tag) end
    return obj("itemId", r.id, "name", r.name, "tags", arr(table.unpack(t)), "price", r.price)
  end)
  return json.encode(output)
  """

  @loop """
  local records = json.decode(res.body)

  for _, record in ipairs(records) do
    record.lt = "res"
    record.tags = json.decode(json.encode(record.tags or {}))
    if record.drop then record.dropped = true end
  end

  return json.encode(records)
  """

  defp settings(source, extra),
    do: Map.merge(%{"direction" => "response", "language" => "lua", "source" => source}, extra)

  defp init!(source, extra \\ %{}) do
    assert {:ok, opts} = ScriptStep.init(settings(source, extra))
    opts
  end

  # The step's result per record and as written, which must agree.
  defp both(source, body, extra \\ %{}, context \\ @context) do
    opts = init!(source, extra)
    assert opts.auto_stream, "expected #{inspect(source)} to run per record"
    # Per record whatever the body's size.
    opts = put_in(opts.auto_stream.min_bytes, 0)
    auto = body |> ScriptStep.run(opts, context) |> untimed()
    whole = body |> ScriptStep.run(%{opts | auto_stream: nil}, context) |> untimed()
    {auto, whole}
  end

  defp untimed({:ok, out, summary}), do: {:ok, out, Map.delete(summary, :time_us)}
  defp untimed(result), do: result

  defp records(n, fun), do: "[" <> Enum.map_join(1..n, ",", fun) <> "]"

  describe "which scripts run per record" do
    test "the three forms, on either side" do
      assert init!(@map).auto_stream

      assert init!("""
             local input = json.decode(res.body, {lazy = false})
             return json.encode(map(input, function(r) r.seen = true; return r end))
             """).auto_stream

      assert init!(
               "return json.encode(map(json.decode(req.body), function(r) return r.id end))",
               %{"direction" => "request"}
             ).auto_stream
    end

    test "encode options that leave out nothing, as the starter writes them, and no others" do
      with_options = fn options ->
        """
        local input = json.decode(res.body, { lazy = false })
        local output = map(input, function(r)
          return obj("id", r.id, "gone", r.gone, "tags", r.tags, "o", r.o)
        end)
        return json.encode(output, #{options})
        """
      end

      source = with_options.(~s({ omit_nulls = "none", omit_empty = false }))
      assert init!(source).auto_stream
      assert init!(with_options.("{}")).auto_stream

      body = records(120, fn i -> ~s({"id": #{i}, "gone": null, "tags": [], "o": {}}) end)
      {auto, whole} = both(source, body)
      assert auto == whole
      assert {:ok, ~s([{"id":1,"gone":null,"tags":[],"o":{}},) <> _rest, _summary} = auto

      # The other forms take the same options.
      omit = ~s({ omit_nulls = "none", omit_empty = false })

      for source <- [
            "local i = json.decode(res.body)\nreturn json.encode(map(i, function(r) return r end), #{omit})",
            "return json.encode(map(json.decode(res.body), function(r) return r end), #{omit})",
            "local i = json.decode(res.body)\nfor _, r in ipairs(i) do r.x = json.null end\n" <>
              "return json.encode(i, #{omit})"
          ] do
        {auto, whole} = both(source, body)
        assert {:ok, _out, _summary} = auto
        assert auto == whole
      end

      for options <- [
            ~s({ omit_nulls = "all" }),
            "{ omit_empty = true }",
            ~s({ omit_nulls = "none", omit_empty = vars.x }),
            ~s({ omit_nulls = "none", omit_nulls = "all" }),
            "options"
          ] do
        refute init!(with_options.(options)).auto_stream, "expected #{options} to run as written"
      end
    end

    test "a script that may write outside the exchange runs as written, one that reads does not" do
      map = &"return json.encode(map(json.decode(res.body), function(r) #{&1} return r end))"

      for reads <- [
            ~S|r.x = store.get("s", r.id)|,
            ~S|r.x = (store.get("s", r.id) or {}).name|,
            ~S|r.x = store.list("s")[1]|,
            ~S|r.x = resources.get("finance.currency", r.id).name|,
            "local store = {} store.put = r.id"
          ] do
        assert init!(map.(reads)).auto_stream, "expected #{inspect(reads)} to run per record"
      end

      for writes <- [
            ~S|store.put("s", r.id, 1)|,
            ~S|store.update("s", r.id, {mode = "increment"})|,
            ~S|store.delete("s", r.id)|,
            ~S|store["put"]("s", r.id, 1)|,
            "local s = store",
            "local put = store.put",
            "pcall(store.put, 's', r.id, 1)",
            ~S|resources.run("finance.exchange_rate", "store", {})|
          ] do
        refute init!(map.(writes)).auto_stream, "expected #{inspect(writes)} to run as written"
      end
    end

    test "a script that does more, or may carry state between records, runs as written" do
      for source <- [
            # the other side's body
            "return json.encode(map(json.decode(req.body), function(r) return r end))",
            # a global kept between records
            "return json.encode(map(json.decode(res.body), function(r) n = (n or 0) + 1 return n end))",
            "return json.encode(map(json.decode(res.body), function(r) seen[r.id] = true return r end))",
            # a local of the script's, an upvalue
            "local n = 0\nreturn json.encode(map(json.decode(res.body), function(r) n = n + 1 return n end))",
            # the whole array, the index, the exchange
            "local input = json.decode(res.body)\nreturn json.encode(map(input, function(r) return #input end))",
            "return json.encode(map(json.decode(res.body), function(r, i) return i end))",
            "return json.encode(map(json.decode(res.body), function(r) return vars.x end))",
            "return json.encode(map(json.decode(res.body), function(r) return res.status end))",
            # a global function, a pipeline call
            "return json.encode(map(json.decode(res.body), function(r) function g() end return r end))",
            ~s{return json.encode(map(json.decode(res.body), function(r) return pipeline.call("x") end))},
            # the result changed after the map
            "local o = map(json.decode(res.body), function(r) return r end)\no[1] = nil\nreturn json.encode(o)",
            # not a map at all, or a map that is not what is returned
            "return res.body",
            "local input = json.decode(res.body)\nlocal h = input.h or {}\nreturn json.encode(obj(\"a\", 1))"
          ] do
        refute init!(source).auto_stream, "expected #{inspect(source)} to run as written"
      end
    end

    test "a loop that edits the records in place runs per record" do
      assert init!(@loop).auto_stream

      assert init!(
               """
               local rows = json.decode(req.body, {lazy = false})
               for i, row in ipairs(rows) do
                 local note = json.encode(row.tags or {})
                 row.note = note
               end
               return json.encode(rows)
               """,
               %{"direction" => "request"}
             ).auto_stream
    end

    test "a loop that may stop early, replace its record or look past it runs as written" do
      for source <- [
            # leaves the loop early
            "local t = json.decode(res.body)\nfor _, r in ipairs(t) do if r.stop then break end r.x = 1 end\nreturn json.encode(t)",
            "local t = json.decode(res.body)\nfor _, r in ipairs(t) do if r.stop then return \"\" end end\nreturn json.encode(t)",
            # replaces its record, which the loop would not keep
            "local t = json.decode(res.body)\nfor _, r in ipairs(t) do r = {a = 1} end\nreturn json.encode(t)",
            # the index, the whole array, a count kept across records
            "local t = json.decode(res.body)\nfor i, r in ipairs(t) do r.i = i end\nreturn json.encode(t)",
            "local t = json.decode(res.body)\nfor _, r in ipairs(t) do r.n = #t end\nreturn json.encode(t)",
            "local t = json.decode(res.body)\nlocal n = 0\nfor _, r in ipairs(t) do n = n + 1 end\nreturn json.encode(t)",
            # pairs, another table encoded, the other side's body
            "local t = json.decode(res.body)\nfor _, r in pairs(t) do r.x = 1 end\nreturn json.encode(t)",
            "local t = json.decode(res.body)\nfor _, r in ipairs(t) do r.x = 1 end\nreturn json.encode({})",
            "local t = json.decode(req.body)\nfor _, r in ipairs(t) do r.x = 1 end\nreturn json.encode(t)"
          ] do
        refute init!(source).auto_stream, "expected #{inspect(source)} to run as written"
      end
    end

    test "a step that writes elsewhere, or has To rows, runs as written" do
      refute init!(@map, %{"target" => %{"in" => "vars", "name" => "v"}}).auto_stream
    end

    test "a Stream script is not touched" do
      refute init!("function each(r) return r end").auto_stream
    end

    test "the derived source keeps the original's line numbers" do
      assert {:ok, derived} = AutoStream.derive(@map, "res")
      assert String.split(derived, "\n") |> Enum.at(2) =~ "if r.drop then return nil end"
    end
  end

  # The derived source run on the per-record path alone, as `Script.run`
  # starts it: what the step would get before any fallback.
  defp per_record(source, body) do
    %{auto_stream: %{source: derived, hash: hash}} = init!(source)

    env = %{
      req: %{body: nil, content_type: nil, headers: %{}},
      vars: %{},
      res: %{body: body, content_type: "application/json", headers: %{}},
      own: :res,
      mode: :string,
      error: nil,
      tenant_vars: nil,
      allow_secret?: true,
      store: nil,
      records: true,
      records_at: [],
      hooks: [],
      keep_head: false,
      records_as: nil,
      omit: JsonOmit.none(),
      auto: true
    }

    {result, _calls} = Sandbox.run_with_calls(derived, hash, env, [presize_heap: false], nil)
    result
  end

  describe "the per-record run" do
    test "completes on a stateless script past several resets" do
      body =
        records(Lua.records_per_reset() * 3, fn i ->
          ~s({"id":#{i},"name":"n","tags":["a"],"price":1})
        end)

      all = Lua.records_per_reset() * 3

      assert {:ok, {:records, _json, %{records: ^all, dropped: 0}}, _type} =
               per_record(@map, body)
    end

    test "gives up when a record writes into what every record shares" do
      body = records(Lua.records_per_reset() + 5, fn i -> ~s({"id":#{i},"a":null}) end)

      for source <- [
            "return json.encode(map(json.decode(res.body), function(r) local s = string; s.n = (s.n or 0) + 1; return s.n end))",
            "return json.encode(map(json.decode(res.body), function(r) table.insert(table, 1); return #table end))",
            "return json.encode(map(json.decode(res.body), function(r) r.a.n = (r.a.n or 0) + 1; return r.a.n end))"
          ] do
        assert {:skip, :shared_state} = per_record(source, body), inspect(source)
        {auto, whole} = both(source, body)
        assert {:ok, _out, _summary} = whole
        assert auto == whole, inspect(source)
      end
    end

    test "skips large records and bodies that are no array before splitting them" do
      source = "return json.encode(map(json.decode(res.body), function(r) return r.id end))"
      big = String.duplicate("x", 2_000)

      assert {:skip, :large_records} =
               per_record(source, records(3, &~s({"id":#{&1},"b":"#{big}"})))

      huge = String.duplicate("y", 70_000)
      assert {:skip, :large_records} = per_record(source, ~s([{"b":"#{huge}"}]))
      assert {:skip, :not_json} = per_record(source, ~s({"a":1}))
      assert {:ok, {:records, "[]", _counts}, _type} = per_record(source, "[]")
    end
  end

  describe "the same result" do
    test "on a request step" do
      source =
        "return json.encode(map(json.decode(req.body), function(r) return obj(\"n\", r.id * 2) end))"

      context = Map.put(@context, :phase, :request_body)
      body = records(Lua.records_per_reset() + 3, &~s({"id":#{&1}}))
      {auto, whole} = both(source, body, %{"direction" => "request"}, context)
      assert {:ok, out, _summary} = auto
      assert String.starts_with?(out, ~s([{"n":2},{"n":4}))
      assert auto == whole
    end

    test "on records past several state resets" do
      body =
        records(Lua.records_per_reset() * 3 + 7, fn i ->
          ~s({"id":#{i},"name":"item \\u00e9 #{i}","tags":["a","b"],"price":#{i}.25,"drop":#{rem(i, 9) == 0}})
        end)

      {auto, whole} = both(@map, body)
      assert {:ok, out, summary} = auto
      assert auto == whole
      refute Map.has_key?(summary, :records)

      assert length(Jason.decode!(out)) ==
               Lua.records_per_reset() * 3 + 7 - div(Lua.records_per_reset() * 3 + 7, 9)
    end

    test "keys in order, nulls, nested values and an edited record" do
      source = """
      return json.encode(map(json.decode(res.body), function(r)
        r.added = "x"
        r.b = nil
        return r
      end))
      """

      body = ~s([{"z":1,"b":2,"a":null,"n":{"y":[1,null,{"q":false}]}},{"b":1},{"a":1.5e3}])
      {auto, whole} = both(source, body)
      assert {:ok, _out, _summary} = auto
      assert auto == whole
    end

    test "an empty array, and records that return nothing" do
      assert {auto, auto} = both(@map, "[]")
      assert {:ok, "[]", _summary} = auto

      {auto, whole} =
        both("return json.encode(map(json.decode(res.body), function(r) end))", "[{},{}]")

      assert auto == whole
    end

    test "odd bodies: no array, no JSON, XML, null and mixed elements" do
      source = "return json.encode(map(json.decode(res.body), function(r) return r end))"

      for body <- [
            ~s({"a":1}),
            "nope",
            ~s([1,2),
            "<a>1</a>",
            ~s([1,null,3]),
            ~s([[1],"s",true,{}])
          ] do
        {auto, whole} = both(source, body)
        assert auto == whole, "differs on #{inspect(body)}"
      end
    end

    test "large records run the script as written" do
      big = String.duplicate("x", 2_000)
      body = records(5, fn i -> ~s({"id":#{i},"blob":"#{big}"}) end)

      {auto, whole} =
        both("return json.encode(map(json.decode(res.body), function(r) return r.id end))", body)

      assert {:ok, "[1,2,3,4,5]", _summary} = auto
      assert auto == whole
    end

    test "the loop form, past several state resets, with json used inside the loop" do
      body =
        records(Lua.records_per_reset() * 2 + 3, fn i ->
          ~s({"id":#{i},"tags":["a","b"],"drop":#{rem(i, 7) == 0},"n":null})
        end)

      assert {:ok, {:records, _json, _counts}, _type} = per_record(@loop, body)

      {auto, whole} = both(@loop, body)
      assert {:ok, out, _summary} = auto
      assert auto == whole

      assert [%{"id" => 1, "lt" => "res", "tags" => ["a", "b"]} | _] = Jason.decode!(out)
    end

    test "the loop form on odd bodies and an error in a record" do
      for body <- [~s({"a":1}), "nope", "[]", ~s([1,2]), ~s([{},{}])] do
        source =
          "local t = json.decode(res.body)\nfor _, r in ipairs(t) do r.x = 1 end\nreturn json.encode(t)"

        {auto, whole} = both(source, body)
        assert auto == whole, "differs on #{inspect(body)}"
      end

      source =
        "local t = json.decode(res.body)\nfor _, r in ipairs(t) do\n  r.x = r.missing.field\nend\nreturn json.encode(t)"

      {auto, whole} = both(source, ~s([{"id":1}]))
      assert auto == whole
      # Luerl names the loop's line for an error in its body, as written too.
      assert {:error, :script_error, "line 2: " <> _message} = auto
    end

    test "an error in a record fails the step as written, with the user's line" do
      source = """
      local input = json.decode(res.body)
      return json.encode(map(input, function(r)
        return r.missing.field
      end))
      """

      {auto, whole} = both(source, ~s([{"id":1}]))
      assert {:error, :script_error, "line 3: " <> _message} = auto
      assert auto == whole
    end

    test "fail() in a record gives the step's answer as written" do
      source =
        ~s{return json.encode(map(json.decode(res.body), function(r) if r.id == 2 then fail("bad", "no two", 422) end return r end))}

      {auto, whole} = both(source, ~s([{"id":1},{"id":2}]))
      assert auto == whole
    end
  end
end
