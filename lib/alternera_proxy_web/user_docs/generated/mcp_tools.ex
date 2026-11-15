defmodule AlterneraProxyWeb.UserDocs.Generated.McpTools do
  @moduledoc """
  The `reference-mcp-tools` page of the user guide: every tool of the
  `AlterneraProxy.Mcp` domain (`AshAi.Info.tools/1`), grouped by the tools
  module it lives on, with its description and an argument table from the
  action it wraps. A plugin's tools are listed only when the guide documents
  the plugin (`PluginRegistry.documented/0`). Emitted as Markdown at compile time and built by
  `AlterneraProxyWeb.UserDocs`. Contract:
  `specs/039-user-guide-full/contracts/generated-reference.md`.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.PluginTools
  alias AlterneraProxyWeb.UserDocs.Generated.Markdown
  alias AlterneraProxyWeb.UserDocs.Omitted

  @doc "The complete page, front matter included."
  @spec markdown() :: String.t()
  def markdown do
    groups =
      AshAi.Info.tools(AlterneraProxy.Mcp)
      |> Enum.reject(
        &(Omitted.omitted?({:mcp_tool, &1.name}) or
            Omitted.omitted?({:mcp_tools_module, &1.resource}) or
            undocumented_plugin_tool?(&1))
      )
      |> Enum.group_by(& &1.resource)
      |> Enum.map(fn {module, tools} ->
        {module_title(module), Enum.sort_by(tools, & &1.name)}
      end)
      |> Enum.sort_by(&elem(&1, 0))

    count = groups |> Enum.map(fn {_, tools} -> length(tools) end) |> Enum.sum()

    Markdown.front_matter(
      title: "MCP tools",
      section: "Reference",
      order: 20,
      summary: "Every tool the MCP server offers, with its arguments."
    ) <>
      """
      The MCP server exposes #{count} tools. [Using MCP](mcp.md) explains how
      to connect a client and how a tool is authorised; this page lists the
      tools themselves, generated from the MCP domain, so it always matches
      the build you are running.

      """ <>
      Enum.map_join(groups, "", &group_section/1)
  end

  @doc """
  Whether the page leaves `tool` (an `AshAi.Info.tools/1` entry) out because
  it is a plugin's (`Mcp.PluginTools`) and the guide does not document the
  plugin (`PluginRegistry.documented/0`): never an experimental one's.
  """
  @spec undocumented_plugin_tool?(map()) :: boolean()
  def undocumented_plugin_tool?(%{resource: AlterneraProxy.Mcp.PluginTools, name: name}),
    do: PluginTools.fetch(name).plugin not in PluginRegistry.documented()

  def undocumented_plugin_tool?(_tool), do: false

  defp group_section({title, tools}) do
    "## #{title}\n\n" <> Enum.map_join(tools, "", &tool_section/1)
  end

  defp tool_section(tool) do
    description = tool.description |> to_string() |> String.trim()

    "### #{tool.name}\n\n" <>
      description <> "\n\n" <> arguments_table(tool)
  end

  defp arguments_table(tool) do
    action = Ash.Resource.Info.action(tool.resource, tool.action)

    arguments =
      case action do
        %{arguments: arguments} when is_list(arguments) -> Enum.sort_by(arguments, & &1.name)
        _ -> []
      end

    case arguments do
      [] ->
        "No arguments.\n\n"

      arguments ->
        rows =
          for argument <- arguments do
            required =
              if argument.allow_nil? == false and is_nil(argument.default), do: "yes", else: "no"

            [
              Markdown.code(argument.name),
              Markdown.type_name(argument.type, argument.constraints || []),
              required,
              argument.description || ""
            ]
          end

        Markdown.table(["Argument", "Type", "Required", "Description"], rows)
    end
  end

  # AlterneraProxy.Mcp.ProxyTools → "Proxy tools"
  defp module_title(module) do
    module
    |> Module.split()
    |> List.last()
    |> Macro.underscore()
    |> String.replace("_", " ")
    |> String.capitalize()
  end
end
