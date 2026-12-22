defmodule Alternera.Assistant.ContextSwitch.Item do
  @moduledoc """
  The pattern a turned-off item's key matches:

    * `area:<area>` — the tools a page's area adds to the compact tool list
      (`Assistant.Turn.ToolProfile.area_tools/1`);
    * `guide:<topic>` — a pipeline guide topic, a plugin's id or
      `large-bodies` (never `guide:core`: the core is the guide's index);
    * `conventions` — the line about the tenant's conventions in
      `get_pipeline_text`'s and the tests' notes;
    * `tool:<name>` — an MCP tool, never `assistant_permission`,
      `propose_form_values` or `propose_picture`: the assistant asks the
      user and proposes form values and pictures with them, so
      `McpNormalizeInput` keeps them for every key;
    * `recipe:<slug>` — a recipe: shipped (`<slug>`), a plugin's
      (`<plugin id>/<slug>`) or the tenant's own (`tenant/<slug>`);
    * `migrate:<slug>` — a shipped migration guide (`<slug>`) or a
      plugin's (`<plugin id>/<slug>`). A tenant's own guide is turned off
      on its row (`Assistant.GuideTopic`, `enabled`), never here.

  It lives apart from `Assistant.ContextSwitch`, whose attribute constraint
  reads it at compile time, and `Assistant.ContextOverrides`, which calls
  the resource at run time, so the two never compile against each other.
  """

  # A literal, as the regex call-site test asks.
  @pattern ~r/\A(area:[a-z_]{1,40}|guide:(?!core\z)[a-z0-9_\-]{1,80}|conventions|tool:(?!(assistant_permission|propose_form_values|propose_picture)\z)[a-z0-9_]{1,80}|recipe:[a-z0-9_\-]{1,80}(\/[a-z0-9_\-]{1,80})?|migrate:(?!tenant\/)[a-z0-9_\-]{1,80}(\/[a-z0-9_\-]{1,80})?)\z/

  @doc "The pattern an item's key matches."
  @spec pattern() :: Regex.t()
  def pattern, do: @pattern

  @doc """
  What a key that is no item is told: the shapes an item takes. An
  import names the key with it.
  """
  @spec refusal() :: String.t()
  def refusal do
    "is not an item that can be turned off (area:<area>, guide:<topic> other than " <>
      "guide:core, conventions, tool:<name> other than assistant_permission, " <>
      "propose_form_values and propose_picture, or recipe:<slug>)"
  end

  @doc "Whether `item` is a key a switch may have."
  @spec valid?(term()) :: boolean()
  def valid?(item) when is_binary(item), do: Regex.match?(@pattern, item)
  def valid?(_item), do: false
end
