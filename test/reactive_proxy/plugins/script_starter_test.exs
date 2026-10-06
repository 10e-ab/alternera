defmodule ReactiveProxy.Plugins.ScriptStarterTest do
  @moduledoc """
  `Script.Starter`: the starter script written from a sample JSON body
  (decode the body into `input`, rebuild it into `output`, return
  `json.encode(output)` with the incoming content type),
  its rules (dot or bracket reads, locals for nested objects, `map` over
  arrays of objects, values read as they are) and, for each shape, that the
  script run through the plugin gives the sample back unchanged, key order
  included; and `from_body/1`, which gives any other body that is not
  empty `return body`, and the default source, `return body`.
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
           local input = json.decode(body)
           local current_units = input.current_units or {}

           local output = obj(
             "latitude", input.latitude,
             "current_units", obj(
               "time", current_units.time
             ),
             "items", map(input.items or {}, function(item)
               return obj(
                 "id", item.id,
                 "name", item.name
               )
             end)
           )

           return json.encode(output), content_type
           """

    assert_round_trip(body)
  end

  test "a flat object keeps its key order" do
    source = assert_round_trip(~s({"z": 1, "a": "two", "m": null, "b": true, "f": 2.25}))
    assert source =~ ~s("z", input.z,\n  "a", input.a)
  end

  test "deep nesting reads each object once into a local, parents first" do
    body = ~s({"a": {"b": {"c": {"d": 1}}, "e": [1, 2]}, "f": {}})
    source = assert_round_trip(body)

    assert source =~
             "local input = json.decode(body)\nlocal a = input.a or {}\n" <>
               "local b = a.b or {}\nlocal c = b.c or {}\n\nlocal output = obj("

    # An empty object and an array of scalars are read as they are.
    assert source =~ ~s("f", input.f)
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
    assert source =~ "map(input.orders or {}, function(item)\n"
    assert source =~ "    local customer = item.customer or {}\n"
    assert source =~ "map(item.lines or {}, function(item_2)\n"
  end

  test "a root array of objects maps over the decoded body" do
    source = assert_round_trip(~s([{"id": 1, "tags": ["a", "b"]}, {"id": 2, "tags": []}]))

    assert source == """
           local input = json.decode(body)

           local output = map(input, function(item)
             return obj(
               "id", item.id,
               "tags", item.tags
             )
           end)

           return json.encode(output), content_type
           """
  end

  test "keys that are not Lua names are read with brackets and escaped" do
    body =
      ~s({"temperature 2m": 1, "end": 2, "a\\"b": 3, "back\\\\slash": 4, "new\\nline": 5,) <>
        ~s( "tab\\u0001": 6, "é": 7, "9lives": {"x": 1}, "": 8, "ok_1": 9})

    source = assert_round_trip(body)
    assert source =~ ~s("temperature 2m", input["temperature 2m"])
    assert source =~ ~s("end", input["end"])
    assert source =~ ~s("a\\"b", input["a\\"b"])
    assert source =~ ~s("back\\\\slash", input["back\\\\slash"])
    assert source =~ ~s("new\\nline", input["new\\nline"])
    assert source =~ ~s("tab\\001", input["tab\\001"])
    assert source =~ ~s("é", input["é"])
    assert source =~ ~s(local v_9lives = input["9lives"] or {})
    assert source =~ ~s("ok_1", input.ok_1)
  end

  test "local names never shadow the helpers or repeat" do
    body = ~s({"map": {"x": 1}, "json": {"x": 1}, "a": {"map": {"y": 2}}})
    source = assert_round_trip(body)
    assert source =~ "local map_2 = input.map or {}"
    assert source =~ "local json_2 = input.json or {}"
    assert source =~ "local map_3 = a.map or {}"
  end

  test "a missing parent gives nulls, not an error" do
    source = starter!(~s({"a": {"b": 1}, "list": [{"c": 1}]}))
    assert {:ok, opts} = Script.init(%{"direction" => "response", "source" => source})
    assert {:ok, out, _meta} = Script.run(~s({"other": true}), opts, @context)
    assert out == ~s({"a":{"b":null},"list":[]})
  end

  test "a body with nothing to spell out returns body" do
    for body <- [~s({}), ~s([]), ~s([1, 2]), ~s([{}]), ~s([{"a": 1}, 2])] do
      assert Starter.from_json(body) == {:ok, "return body\n"}
    end
  end

  test "a starter decodes the body itself and returns the incoming content type" do
    source = starter!(~s({"a": 1}))

    assert source ==
             "local input = json.decode(body)\n\nlocal output = obj(\n  \"a\", input.a\n)\n" <>
               "\nreturn json.encode(output), content_type\n"
  end

  test "a step without a sample starts with return body, which changes no byte" do
    assert Starter.default_source() == "return body\n"

    assert {:ok, opts} =
             Script.init(%{"direction" => "response", "source" => Starter.default_source()})

    for body <- [~s({ "b" : 1, "a" : [ 1 ] }), "plain text", <<0, 255, 1>>] do
      assert {:ok, ^body, _meta} = Script.run(body, opts, @context)
    end
  end

  test "from_body: the JSON starter for JSON, return body for any other body" do
    json = ~s({"a": {"b": 1}})
    assert Starter.from_body(json) == Starter.from_json(json)

    for body <- ["not json", "a=1&b=2", "42", ~s("text"), "null", <<0, 255, 254>>] do
      assert Starter.from_body(body) == {:ok, "return body\n"}
    end

    # A JSON body whose starter would be too large still gets a pass-through.
    keys = Enum.map_join(1_000..4_999, ",", &~s("k#{&1}":0))
    assert Starter.from_body("{" <> keys <> "}") == {:ok, "return body\n"}

    assert Starter.from_body("") == :error
    assert Starter.from_body(nil) == :error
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
