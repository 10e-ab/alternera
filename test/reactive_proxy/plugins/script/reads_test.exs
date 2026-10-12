defmodule ReactiveProxy.Plugins.Script.ReadsTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.Script.Reads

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
          "local req = {} return req.body",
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
end
