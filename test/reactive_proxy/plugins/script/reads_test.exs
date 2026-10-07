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
end
