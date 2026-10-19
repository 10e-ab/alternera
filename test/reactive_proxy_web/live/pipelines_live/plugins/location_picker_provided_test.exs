defmodule ReactiveProxyWeb.PipelinesLive.Plugins.LocationPickerProvidedTest do
  @moduledoc """
  `LocationPicker`'s provided values (spec 059 FR-021): offered as a
  source and as a target on every side, picked as a variable is, a name
  and an optional path inside it, and saved back through `changed/4`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias ReactiveProxyWeb.PipelinesLive.Plugins.LocationPicker

  defp render_picker(role, side, settings) do
    render_component(&LocationPicker.picker/1,
      prefix: "p",
      role: role,
      label: "To",
      side: side,
      settings: settings,
      hints: %{},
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

  test "offered as a source and a target on every side" do
    for side <- ~w(request answer response), role <- ~w(source target) do
      assert {"provided", "Provided value"} in LocationPicker.kinds(role, side),
             "#{role} on #{side}"
    end
  end

  test "a stored provided value shows its name and path" do
    doc =
      render_picker("target", "request", %{
        "target" => %{"in" => "provided", "name" => "health", "path" => "status"}
      })

    assert values(doc, "#p-loc-target-in option[selected]") == ["provided"]
    assert values(doc, "#p-loc-target-address") == ["health"]
    assert values(doc, "#p-loc-target-path") == ["status"]
  end

  test "picking it, then typing a name and a path, stores them" do
    {:ok, picked} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-in"], "p-loc-target-in" => "provided"},
        "p",
        %{},
        "request"
      )

    assert picked["target"] == %{"in" => "provided", "name" => ""}

    {:ok, named} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-address"], "p-loc-target-address" => "health"},
        "p",
        picked,
        "request"
      )

    assert named["target"] == %{"in" => "provided", "name" => "health"}

    {:ok, pathed} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-path"], "p-loc-target-path" => "status"},
        "p",
        named,
        "request"
      )

    assert pathed["target"] == %{"in" => "provided", "name" => "health", "path" => "status"}
  end
end
