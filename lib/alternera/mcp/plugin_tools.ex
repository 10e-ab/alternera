defmodule Alternera.Mcp.PluginTools do
  @moduledoc """
  The MCP tools plugins add (`Alternera.Plugin.Provisional.Tools`,
  collected by `Pipelines.PluginTools`): one generic action per tool, made at
  compile time, which runs the plugin's `run_tool/3` in the caller's tenant.

  A tool whose plugin is not installed now is refused here as well as kept
  out of the allowlist, which `AlterneraWeb.Plugs.McpNormalizeInput`
  adds the installed plugins' tools to on each request.
  A `:config` or `:data` tool takes any role, an `:editing` or `:card` tool
  a tenant admin or a developer, as a pipeline's write does.

  The JSON:API runs each under its tool's name
  (`POST /tenants/:tenant_id/plugin-tools/<name>`), so a plugin's new tool has
  its route without a word here.
  """

  use Ash.Resource,
    domain: Alternera.Mcp,
    authorizers: [Ash.Policy.Authorizer],
    fragments: [Alternera.Mcp.ApiRoutes]

  alias Alternera.Pipelines.PluginTools, as: Specs

  @reads Specs.names(:config) ++ Specs.names(:data)
  @writes Specs.names(:editing) ++ Specs.names(:card)

  json_api do
    type "plugin-operation"

    routes do
      base "/tenants/:tenant_id"

      for name <- @reads ++ @writes do
        route :post, "/plugin-tools/#{name}", name
      end
    end
  end

  actions do
    for tool <- Specs.all() do
      action tool.name, :map do
        description tool.description

        for arg <- tool.arguments do
          argument arg.name, arg.type,
            allow_nil?: not arg.required?,
            description: arg.description
        end

        run {Alternera.Mcp.PluginToolRun, tool: tool.name}
      end
    end
  end

  policies do
    bypass actor_attribute_equals(:system, true) do
      authorize_if always()
    end

    if @reads != [] do
      policy action(@reads) do
        authorize_if {Alternera.Checks.ApiKeyRole,
                      roles: [:tenant_admin, :developer, :log_viewer]}
      end
    end

    if @writes != [] do
      policy action(@writes) do
        authorize_if {Alternera.Checks.ApiKeyRole, roles: [:tenant_admin, :developer]}
      end
    end
  end
end
