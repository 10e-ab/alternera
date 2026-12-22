defmodule AlterneraWeb.Components.PictureLayoutTest do
  @moduledoc """
  The landscape's columns are ordered so that fewer lines cross: a client
  that only reaches the busiest client's last pipeline is drawn next to it
  rather than above all the busiest client's lines.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraWeb.Components.Picture

  defp node(id, name, calls), do: %{id: id, name: name, badge: "X", sub: "", calls: calls}

  # The text of a column's boxes, top to bottom.
  defp column(html, class) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("g.#{class}")
    |> Enum.map(fn g ->
      y = g |> LazyHTML.query("rect") |> LazyHTML.attribute("y") |> hd() |> String.to_integer()
      name = g |> LazyHTML.query("text") |> Enum.map_join(" ", &String.trim(LazyHTML.text(&1)))
      {y, name}
    end)
    |> Enum.sort()
    |> Enum.map(&elem(&1, 1))
  end

  test "a quiet client that reaches only one pipeline sits beside it" do
    # Busiest first: the busy client and the direct calls on top. The quiet
    # client reaches only "direct", which the busy client also reaches.
    left = [node("busy", "Busy", 900), node("quiet", "Quiet", 4)]
    right = [node("erp", "ERP", 800), node("crm", "CRM", 100)]

    flows = [
      %{id: "direct", name: "No pipeline", from: ["busy", "quiet"], to: ["crm"], calls: 104},
      %{id: "p1", name: "One", from: ["busy"], to: ["erp"], calls: 500},
      %{id: "p2", name: "Two", from: ["busy"], to: ["erp"], calls: 300}
    ]

    html =
      render_component(&Picture.landscape/1,
        left: left,
        right: right,
        flows: flows,
        label: "The landscape"
      )

    chips = column(html, "alternera-pic-chip")
    nodes = column(html, "alternera-pic-node")

    # "No pipeline" leads to CRM, so it and the quiet client move to the
    # side CRM is on; no line crosses another.
    assert List.last(chips) == "No pipeline"
    assert Enum.find_index(nodes, &(&1 =~ "Quiet")) > Enum.find_index(nodes, &(&1 =~ "Busy"))
    assert Enum.find_index(nodes, &(&1 =~ "CRM")) > Enum.find_index(nodes, &(&1 =~ "ERP"))
  end
end
