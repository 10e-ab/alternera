defimpl AshAi.ToToolError, for: Ash.Error.Unknown.UnknownError do
  @moduledoc """
  Renders string errors returned by MCP tool actions (`{:error, "message"}`)
  as-is in tool responses.

  ash_ai 0.7 formats tool errors via the `AshAi.ToToolError` protocol and
  falls back to a generic "unexpected error occurred" for error structs
  without an implementation. Our MCP tools return descriptive string errors
  (e.g. "Rule not found"), which Ash wraps in `Ash.Error.Unknown.UnknownError`
  — without this impl every one of them would be masked by the generic
  fallback.
  """

  def to_tool_error(%{error: message}) when is_binary(message), do: message
  def to_tool_error(error), do: to_string(error.class)
end
