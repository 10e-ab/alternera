defmodule AlterneraProxyWeb.UserDocsOmittedTest do
  @moduledoc """
  `AlterneraProxyWeb.UserDocs.Omitted` names what the generated reference
  pages leave out. Every entry must still name something that exists, and
  none of them may reach the generated Markdown.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxyWeb.UserDocs.Generated.{JsonApi, Licensing, McpTools}
  alias AlterneraProxyWeb.UserDocs.Omitted

  defp tools, do: AshAi.Info.tools(AlterneraProxy.Mcp)
  defp tool_names, do: Enum.map(tools(), & &1.name)

  defp json_api_types(domain) do
    for resource <- Ash.Domain.Info.resources(domain),
        AshJsonApi.Resource in Spark.extensions(resource),
        AshJsonApi.Resource.Info.routes(resource) != [],
        do: AshJsonApi.Resource.Info.type(resource)
  end

  test "every omitted item still exists" do
    for {shape, reason} <- Omitted.all() do
      assert is_binary(reason) and reason != ""

      case shape do
        {:mcp_tool, name} ->
          assert name in tool_names(), "no MCP tool #{inspect(name)}"

        {:mcp_tools_module, module} ->
          assert Enum.any?(tools(), &(&1.resource == module)),
                 "#{inspect(module)} defines no MCP tool"

        {:json_api_resource, resource} ->
          assert AshJsonApi.Resource in Spark.extensions(resource),
                 "#{inspect(resource)} is not a JSON:API resource"

        {:json_api_domain, domain} ->
          assert domain in AlterneraProxyWeb.AshJsonApiRouter.domains(),
                 "#{inspect(domain)} is not mounted"

          assert json_api_types(domain) != [], "#{inspect(domain)} has no JSON:API routes"

        {:licensing_feature, feature} ->
          assert feature in AlterneraProxy.Licensing.features(),
                 "no licensing feature #{inspect(feature)}"
      end
    end
  end

  test "no omitted item reaches a generated page" do
    mcp = McpTools.markdown()
    json_api = JsonApi.markdown()
    licensing = Licensing.markdown()

    for {shape, _reason} <- Omitted.all() do
      case shape do
        {:mcp_tool, name} ->
          refute mcp =~ "### #{name}\n"

        {:mcp_tools_module, module} ->
          for %{resource: ^module, name: name} <- tools() do
            refute mcp =~ "### #{name}\n"
          end

        {:json_api_resource, resource} ->
          type = AshJsonApi.Resource.Info.type(resource)
          refute json_api =~ "### #{type}\n"

        {:json_api_domain, domain} ->
          refute json_api =~ "## #{JsonApi.domain_title(domain)}\n"

          for type <- json_api_types(domain) do
            refute json_api =~ "### #{type}\n"
          end

        {:licensing_feature, feature} ->
          refute licensing =~ "`#{feature}`"
      end
    end
  end
end
