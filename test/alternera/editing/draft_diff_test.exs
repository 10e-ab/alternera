defmodule Alternera.Editing.DraftDiffTest do
  use ExUnit.Case, async: true

  alias Alternera.Editing.Document
  alias Alternera.Editing.Draft
  alias Alternera.Editing.DraftDiff

  defp rewrite(id, value \\ "1"),
    do: %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => value}}]}
    }

  defp base do
    Document.new(%{
      "name" => "Orders",
      "host_pattern" => "api.example.com",
      "labels" => %{"team" => "core"},
      "before" => [rewrite("tag"), rewrite("other")],
      "after" => []
    })
  end

  defp apply!(doc, op) do
    {:ok, doc, _applied} = Document.apply(doc, op)
    doc
  end

  defp entry(type, attrs),
    do: Map.merge(%{"type" => type, "by" => "Ada", "at" => "2026-10-17T10:00:00Z"}, attrs)

  test "no change, no items" do
    assert DraftDiff.diff(base(), base(), []) == []
  end

  test "a pipeline field, with its values and who set it" do
    draft =
      apply!(base(), %{
        "type" => "set_meta",
        "field" => "host_pattern",
        "value" => "*.example.com"
      })

    log = [entry("set_meta", %{"field" => "host_pattern", "by" => "Bob"})]

    assert [
             %{
               kind: :changed,
               node: "meta",
               field: "host_pattern",
               from: "api.example.com",
               to: "*.example.com",
               by: ["Bob"]
             }
           ] =
             DraftDiff.diff(base(), draft, log)
  end

  test "labels, one item per key" do
    draft = apply!(base(), %{"type" => "set_label", "key" => "team", "value" => "edge"})
    draft = apply!(draft, %{"type" => "set_label", "key" => "env", "value" => "prod"})

    log = [
      entry("set_label", %{"target" => "team"}),
      entry("set_label", %{"target" => "env", "by" => "Bob"})
    ]

    assert [
             %{node: "labels", field: "env", from: nil, to: "prod", by: ["Bob"]},
             %{node: "labels", field: "team", from: "core", to: "edge", by: ["Ada"]}
           ] = DraftDiff.diff(base(), draft, log)
  end

  test "a step added, removed and moved" do
    draft =
      base()
      |> apply!(%{
        "type" => "insert_node",
        "list" => "before",
        "index" => 2,
        "node" => rewrite("new")
      })
      |> apply!(%{"type" => "remove_node", "id" => "other"})
      |> apply!(%{"type" => "move_node", "id" => "tag", "list" => "after", "index" => 0})

    log = [
      entry("insert_node", %{"target" => "before", "node" => "new", "by" => "Claude"}),
      entry("remove_node", %{"target" => "other", "by" => "Bob"}),
      entry("move_node", %{"target" => "tag"})
    ]

    items = DraftDiff.diff(base(), draft, log)

    assert %{kind: :added, to: "before", by: ["Claude"]} =
             Enum.find(items, &(&1.node == "new"))

    assert %{kind: :removed, from: "before", by: ["Bob"]} =
             Enum.find(items, &(&1.node == "other"))

    assert %{kind: :moved, from: "before", to: "after", by: ["Ada"]} =
             Enum.find(items, &(&1.node == "tag" and &1.kind == :moved))
  end

  test "a renamed step is one item, and its later edits stay with it" do
    draft =
      base()
      |> apply!(%{"type" => "set_node", "id" => "tag", "field" => "step_id", "value" => "tagger"})
      |> apply!(%{
        "type" => "set_node",
        "id" => "tagger",
        "field" => "description",
        "value" => "Adds a tag"
      })

    log = [
      entry("set_node", %{"target" => "tag", "field" => "step_id", "to" => "tagger"}),
      entry("set_node", %{"target" => "tagger", "field" => "description", "by" => "Bob"})
    ]

    items = DraftDiff.diff(base(), draft, log)
    refute Enum.any?(items, &(&1.kind in [:added, :removed]))

    assert %{kind: :renamed, from: "tag", to: "tagger", by: ["Ada"]} =
             Enum.find(items, &(&1.kind == :renamed))

    assert %{kind: :changed, field: "description", to: "Adds a tag", by: ["Bob"]} =
             Enum.find(items, &(&1.field == "description"))
  end

  test "settings, one item per setting, by everyone who changed them, last last" do
    draft =
      apply!(base(), %{
        "type" => "set_settings",
        "id" => "tag",
        "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => "2"}}]}
      })

    log = [
      entry("set_settings", %{"target" => "tag", "by" => "Bob"}),
      entry("set_settings", %{"target" => "tag", "by" => "Ada"})
    ]

    assert [%{node: "tag", field: "settings.rewrites", by: ["Bob", "Ada"]}] =
             DraftDiff.diff(base(), draft, log)
  end

  test "only entries since the last save count" do
    draft = apply!(base(), %{"type" => "set_meta", "field" => "name", "value" => "Orders v2"})

    log = [
      entry("set_meta", %{"field" => "name", "by" => "Old"}),
      entry("save", %{"by" => "Old"}),
      entry("set_meta", %{"field" => "name", "by" => "Bob"})
    ]

    assert [%{by: ["Bob"]}] = DraftDiff.diff(base(), draft, log)
    assert [%{"by" => "Bob"}] = DraftDiff.since_rebase(log)
  end

  test "an around naming no holding plugin is diffed, not a crash" do
    around = fn ttl ->
      %{
        "id" => "odd",
        "type" => "around",
        "plugin" => "no_such_plugin",
        "settings" => %{"ttl" => ttl},
        "steps" => [rewrite("inside")]
      }
    end

    with_around = fn ttl -> %{base() | "before" => base()["before"] ++ [around.(ttl)]} end

    assert Enum.any?(
             DraftDiff.diff(with_around.(1), with_around.(2), []),
             &(&1.node == "odd" and &1.kind == :changed)
           )
  end

  test "a change no entry explains has no one" do
    draft = apply!(base(), %{"type" => "set_meta", "field" => "name", "value" => "x"})
    assert [%{by: [], at: nil}] = DraftDiff.diff(base(), draft, [])
  end

  test "editing ids never count as a change" do
    draft = Map.put(base(), "_seq", 99)
    assert DraftDiff.diff(base(), draft, []) == []
  end

  describe "step_renames/1" do
    defp rename(old, new),
      do: %{"type" => "set_node", "field" => "step_id", "target" => old, "to" => new}

    test "a chain counts once, a swap both ways, a rename back not at all" do
      log = [
        rename("calc", "price"),
        rename("price", "prices"),
        rename("a", "t"),
        rename("b", "a"),
        rename("t", "b"),
        rename("x", "y"),
        rename("y", "x"),
        %{"type" => "set_node", "field" => "description", "target" => "prices"}
      ]

      assert DraftDiff.step_renames(log) == %{"calc" => "prices", "a" => "b", "b" => "a"}
    end

    test "only the draft's own: what came before the last save is not" do
      log = [rename("old", "older"), %{"type" => "save"}, rename("calc", "price")]
      assert DraftDiff.step_renames(log) == %{"calc" => "price"}
    end
  end

  describe "round_started_at/2" do
    @row ~U[2026-11-21 14:02:56.000000Z]

    test "is the last save, Take theirs or discard, else the row's start" do
      log = [
        %{"at" => "2026-11-21T14:03:13Z", "type" => "set_settings"},
        %{"at" => "2026-11-21T14:03:37Z", "type" => "discard"},
        %{"at" => "2026-11-21T14:18:23Z", "type" => "drop_steps"}
      ]

      assert DraftDiff.round_started_at(log, @row) == ~U[2026-11-21 14:03:37Z]
      assert DraftDiff.round_started_at(Enum.take(log, 1), @row) == @row
      assert DraftDiff.round_started_at([], nil) == nil
    end

    test "a full log without one started no later than its oldest entry" do
      full =
        for i <- 1..Draft.log_cap(),
            do: %{
              "at" => DateTime.to_iso8601(DateTime.add(~U[2026-11-21 15:00:00Z], i)),
              "type" => "set_settings"
            }

      assert DraftDiff.round_started_at(full, @row) == ~U[2026-11-21 15:00:01Z]
    end

    test "an entry with no readable time gives the fallback, logged" do
      log = [%{"at" => "yesterday", "type" => "discard"}]

      # The test env runs at `level: :none`; a module level lets it through.
      Logger.put_module_level(DraftDiff, :warning)
      on_exit(fn -> Logger.delete_module_level(DraftDiff) end)

      assert ExUnit.CaptureLog.capture_log(fn ->
               assert DraftDiff.round_started_at(log, @row) == @row
             end) =~ "no readable time"
    end
  end

  test "renames made at once: a step that took another's id, and that one's new id" do
    doc = &Document.new(%{"name" => "Orders", "before" => &1})
    renames = %{"x" => "two", "two" => "three"}

    assert [
             %{kind: :renamed, node: "two", from: "x"},
             %{kind: :renamed, node: "three", from: "two"}
           ] =
             DraftDiff.diff(
               doc.([rewrite("x", "1"), rewrite("two", "2")]),
               doc.([rewrite("two", "1"), rewrite("three", "2")]),
               renames
             )
  end

  test "renames made at once: the step whose id was taken is removed" do
    doc = &Document.new(%{"name" => "Orders", "before" => &1})

    assert [%{kind: :renamed, node: "two", from: "x"}, %{kind: :removed, node: "two"}] =
             DraftDiff.diff(
               doc.([rewrite("x", "1"), rewrite("two", "2")]),
               doc.([rewrite("two", "1")]),
               %{"x" => "two"}
             )
  end
end
