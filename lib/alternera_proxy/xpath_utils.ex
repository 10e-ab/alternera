defmodule AlterneraProxy.XPathUtils do
  @moduledoc """
  Helpers for normalizing user-supplied XPath expressions before handing them
  to Erlang's `:xmerl_xpath`, which only supports XPath 1.0.
  """

  # Matches the `/*:name` fragment of `/*:name` and `//*:name`. The name class
  # covers the common subset of XML NCName chars (letters, digits, `_`, `-`,
  # `.`); full Unicode NCNames are not handled.
  @namespace_wildcard ~r{/\*:([\w.\-]+)}

  @doc """
  Rewrite XPath 2.0-style namespace wildcards (`/*:name`, `//*:name`) into the
  XPath 1.0 equivalent (`/*[local-name()='name']`) so users can write the more
  intuitive form in the UI.

  Known limitation: the rewrite is a plain regex, so a literal `/*:foo` inside
  a string literal (e.g. `//foo[@attr="/*:bar"]`) will also be rewritten. This
  is accepted as the TODO-level tradeoff for a simple implementation.
  """
  def normalize_namespace_wildcards(xpath) when is_binary(xpath) do
    Regex.replace(@namespace_wildcard, xpath, "/*[local-name()='\\1']")
  end

  def normalize_namespace_wildcards(xpath), do: xpath
end
