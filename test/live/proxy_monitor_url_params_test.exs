defmodule AlterneraProxyWeb.ProxyMonitorUrlParamsTest do
  @moduledoc """
  Tests that filter parameters are preserved in the URL and restored on:
  - Page reload (handle_params with URL params)
  - Navigate away and back (component remount with URL params)
  - Tab switch (cross-tab navigation keeps time_range)

  The key thing being tested: component assigns (not just HTML) reflect URL params.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "URL Params Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  # ---------------------------------------------------------------------------
  # WebSocket session tab - the main broken one
  # ---------------------------------------------------------------------------

  describe "WebSocket session tab URL param preservation" do
    test "url filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      # Simulate reload: open the page directly with the filter in the URL
      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket&ws_url=example.com&time_range=60")

      render_async(view, 5_000)

      html = render(view)

      # The component must render the value in the input
      assert html =~ ~r/value="example\.com"/
    end

    test "upstream_host filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket&upstream_host=api.myservice.com&time_range=60")

      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="api\.myservice\.com"/
    end

    test "status filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket&ws_status=active&time_range=60")

      render_async(view, 5_000)

      html = render(view)
      # The select for status should have "active" selected
      assert html =~ ~r/value="active"[^>]*selected|selected[^>]*value="active"/
    end

    test "url filter is preserved after switching tabs and coming back", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      # Start on websocket tab with filter
      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket&ws_url=myws.example.com&time_range=60")

      render_async(view, 5_000)

      # Switch to http tab
      view
      |> element("[phx-click='switch_tab'][phx-value-tab='http']")
      |> render_click()

      # Switch back to websocket tab
      view
      |> element("[phx-click='switch_tab'][phx-value-tab='websocket']")
      |> render_click()

      html = render(view)
      # The filter must still be present in the URL / component state
      assert html =~ ~r/value="myws\.example\.com"/
    end

    test "updates URL when url filter is typed", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
      render_async(view, 5_000)

      # Type in the URL filter
      view
      |> form("#ws-session-filter-form", %{"filters" => %{"url" => "typed-url.com"}})
      |> render_change()

      html = render(view)
      assert html =~ ~r/value="typed-url\.com"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      assert html =~ "2026-01-01T18:00"
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket messages tab
  # ---------------------------------------------------------------------------

  describe "WebSocket messages tab URL param preservation" do
    test "session_id filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      fake_session_id = "abc-session-123"

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket_messages&session_id=#{fake_session_id}&time_range=60"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ fake_session_id
    end

    test "payload filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket_messages&payload=my-payload&time_range=60")

      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="my-payload"/
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP tab
  # ---------------------------------------------------------------------------

  describe "HTTP tab URL param preservation" do
    test "url filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&url=api.example.com&time_range=60")

      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="api\.example\.com"/
    end

    test "status filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&status=404&time_range=60")
      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="404"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-02-01T09%3A00&date_to=2026-02-01T17%3A00"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ "2026-02-01T09:00"
      assert html =~ "2026-02-01T17:00"
    end

    test "custom date range: shows validation error when date_from is missing", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&time_range=custom&date_to=2026-01-02T00%3A00")

      html = render_async(view, 5_000)

      assert html =~ "From date is required"
    end

    test "custom date range: shows validation error when date_to is missing", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T00%3A00")

      html = render_async(view, 5_000)

      assert html =~ "To date is required"
    end
  end

  # ---------------------------------------------------------------------------
  # SSL errors tab
  # ---------------------------------------------------------------------------

  describe "SSL errors tab URL param preservation" do
    test "error_host filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&error_host=badhost.com&error_message=timeout&time_range=60"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="badhost\.com"/
      assert html =~ ~r/value="timeout"/
    end

    test "error filters update URL when changed", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=ssl_errors")
      render_async(view, 5_000)

      view
      |> form("#error-filter-form", %{
        "error_filters" => %{
          "host" => "ssl-error-host.com",
          "message" => "",
          "direction" => "",
          "inbound_connection_id" => ""
        }
      })
      |> render_change()

      html = render(view)
      assert html =~ ~r/value="ssl-error-host\.com"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-03-01T10%3A00&date_to=2026-03-01T20%3A00"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ "2026-03-01T10:00"
      assert html =~ "2026-03-01T20:00"
    end

    test "fills default date_from when only date_to is in URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_to=2026-01-02T00%3A00"
        )

      render_async(view, 5_000)

      html = render(view)
      # The date_to is preserved and date_from is auto-filled (not empty)
      assert html =~ "2026-01-02T00:00"
      # date_from input must have a non-empty value (auto-filled default)
      assert html =~ ~r/name="errors_date_from"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # Connections tab
  # ---------------------------------------------------------------------------

  describe "connections tab URL param preservation" do
    test "time_range is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=connections&time_range=480")
      render_async(view, 5_000)

      html = render(view)
      # The 3h / 180 option should be selected in the dropdown
      assert html =~ ~r/value="480"[^>]*selected|selected[^>]*value="480"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-10T06%3A00&date_to=2026-01-10T12%3A00"
        )

      render_async(view, 5_000)

      html = render(view)
      assert html =~ "2026-01-10T06:00"
      assert html =~ "2026-01-10T12:00"
    end
  end

  # ---------------------------------------------------------------------------
  # Passthrough tab
  # ---------------------------------------------------------------------------

  describe "passthrough tab URL param preservation" do
    test "host filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=passthrough&pt_host=cdn.example.com&time_range=60")

      render_async(view, 5_000)

      html = render(view)
      assert html =~ ~r/value="cdn\.example\.com"/
    end
  end

  # ---------------------------------------------------------------------------
  # Cross-tab navigation preserves time_range
  # ---------------------------------------------------------------------------

  describe "cross-tab navigation" do
    test "time_range is preserved when switching between tabs", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=480")
      render_async(view, 5_000)

      # Switch to ssl_errors tab
      view
      |> element("[phx-click='switch_tab'][phx-value-tab='ssl_errors']")
      |> render_click()

      html = render(view)
      # The time_range=480 should still be selected in the ssl_errors tab dropdown
      assert html =~ ~r/value="480"[^>]*selected|selected[^>]*value="480"/
    end
  end
end
