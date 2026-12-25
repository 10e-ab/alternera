defmodule Alternera.Mcp.ToolFailure do
  @moduledoc """
  An exception an MCP tool rescued, which the tool has logged. MCP shows its
  message, as it always has; the JSON:API answers 500 with an error id and
  logs the exception (AshJsonApi's own handling of an error it does not know),
  so no internal text reaches the client.
  """

  use Splode.Error, fields: [:message], class: :unknown

  alias Alternera.Licensing.FeatureNotLicensed

  def message(error), do: "Error processing request: #{error.message}"

  @doc """
  The answer of a tool that rescued `exception`. A missing licence, which some
  tools raise, stays what it is.
  """
  @spec rescued(Exception.t()) :: {:error, Exception.t()}
  def rescued(%FeatureNotLicensed{} = exception), do: {:error, exception}

  def rescued(exception),
    do: {:error, exception(message: Exception.message(exception))}

  defimpl AshAi.ToToolError do
    def to_tool_error(error), do: Exception.message(error)
  end
end
