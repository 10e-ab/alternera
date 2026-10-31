defmodule AlterneraProxyWeb.Components.InputFieldTest do
  @moduledoc """
  `<.input>`'s classes: the `alternera-input` look at the chosen size, the error
  border, and a `class` that replaces only the default layout. The default
  font size belongs to the form size alone, since `sm:text-sm` would beat
  `alternera-input-xs`'s `text-xs` from the `sm` breakpoint up.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.InputField

  defp classes(assigns) do
    render_component(&InputField.input/1, Keyword.merge([id: "f", name: "f", value: ""], assigns))
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#f")
    |> LazyHTML.attribute("class")
    |> List.first()
    |> String.split()
  end

  test "the form size gets the default layout with its font size" do
    assert classes([]) == ~w(alternera-input mt-2 block w-full sm:text-sm sm:leading-6)
  end

  test "a compact size keeps its own font size" do
    assert classes(control_size: "xs") == ~w(alternera-input-xs mt-2 block w-full)
    assert classes(control_size: "sm") == ~w(alternera-input-sm mt-2 block w-full)
  end

  test "a class replaces the layout and keeps the look and the error border" do
    assert classes(class: "w-24", errors: ["bad"]) ==
             ~w(alternera-input alternera-input-error w-24)
  end

  test "a select and a textarea get the same look" do
    assert "alternera-input-sm" in classes(type: "select", options: ["a"], control_size: "sm")
    assert "alternera-input" in classes(type: "textarea")
  end
end
