defmodule AlterneraProxyWeb.Components.BeforeAfterXmlDiffTest do
  @moduledoc """
  `BeforeAfterComponents.body_change/1` diffs XML as the panes show it,
  pretty-printed on both sides: an indented body and the compact XML a
  script writes for the same document show no changed line, and a real
  change shows only its own lines.
  """
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.BeforeAfterComponents

  @indented """
  <?xml version="1.0" encoding="UTF-8"?>
  <!-- a comment -->
  <order id="7">
    <item sku="a">Book</item>
    <item sku="b">Pen</item>
  </order>
  """

  defp diff(before, after_body, content_type) do
    render_component(&BeforeAfterComponents.body_change/1,
      id: "body",
      side: :response,
      label: "Response body",
      body: %{before: before, after: after_body, content_type: content_type}
    )
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#body-diff")
    |> LazyHTML.text()
  end

  test "the same document, indented and compact, has no changed line" do
    compact =
      ~s(<?xml version="1.0" encoding="UTF-8"?>) <>
        ~s(<order id="7"><item sku="a">Book</item><item sku="b">Pen</item></order>)

    refute diff(@indented, compact, "application/xml") =~ ~r/^[+-] /m
  end

  test "a changed element shows only its own lines" do
    changed = ~s(<order id="7"><item sku="a">Book</item><item sku="b">Pencil</item></order>)
    text = diff(@indented, changed, "application/xml")

    assert text =~ ~r/^-\s+<item sku="b">Pen<\/item>$/m
    assert text =~ ~r/^\+\s+<item sku="b">Pencil<\/item>$/m
    refute text =~ ~r/^[+-]\s+<item sku="a">/m
  end

  test "a dropped declaration shows as a change" do
    compact = ~s(<order id="7"><item sku="a">Book</item><item sku="b">Pen</item></order>)
    text = diff(@indented, compact, "application/xml")

    assert text =~ ~r/^- <\?xml version="1.0" encoding="UTF-8"\?>$/m
    refute text =~ ~r/^[+-]\s+<item/m
  end

  test "XML that does not parse is diffed as it is" do
    text = diff("<a>", "<a></a>", "application/xml")
    assert text =~ ~r/^- <a>$/m
  end
end
