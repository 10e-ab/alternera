defmodule AlterneraWeb.TimelineChartLegendTest do
  @moduledoc """
  The Recording Queue chart's legend is markup and its lines are drawn by the
  hook. A legend button hides the line of its name and shows that line's
  colour, so the two must agree, and with the buffers the tab lists.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias AlterneraWeb.Components.TimelineChart
  alias AlterneraWeb.ProxyMonitor.MetricsTab

  @hook File.read!("assets/js/hooks/timeline_chart.js")

  test "the recording queue's legend names the lines the hook draws" do
    html =
      render_component(&TimelineChart.timeline_chart/1,
        id: "chart",
        graph: "recording_depth",
        graph_types: [{"recording_depth", "Recording Queue", "hero-queue-list"}],
        has_data: true
      )

    legend =
      for button <- html |> LazyHTML.from_fragment() |> LazyHTML.query("button[data-series]") do
        [colour] = Regex.run(~r/#[0-9A-F]{6}/, LazyHTML.to_html(button))
        {button |> LazyHTML.text() |> String.trim(), colour}
      end

    [_, colours] = Regex.run(~r/recording_depth: \[([^\]]+)\]/, @hook)
    colours = Enum.map(Regex.scan(~r/#[0-9A-F]{6}/, colours), &hd/1)

    [_, series] = Regex.run(~r/case "recording_depth":\s+return \[(.+?)\n\s+\]/s, @hook)
    names = Enum.map(Regex.scan(~r/name: "([^"]+)"/, series), &List.last/1)

    assert legend == Enum.zip(names, colours)

    # What names the lines once data arrives, and the bucket field of each.
    [_, fields, drawn] =
      Regex.run(
        ~r/transformRecordingDepthData\(.+?fields = \[(.+?)\];.+?names = \[(.+?)\];/s,
        @hook
      )

    buffers = for {prefix, label} <- MetricsTab.recording_buffers(), do: {"#{prefix}", label}
    assert Enum.zip(quoted(fields), quoted(drawn)) == buffers
    assert names == Enum.map(buffers, &elem(&1, 1))
  end

  defp quoted(list), do: Enum.map(Regex.scan(~r/"([^"]+)"/, list), &List.last/1)
end
