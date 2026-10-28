defmodule AlterneraProxyWeb.Components.PassthroughStatsComponentTest do
  @moduledoc """
  The HTTPS Fallback card's "Failure Reasons" breakdown reads one map that
  carries two key forms: live ETS counts are keyed by atom
  (`:no_active_ca`), rows read back from the database JSON column by string
  (`"no_active_ca"`). The collector merges both with a plain `Map.merge/2`.

  The formatter only knew the atom form, so a persisted reason rendered raw
  ("no_active_ca"), and a window spanning both sources showed the same reason
  on two rows with the count split between them.
  """

  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest, only: [render_component: 2]

  alias AlterneraProxyWeb.Components.PassthroughStatsComponent

  describe "fallback failure reasons" do
    test "a persisted (string) reason is formatted like the live atom" do
      html = render_card(%{"no_active_ca" => 7})

      assert reason_rows(html) == [{"No active ca", "7"}]
      refute html =~ "no_active_ca"
    end

    test "the same reason under both key forms folds into one summed row" do
      html = render_card(%{:no_active_ca => 3, "no_active_ca" => 12})

      assert reason_rows(html) == [{"No active ca", "15"}]
      assert length(String.split(html, "No active ca")) == 2, "the label must occur exactly once"
    end

    test "the SSL special case and the generic path agree across key forms" do
      html =
        render_card(%{
          "ssl_handshake_failed" => 5,
          :certificate_generation_failed => 2
        })

      assert reason_rows(html) == [
               {"SSL handshake failed", "5"},
               {"Certificate generation failed", "2"}
             ]
    end

    test "rows are ordered by count, then label" do
      html = render_card(%{"unknown" => 4, :ssl_handshake_failed => 4, "no_active_ca" => 9})

      assert reason_rows(html) == [
               {"No active ca", "9"},
               {"SSL handshake failed", "4"},
               {"Unknown", "4"}
             ]
    end
  end

  defp render_card(reasons) do
    render_component(&PassthroughStatsComponent.passthrough_stats_component/1,
      stats: stats(reasons),
      tenant_id: "00000000-0000-0000-0000-000000000000",
      streams: %{passthrough_hosts: []},
      stats_collapsed: false
    )
  end

  # The shape `PassthroughStatsCollector.format_stats_for_response/1` returns.
  # Everything outside `fallback.reasons` is empty, so the fallback breakdown
  # is the only one rendered and its rows are the only breakdown rows.
  defp stats(reasons) do
    %{
      intentional: %{connections: 0, bytes_sent: 0, bytes_received: 0},
      fallback: %{
        count: reasons |> Map.values() |> Enum.sum(),
        reasons: reasons,
        fallback_rate: 0.0
      },
      http: %{
        requests: 0,
        total_response_time: 0,
        status_codes: %{},
        reasons: %{},
        avg_response_time_us: 0,
        requests_per_second: 0.0
      }
    }
  end

  # `{label, count}` per breakdown row, in document order. Reading the rows
  # rather than the whole card keeps a count from matching an unrelated number.
  defp reason_rows(html) do
    html
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("div.flex.justify-between.text-sm")
    |> Enum.map(fn row ->
      [label, count] = row |> LazyHTML.query("span") |> Enum.map(&text/1)
      {label, count}
    end)
  end

  defp text(node), do: node |> LazyHTML.text() |> String.trim()
end
