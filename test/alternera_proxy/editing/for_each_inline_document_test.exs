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
    Map.merge(%{"id" => "loop", "type" => "for_each", "settings" => settings}, extra)
  end

  defp inline(steps),
    do: loop(%{"each" => %{"in" => "vars", "name" => "list"}}, %{"steps" => steps})

  defp doc(node) do
    Document.from_stored(%{
      name: "Loop",
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      conditions: [],
      before: [node],
      implementation: [%{"id" => "up", "type" => "upstream"}],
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

    refute Map.has_key?(loop_of(off), "steps")
    assert [%{"id" => "a"}] = loop_of(off)["parked_steps"]
    refute Map.has_key?(hd(Document.to_stored(off).before), "steps")
    refute Map.has_key?(hd(Document.to_stored(off).before), "parked_steps")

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
      refute Map.has_key?(loop_of(reached)["settings"], "inline")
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
      draft = doc(loop(%{"pipeline_id" => "p"}, %{"parked_steps" => [step("a")]}))

      refute Enum.any?(DraftDiff.diff(base, draft, []), &(&1.node == "a"))
    end
  end

  describe "the gaps closed after #539" do
    defp loop_doc do
      Document.from_stored(%{
        "name" => "p",
        "before" => [
          %{
            "id" => "loop",
            "type" => "for_each",
            "settings" => %{"each" => %{"in" => "vars", "name" => "x"}},
            "steps" => [%{"id" => "ret", "plugin" => "return", "settings" => %{"value" => "x"}}]
          }
        ],
        "implementation" => [%{"id" => "up", "type" => "upstream"}],
        "after" => [],
        "on_error" => []
      })
    end

    test "a pivot is refused inside a loop, placed or moved" do
      doc = loop_doc()
      op = %{"type" => "insert_node", "list" => "loop/steps", "node" => %{"type" => "upstream"}}

      assert {:error, {:invalid, message}} = Document.apply(doc, op)
      assert message =~ "inside a For each"

      move = %{"type" => "move_node", "id" => "up", "list" => "loop/steps", "index" => 0}
      assert {:error, {:invalid, _message}} = Document.apply(doc, move)
    end

    test "an agent's loop with steps and a pipeline, or parked steps, is refused, naming it" do
      ops = [
        %{
          "type" => "insert_node",
          "list" => "before",
          "node" => %{
            "id" => "bad",
            "type" => "for_each",
            "steps" => [],
            "settings" => %{"pipeline_id" => "p"}
          }
        }
      ]

      parked = [
        put_in(hd(ops), ["node"], %{
          "id" => "bad",
          "type" => "for_each",
          "parked_steps" => [],
          "settings" => %{}
        })
      ]

      assert {:error, {:invalid, _message}} = Document.check_inline_steps(parked)

      assert {:error, {:invalid, message}} = Document.check_inline_steps(ops)
      assert message =~ "bad"
      assert :ok = Document.check_inline_steps([%{"type" => "remove_node", "id" => "x"}])
    end

    test "steps parked on a step survive a document Text typed" do
      {:ok, parked, _op} =
        Document.apply(loop_doc(), %{
          "type" => "set_settings",
          "id" => "loop",
          "settings" => %{"each" => %{"in" => "vars", "name" => "x"}, "pipeline_id" => "p-1"}
        })

      typed = update_in(parked["before"], fn [step] -> [Map.delete(step, "parked_steps")] end)

      assert [%{"parked_steps" => [%{"id" => "ret"}]}] =
               Document.keep_parked(typed, parked)["before"]
    end
  end

  describe "what the review of the editor found" do
    test "a whole loop holding Upstream is refused wherever it goes" do
      loop = inline([%{"id" => "up2", "type" => "upstream"}])
      empty = doc(step("a"))

      assert {:error, {:invalid, "Continue and Upstream" <> _rest}} =
               Document.apply(empty, %{
                 "type" => "insert_node",
                 "list" => "implementation",
                 "node" => loop
               })
    end

    test "a loop inserted with the editor's inline mark and no steps gets its list" do
      node = loop(%{"inline" => true, "each" => %{"in" => "vars", "name" => "list"}})

      assert {:ok, doc, _op} =
               Document.apply(doc(step("a")), %{
                 "type" => "insert_node",
                 "list" => "before",
                 "node" => node
               })

      assert {:ok, _doc, _op} =
               Document.apply(doc, %{
                 "type" => "insert_node",
                 "list" => "loop/steps",
                 "node" => step("in")
               })
    end

    test "an id typed in Text wins over a parked step that holds it" do
      current =
        doc(loop(%{"pipeline_id" => "p"}, %{"parked_steps" => [step("same"), step("kept")]}))

      typed = doc(loop(%{"pipeline_id" => "p"}))
      typed = Map.update!(typed, "after", &[step("same") | &1])

      assert [%{"parked_steps" => [%{"id" => "kept"}]}] =
               Document.keep_parked(typed, current)["before"]
    end

    test "a parked loop typed without its pipeline brings its steps back" do
      current = doc(loop(%{"pipeline_id" => "p"}, %{"parked_steps" => [step("kept")]}))
      typed = doc(loop(%{}))

      assert [%{"steps" => [%{"id" => "kept"}]}] = Document.keep_parked(typed, current)["before"]
    end

    test "stored_node strips the editing ids of what the loop holds" do
      choice = %{
        "type" => "choice",
        "id" => "pick",
        "branches" => [%{"_eid" => "b-1", "when" => [], "steps" => [step("in")]}],
        "otherwise" => []
      }

      nested = loop(%{"pipeline_id" => "p"}, %{"id" => "inner", "parked_steps" => [step("gone")]})

      stored = Document.stored_node(inline([choice, nested]))

      assert [%{"branches" => [branch]}, inner] = stored["steps"]
      refute Map.has_key?(branch, "_eid")
      refute Map.has_key?(inner, "steps")
      refute Map.has_key?(inner, "parked_steps")
    end
  end
end
