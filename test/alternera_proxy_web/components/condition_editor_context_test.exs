defmodule AlterneraProxyWeb.Components.ConditionEditorContextTest do
  @moduledoc """
  The `context` condition of a branch or catch (`ConditionEditor`, spec
  063): offered on every side, never for the match; a name, an optional
  path, the variable operators, and no value for `exists` / `not_empty`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.ConditionEditor

  defp render_rows(condition) do
    render_component(&ConditionEditor.rows/1,
      conditions: %{"k1" => condition},
      target: nil,
      steps_before: []
    )
    |> LazyHTML.from_fragment()
  end

  defp values(doc, selector),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.attribute(&1, "value"))
      |> List.flatten()

  test "offered for a branch or catch on every side, not for the match" do
    for side <- ~w(request answer response on_error) do
      assert {"Context", "context"} in ConditionEditor.node_types(side), side
    end

    refute Enum.any?(ConditionEditor.match_types(), &(elem(&1, 1) == "context"))
    assert ConditionEditor.type_label("context") == "Context"
  end

  test "a new one has a name, a path, the variable operators and a value" do
    condition = ConditionEditor.default_condition("context", nil)

    assert condition == %{
             "type" => "context",
             "name" => "",
             "operator" => "equals",
             "value" => ""
           }

    doc =
      render_rows(%{
        "type" => "context",
        "name" => "request_id",
        "path" => "a",
        "operator" => "equals",
        "value" => "x"
      })

    assert values(doc, "#pipeline-condition-k1-name") == ["request_id"]
    assert values(doc, "#pipeline-condition-k1-path") == ["a"]
    assert values(doc, "#pipeline-condition-k1-value") == ["x"]

    assert values(doc, "#pipeline-condition-k1-operator option") ==
             ~w(equals not_equals exists not_empty contains regex)
  end

  test "exists hides the value" do
    doc = render_rows(%{"type" => "context", "name" => "request_id", "operator" => "exists"})
    assert Enum.empty?(LazyHTML.query(doc, "#pipeline-condition-k1-value"))
  end
end
