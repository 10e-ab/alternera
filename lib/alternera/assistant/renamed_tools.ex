defmodule Alternera.Assistant.RenamedTools do
  @moduledoc """
  MCP tools that were renamed after clients could call them, by the name they
  had.

    * A client's own key may still call one by its old name
      (`AlterneraWeb.Plugs.McpNormalizeInput`), which no list shows. A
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
  @former Map.new(@renamed, fn {old, new} -> {new, old} end)

  @doc "The name `tool` has now."
  @spec current(String.t()) :: String.t()
  def current(tool), do: Map.get(@renamed, tool, tool)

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
