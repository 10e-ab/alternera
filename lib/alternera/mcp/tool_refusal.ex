defmodule Alternera.Mcp.ToolRefusal do
  @moduledoc """
  What an MCP tool module's action refuses with: a sentence the tool wrote
  for its caller ("Task not found: …"). `Mcp.ToolRun` makes one of each
  sentence a tool returns, so that it is never mistaken for an exception,
  whose text Ash keeps as a string too. MCP shows the sentence, and the
  JSON:API answers 422 with it.
  """

  # The class a bare `{:error, "sentence"}` has.
  use Splode.Error, fields: [:sentence], class: :unknown

  def message(error), do: error.sentence

  defimpl AshAi.ToToolError do
    def to_tool_error(error), do: error.sentence
  end

  defimpl AshJsonApi.ToJsonApiError do
    def to_json_api_error(error) do
      %AshJsonApi.Error{
        id: Ash.UUID.generate(),
        status_code: 422,
        code: "refused",
        title: "Refused",
        detail: error.sentence
      }
    end
  end
end
