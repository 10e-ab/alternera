defmodule AlterneraWeb.SurfaceInventoryTest do
  @moduledoc """
  The inventory `mix alternera.surfaces` prints: routes and tools read from
  the declarations, and what reaches an action from the compiled code.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.Pipeline
  alias Alternera.Specs.Spec
  alias AlterneraWeb.SurfaceInventory

  setup_all do
    %{actions: SurfaceInventory.actions()}
  end

  defp row(actions, resource, action),
    do: Enum.find(actions, &(&1.resource == resource and &1.action == action))

  test "a routed action carries its JSON:API routes and the tools that reach it", ctx do
    row = row(ctx.actions, Pipeline, :destroy)
    assert Enum.any?(row.routes, &String.starts_with?(&1, "DELETE "))
    assert :delete_pipeline in row.tools
  end

  test "an action is listed for every domain that holds records", ctx do
    listed = MapSet.new(ctx.actions, & &1.domain)
    assert MapSet.subset?(listed, MapSet.new(SurfaceInventory.domains()))
    refute Alternera.Mcp in listed
    assert Enum.any?(ctx.actions, &(&1.resource == Spec and &1.tools != []))
  end

  test "every declared tool is listed once, and the plain routes are under /api" do
    names = Enum.map(SurfaceInventory.tools(), & &1.name)
    assert names == Enum.uniq(names)
    assert :list_specs in names

    routes = SurfaceInventory.controller_routes()
    assert Enum.any?(routes, fn {_verb, path, _, _} -> path =~ "/export/selection" end)
    assert Enum.all?(routes, fn {_verb, path, _, _} -> String.starts_with?(path, "/api") end)
  end
end
