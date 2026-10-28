defmodule AlterneraProxyWeb.PipelinesLive.Plugins.LocationPickerContextTest do
  @moduledoc """
  `LocationPicker`'s Context place (spec 063 FR-020): a source on every
  side, a name and an optional path; a To place only while the pipeline
  declares context (its names in the hints, which suggest them), a name
  and no path; saved back through `changed/4`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.PipelinesLive.Plugins.LocationPicker

  defp render_picker(role, side, settings, hints \\ %{}) do
    render_component(&LocationPicker.picker/1,
      prefix: "p",
      role: role,
      label: if(role == "source", do: "From", else: "To"),
      side: side,
      settings: settings,
      hints: hints,
      target: nil,
      input_class: ""
    )
    |> LazyHTML.from_fragment()
  end

  defp values(doc, selector),
    do:
      doc
      |> LazyHTML.query(selector)
      |> Enum.map(&LazyHTML.attribute(&1, "value"))
      |> List.flatten()

  defp declared(names),
    do: LocationPicker.hints(%{context: Enum.map(names, &{&1, nil})}, %{})

  test "a source on every side, with a path field" do
    for side <- ~w(request answer response) do
      assert {"context", "Context"} in LocationPicker.kinds("source", side), side
      doc = render_picker("source", side, %{})
      assert "context" in values(doc, "#p-loc-source-in option"), side
    end

    doc =
      render_picker("source", "request", %{
        "source" => %{"in" => "context", "name" => "request_id", "path" => "a.b"}
      })

    assert values(doc, "#p-loc-source-in option[selected]") == ["context"]
    assert values(doc, "#p-loc-source-address") == ["request_id"]
    assert values(doc, "#p-loc-source-path") == ["a.b"]
  end

  test "a To place only while the pipeline declares a name, suggested" do
    refute "context" in values(render_picker("target", "request", %{}), "#p-loc-target-in option")

    doc = render_picker("target", "request", %{}, declared(["request_id"]))
    assert "context" in values(doc, "#p-loc-target-in option")

    named =
      render_picker(
        "target",
        "request",
        %{"target" => %{"in" => "context", "name" => "request_id"}},
        declared(["request_id"])
      )

    assert values(named, "#p-loc-target-in option[selected]") == ["context"]
    assert values(named, "#p-loc-target-address") == ["request_id"]

    assert named
           |> LazyHTML.query("#p-loc-target-address")
           |> LazyHTML.attribute("data-suggestions") ==
             [~s(["request_id"])]

    # Written whole: no path field.
    assert Enum.empty?(LazyHTML.query(named, "#p-loc-target-path"))
  end

  test "a stored write is shown even when nothing is declared" do
    doc =
      render_picker("target", "request", %{"target" => %{"in" => "context", "name" => "gone"}})

    assert values(doc, "#p-loc-target-in option[selected]") == ["context"]
  end

  test "picking it, then typing a name, stores a name and no path for a target" do
    {:ok, picked} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-in"], "p-loc-target-in" => "context"},
        "p",
        %{},
        "request"
      )

    assert picked["target"] == %{"in" => "context", "name" => ""}

    {:ok, named} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-address"], "p-loc-target-address" => "request_id"},
        "p",
        picked,
        "request"
      )

    assert named["target"] == %{"in" => "context", "name" => "request_id"}

    {:ok, read} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-source-path"], "p-loc-source-path" => "items.0"},
        "p",
        %{"source" => %{"in" => "context", "name" => "doc"}},
        "response"
      )

    assert read["source"] == %{"in" => "context", "name" => "doc", "path" => "items.0"}
  end
end
