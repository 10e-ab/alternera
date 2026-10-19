defmodule ReactiveProxyWeb.PipelinesLive.Plugins.LocationPickerWrapperTest do
  @moduledoc """
  `LocationPicker`'s wrapper parameters (spec 059 Q10): a target only,
  offered on every side and never as a source, a name and no path, and
  saved back through `changed/4`.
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

  test "offered as a target on every side, never as a source" do
    for side <- ~w(request answer response) do
      assert {"wrapper", "Wrapper parameter"} in LocationPicker.kinds("target", side), side
      refute Enum.any?(LocationPicker.kinds("source", side), &(elem(&1, 0) == "wrapper")), side
    end
  end

  test "a stored wrapper parameter shows its name and no path field" do
    doc =
      render_picker("target", "request", %{
        "target" => %{"in" => "wrapper", "name" => "health"}
      })

    assert values(doc, "#p-loc-target-in option[selected]") == ["wrapper"]
    assert values(doc, "#p-loc-target-address") == ["health"]
    assert Enum.empty?(LazyHTML.query(doc, "#p-loc-target-path"))
  end

  test "picking it, then typing a name, stores them" do
    {:ok, picked} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-in"], "p-loc-target-in" => "wrapper"},
        "p",
        %{},
        "request"
      )

    assert picked["target"] == %{"in" => "wrapper", "name" => ""}

    {:ok, named} =
      LocationPicker.changed(
        %{"_target" => ["p-loc-target-address"], "p-loc-target-address" => "health"},
        "p",
        picked,
        "request"
      )

    assert named["target"] == %{"in" => "wrapper", "name" => "health"}
  end
end
