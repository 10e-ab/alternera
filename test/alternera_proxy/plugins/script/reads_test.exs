defmodule AlterneraProxy.Plugins.Script.ReadsTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Plugins.Script.Reads

  defp fields(source), do: Reads.analyse(source)

  test "records the fields of req and res a script names" do
    assert fields("""
           local input = json.decode(req.body)
           local id = req.headers["x-id"]
           return json.encode(input), res.content_type
           """) == %{fields: ["req.body", "req.headers", "res.content_type"], unknown: false}

    assert fields(~s{return req["body"]}) == %{fields: ["req.body"], unknown: false}
    assert fields("return #req.body") == %{fields: ["req.body"], unknown: false}
    assert fields("return json.decode(res.body).id") == %{fields: ["res.body"], unknown: false}
  end

  test "a script that uses the variables" do
    assert fields("return vars.user") == %{fields: ["vars"], unknown: false}
  end

  test "a script that reads nothing of the exchange" do
    assert fields(~s{return "x"}) == %{fields: [], unknown: false}

    assert fields("local o = obj('req', 1) return json.encode(o)") == %{
             fields: [],
             unknown: false
           }
  end

  test "field names named like req are not uses of it" do
    assert fields("return vars.req") == %{fields: ["vars"], unknown: false}
    assert fields("local t = {} return t.res") == %{fields: [], unknown: false}
  end

  test "every use the walk cannot follow is unknown" do
    for source <- [
          "local r = req return r.body",
          "local k = 'body' return req[k]",
          "return f(req)",
          "return req",
          "return _G.req.body",
          "return _ENV['req'].body",
          "return rawget(_G, 'req')",
          "return load('return req.body')()",
          "return req:body()",
          "this does not parse ("
        ] do
      assert %{unknown: true} = fields(source), source
    end
  end

  test "a local, parameter or loop variable named like a global shadows it" do
    # An On error script reading the failed call's response by the name
    # `res` reads no body of the exchange, so it is no body step.
    assert fields("""
           local call, res = err.request, err.response
           if res.body.error then return call.url end
           """) == %{fields: [], unknown: false}

    refute Reads.reads_body?(fields("local res = err.response return res.body"), "res")
    assert fields("local req = {} return req.body") == %{fields: [], unknown: false}

    assert fields("local function f(req) return req.body end return f(1)") == %{
             fields: [],
             unknown: false
           }

    assert fields("for _, res in ipairs(x) do local y = res.body end") == %{
             fields: [],
             unknown: false
           }

    assert fields("for res = 1, 2 do local y = res end") == %{fields: [], unknown: false}
    assert fields("repeat local res = 1 until res.body") == %{fields: [], unknown: false}
    assert fields("local steps = {} return steps.a.b") == %{fields: [], unknown: false}

    # The value is read before the local exists, and the local ends with
    # its block.
    assert %{unknown: true} = fields("local req = req return req.body")

    assert fields("do local res = 1 end return res.body") == %{
             fields: ["res.body"],
             unknown: false
           }

    assert fields("if x then local res = err.response end return res.status") ==
             %{fields: ["res.status"], unknown: false}

    assert fields("local function f(res) return res.body end return f(res.headers)") ==
             %{fields: ["res.headers"], unknown: false}

    assert fields("local function f() local res = 1 end return res.body") ==
             %{fields: ["res.body"], unknown: false}

    assert fields("local x = function(req) return req end return steps.a.b") ==
             %{fields: ["steps.a.b"], unknown: false}
  end

  test "reads_body?/2 and describe/1" do
    known = fields("return req.headers['a'] .. res.body")
    refute Reads.reads_body?(known, "req")
    assert Reads.reads_body?(known, "res")
    assert Reads.describe(known) == "req.headers, res.body"

    unknown = fields("return req")
    assert Reads.reads_body?(unknown, "req")
    assert Reads.describe(unknown) =~ "anything"
    assert Reads.describe(fields("return 'x'")) == "nothing of the exchange"
  end

  # A record script (`Plugins.Script`, 046 3c) defines a top-level global
  # `each`; the parse tree tells, never the text.
  describe "each?/1" do
    test "a top-level global function each" do
      assert Reads.each?("local c = vars.x\nfunction each(record) return record end")
      assert Reads.each?("each = function(r) return r end")
    end

    test "a local, nested, field or missing each is not one" do
      refute Reads.each?("local function each(r) return r end")
      refute Reads.each?("local each = function(r) return r end")
      refute Reads.each?("local M = {}\nfunction M.each(r) end")
      refute Reads.each?("function outer() function each(r) end end")
      refute Reads.each?("return 'function each(r) end'")
      refute Reads.each?("return (")
    end
  end

  describe "calls_pipeline?/1" do
    test "a script that names pipeline.call" do
      assert Reads.calls_pipeline?(~s{pipeline.call("x")})
      assert Reads.calls_pipeline?(~s{function each(r) pipeline.call("x") return r end})
      refute Reads.calls_pipeline?(~s{return "pipeline.call"})
      refute Reads.calls_pipeline?("return vars.pipeline")
    end
  end

  describe "reads_whole_context?/1" do
    test "a use of the context table that names nothing" do
      for source <- [
            "for k, v in pairs(context) do end",
            "local c = context",
            "return context[vars.key]"
          ] do
        assert source |> Reads.analyse() |> Reads.reads_whole_context?(), source
      end
    end

    test "not a named read, nor a variable of the script's own" do
      for source <- [
            "return context.a",
            ~s|return context["a"]|,
            "local context = {}\nfor k in pairs(context) do end",
            "return req.path"
          ] do
        refute source |> Reads.analyse() |> Reads.reads_whole_context?(), source
      end
    end
  end
end
