defmodule AlterneraProxy.Assistant.ContextOverride.Part do
  @moduledoc """
  The pattern an override's part key matches: `system_prompt`,
  `guide:<topic>`, `tool:<name>` or `migrate:<slug>` (a shipped migration
  guide, or a plugin's as `migrate:<plugin id>/<slug>`; a tenant's own
  guide is its own row, `Assistant.GuideTopic`, never an override).

  It lives apart from both `Assistant.ContextOverride`, whose attribute
  constraint reads it at compile time, and `Assistant.ContextOverrides`,
  which calls the resource at run time. Kept in either of the two, it would
  tie them into a compile-connected cycle, which CI refuses.
  """

  # A literal, as the regex call-site test asks.
  @pattern ~r/\A(system_prompt|guide:[a-z0-9_\-]{1,80}|tool:[a-z0-9_]{1,80}|migrate:(?!tenant\/)[a-z0-9_\-]{1,80}(\/[a-z0-9_\-]{1,80})?)\z/

  @doc "The pattern a part's key matches."
  @spec pattern() :: Regex.t()
  def pattern, do: @pattern

  @doc "Whether `part` is a key an override may have."
  @spec valid?(term()) :: boolean()
  def valid?(part) when is_binary(part), do: Regex.match?(@pattern, part)
  def valid?(_part), do: false
end
