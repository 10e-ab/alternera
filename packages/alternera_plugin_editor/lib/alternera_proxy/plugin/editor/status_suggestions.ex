defmodule AlterneraProxy.Plugin.Editor.StatusSuggestions do
  @moduledoc """
  HTTP statuses as a comma-separated status field's `<.suggest_input
  mode="list">` offers them, each with its reason phrase under it.

  `codes/0` is the common statuses, in number order, for a field that
  takes numbers only (a response cache's Statuses). `with_classes/0` puts
  the five classes (`2xx` …) first, for a field that also takes a class
  or a range (a Request step's Success statuses).
  """

  @typedoc "An entry as the `SuggestInput` hook reads it."
  @type suggestion :: %{value: String.t(), description: String.t()}

  @codes [
    {200, "OK"},
    {201, "Created"},
    {202, "Accepted"},
    {203, "Non-Authoritative Information"},
    {204, "No Content"},
    {206, "Partial Content"},
    {301, "Moved Permanently"},
    {302, "Found"},
    {303, "See Other"},
    {304, "Not Modified"},
    {307, "Temporary Redirect"},
    {308, "Permanent Redirect"},
    {400, "Bad Request"},
    {401, "Unauthorized"},
    {403, "Forbidden"},
    {404, "Not Found"},
    {405, "Method Not Allowed"},
    {409, "Conflict"},
    {410, "Gone"},
    {412, "Precondition Failed"},
    {415, "Unsupported Media Type"},
    {422, "Unprocessable Content"},
    {429, "Too Many Requests"},
    {500, "Internal Server Error"},
    {501, "Not Implemented"},
    {502, "Bad Gateway"},
    {503, "Service Unavailable"},
    {504, "Gateway Timeout"}
  ]

  @classes [
    {"2xx", "Any success"},
    {"3xx", "Any redirect"},
    {"4xx", "Any client error"},
    {"5xx", "Any server error"},
    {"1xx", "Any informational status"}
  ]

  @doc "The common statuses, each with its reason phrase."
  @spec codes() :: [suggestion()]
  def codes, do: Enum.map(@codes, fn {code, reason} -> entry(Integer.to_string(code), reason) end)

  @doc "The five status classes, then `codes/0`."
  @spec with_classes() :: [suggestion()]
  def with_classes do
    Enum.map(@classes, fn {class, description} -> entry(class, description) end) ++ codes()
  end

  defp entry(value, description), do: %{value: value, description: description}
end
