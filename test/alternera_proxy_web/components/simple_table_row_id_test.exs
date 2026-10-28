defmodule AlterneraProxyWeb.Components.SimpleTableRowIdTest do
  @moduledoc """
  Both table components stamp a row's own id as `data-row-id`, so
  `AlterneraProxyWeb.ListHelpers.visible_row_ids/2` reads any list in the app
  the same way. `alternera_expandable_table` always did;
  `alternera_simple_table` did not, and a test against one of its eighteen
  call sites had to fall back to reading stream DOM ids and stripping the
  prefix off them.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.Component
  import Phoenix.LiveViewTest
  import AlterneraProxyWeb.AlterneraCoreComponents
  import AlterneraProxyWeb.ListHelpers

  defp table(assigns) do
    ~H"""
    <.alternera_simple_table id="rows" rows={@rows} row_id={@row_id}>
      <:col :let={row} label="Name">{row.name}</:col>
    </.alternera_simple_table>
    """
  end

  defp render_rows(rows, row_id \\ nil) do
    render_component(&table/1, rows: rows, row_id: row_id)
  end

  test "a row's own id becomes data-row-id" do
    html = render_rows([%{id: "alpha", name: "Alpha"}, %{id: "beta", name: "Beta"}])

    assert visible_row_ids(html, "#rows") == ["alpha", "beta"]
  end

  test "a row_id function overrides the id field" do
    rows = [%{id: "alpha", slug: "a-1", name: "Alpha"}]

    assert visible_row_ids(render_rows(rows, & &1.slug), "#rows") == ["a-1"]
  end

  test "a non-string id is stringified, as uuids and integers arrive" do
    html = render_rows([%{id: 42, name: "Forty-two"}])

    assert visible_row_ids(html, "#rows") == ["42"]
  end

  test "a row with no id omits the attribute rather than emitting an empty one" do
    html = render_rows([%{name: "Anonymous"}])

    assert visible_row_ids(html, "#rows") == []
    refute html =~ ~s(data-row-id="")
  end
end
