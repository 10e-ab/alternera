defmodule ReactiveProxyWeb.PipelinesLive.EditorSyncTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Editing.Diff
  alias ReactiveProxy.Editing.Document
  alias ReactiveProxyWeb.PipelinesLive.EditorSync
  alias ReactiveProxyWeb.PipelinesLive.EditorTree

  defp rewrite(id) do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "1"}}]},
      "description" => "d-#{id}",
      "timeout_ms" => 2000
    }
  end

  defp doc do
    Document.from_stored(%{
      name: "Orders",
      description: nil,
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      continue: false,
      deadline_ms: 10_000,
      body_max_bytes: nil,
      over_limit: "refuse",
      labels: %{"team" => "core"},
      source_exchange_id: nil,
      conditions: [%{"type" => "method", "value" => "POST"}],
      on_receive: [
        rewrite("tag"),
        %{
          "id" => "pick",
          "type" => "choice",
          "description" => "Picks",
          "branches" => [
            %{
              "id" => "gets",
              "when" => [%{"type" => "method", "value" => "GET"}],
              "steps" => [rewrite("get")]
            },
            %{"when" => [], "steps" => []}
          ],
          "otherwise" => [Map.put(rewrite("other"), "enabled", false)]
        }
      ],
      on_send: [
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [Map.put(rewrite("inner"), "on_error", "continue")],
          "catches" => [
            %{
              "errors" => ["timeout"],
              "when" => [%{"type" => "method", "value" => "PUT"}],
              "steps" => [],
              "then" => "propagate"
            },
            %{"steps" => [], "then" => "continue"}
          ]
        }
      ],
      on_error: []
    })
  end

  # The editor's state for a document, as the editor builds it.
  defp editor(doc) do
    %{
      sections: EditorTree.from_document(doc, nil),
      match_conditions:
        doc["conditions"] |> Enum.with_index() |> Map.new(fn {c, i} -> {"item_#{i}", c} end),
      labels: doc["labels"],
      meta: Map.take(doc, Document.meta_fields()),
      linked_exchange_id: doc["source_exchange_id"],
      strip: fn _plugin, settings -> settings end
    }
  end

  defp ops(doc, state) do
    {sections, conditions} = EditorSync.assign_ids(state.sections, state.match_conditions, doc)

    result =
      Diff.diff(
        doc,
        EditorSync.wanted(%{state | sections: sections, match_conditions: conditions})
      )

    {result, sections}
  end

  test "a document loaded into the editor and read back needs no operation" do
    doc = doc()
    {result, _} = ops(doc, editor(doc))
    assert result.refused == []
    assert result.ops == []
  end

  test "editor ids: every node keeps its document id, every part its editing id" do
    doc = doc()
    sections = editor(doc).sections
    ids = sections |> EditorTree.walk() |> Enum.map(fn {node, _, _} -> node.doc_id end)
    assert Enum.sort(ids) == Enum.sort(Document.ids(doc))
  end

  test "a step added in the editor is one insert with the id typed for it" do
    doc = doc()
    state = editor(doc)
    step = EditorTree.new_step("rewrite", %{"rewrites" => []}, "fresh")
    state = %{state | sections: EditorTree.insert(state.sections, "on_error", 0, step)}

    {result, sections} = ops(doc, state)

    assert [%{"type" => "insert_node", "list" => "on_error", "node" => %{"id" => "fresh"}}] =
             result.ops

    assert [%{doc_id: "fresh"}] = sections["on_error"]
  end

  test "a container added in the editor is one insert carrying its branch's id" do
    doc = doc()
    state = editor(doc)
    node = EditorTree.new_container(:choice, "", %{"type" => "method", "value" => "GET"})
    state = %{state | sections: EditorTree.insert(state.sections, "on_error", 0, node)}

    {result, sections} = ops(doc, state)

    assert [
             %{
               "type" => "insert_node",
               "node" => %{"id" => "choice-1", "branches" => [%{"_eid" => "b-" <> _}]}
             }
           ] = result.ops

    assert [%{doc_id: "choice-1", branches: [%{eid: "b-" <> _}]}] = sections["on_error"]

    # The next sync of the same state sends nothing more.
    {again, _} = ops(result.doc, %{state | sections: sections})
    assert again.ops == []
  end

  test "a step id typed in the editor is a rename" do
    doc = doc()
    state = editor(doc)

    {:ok, %{key: key}, _, _} =
      state.sections
      |> EditorTree.walk()
      |> Enum.find_value(fn {node, _, _} ->
        node.doc_id == "tag" && EditorTree.find(state.sections, node.key)
      end)

    state = %{
      state
      | sections: EditorTree.update_node(state.sections, key, &Map.put(&1, :step_id, "tagger"))
    }

    {result, _} = ops(doc, state)

    assert [%{"type" => "set_node", "id" => "tag", "field" => "step_id", "value" => "tagger"}] =
             result.ops
  end

  test "a match condition added and a label changed" do
    doc = doc()
    state = editor(doc)

    state = %{
      state
      | match_conditions:
          Map.put(state.match_conditions, "cond_7", %{"type" => "path", "value" => "/x"}),
        labels: %{"team" => "edge"}
    }

    {result, _} = ops(doc, state)
    assert Enum.map(result.ops, & &1["type"]) |> Enum.sort() == ["add_condition", "set_label"]
  end

  test "rebuilding from the document keeps the editor's keys and collapsed state" do
    doc = doc()
    first = EditorTree.from_document(doc, nil)
    [tag | _] = first["on_receive"]

    collapsed =
      Map.put(first, "on_receive", [Map.put(tag, :collapsed, true) | tl(first["on_receive"])])

    again = EditorTree.from_document(doc, collapsed)
    [tag_again, pick_again] = again["on_receive"]
    [_, pick] = first["on_receive"]
    assert tag_again.key == tag.key
    assert tag_again.collapsed
    assert pick_again.key == pick.key
    assert Enum.map(pick_again.branches, & &1.key) == Enum.map(pick.branches, & &1.key)
    assert Map.keys(hd(pick_again.branches).conditions) == Map.keys(hd(pick.branches).conditions)
  end

  test "the stored projection never carries editing ids" do
    stored = EditorTree.to_stored(EditorTree.from_document(doc(), nil))
    refute inspect(stored) =~ "_eid"
  end
end
