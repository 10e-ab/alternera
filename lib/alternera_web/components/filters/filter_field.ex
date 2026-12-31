defmodule AlterneraWeb.Filters.FilterField do
  @moduledoc """
  Helpers the filter components share, called from their templates.

  They are called inline rather than assigned in the component body: a
  function component gets a fresh assigns map on every call, so `assign/3`
  never finds the key and marks it changed, and a derived id or colour was
  re-sent on every render of the form around it.
  """

  @doc """
  Whether a filter holds a value other than its default, which highlights
  its label.
  """
  def active?(value, default), do: value not in [nil, "", default]

  @doc """
  The DOM id a filter control gets when the caller passes none, derived from
  its `name` (`filters[url]` becomes `filter-filters-url`).

  A text input's or select's label sits beside the control rather than
  wrapping it, so without an id to tie the two together the control has no
  accessible name: a screen reader announces "edit text" or "combo box" and
  nothing else, and a test cannot address the field by its label. A checkbox
  group uses it as the stem for its heading and container, tied with
  `role="group"` and `aria-labelledby`, since each box is already named by
  its own `<label>`. Callers that render the same filter twice on one page
  pass their own id.
  """
  def id_from_name(name) do
    suffix = name |> String.replace(~r/[^A-Za-z0-9_-]+/, "-") |> String.trim("-")
    "filter-" <> suffix
  end

  @doc "`id_from_name/1` under a prefix, for a form drawn twice on one page."
  def dom_id(prefix, name), do: prefix <> id_from_name(name)
end
