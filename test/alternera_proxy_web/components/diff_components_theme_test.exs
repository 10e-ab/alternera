defmodule AlterneraProxyWeb.Components.DiffComponentsThemeTest do
  @moduledoc """
  The line diff (the staleness review, the pipeline preview and the
  exchange's Changes view) carried dark-only colours, so in light mode it
  was a black block. Every line class now has a light colour and its
  `dark:` counterpart.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.DiffComponents

  test "each line kind has a light and a dark colour" do
    for type <- [:added, :removed, :separator, :unchanged] do
      classes = String.split(DiffComponents.line_class(type, false))
      assert Enum.any?(classes, &String.starts_with?(&1, "text-")), inspect(type)
      assert Enum.any?(classes, &String.starts_with?(&1, "dark:text-")), inspect(type)
    end

    assert DiffComponents.line_class(:added, false) =~ "text-blue-800"
    assert DiffComponents.line_class(:removed, false) =~ "text-red-800"
  end

  test "colorized_diff draws removed and added lines with light and dark colours" do
    html =
      render_component(&DiffComponents.colorized_diff/1,
        id: "theme-diff",
        diff: "  {\n- \"a\": 1\n+ \"a\": 2\n  }"
      )

    doc = LazyHTML.from_fragment(html)

    assert [_] = doc |> LazyHTML.query("span.text-red-800.bg-red-100") |> Enum.to_list()
    assert [_] = doc |> LazyHTML.query("span.text-blue-800.bg-blue-100") |> Enum.to_list()
    assert [_, _] = doc |> LazyHTML.query("span.text-gray-700") |> Enum.to_list()
  end
end
