defmodule AlterneraProxyWeb.PipelinesLive.EditorEventsRoutingTest do
  @moduledoc """
  `Editor.Events.handle/3` routes an event to its family by name, through
  one `@<family>_events` list per family. A clause added to a family
  without its name in that list would raise on the event, so the lists
  are checked against the clause heads: every family's list holds
  exactly the names its `<family>_event/3` clauses match (a literal first
  argument, or a `when event in [...]` guard).
  """
  use ExUnit.Case, async: true

  @source "lib/alternera_proxy_web/live/pipelines_live/editor/events.ex"
  @families ~w(session fields steps run preview)

  setup_all do
    {:ok, ast: @source |> File.read!() |> Code.string_to_quoted!()}
  end

  test "each family's list names exactly the events its clauses match", %{ast: ast} do
    lists = family_lists(ast)
    clauses = clause_names(ast)

    for family <- @families do
      listed = Map.fetch!(lists, family)
      matched = Map.get(clauses, family, MapSet.new())

      assert MapSet.difference(matched, listed) == MapSet.new(),
             "#{family}_event/3 matches events @#{family}_events lacks"

      assert MapSet.difference(listed, matched) == MapSet.new(),
             "@#{family}_events lists events no #{family}_event/3 clause matches"
    end
  end

  test "no event is in two families' lists", %{ast: ast} do
    names = ast |> family_lists() |> Map.values() |> Enum.flat_map(&MapSet.to_list/1)
    assert names -- Enum.uniq(names) == []
  end

  # `@<family>_events ~w(...)`: the names each list holds.
  defp family_lists(ast) do
    {_ast, lists} =
      Macro.prewalk(ast, %{}, fn
        {:@, _, [{name, _, [{:sigil_w, _, [{:<<>>, _, [words]}, _mods]}]}]} = node, acc ->
          case String.split(Atom.to_string(name), "_events") do
            [family, ""] -> {node, Map.put(acc, family, MapSet.new(String.split(words)))}
            _other -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    lists
  end

  # The event names each family's clauses match, by family.
  defp clause_names(ast) do
    {_ast, names} =
      Macro.prewalk(ast, %{}, fn
        {:defp, _, [head | _body]} = node, acc ->
          case event_clause(head) do
            {family, events} -> {node, Map.update(acc, family, events, &MapSet.union(&1, events))}
            nil -> {node, acc}
          end

        node, acc ->
          {node, acc}
      end)

    names
  end

  defp event_clause({:when, _, [call, guard]}), do: event_clause(call, guard)
  defp event_clause(call), do: event_clause(call, nil)

  defp event_clause({name, _, [first | _rest]}, guard) when is_atom(name) do
    case String.split(Atom.to_string(name), "_event") do
      [family, ""] when family in @families -> {family, events(first, guard)}
      _other -> nil
    end
  end

  defp event_clause(_call, _guard), do: nil

  defp events(name, _guard) when is_binary(name), do: MapSet.new([name])

  defp events({_var, _, _}, {:in, _, [{_var2, _, _}, names]}) when is_list(names),
    do: MapSet.new(names)
end
