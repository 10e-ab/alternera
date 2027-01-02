defmodule Alternera.Plugins.Script.LuaWrittenTablesTest do
  @moduledoc """
  A table written `{ name = value, … }` keeps its names in written order,
  and JSON gets null for one without a value. The key order sits where
  Luerl keeps a metatable: it must take that for no metatable, also after
  an upgrade, and a script must see none.
  """
  use ExUnit.Case, async: true

  alias Alternera.Plugins.Script.Lua

  @rows ~s({"rows":[{"q":1,"a":2},{"q":3,"a":4},{"q":5,"a":6},{"q":7,"a":8}]})

  defp run(source, opts \\ []) do
    {:ok, prepared} = Lua.prepare(source)

    env =
      Map.merge(
        %{
          req: %{headers: %{}, query: %{}, body: @rows, content_type: "application/json"},
          res: nil,
          vars: %{},
          mode: Keyword.get(opts, :mode, :string),
          own: :req
        },
        Keyword.get(opts, :env, %{})
      )

    Lua.run(prepared, env, 64_000_000)
  end

  defp text(source) do
    assert {:ok, text, _type} = run(source)
    text
  end

  defp encoded(table), do: text("return json.encode(#{table})")

  describe "written order" do
    test "is kept, nested and with quoted names, for any number of names" do
      assert encoded(~s|{ z = 1, ["b-c"] = { y = 1, x = { 1, 2 } }, a = true }|) ==
               ~s({"z":1,"b-c":{"y":1,"x":[1,2]},"a":true})

      :rand.seed(:exsss, {4, 5, 6})

      for count <- 1..40 do
        names = 1..count |> Enum.map(&"k#{&1}") |> Enum.shuffle()
        fields = names |> Enum.with_index() |> Enum.map_join(", ", fn {n, v} -> "#{n} = #{v}" end)
        json = names |> Enum.with_index() |> Enum.map_join(",", fn {n, v} -> ~s("#{n}":#{v}) end)
        assert encoded("{ #{fields} }") == "{#{json}}"
      end
    end

    test "is followed by the keys a script adds; a removed key is gone" do
      assert text("""
             local o = { b = 1, a = 2, password = "p" }
             o.z = 3
             o.c = 4
             o.password = nil
             return json.encode(o)
             """) == ~s({"b":1,"a":2,"c":4,"z":3})

      assert text("""
             local o = { b = 1, a = 2 }
             for k in pairs(o) do o[k] = nil end
             return json.encode(o)
             """) == "{}"
    end

    test "an emptied table filled with a list is a list" do
      assert text("""
             local o = { n = 1 }
             o.n = nil
             o[1] = "x"
             o[2] = "y"
             return json.encode(o)
             """) == ~s(["x","y"])
    end

    test "survives setmetatable, which works as on any table" do
      assert text("""
             local o = setmetatable({ z = 1, n = nil, a = 2 }, { __index = { q = 3 } })
             return json.encode(o) .. o.q
             """) == ~s({"z":1,"n":null,"a":2}3)
    end

    test "is kept with names that start with two underscores, and for a metatable" do
      assert encoded(~s|{ __typename = "Order", id = 1, amount = nil, b = 2 }|) ==
               ~s({"__typename":"Order","id":1,"amount":null,"b":2})

      assert text("""
             local class = { __index = { q = 3 }, __call = function() return "called" end }
             local o = setmetatable({ x = 1 }, class)
             return o.q .. o() .. tostring(getmetatable(o) == class)
             """) == "3calledtrue"
    end

    test "is merge's order, and a name without a value takes nothing away" do
      assert encoded("merge({ z = 1, m = 2 }, { y = 3, m = nil })") == ~s({"z":1,"m":2,"y":3})
      assert encoded("merge({ d = { q = 1 } }, { d = { b = 2 } })") == ~s({"d":{"q":1,"b":2}})
    end

    test "is not kept with a computed key, a repeated one or a list item" do
      assert text("local k = 'c' return json.encode({ z = 1, [k] = 2, a = nil })") ==
               ~s({"c":2,"z":1})

      assert encoded("{ z = 1, a = 2, z = 3 }") == ~s({"a":2,"z":3})
      assert encoded("{ 5, z = 1, a = 2 }") == ~s({"1":5,"a":2,"z":1})
    end
  end

  describe "a name without a value" do
    test "is null under any metatable, json.object too" do
      for metatable <- ["nil", "{}", "json.object", "json.array"] do
        assert encoded("setmetatable({ z = 1, n = nil, a = 2 }, #{metatable})") ==
                 ~s({"z":1,"n":null,"a":2})
      end
    end

    test "is null again once the value it got is removed" do
      assert text("local o = { b = 1, a = nil } o.a = 5 o.a = nil return json.encode(o)") ==
               ~s({"b":1,"a":null})
    end

    test "stays one through merge when no table gives it a value" do
      assert encoded("merge({ d = { q = 1, x = nil } }, { d = { y = 1, w = nil } })") ==
               ~s({"d":{"q":1,"x":null,"y":1,"w":null}})

      assert encoded("merge({ a = nil, b = 1 }, { a = 2 }, { a = nil })") == ~s({"a":2,"b":1})

      assert encoded("merge(merge({ a = nil }, { b = 1 }), { a = 3, c = nil })") ==
               ~s({"a":3,"b":1,"c":null})

      assert text("return tostring(merge({ a = nil }, { b = 1 }).a)") == "nil"
    end

    test "is null in JSON, and nothing to Lua" do
      assert encoded("{ b = 1, a = nil, c = json.null }") == ~s({"b":1,"a":null,"c":null})
      assert encoded("{ a = nil }") == ~s({"a":null})

      assert text("""
             local o, n = { a = nil, b = 1 }, 0
             for _ in pairs(o) do n = n + 1 end
             return n .. tostring(o.a) .. tostring(next({ a = nil }))
             """) == "1nilnil"
    end

    test "takes its written place once it gets one" do
      assert text("local o = { a = nil, b = 1 } o.a = 5 o.z = 6 return json.encode(o)") ==
               ~s({"a":5,"b":1,"z":6})
    end

    test "is written right for every set of names without one, past the shapes that are kept" do
      # Nine names: 512 sets, where 256 shapes are kept.
      source = """
      local out = {}
      for i = 0, 511 do
        local function v(bit) if math.floor(i / bit) % 2 == 1 then return bit end end
        out[#out + 1] = json.encode({
          i = v(1), h = v(2), g = v(4), f = v(8), e = v(16),
          d = v(32), c = v(64), b = v(128), a = v(256),
        })
      end
      return table.concat(out, "\\n")
      """

      expected =
        Enum.map_join(0..511, "\n", fn i ->
          fields =
            ~w(i h g f e d c b a)
            |> Enum.with_index()
            |> Enum.map_join(",", fn {name, place} ->
              bit = Bitwise.bsl(1, place)
              ~s("#{name}":#{if Bitwise.band(i, bit) != 0, do: bit, else: "null"})
            end)

          "{#{fields}}"
        end)

      assert text(source) == expected
    end

    test "is left out by omit_nulls, and by omit_blank" do
      assert encoded(~s|{ z = 1, b = nil }, { omit_nulls = "all" }|) == ~s({"z":1})

      assert encoded(~s|{ z = omit_blank(""), b = nil, c = omit_blank("x") }|) ==
               ~s({"b":null,"c":"x"})

      assert encoded("{ z = omit_blank(nil) }") == "{}"
    end

    test "is null in a value result, and absent in outputs, attributes and a response table" do
      assert {:ok, value, _type} = run("return { id = 1, name = nil }", mode: :value)
      assert value.values == [{"id", 1}, {"name", nil}]

      assert {:outputs, outputs, {:ok, "x", _type}} =
               run("outputs = { a = 1, b = nil } return 'x'")

      assert outputs == %{"a" => 1}

      assert {:outputs, %{"o" => order}, {:ok, "x", _type}} =
               run("outputs.o = { z = 1, a = nil, l = { { b = nil } } } return 'x'")

      assert Jason.encode!(order) == ~s({"z":1,"a":null,"l":[{"b":null}]})

      assert text("return xml.encode(xml.element('o', { id = 1, gone = nil, b = 2 }, { 'x' }))") ==
               ~s(<o id="1" b="2">x</o>)
    end

    test "is absent in the inputs of pipeline.call, and null in the tables inside them" do
      test = self()
      ref = make_ref()

      # The step's process, which makes the call for the script.
      step =
        spawn_link(fn ->
          receive do
            {:call_pipeline, ^ref, script, {"p", inputs, _scrubbed}} ->
              send(test, {:called, inputs})
              send(script, {ref, :call_reply, {:error, "stop"}})
          end
        end)

      assert {:error, _stopped} =
               run("pipeline.call('p', { id = 1, page = nil, o = { n = nil } }) return 'x'",
                 env: %{call: %{pid: step, ref: ref}}
               )

      assert_received {:called, inputs}
      assert inputs == %{"id" => 1, "o" => %{"n" => nil}}
    end
  end

  describe "to a script a written table is a plain one" do
    test "without a metatable, or a function of ours among the globals" do
      assert text("return tostring(getmetatable({ a = 1 })) .. tostring({ a = 1 }):sub(1, 6)") ==
               "niltable:"

      globals = "local n = 0 for _ in pairs(_G) do n = n + 1 end "

      assert text(globals <> "return '' .. n") ==
               text(globals <> "local o = {a = 1} return '' .. n")
    end

    test "and operators, comparison and length do on it what they do on any" do
      assert text("return tostring({ a = 1 } == { a = 1 }) .. #{"#"}({ a = 1 })") == "false0"

      for expression <- [
            "{ a = 1 } + 1",
            "{ a = 1 } .. 'x'",
            "{ a = 1 } < { a = 1 }",
            "({ a = 1 })()"
          ] do
        assert {:error, {:lua, message}} = run("return #{expression}")

        assert {:error, {:lua, plain}} =
                 run(
                   "local t = {} t.a = 1 return " <> String.replace(expression, "{ a = 1 }", "t")
                 )

        assert String.replace(message, ~r/table: \w+|\d+/, "") ==
                 String.replace(plain, ~r/table: \w+|\d+/, "")
      end
    end

    test "gives one result for a call, and runs its values in order" do
      assert text("""
             local log = ""
             local function f(x) log = log .. x return x, "more" end
             local o = { c = f("1"), a = f("2"), b = f("3") }
             return log .. json.encode(o)
             """) == ~s(123{"c":"1","a":"2","b":"3"})
    end
  end

  test "decoded and obj objects keep their metatable, and their order under another" do
    assert text("""
           local o = json.decode(req.body, { lazy = false }).rows[4]
           json.object.__index = function() return "d" end
           local seen = o.none .. obj("a", 1).none
           setmetatable(o, {})
           return seen .. json.encode(o)
           """) == ~s(dd{"q":7,"a":8})
  end
end
