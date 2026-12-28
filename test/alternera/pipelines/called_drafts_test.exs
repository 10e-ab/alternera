defmodule Alternera.Pipelines.CalledDraftsTest do
  @moduledoc """
  `CalledDrafts.reachable/3`: the drafts a caller reaches through its
  calls, at any depth, through drafts and saved pipelines alike, by id or
  by name, once each, never its own.
  """
  use ExUnit.Case, async: true

  alias Alternera.Pipelines.CalledDrafts

  defp pipeline(id, steps), do: %{id: id, name: "name-" <> id, before: steps}
  defp call(target), do: %{"plugin" => "call", "settings" => %{"pipeline_id" => target}}

  defp lua(target),
    do: %{
      "plugin" => "script",
      "settings" => %{"source" => "return pipeline.call(\"" <> target <> "\", nil)"}
    }

  test "no drafts, nothing reached" do
    assert CalledDrafts.reachable(pipeline("a", [call("b")]), %{}, []) == []
  end

  test "a direct call reaches the callee's draft, a call elsewhere does not" do
    a = pipeline("a", [call("b")])
    drafts = %{"b" => pipeline("b", []), "c" => pipeline("c", [])}
    assert CalledDrafts.reachable(a, drafts, []) == ["b"]
  end

  test "nested calls through a draft and through a saved pipeline" do
    a = pipeline("a", [call("b")])
    saved = [pipeline("b", [call("c")]), pipeline("c", [])]

    # B open: its draft's calls are followed (it calls D now, not C).
    drafts = %{
      "b" => pipeline("b", [call("d")]),
      "c" => pipeline("c", []),
      "d" => pipeline("d", [])
    }

    assert CalledDrafts.reachable(a, drafts, saved) == ["b", "d"]

    # B not open: the saved B's call reaches C's draft.
    assert CalledDrafts.reachable(a, %{"c" => pipeline("c", [])}, saved) == ["c"]
  end

  test "by name, from a script's literal call, once each, never the caller's own" do
    a = pipeline("a", [lua("name-b"), call("b"), call("a")])
    drafts = %{"a" => pipeline("a", []), "b" => pipeline("b", [call("a")])}
    assert CalledDrafts.reachable(a, drafts, []) == ["b"]
  end

  describe "main_flows/3" do
    defp private(id, steps), do: Map.put(pipeline(id, steps), :private, true)
    defp ids(pipelines), do: Enum.map(pipelines, & &1.id)

    test "the pipelines a request reaches, at any depth, through private ones" do
      saved = [
        pipeline("main", [call("line")]),
        pipeline("other", [lua("name-line")]),
        pipeline("apart", []),
        private("line", [lua("name-package")]),
        private("package", [])
      ]

      assert saved |> then(&CalledDrafts.main_flows("package", %{}, &1)) |> ids() == [
               "main",
               "other"
             ]

      assert CalledDrafts.main_flows("apart", %{}, saved) == []
    end

    test "a pipeline with a draft calls what the draft calls, and is what the draft is" do
      saved = [pipeline("main", [call("a")]), pipeline("second", []), private("a", [])]

      drafts = %{
        "main" => pipeline("main", []),
        "second" => pipeline("second", [call("a")]),
        "third" => private("third", [call("a")])
      }

      assert "a" |> CalledDrafts.main_flows(drafts, saved) |> ids() == ["second"]
    end

    test "pipelines that call each other in a circle end the search" do
      saved = [
        private("a", [call("b"), call("a")]),
        private("b", [call("a")]),
        pipeline("main", [call("b")])
      ]

      assert "a" |> CalledDrafts.main_flows(%{}, saved) |> ids() == ["main"]
      assert "main" |> CalledDrafts.main_flows(%{}, saved) == []
    end
  end
end
