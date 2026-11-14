defmodule AlterneraProxyWeb.Components.VersionDiffTest do
  @moduledoc """
  A field with no value on one side (added or removed) reads as such, never
  as the literal `nil`; added text of several lines is a line diff.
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
end
