defmodule AlterneraWeb.Features.FeatureCaseTest do
  @moduledoc "What `AlterneraWeb.FeatureCase` promises about the URL it reads."

  use AlterneraWeb.FeatureCase, async: true

  import Alternera.TestHelpers

  test "a patch PhoenixTest took and dropped is still read", %{conn: conn} do
    tenant = create_tenant()
    user = create_user(%{current_tenant_id: tenant.id, timezone: "UTC"})

    session = conn |> log_in_user(user) |> visit("/monitor?monitor_tab=websocket_messages")
    %{proxy: {ref, topic, _}, pid: pid} = session.view

    # A key of another tab: this one publishes its own page after each load, so
    # a load that ends late would take `ws_messages_page` out of the URL again.
    send(pid, {:row_expansion, {:expansion_changed, %{"http_page" => "2"}}})

    _ = :sys.get_state(pid)
    _ = Phoenix.LiveViewTest.render(session.view)

    # What `assert_patch(view, 0)` does to a patch that lands as it gives up.
    assert_received {^ref, {:patch, ^topic, %{to: "/monitor" <> _}}}

    assert_url(session, "/monitor",
      query_params: %{
        "monitor_tab" => "websocket_messages",
        "time_range" => "60",
        "stats_collapsed" => "false",
        "monitor_filters_collapsed" => "true",
        "http_page" => "2"
      }
    )
  end
end
