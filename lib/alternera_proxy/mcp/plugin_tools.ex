defmodule AlterneraProxy.Mcp.PluginTools do
  @moduledoc """
  The MCP tools plugins add (`AlterneraProxy.Plugin.Provisional.Tools`,
  collected by `Pipelines.PluginTools`): one generic action per tool, made at
  compile time, which runs the plugin's `run_tool/3` in the caller's tenant.

  A tool whose plugin is not installed now is refused here as well as kept
  out of the allowlist, which `AlterneraProxyWeb.Plugs.McpNormalizeInput`
  adds the installed plugins' tools to on each request.
  A `:config` or `:data` tool takes any role, an `:editing` or `:card` tool
  a tenant admin.
  """

  use Ash.Resource, domain: AlterneraProxy.Mcp, authorizers: [Ash.Policy.Authorizer]

  alias AlterneraProxy.Pipelines.PluginTools, as: Specs

  @reads Specs.names(:config) ++ Specs.names(:data)
  @writes Specs.names(:editing) ++ Specs.names(:card)

  actions do
    for tool <- Specs.all() do
      action tool.name, :map do
        description tool.description

        for arg <- tool.arguments do
          argument arg.name, arg.type,
            allow_nil?: not arg.required?,
            description: arg.description
        end

        run {AlterneraProxy.Mcp.PluginToolRun, tool: tool.name}
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    if @reads != [] do
      policy action(@reads) do
        authorize_if {AlterneraProxy.Checks.ApiKeyRole,
                      roles: [:tenant_admin, :test_admin, :log_viewer]}
      end
    end

    if @writes != [] do
      policy action(@writes) do
        authorize_if {AlterneraProxy.Checks.ApiKeyRole, roles: [:tenant_admin]}
      end
    end
  end
end
