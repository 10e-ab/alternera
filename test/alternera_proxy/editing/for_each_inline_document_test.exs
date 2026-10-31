defmodule AlterneraProxy.Editing.ForEachInlineDocumentTest do
  @moduledoc """
  A For each that holds its own steps in a shared editing session: its
  steps are the list `"<id>/steps"`, `set_settings` to inline gives it the
  list, turning inline off parks the list until a save, `drop_steps`
  removes it, and a diff between two documents produces those operations.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Diff
  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Editing.DraftDiff

  defp step(id), do: %{"id" => id, "plugin" => "return", "settings" => %{"value" => id}}

  defp loop(settings, extra \\ %{}) do
    Map.merge(%{"id" => "loop", "plugin" => "for_each", "settings" => settings}, extra)
  end

  defp inline(steps),
    do:
      loop(
        %{"inline" => true, "each" => %{"in" => "vars", "name" => "list"}},
        %{"steps" => steps}
      )

  defp doc(node) do
    Document.from_stored(%{
      name: "Loop",
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      conditions: [],
      before: [node],
      implementation: [%{"id" => "up", "plugin" => "upstream"}],
      after: [],
      on_error: []
    })
  end

  defp apply!(doc, op) do
    {:ok, doc, applied} = Document.apply(doc, op)
    {doc, applied}
  end

  defp loop_of(doc), do: doc |> Document.list("before") |> hd()

  test "a stored document keeps the steps and goes back as it came" do
    doc = doc(inline([step("a"), step("b")]))

    assert ["a", "b"] = doc |> Document.list("loop/steps") |> Enum.map(& &1["id"])
    assert [%{"steps" => [%{"id" => "a"}, %{"id" => "b"}]}] = Document.to_stored(doc).before
  end

  test "its steps are a list a node goes into, moves in and leaves" do
    doc = doc(inline([step("a")]))
    assert "loop/steps" in Document.lists(doc)

    {doc, _} =
      apply!(doc, %{"type" => "insert_node", "list" => "loop/steps", "node" => step("b")})

    {doc, _} =
      apply!(doc, %{"type" => "move_node", "id" => "b", "list" => "loop/steps", "index" => 0})

    assert ["b", "a"] = doc |> Document.list("loop/steps") |> Enum.map(& &1["id"])

    {doc, _} = apply!(doc, %{"type" => "remove_node", "id" => "a"})
    assert ["b"] = doc |> Document.list("loop/steps") |> Enum.map(& &1["id"])
  end

  test "turning inline on gives the step its list, and a Pipeline step has none" do
    doc = doc(loop(%{"pipeline_id" => "p"}))
    refute "loop/steps" in Document.lists(doc)

    {doc, _} =
      apply!(doc, %{
        "type" => "set_settings",
        "id" => "loop",
        "settings" => %{"inline" => true}
      })

    assert loop_of(doc)["steps"] == []
    assert "loop/steps" in Document.lists(doc)
  end

  test "turning inline off and on keeps the steps; a save without inline drops them" do
    doc = doc(inline([step("a")]))

    {off, _} =
      apply!(doc, %{
        "type" => "set_settings",
        "id" => "loop",
        "settings" => %{"pipeline_id" => "p"}
      })

    assert [%{"id" => "a"}] = loop_of(off)["steps"]
    refute Map.has_key?(hd(Document.to_stored(off).before), "steps")

    {on, _} =
      apply!(off, %{
        "type" => "set_settings",
        "id" => "loop",
        "settings" => %{"inline" => true}
      })

    assert [%{"id" => "a"}] = loop_of(on)["steps"]
  end

  test "drop_steps removes the list of an inline loop and refuses any other step" do
    doc = doc(inline([step("a")]))
    {dropped, _} = apply!(doc, %{"type" => "drop_steps", "id" => "loop"})
    refute Map.has_key?(loop_of(dropped), "steps")

    assert {:error, _reason} = Document.apply(dropped, %{"type" => "drop_steps", "id" => "up"})
  end

  describe "Diff" do
    defp reach(current, wanted) do
      {:ok, ops} = Diff.diff(current, wanted) |> ok_ops()

      Enum.reduce(ops, current, fn op, doc ->
        {doc, _} = apply!(doc, op)
        doc
      end)
    end

    defp ok_ops({:ok, ops}), do: {:ok, ops}
    defp ok_ops(%{ops: ops}), do: {:ok, ops}
    defp ok_ops(ops) when is_list(ops), do: {:ok, ops}

    test "a step added inside reaches the document as an insert" do
      current = doc(inline([step("a")]))
      wanted = doc(inline([step("a"), step("b")]))

      reached = reach(current, wanted)
      assert ["a", "b"] = reached |> Document.list("loop/steps") |> Enum.map(& &1["id"])
    end

    test "a Pipeline step that becomes inline gets its steps" do
      current = doc(loop(%{"pipeline_id" => "p"}))
      wanted = doc(inline([step("a")]))

      reached = reach(current, wanted)
      assert loop_of(reached)["settings"]["inline"] == true
      assert ["a"] = reached |> Document.list("loop/steps") |> Enum.map(& &1["id"])
    end

    test "an inline step that calls a pipeline loses its steps" do
      current = doc(inline([step("a")]))
      wanted = doc(loop(%{"pipeline_id" => "p"}))

      reached = reach(current, wanted)
      refute Map.has_key?(loop_of(reached), "steps")
      assert loop_of(reached)["settings"] == %{"pipeline_id" => "p"}
    end
  end

  describe "DraftDiff" do
    test "a step changed inside is one change, not the loop's" do
      base = doc(inline([step("a")]))

      draft =
        doc(
          inline([
            %{"id" => "a", "plugin" => "return", "settings" => %{"value" => "other"}}
          ])
        )

      items = DraftDiff.diff(base, draft, [])
      assert Enum.any?(items, &(&1.node == "a"))
      refute Enum.any?(items, &(&1.node == "loop"))
    end

    test "parked steps are not changes of their own" do
      base = doc(loop(%{"pipeline_id" => "p"}))
      draft = doc(loop(%{"pipeline_id" => "p"}, %{"steps" => [step("a")]}))

      refute Enum.any?(DraftDiff.diff(base, draft, []), &(&1.node == "a"))
    end
  end
end
