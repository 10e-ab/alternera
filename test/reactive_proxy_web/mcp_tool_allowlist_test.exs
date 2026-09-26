defmodule ReactiveProxyWeb.McpToolAllowlistTest do
  @moduledoc """
  The MCP endpoint exposes only the tools named in the router's `forward`
  `tools:` option. A tool declared in `ReactiveProxy.Mcp` but missing there is
  unreachable by every client, and 22 tools sat that way — reverse sites,
  server certificates, version history, export/import and two Observatory
  lists — each with policies and tests, none callable.

  This guards both directions, and `docs/MCP_README.md` with them: a declared
  tool must be routed or named in `@unrouted` with the reason, and every
  routed tool must have a row in the README's tool tables.
  """
  use ExUnit.Case, async: true

  # `tool => reason` for a tool declared on purpose but not exposed over MCP.
  @unrouted %{}

  @readme Path.expand("../../docs/MCP_README.md", __DIR__)

  defp declared_tools do
    ReactiveProxy.Mcp |> AshAi.Info.tools() |> Enum.map(& &1.name)
  end

  defp routed_tools do
    ReactiveProxyWeb.Router.__routes__()
    |> Enum.find(&(&1.plug == ReactiveProxyWeb.Plugs.McpNormalizeInput))
    |> Map.fetch!(:plug_opts)
    |> Keyword.fetch!(:tools)
  end

  # Tool names from the first column of the README's tables: "| `name` | ... |".
  defp readme_tools do
    Regex.scan(~r/^\| `([a-z0-9_]+)` \|/m, File.read!(@readme), capture: :all_but_first)
    |> List.flatten()
  end

  test "every declared tool is routed, or listed as unrouted with a reason" do
    missing = declared_tools() -- (routed_tools() ++ Map.keys(@unrouted))

    assert missing == [],
           "tools declared in ReactiveProxy.Mcp but absent from the router's MCP " <>
             "allowlist (route them, or add them to @unrouted with a reason): " <>
             inspect(missing)
  end

  test "every routed tool is declared" do
    assert routed_tools() -- declared_tools() == []
  end

  test "no tool is both routed and listed as unrouted" do
    assert Enum.filter(Map.keys(@unrouted), &(&1 in routed_tools())) == []
  end

  test "the README documents exactly the routed tools" do
    routed = Enum.map(routed_tools(), &Atom.to_string/1)
    documented = readme_tools()

    assert routed -- documented == [],
           "routed tools with no row in docs/MCP_README.md: #{inspect(routed -- documented)}"

    assert documented -- routed == [],
           "docs/MCP_README.md lists tools that are not routed: " <>
             inspect(documented -- routed)
  end
end
