defmodule AlterneraProxy.Plugins.Set.EditorErrorsTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxy.Plugins.Set.Editor

  @settings %{
    "side" => "request",
    "values" => [%{"to" => %{"in" => "vars", "name" => "a"}, "value" => "1"}]
  }

  defp render_with(errors) do
    render_component(Editor,
      id: "set",
      prefix: "s",
      settings: @settings,
      errors: errors
    )
    |> LazyHTML.from_fragment()
  end

  test "a refusal of a row past the last shows above the values" do
    html = render_with(["Set value 3: nothing to read"])

    assert LazyHTML.text(LazyHTML.query(html, "#s-values-error-0")) =~
             "Set value 3: nothing to read"
  end

  test "a refusal of a row shows at that row, not above the values" do
    html = render_with(["Set value 1: nothing to read"])

    assert Enum.empty?(LazyHTML.query(html, "#s-values-error-0"))
    refute Enum.empty?(LazyHTML.query(html, "#s-value-0-error"))
  end

  test "a message the step's box shows stays out of the editor" do
    html = render_with(["a Set step holds at most 50 values"])

    assert Enum.empty?(LazyHTML.query(html, "#s-values-error-0"))
  end
end
