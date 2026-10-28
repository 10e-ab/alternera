defmodule AlterneraProxyWeb.TimeRangeSwitchHidesDatesTest do
  @moduledoc """
  Tests that switching from custom time range to a preset (e.g. 7 days) hides the
  From/To date fields and clears any validation errors — in both collapsed and expanded mode,
  across all views that use the time range filter.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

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

  describe "Test Executions collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&tests_filters_collapsed=true"
        )

      view
      |> form("form[phx-change='change_time_range'][phx-target]", %{"time_range" => "10080"})
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  describe "Test Executions expanded – switching away from custom" do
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

  describe "Observatory collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&filters_collapsed=true"
        )

      view
      |> form("form[phx-change='change_time_range']", %{"time_range" => "10080"})
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  describe "Observatory expanded – switching away from custom" do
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

  describe "HTTP tab collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_http_time_range']", %{"time_range" => "10080"})
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="date_from"/
      refute html =~ ~r/name="date_to"/
    end
  end

  describe "HTTP tab expanded – switching away from custom" do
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

  describe "Connections tab collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_conn_time_range']", %{"time_range" => "10080"})
      |> render_change()

      html = render(view)
      refute html =~ ~r/name="conn_date_from"/
      refute html =~ ~r/name="conn_date_to"/
    end
  end

  describe "Connections tab expanded – switching away from custom" do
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

  describe "SSL Errors tab collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_errors_time_range']", %{"time_range" => "10080"})
      |> render_change()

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
      |> form("[phx-change='change_errors_date_range']", %{"errors_date_from" => ""})
      |> render_change()

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days → filter_errors cleared → refresh button re-enabled
      view
      |> form("[phx-change='change_errors_time_range']", %{"time_range" => "10080"})
      |> render_change()

      refute has_element?(view, "button[aria-label='Refresh'][disabled]")
    end
  end

  describe "SSL Errors tab expanded – switching away from custom" do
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
  end

  # ---------------------------------------------------------------------------
  # WebSocket Sessions tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Sessions tab collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&monitor_filters_collapsed=true"
        )

      render_async(view, 5_000)

      view
      |> form("[phx-change='change_ws_time_range']", %{"time_range" => "10080"})
      |> render_change()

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
      |> form("[phx-change='change_ws_date_range']", %{"ws_date_from" => ""})
      |> render_change()

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days → filter_errors cleared → refresh button re-enabled
      view
      |> form("[phx-change='change_ws_time_range']", %{"time_range" => "10080"})
      |> render_change()

      refute has_element?(view, "button[aria-label='Refresh'][disabled]")
    end
  end

  describe "WebSocket Sessions tab expanded – switching away from custom" do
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
  end

  # ---------------------------------------------------------------------------
  # WebSocket Messages tab
  # ---------------------------------------------------------------------------

  describe "WebSocket Messages tab collapsed – switching away from custom" do
    test "hides date fields when switching from custom to 7 days", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=websocket_messages&monitor_filters_collapsed=true")

      render_async(view, 5_000)

      # First switch to custom (fills defaults)
      view
      |> form("form:not(.flex)[phx-change='update_ws_message_filters']", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Now switch back to 7 days
      view
      |> form("form:not(.flex)[phx-change='update_ws_message_filters']", %{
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
      |> form("form:not(.flex)[phx-change='update_ws_message_filters']", %{
        "ws_message_filters" => %{"time_range" => "custom"}
      })
      |> render_change()

      # Clear date_from to trigger validation error
      view
      |> form("form.flex[phx-change='update_ws_message_filters']", %{
        "ws_message_filters" => %{"date_from" => "", "date_to" => "2026-01-01T18:00"}
      })
      |> render_change()

      assert has_element?(view, "button[aria-label='Refresh'][disabled]")

      # Switch to 7 days — should clear errors and re-enable refresh
      view
      |> form("form:not(.flex)[phx-change='update_ws_message_filters']", %{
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
