defmodule AlterneraProxyWeb.Components.ConditionEditorStepTest do
  @moduledoc """
  The `step` condition of a branch or catch (`ConditionEditor`): offered
  among the node types, never the match's; its step and output picked
  from the steps before, a key for a keyed output, a path, the variable
  operators, and no value for `exists` / `not_empty`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.ConditionEditor

  @steps [
    %{
      id: "langs",
      outputs: [
        %{name: "body", label: "Response body", keyed?: false, kind: :body},
        %{name: "headers", label: "Headers", keyed?: true, kind: :headers}
      ]
    },
    %{id: "check", outputs: [%{name: "valid", label: "Valid", keyed?: false, kind: :value}]}
  ]

  defp render_rows(condition) do
    render_component(&ConditionEditor.rows/1,
      conditions: %{"k1" => condition},
      target: nil,
      steps_before: @steps
    )
    |> LazyHTML.from_fragment()
  end

  defp values(doc, selector),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.attribute(&1, "value"))
      |> List.flatten()

  test "offered for a branch or catch, not for the match" do
    assert {"Step Output", "step"} in ConditionEditor.node_types("request")
    refute Enum.any?(ConditionEditor.match_types(), &(elem(&1, 1) == "step"))
  end

  test "a new condition picks a step, then the outputs of that step" do
    doc = render_rows(ConditionEditor.default_condition("step"))

    assert values(doc, "#pipeline-condition-k1-id option") == ["", "langs", "check"]
    assert values(doc, "#pipeline-condition-k1-id option[selected]") == [""]
    assert values(doc, "#pipeline-condition-k1-output option") == [""]
  end

  test "a keyed output shows the key field; not_empty hides the value" do
    doc =
      render_rows(%{
        "type" => "step",
        "id" => "langs",
        "output" => "headers",
        "key" => "etag",
        "operator" => "not_empty"
      })

    assert values(doc, "#pipeline-condition-k1-output option") == ["body", "headers"]
    assert values(doc, "#pipeline-condition-k1-output option[selected]") == ["headers"]
    assert values(doc, "#pipeline-condition-k1-key") == ["etag"]
    assert Enum.count(LazyHTML.query(doc, "#pipeline-condition-k1-path")) == 1
    assert values(doc, "#pipeline-condition-k1-operator option[selected]") == ["not_empty"]
    assert Enum.empty?(LazyHTML.query(doc, "#pipeline-condition-k1-value"))
  end

  test "a body output has no key field; a step not before is kept and marked" do
    doc =
      render_rows(%{"type" => "step", "id" => "langs", "output" => "body", "value" => "x"})

    assert Enum.empty?(LazyHTML.query(doc, "#pipeline-condition-k1-key"))
    assert values(doc, "#pipeline-condition-k1-value") == ["x"]

    gone = render_rows(%{"type" => "step", "id" => "old", "output" => "body"})
    assert values(gone, "#pipeline-condition-k1-id option[selected]") == ["old"]

    assert gone |> LazyHTML.query("#pipeline-condition-k1-id option[selected]") |> LazyHTML.text() =~
             "not a step before this one"
  end
end
