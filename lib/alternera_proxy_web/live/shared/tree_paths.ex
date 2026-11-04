defmodule AlterneraProxyWeb.Live.Shared.TreePaths do
  @moduledoc """
  Ancestry arithmetic for the dot-joined node paths used by the tree views.

  Three trees build paths the same way — segments joined with `"."`, a group
  node's path being the prefix of everything under it:

    * tests (`TestsListTab`) — positional group indices, leaves `"t<idx>"`
      (`"0.3.t12"`)
    * pipelines (`PipelinesLive.Index`) — same, leaves `"r<idx>"`
    * search (`SearchLive`) — hashed group segments `"g<base36>"`, leaves are
      exchange UUIDs

  Expansion state is a `MapSet` of those strings, so "collapse everything
  beneath this node" is a prefix operation over the set. This module is
  where that prefix rule is written down once.

  ## The trailing dot

  `subtree?/2` compares against `root <> "."`, never against `root` alone:

      String.starts_with?("0.10", "0.1")   #=> true  — WRONG, a sibling
      String.starts_with?("0.10", "0.1.")  #=> false — correct

  Group indices pass ten as soon as a tenant has eleven hosts, and the search
  tree's hashed segments vary in length by construction, so the bare-prefix
  version silently collapses unrelated siblings. Every caller goes through
  here rather than open-coding `String.starts_with?/2`.

  Paths are positional and are rebuilt whenever the tree is rebuilt, so a set
  held across a regroup refers to whatever now sits at those positions. That is
  pre-existing behaviour of the expansion state, not something these functions
  change.
  """

  @doc """
  True when `candidate` is `root` itself or lives beneath it.

  A node counts as its own subtree so a collapse removes the clicked node too.
  """
  @spec subtree?(String.t(), String.t()) :: boolean()
  def subtree?(candidate, root) do
    candidate == root or String.starts_with?(candidate, root <> ".")
  end

  @doc """
  True when either path contains the other — i.e. their node sets overlap.
  """
  @spec overlap?(String.t(), String.t()) :: boolean()
  def overlap?(a, b), do: subtree?(a, b) or subtree?(b, a)

  @doc """
  The path of `path`'s parent, or `nil` when it is already at the top level.

  A LEAF has no subtree of its own, so a recursive click on one acts on its
  parent's — closing the row and its siblings. That is the same set of rows a
  recursive click on the parent closes; addressing it from the child just saves
  scrolling back up to the group header.
  """
  @spec parent(String.t()) :: String.t() | nil
  def parent(path) do
    case String.split(path, ".") do
      [_top_level] -> nil
      segments -> segments |> Enum.drop(-1) |> Enum.join(".")
    end
  end

  @doc """
  True when any member of `set` sits strictly below `root`.

  This is what decides whether a recursive click collapses or expands: the
  node's own state cannot, because a children-only collapse leaves the node
  expanded, so "am I open?" would answer yes forever and the gesture would
  never expand again.
  """
  @spec any_descendant?(MapSet.t(String.t()), String.t()) :: boolean()
  def any_descendant?(set, root) do
    Enum.any?(set, &(&1 != root and subtree?(&1, root)))
  end

  @doc """
  `set` with everything below `root` removed, `root` itself untouched.

  The collapse half of a recursive click. The node stays as it was — open
  nodes stay open — so the branch is tidied in place rather than folded away:
  you keep looking at the level you were working on, with the rows under it
  closed.
  """
  @spec collapse_children(MapSet.t(String.t()), String.t()) :: MapSet.t(String.t())
  def collapse_children(set, root) do
    set
    |> Enum.reject(&(&1 != root and subtree?(&1, root)))
    |> MapSet.new()
  end

  @doc """
  The group at `path` in a tree of `{:group, %{path: …, children: …}}` nodes,
  or nil when the path names a leaf or no longer exists.
  """
  @spec find_group(list(), String.t()) :: map() | nil
  def find_group(nodes, path) do
    Enum.find_value(nodes, fn
      {:group, group} ->
        cond do
          group.path == path -> group
          subtree?(path, group.path) -> find_group(group.children, path)
          true -> nil
        end

      _ ->
        nil
    end)
  end

  @doc """
  What else opens when `group` opens: `{group_paths, leaf}`.

  A level the rows have no value for (`missing?: true`, shown as "(no app)")
  says nothing, so opening a group whose only child is such a level opens
  that level too, and so on down until a level with a real choice in it. When
  the walk passed through at least one missing level (or started on one) and
  ends on a single leaf, that leaf comes back as `leaf` so the caller can open
  it in whatever way its tree opens a row; otherwise `leaf` is nil.

  A group with a real value as its only child is not walked into: that level
  says something, and the user opens it.
  """
  @spec missing_chain(map()) :: {[String.t()], tuple() | nil}
  def missing_chain(group), do: walk_missing(group.children, Map.get(group, :missing?, false))

  defp walk_missing([{:group, %{missing?: true} = group}], _passed?) do
    {paths, leaf} = walk_missing(group.children, true)
    {[group.path | paths], leaf}
  end

  defp walk_missing([{:group, _group}], _passed?), do: {[], nil}
  defp walk_missing([leaf], true), do: {[], leaf}
  defp walk_missing(_children, _passed?), do: {[], nil}
end
