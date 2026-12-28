defmodule Alternera.Assistant.RenamedTools do
  @moduledoc """
  MCP tools that were renamed after clients could call them, by the name they
  had.

    * A client's own key may still call one by its old name
      (`AlterneraWeb.Plugs.McpNormalizeInput`), which no list shows, with
      the argument names the tool had then (`current_input/2`). A
      conversation of the assistant may not: what a person allowed is kept by
      the tool's name, so a call has one name there.
    * What a tenant wrote or turned off under the old name holds for the new
      one (`Assistant.ContextOverrides`), so that a renamed tool does not come
      back on.
  """

  @renamed %{
    "start_request" => "create_request",
    "start_request_draft" => "create_pipeline_draft",
    "discard_request_draft" => "discard_pipeline_draft"
  }
  # What a renamed tool's argument was called when the tool had its old name.
  @arguments %{
    "start_request_draft" => {"request_id", "request"},
    "discard_request_draft" => {"request_id", "request"}
  }
  @former Map.new(@renamed, fn {old, new} -> {new, old} end)

  @doc "The name `tool` has now."
  @spec current(String.t()) :: String.t()
  def current(tool), do: Map.get(@renamed, tool, tool)

  @doc """
  The input of a call to `tool`, by the argument names the tool has now. Only
  a call by the old name is read this way: any other tool refuses an argument
  it does not have. An input with both names is left as it is, for the tool to
  refuse.
  """
  @spec current_input(String.t(), term()) :: term()
  def current_input(tool, %{} = input) do
    case @arguments do
      %{^tool => {old, now}} when is_map_key(input, old) and not is_map_key(input, now) ->
        {value, rest} = Map.pop!(input, old)
        Map.put(rest, now, value)

      _as_it_is ->
        input
    end
  end

  def current_input(_tool, input), do: input

  @doc "A part or an item of the assistant's context (`tool:<name>`) under the tool's name now."
  @spec current_key(term()) :: term()
  def current_key("tool:" <> name), do: "tool:" <> current(name)
  def current_key(other), do: other

  @doc "The keys a row of `key` may be stored under: its own, and the one from before."
  @spec keys(String.t()) :: [String.t()]
  def keys("tool:" <> name = key) do
    case @former do
      %{^name => old} -> [key, "tool:" <> old]
      _never_renamed -> [key]
    end
  end

  def keys(key), do: [key]
end
