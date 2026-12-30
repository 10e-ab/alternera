defmodule AlterneraWeb.TimeRangeSwitchHidesDatesTest do
  @moduledoc """
  Tests that switching from custom time range to a preset (e.g. 7 days) hides the
  From/To date fields and clears any validation errors, across all views that use the time range filter.
  """

  use AlterneraWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Time Range Switch Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  # ---------------------------------------------------------------------------
  # Test Executions
  # ---------------------------------------------------------------------------

  describe "Test Executions – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("#executions-time-range-filter")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  # ---------------------------------------------------------------------------
  # Observatory
  # ---------------------------------------------------------------------------

  describe "Observatory – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("select[name='time_range'][phx-change='change_time_range']")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP tab
  # ---------------------------------------------------------------------------

  describe "HTTP tab – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("#time-range-filter")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  # ---------------------------------------------------------------------------
  # Connections tab
  # ---------------------------------------------------------------------------

  describe "Connections tab – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("#conn-time-range-filter")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="conn_date_from"/
      refute html =~ ~r/name="conn_date_to"/
    end
  end

  # ---------------------------------------------------------------------------
  # SSL Errors tab
  # ---------------------------------------------------------------------------

  describe "SSL Errors tab – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("#error-time-range-filter")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="errors_date_from"/
      refute html =~ ~r/name="errors_date_to"/
    end

    test "re-enables refresh button when switching from custom with errors to 7 days", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      # Clear date_from to trigger a filter error → refresh button becomes disabled
      view
      |> element("input[name='errors_date_from'][phx-change='change_errors_date_range']")
      |> render_change(%{"errors_date_from" => ""})

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days → filter_errors cleared → refresh button re-enabled
      view
      |> element("select[phx-change='change_errors_time_range']")
      |> render_change(%{"time_range" => "10080"})

      refute has_element?(view, "button[aria-label='Refresh'][disabled]")
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket Sessions tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Sessions tab – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("#ws-time-range")
      |> render_change(%{"time_range" => "10080"})

      html = render(view)
      refute html =~ ~r/name="ws_date_from"/
      refute html =~ ~r/name="ws_date_to"/
    end

    test "re-enables refresh button when switching from custom with errors to 7 days", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      # Clear date_from to trigger a filter error → refresh button becomes disabled
      view
      |> element("input[name='ws_date_from'][phx-change='change_ws_date_range']")
      |> render_change(%{"ws_date_from" => ""})

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days → filter_errors cleared → refresh button re-enabled
      view
      |> element("select[phx-change='change_ws_time_range']")
      |> render_change(%{"time_range" => "10080"})

      refute has_element?(view, "button[aria-label='Refresh'][disabled]")
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket Messages tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Messages tab – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true")

      render_async(view, 5_000)

      # First switch to custom (fills defaults)
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Now switch back to 7 days
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "10080"}
      })
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="ws_message_filters\[date_from\]"/
      refute html =~ ~r/name="ws_message_filters\[date_to\]"/
    end

    test "re-enables refresh button when switching from custom with errors to 7 days", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true")

      render_async(view, 5_000)

      # Switch to custom
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Clear date_from to trigger validation error
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days — should clear errors and re-enable refresh
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"time_range" => "10080"}
      })
      |> render_change()

      refute has_element?(view, "button[aria-label='Refresh'][disabled]")
    end
  end

  # ---------------------------------------------------------------------------
  # Simple Search
  # ---------------------------------------------------------------------------

  describe "Simple Search collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?search_tab=simple&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&search_filters_collapsed=true"
        )

      view
      |> form("[phx-change='time_range_changed']", %{
        "filters" => %{"time_range" => "10080"}
      })
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="filters\[date_from\]"/
      refute html =~ ~r/name="filters\[date_to\]"/
    end
  end

  describe "Simple Search expanded – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?search_tab=simple&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("select[name='filters[time_range]'][phx-change='time_range_changed']")
      |> render_change(%{"filters" => %{"time_range" => "10080"}})

      html = render(view)
      refute html =~ ~r/name="filters\[date_from\]"/
      refute html =~ ~r/name="filters\[date_to\]"/
    end
  end

  # ---------------------------------------------------------------------------
  # Advanced Search
  # ---------------------------------------------------------------------------

  describe "Advanced Search collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?search_tab=advanced&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&search_filters_collapsed=true"
        )

      view
      |> form("[phx-change='time_range_changed']", %{
        "filters" => %{"time_range" => "10080"}
      })
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="filters\[date_from\]"/
      refute html =~ ~r/name="filters\[date_to\]"/
    end
  end

  describe "Advanced Search expanded – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?search_tab=advanced&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("select[name='filters[time_range]'][phx-change='time_range_changed']")
      |> render_change(%{"filters" => %{"time_range" => "10080"}})

      html = render(view)
      refute html =~ ~r/name="filters\[date_from\]"/
      refute html =~ ~r/name="filters\[date_to\]"/
    end
  end
end
