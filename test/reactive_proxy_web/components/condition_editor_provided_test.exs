defmodule ReactiveProxyWeb.Components.ConditionEditorProvidedTest do
  @moduledoc """
  The `provided` condition of a branch or catch (`ConditionEditor`, spec
  059 FR-021): offered where the response is (After, around the pivot, On
  error), never in Before, among the own Implementation steps or for the
  match; a name, an optional path, the variable operators, and no value
  for `exists` / `not_empty`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.Components.ConditionEditor

  defp render_rows(condition) do
    render_component(&ConditionEditor.rows/1,
      conditions: %{"k1" => condition},
      target: nil
    )
    |> LazyHTML.from_fragment()
  end

  defp values(doc, selector),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.attribute(&1, "value"))
      |> List.flatten()

  test "offered on the response side only, not for the match" do
    assert {"Provided", "provided"} in ConditionEditor.node_types("response")
    assert {"Provided", "provided"} in ConditionEditor.node_types("on_error")
    refute {"Provided", "provided"} in ConditionEditor.node_types("request")
    refute {"Provided", "provided"} in ConditionEditor.node_types("answer")
    refute Enum.any?(ConditionEditor.match_types(), &(elem(&1, 1) == "provided"))
    assert ConditionEditor.type_label("provided") == "Provided"
  end

  test "a new condition has a name, a path, an operator and a value" do
    doc = render_rows(ConditionEditor.default_condition("provided"))

    assert values(doc, "#pipeline-condition-k1-name") == [""]
    assert Enum.count(LazyHTML.query(doc, "#pipeline-condition-k1-path")) == 1
    assert values(doc, "#pipeline-condition-k1-operator option[selected]") == ["equals"]
    assert Enum.count(LazyHTML.query(doc, "#pipeline-condition-k1-value")) == 1
  end

  test "a stored one shows its fields; exists hides the value" do
    doc =
      render_rows(%{
        "type" => "provided",
        "name" => "health",
        "path" => "status",
        "operator" => "exists"
      })

    assert values(doc, "#pipeline-condition-k1-name") == ["health"]
    assert values(doc, "#pipeline-condition-k1-path") == ["status"]
    assert values(doc, "#pipeline-condition-k1-operator option[selected]") == ["exists"]
    assert Enum.empty?(LazyHTML.query(doc, "#pipeline-condition-k1-value"))
  end
end
