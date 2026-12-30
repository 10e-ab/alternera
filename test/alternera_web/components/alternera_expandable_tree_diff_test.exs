defmodule AlterneraWeb.Components.AlterneraExpandableTreeDiffTest do
  @moduledoc """
  What the tree sends when one node changes.

  It used to re-send every node on every toggle: the caller's slots were
  closures that never compare equal, each node read the shared expansion
  and bulk-action sets as template locals, and a recursive function
  component inside a changed entry has no previous render. These render the
  tree twice through `Phoenix.LiveView.Diff` and check that the second diff
  carries only the node that changed.
  """
  use ExUnit.Case, async: true

  import Phoenix.Component

  alias AlterneraWeb.Components.AlterneraExpandableTree
  alias Phoenix.LiveView.Diff

  defmodule Renderer do
    use Phoenix.Component

    def tree_leaf(assigns), do: ~H"<span>leaf-{@item.name}</span>"

    def tree_node_actions(assigns) do
      ~H"""
      <button disabled={@node.busy?}>actions-{@node.group.value}</button>
      """
    end

    def tree_node_badges(assigns), do: ~H""
    def tree_node_status(assigns), do: ~H""
  end

  defp tree(assigns) do
    ~H"""
    <AlterneraExpandableTree.alternera_expandable_tree entries={@entries} renderer={Renderer} />
    """
  end

  defp nodes do
    for {value, i} <- Enum.with_index(["alpha", "bravo", "charlie"]) do
      path = to_string(i)

      {:group,
       %{
         path: path,
         key: "api",
         value: value,
         count: 1,
         children: [{:test, %{name: "#{value}-test", enabled: true}, "#{path}.0"}]
       }}
    end
  end

  defp socket do
    %Phoenix.LiveView.Socket{
      endpoint: AlterneraWeb.Endpoint,
      private: %{lifecycle: %Phoenix.LiveView.Lifecycle{}, live_temp: %{}}
    }
  end

  # The diff of rendering `after` over `before`.
  defp second_diff(before, after_) do
    {_, prints, components} =
      Diff.render(
        socket(),
        tree(%{entries: before, __changed__: nil}),
        Diff.new_fingerprints(),
        Diff.new_components()
      )

    {diff, _, _} =
      Diff.render(
        socket(),
        tree(%{entries: after_, __changed__: %{entries: before}}),
        prints,
        components
      )

    inspect(diff, limit: :infinity, printable_limit: :infinity)
  end

  test "a bulk action starting on one group re-sends only that group" do
    before = AlterneraExpandableTree.entries(nodes(), MapSet.new(), MapSet.new())
    after_ = AlterneraExpandableTree.entries(nodes(), MapSet.new(), MapSet.new(["1:enable"]))

    diff = second_diff(before, after_)

    assert diff =~ "disabled"
    refute diff =~ "alpha"
    refute diff =~ "charlie"
  end

  test "expanding one group sends its children, not its siblings" do
    before = AlterneraExpandableTree.entries(nodes(), MapSet.new(), MapSet.new())
    after_ = AlterneraExpandableTree.entries(nodes(), MapSet.new(["1"]), MapSet.new())

    diff = second_diff(before, after_)

    assert diff =~ "bravo-test"
    assert diff =~ "data-open"
    refute diff =~ "alpha"
    refute diff =~ "charlie"
    # The expanded group's own actions did not change either.
    refute diff =~ "actions-bravo"
  end
end
