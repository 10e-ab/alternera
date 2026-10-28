defmodule AlterneraProxyWeb.ProxyMonitor.LiveFilterMaskedDataTest do
  @moduledoc """
  The monitor tabs match LIVE rows in memory, not in SQL, so they must mask
  a row before matching it — the same rule the database query applies while
  `allow_filter_on_masked_data` is off (`AlterneraProxy.Search.MaskedSearch`).
  Before, a header, query-param, body or payload filter admitted a live row
  on the strength of a value the screen hides, and the monitor was an
  oracle for exactly the traffic an attacker would watch.

  Rows are injected the way the recorder delivers them (see
  `http_tab_live_filter_test.exs` and `ws_messages_tab_live_filter_test.exs`).
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, not the per-test instance an async test gets, so the tenant's
  # mask lists have to be in the global one.
  use AlterneraProxyWeb.ConnCase, async: false
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache

  setup %{conn: conn} do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_query_params: ["token"],
        mask_body_patterns: [~s/(?i)"password"\\s*:\\s*"[^"]*"/],
        allow_filter_on_masked_data: false
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    # A log viewer: a tenant admin may see the recorded values, so their
    # filters match them as stored (MaskingAccess; the last test here).
    user =
      MaskingFixtures.member(tenant, "log_viewer", %{
        name: "Live Masked Filter User",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  describe "HTTP tab" do
    defp broadcast_exchange(view, marker, overrides) do
      exchange =
        Map.merge(
          %{
            id: Uniq.UUID.uuid7(),
            method: "GET",
            url: "https://#{marker}.example.test/path",
            status_code: 200,
            response_time_us: 1000,
            upstream_protocol: "HTTP/1.1",
            client_protocol: "HTTP/1.1",
            request_headers: %{},
            response_headers: %{},
            query_params: %{},
            request_body_preview: nil,
            response_body_preview: nil,
            request_body_size: 0,
            response_body_size: 20,
            requested_at: DateTime.utc_now(),
            responded_at: DateTime.utc_now(),
            direction: :forward,
            pipelines_applied: false,
            applied_pipeline_ids: []
          },
          overrides
        )

      send(
        view.pid,
        {:stream_batch, :http_exchanges,
         %{messages: [{:new_exchange, exchange}], count: 1, dropped: 0}}
      )

      render(view)
    end

    defp filter(view, filters) do
      view |> form("#filter-form", %{"filters" => filters}) |> render_change()
    end

    test "a header filter does not match a masked header value", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)
      filter(view, %{"headers" => "sekrit"})

      broadcast_exchange(view, "hidden-header-row", %{
        request_headers: %{"Authorization" => "Bearer sekrit"}
      })

      broadcast_exchange(view, "visible-header-row", %{
        request_headers: %{"X-Note" => "sekrit in the clear"}
      })

      html = render(view)
      refute html =~ "hidden-header-row"
      assert html =~ "visible-header-row"
    end

    test "a query-param filter does not match a masked param value", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)
      filter(view, %{"query_params" => "tok-123"})

      broadcast_exchange(view, "hidden-param-row", %{query_params: %{"Token" => "tok-123"}})
      broadcast_exchange(view, "visible-param-row", %{query_params: %{"q" => "tok-123"}})

      html = render(view)
      refute html =~ "hidden-param-row"
      assert html =~ "visible-param-row"
    end

    test "a body filter does not match inside a masked span", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)
      filter(view, %{"body" => "hunter2"})

      broadcast_exchange(view, "hidden-body-row", %{
        request_body_preview: ~s({"password": "hunter2"})
      })

      broadcast_exchange(view, "visible-body-row", %{
        request_body_preview: ~s({"note": "hunter2"})
      })

      html = render(view)
      refute html =~ "hidden-body-row"
      assert html =~ "visible-body-row"
    end
  end

  describe "WebSocket Messages tab" do
    defp broadcast_message(view, preview) do
      message = %{
        id: Uniq.UUID.uuid7(),
        session_id: Ecto.UUID.generate(),
        direction: "client_to_server",
        message_type: "text",
        payload_size: 100,
        payload_preview: preview,
        sequence_number: 1,
        timestamp: DateTime.utc_now(),
        is_truncated: false,
        is_masked: false,
        is_compressed: false,
        is_fragmented: false,
        opcode: 1,
        session: %{upstream_url: "wss://chat.example.test/socket"}
      }

      send(
        view.pid,
        {:stream_batch, :websocket_messages,
         %{messages: [{:websocket_message_created, message}], count: 1, dropped: 0}}
      )

      render(view)
    end

    test "a payload filter does not match inside a masked span", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"payload" => "hunter2"}})
      |> render_change()

      broadcast_message(view, ~s({"password": "hunter2", "marker": "hidden-ws-row"}))
      broadcast_message(view, ~s({"note": "hunter2", "marker": "visible-ws-row"}))

      html = render(view)
      refute html =~ "hidden-ws-row"
      assert html =~ "visible-ws-row"
    end
  end

  describe "a viewer who may see the recorded values" do
    setup %{tenant: tenant} do
      admin = MaskingFixtures.member(tenant, "tenant_admin", %{auto_pause_on_expand: false})
      {:ok, conn: log_in_user(build_conn(), admin)}
    end

    test "matches a live row on a masked header value, shown masked", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)
      filter(view, %{"headers" => "sekrit"})

      broadcast_exchange(view, "admin-header-row", %{
        request_headers: %{"Authorization" => "Bearer sekrit"}
      })

      html = render(view)
      assert html =~ "admin-header-row"
      refute html =~ "Bearer sekrit"
    end

    test "matches a live message inside a masked span, shown masked", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"payload" => "hunter2"}})
      |> render_change()

      broadcast_message(view, ~s({"password": "hunter2", "marker": "admin-ws-row"}))

      # The filter field carries the bare term; the payload would carry it
      # quoted.
      html = render(view)
      assert html =~ "admin-ws-row"
      refute html =~ "&quot;hunter2&quot;"
    end
  end
end
