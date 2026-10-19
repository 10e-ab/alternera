defmodule ReactiveProxy.Editing.ExpectsOpsTest do
  @moduledoc """
  A wrapper's expected values (spec 059 part 2) in an editing session:
  the document holds them under `"expects"`, `set_expects` replaces them
  whole, `to_stored/1` writes them only when the document has the key,
  the diff sends one `set_expects`, the field is `{"meta", "expects"}`
  and the draft's changes name it.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Editing.Diff
  alias ReactiveProxy.Editing.Document
  alias ReactiveProxy.Editing.DraftDiff
  alias ReactiveProxy.Editing.Fields

  @health [%{"name" => "health", "required" => true, "type" => "json", "description" => ""}]

  test "a stored pipeline's expected values are in its document" do
    doc = Document.from_stored(%{name: "w", expects: [%{name: "health", required: true}]})
    assert doc["expects"] == [%{"name" => "health", "required" => true}]
    assert Document.new()["expects"] == []
  end

  test "set_expects replaces them whole and to_stored writes them" do
    {:ok, doc, _op} =
      Document.apply(Document.new(%{"name" => "w"}), %{
        "type" => "set_expects",
        "expects" => @health
      })

    assert doc["expects"] == @health
    assert Document.to_stored(doc).expects == @health

    assert {:error, {:invalid, _}} =
             Document.apply(doc, %{"type" => "set_expects", "expects" => ["health"]})

    assert {:error, {:invalid, _}} = Document.apply(doc, %{"type" => "set_expects"})
  end

  test "a document without the key leaves the stored values as they are" do
    doc = Map.delete(Document.new(%{"name" => "w"}), "expects")
    refute Map.has_key?(Document.to_stored(doc), :expects)
  end

  test "the diff sends one set_expects, and nothing when they are the same" do
    doc = Document.new(%{"name" => "w"})
    %{ops: ops} = Diff.diff(doc, Map.put(doc, "expects", @health))
    assert [%{"type" => "set_expects", "expects" => @health}] = ops

    %{ops: []} = Diff.diff(doc, Map.put(doc, "expects", []))
  end

  test "the field and the draft's change item" do
    assert Fields.keys_of(%{"type" => "set_expects", "expects" => []}) == [{"meta", "expects"}]

    base = Document.new(%{"name" => "w"})
    draft = Map.put(base, "expects", @health)
    log = [%{"type" => "set_expects", "expects" => @health, "client_kind" => "agent"}]

    assert [%{node: "meta", field: "expects", from: [], to: @health}] =
             DraftDiff.diff(base, draft, log)
  end
end
