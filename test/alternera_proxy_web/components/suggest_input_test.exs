defmodule AlterneraProxy.Plugin.Editor.SuggestInputTest do
  @moduledoc """
  Locks the markup contract the SuggestInput hook depends on: the hook sits
  on the input, reads `data-suggestions` as a JSON array and builds its list
  in `#<id>-suggestions`, which LiveView must leave alone. A hook that
  finds no container fails in the browser, which `Phoenix.LiveViewTest`
  cannot see, so the container is asserted here.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxy.Plugin.Editor.SuggestInput

  defp render(assigns), do: render_component(&SuggestInput.suggest_input/1, assigns)

  defp input(html), do: html |> LazyHTML.from_fragment() |> LazyHTML.query("input#name")

  test "a list of suggestions arms the hook and renders its container" do
    html = render(id: "name", name: "name", suggestions: ["accept", "x-trace"])
    input = input(html)

    assert LazyHTML.attribute(input, "phx-hook") == [
             "AlterneraProxy.Plugin.Editor.SuggestInput.SuggestInput"
           ]

    assert LazyHTML.attribute(input, "autocomplete") == ["off"]
    assert LazyHTML.attribute(input, "data-suggestions") == [~s(["accept","x-trace"])]

    container = html |> LazyHTML.from_fragment() |> LazyHTML.query("#name-suggestions")
    assert LazyHTML.attribute(container, "phx-update") == ["ignore"]
  end

  test "pre-encoded JSON is passed through" do
    html = render(id: "name", suggestions: ~s(["$.a"]))
    assert LazyHTML.attribute(input(html), "data-suggestions") == [~s(["$.a"])]
  end

  test "without suggestions the hook is still there, with nothing to suggest" do
    # LiveView starts a hook only on an element it adds: an input whose
    # suggestions arrive in a later patch needs it from the start.
    for none <- [nil, []] do
      html = render(id: "name", suggestions: none)

      assert LazyHTML.attribute(input(html), "phx-hook") != []
      assert LazyHTML.attribute(input(html), "data-suggestions") == []
      assert html =~ "name-suggestions"
    end
  end

  test "event bindings reach the input and layout classes the wrapper" do
    html =
      render(
        id: "name",
        suggestions: ["a"],
        "phx-keyup": "update",
        "phx-debounce": "300",
        wrapper_class: "flex-1"
      )

    assert LazyHTML.attribute(input(html), "phx-keyup") == ["update"]
    assert LazyHTML.attribute(input(html), "phx-debounce") == ["300"]
    assert html =~ ~s(class="relative flex-1")
  end

  test "a mode other than value is written for the hook" do
    html = render(id: "name", suggestions: ["a"], mode: "list")
    assert LazyHTML.attribute(input(html), "data-suggest-mode") == ["list"]

    html = render(id: "name", suggestions: ["a"])
    assert LazyHTML.attribute(input(html), "data-suggest-mode") == []
  end

  test "option maps are encoded with their label and description" do
    html =
      render(
        id: "name",
        suggestions: [%{value: "HOST", label: "{{HOST}}", description: "= api"}],
        mode: "variable"
      )

    assert [json] = LazyHTML.attribute(input(html), "data-suggestions")

    assert Jason.decode!(json) == [
             %{"value" => "HOST", "label" => "{{HOST}}", "description" => "= api"}
           ]
  end

  test "template mode is passed to the hook" do
    html =
      render(id: "name", suggestions: [%{value: "method", label: "${method}"}], mode: "template")

    assert LazyHTML.attribute(input(html), "data-suggest-mode") == ["template"]
  end
end
