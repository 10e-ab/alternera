defmodule AlterneraProxyWeb.ProxyMonitorCollapsedValidationTest do
  @moduledoc """
  Tests for collapsed filter bar date validation across all proxy monitor tabs,
  Test Executions, and Observatory.

  Covers in collapsed state:
  - Switching to custom fills default dates (non-empty)
  - Clearing a date shows a red border on that input (alternera-input-error)
  - Refresh button is disabled when there are validation errors
  - Dates persist from URL params in collapsed state
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Collapsed Validation Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  # ---------------------------------------------------------------------------
  # HTTP tab – collapsed bar (custom collapsed bar, not alternera_filter_panel)
  # ---------------------------------------------------------------------------

  describe "HTTP tab collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&time_range=60&monitor_filters_collapsed=true")

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_http_time_range']", %{"time_range" => "custom"})
      |> render_change()

      # The default dates arrive with the URL patch the parent LiveView makes
      # (`handle_params`); rendering before it lands reads empty fields.
      assert_patch(view)

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_date_range']", %{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error in collapsed bar", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      # Load with only date_to — date_from missing triggers error
      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      assert has_element?(view, ~s(button[aria-label="Refresh"][disabled]))
    end

    test "custom dates shown in collapsed bar from URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-06-01T09%3A00&date_to=2026-06-01T17%3A00&monitor_filters_collapsed=true"
        )

      html = render_async(view, 5_000)

      assert html =~ "2026-06-01T09:00"
      assert html =~ "2026-06-01T17:00"
    end
  end

  # ---------------------------------------------------------------------------
  # Connections tab – collapsed bar (custom collapsed bar, not alternera_filter_panel)
  # ---------------------------------------------------------------------------

  describe "Connections tab collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_conn_time_range']", %{"time_range" => "custom"})
      |> render_change()

      html = render(view)
      assert html =~ ~r/name="conn_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="conn_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_conn_date_range']", %{
        "conn_date_from" => "",
        "conn_date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end

  # ---------------------------------------------------------------------------
  # SSL Errors tab – collapsed bar (uses alternera_filter_panel)
  # ---------------------------------------------------------------------------

  describe "SSL Errors tab collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_errors_time_range']", %{"time_range" => "custom"})
      |> render_change()

      html = render(view)
      assert html =~ ~r/name="errors_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="errors_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_errors_date_range']", %{
        "errors_date_from" => "",
        "errors_date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error in collapsed bar", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      assert has_element?(view, ~s(button[aria-label="Refresh"][disabled]))
    end

    test "pause button in collapsed bar pauses and resumes", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view |> element(~s(#ssl-errors-tab button[aria-label="Pause"])) |> render_click()
      assert has_element?(view, ~s(#ssl-errors-tab button[aria-label="Resume"]))

      view |> element(~s(#ssl-errors-tab button[aria-label="Resume"])) |> render_click()
      assert has_element?(view, ~s(#ssl-errors-tab button[aria-label="Pause"]))
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket Sessions tab – collapsed bar (uses alternera_filter_panel)
  # ---------------------------------------------------------------------------

  describe "WebSocket Sessions tab collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_ws_time_range']", %{"time_range" => "custom"})
      |> render_change()

      html = render(view)
      assert html =~ ~r/name="ws_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="ws_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_ws_date_range']", %{
        "ws_date_from" => "",
        "ws_date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error in collapsed bar", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      assert has_element?(view, ~s(button[aria-label="Refresh"][disabled]))
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket Messages tab – collapsed bar (uses alternera_filter_panel)
  # ---------------------------------------------------------------------------

  describe "WebSocket Messages tab collapsed filter bar" do
    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      # Switch to custom first (fills defaults)
      view
      |> form("[phx-change='update_ws_message_filters']", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Now clear date_from — target the date form specifically (has .flex class)
      view
      |> form("form[phx-change='update_ws_message_filters'].flex", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error in collapsed bar", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      # Switch to custom
      view
      |> form("[phx-change='update_ws_message_filters']", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Clear date_from
      view
      |> form("form[phx-change='update_ws_message_filters'].flex", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      render(view)
      assert has_element?(view, ~s(button[aria-label="Refresh"][disabled]))
    end
  end

  # ---------------------------------------------------------------------------
  # Test Executions – collapsed bar (uses alternera_filter_panel)
  # URL param: tests_filters_collapsed=true
  # ---------------------------------------------------------------------------

  describe "Test Executions collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&tests_filters_collapsed=true")

      view
      |> form("form[phx-change='change_time_range'][phx-target]", %{"time_range" => "custom"})
      |> render_change()

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&tests_filters_collapsed=true"
        )

      view
      |> form("[phx-change='change_date_range']", %{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end

  # ---------------------------------------------------------------------------
  # Observatory – collapsed bar (uses alternera_filter_panel)
  # URL param: filters_collapsed=true
  # ---------------------------------------------------------------------------

  describe "Observatory collapsed filter bar" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/observatory?filters_collapsed=true")

      view
      |> form("form[phx-change='change_time_range']", %{"time_range" => "custom"})
      |> render_change()

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&filters_collapsed=true"
        )

      view
      |> form("[phx-change='change_date_range']", %{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end
end
