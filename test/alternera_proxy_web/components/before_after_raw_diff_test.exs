defmodule AlterneraProxyWeb.Components.BeforeAfterRawDiffTest do
  @moduledoc """
  `BeforeAfterComponents.body_change/1` diffs a JSON or XML body
  pretty-printed and also offers the raw diff, the bodies as they were
  sent, behind "Show raw diff": only when formatting changed what the diff
  reads, and never for plain text.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.BeforeAfterComponents

  defp render(before, after_body, content_type) do
    render_component(&BeforeAfterComponents.body_change/1,
      id: "body",
      side: :response,
      label: "Response body",
      body: %{before: before, after: after_body, content_type: content_type}
    )
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "compact JSON: formatted by default, the raw diff one line a side behind the switch" do
    doc =
      render(
        ~s([{"name":"Google API","status":"UP"}]),
        ~s({"status":"OK","dependencies":[]}),
        "application/json"
      )

    assert text(doc, "#body-raw-toggle") =~ "Show raw diff"
    # Formatted: one line per value.
    assert text(doc, "#body-formatted") =~ ~s("status": "OK")
    # Raw: the bodies as sent, hidden until switched.
    assert doc |> LazyHTML.query("#body-raw.hidden") |> Enum.count() == 1
    assert text(doc, "#body-raw") =~ ~s({"status":"OK","dependencies":[]})
  end

  test "plain text has no raw switch" do
    doc = render("a\nb", "a\nc", "text/plain")

    assert doc |> LazyHTML.query("#body-raw-toggle") |> Enum.count() == 0
    assert doc |> LazyHTML.query("#body-raw") |> Enum.count() == 0
  end
end
