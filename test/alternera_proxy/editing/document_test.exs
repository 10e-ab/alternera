defmodule AlterneraProxy.Editing.DocumentTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.Pipelines.Node

  defp rewrite(id, value \\ "1") do
    %{
      "id" => id,
      "plugin" => "rewrite",
      "settings" => %{"rewrites" => [%{"type" => "headers", "set" => %{"x-tag" => value}}]}
    }
  end

  defp stored do
    %{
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
      conditions: [
        %{"type" => "method", "value" => "POST"},
        %{"type" => "path", "operator" => "starts_with", "value" => "/orders"}
      ],
      before: [
        rewrite("tag"),
        %{
          "id" => "pick",
          "type" => "choice",
          "branches" => [
            %{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => [rewrite("get")]},
            %{"id" => "second", "when" => [], "steps" => []}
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
            %{
              "errors" => ["timeout"],
              "when" => [%{"type" => "method", "value" => "PUT"}],
              "steps" => [],
              "then" => "continue"
            }
          ]
        }
      ],
      on_error: []
    }
  end

  defp doc, do: Document.from_stored(stored())

  defp apply!(doc, op) do
    {:ok, doc, _applied} = Document.apply(doc, op)
    doc
  end

  defp eids(doc) do
    choice = Document.find(doc, "pick")
    try_node = Document.find(doc, "guard")

    %{
      match: Enum.map(doc["conditions"], & &1["_eid"]),
      branches: Enum.map(choice["branches"], & &1["_eid"]),
      branch_when:
        Enum.flat_map(choice["branches"], &Enum.map(&1["when"], fn c -> c["_eid"] end)),
      catches: Enum.map(try_node["catches"], & &1["_eid"]),
      catch_when: Enum.flat_map(try_node["catches"], &Enum.map(&1["when"], fn c -> c["_eid"] end))
    }
  end

  describe "from_stored/1 and to_stored/1" do
    test "keeps node ids and mints an editing id for every branch, catch and condition" do
      doc = doc()

      assert Enum.sort(Document.ids(doc)) ==
               Enum.sort(~w(tag pick get other guard inner))

      %{match: match, branches: branches, branch_when: bw, catches: catches, catch_when: cw} =
        eids(doc)

      all = match ++ branches ++ bw ++ catches ++ cw
      assert length(all) == 7
      assert length(Enum.uniq(all)) == 7
      assert Enum.all?(match ++ bw ++ cw, &String.starts_with?(&1, "cond-"))
      assert Enum.all?(branches, &String.starts_with?(&1, "b-"))
      assert Enum.all?(catches, &String.starts_with?(&1, "c-"))
    end

    test "a node without an id gets the id a save would give it" do
      doc =
        Document.from_stored(%{stored() | on_error: [Map.delete(rewrite("x"), "id")]})

      assert [%{"id" => "rewrite-1"}] = doc["on_error"]
    end

    test "round-trips a stored pipeline whose nodes all have ids" do
      original = stored()
      stored = Document.to_stored(Document.from_stored(original))

      for key <- [:name, :host_pattern, :labels, :conditions, :before, :after, :on_error] do
        assert stored[key] == Map.fetch!(original, key), "#{key} differs"
      end
    end

    test "strips editing ids at every depth" do
      stored = Document.to_stored(doc())
      refute inspect(stored) =~ "_eid"
      refute Map.has_key?(stored, :_seq)
    end
  end

  describe "insert_node" do
    test "at the start, the end, and past the end of a section" do
      doc = doc()

      {:ok, doc, applied} =
        Document.apply(doc, %{
          "type" => "insert_node",
          "list" => "on_error",
          "index" => 5,
          "node" => rewrite("late")
        })

      assert applied["index"] == 0

      doc =
        apply!(doc, %{
          "type" => "insert_node",
          "list" => "on_error",
          "index" => 0,
          "node" => rewrite("early")
        })

      doc =
        apply!(doc, %{"type" => "insert_node", "list" => "on_error", "node" => rewrite("last")})

      assert Enum.map(doc["on_error"], & &1["id"]) == ~w(early late last)
    end

    test "into a branch, the otherwise list, a try body and a catch" do
      doc = doc()
      %{branches: [b1, _], catches: [c1]} = eids(doc)

      doc =
        Enum.reduce(
          [
            {"pick/branches/#{b1}", "n1"},
            {"pick/otherwise", "n2"},
            {"guard/steps", "n3"},
            {"guard/catches/#{c1}", "n4"}
          ],
          doc,
          fn {list, id}, doc ->
            apply!(doc, %{
              "type" => "insert_node",
              "list" => list,
              "index" => 0,
              "node" => rewrite(id)
            })
          end
        )

      assert [%{"id" => "n1"} | _] = Document.list(doc, "pick/branches/#{b1}")
      assert [%{"id" => "n2"} | _] = Document.list(doc, "pick/otherwise")
      assert [%{"id" => "n3"} | _] = Document.list(doc, "guard/steps")
      assert [%{"id" => "n4"}] = Document.list(doc, "guard/catches/#{c1}")
    end

    test "fills in a missing id and returns it in the applied operation" do
      node = Map.delete(rewrite("x"), "id")

      {:ok, doc, applied} =
        Document.apply(doc(), %{"type" => "insert_node", "list" => "on_error", "node" => node})

      assert applied["node"]["id"] == "rewrite-1"
      assert [%{"id" => "rewrite-1"}] = doc["on_error"]
    end

    test "mints editing ids inside an inserted container, and replaying the applied op gives the same document" do
      container = %{
        "type" => "choice",
        "branches" => [%{"when" => [%{"type" => "method", "value" => "GET"}], "steps" => []}]
      }

      start = doc()

      {:ok, once, applied} =
        Document.apply(start, %{
          "type" => "insert_node",
          "list" => "on_error",
          "node" => container
        })

      {:ok, replayed, _} = Document.apply(start, applied)

      assert once == replayed

      [
        %{
          "id" => "choice-1",
          "branches" => [%{"_eid" => "b-" <> _, "when" => [%{"_eid" => "cond-" <> _}]}]
        }
      ] = once["on_error"]
    end

    test "refuses an unknown plugin, a plugin outside its section, a taken id and an unknown list" do
      doc = doc()

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "insert_node",
                 "list" => "on_error",
                 "node" => %{"plugin" => "nope", "settings" => %{}}
               })

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "insert_node",
                 "list" => "after",
                 "node" => %{"plugin" => "configuration", "settings" => %{}}
               })

      assert {:error, {:invalid, msg}} =
               Document.apply(doc, %{
                 "type" => "insert_node",
                 "list" => "on_error",
                 "node" => rewrite("tag")
               })

      assert msg =~ "already used"

      assert {:error, :gone} =
               Document.apply(doc, %{
                 "type" => "insert_node",
                 "list" => "nobody/steps",
                 "node" => rewrite("x")
               })
    end
  end

  describe "remove_node and move_node" do
    test "removes a node at any depth; a second removal is gone" do
      doc = apply!(doc(), %{"type" => "remove_node", "id" => "inner"})
      assert Document.find(doc, "inner") == nil
      assert {:error, :gone} = Document.apply(doc, %{"type" => "remove_node", "id" => "inner"})
    end

    test "moves a node across sections and depths, clamping the index" do
      doc =
        apply!(doc(), %{"type" => "move_node", "id" => "get", "list" => "on_error", "index" => 9})

      assert [%{"id" => "get"}] = doc["on_error"]
      %{branches: [b1, _]} = eids(doc)
      assert Document.list(doc, "pick/branches/#{b1}") == []

      doc =
        apply!(doc, %{"type" => "move_node", "id" => "tag", "list" => "guard/steps", "index" => 0})

      assert ["tag", "inner"] == Enum.map(Document.list(doc, "guard/steps"), & &1["id"])
    end

    test "refuses to move a container into itself, or a plugin into a section it is not allowed in" do
      doc = doc()

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "move_node",
                 "id" => "pick",
                 "list" => "pick/otherwise"
               })

      doc =
        apply!(doc, %{
          "type" => "insert_node",
          "list" => "before",
          "node" => %{"id" => "cfg", "plugin" => "configuration", "settings" => %{}}
        })

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{"type" => "move_node", "id" => "cfg", "list" => "after"})

      assert Document.find(doc, "cfg")
    end
  end

  describe "set_node and set_settings" do
    test "sets each node field" do
      doc =
        doc()
        |> apply!(%{
          "type" => "set_node",
          "id" => "tag",
          "field" => "description",
          "value" => "Tags it"
        })
        |> apply!(%{"type" => "set_node", "id" => "tag", "field" => "enabled", "value" => false})
        |> apply!(%{
          "type" => "set_node",
          "id" => "tag",
          "field" => "on_error",
          "value" => "continue"
        })
        |> apply!(%{
          "type" => "set_node",
          "id" => "tag",
          "field" => "timeout_ms",
          "value" => "2500"
        })
        |> apply!(%{
          "type" => "set_node",
          "id" => "tag",
          "field" => "step_id",
          "value" => "tagger"
        })

      node = Document.find(doc, "tagger")

      assert %{
               "description" => "Tags it",
               "enabled" => false,
               "on_error" => "continue",
               "timeout_ms" => 2500
             } =
               node

      doc =
        doc
        |> apply!(%{
          "type" => "set_node",
          "id" => "tagger",
          "field" => "enabled",
          "value" => true
        })
        |> apply!(%{
          "type" => "set_node",
          "id" => "tagger",
          "field" => "on_error",
          "value" => "fail"
        })
        |> apply!(%{
          "type" => "set_node",
          "id" => "tagger",
          "field" => "description",
          "value" => "  "
        })
        |> apply!(%{
          "type" => "set_node",
          "id" => "tagger",
          "field" => "timeout_ms",
          "value" => ""
        })

      node = Document.find(doc, "tagger")
      refute Map.has_key?(node, "enabled")
      refute Map.has_key?(node, "on_error")
      refute Map.has_key?(node, "description")
      refute Map.has_key?(node, "timeout_ms")
    end

    test "refuses a taken or malformed id, an unknown field and a missing node" do
      doc = doc()

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "set_node",
                 "id" => "tag",
                 "field" => "step_id",
                 "value" => "pick"
               })

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "set_node",
                 "id" => "tag",
                 "field" => "step_id",
                 "value" => "Bad Id"
               })

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "set_node",
                 "id" => "tag",
                 "field" => "plugin",
                 "value" => "x"
               })

      assert {:error, :gone} =
               Document.apply(doc, %{
                 "type" => "set_node",
                 "id" => "nobody",
                 "field" => "description",
                 "value" => "x"
               })
    end

    test "settings: last write wins; a container has none" do
      doc =
        doc()
        |> apply!(%{"type" => "set_settings", "id" => "tag", "settings" => %{"rewrites" => []}})
        |> apply!(%{
          "type" => "set_settings",
          "id" => "tag",
          "settings" => %{"rewrites" => [%{"type" => "headers", "remove" => ["x"]}]}
        })

      assert Document.find(doc, "tag")["settings"] == %{
               "rewrites" => [%{"type" => "headers", "remove" => ["x"]}]
             }

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{"type" => "set_settings", "id" => "pick", "settings" => %{}})
    end
  end

  describe "branches, otherwise and catches" do
    test "add, set and remove a branch" do
      {:ok, doc, applied} = Document.apply(doc(), %{"type" => "add_branch", "id" => "pick"})
      eid = applied["branch"]
      assert Document.list(doc, "pick/branches/#{eid}") == []

      doc =
        doc
        |> apply!(%{
          "type" => "set_branch",
          "id" => "pick",
          "branch" => eid,
          "field" => "step_id",
          "value" => "third"
        })
        |> apply!(%{
          "type" => "set_branch",
          "id" => "pick",
          "branch" => eid,
          "field" => "description",
          "value" => "The third"
        })

      assert %{"id" => "third", "description" => "The third"} =
               List.last(Document.find(doc, "pick")["branches"])

      doc = apply!(doc, %{"type" => "remove_branch", "id" => "pick", "branch" => eid})
      assert length(Document.find(doc, "pick")["branches"]) == 2

      assert {:error, :gone} =
               Document.apply(doc, %{"type" => "remove_branch", "id" => "pick", "branch" => eid})

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{"type" => "add_branch", "id" => "guard"})
    end

    test "move a branch among its choice's branches" do
      {:ok, doc, applied} = Document.apply(doc(), %{"type" => "add_branch", "id" => "pick"})
      third = applied["branch"]
      eids = fn doc -> Enum.map(Document.find(doc, "pick")["branches"], & &1["_eid"]) end
      [first, second, ^third] = eids.(doc)

      doc =
        apply!(doc, %{"type" => "move_branch", "id" => "pick", "branch" => third, "index" => 0})

      assert eids.(doc) == [third, first, second]

      # A place past the end is the last.
      doc =
        apply!(doc, %{"type" => "move_branch", "id" => "pick", "branch" => third, "index" => 9})

      assert eids.(doc) == [first, second, third]

      assert {:error, :gone} =
               Document.apply(doc, %{
                 "type" => "move_branch",
                 "id" => "pick",
                 "branch" => "b-nope",
                 "index" => 0
               })

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "move_branch",
                 "id" => "guard",
                 "branch" => first,
                 "index" => 0
               })
    end

    test "add and remove otherwise" do
      doc = apply!(doc(), %{"type" => "remove_otherwise", "id" => "pick"})
      refute Map.has_key?(Document.find(doc, "pick"), "otherwise")
      assert Document.list(doc, "pick/otherwise") == nil
      doc = apply!(doc, %{"type" => "add_otherwise", "id" => "pick"})
      assert Document.list(doc, "pick/otherwise") == []
    end

    test "add, set and remove a catch" do
      {:ok, doc, %{"catch" => eid}} =
        Document.apply(doc(), %{"type" => "add_catch", "id" => "guard"})

      doc =
        doc
        |> apply!(%{
          "type" => "set_catch",
          "id" => "guard",
          "catch" => eid,
          "field" => "errors",
          "value" => "timeout, upstream"
        })
        |> apply!(%{
          "type" => "set_catch",
          "id" => "guard",
          "catch" => eid,
          "field" => "then",
          "value" => "propagate"
        })

      assert %{"errors" => ["timeout", "upstream"], "then" => "propagate"} =
               List.last(Document.find(doc, "guard")["catches"])

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{
                 "type" => "set_catch",
                 "id" => "guard",
                 "catch" => eid,
                 "field" => "then",
                 "value" => "later"
               })

      doc = apply!(doc, %{"type" => "remove_catch", "id" => "guard", "catch" => eid})
      assert length(Document.find(doc, "guard")["catches"]) == 1
    end
  end

  describe "conditions" do
    test "on the match list, a branch and a catch" do
      doc = doc()
      %{branches: [b1, _], catches: [c1]} = eids(doc)

      {:ok, doc, %{"condition" => %{"_eid" => m}}} =
        Document.apply(doc, %{
          "type" => "add_condition",
          "owner" => "match",
          "condition" => %{"type" => "header", "name" => "x"}
        })

      {:ok, doc, %{"condition" => %{"_eid" => b}}} =
        Document.apply(doc, %{
          "type" => "add_condition",
          "owner" => b1,
          "condition" => %{"type" => "method", "value" => "PATCH"}
        })

      {:ok, doc, %{"condition" => %{"_eid" => c}}} =
        Document.apply(doc, %{
          "type" => "add_condition",
          "owner" => c1,
          "condition" => %{"type" => "method", "value" => "DELETE"}
        })

      doc =
        doc
        |> apply!(%{"type" => "set_condition", "id" => m, "field" => "value", "value" => "abc"})
        |> apply!(%{"type" => "set_condition", "id" => b, "field" => "value", "value" => "HEAD"})
        |> apply!(%{
          "type" => "replace_condition",
          "id" => c,
          "condition" => %{"type" => "path", "value" => "/x"}
        })

      assert %{"name" => "x", "value" => "abc"} = List.last(doc["conditions"])
      assert %{"value" => "HEAD"} = List.last(hd(Document.find(doc, "pick")["branches"])["when"])

      assert %{"type" => "path", "value" => "/x", "_eid" => ^c} =
               List.last(hd(Document.find(doc, "guard")["catches"])["when"])

      doc =
        doc
        |> apply!(%{"type" => "remove_condition", "id" => m})
        |> apply!(%{"type" => "remove_condition", "id" => b})
        |> apply!(%{"type" => "remove_condition", "id" => c})

      assert length(doc["conditions"]) == 2
      assert {:error, :gone} = Document.apply(doc, %{"type" => "remove_condition", "id" => b})

      assert {:error, :gone} =
               Document.apply(doc, %{
                 "type" => "add_condition",
                 "owner" => "b-999",
                 "condition" => %{}
               })
    end
  end

  # The access block's fields take a list of strings.
  defp meta_value("access_" <> _ = field), do: ["v-#{field}"]
  defp meta_value(field), do: "v-#{field}"

  describe "metadata, labels and the linked exchange" do
    test "set_meta for every field, last write wins" do
      doc =
        Enum.reduce(Document.meta_fields(), doc(), fn field, doc ->
          apply!(doc, %{"type" => "set_meta", "field" => field, "value" => meta_value(field)})
        end)

      for field <- Document.meta_fields(), do: assert(doc[field] == meta_value(field))

      doc =
        doc
        |> apply!(%{"type" => "set_meta", "field" => "name", "value" => "first"})
        |> apply!(%{"type" => "set_meta", "field" => "name", "value" => "second"})

      assert doc["name"] == "second"

      assert {:error, {:invalid, _}} =
               Document.apply(doc, %{"type" => "set_meta", "field" => "tenant_id", "value" => "x"})
    end

    test "labels and the linked exchange" do
      id = Ecto.UUID.generate()

      doc =
        doc()
        |> apply!(%{"type" => "set_label", "key" => "env", "value" => "prod"})
        |> apply!(%{"type" => "remove_label", "key" => "team"})
        |> apply!(%{"type" => "set_linked_exchange", "exchange_id" => id})

      assert doc["labels"] == %{"env" => "prod"}
      assert doc["source_exchange_id"] == id

      assert apply!(doc, %{"type" => "set_linked_exchange", "exchange_id" => nil})[
               "source_exchange_id"
             ] == nil
    end
  end

  test "refuses an operation without a type, an unknown type and one over the size limit" do
    doc = doc()
    assert {:error, {:invalid, _}} = Document.apply(doc, %{"id" => "tag"})
    assert {:error, {:invalid, _}} = Document.apply(doc, %{"type" => "explode"})

    big = String.duplicate("x", Document.max_op_bytes())

    assert {:error, {:invalid, msg}} =
             Document.apply(doc, %{"type" => "set_meta", "field" => "name", "value" => big})

    assert msg =~ "larger"
  end

  test "lists/1 names every list path" do
    doc = doc()
    %{branches: [b1, b2], catches: [c1]} = eids(doc)

    assert Document.lists(doc) ==
             [
               "before",
               "pick/branches/#{b1}",
               "pick/branches/#{b2}",
               "pick/otherwise",
               "implementation",
               "after",
               "guard/steps",
               "guard/catches/#{c1}",
               "on_error"
             ]
  end

  # ── property ────────────────────────────────────────────────────────────

  defp op_gen(doc) do
    ids = Document.ids(doc)
    lists = Document.lists(doc)

    if ids == [] do
      StreamData.constant(%{
        "type" => "insert_node",
        "list" => "on_error",
        "node" => %{"plugin" => "rewrite", "settings" => %{"rewrites" => []}}
      })
    else
      StreamData.one_of([
        StreamData.bind(StreamData.member_of(lists), fn list ->
          StreamData.map(StreamData.integer(0..5), fn index ->
            %{
              "type" => "insert_node",
              "list" => list,
              "index" => index,
              "node" => %{"plugin" => "rewrite", "settings" => %{"rewrites" => []}}
            }
          end)
        end),
        StreamData.bind(StreamData.member_of(lists), fn list ->
          StreamData.map(StreamData.integer(0..5), fn index ->
            %{
              "type" => "insert_node",
              "list" => list,
              "index" => index,
              "node" => %{"type" => "choice", "branches" => [%{"when" => [], "steps" => []}]}
            }
          end)
        end),
        StreamData.map(StreamData.member_of(ids), &%{"type" => "remove_node", "id" => &1}),
        StreamData.bind(StreamData.member_of(ids), fn id ->
          StreamData.map(
            StreamData.member_of(lists),
            &%{"type" => "move_node", "id" => id, "list" => &1, "index" => 0}
          )
        end),
        StreamData.map(StreamData.member_of(ids), &%{"type" => "add_branch", "id" => &1})
      ])
    end
  end

  property "any sequence of operations keeps node ids unique and editing ids unique" do
    check all(seeds <- StreamData.list_of(StreamData.integer(0..1_000_000), length: 25)) do
      final =
        Enum.reduce(seeds, doc(), fn seed, doc ->
          op = doc |> op_gen() |> Enum.take(seed |> rem(7) |> Kernel.+(1)) |> List.last()

          case Document.apply(doc, op) do
            {:ok, doc, _} -> doc
            {:error, _} -> doc
          end
        end)

      ids = Document.ids(final)
      assert ids == Enum.uniq(ids)

      eids =
        Enum.flat_map(~w(before after on_error), fn name ->
          final[name]
          |> Node.flatten(name)
          |> Enum.flat_map(fn {node, _} ->
            Enum.map(List.wrap(node["branches"]) ++ List.wrap(node["catches"]), & &1["_eid"])
          end)
        end)

      assert eids == Enum.uniq(eids)
      refute inspect(Document.to_stored(final)) =~ "_eid"
    end
  end
end
