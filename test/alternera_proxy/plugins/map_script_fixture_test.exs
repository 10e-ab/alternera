defmodule AlterneraProxy.Plugins.MapScriptFixtureTest do
  @moduledoc """
  The acceptance example: the 30-field item mapping in
  `test/support/fixtures/item_mapping/fields.txt` written as a Map step
  and as a Script step. Both give the mapping's output
  (`AlterneraProxy.ItemMappingFixture.expected/1`) for a generated input of a
  few hundred items, byte for byte the same as each other: an item without
  a field gets the key with null, keys come in the mapping's order, and a
  one-element array stays an array.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.ItemMappingFixture
  alias AlterneraProxy.Plugin.CallAdapter
  alias AlterneraProxy.Plugins.Map, as: MapPlugin
  alias AlterneraProxy.Plugins.Script
  alias AlterneraProxy.ScriptStep

  @context %{
    tenant_id: "00000000-0000-0000-0000-000000000000",
    pipeline_id: "00000000-0000-0000-0000-000000000001",
    pipeline_name: "fixture",
    step: 0,
    phase: :response_body,
    # The fixture is JSON, so the body the script's `json.encode` makes
    # leaves the header as it was.
    content_type: "application/json"
  }

  @items 400

  setup_all do
    {:ok, map} = MapPlugin.init(ItemMappingFixture.map_settings())
    {:ok, script} = ScriptStep.init(ItemMappingFixture.script_settings())
    %{map: map, script: script}
  end

  # A held body, as the proxy runs a step of either shape (`Plugin.CallAdapter`).
  defp held(MapPlugin, body, opts),
    do:
      CallAdapter.run(
        MapPlugin,
        :response_body,
        body,
        opts,
        CallAdapter.extras(MapPlugin, ItemMappingFixture.map_settings()),
        @context
      )

  defp held(Script, body, opts), do: ScriptStep.run(body, opts, @context)

  test "the fixture is the 30-field mapping, its field names as given" do
    mapping = ItemMappingFixture.mapping()
    assert length(mapping) == 30
    assert {"warehouse_code", "WarheouseCode"} in mapping
    assert List.first(mapping) == {"company_code", "CompanyCode"}

    assert List.last(mapping) ==
             {"stored_with_unique_item_serial_number", "Stored_With_Unique_Serial_Number"}
  end

  test "Map and Script give the mapping's output, identical to each other", ctx do
    body = ItemMappingFixture.input(@items)
    expected = ItemMappingFixture.expected(@items)

    assert {:ok, map_out, %{items: @items}} = held(MapPlugin, body, ctx.map)
    assert {:ok, script_out, %{time_us: _}} = held(Script, body, ctx.script)

    assert Jason.decode!(map_out, objects: :ordered_objects) == expected
    assert script_out == map_out
  end

  test "an item missing fields keeps their keys with null", ctx do
    body = ItemMappingFixture.input(7)
    {:ok, out, _} = held(MapPlugin, body, ctx.map)
    seventh = out |> Jason.decode!(objects: :ordered_objects) |> List.last()

    assert Enum.map(seventh.values, &elem(&1, 0)) ==
             Enum.map(ItemMappingFixture.mapping(), &elem(&1, 0))

    assert {"long_description", nil} in seventh.values
    assert {"vat", nil} in seventh.values
    assert {"weight", nil} in seventh.values

    assert {:ok, ^out, _} = held(Script, body, ctx.script)
  end

  test "a one-element result set gives a one-element array, never a bare object", ctx do
    body = ItemMappingFixture.input(1)

    for {plugin, opts} <- [{MapPlugin, ctx.map}, {Script, ctx.script}] do
      assert {:ok, out, _} = held(plugin, body, opts)
      assert [%{"company_code" => 100}] = Jason.decode!(out)
    end
  end
end
