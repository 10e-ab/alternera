defmodule AlterneraProxyWeb.Components.CopyButtonTest do
  @moduledoc """
  The copy button and the code block run on the `CopyContent` hook, which
  reads its source from data attributes. These pin the attributes the hook
  reads, since a wrong one copies nothing and no other test would notice.
  """

  use ExUnit.Case, async: true

  import Phoenix.Component, only: [sigil_H: 2]
  import Phoenix.LiveViewTest, only: [render_component: 2, rendered_to_string: 1]

  alias AlterneraProxyWeb.Components.BeforeAfterComponents
  alias AlterneraProxyWeb.Components.CopyButton

  defp element(html, selector) do
    html |> LazyHTML.from_fragment() |> LazyHTML.query(selector)
  end

  defp attr(node, name), do: node |> LazyHTML.attribute(name) |> List.first()

  test "copy_button maps each source onto the attribute the hook reads" do
    html =
      render_component(&CopyButton.copy_button/1,
        id: "c",
        text: "abc",
        selector: "#src",
        container_id: "box"
      )

    button = element(html, "button#c")
    assert attr(button, "phx-hook") == "CopyContent"
    assert attr(button, "data-copy-text") == "abc"
    assert attr(button, "data-copy-selector") == "#src"
    assert attr(button, "data-container-id") == "box"
    assert attr(button, "aria-label") == "Copy to clipboard"
    assert attr(button, "class") =~ "alternera-icon-btn"
  end

  test "copy_button size :sm draws a 12px icon" do
    html = render_component(&CopyButton.copy_button/1, id: "c", text: "x", size: :sm)
    assert attr(element(html, "button#c span"), "class") =~ "w-3 h-3"
  end

  test "code_block copies its own <pre>, whose text is the slot exactly" do
    assigns = %{file: "ca.pem"}

    html =
      rendered_to_string(~H"""
      <CopyButton.code_block id="copy-cmd" phx-no-format>sudo cp {@file} \
        /etc/x
      done</CopyButton.code_block>
      """)

    assert attr(element(html, "button#copy-cmd"), "data-copy-selector") == "#copy-cmd-code"

    assert LazyHTML.text(element(html, "pre#copy-cmd-code")) ==
             "sudo cp ca.pem \\\n  /etc/x\ndone"

    refute html =~ "data-copy-text"
  end

  test "header_diff joins copied lines with a real newline" do
    html =
      render_component(&BeforeAfterComponents.header_diff/1,
        id: "hd",
        old: %{"a" => "1"},
        new: %{"a" => "2"}
      )

    assert attr(element(html, "#hd"), "data-copy-line-sep") == "\n"
  end
end
