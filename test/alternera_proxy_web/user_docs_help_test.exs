defmodule AlterneraProxyWeb.UserDocs.HelpTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.HelpLink
  alias AlterneraProxyWeb.UserDocs
  alias AlterneraProxyWeb.UserDocs.Help

  test "every topic resolves to an existing page and heading" do
    for topic <- Help.topics() do
      "/docs/" <> rest = Help.path(topic)

      {slug, anchor} =
        case String.split(rest, "#", parts: 2) do
          [slug] -> {slug, nil}
          [slug, anchor] -> {slug, anchor}
        end

      assert {:ok, page} = UserDocs.fetch(slug)
      if anchor, do: assert(Enum.any?(page.toc, fn {_, id, _, _} -> id == anchor end))
    end
  end

  test "path/1 and title/1" do
    assert Help.path(:masking) == "/docs/recording#masking"
    assert Help.title(:masking) == "Masking"
    assert Help.path(:pipelines) == "/docs/pipelines"
    assert Help.title(:pipelines) == "Pipelines"
  end

  test "help_link/1 renders a navigate link with the topic's path and title" do
    html = render_component(&HelpLink.help_link/1, topic: :retention)
    doc = LazyHTML.from_fragment(html)

    [link] = LazyHTML.query(doc, "a[data-help-topic=retention]") |> LazyHTML.to_tree()
    {"a", attrs, _} = link
    assert {"data-phx-link", "redirect"} in attrs
    assert {"href", "/docs/recording#retention"} in attrs
    assert {"title", "Read about Retention in the docs"} in attrs
    assert LazyHTML.query(doc, "a span.hero-question-mark-circle") |> LazyHTML.to_tree() != []
    refute html =~ "</span></a>" and html =~ "font-normal"
  end

  test "help_link/1 with a label shows the text" do
    html = render_component(&HelpLink.help_link/1, topic: :pipelines, label: "Docs")
    assert html =~ ">Docs</span>"
  end
end
