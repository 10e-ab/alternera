defmodule AlterneraProxy.Plugins.MapTest do
  @moduledoc """
  The Map plugin: settings checked and compiled by `init/1` (every refusal
  names its field), and the mapping itself, with the missing-field
  semantics, defaults, constants, nested output keys, `each` over the root
  or a nested array, `in_place` output, key order and duplicate keys kept,
  and the skips.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Plugin
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugin.Location
  alias AlterneraProxy.Plugins.Map, as: MapPlugin

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "map",
    step: 0,
    phase: :response_body
  }

  defp settings(fields, extra \\ %{}),
    do: Map.merge(%{"direction" => "response", "fields" => fields}, extra)

  defp init!(settings) do
    assert {:ok, opts} = MapPlugin.init(settings)
    opts
  end

  # A held body, as the proxy runs the step (`Plugin.CallAdapter`): the same
  # filter as the streamed path, fed the whole body.
  defp run(settings, body), do: held(settings, :response_body, body)

  defp held(settings, phase, body),
    do:
      CallAdapter.run(
        MapPlugin,
        phase,
        body,
        init!(settings),
        CallAdapter.extras(MapPlugin, settings),
        @context
      )

  # The step with a view of the exchange, as the runner runs it: the body
  # it leaves is the scratch view's, which the runner adopts.
  defp viewed(settings, body) do
    view = Map.put(Location.empty_view(), :response_body, body)

    CallAdapter.run(
      MapPlugin,
      :response_body,
      body,
      init!(settings),
      CallAdapter.extras(MapPlugin, settings),
      Map.put(@context, :view, view)
    )
  end

  defp run!(settings, body) do
    assert {:ok, out, summary} = run(settings, body)
    {out, summary}
  end

  describe "init/1" do
    test "is registered under the id map, free" do
      assert {:ok, MapPlugin} = PluginRegistry.fetch("map")
      assert %{id: "map", name: "Map", feature: nil} = MapPlugin.__plugin__()
    end

    test "compiles paths into segments and literals into values" do
      opts =
        init!(
          settings(
            [
              %{"to" => "code", "from" => "$.Item.Code"},
              %{"to" => "source", "value" => ~s("erp")},
              %{"to" => "price.list", "from" => "Price", "default" => "0"}
            ],
            %{"each" => "resultSet1"}
          )
        )

      assert opts == %{
               direction: :response,
               each: ["resultSet1"],
               output: :array,
               missing: :null,
               fields: 3,
               tree: [
                 {"code", {:from, ["Item", "Code"], :none}},
                 {"source", {:value, "erp"}},
                 {"price", {:object, [{"list", {:from, ["Price"], {:default, 0}}}]}}
               ]
             }
    end

    test "each: absent maps the root object, blank or $ make the root the array" do
      assert %{each: nil} = init!(settings([]))
      assert %{each: []} = init!(settings([], %{"each" => ""}))
      assert %{each: []} = init!(settings([], %{"each" => "$"}))
      assert %{each: ["a", "0", "b"]} = init!(settings([], %{"each" => "$.a.0.b"}))
    end

    test "requires a direction and picks the body phase from it" do
      assert {:error, ["Map needs a direction: request or response"]} =
               MapPlugin.init(%{"fields" => []})

      assert {:error, [~s(Map direction must be request or response, got "both")]} =
               MapPlugin.init(%{"direction" => "both"})

      for {direction, phase} <- [{"request", :request_body}, {"response", :response_body}] do
        settings = %{"direction" => direction}

        assert CallAdapter.requirements(
                 MapPlugin,
                 init!(settings),
                 CallAdapter.extras(MapPlugin, settings)
               ) ==
                 [phase]
      end
    end

    test "refuses a bad output, missing mode or unknown setting" do
      assert {:error, [~s(Map output must be array or in_place, got "inline")]} =
               MapPlugin.init(settings([], %{"output" => "inline"}))

      assert {:error, [~s(Map missing must be null or omit, got "skip")]} =
               MapPlugin.init(settings([], %{"missing" => "skip"}))

      assert {:error, ["Unknown Map setting(s): mapping"]} =
               MapPlugin.init(settings([], %{"mapping" => []}))

      assert {:error, ["Map settings must be an object"]} = MapPlugin.init([])
    end

    test "refuses a field without or with both of from and value, naming it" do
      assert {:error, ["field 2 (b): needs a from or a value"]} =
               MapPlugin.init(settings([%{"to" => "a", "from" => "A"}, %{"to" => "b"}]))

      assert {:error, ["field 1 (a): has both a from and a value; keep one"]} =
               MapPlugin.init(settings([%{"to" => "a", "from" => "A", "value" => "1"}]))

      assert {:error, ["field 1 (a): a default applies to a from, not to a value"]} =
               MapPlugin.init(settings([%{"to" => "a", "value" => "1", "default" => "2"}]))

      # A blank cell from the editor counts as absent.
      assert %{fields: 1} = init!(settings([%{"to" => "a", "from" => "A", "value" => ""}]))
    end

    test "refuses a field without a to, a duplicate to, or two tos that clash" do
      assert {:error, ["field 1: needs a to"]} = MapPlugin.init(settings([%{"from" => "A"}]))

      assert {:error, ["field 2 (a): the same to as an earlier field"]} =
               MapPlugin.init(
                 settings([%{"to" => "a", "from" => "A"}, %{"to" => "a", "from" => "B"}])
               )

      assert {:error, ["field 2 (price.list): clashes with another field's to"]} =
               MapPlugin.init(
                 settings([
                   %{"to" => "price", "from" => "P"},
                   %{"to" => "price.list", "from" => "L"}
                 ])
               )

      assert {:error, ["field 2 (price): clashes with another field's to"]} =
               MapPlugin.init(
                 settings([
                   %{"to" => "price.list", "from" => "L"},
                   %{"to" => "price", "from" => "P"}
                 ])
               )
    end

    test "refuses a field that is not an object or has an unknown key" do
      assert {:error, ["field 1: expected an object, got \"a\""]} =
               MapPlugin.init(settings(["a"]))

      assert {:error, ["field 1 (a): unknown key(s) form"]} =
               MapPlugin.init(settings([%{"to" => "a", "form" => "A"}]))

      assert {:error, ["Map fields must be a list, got %{}"]} =
               MapPlugin.init(settings(%{}))
    end

    test "accepts atom keys, as code writes them" do
      assert %{fields: 1} =
               init!(%{direction: "request", fields: [%{to: "a", from: "A"}]})
    end

    test "settings_schema/0 lists the keys init/1 takes, with its values" do
      schema = MapPlugin.settings_schema()
      assert Enum.map(schema, & &1.key) == ~w(direction each output missing fields)

      by_key = Map.new(schema, &{&1.key, &1})
      assert by_key["direction"].values == ~w(request response)
      assert by_key["output"].values == ~w(array in_place)
      assert by_key["missing"].values == ~w(null omit)

      %{item: %{fields: field_schema}} = by_key["fields"]
      assert Enum.map(field_schema, & &1.key) == ~w(to from value default)

      # Every value the schema lists is taken; a key it does not list is not.
      for direction <- by_key["direction"].values,
          output <- by_key["output"].values,
          missing <- by_key["missing"].values do
        assert {:ok, _} =
                 MapPlugin.init(%{
                   "direction" => direction,
                   "each" => "items",
                   "output" => output,
                   "missing" => missing,
                   "fields" => [
                     %{"to" => "a", "from" => "A", "default" => "0"},
                     %{"to" => "b", "value" => "1"}
                   ]
                 })
      end

      assert {:error, _} = MapPlugin.init(%{"direction" => "request", "other" => 1})
      assert {:error, _} = MapPlugin.init(settings([%{"to" => "a", "from" => "A", "x" => 1}]))
    end

    test "describe/1 words the step for the pipeline list" do
      fields = Enum.map(1..30, &%{"to" => "f#{&1}", "from" => "F#{&1}"})

      assert MapPlugin.describe(settings(fields, %{"each" => "resultSet1"})) ==
               "Response: each of resultSet1 → 30 fields"

      assert MapPlugin.describe(settings(Enum.take(fields, 1), %{"each" => ""})) ==
               "Response: each of $ → 1 field"

      assert MapPlugin.describe(%{"direction" => "request"}) == "Request: 0 fields"
      assert MapPlugin.describe(%{}) == "No direction: 0 fields"
    end
  end

  describe "mapping one object (no each)" do
    test "the body becomes the mapped object, in the fields' order" do
      {out, summary} =
        run!(
          settings([
            %{"to" => "b", "from" => "B"},
            %{"to" => "a", "from" => "A"},
            %{"to" => "deep", "from" => "x.y.0"}
          ]),
          ~s({"A": 1, "B": "two", "x": {"y": [true]}})
        )

      assert out == ~s({"b":"two","a":1,"deep":true})
      assert summary == %{}
    end

    test "a missing or null source gives null and keeps the key" do
      {out, _} =
        run!(
          settings([%{"to" => "a", "from" => "A"}, %{"to" => "b", "from" => "B.C"}]),
          ~s({"A": null})
        )

      assert out == ~s({"a":null,"b":null})
    end

    test "missing omit leaves the key out, and an object left empty goes too" do
      fields = [
        %{"to" => "a", "from" => "A"},
        %{"to" => "nested.x", "from" => "X"},
        %{"to" => "kept", "from" => "K"}
      ]

      {out, _} = run!(settings(fields, %{"missing" => "omit"}), ~s({"A": null, "K": 0}))
      assert out == ~s({"kept":0})
    end

    test "a default applies to a missing or null source, before missing" do
      fields = [
        %{"to" => "a", "from" => "A", "default" => "0"},
        %{"to" => "b", "from" => "B", "default" => ~s("none")},
        %{"to" => "c", "from" => "C", "default" => "[]"},
        %{"to" => "d", "from" => "D", "default" => "not json"}
      ]

      {out, _} = run!(settings(fields, %{"missing" => "omit"}), ~s({"B": null, "C": [1]}))
      assert out == ~s({"a":0,"b":"none","c":[1],"d":"not json"})
    end

    test "a value is a JSON literal; text that is not JSON is a string" do
      fields = [
        %{"to" => "source", "value" => ~s("erp")},
        %{"to" => "n", "value" => "42"},
        %{"to" => "o", "value" => ~s({"k": [1, 2]})},
        %{"to" => "s", "value" => "plain text"},
        %{"to" => "z", "value" => "null"}
      ]

      {out, _} = run!(settings(fields), ~s({}))
      assert out == ~s({"source":"erp","n":42,"o":{"k":[1,2]},"s":"plain text","z":null})
    end

    test "nested to paths build objects, placed where their first field is" do
      fields = [
        %{"to" => "price.list", "from" => "List"},
        %{"to" => "name", "from" => "Name"},
        %{"to" => "price.net", "from" => "Net"},
        %{"to" => "price.tax.rate", "value" => "0.25"}
      ]

      {out, _} = run!(settings(fields), ~s({"Name": "x", "Net": 8, "List": 10}))
      assert out == ~s({"price":{"list":10,"net":8,"tax":{"rate":0.25}},"name":"x"})
    end

    test "duplicate keys in the input are read by their first occurrence" do
      {out, _} =
        run!(settings([%{"to" => "a", "from" => "A"}]), ~s({"A": "first", "A": "second"}))

      assert out == ~s({"a":"first"})
    end

    test "a root that is not an object skips" do
      assert {:skip, :not_an_object} = run(settings([]), "[1, 2]")
      assert {:skip, :not_an_object} = run(settings([]), "42")
    end
  end

  describe "each" do
    @fields [%{"to" => "id", "from" => "Id"}, %{"to" => "name", "from" => "Name"}]

    test "maps every element of a nested array; the body becomes the array" do
      body = ~s({"meta": 1, "data": {"items": [{"Id": 1, "Name": "a"}, {"Id": 2}]}})
      {out, summary} = run!(settings(@fields, %{"each" => "data.items"}), body)

      assert out == ~s([{"id":1,"name":"a"},{"id":2,"name":null}])
      assert summary == %{items: 2}
    end

    test "maps the root array with $ or a blank each" do
      for each <- ["$", ""] do
        {out, summary} = run!(settings(@fields, %{"each" => each}), ~s([{"Id": 7}]))
        assert out == ~s([{"id":7,"name":null}])
        assert summary == %{items: 1}
      end
    end

    test "a one-element array stays an array, and an empty one maps to []" do
      {out, _} = run!(settings(@fields, %{"each" => "rows"}), ~s({"rows": [{"Id": 1}]}))
      assert out == ~s([{"id":1,"name":null}])

      assert {:ok, "[]", %{items: 0}} =
               run(settings(@fields, %{"each" => "rows"}), ~s({"rows": []}))
    end

    test "an element that is not an object maps with every field missing" do
      {out, _} = run!(settings(@fields, %{"each" => "rows"}), ~s({"rows": [3, null]}))
      assert out == ~s([{"id":null,"name":null},{"id":null,"name":null}])
    end

    test "in_place replaces the array where it stands and keeps the rest intact" do
      body =
        ~s({"z": 1, "data": {"before": [], "items": [{"Id": 1, "X": 0}], "after": {"k": "v"}}, "a": null})

      {out, summary} =
        run!(settings(@fields, %{"each" => "data.items", "output" => "in_place"}), body)

      assert out ==
               ~s({"z":1,"data":{"before":[],"items":[{"id":1,"name":null}],"after":{"k":"v"}},"a":null})

      assert summary == %{items: 1}
    end

    test "in_place through an array index and on the root" do
      body = ~s({"pages": [{"rows": [{"Id": 1}]}, {"rows": [{"Id": 2}]}]})

      {out, _} =
        run!(settings(@fields, %{"each" => "pages.1.rows", "output" => "in_place"}), body)

      assert out == ~s({"pages":[{"rows":[{"Id":1}]},{"rows":[{"id":2,"name":null}]}]})

      {out, _} =
        run!(settings(@fields, %{"each" => "$", "output" => "in_place"}), ~s([{"Id": 3}]))

      assert out == ~s([{"id":3,"name":null}])
    end

    # With a view, as the runner runs it, `each` inside the body maps
    # through the body's document (`json_doc?/1`): an element at a time,
    # the same result as the decode. In place, the rest of the text keeps
    # its own bytes.
    test "through the document, each gives what the decode gives" do
      bodies = [
        ~s({"rows": [{"Id": 1, "Name": "a"}, {"Id": 2}, 3, null]}),
        ~s({"rows": []}),
        ~s({"z": 1, "data": {"items": [{"Id": 1, "X": 0}], "after": {"k": "v"}}, "a": null}),
        ~s({"pages": [{"rows": [{"Id": 1}]}, {"rows": [{"Id": 2}]}]})
      ]

      eaches = ["rows", "data.items", "pages.1.rows"]

      for body <- bodies, each <- eaches, output <- ["array", "in_place"] do
        settings = settings(@fields, %{"each" => each, "output" => output})

        case run(settings, body) do
          {:ok, out, summary} ->
            assert {:ok, _body, ^summary, %{scratch: {view, _log}}} = viewed(settings, body)

            assert Jason.decode!(view.response_body) == Jason.decode!(out),
                   "#{each} #{output} of #{body}"

          {:skip, reason} ->
            assert {:skip, ^reason} = viewed(settings, body)
        end
      end

      assert {:skip, :not_json} = viewed(settings(@fields, %{"each" => "rows"}), "nope")
    end

    test "each that does not lead to an array skips" do
      assert {:skip, :each_not_an_array} =
               run(settings(@fields, %{"each" => "data"}), ~s({"data": {"Id": 1}}))

      assert {:skip, :each_not_an_array} =
               run(settings(@fields, %{"each" => "nope"}), ~s({"data": []}))

      assert {:skip, :each_not_an_array} = run(settings(@fields, %{"each" => "$"}), ~s({}))
    end
  end

  test "a body that is not JSON skips" do
    assert {:skip, :not_json} = run(settings([]), "<xml/>")
    assert {:skip, :not_json} = run(settings([]), "")
  end

  describe "each over the root array, on a held body" do
    @each_root %{"each" => "$"}

    test "skips as the whole body would: not JSON, or JSON that is no array" do
      each = settings(@fields, @each_root)
      assert {:skip, :not_json} = run(each, "nope")
      assert {:skip, :not_json} = run(each, "")
      assert {:skip, :not_json} = run(each, ~s([{"Id": 1}] trailing))
      assert {:skip, :not_json} = run(each, ~s([{"Id": 1}, nope]))
      assert {:skip, :not_json} = run(each, ~s([{"Id": 1}))
      assert {:skip, :each_not_an_array} = run(each, ~s({"Id": 1}))
    end

    test "maps an element over the 16 MB a stream allows" do
      blob = String.duplicate("x", 17 * 1024 * 1024)
      body = ~s([{"Id": 1, "Name": "#{blob}"}])

      assert {:ok, out, %{items: 1}} = run(settings(@fields, @each_root), body)
      assert byte_size(out) > 17 * 1024 * 1024
    end
  end

  test "the request phase maps the same way" do
    settings = %{"direction" => "request", "fields" => [%{"to" => "x", "from" => "X"}]}
    assert {:ok, ~s({"x":1}), %{}} = held(settings, :request_body, ~s({"X": 1}))
  end

  # `each` over the root array streams (`AlterneraProxy.Plugin`'s "Streaming
  # steps"): each element is mapped as it completes (`JsonArrayStream`).
  describe "streaming" do
    @fields [
      %{"to" => "id", "from" => "Id"},
      %{"to" => "name.full", "from" => "Name", "default" => ~s("?")}
    ]

    defp stream_run(opts, pieces) do
      {:ok, first, state} = CallAdapter.stream_init(MapPlugin, opts, @context)

      Enum.reduce_while(pieces, {[first], state}, fn piece, {out, state} ->
        case CallAdapter.stream_chunk(piece, state) do
          {:ok, more, state} -> {:cont, {[out, more], state}}
          {:error, type, message} -> {:halt, {:error, type, message}}
        end
      end)
      |> case do
        {:error, _type, _message} = error ->
          error

        {out, state} ->
          case CallAdapter.stream_finish(state) do
            {:ok, last, summary} -> {:ok, IO.iodata_to_binary([out, last]), summary}
            {:skip, last, reason} -> {:skip, IO.iodata_to_binary([out, last]), reason}
            {:error, _type, _message} = error -> error
          end
      end
    end

    defp cut_three(text) do
      n = byte_size(text)

      for i <- 0..n//3, j <- i..n//5 do
        [binary_part(text, 0, i), binary_part(text, i, j - i), binary_part(text, j, n - j)]
      end
    end

    test "streams over the root array only" do
      assert Plugin.streams(MapPlugin, init!(settings(@fields, %{"each" => ""}))) == true
      assert Plugin.streams(MapPlugin, init!(settings(@fields, %{"each" => "$"}))) == true

      assert {:holds, "the root object is mapped whole"} =
               Plugin.streams(MapPlugin, init!(settings(@fields)))

      assert {:holds, "each names an array inside the body"} =
               Plugin.streams(MapPlugin, init!(settings(@fields, %{"each" => "resultSet1"})))
    end

    test "gives what the whole-body path gives, however the body is cut" do
      body =
        ~s( [ {"Id":1,"Name":"a]"} , {"Id":2} , 7 , {"Id":"x\\"","Name":null,"Id":3} ] )

      opts = init!(settings(@fields, %{"each" => ""}))
      {:ok, whole, %{items: 4}} = run(settings(@fields, %{"each" => ""}), body)

      for pieces <- cut_three(body) do
        assert {:ok, ^whole, %{items: 4}} = stream_run(opts, pieces), inspect(pieces)
      end
    end

    test "an empty array maps to an empty array" do
      opts = init!(settings(@fields, %{"each" => ""}))
      assert {:ok, "[]", %{items: 0}} = stream_run(opts, ["[", " ]"])
    end

    # Told apart before anything was sent: it goes on as it came, as the
    # held path skips it.
    test "a body that is not an array goes on as it came" do
      opts = init!(settings(@fields, %{"each" => ""}))
      body = ~s( {"Id":1} )

      assert {:skip, :each_not_an_array} = run(settings(@fields, %{"each" => ""}), body)

      assert {:skip, ^body, :each_not_an_array} = stream_run(opts, [" ", "{\"Id\":1} "])

      assert {:skip, "", :not_json} = stream_run(opts, [""])
    end

    # Elements already went out: the body cannot be skipped any more.
    # The bytes are the body's failure, not the step's (`malformed_body`,
    # `Pipelines.Runner.stream_body_failure?/1`).
    test "an array that breaks off partway fails the step with malformed_body" do
      opts = init!(settings(@fields, %{"each" => ""}))

      for {body, reason} <- [
            {~s([{"Id":1},{"Id" 2}]), "element_not_json"},
            {~s([{"Id":1},]), "empty_element"},
            {~s([{"Id":1}), "array_not_closed"}
          ] do
        assert {:error, :malformed_body, message} = stream_run(opts, [body])
        assert message == "the body stopped being a JSON array (#{reason})"
      end
    end

    # Held, nothing went out yet: the step skips and the body goes on as it
    # came, where streamed it fails (the one difference, documented).
    # Held, the body is not out yet: it skips as a whole body that is no
    # JSON does (`Mapper.run/2`), where a stream fails `malformed_body`.
    test "held, an array that breaks off skips the step as not JSON" do
      settings = settings(@fields, %{"each" => ""})

      for body <- [~s([{"Id":1},{"Id" 2}]), ~s([{"Id":1},]), ~s([{"Id":1})] do
        assert {:skip, :not_json} = run(settings, body)
      end
    end

    # Held and streamed give the same body for the same input: the same
    # filter, fed the whole body or in pieces. A skip's reason is the whole
    # body's when held (no JSON is `not_json`), the first bytes' streamed.
    test "held and streamed agree on the outcome" do
      settings = settings(@fields, %{"each" => ""})
      opts = init!(settings)

      for body <- [
            ~s([{"Id":1},{"Id":2,"Name":"b"}]),
            "[]",
            ~s({"Id":1}),
            "<html>no</html>",
            "",
            ~s(  [ 7 , {"Name":null} ]  )
          ] do
        streamed = stream_run(opts, [body])

        case run(settings, body) do
          {:ok, out, summary} -> assert {:ok, ^out, ^summary} = streamed, body
          {:skip, _reason} -> assert {:skip, ^body, _reason} = streamed, body
        end
      end
    end
  end
end
