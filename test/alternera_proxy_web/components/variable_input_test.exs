defmodule AlterneraProxyWeb.Components.VariableInputTest do
  @moduledoc """
  `<.variable_input>` offers its variables through `<.suggest_input>` in
  `"variable"` mode: `{{KEY}}` over a line with the description and the
  start of the value, which a secret never shows.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.VariableInput

  defp options(variables) do
    render_component(&VariableInput.variable_input/1,
      id: "url",
      name: "url",
      value: "https://{{HOST}}/",
      variables: variables
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("input#url")
    |> LazyHTML.attribute("data-suggestions")
    |> then(fn [json] -> Jason.decode!(json) end)
  end

  test "a variable is offered as {{KEY}} with its description and value" do
    assert options([%{key: "HOST", description: "API host", value: "api.example.com"}]) == [
             %{
               "value" => "HOST",
               "label" => "{{HOST}}",
               "description" => "API host · = api.example.com"
             }
           ]
  end

  test "a secret's value is never shown" do
    [option] = options([%{key: "TOKEN", is_secret: true, value: "s3cr3t", description: nil}])

    assert option["description"] == "secret"
    refute inspect(option) =~ "s3cr3t"
  end

  test "the input carries the hook in variable mode, the badge stays" do
    html =
      render_component(&VariableInput.variable_input/1,
        id: "url",
        name: "url",
        value: "{{HOST}}",
        variables: [%{key: "HOST"}]
      )

    doc = LazyHTML.from_fragment(html)

    assert doc |> LazyHTML.query("input#url") |> LazyHTML.attribute("data-suggest-mode") ==
             ["variable"]

    assert html =~ "VAR"
  end

  test "the visibility toggle flips the input's type in place" do
    html =
      render_component(&VariableInput.variable_input/1,
        id: "secret",
        name: "secret",
        value: "",
        is_sensitive: true
      )

    input = html |> LazyHTML.from_fragment() |> LazyHTML.query("input#secret")
    assert LazyHTML.attribute(input, "type") == ["password"]
    assert html =~ "toggle_attr"
    assert html =~ "#secret"
  end
end
