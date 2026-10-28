defmodule AlterneraProxyWeb.PipelinesLive.Plugins.LocationPickerStepsTest do
  @moduledoc """
  `LocationPicker`'s step outputs (spec 056 S2): a source offers each
  earlier step's outputs in a "Step output" group, a target never does,
  and a stored `{"in": "steps"}` location is shown selected, with its key
  or path, and saved back through `changed/4`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugins.Location
  alias AlterneraProxyWeb.PipelinesLive.Plugins.LocationPicker

  @steps [
    %{
      id: "langs",
      outputs: [
        %{name: "body", label: "Response body", keyed?: false, kind: :body},
        %{name: "status", label: "Status", keyed?: false, kind: :status},
        %{name: "headers", label: "Headers", keyed?: true, kind: :headers}
      ]
    }
  ]

  defp render_picker(role, settings, steps \\ @steps) do
    render_component(&LocationPicker.picker/1,
      prefix: "p",
      role: role,
      label: "From",
      side: "request",
      settings: settings,
      hints: %{},
      target: nil,
      input_class: "",
      steps_before: steps
    )
    |> LazyHTML.from_fragment()
  end

  defp values(doc, selector),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.attribute(&1, "value"))
      |> List.flatten()

  test "a source offers one option per earlier step and output; a target none" do
    doc = render_picker("source", %{})

    assert values(doc, "#p-loc-source-in optgroup[label='Step output'] option") == [
             "steps:langs:body",
             "steps:langs:status",
             "steps:langs:headers"
           ]

    assert LazyHTML.text(LazyHTML.query(doc, "#p-loc-source-in optgroup option")) =~
             "langs · Response body"

    target = render_picker("target", %{})
    assert Enum.empty?(LazyHTML.query(target, "#p-loc-target-in optgroup"))
  end

  test "a stored body output shows selected with its path in the address field" do
    doc =
      render_picker("source", %{
        "source" => %{"in" => "steps", "id" => "langs", "output" => "body", "path" => "items.0"}
      })

    assert values(doc, "#p-loc-source-in option[selected]") == ["steps:langs:body"]
    assert values(doc, "#p-loc-source-address") == ["items.0"]
    assert Enum.empty?(LazyHTML.query(doc, "#p-loc-source-key"))
  end

  test "a keyed output shows its key and a path field; a step not before is marked" do
    doc =
      render_picker("source", %{
        "source" => %{"in" => "steps", "id" => "langs", "output" => "headers", "key" => "etag"}
      })

    assert values(doc, "#p-loc-source-key") == ["etag"]
    assert Enum.count(LazyHTML.query(doc, "#p-loc-source-path")) == 1

    gone =
      render_picker("source", %{"source" => %{"in" => "steps", "id" => "old", "output" => "body"}})

    assert values(gone, "#p-loc-source-in option[selected]") == ["steps:old:body"]

    assert gone |> LazyHTML.query("#p-loc-source-in option[selected]") |> LazyHTML.text() =~
             "not a step before this one"
  end

  test "changed/4 stores a picked output, then its key and path, and it parses back" do
    {:ok, picked} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-source-in"], "p-loc-source-in" => "steps:langs:headers"},
        "p",
        %{},
        "request"
      )

    assert picked["source"] == %{"in" => "steps", "id" => "langs", "output" => "headers"}

    {:ok, keyed} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-source-key"], "p-loc-source-key" => " etag "},
        "p",
        picked,
        "request"
      )

    {:ok, pathed} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-source-path"], "p-loc-source-path" => "0"},
        "p",
        keyed,
        "request"
      )

    location = pathed["source"]

    assert location == %{
             "in" => "steps",
             "id" => "langs",
             "output" => "headers",
             "key" => "etag",
             "path" => "0"
           }

    assert {:ok, parsed} = Location.parse(location)
    assert Location.to_settings(parsed) == location

    {:ok, body} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-source-address"], "p-loc-source-address" => "a.b"},
        "p",
        %{"source" => %{"in" => "steps", "id" => "langs", "output" => "body"}},
        "request"
      )

    assert body["source"] == %{
             "in" => "steps",
             "id" => "langs",
             "output" => "body",
             "path" => "a.b"
           }
  end
end
