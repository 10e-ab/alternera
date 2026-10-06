defmodule ReactiveProxy.Plugins.ScriptStarterTest do
  @moduledoc """
  `Script.Starter`: the starter script written from a sample JSON body,
  its rules (dot or bracket reads, locals for nested objects, `map` over
  arrays of objects, values read as they are) and, for each shape, that the
  script run through the plugin gives the sample back unchanged, key order
  included.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Plugins.JsonPath
  alias ReactiveProxy.Plugins.Script
  alias ReactiveProxy.Plugins.Script.Settings
  alias ReactiveProxy.Plugins.Script.Starter

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "starter",
    step: 1,
    phase: :response_body
  }

  defp starter!(body) do
    assert {:ok, source} = Starter.from_json(body)
    source
  end

  # Runs the starter for `body` on `body` and checks the result is the body
  # as the plugin writes it: the same keys, in the same order.
  defp assert_round_trip(body) do
    source = starter!(body)

    assert {:ok, opts} =
             Script.init(%{"direction" => "response", "language" => "lua", "source" => source})

    assert {:ok, out, _meta} = Script.run(body, opts, @context)
    {:ok, json} = JsonPath.decode(body)
    assert out == Jason.encode!(json)
    source
  end

  test "the example: scalars, a nested object and an array of objects" do
    body =
      ~s({"latitude": 1.5, "current_units": {"time": "x"}, "items": [{"id": 1, "name": "a"}]})

    assert starter!(body) == """
           local current_units = payload.current_units or {}

           return obj(
             "latitude", payload.latitude,
             "current_units", obj(
               "time", current_units.time
             ),
             "items", map(payload.items or {}, function(item)
               return obj(
                 "id", item.id,
                 "name", item.name
               )
             end)
           )
           """

    assert_round_trip(body)
  end

  test "a flat object keeps its key order" do
    source = assert_round_trip(~s({"z": 1, "a": "two", "m": null, "b": true, "f": 2.25}))
    assert source =~ ~s("z", payload.z,\n  "a", payload.a)
  end

  test "deep nesting reads each object once into a local, parents first" do
    body = ~s({"a": {"b": {"c": {"d": 1}}, "e": [1, 2]}, "f": {}})
    source = assert_round_trip(body)

    assert source =~
             "local a = payload.a or {}\nlocal b = a.b or {}\nlocal c = b.c or {}\n\nreturn obj("

    # An empty object and an array of scalars are read as they are.
    assert source =~ ~s("f", payload.f)
    assert source =~ ~s("e", a.e)
  end

  test "an array of objects maps over the union of its elements' keys" do
    body = ~s({"rows": [{"id": 1, "x": 2}, {"id": 3, "y": 4}]})
    source = starter!(body)
    assert source =~ ~s("id", item.id,\n      "x", item.x,\n      "y", item.y)

    assert {:ok, opts} = Script.init(%{"direction" => "response", "source" => source})
    assert {:ok, out, _meta} = Script.run(body, opts, @context)
    assert out == ~s({"rows":[{"id":1,"x":2,"y":null},{"id":3,"x":null,"y":4}]})
  end

  test "nested arrays of objects and objects inside elements" do
    body =
      ~s({"orders": [{"id": 1, "customer": {"name": "a"}, "lines": [{"sku": "x", "qty": 2}]},) <>
        ~s( {"id": 2, "customer": {"name": "b"}, "lines": []}]})

    source = assert_round_trip(body)
    assert source =~ "map(payload.orders or {}, function(item)\n"
    assert source =~ "    local customer = item.customer or {}\n"
    assert source =~ "map(item.lines or {}, function(item_2)\n"
  end

  test "a root array of objects maps over payload" do
    source = assert_round_trip(~s([{"id": 1, "tags": ["a", "b"]}, {"id": 2, "tags": []}]))

    assert source == """
           return map(payload, function(item)
             return obj(
               "id", item.id,
               "tags", item.tags
             )
           end)
           """
  end

  test "keys that are not Lua names are read with brackets and escaped" do
    body =
      ~s({"temperature 2m": 1, "end": 2, "a\\"b": 3, "back\\\\slash": 4, "new\\nline": 5,) <>
        ~s( "tab\\u0001": 6, "é": 7, "9lives": {"x": 1}, "": 8, "ok_1": 9})

    source = assert_round_trip(body)
    assert source =~ ~s("temperature 2m", payload["temperature 2m"])
    assert source =~ ~s("end", payload["end"])
    assert source =~ ~s("a\\"b", payload["a\\"b"])
    assert source =~ ~s("back\\\\slash", payload["back\\\\slash"])
    assert source =~ ~s("new\\nline", payload["new\\nline"])
    assert source =~ ~s("tab\\001", payload["tab\\001"])
    assert source =~ ~s("é", payload["é"])
    assert source =~ ~s(local v_9lives = payload["9lives"] or {})
    assert source =~ ~s("ok_1", payload.ok_1)
  end

  test "local names never shadow the helpers or repeat" do
    body = ~s({"map": {"x": 1}, "json": {"x": 1}, "a": {"map": {"y": 2}}})
    source = assert_round_trip(body)
    assert source =~ "local map_2 = payload.map or {}"
    assert source =~ "local json_2 = payload.json or {}"
    assert source =~ "local map_3 = a.map or {}"
  end

  test "a missing parent gives nulls, not an error" do
    source = starter!(~s({"a": {"b": 1}, "list": [{"c": 1}]}))
    assert {:ok, opts} = Script.init(%{"direction" => "response", "source" => source})
    assert {:ok, out, _meta} = Script.run(~s({"other": true}), opts, @context)
    assert out == ~s({"a":{"b":null},"list":[]})
  end

  test "a body with nothing to spell out returns payload" do
    for body <- [~s({}), ~s([]), ~s([1, 2]), ~s([{}]), ~s([{"a": 1}, 2])] do
      assert Starter.from_json(body) == {:ok, "return payload\n"}
    end

    assert Starter.default_source() == "return payload\n"
  end

  test "no starter for a body that is not a JSON object or array" do
    for body <- ["not json", "42", ~s("text"), "null", "", nil] do
      assert Starter.from_json(body) == :error
    end
  end

  test "no starter larger than a step takes" do
    keys = Enum.map_join(1_000..4_999, ",", &~s("k#{&1}":0))
    body = "{" <> keys <> "}"
    assert byte_size(body) < Settings.max_source_bytes()
    assert Starter.from_json(body) == :error
  end
end
