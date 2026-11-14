defmodule AlterneraProxy.Mcp.PluginToolRun do
  @moduledoc """
  Runs a plugin's MCP tool (`AlterneraProxy.Mcp.PluginTools`): the arguments
  the call gave, with string keys, go to the plugin's `run_tool/3` with the
  caller's tenant. A plugin that is not installed, an error it returns and a
  raise are logged and answered as an error.
  """

  use Ash.Resource.Actions.Implementation

  require Logger

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.PluginTools

  @impl true
  def run(input, opts, context) do
    name = Keyword.fetch!(opts, :tool)
    %{plugin: plugin} = PluginTools.fetch(name)
    tenant_id = context.tenant || raise "Tenant context required"

    if plugin in PluginRegistry.all() do
      arguments = for {key, value} <- input.arguments, do: {to_string(key), value}, into: %{}

      case plugin.run_tool(to_string(name), arguments, %{tenant_id: tenant_id}) do
        {:ok, answer} when is_map(answer) ->
          {:ok, answer}

        {:error, message} when is_binary(message) ->
          Logger.warning("MCP plugin tool #{name} failed: #{message}")
          {:error, message}

        other ->
          Logger.error("MCP plugin tool #{name} answered #{inspect(other)}")
          {:error, "#{name} gave no answer"}
      end
    else
      Logger.warning("MCP plugin tool #{name} called while #{inspect(plugin)} is not installed")
      {:error, "#{name} is not available: its plugin is not installed"}
    end
  rescue
    error ->
      Logger.error(
        "MCP plugin tool #{Keyword.get(opts, :tool)} raised: #{Exception.message(error)}"
      )

      {:error, "Error processing request: #{Exception.message(error)}"}
  end
end
