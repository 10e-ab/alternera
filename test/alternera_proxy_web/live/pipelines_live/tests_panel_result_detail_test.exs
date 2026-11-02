defmodule AlterneraProxyWeb.PipelinesLive.TestsPanelResultDetailTest do
  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [rendered_to_string: 1]

  alias AlterneraProxyWeb.PipelinesLive.TestsPanel

  defp detail(failure, masked \\ false) do
    assigns = %{result: %{outcome: :failed, detail: %{failed: [failure]}}, masked: masked}

    ~H"""
    <TestsPanel.result_detail dom_id="r" result={@result} masked={@masked} />
    """
    |> rendered_to_string()
    |> LazyHTML.from_fragment()
  end

  defp count(html, selector), do: html |> LazyHTML.query(selector) |> Enum.count()

  test "a JSON or XML value goes whole into the body viewer, with a copy button" do
    long = String.duplicate("x", 400)

    html =
      detail(%{
        type: :response_body,
        expected: ~s({"a":"#{long}"}),
        actual: "<a><b>1</b></a>",
        reason: "differs"
      })

    assert count(html, "pre#r-failure-0-expected[data-is-json='true']") == 1
    assert count(html, "pre#r-failure-0-actual[data-is-xml='true']") == 1
    assert count(html, "#copy-r-failure-0-expected-container") == 1
    assert html |> LazyHTML.query("#r-failure-0-expected") |> LazyHTML.text() =~ long
  end

  test "any other value stays a line, and a masked one never reaches the viewer" do
    plain = detail(%{type: :response_header, expected: "446", actual: "[cut", reason: "differs"})
    assert count(plain, "pre") == 0

    masked = detail(%{type: :response_body, expected: ~s({"a":1}), actual: ~s({"a":2})}, true)
    assert count(masked, "pre") == 0
    refute LazyHTML.text(masked) =~ ~s("a")
  end
end
