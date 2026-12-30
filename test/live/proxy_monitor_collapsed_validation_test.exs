defmodule AlterneraWeb.ProxyMonitorCollapsedValidationTest do
  @moduledoc """
  Date validation in the filter card's always visible row, with More filters
  folded, across the monitor tabs, Test Executions and Observatory.

  Covers:
  - Switching to custom fills default dates (non-empty)
  - Clearing a date shows a red border on that input (alternera-input-error)
  - Refresh button is disabled when there are validation errors
  - Dates persist from URL params
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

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
  # HTTP tab
  # ---------------------------------------------------------------------------

  describe "HTTP tab with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&time_range=60&monitor_filters_collapsed=true")

      render_async(view, 5_000)

      view
      |> element("select[phx-change='change_http_time_range']")
      |> render_change(%{"time_range" => "custom"})

      # The default dates arrive with the URL patch the parent LiveView makes
      # (`handle_params`); rendering before it lands reads empty fields.
      assert_patch(view)

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("input[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error", %{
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

    test "custom dates shown from the URL", %{conn: conn, user: user} do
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
  # Connections tab
  # ---------------------------------------------------------------------------

  describe "Connections tab with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("select[phx-change='change_conn_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      assert html =~ ~r/name="conn_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="conn_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("input[name='conn_date_from'][phx-change='change_conn_date_range']")
      |> render_change(%{
        "conn_date_from" => "",
        "conn_date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end

  # ---------------------------------------------------------------------------
  # SSL Errors tab
  # ---------------------------------------------------------------------------

  describe "SSL Errors tab with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("select[phx-change='change_errors_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      assert html =~ ~r/name="errors_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="errors_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("input[name='errors_date_from'][phx-change='change_errors_date_range']")
      |> render_change(%{
        "errors_date_from" => "",
        "errors_date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error", %{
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

    test "pause button pauses and resumes", %{conn: conn, user: user} do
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
  # WebSocket Sessions tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Sessions tab with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=60&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("select[phx-change='change_ws_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      assert html =~ ~r/name="ws_date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="ws_date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> element("input[name='ws_date_from'][phx-change='change_ws_date_range']")
      |> render_change(%{
        "ws_date_from" => "",
        "ws_date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error", %{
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
  # WebSocket Messages tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Messages tab with the filters folded" do
    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      # Switch to custom first (fills defaults)
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Now clear date_from — target the date form specifically (has .flex class)
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "alternera-input-error"
    end

    test "refresh button disabled when validation error", %{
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
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Clear date_from
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      render(view)
      assert has_element?(view, ~s(button[aria-label="Refresh"][disabled]))
    end
  end

  # ---------------------------------------------------------------------------
  # Test Executions
  # URL param: tests_filters_collapsed=true
  # ---------------------------------------------------------------------------

  describe "Test Executions with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&tests_filters_collapsed=true")

      view
      |> element("select[phx-change='change_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&tests_filters_collapsed=true"
        )

      view
      |> element("input[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end

  # ---------------------------------------------------------------------------
  # Observatory
  # URL param: filters_collapsed=true
  # ---------------------------------------------------------------------------

  describe "Observatory with the filters folded" do
    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/observatory?filters_collapsed=true")

      view
      |> element("select[phx-change='change_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      assert html =~ ~r/name="date_from"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+[^>]*value="[^"]+"/
    end

    test "clearing date_from shows red border", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&filters_collapsed=true"
        )

      view
      |> element("input[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{
        "date_from" => "",
        "date_to" => "2026-01-01T18:00"
      })

      html = render(view)
      assert html =~ "alternera-input-error"
    end
  end
end
