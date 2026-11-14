defmodule AlterneraProxyWeb.PipelinesLive.EditorTreeForEachTest do
  @moduledoc """
  A For each that holds its own steps in the editor's tree: it stays a
  step, its steps are the list `<key>/each`, and the tree gives them back
  whole through `to_stored/2` and `to_document/2`, the way a save and a
  session sync do.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Editing.Document
  alias AlterneraProxy.ExportImport.PipelineText
  alias AlterneraProxyWeb.PipelinesLive.EditorTree

  @keep &__MODULE__.keep/2
  def keep(_plugin, settings), do: settings

  defp step(id), do: %{"id" => id, "plugin" => "return", "settings" => %{"value" => id}}

  defp cache(id, steps) do
    %{
      "id" => id,
      "type" => "around",
      "plugin" => "response_cache",
      "settings" => %{"key" => "${path}"},
      "steps" => steps
    }
  end

  defp loop(steps, settings \\ %{}) do
    %{
      "id" => "loop",
      "type" => "for_each",
      "settings" =>
        Map.merge(
          %{
            "each" => %{"in" => "vars", "name" => "list"},
            "inputs" => [%{"name" => "region", "from" => %{"in" => "vars", "name" => "region"}}],
            "targets" => []
          },
          settings
        ),
      "steps" => steps
    }
  end

  defp pipeline(node) do
    %{
      before: [node],
      implementation: [%{"id" => "up", "type" => "upstream"}],
      after: [],
      on_error: [],
      name: "Loop",
      host_pattern: "api.example.com",
      priority: 100,
      enabled: true,
      conditions: []
    }
  end

  defp sections(node), do: EditorTree.from_pipeline(pipeline(node))

  test "the loop is a step whose steps are a list of the tree" do
    tree = sections(loop([step("a"), step("b")]))
    [node] = tree["before"]

    assert node.kind == :step
    assert EditorTree.inline_loop?(node)
    assert [{key, [%{step_id: "a"}, %{step_id: "b"}]}] = EditorTree.child_lists(node)
    assert key == node.key <> "/each"
    assert key in EditorTree.list_keys(tree)
  end

  test "to_stored gives the steps back unchanged, nested in a container too" do
    inner = loop([step("a"), cache("c", [step("b")])])
    stored = EditorTree.to_stored(sections(inner), @keep)

    assert [%{"steps" => [%{"id" => "a"}, %{"id" => "c", "steps" => [%{"id" => "b"}]}]} = saved] =
             stored["before"] || stored[:before]

    assert saved["type"] == "for_each"
    refute Map.has_key?(saved["settings"], "inline")
    assert saved["settings"]["inputs"] == inner["settings"]["inputs"]
  end

  test "to_document and from_document keep the steps and their keys" do
    tree = sections(loop([step("a")]))
    [node] = tree["before"]
    [{_key, [inner]}] = EditorTree.child_lists(node)

    document = Map.merge(pipeline(loop([])), EditorTree.to_document(tree, @keep) |> atomize())
    again = EditorTree.from_document(document, tree)

    assert [same] = again["before"]
    assert same.key == node.key
    assert [{_key, [%{key: key, step_id: "a"}]}] = EditorTree.child_lists(same)
    assert key == inner.key
  end

  defp atomize(sections) do
    Map.new(sections, fn {key, value} -> {to_existing(key), value} end)
  end

  defp to_existing(key) when is_binary(key), do: String.to_existing_atom(key)
  defp to_existing(key), do: key

  test "steps a step parks stay in the document but do not save" do
    tree = sections(loop([step("a")]))
    [node] = tree["before"]

    parked =
      EditorTree.update_node(tree, node.key, fn step ->
        %{step | settings: step.settings |> Map.delete("inline") |> Map.put("pipeline_id", "p")}
      end)

    assert EditorTree.child_lists(hd(parked["before"])) == []

    stored = EditorTree.to_stored(parked, @keep)
    refute Map.has_key?(hd(stored["before"] || stored[:before]), "steps")

    document = EditorTree.to_document(parked, @keep)

    assert %{"parked_steps" => [%{"id" => "a"}]} =
             parked_loop = hd(document["before"] || document[:before])

    refute Map.has_key?(parked_loop, "steps")

    back =
      EditorTree.update_node(parked, node.key, fn step ->
        %{step | settings: Map.put(step.settings, "inline", true)}
      end)

    assert [{_key, [%{step_id: "a"}]}] = EditorTree.child_lists(hd(back["before"]))
  end

  test "a step inside sees the steps before it in the loop, not those outside" do
    tree =
      EditorTree.from_pipeline(%{
        pipeline(loop([step("a"), step("b")]))
        | before: [step("first"), loop([step("a"), step("b")])]
      })

    [_first, node] = tree["before"]
    [{_key, [a, b]}] = EditorTree.child_lists(node)

    assert ["a"] = tree |> EditorTree.steps_before(b.key) |> Enum.map(& &1.step_id)
    assert [] == EditorTree.steps_before(tree, a.key)
    assert "first" in (tree |> EditorTree.steps_before(node.key) |> Enum.map(& &1.step_id))
  end

  test "the loop's side: a request-side body inside Before, a response one after" do
    loop = %{plugin: "for_each"}
    assert EditorTree.scope_side(loop, "request") == "request"
    assert EditorTree.scope_side(loop, "response") == "response"
    assert EditorTree.scope_side(loop, "on_error") == "response"
  end

  test "an Async's steps run on the request wherever it stands, and a scope inside keeps that" do
    for side <- ~w(request response on_error answer) do
      assert EditorTree.scope_side(%{plugin: "async"}, side) == "request"
    end

    assert EditorTree.path_side("after/0/async/1", "response") == "request"
    assert EditorTree.path_side("after/0/each/1", "response") == "response"
    assert EditorTree.path_side("after/0/async/1/each/0", "response") == "request"
    assert EditorTree.path_side("after/0/each/1/async/0/branch:0/0", "response") == "request"
    assert EditorTree.path_side("after/0", "response") == "response"
  end

  describe "Pipeline Text" do
    defp stored_loop(steps) do
      %AlterneraProxy.Pipelines.Pipeline{
        name: "Loop",
        host_pattern: "api.example.com",
        priority: 100,
        enabled: true,
        conditions: [],
        labels: %{},
        before: [loop(steps)],
        implementation: [%{"id" => "up", "type" => "upstream"}],
        after: [],
        on_error: []
      }
    end

    test "render and parse keep the steps, nested ones too" do
      source = stored_loop([step("a"), cache("c", [step("b")])])
      text = PipelineText.render(source)

      assert {:ok, parsed} = PipelineText.parse(text)
      assert [saved] = parsed["before"]
      assert saved["type"] == "for_each"
      refute Map.has_key?(saved["settings"], "inline")
      assert [%{"id" => "a"}, %{"id" => "c", "steps" => [%{"id" => "b"}]}] = saved["steps"]
    end

    test "steps that are not a list are refused rather than dropped" do
      text =
        stored_loop([step("a")])
        |> PipelineText.render()
        |> String.replace(~r/^(\s*)steps:\n(?:\1  .*\n)+/m, "\\1steps: none\n", global: false)

      assert {:error, [%{message: message} | _rest]} = PipelineText.parse(text)
      assert message =~ "steps must be a list"
    end
  end

  test "the document walks the tree's output like any stored pipeline" do
    tree = sections(loop([step("a")]))

    document =
      Document.from_stored(
        Map.merge(pipeline(loop([])), EditorTree.to_stored(tree, @keep) |> atomize())
      )

    assert ["a"] = document |> Document.list("loop/steps") |> Enum.map(& &1["id"])
  end
end
