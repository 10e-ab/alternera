defmodule Alternera.Mcp.ToolActions.RunThroughToolRun do
  @moduledoc "Puts `Alternera.Mcp.ToolRun` around the `run` of every generic action."

  use Spark.Dsl.Transformer

  alias Spark.Dsl.Transformer

  @impl true
  def transform(dsl) do
    dsl
    |> Transformer.get_entities([:actions])
    |> Enum.filter(&(&1.type == :action))
    |> Enum.reduce({:ok, dsl}, fn action, {:ok, dsl} ->
      wrapped = %{action | run: {Alternera.Mcp.ToolRun, run: action.run}}
      {:ok, Transformer.replace_entity(dsl, [:actions], wrapped, &(&1.name == action.name))}
    end)
  end
end
