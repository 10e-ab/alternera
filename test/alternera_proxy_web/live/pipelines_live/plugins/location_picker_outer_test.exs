defmodule AlterneraProxyWeb.PipelinesLive.Plugin.LocationPickerOuterTest do
  @moduledoc """
  `LocationPicker`'s inner parameters (spec 059 Q10): a target only,
  offered on every side and never as a source, a name and no path, and
  saved back through `changed/4`.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugin.Editor.LocationPicker

  defp render_picker(role, side, settings, errors \\ []) do
    render_component(&LocationPicker.picker/1,
      errors: errors,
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

  @timing "after step script-1: writes inner parameter fasd, health after the response head " <>
            "has reached the wrappers; write it before the body is read"

  test "a save error naming the inner parameter outlines the fields that pick it" do
    assert LocationPicker.names_location?(@timing, %{"in" => "outer", "name" => "health"})
    assert LocationPicker.names_location?(@timing, %{"in" => "outer", "name" => "fasd"})
    refute LocationPicker.names_location?(@timing, %{"in" => "outer", "name" => "fas"})
    refute LocationPicker.names_location?(@timing, %{"in" => "vars", "name" => "fasd"})

    marked =
      render_picker("target", "response", %{"target" => %{"in" => "outer", "name" => "fasd"}}, [
        @timing
      ])

    assert [address] =
             LazyHTML.query(marked, "#p-loc-target-address[aria-invalid=true]") |> Enum.to_list()

    assert LazyHTML.attribute(address, "title") == [@timing]
    refute Enum.empty?(LazyHTML.query(marked, "#p-loc-target-in.alternera-input-error"))
    # The step's box says it: no second copy under the row.
    assert Enum.empty?(LazyHTML.query(marked, "#p-loc-target-error"))

    other =
      render_picker("target", "response", %{"target" => %{"in" => "outer", "name" => "other"}}, [
        @timing
      ])

    assert Enum.empty?(LazyHTML.query(other, "[aria-invalid]"))
  end
end
