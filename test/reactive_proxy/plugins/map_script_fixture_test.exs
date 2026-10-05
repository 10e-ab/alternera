defmodule ReactiveProxy.Plugins.MapScriptFixtureTest do
  @moduledoc """
  The acceptance example: the Mule DataWeave mapping in
  `test/support/fixtures/dataweave/item_mapping.dwl` written as a Map step
  and as a Script step. Both give what DataWeave gives
  (`ReactiveProxy.DataWeaveFixture.expected/1`) for a generated input of a
  few hundred items, byte for byte the same as each other: an item without
  a field gets the key with null, keys come in the mapping's order, and a
  one-element array stays an array.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.DataWeaveFixture
  alias ReactiveProxy.Plugins.Map, as: MapPlugin
  alias ReactiveProxy.Plugins.Script

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "fixture",
    step: 0,
    phase: :response_body
  }

  @items 400

  setup_all do
    {:ok, map} = MapPlugin.init(DataWeaveFixture.map_settings())
    {:ok, script} = Script.init(DataWeaveFixture.script_settings())
    %{map: map, script: script}
  end

  test "the fixture is the 30-field mapping, its field names as given" do
    mapping = DataWeaveFixture.mapping()
    assert length(mapping) == 30
    assert {"warehouse_code", "WarheouseCode"} in mapping
    assert List.first(mapping) == {"company_code", "CompanyCode"}

    assert List.last(mapping) ==
             {"stored_with_unique_item_serial_number", "Stored_With_Unique_Serial_Number"}

    assert DataWeaveFixture.dataweave() =~ "payload.resultSet1 map (item) ->"
  end

  test "Map and Script give DataWeave's output, identical to each other", ctx do
    body = DataWeaveFixture.input(@items)
    expected = DataWeaveFixture.expected(@items)

    assert {:ok, map_out, %{items: @items}} = MapPlugin.response_body(body, ctx.map, @context)
    assert {:ok, script_out, %{time_us: _}} = Script.response_body(body, ctx.script, @context)

    assert Jason.decode!(map_out, objects: :ordered_objects) == expected
    assert script_out == map_out
  end

  test "an item missing fields keeps their keys with null", ctx do
    body = DataWeaveFixture.input(7)
    {:ok, out, _} = MapPlugin.response_body(body, ctx.map, @context)
    seventh = out |> Jason.decode!(objects: :ordered_objects) |> List.last()

    assert Enum.map(seventh.values, &elem(&1, 0)) ==
             Enum.map(DataWeaveFixture.mapping(), &elem(&1, 0))

    assert {"long_description", nil} in seventh.values
    assert {"vat", nil} in seventh.values
    assert {"weight", nil} in seventh.values

    assert {:ok, ^out, _} = Script.response_body(body, ctx.script, @context)
  end

  test "a one-element result set gives a one-element array, never a bare object", ctx do
    body = DataWeaveFixture.input(1)

    for {plugin, opts} <- [{MapPlugin, ctx.map}, {Script, ctx.script}] do
      assert {:ok, out, _} = plugin.response_body(body, opts, @context)
      assert [%{"company_code" => 100}] = Jason.decode!(out)
    end
  end
end
