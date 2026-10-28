defmodule Mix.Tasks.Test.Changed.Routes do
  @moduledoc """
  Resolves the request paths a test file navigates to into the modules
  that serve them, for `mix test.changed`.

  A LiveView test rarely names the LiveView: it calls
  `live(conn, "/monitor")` or `visit(conn, ~p"/tenants/\#{id}")`, so the
  compiler's reference manifest records only `Router` and `Endpoint` for
  it. The router knows which module owns each path, so every string
  literal that looks like a request path is matched against it and the
  LiveView or controller it resolves to is treated as a reference of that
  test file.
  """

  use Boundary, classify_to: AlterneraProxyWeb

  @verbs ["GET", "POST", "PUT", "PATCH", "DELETE"]
  # A bare "/" is far more often a separator (`String.split(s, "/")`) than
  # the root page, so it counts only as `~p"/"`.
  @literal ~r/~p"(\/[^"\s]*)"|"(\/[^"\s]+)"/
  @interpolation ~r/#\{[^}]*\}/

  @doc """
  The request paths spelled as string literals in `source`, with query
  strings dropped and each interpolated segment replaced by a
  placeholder, so the router still matches the route's parameters.
  """
  def paths_in(source) do
    @literal
    |> Regex.scan(source, capture: :all_but_first)
    |> Enum.map(fn groups ->
      groups
      |> Enum.find(&(&1 != ""))
      |> String.replace(@interpolation, "x")
      |> String.split("?", parts: 2)
      |> hd()
    end)
    |> Enum.uniq()
  end

  @doc """
  The modules that serve `paths` in `router`: a live route's LiveView, a
  regular route's plug. A path no route matches is ignored.
  """
  def modules_for(router, paths) do
    for path <- paths, mod <- resolve(router, path), uniq: true, do: mod
  end

  defp resolve(router, path) do
    Enum.find_value(@verbs, [], fn verb ->
      case Phoenix.Router.route_info(router, verb, path, "localhost") do
        :error -> nil
        %{phoenix_live_view: {live_view, _action, _opts, _extra}} -> [live_view]
        %{plug: plug} -> [plug]
      end
    end)
  end
end
