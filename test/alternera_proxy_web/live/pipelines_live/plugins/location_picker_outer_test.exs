defmodule AlterneraProxyWeb.PipelinesLive.Plugins.LocationPickerOuterTest do
  @moduledoc """
  `LocationPicker`'s inner parameters (spec 059 Q10): a target only,
  offered on every side and never as a source, a name and no path, and
  saved back through `changed/4`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.PipelinesLive.Plugins.LocationPicker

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

  test "offered as a target on every side, never as a source" do
    for side <- ~w(request answer response) do
      assert {"outer", "Outer pipeline parameter"} in LocationPicker.kinds("target", side), side
      refute Enum.any?(LocationPicker.kinds("source", side), &(elem(&1, 0) == "outer")), side
    end
  end

  test "a stored inner parameter shows its name and no path field" do
    doc =
      render_picker("target", "request", %{
        "target" => %{"in" => "outer", "name" => "health"}
      })

    assert values(doc, "#p-loc-target-in option[selected]") == ["outer"]
    assert values(doc, "#p-loc-target-address") == ["health"]
    assert Enum.empty?(LazyHTML.query(doc, "#p-loc-target-path"))
  end

  test "picking it, then typing a name, stores them" do
    {:ok, picked} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-in"], "p-loc-target-in" => "outer"},
        "p",
        %{},
        "request"
      )

    assert picked["target"] == %{"in" => "outer", "name" => ""}

    {:ok, named} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-address"], "p-loc-target-address" => "health"},
        "p",
        picked,
        "request"
      )

    assert named["target"] == %{"in" => "outer", "name" => "health"}
  end
end
