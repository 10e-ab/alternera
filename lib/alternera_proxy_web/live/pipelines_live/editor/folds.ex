defmodule AlterneraProxyWeb.PipelinesLive.Editor.Folds do
  @moduledoc """
  The pipeline editor's folds inside a section (`PipelinesLive.Editor`):
  what a section's ⋮ menu offers (`kinds/2`), what its server-side items
  do (`fold_section/4`), and the fold keys a browser remembers them by
  (`card_folds/3`, `part_folds/3`, `restore/4`).

  A card folds on the server (`:collapsed` on the node, the
  `toggle_step_collapsed` chevron), and so do a branch, a catch
  (`:collapsed` on the part) and a choice's Otherwise
  (`:otherwise_collapsed` on the choice); none is ever saved. The
  disclosures inside a card (Id & description, Configuration, Advanced)
  fold on the client, and the `PipelineFolds` hook
  (`assets/js/hooks/pipeline_folds.js`) folds and remembers those itself.

  A browser remembers a fold by the step id the card's header shows
  (`EditorTree.info/3`): a card by its id, a part as `<id>#branch:<n>`,
  `<id>#catch:<n>` or `<id>#otherwise` (`n` from 0). A node without an id
  is not remembered. Pure: no socket.
  """

  alias AlterneraProxy.Pipelines.PluginRegistry
  alias AlterneraProxy.Pipelines.StepEditing
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  # The built-in step editors (`plugin.editor/0`, `{:builtin, id}`) that draw
  # a Configuration toggle (`StepFields.section_toggle/1`). `FoldsTest`
  # checks the list against the editors' source. An editor a plugin brings
  # says so itself (`StepEditing.configuration_toggle?/1`).
  @configuration_editors ~w(assert_caller call configuration exchange_guard fail rate_limit request respond response_cache return store transform)a

  @doc "The built-in step editors that draw a Configuration toggle, by their `{:builtin, id}` id."
  def configuration_editors, do: @configuration_editors

  @doc """
  The kinds of fold a section's nodes have, at any depth, in the menu's
  order: `"steps"` (the cards), `"parts"` (a choice's branches and
  Otherwise, a try's catches), and the disclosures inside the cards,
  `"meta"` (Id & description), `"configuration"` and `"advanced"`.
  """
  @spec kinds(EditorTree.sections(), String.t()) :: [String.t()]
  def kinds(sections, name) do
    nodes = for {node, _list, _index} <- walk(sections, name), do: node

    [
      {"steps", nodes != []},
      {"parts", Enum.any?(nodes, &(&1.kind in [:choice, :try]))},
      {"meta", nodes != []},
      {"configuration", Enum.any?(nodes, &configuration?/1)},
      {"advanced", Enum.any?(nodes, &(&1.kind == :step))}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp configuration?(%{kind: :choice}), do: true

  defp configuration?(%{kind: :step, plugin: id}) do
    case PluginRegistry.fetch(id) do
      {:ok, plugin} ->
        PluginRegistry.licensed?(plugin) and
          (match?({:builtin, id} when id in @configuration_editors, plugin.editor()) or
             StepEditing.configuration_toggle?(plugin))

      :error ->
        false
    end
  end

  defp configuration?(_node), do: false

  @doc """
  Section `name` with every card in it folded or opened (`what`
  `"steps"`), or every branch, catch and Otherwise in it (`"parts"`), as
  `%{name => nodes}`.
  """
  @spec fold_section(EditorTree.sections(), String.t(), String.t(), boolean()) ::
          EditorTree.sections()
  def fold_section(sections, name, what, collapsed?) when what in ["steps", "parts"] do
    EditorTree.map_lists(%{name => Map.get(sections, name, [])}, fn _list, nodes ->
      Enum.map(nodes, &fold_node(&1, what, collapsed?))
    end)
  end

  defp fold_node(node, "steps", collapsed?), do: Map.put(node, :collapsed, collapsed?)

  defp fold_node(%{kind: :choice} = node, "parts", collapsed?) do
    %{
      Map.put(node, :otherwise_collapsed, collapsed?)
      | branches: Enum.map(node.branches, &Map.put(&1, :collapsed, collapsed?))
    }
  end

  defp fold_node(%{kind: :try} = node, "parts", collapsed?),
    do: %{node | catches: Enum.map(node.catches, &Map.put(&1, :collapsed, collapsed?))}

  defp fold_node(node, "parts", _collapsed?), do: node

  @doc """
  `%{step id => folded?}` for the cards of `sections` (every one, or
  those whose node key is in `keys`). `info` is `EditorTree.info/3`'s
  answer for the whole tree.
  """
  @spec card_folds(EditorTree.sections(), map(), :all | [String.t()]) :: %{
          String.t() => boolean()
        }
  def card_folds(sections, info, keys) do
    for {node, _list, _index} <- EditorTree.walk(sections),
        keys == :all or node.key in keys,
        id = step_id(info, node),
        is_binary(id),
        into: %{},
        do: {id, Map.get(node, :collapsed, false)}
  end

  @doc """
  `%{fold key => folded?}` for the branches, catches and Otherwise lists
  of `sections` (every one, or those whose key is in `keys`: a part's
  key, `<choice key>/otherwise` for an Otherwise).
  """
  @spec part_folds(EditorTree.sections(), map(), :all | [String.t()]) :: %{
          String.t() => boolean()
        }
  def part_folds(sections, info, keys) do
    for {node, _list, _index} <- EditorTree.walk(sections),
        id = step_id(info, node),
        is_binary(id),
        {key, fold_key, folded?} <- parts(node, id),
        keys == :all or key in keys,
        into: %{},
        do: {fold_key, folded?}
  end

  # A container's parts as `{key, fold key, folded?}`.
  defp parts(%{kind: :choice} = node, id) do
    branches =
      node.branches
      |> Enum.with_index()
      |> Enum.map(fn {branch, i} ->
        {branch.key, "#{id}#branch:#{i}", Map.get(branch, :collapsed, false)}
      end)

    otherwise =
      if node.otherwise,
        do: [
          {node.key <> "/otherwise", "#{id}#otherwise",
           Map.get(node, :otherwise_collapsed, false)}
        ],
        else: []

    branches ++ otherwise
  end

  defp parts(%{kind: :try} = node, id) do
    node.catches
    |> Enum.with_index()
    |> Enum.map(fn {handler, i} ->
      {handler.key, "#{id}#catch:#{i}", Map.get(handler, :collapsed, false)}
    end)
  end

  defp parts(_node, _id), do: []

  @doc """
  `sections` with the cards whose step id is in `cards` folded, and the
  parts whose fold key is in `parts`; and the ids and keys the tree does
  not hold, as `{sections, unknown}`.
  """
  @spec restore(EditorTree.sections(), map(), [String.t()], [String.t()]) ::
          {EditorTree.sections(), [String.t()]}
  def restore(sections, info, cards, parts) do
    known =
      MapSet.new(
        Map.keys(card_folds(sections, info, :all)) ++ Map.keys(part_folds(sections, info, :all))
      )

    unknown = Enum.reject(cards ++ parts, &MapSet.member?(known, &1))

    restored =
      EditorTree.map_lists(sections, fn _list, nodes ->
        Enum.map(nodes, &restore_node(&1, step_id(info, &1), cards, parts))
      end)

    {restored, unknown}
  end

  defp restore_node(node, nil, _cards, _parts), do: node

  defp restore_node(node, id, cards, parts) do
    node = if id in cards, do: Map.put(node, :collapsed, true), else: node
    folded = for {_key, fold_key, _folded?} <- parts(node, id), fold_key in parts, do: fold_key

    case node do
      %{kind: :choice} ->
        node
        |> Map.update!(:branches, &fold_listed(&1, id, "branch", folded))
        |> then(
          &if("#{id}#otherwise" in folded, do: Map.put(&1, :otherwise_collapsed, true), else: &1)
        )

      %{kind: :try} ->
        Map.update!(node, :catches, &fold_listed(&1, id, "catch", folded))

      _step ->
        node
    end
  end

  defp fold_listed(parts, id, label, folded) do
    parts
    |> Enum.with_index()
    |> Enum.map(fn {part, i} ->
      if "#{id}##{label}:#{i}" in folded, do: Map.put(part, :collapsed, true), else: part
    end)
  end

  defp step_id(info, node), do: info |> Map.get(node.key, %{}) |> Map.get(:id)

  defp walk(sections, name), do: EditorTree.walk(%{name => Map.get(sections, name, [])})
end
