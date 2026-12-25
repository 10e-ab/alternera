defmodule Alternera.Mcp.ToolActions do
  @moduledoc """
  A Spark extension with no section of its own: it has each generic action of
  a tool module run through `Alternera.Mcp.ToolRun`.
  """

  use Spark.Dsl.Extension, transformers: [Alternera.Mcp.ToolActions.RunThroughToolRun]
end
