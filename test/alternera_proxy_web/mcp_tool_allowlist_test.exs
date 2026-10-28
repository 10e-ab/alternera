defmodule AlterneraProxyWeb.McpToolAllowlistTest do
  @moduledoc """
  The MCP endpoint exposes only the tools named in the router's `forward`
  `tools:` option. A tool declared in `AlterneraProxy.Mcp` but missing there is
  unreachable by every client, and 22 tools sat that way — reverse sites,
  server certificates, version history, export/import and two Observatory
  lists — each with policies and tests, none callable.

  This guards both directions: a declared tool must be routed or named in
  `@unrouted` with the reason, and every routed tool must be declared.
  """
  use ExUnit.Case, async: true

  # `tool => reason` for a tool declared on purpose but not exposed over MCP.
  @unrouted %{}

  defp declared_tools do
    AlterneraProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)
  end

  defp routed_tools do
    AlterneraProxyWeb.Router.__routes__()
    |> Enum.find(&(&1.plug == AlterneraProxyWeb.Plugs.McpNormalizeInput))
    |> Map.fetch!(:plug_opts)
    |> Keyword.fetch!(:tools)
  end

  test "every declared tool is routed, or listed as unrouted with a reason" do
    missing = declared_tools() -- (routed_tools() ++ Map.keys(@unrouted))

    assert missing == [],
           "tools declared in AlterneraProxy.Mcp but absent from the router's MCP " <>
             "allowlist (route them, or add them to @unrouted with a reason): " <>
             inspect(missing)
  end

  test "every routed tool is declared" do
    assert routed_tools() -- declared_tools() == []
  end

  test "no tool is both routed and listed as unrouted" do
    assert Enum.filter(Map.keys(@unrouted), &(&1 in routed_tools())) == []
  end
end
