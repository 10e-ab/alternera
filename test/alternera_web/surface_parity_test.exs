defmodule AlterneraWeb.SurfaceParityTest do
  @moduledoc """
  Every MCP tool has a route on the HTTP API, or an entry in
  `AlterneraWeb.SurfaceParity` saying which route does the same or why there
  is none. The second half holds the routes themselves together: the domains
  are matched in order, so one route can hide another.
  """
  use ExUnit.Case, async: true

  alias AlterneraWeb.AshJsonApiRouter
  alias AlterneraWeb.SurfaceInventory
  alias AlterneraWeb.SurfaceParity

  test "every tool has a route or an entry" do
    assert SurfaceParity.gaps() == [],
           """
           These MCP tools have no API route:

             #{Enum.join(SurfaceParity.gaps(), "\n  ")}

           Give each a `route` in its module's `json_api` block
           (Alternera.Mcp.ApiRoutes), or list it in AlterneraWeb.SurfaceParity
           with the route that does the same or the reason it has none.
           """
  end

  test "every entry names a tool there is, once" do
    tools = MapSet.new(SurfaceInventory.tools(), & &1.name)
    covered = SurfaceParity.covered() |> Map.keys() |> MapSet.new()
    excluded = SurfaceParity.excluded() |> Map.keys() |> MapSet.new()

    assert MapSet.difference(covered, tools) == MapSet.new()
    assert MapSet.difference(excluded, tools) == MapSet.new()
    assert MapSet.intersection(covered, excluded) == MapSet.new()

    assert MapSet.intersection(SurfaceParity.routed(), MapSet.union(covered, excluded)) ==
             MapSet.new()
  end

  test "every route an entry names exists" do
    routes = SurfaceParity.routes()

    assert for({tool, route} <- SurfaceParity.covered(), route not in routes, do: {tool, route}) ==
             []
  end

  test "no JSON:API route is hidden by another" do
    domains = AshJsonApiRouter.domains()

    routes =
      for domain <- domains,
          resource <- Ash.Domain.Info.resources(domain),
          AshJsonApi.Resource in Spark.extensions(resource),
          route <- AshJsonApi.Resource.Info.routes(resource),
          do: {resource, route}

    hidden =
      for {resource, route} <- Enum.uniq(routes),
          {found, matched} = match(domains, route),
          {found, matched.route} != {resource, route.route},
          do: "#{route.method} #{route.route} (hidden by #{matched.route})"

    assert length(routes) > 300
    assert hidden == []
  end

  # What the router does with a request to the route, each parameter a word
  # no route spells out.
  defp match(domains, route) do
    path =
      route.route
      |> String.split("/", trim: true)
      |> Enum.map(fn segment -> if segment =~ ~r/^:/, do: "zz", else: segment end)

    method = route.method |> to_string() |> String.upcase()

    Enum.find_value(domains, fn domain ->
      domain
      |> Ash.Domain.Info.resources()
      |> Enum.filter(&(AshJsonApi.Resource in Spark.extensions(&1)))
      |> Enum.find_value(fn resource ->
        case resource.json_api_match_route(method, path) do
          {:ok, matched, _params} -> {resource, matched}
          :error -> nil
        end
      end)
    end)
  end
end
