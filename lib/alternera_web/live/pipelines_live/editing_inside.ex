defmodule AlterneraWeb.PipelinesLive.EditingInside do
  @moduledoc """
  What goes on inside a folded part of the pipeline editor: a section
  (Before, Implementation, After, On error), a node's card or a branch or
  catch of one that is collapsed hides its nodes, so its header shows who
  else is in them and, for a few seconds, what another participant just did
  there. Pure.

  `places/1` indexes the editor's tree (`EditorTree`) by the ids the
  editing session knows: every node by its step id, every branch, catch
  and condition by its `"_eid"`, each with its section, the keys of the
  cards it lies in, outermost first (a node's own card last), and the
  keys of the branches and catches it lies in, outermost first (a branch's
  or catch's own key last, for it and its conditions). A participant's `focus`
  is one of those ids (or `"meta"` / `"labels"`, in no section).

  A region is `{:section, name}`, `{:card, node_key}` or
  `{:part, part_key}` (a branch or a catch).
  """

  alias AlterneraWeb.PipelinesLive.EditorTree

  @type place :: %{
          section: String.t(),
          cards: [String.t()],
          parts: [String.t()],
          self: String.t() | nil
        }
  @type region :: {:section, String.t()} | {:card, String.t()} | {:part, String.t()}

  @doc "Every id of the tree with its place."
  @spec places(map()) :: %{String.t() => place()}
  def places(sections) do
    Enum.reduce(EditorTree.section_names(), %{}, fn name, acc ->
      index_nodes(Map.get(sections, name, []), name, [], [], acc)
    end)
  end

  defp index_nodes(nodes, section, cards, parts, acc) when is_list(nodes),
    do: Enum.reduce(nodes, acc, &index_node(&1, section, cards, parts, &2))

  defp index_nodes(_nodes, _section, _cards, _parts, acc), do: acc

  defp index_node(node, section, cards, parts, acc) do
    inner = cards ++ [node.key]

    acc =
      put(acc, Map.get(node, :doc_id), %{
        section: section,
        cards: inner,
        parts: parts,
        self: node.key
      })

    case node.kind do
      :choice ->
        acc =
          Enum.reduce(node.branches, acc, &index_part(&1, section, inner, parts, &2))

        index_nodes(node.otherwise || [], section, inner, parts, acc)

      :try ->
        acc = index_nodes(node.steps, section, inner, parts, acc)
        Enum.reduce(node.catches, acc, &index_part(&1, section, inner, parts, &2))

      kind when kind in [:cache, :throttle, :circuit_breaker] ->
        index_nodes(node.steps, section, inner, parts, acc)

      :step ->
        index_nodes(Map.get(node, :steps, []), section, inner, parts, acc)
    end
  end

  # A branch or a catch, its conditions and its steps: inside the card of
  # the container that holds it, and inside the part itself.
  defp index_part(part, section, cards, parts, acc) do
    parts = parts ++ [part.key]
    place = %{section: section, cards: cards, parts: parts, self: nil}
    acc = put(acc, Map.get(part, :eid), place)

    acc =
      part
      |> Map.get(:conditions, %{})
      |> Enum.reduce(acc, fn {_key, condition}, acc ->
        put(acc, is_map(condition) && Map.get(condition, "_eid"), place)
      end)

    index_nodes(Map.get(part, :steps, []), section, cards, parts, acc)
  end

  defp put(acc, id, place) when is_binary(id) and id != "", do: Map.put(acc, id, place)
  defp put(acc, _id, _place), do: acc

  @doc """
  The others (`collab`: `me`, `participants`) inside `region`: for a section,
  everyone whose focus is in it; for a card, everyone whose focus is
  inside the card but not on its node itself (the card's own chips show
  those); for a branch or catch, everyone whose focus is on it, on one of
  its conditions or on a node inside it.
  """
  @spec participants_inside(map() | nil, %{String.t() => place()}, region()) :: [map()]
  def participants_inside(%{participants: participants, me: me}, places, region) do
    Enum.filter(participants, fn participant ->
      participant.id != me and inside?(Map.get(places, participant.focus), region)
    end)
  end

  def participants_inside(_collab, _places, _region), do: []

  defp inside?(nil, _region), do: false
  defp inside?(%{section: section}, {:section, section}), do: true
  defp inside?(%{cards: cards, self: self}, {:card, key}), do: key in cards and self != key
  defp inside?(%{parts: parts}, {:part, key}), do: key in parts
  defp inside?(_place, _region), do: false

  @doc """
  The regions an operation touches: those of the node, branch, catch or
  condition it is about, where it was (`before`) and where it is now
  (`now`); a move counts in both places.
  """
  @spec touched(map(), %{String.t() => place()}, %{String.t() => place()}) :: [region()]
  def touched(op, before, now) do
    id = subject(op)

    [Map.get(before, id), Map.get(now, id)]
    |> Enum.reject(&is_nil/1)
    |> Enum.flat_map(fn place ->
      [{:section, place.section} | Enum.map(place.cards, &{:card, &1})] ++
        Enum.map(place.parts, &{:part, &1})
    end)
    |> Enum.uniq()
  end

  @doc "The id an operation is about: a new node's, else its `id` or condition owner."
  @spec subject(map()) :: String.t() | nil
  def subject(%{"type" => "insert_node", "node" => %{"id" => id}}), do: id
  def subject(op), do: op["id"] || op["owner"]

  @doc """
  The note a header shows for another participant's operation, as
  `{text, code}`: "Bob added a step", or "Anna changed" with `tag` set
  apart.
  """
  @spec note(String.t() | nil, map()) :: {String.t(), String.t() | nil}
  def note(by, op) do
    by = by || "Someone"
    id = subject(op)

    case op["type"] do
      "insert_node" ->
        {"#{by} added a step", nil}

      "remove_node" ->
        {"#{by} removed", id}

      "move_node" ->
        {"#{by} moved", id}

      "add_condition" ->
        {"#{by} added a condition", nil}

      "remove_condition" ->
        {"#{by} removed a condition", nil}

      type when type in ["set_condition", "replace_condition"] ->
        {"#{by} changed a condition", nil}

      _other ->
        {"#{by} changed", id}
    end
  end
end
