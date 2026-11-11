defmodule AlterneraProxy.Editing.DiffTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Editing.Diff
  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Node

  defp rewrite(id, value \\ "1") do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => value}}]}
    }
  end

  defp doc do
    Document.from_stored(%{
      name: "Orders",
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      continue: false,
      deadline_ms: 10_000,
      over_limit: "refuse",
      labels: %{"team" => "core"},
      conditions: [%{"type" => "method", "value" => "POST"}],
      before: [
        rewrite("tag"),
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => [rewrite("get")]}
          ],
          "otherwise" => [rewrite("other")]
        }
      ],
      after: [
        %{
          "id" => "guard",
          "type" => "try",
          "steps" => [rewrite("inner")],
          "catches" => [
            %{"errors" => ["timeout"], "when" => [], "steps" => [], "then" => "continue"}
          ]
        }
      ],
      on_error: []
    })
  end

  # The wanted document as the session will hold it: renames applied, the
  # markers and the counter gone.
  defp settled(doc) do
    doc
    |> Map.delete("_seq")
    |> Map.new(fn
      {name, nodes} when name in ~w(before after on_error) ->
        {name,
         Node.map_tree(nodes, name, fn node, _ ->
           case Map.pop(node, "_rename") do
             {nil, node} -> node
             {new, node} -> Map.put(node, "id", new)
           end
         end)}

      other ->
        other
    end)
  end

  defp assert_reaches(current, wanted) do
    result = Diff.diff(current, wanted)
    assert result.refused == []
    assert settled(result.doc) == settled(wanted)

    # The session applying the same operations to the same document gets
    # the same result.
    replayed =
      Enum.reduce(result.ops, current, fn op, doc ->
        {:ok, doc, _} = Document.apply(doc, op)
        doc
      end)

    assert replayed == result.doc
    result.ops
  end

  defp update_node(doc, id, fun) do
    Map.new(doc, fn
      {name, nodes} when name in ~w(before after on_error) ->
        {name,
         Node.map_tree(nodes, name, fn node, _ ->
           if node["id"] == id, do: fun.(node), else: node
         end)}

      other ->
        other
    end)
  end

  test "no change, no operation" do
    assert Diff.diff(doc(), doc()).ops == []
  end

  test "metadata, labels, the linked exchange and the match conditions" do
    current = doc()
    [condition] = current["conditions"]

    wanted =
      current
      |> Map.put("name", "Renamed")
      |> Map.put("priority", 5)
      |> Map.put("labels", %{"env" => "prod"})
      |> Map.put("source_exchange_id", "00000000-0000-0000-0000-000000000001")
      |> Map.put("conditions", [
        Map.put(condition, "value", "PUT"),
        %{"type" => "path", "value" => "/x", "_eid" => "cond-new"}
      ])

    ops = assert_reaches(current, wanted)
    types = Enum.map(ops, & &1["type"])
    assert "set_meta" in types
    assert "remove_label" in types and "set_label" in types
    assert "set_linked_exchange" in types
    assert "replace_condition" in types and "add_condition" in types
  end

  test "a step added at the start of a section, with the id the client chose" do
    current = doc()
    wanted = Map.update!(current, "on_error", &[rewrite("fresh") | &1])

    assert [
             %{
               "type" => "insert_node",
               "list" => "on_error",
               "index" => 0,
               "node" => %{"id" => "fresh"}
             }
           ] = assert_reaches(current, wanted)
  end

  test "a container added whole, with its branch and condition ids" do
    current = doc()

    container = %{
      "id" => "choice-9",
      "type" => "choice",
      "branches" => [
        %{
          "_eid" => "b-new",
          "when" => [%{"type" => "method", "value" => "GET", "_eid" => "cond-x"}],
          "steps" => []
        }
      ]
    }

    wanted = Map.update!(current, "on_error", &(&1 ++ [container]))
    assert [%{"type" => "insert_node"}] = assert_reaches(current, wanted)
  end

  test "a step removed, and a container removed with what it holds" do
    current = doc()
    wanted = current |> Map.put("after", []) |> Map.update!("before", &Enum.drop(&1, 1))
    ops = assert_reaches(current, wanted)
    assert Enum.map(ops, & &1["id"]) |> Enum.sort() == ["guard", "tag"]
  end

  test "a step moved up, and a step moved into a branch" do
    current = doc()
    [tag, pick] = current["before"]
    wanted = Map.put(current, "before", [pick, tag])
    assert [%{"type" => "move_node"}] = assert_reaches(current, wanted)

    [%{"_eid" => b1}] = pick["branches"]

    wanted =
      current
      |> Map.put("before", [pick])
      |> update_node("pick", fn node ->
        update_in(node, ["branches"], fn [branch] ->
          [Map.update!(branch, "steps", &[tag | &1])]
        end)
      end)

    assert [%{"type" => "move_node", "id" => "tag", "list" => list}] =
             assert_reaches(current, wanted)

    assert list == "pick/branches/#{b1}"
  end

  test "a step wrapped in a new container: the container goes in empty, the step moves in" do
    current = doc()
    [tag, pick] = current["before"]

    cache = %{
      "id" => "cache-1",
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{},
      "steps" => [tag]
    }

    wanted = Map.put(current, "before", [cache, pick])

    assert [
             %{"type" => "insert_node", "node" => %{"id" => "cache-1", "steps" => []}},
             %{"type" => "move_node", "id" => "tag"}
           ] = assert_reaches(current, wanted)
  end

  test "a container dropped around a step it held: the step moves out, then it goes" do
    current = doc()
    [%{"steps" => [inner]}] = current["after"]
    wanted = Map.put(current, "after", [inner])

    assert [
             %{"type" => "move_node", "id" => "inner", "list" => "after"},
             %{"type" => "remove_node", "id" => "guard"}
           ] = assert_reaches(current, wanted)
  end

  test "step fields and settings" do
    current = doc()

    wanted =
      update_node(current, "tag", fn node ->
        node
        |> Map.put("description", "Tags it")
        |> Map.put("enabled", false)
        |> Map.put("on_error", "continue")
        |> Map.put("timeout_ms", 2500)
        |> Map.put("settings", %{"rewrites" => []})
      end)

    ops = assert_reaches(current, wanted)
    assert length(Enum.filter(ops, &(&1["type"] == "set_node"))) == 4
    assert Enum.any?(ops, &(&1["type"] == "set_settings"))

    back = update_node(wanted, "tag", &Map.drop(&1, ~w(description enabled on_error timeout_ms)))
    assert length(assert_reaches(wanted, back)) == 4
  end

  test "branches, otherwise and catches" do
    current = doc()

    wanted =
      current
      |> update_node("pick", fn node ->
        node
        |> Map.delete("otherwise")
        |> Map.update!("branches", fn [branch] ->
          [
            branch |> Map.put("id", "first") |> Map.put("when", []),
            %{"_eid" => "b-added", "when" => [], "steps" => []}
          ]
        end)
      end)
      |> update_node("guard", fn node ->
        Map.update!(node, "catches", fn [handler] ->
          [handler |> Map.put("errors", ["timeout", "upstream"]) |> Map.put("then", "propagate")]
        end)
      end)

    ops = assert_reaches(current, wanted)
    types = Enum.map(ops, & &1["type"])

    for type <- ~w(remove_otherwise add_branch set_branch remove_condition set_catch),
        do: assert(type in types)
  end

  test "a rename comes last and a refused one is reported, not sent" do
    current = doc()
    wanted = update_node(current, "tag", &Map.put(&1, "_rename", "tagger"))

    assert [%{"type" => "set_node", "field" => "step_id", "value" => "tagger"}] =
             assert_reaches(current, wanted)

    bad = update_node(current, "tag", &Map.put(&1, "_rename", "Not A Slug"))
    result = Diff.diff(current, bad)
    assert result.ops == []
    assert [{%{"field" => "step_id"}, {:invalid, _}}] = result.refused
  end

  test "a plugin moved where it is not allowed is refused and the rest still applies" do
    current =
      Map.update!(
        doc(),
        "before",
        &(&1 ++ [%{"id" => "cfg", "plugin" => "configuration", "settings" => %{}}])
      )

    [tag, pick, cfg] = current["before"]

    wanted =
      current
      |> Map.put("before", [tag, pick])
      |> Map.put("after", current["after"] ++ [cfg])
      |> Map.put("name", "X")

    result = Diff.diff(current, wanted)
    assert [{%{"type" => "move_node", "id" => "cfg"}, {:invalid, _}}] = result.refused
    assert result.doc["name"] == "X"
  end

  property "any reordering and regrouping of steps across lists is reached" do
    base =
      Map.merge(doc(), %{
        "before" => Enum.map(1..5, &rewrite("r#{&1}")),
        "after" => Enum.map(1..3, &rewrite("s#{&1}")),
        "on_error" => []
      })

    check all(
            order <-
              StreamData.constant(Enum.map(1..5, &"r#{&1}") ++ Enum.map(1..3, &"s#{&1}"))
              |> StreamData.map(&Enum.shuffle/1),
            split1 <- StreamData.integer(0..8),
            split2 <- StreamData.integer(0..8),
            drop <- StreamData.integer(0..8)
          ) do
      [a, b] = Enum.sort([split1, split2])
      ids = List.delete_at(order, drop)
      nodes = Enum.map(ids, &rewrite/1)

      wanted =
        Map.merge(base, %{
          "before" => Enum.slice(nodes, 0, a),
          "after" => Enum.slice(nodes, a, b - a),
          "on_error" => Enum.drop(nodes, b)
        })

      assert_reaches(base, wanted)
    end
  end
end
