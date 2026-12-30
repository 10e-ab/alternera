defmodule AlterneraWeb.Components.PageHeadingTest do
  use ExUnit.Case, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest

  import AlterneraWeb.Components.PageHeading

  defp html(rendered), do: rendered |> rendered_to_string() |> LazyHTML.from_fragment()

  defp text(doc, selector),
    do: doc |> LazyHTML.query(selector) |> LazyHTML.text() |> String.trim()

  test "a section's page is its name alone; a record has its crumbs before it" do
    assigns = %{}
    alone = html(~H|<.page_heading title="Systems" />|)
    assert text(alone, "h1#page-title") == "Systems"
    assert Enum.empty?(LazyHTML.query(alone, "nav"))

    record =
      html(~H"""
      <.page_heading id="spec" title="Orders" crumbs={[{"Specs", "/specs"}, {"Drafts", nil}]}>
        <span id="state">Off</span>
      </.page_heading>
      """)

    assert text(record, "nav a#spec-crumb-0[href='/specs']") == "Specs"
    assert Enum.empty?(LazyHTML.query(record, "#spec-crumb-1"))
    assert text(record, "nav") =~ "Drafts"
    assert text(record, "h1#spec-title") == "Orders"
    assert text(record, "#state") == "Off"
  end

  test "an editable name and sentence save the field they are given" do
    assigns = %{}

    doc =
      html(~H"""
      <.page_heading id="kb" title="Quiet host" editable field="title" />
      <.page_lede id="kb" text="It stops." editable field="summary" />
      """)

    assert text(doc, "h1#kb-title[phx-hook=InlineEdit][data-field=title]") == "Quiet host"
    assert text(doc, "p#kb-lede[phx-hook=InlineEdit][data-field=summary]") == "It stops."
  end

  test "a sentence that is only read is left out when there is none" do
    assigns = %{}
    assert Enum.empty?(LazyHTML.query(html(~H|<.page_lede id="kb" />|), "p"))
  end
end
