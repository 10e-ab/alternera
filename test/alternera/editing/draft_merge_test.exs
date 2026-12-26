defmodule Alternera.Editing.DraftMergeTest do
  @moduledoc """
  `DraftMerge.merge/4` on definitions built in memory: what one side
  changed taken from it, what both changed reported and picked, step ids
  aligned, and no step lost or doubled whatever the two sides did.
  """

  use ExUnit.Case, async: true

  alias Alternera.Editing.DraftMerge
  alias Alternera.Pipelines.Flow
  alias Alternera.Pipelines.Node

  defp step(id, value \\ 1, extra \\ %{}),
    do: Map.merge(%{"id" => id, "plugin" => "rewrite", "settings" => %{"v" => value}}, extra)

  defp try_step(id, steps, catches \\ []),
    do: %{"id" => id, "type" => "try", "steps" => steps, "catches" => catches}

  defp caught(steps, extra \\ %{}),
    do: Map.merge(%{"errors" => ["timeout"], "steps" => steps, "then" => "continue"}, extra)

  defp choice(id, branches, extra \\ %{}),
    do: Map.merge(%{"id" => id, "type" => "choice", "branches" => branches}, extra)

  defp branch(value, steps), do: %{"when" => [path(value)], "steps" => steps}

  defp path(value), do: %{"type" => "path", "operator" => "equals", "pattern" => value}

  defp loop(id, settings, steps \\ nil) do
    node = %{"id" => id, "type" => "for_each", "settings" => settings}
    if steps, do: Map.put(node, "steps", steps), else: node
  end

  defp upstream, do: %{"id" => "upstream", "type" => "upstream"}

  defp pipeline(attrs \\ %{}) do
    Map.merge(
      %{
        "name" => "orders",
        "host_pattern" => "shop.example.com",
        "priority" => 100,
        "enabled" => true,
        "private" => false,
        "conditions" => [path("/orders")],
        "labels" => %{},
        "parameters" => [],
        "context" => [],
        "before" => [],
        "implementation" => [upstream()],
        "after" => [],
        "on_error" => []
      },
      attrs
    )
  end

  defp before(steps), do: pipeline(%{"before" => steps})

  defp ids(result, section \\ "before"),
    do: Enum.map(result.definition[section], & &1["id"])

  defp keys(result), do: Enum.map(result.conflicts, & &1.key)

  describe "without a conflict" do
    test "a side that changed nothing gives the other side" do
      base = before([step("a"), try_step("t", [step("in")], [caught([step("c")])])])

      changed =
        pipeline(%{
          "name" => "orders 2",
          "labels" => %{"team" => "x"},
          "before" => [
            try_step("t", [step("in", 2), step("new")], [caught([]), caught([step("c")])]),
            step("a")
          ]
        })

      assert {:ok, %{definition: kept}} = DraftMerge.merge(base, base, changed)
      assert {:ok, %{definition: ^kept}} = DraftMerge.merge(base, changed, base)
      assert {:ok, %{definition: ^kept}} = DraftMerge.merge(base, changed, changed)
      assert kept["name"] == "orders 2"
      assert kept["before"] == changed["before"]
    end

    test "each side's changes to different steps are both kept" do
      base = before([step("a"), step("b"), step("c")])
      theirs = before([step("a", 2), step("b"), step("c"), step("t")])
      mine = before([step("m"), step("a"), step("b", 3)])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert result.definition["before"] == [step("m"), step("a", 2), step("b", 3), step("t")]
      assert result.notes == []
    end

    test "settings, labels and parameters are taken one by one" do
      parameter = &%{"name" => &1, "type" => &2}

      base =
        pipeline(%{
          "labels" => %{"a" => "1", "b" => "1"},
          "parameters" => [parameter.("p", "string")]
        })

      theirs =
        Map.merge(base, %{
          "priority" => 50,
          "labels" => %{"a" => "2", "b" => "1"},
          "parameters" => [parameter.("p", "integer")]
        })

      mine =
        Map.merge(base, %{
          "name" => "renamed",
          "labels" => %{"a" => "1", "c" => "1"},
          "parameters" => [parameter.("p", "string"), parameter.("q", "string")]
        })

      assert {:ok, %{definition: merged}} = DraftMerge.merge(base, theirs, mine)
      assert merged["priority"] == 50
      assert merged["name"] == "renamed"
      assert merged["labels"] == %{"a" => "2", "c" => "1"}
      assert merged["parameters"] == [parameter.("p", "integer"), parameter.("q", "string")]
    end

    test "a field the draft does not have is one it did not change" do
      base = pipeline(%{"access_groups" => ["staff"]})
      theirs = pipeline(%{"access_groups" => ["staff", "partners"]})

      assert {:ok, %{definition: merged}} = DraftMerge.merge(base, theirs, pipeline())
      assert merged["access_groups"] == ["staff", "partners"]
      assert {:ok, %{definition: merged}} = DraftMerge.merge(base, base, pipeline())
      assert merged["access_groups"] == ["staff"]
    end

    test "a pipeline struct merges as its definition" do
      steps = [step("a")]
      pipeline = struct(Alternera.Pipelines.Pipeline, name: "orders", before: steps)
      mine = %{"name" => "orders", "before" => steps ++ [step("b")]}

      assert {:ok, result} = DraftMerge.merge(pipeline, %{pipeline | priority: 7}, mine)
      assert ids(result) == ["a", "b"]
      assert result.definition["priority"] == 7
    end

    test "a step moved on one side and changed on the other is both" do
      base = before([step("a"), step("b"), try_step("t", [])])
      theirs = before([step("a", 2), step("b"), try_step("t", [])])
      mine = before([step("b"), try_step("t", [step("a")])])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert result.definition["before"] == [step("b"), try_step("t", [step("a", 2)])]
    end

    test "a reorder is kept with what the other side added" do
      base = before([step("a"), step("b"), step("c")])
      theirs = before([step("a"), step("b"), step("new"), step("c")])
      mine = before([step("c"), step("a"), step("b")])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert ids(result) == ["c", "a", "b", "new"]
      assert {:ok, result} = DraftMerge.merge(base, mine, theirs)
      assert ids(result) == ["c", "a", "b", "new"]
    end

    test "a container removed around steps it held leaves them where they went" do
      base = before([try_step("t", [step("a"), step("b")])])
      theirs = before([step("a"), step("b")])
      mine = before([try_step("t", [step("a", 2), step("b")])])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert result.definition["before"] == [step("a", 2), step("b")]
    end

    test "steps added at the same place keep the pipeline's first, with a note" do
      base = before([step("a")])
      theirs = before([step("a"), step("t1"), step("t2")])
      mine = before([step("a"), step("m1"), step("m2")])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert ids(result) == ["a", "t1", "t2", "m1", "m2"]

      assert result.notes == [
               %{kind: :same_place, list: "before", theirs: ["t1", "t2"], mine: ["m1", "m2"]}
             ]
    end

    test "a step one side removed and the other began to read is noted" do
      reader = step("r", "${steps.a.body}")
      base = before([step("a"), step("b")])

      assert {:ok, result} =
               DraftMerge.merge(base, before([step("b")]), before([step("a"), step("b"), reader]))

      assert [%{kind: :missing_step, step: "a", readers: ["r"]}] = result.notes
    end
  end

  describe "a step both changed" do
    setup do
      base = before([step("a", 1, %{"description" => "old"})])
      theirs = before([step("a", 2, %{"description" => "old"})])
      %{base: base, theirs: theirs}
    end

    test "is a conflict that shows all three, the draft's until picked", context do
      mine = before([step("a", 3, %{"description" => "old"})])

      assert {:conflicts, result} = DraftMerge.merge(context.base, context.theirs, mine)
      assert [conflict] = result.conflicts

      assert %{
               key: "step:a",
               kind: :step,
               name: "a",
               pick: nil,
               choices: [:mine, :theirs],
               fields: [%{field: "settings.v", base: 1, theirs: 2, mine: 3, clash: true}]
             } = conflict

      assert conflict.theirs == step("a", 2, %{"description" => "old"})
      assert result.definition["before"] == mine["before"]

      for {pick, version} <- [mine: mine, theirs: context.theirs] do
        assert {:ok, picked} =
                 DraftMerge.merge(context.base, context.theirs, mine, %{"step:a" => pick})

        assert picked.definition["before"] == version["before"]
        assert [%{pick: ^pick}] = picked.conflicts
      end
    end

    test "can be both when they changed different fields", context do
      mine = before([step("a", 1, %{"timeout_ms" => 5})])

      assert {:conflicts, result} = DraftMerge.merge(context.base, context.theirs, mine)
      assert [%{choices: [:mine, :theirs, :both]}] = result.conflicts

      assert {:ok, result} =
               DraftMerge.merge(context.base, context.theirs, mine, %{"step:a" => :both})

      assert result.definition["before"] == [step("a", 2, %{"timeout_ms" => 5})]
    end

    test "a pick it does not take, or for nothing, decides nothing", context do
      mine = before([step("a", 3, %{"description" => "old"})])
      picks = %{"step:a" => :both, "step:gone" => :mine}

      assert {:conflicts, result} = DraftMerge.merge(context.base, context.theirs, mine, picks)
      assert [%{pick: nil}] = result.conflicts
      assert result.unused == ["step:gone"]
    end
  end

  describe "other conflicts" do
    test "a setting, a label and the match both changed" do
      base = pipeline(%{"labels" => %{"a" => "1"}})

      side = fn value ->
        pipeline(%{
          "name" => value,
          "labels" => %{"a" => value},
          "conditions" => [path("/" <> value)]
        })
      end

      assert {:conflicts, result} = DraftMerge.merge(base, side.("t"), side.("m"))
      assert Enum.sort(keys(result)) == ["label:a", "match", "setting:name"]
      picks = Map.new(keys(result), &{&1, :theirs})

      assert {:ok, result} = DraftMerge.merge(base, side.("t"), side.("m"), picks)
      assert result.definition["name"] == "t"
      assert result.definition["conditions"] == [path("/t")]
      assert result.definition["labels"] == %{"a" => "t"}
    end

    test "a step removed on one side and changed on the other" do
      base = before([step("a"), step("b")])
      removed = before([step("b")])
      changed = before([step("a", 2), step("b")])

      for {theirs, mine, by, keep} <- [
            {removed, changed, :theirs, :mine},
            {changed, removed, :mine, :theirs}
          ] do
        assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
        assert [%{key: "removed:a", removed_by: ^by, inside: ["a"]}] = result.conflicts
        assert result.definition["before"] == mine["before"]

        assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"removed:a" => keep})
        assert ids(result) == ["a", "b"]
        assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"removed:a" => by})
        assert ids(result) == ["b"]
      end
    end

    test "a container removed with steps the draft put in it is one conflict" do
      base = before([step("x"), try_step("t", [step("a"), step("b")])])
      theirs = before([step("x")])
      mine = before([try_step("t", [step("a", 2), step("x"), step("b"), step("new")])])

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "removed:t", inside: ["a", "x", "new"]}] = result.conflicts
      assert result.definition["before"] == mine["before"]

      # The step the pipeline still has stays, where the pipeline has it.
      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"removed:t" => :theirs})
      assert ids(result) == ["x"]
    end

    test "a step moved to two lists" do
      base = before([step("a"), try_step("t", []), try_step("u", [])])
      theirs = before([try_step("t", [step("a")]), try_step("u", [])])
      mine = before([try_step("t", []), try_step("u", [step("a")])])

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)

      assert [%{key: "moved:a", base: "before", theirs: "t/steps", mine: "u/steps"}] =
               result.conflicts

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"moved:a" => :theirs})
      assert result.definition["before"] == theirs["before"]
    end

    test "two containers moved into each other" do
      base = before([try_step("t", [step("a")]), try_step("u", [step("b")])])
      theirs = before([try_step("u", [step("b"), try_step("t", [step("a")])])])
      mine = before([try_step("t", [step("a"), try_step("u", [step("b")])])])

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "moved:t"}] = result.conflicts
      assert result.definition["before"] == mine["before"]

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"moved:t" => :theirs})
      assert result.definition["before"] == theirs["before"]
    end

    test "one list put in two orders" do
      base = before([step("a"), step("b"), step("c")])
      theirs = before([step("b"), step("a"), step("c")])
      mine = before([step("a"), step("c"), step("b")])

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "order:before", theirs: ["b", "a", "c"]}] = result.conflicts
      assert ids(result) == ["a", "c", "b"]
      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"order:before" => :theirs})
      assert ids(result) == ["b", "a", "c"]
    end

    test "an upstream on one side and steps of its own on the other" do
      base = pipeline()
      theirs = pipeline(%{"implementation" => [%{"id" => "continue", "type" => "continue"}]})
      mine = pipeline(%{"implementation" => [step("answer")]})

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert keys(result) == ["implementation"]
      assert result.definition["implementation"] == mine["implementation"]

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"implementation" => :theirs})
      assert result.definition["implementation"] == theirs["implementation"]
    end
  end

  describe "branches and catches" do
    test "are matched by what they hold, not by their number" do
      base = before([choice("c", [branch("/a", [step("a")]), branch("/b", [step("b")])])])

      theirs =
        before([
          choice("c", [
            branch("/new", [step("n")]),
            branch("/a", [step("a")]),
            branch("/b", [step("b", 2)])
          ])
        ])

      mine =
        before([
          choice("c", [branch("/a2", [step("a")]), branch("/b", [step("b"), step("m")])])
        ])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)

      assert [%{"branches" => branches}] = result.definition["before"]

      assert branches == [
               branch("/new", [step("n")]),
               branch("/a2", [step("a")]),
               branch("/b", [step("b", 2), step("m")])
             ]
    end

    test "a branch whose conditions both changed is a conflict of the branch" do
      at = fn value -> before([choice("c", [branch(value, [step("a")])])]) end

      assert {:conflicts, result} = DraftMerge.merge(at.("/a"), at.("/t"), at.("/m"))
      assert [%{key: "step:c/branch:0", fields: [%{field: "when"}]}] = result.conflicts
    end

    test "an Otherwise removed on one side and added to on the other" do
      with_otherwise = fn steps -> before([choice("c", [], %{"otherwise" => steps})]) end
      base = with_otherwise.([step("a")])
      theirs = before([choice("c", [])])
      mine = with_otherwise.([step("a"), step("m")])

      assert {:ok, result} = DraftMerge.merge(base, theirs, base)
      assert result.definition["before"] == theirs["before"]

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert keys(result) == ["removed:c/otherwise"]
      assert result.definition["before"] == mine["before"]
    end

    test "a catch each side added is kept from both" do
      base = before([try_step("t", [step("a")])])
      theirs = before([try_step("t", [step("a")], [caught([step("x")])])])

      mine =
        before([try_step("t", [step("a")], [caught([step("y")], %{"errors" => ["connect"]})])])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)

      assert [%{"catches" => [%{"steps" => [x]}, %{"steps" => [y]}]}] =
               result.definition["before"]

      assert {x["id"], y["id"]} == {"x", "y"}
    end
  end

  describe "a loop" do
    test "that calls a pipeline on one side and holds steps on the other is one conflict" do
      base = before([loop("l", %{"items" => "a"}, [step("a")])])
      theirs = before([loop("l", %{"items" => "a", "pipeline_id" => "other"})])
      mine = before([loop("l", %{"items" => "a"}, [step("a", 2)])])

      assert {:ok, result} = DraftMerge.merge(base, theirs, base)
      assert result.definition["before"] == theirs["before"]

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "step:l", inside: ["a"]}] = result.conflicts
      assert result.definition["before"] == mine["before"]

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"step:l" => :theirs})
      assert result.definition["before"] == theirs["before"]
    end
  end

  describe "step ids" do
    test "two different steps under one given id are both kept, the draft's renumbered" do
      base = before([step("rewrite-1")])
      theirs = before([step("rewrite-1"), step("rewrite-2", "theirs")])

      mine =
        before([
          step("rewrite-1"),
          step("rewrite-2", "mine"),
          step("rewrite-3", "${steps.rewrite-2.body}")
        ])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert result.renumbered == %{"rewrite-2" => "rewrite-4"}
      assert ids(result) == ["rewrite-1", "rewrite-2", "rewrite-4", "rewrite-3"]

      assert Enum.map(result.definition["before"], & &1["settings"]["v"]) ==
               [1, "theirs", "mine", "${steps.rewrite-4.body}"]
    end

    test "the same step added on both sides is one" do
      base = before([])
      both = before([step("rewrite-1"), try_step("try-1", [step("rewrite-2")])])

      assert {:ok, result} = DraftMerge.merge(base, both, both)
      assert result.definition["before"] == both["before"]
      assert result.renumbered == %{}
    end

    test "an id somebody chose, given to two steps, is a conflict" do
      base = before([])
      theirs = before([step("check-stock", 1)])
      mine = before([step("check-stock", 2)])

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "step:check-stock", base: nil}] = result.conflicts
    end

    test "ids that differ in case alone do not meet" do
      base = before([])

      assert {:ok, result} =
               DraftMerge.merge(base, before([step("Auth")]), before([step("auth", 2)]))

      assert ids(result) == ["Auth", "auth-1"]
    end

    test "a rename on one side is followed by the other's changes and reads" do
      base = before([step("a"), step("b")])
      theirs = before([step("a", 2), step("b", "${steps.a.body}")])
      mine = before([step("fetch-order"), step("b")])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)

      assert result.definition["before"] == [
               step("fetch-order", 2),
               step("b", "${steps.fetch-order.body}")
             ]
    end

    test "a container renamed with a step in it" do
      base = before([try_step("t", [step("a")])])
      theirs = before([try_step("t", [step("a", 2)])])
      mine = before([try_step("guarded", [step("fetch")])])

      assert {:ok, result} = DraftMerge.merge(base, theirs, mine)
      assert result.definition["before"] == [try_step("guarded", [step("fetch", 2)])]
    end

    test "a step renamed on both sides takes the picked id" do
      base = before([step("a")])
      {theirs, mine} = {before([step("t")]), before([step("m")])}

      assert {:conflicts, result} = DraftMerge.merge(base, theirs, mine)
      assert [%{key: "renamed:a", kind: :renamed}] = result.conflicts
      assert ids(result) == ["m"]
      assert {:ok, result} = DraftMerge.merge(base, theirs, mine, %{"renamed:a" => :theirs})
      assert ids(result) == ["t"]
    end

    test "a version that uses an id twice is refused" do
      twice = before([step("a"), try_step("t", [step("a", 2)])])

      assert {:error, {:duplicate_ids, :mine, ["a"]}} =
               DraftMerge.merge(pipeline(), pipeline(), twice)
    end
  end

  # Two copies of one random pipeline edited at random. The seeds are fixed,
  # so a failure names a case that can be run again; `DRAFT_MERGE_SEEDS`
  # runs more of them.
  describe "random edits" do
    test "lose no step, double none, and every pick settles its conflict" do
      for seed <- seeds() do
        :rand.seed(:exsss, {seed, 61, 7})
        base = before(random_steps(3, "b"))
        theirs = edit(base, "t")
        mine = edit(base, "m")

        assert {:ok, %{definition: only_mine}} = DraftMerge.merge(base, base, mine)
        assert only_mine["before"] == mine["before"], "seed #{seed}: the draft alone"
        assert {:ok, %{definition: only_theirs}} = DraftMerge.merge(base, theirs, base)
        assert only_theirs["before"] == theirs["before"], "seed #{seed}: the pipeline alone"

        {_status, result} = DraftMerge.merge(base, theirs, mine)
        check(result, base, theirs, mine, seed)
        settle(base, theirs, mine, %{}, seed, 40)
      end
    end

    test "with the ids the editor gives lose none of the draft's steps" do
      for seed <- seeds() do
        :rand.seed(:exsss, {seed, 11, 3})
        base = before(random_steps(2, :minted))
        # Both sides count on from the same number, so their ids meet.
        Process.put(:minted, 1_000)
        theirs = edit(base, :minted)
        Process.put(:minted, 1_000)
        mine = edit(base, :minted)
        Process.delete(:minted)

        {_status, result} = DraftMerge.merge(base, theirs, mine)
        ids = all_ids(result.definition)
        assert ids == Enum.uniq(ids), "seed #{seed}: a step twice"

        removed = values(base) -- values(theirs)
        assert (values(mine) -- removed) -- values(result.definition) == [], "seed #{seed}"
        settle(base, theirs, mine, %{}, seed, 40)
      end
    end
  end

  defp seeds, do: 1..String.to_integer(System.get_env("DRAFT_MERGE_SEEDS", "100"))

  # Every random step has a value of its own, whatever its id.
  defp values(definition) do
    for name <- Flow.names(),
        %{"settings" => %{"v" => value}} <- Node.steps_in(definition[name] || []),
        do: value
  end

  # Picks at random until no conflict is open.
  defp settle(_base, _theirs, _mine, _picks, seed, 0), do: flunk("seed #{seed}: never settles")

  defp settle(base, theirs, mine, picks, seed, left) do
    case DraftMerge.merge(base, theirs, mine, picks) do
      {:ok, result} ->
        ids = all_ids(result.definition)
        assert ids == Enum.uniq(ids), "seed #{seed}: a step twice, with #{inspect(picks)}"

        kept = Enum.filter(values(base), &(&1 in values(theirs) and &1 in values(mine)))

        assert kept -- values(result.definition) == [],
               "seed #{seed}: a step both have is lost, with #{inspect(picks)}"

      {:conflicts, result} ->
        open = Enum.find(result.conflicts, &is_nil(&1.pick))
        picks = Map.put(picks, open.key, Enum.random(open.choices))
        settle(base, theirs, mine, picks, seed, left - 1)
    end
  end

  # Every step is there once, unless a side that had it removed it.
  defp check(result, base, theirs, mine, seed) do
    ids = all_ids(result.definition)
    assert ids == Enum.uniq(ids), "seed #{seed}: a step twice"
    [base, theirs, mine] = Enum.map([base, theirs, mine], &all_ids/1)

    # What the pipeline put in a container the draft removed waits for a pick.
    waiting = Enum.flat_map(result.conflicts, & &1.inside)

    assert ((theirs -- base) -- ids) -- waiting == [],
           "seed #{seed}: a step the pipeline added is lost"

    assert (mine -- base) -- ids == [], "seed #{seed}: a step the draft added is lost"
    both = Enum.filter(base, &(&1 in theirs and &1 in mine))
    assert both -- ids == [], "seed #{seed}: a step both have is lost"
    assert ids -- (theirs ++ mine) == [], "seed #{seed}: a step neither has"

    removed =
      Enum.filter(base, &((&1 in ids and &1 not in theirs) or (&1 in ids and &1 not in mine)))

    if removed != [],
      do: assert(result.conflicts != [], "seed #{seed}: #{inspect(removed)} came back")
  end

  defp all_ids(definition), do: Enum.flat_map(Flow.names(), &Node.ids(definition[&1] || []))

  # Ids that count up are the editor's own (`rewrite-1`); these are not, so
  # a step here is the same step wherever it is met.
  defp random_steps(depth, prefix) do
    for _ <- 1..:rand.uniform(3), do: random_node(depth, prefix)
  end

  defp random_node(depth, prefix) do
    number = :erlang.unique_integer([:positive])
    kind = if(depth > 0, do: :rand.uniform(6), else: 1)
    id = if prefix == :minted, do: minted_id(kind), else: "#{prefix}#{number}x"

    case kind do
      5 ->
        try_step(id, random_steps(depth - 1, prefix), [caught(random_steps(depth - 1, prefix))])

      6 ->
        branches = for n <- 1..2, do: branch("/#{id}/#{n}", random_steps(depth - 1, prefix))
        choice(id, branches, %{"otherwise" => random_steps(depth - 1, prefix)})

      _step ->
        step(id, number)
    end
  end

  # `rewrite-<n>`, `n` counted on from the same number for both sides.
  defp minted_id(kind) do
    number = Process.get(:minted, 1)
    Process.put(:minted, number + 1)
    "#{%{5 => "try", 6 => "choice"}[kind] || "rewrite"}-#{number}"
  end

  defp edit(pipeline, prefix) do
    Enum.reduce(1..:rand.uniform(4), pipeline, fn _n, pipeline ->
      ids = Node.ids(pipeline["before"])
      id = if ids != [], do: Enum.random(ids)

      case {:rand.uniform(5), id} do
        {_any, nil} -> insert(pipeline, random_node(1, prefix))
        {1, id} -> elem(pop(pipeline, id), 1)
        {2, id} -> change(pipeline, id, prefix)
        {3, _id} -> insert(pipeline, random_node(1, prefix))
        {_move, id} -> move(pipeline, id)
      end
    end)
  end

  defp move(pipeline, id) do
    {node, rest} = pop(pipeline, id)
    insert(rest, node)
  end

  defp change(pipeline, id, prefix) do
    Map.update!(pipeline, "before", fn nodes ->
      Node.map_tree(nodes, "before", fn node, _path ->
        if node["id"] == id,
          do: Map.put(node, "description", "#{prefix}#{:rand.uniform(9)}"),
          else: node
      end)
    end)
  end

  defp pop(pipeline, id) do
    node =
      pipeline["before"]
      |> Node.flatten("before")
      |> Enum.find_value(fn {node, _path} -> if node["id"] == id, do: node end)

    {node, in_lists(pipeline, fn list, _at -> Enum.reject(list, &(&1["id"] == id)) end)}
  end

  defp insert(pipeline, node) do
    {_pipeline, lists} = count_lists(pipeline)
    chosen = :rand.uniform(lists) - 1

    in_lists(pipeline, fn list, at ->
      if at == chosen,
        do: List.insert_at(list, :rand.uniform(length(list) + 1) - 1, node),
        else: list
    end)
  end

  defp count_lists(pipeline) do
    counter = :counters.new(1, [])

    in_lists(pipeline, fn list, _at ->
      :counters.add(counter, 1, 1)
      list
    end)

    {pipeline, :counters.get(counter, 1)}
  end

  # Every list of steps, outermost first, with its number.
  defp in_lists(pipeline, fun) do
    {nodes, _count} = in_list(pipeline["before"], 0, fun)
    Map.put(pipeline, "before", nodes)
  end

  defp in_list(list, at, fun) do
    list
    |> fun.(at)
    |> Enum.map_reduce(at + 1, fn node, at ->
      Enum.reduce(["steps", "otherwise", "branches", "catches"], {node, at}, fn
        key, {node, at} when is_map_key(node, key) and key in ["steps", "otherwise"] ->
          {steps, at} = in_list(node[key], at, fun)
          {Map.put(node, key, steps), at}

        key, {node, at} when is_map_key(node, key) ->
          {lanes, at} =
            Enum.map_reduce(node[key], at, fn lane, at ->
              {steps, at} = in_list(lane["steps"], at, fun)
              {Map.put(lane, "steps", steps), at}
            end)

          {Map.put(node, key, lanes), at}

        _key, acc ->
          acc
      end)
    end)
  end
end
