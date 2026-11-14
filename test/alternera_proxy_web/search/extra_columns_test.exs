defmodule AlterneraProxyWeb.Search.ExtraColumnsTest do
  use ExUnit.Case, async: true
  import Phoenix.LiveViewTest

  alias AlterneraProxyWeb.Search.ExtraColumns

  defp cell(column, row, timezone \\ "UTC") do
    render_component(&ExtraColumns.cell/1, column: column, row: row, timezone: timezone)
    |> LazyHTML.from_fragment()
    |> LazyHTML.text()
    |> String.trim()
  end

  test "the key is the label slugified, and the cell starts hidden" do
    column = ExtraColumns.column("HTTP/2 Stream", :http2_stream_id, :integer, "w-28")

    assert column.key == "http-2-stream"
    assert column.class == "hidden w-28"
    assert column.extra
  end

  test "values are formatted by the column's format" do
    at = ~U[2026-10-22 12:00:01.000000Z]

    assert cell(ExtraColumns.column("Size", :n, :bytes, "w-1"), %{n: 2048}) == "2.0 KB"
    assert cell(ExtraColumns.column("Took", :n, :duration_us, "w-1"), %{n: 1500}) == "1.5 ms"
    assert cell(ExtraColumns.column("Idle", :n, :duration_ms, "w-1"), %{n: 2}) == "2.0 ms"
    assert cell(ExtraColumns.column("Work", :n, :reductions, "w-1"), %{n: 17_833}) == "17.8k"
    assert cell(ExtraColumns.column("Work", :n, :reductions, "w-1"), %{n: 0}) == "0"
    assert cell(ExtraColumns.column("Flag", :n, :bool, "w-1"), %{n: false}) == "No"

    assert cell(ExtraColumns.column("At", :n, :datetime, "w-1"), %{n: at}) ==
             "2026-10-22 12:00:01"

    assert cell(ExtraColumns.column("Outcome", :n, :text, "w-1"), %{n: :client_aborted}) ==
             "client_aborted"
  end

  test "a URL loses its query string, which the details mask" do
    column = ExtraColumns.column("Forwarded URL", :url, :url, "w-1")
    assert cell(column, %{url: "https://example.com/a?token=secret"}) == "https://example.com/a"
  end

  test "no value, or a relationship that is not loaded, shows a dash" do
    column = ExtraColumns.column("Who", &Map.get(&1, :who), :text, "w-1")

    assert cell(column, %{who: nil}) == "-"
    assert cell(column, %{who: ""}) == "-"
    assert cell(ExtraColumns.column("Rel", :rel, :text, "w-1"), %{rel: %Ash.NotLoaded{}}) == "-"
  end
end
