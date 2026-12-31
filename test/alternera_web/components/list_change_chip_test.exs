defmodule AlterneraWeb.Components.ListChangeChipTest do
  @moduledoc """
  The "not on this page" chip and the change dot of the live lists (spec 061).
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraWeb.Components.ListChangeChip

  @now ~U[2026-10-19 12:00:00Z]
  @changed "7f0c1f0e-6a6b-4a52-9a53-0f1f3c1d2e4a"

  defp chip(changes) do
    render_component(&ListChangeChip.list_change_chip/1,
      id: "tests-off-page",
      changes: changes,
      noun: "test",
      item: &"test:#{&1}",
      dismiss: "dismiss_off_page",
      now: @now
    )
    |> LazyHTML.from_fragment()
  end

  defp text(doc, selector), do: doc |> LazyHTML.query(selector) |> LazyHTML.text()

  test "nothing while nothing changed elsewhere" do
    assert chip(%{}) |> LazyHTML.query("#tests-off-page") |> Enum.count() == 0
  end

  test "counts the records, lists them newest first, links the ones that still exist" do
    doc =
      chip(%{
        @changed => %{
          kind: :changed,
          name: "orders",
          text: "Changed by Bo",
          at: ~U[2026-10-19 11:59:48Z]
        },
        "b" => %{kind: :deleted, name: "old", text: "Deleted by Cy", at: ~U[2026-10-19 11:57:00Z]}
      })

    assert text(doc, "#tests-off-page-toggle") =~ "2 changed — not on this page"

    assert doc
           |> LazyHTML.query("#tests-off-page-popover li")
           |> Enum.map(&LazyHTML.attribute(&1, "id"))
           |> List.flatten() == ["tests-off-page-item-#{@changed}", "tests-off-page-item-b"]

    # An item link: a Workbench tab over this page, or the test's own page.
    assert doc
           |> LazyHTML.query(
             ~s(#tests-off-page-item-#{@changed} a[href="/tests/#{@changed}/edit"][data-workbench-open="test:#{@changed}"])
           )
           |> Enum.count() == 1

    # Click-away sits on the chip as a whole, so the toggle button is inside
    # it and one click on the button cannot both hide and re-show the popover.
    assert doc |> LazyHTML.query("#tests-off-page[phx-click-away]") |> Enum.count() == 1
    assert doc |> LazyHTML.query("#tests-off-page-popover[phx-click-away]") |> Enum.count() == 0

    assert text(doc, "#tests-off-page-item-#{@changed}") =~ "Changed by Bo · 12 s ago"
    assert doc |> LazyHTML.query("#tests-off-page-item-b a") |> Enum.count() == 0
    assert text(doc, "#tests-off-page-item-b") =~ "Deleted by Cy · 3 min ago"

    assert doc
           |> LazyHTML.query(~s(#tests-off-page-dismiss[phx-click="dismiss_off_page"]))
           |> Enum.count() == 1
  end

  test "the dot carries who and when for the hook; no mark, no dot" do
    doc =
      render_component(&ListChangeChip.change_dot/1,
        id: "a",
        mark: %{kind: :changed, text: "Changed by Bo", at: @now}
      )
      |> LazyHTML.from_fragment()

    [dot] = doc |> LazyHTML.query("[data-change-id]") |> Enum.to_list()
    assert LazyHTML.attribute(dot, "data-change-id") == ["a"]
    assert LazyHTML.attribute(dot, "data-change-text") == ["Changed by Bo"]
    assert LazyHTML.attribute(dot, "data-change-at") == ["2026-10-19T12:00:00Z"]

    assert render_component(&ListChangeChip.change_dot/1, id: "a", mark: nil) |> String.trim() ==
             ""
  end
end
