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

  # Each field is captioned above it, as the pipeline's parameters and a
  # Call step's inputs are: a select's first option says nothing of what
  # it picks once one is picked.
  test "each field has its caption, a label for the field beside it" do
    doc =
      render_rows(%{
        "type" => "step",
        "id" => "langs",
        "output" => "headers",
        "key" => "etag",
        "operator" => "equals"
      })

    captions =
      for field <- ~w(id output key path operator value) do
        [caption] =
          doc
          |> LazyHTML.query("label[for='pipeline-condition-k1-#{field}']")
          |> Enum.map(&String.trim(LazyHTML.text(&1)))

        caption
      end

    assert captions == ["Step", "Output", "Header name", "Path inside it", "Operator", "Value"]

    # Beside the field, not around it: a label around a suggestion input
    # would take a click on a suggestion for one on the input.
    assert Enum.empty?(LazyHTML.query(doc, "label input, label select"))
  end

  test "a match condition's fields are captioned too" do
    doc =
      render_component(&ConditionEditor.rows/1,
        conditions: %{
          "h1" => %{"type" => "header", "pattern" => "accept", "operator" => "equals"},
          "p1" => %{"type" => "path", "pattern" => "/orders/*", "operator" => "wildcard"}
        },
        target: nil
      )
      |> LazyHTML.from_fragment()

    caption = fn id ->
      doc
      |> LazyHTML.query("label[for='pipeline-condition-#{id}']")
      |> Enum.map(&String.trim(LazyHTML.text(&1)))
    end

    assert caption.("h1-pattern") == ["Header name"]
    assert caption.("h1-operator") == ["Operator"]
    assert caption.("h1-value") == ["Value"]
    assert caption.("p1-pattern") == ["Pattern"]
    assert caption.("p1-operator") == ["Operator"]
    assert Enum.empty?(LazyHTML.query(doc, "label input, label select"))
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
