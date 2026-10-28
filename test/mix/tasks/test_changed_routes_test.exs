defmodule Mix.Tasks.Test.Changed.RoutesTest do
  use ExUnit.Case, async: true

  alias Mix.Tasks.Test.Changed.Routes

  test "extracts path literals, drops query strings and placeholders interpolations" do
    source = ~S"""
    {:ok, view, _} = live(conn, "/monitor?row_limit=5")
    conn |> visit(~p"/tenants/#{tenant.id}/settings")
    assert html =~ "not a path"
    get(conn, "/api/system/health")
    String.split(name, "/")
    live(conn, ~p"/")
    """

    assert Routes.paths_in(source) == [
             "/monitor",
             "/tenants/x/settings",
             "/api/system/health",
             "/"
           ]
  end

  test "resolves paths to the LiveView or controller the router maps them to" do
    assert Routes.modules_for(AlterneraProxyWeb.Router, ["/monitor", "/no/such/route"]) ==
             [AlterneraProxyWeb.ProxyMonitorLive]

    assert AlterneraProxyWeb.SystemController in Routes.modules_for(AlterneraProxyWeb.Router, [
             "/api/system/health"
           ])
  end
end
