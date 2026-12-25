defmodule Alternera.Mcp.ToolRun do
  @moduledoc """
  Runs an MCP tool module's action and marks what it refuses with: a
  sentence the action returned becomes a `Mcp.ToolRefusal`. Anything else, a
  raise included, passes as it is.

  Every action of a module with routes runs through it
  (`Mcp.ToolActions`, an extension of the `Mcp.ApiRoutes` fragment).
  """

  use Ash.Resource.Actions.Implementation

  alias Alternera.Mcp.ToolRefusal

  @impl true
  def run(input, opts, context) do
    {module, module_opts} = Keyword.fetch!(opts, :run)

    case module.run(input, module_opts, context) do
      {:error, sentence} when is_binary(sentence) ->
        {:error, ToolRefusal.exception(sentence: sentence)}

      answer ->
        answer
    end
  end
end
