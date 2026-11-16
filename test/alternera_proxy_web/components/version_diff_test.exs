defmodule AlterneraProxyWeb.Components.VersionDiffTest do
  @moduledoc """
  A field with no value on one side (added or removed) reads as such, never
  as the literal `nil`; added text of several lines is a line diff; each
  field's diff scrolls inside a box of its own.
  """
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Components.VersionDiff

  defp rendered(changes),
    do: render_component(&VersionDiff.version_changes/1, changes: changes)

  test "a value added on one line shows (none) before it" do
    html = rendered(%{"note" => %{from: nil, to: "Use the v2 API"}})

    assert html =~ "(none)"
    assert html =~ "Use the v2 API"
    refute html =~ ">nil<"
  end

  test "text of several lines added is a line diff with every line added" do
    html = rendered(%{"note" => %{from: nil, to: "first line\nsecond line"}})

    assert html =~ ~s(data-diff-line="added")
    refute html =~ ~s(data-diff-line="removed")
    refute html =~ "nil"
  end

  test "each field's diff is a box of its own the keyboard can scroll" do
    long = Enum.map_join(1..500, "\n", &"line #{&1}")
    changes = %{"body" => %{from: nil, to: long}, "name" => %{from: "a", to: "b"}}
    document = changes |> rendered() |> LazyHTML.from_fragment()

    boxes = LazyHTML.query(document, "[data-field-diff]")
    assert boxes |> LazyHTML.attribute("data-field-diff") |> Enum.sort() == ["body", "name"]
    assert LazyHTML.attribute(boxes, "tabindex") == ["0", "0"]

    assert "Changes to body" in LazyHTML.attribute(boxes, "aria-label")

    # The box scrolls the line diff both ways: the table has no horizontal
    # scroll of its own, whose bar would sit out of view below.
    assert LazyHTML.query(document, "[data-field-diff=body] .overflow-x-auto") |> Enum.empty?()
  end

  test "without a cap there is no box to focus, and the line diff scrolls itself" do
    html =
      render_component(&VersionDiff.version_changes/1,
        changes: %{"body" => %{from: "a\nb", to: "a\nc"}},
        max_height: nil
      )

    document = LazyHTML.from_fragment(html)

    assert LazyHTML.query(document, "[data-field-diff]") |> LazyHTML.attribute("tabindex") == []
    refute LazyHTML.query(document, "[data-field-diff] .overflow-x-auto") |> Enum.empty?()
  end

  # Visual only: the class is the one thing to check. A long new value
  # wraps over many lines; the old side stays by its first.
  test "a one-line change keeps the old value at the top beside a long new one" do
    html = rendered(%{"body" => %{from: nil, to: String.duplicate("x", 5_000)}})

    [box] =
      html |> LazyHTML.from_fragment() |> LazyHTML.query("[data-simple-diff]") |> Enum.to_list()

    assert box |> LazyHTML.attribute("class") |> hd() =~ "items-start"
  end
end
