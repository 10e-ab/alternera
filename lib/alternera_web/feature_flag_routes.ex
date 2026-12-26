defmodule AlterneraWeb.FeatureFlagRoutes do
  @moduledoc """
  Keeps the unfinished Probes and Scenarios out of the JSON:API while their
  `Alternera.Features` flags are off, and the resource packages' routes
  (spec 069) while the licence lacks `:resources`, checked per request.
  The routes of a feature the path's tenant turned off
  (`Alternera.TenantFeatures`, by `AlterneraWeb.FeatureSurfaces`) answer
  `404` too, saying which feature is off.

    * As a plug in front of `AlterneraWeb.AshJsonApiRouter` it answers
      `404` for the scenario and scenario-execution routes and the
      `/tenants/:tenant_id/resources/…` routes (`hidden_path?/1`), before
      tenant lookup, so the routes read as absent rather than forbidden.
    * `filter_open_api/1` — `AlterneraWeb.OpenApiPlug` drops those paths
      from the served document and the `"probe"` value from every enum.

  The resources' own policies refuse the same requests (`Scenario`,
  `ScenarioExecution`, `Test`, and a resource package's licence check);
  this layer only stops the API from advertising them.
  """

  @behaviour Plug

  require Logger

  alias Alternera.TenantFeatures
  alias AlterneraWeb.FeatureSurfaces

  @scenario_path ~r{/tenants/[^/]+/scenario(s|-executions)(/|$)}
  @resource_path ~r{/tenants/[^/]+/resources(/|$)}

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    cond do
      hidden_path?(conn.request_path) ->
        Logger.warning("[JSON:API] #{conn.request_path} refused: its feature is not enabled")
        not_found(conn, "Not found")

      feature = FeatureSurfaces.path_off(conn.request_path) ->
        Logger.warning("[API] #{conn.request_path} refused: the tenant turned #{feature} off")
        not_found(conn, "#{TenantFeatures.get(feature).name} is turned off for this tenant")

      true ->
        conn
    end
  end

  defp not_found(conn, detail) do
    conn
    |> Plug.Conn.put_status(:not_found)
    |> Phoenix.Controller.json(%{
      errors: [%{status: "404", title: "Not Found", detail: detail}]
    })
    |> Plug.Conn.halt()
  end

  @doc "Whether a JSON:API request path belongs to a feature that is off."
  @spec hidden_path?(String.t()) :: boolean()
  def hidden_path?(path) when is_binary(path) do
    (not Alternera.Features.scenarios_enabled?() and Regex.match?(@scenario_path, path)) or
      (not Alternera.Resources.available?() and
         Regex.match?(@resource_path, path))
  end

  @doc "The OpenAPI document without the surfaces of the features that are off."
  @spec filter_open_api(map()) :: map()
  def filter_open_api(spec) when is_map(spec) do
    spec
    |> drop_scenario_paths(Alternera.Features.scenarios_enabled?())
    |> drop_resource_paths(Alternera.Resources.available?())
    |> drop_probe_enum_values(Alternera.Features.probes_enabled?())
  end

  defp drop_resource_paths(spec, true), do: spec

  defp drop_resource_paths(%{"paths" => paths} = spec, false) when is_map(paths) do
    kept = Map.reject(paths, fn {path, _} -> Regex.match?(@resource_path, path) end)
    Map.put(spec, "paths", kept)
  end

  defp drop_resource_paths(spec, false), do: spec

  defp drop_scenario_paths(spec, true), do: spec

  defp drop_scenario_paths(%{"paths" => paths} = spec, false) when is_map(paths) do
    kept = Map.reject(paths, fn {path, _} -> Regex.match?(@scenario_path, path) end)
    Map.put(spec, "paths", kept)
  end

  defp drop_scenario_paths(spec, false), do: spec

  defp drop_probe_enum_values(spec, true), do: spec
  defp drop_probe_enum_values(spec, false), do: strip_probe(spec)

  defp strip_probe(%{"enum" => values} = map) when is_list(values) do
    map
    |> Map.put("enum", List.delete(values, "probe"))
    |> Map.new(fn
      {"enum", v} -> {"enum", v}
      {k, v} -> {k, strip_probe(v)}
    end)
  end

  defp strip_probe(map) when is_map(map), do: Map.new(map, fn {k, v} -> {k, strip_probe(v)} end)
  defp strip_probe(list) when is_list(list), do: Enum.map(list, &strip_probe/1)
  defp strip_probe(other), do: other
end
