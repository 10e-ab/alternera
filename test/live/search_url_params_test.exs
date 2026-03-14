defmodule ReactiveProxyWeb.SearchUrlParamsTest do
  @moduledoc """
  Tests that filter parameters are preserved in the URL and restored on:
  - Page reload (handle_params with URL params)
  - Tab switch between simple and advanced search
  - Validation: missing dates in custom range show errors
  - Collapsed filter bar: default dates and validation
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Search URL Params Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  # ---------------------------------------------------------------------------
  # Time range restoration
  # ---------------------------------------------------------------------------

  describe "time_range URL param preservation" do
    test "time_range is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/search?time_range=180")

      html = render(view)
      # The 3h / 180 option should be selected in the dropdown
      assert html =~ ~r/value="180"[^>]*selected|selected[^>]*value="180"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      assert html =~ "2026-01-01T18:00"
    end

    test "switching to custom fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/search?time_range=60")

      view
      |> element("select[name='filters[time_range]']")
      |> render_change(%{"filters" => %{"time_range" => "custom"}})

      html = render(view)
      # Date inputs should be auto-filled with defaults (not empty)
      assert html =~ ~r/name="filters\[date_from\]"\s+value="[^"]+"/
      assert html =~ ~r/name="filters\[date_to\]"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # URL filter preservation
  # ---------------------------------------------------------------------------

  describe "filter URL param preservation" do
    test "url filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/search?url=api.example.com&time_range=60")

      html = render(view)
      assert html =~ "api.example.com"
    end

    test "status filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/search?status=404&time_range=60")

      html = render(view)
      assert html =~ "404"
    end

    test "id filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      valid_id = "550e8400-e29b-41d4-a716-446655440000"

      {:ok, view, _html} = live(conn, "/search?id=#{valid_id}&time_range=60")

      html = render(view)
      assert html =~ valid_id
    end
  end

  # ---------------------------------------------------------------------------
  # Search tab preservation
  # ---------------------------------------------------------------------------

  describe "search tab preservation" do
    test "simple search tab is default", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/search")

      # Simple search tab should be visible
      assert html =~ "simple" or html =~ "Simple"
    end

    test "advanced search tab is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, _view, html} = live(conn, "/search?search_tab=advanced")

      assert html =~ "advanced" or html =~ "Advanced"
    end
  end

  # ---------------------------------------------------------------------------
  # Date range validation
  # ---------------------------------------------------------------------------

  describe "date range validation" do
    test "shows date_from required error when only date_to is in URL", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, _view, html} =
        live(conn, "/search?time_range=custom&date_to=2026-01-01T18%3A00")

      assert html =~ "From date is required"
    end

    test "shows validation error when date_from is cleared after having both dates", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      # Clear date_from to trigger validation
      view
      |> form("[phx-change='update_filters']", %{
        "filters" => %{
          "time_range" => "custom",
          "date_from" => "",
          "date_to" => "2026-01-01T18:00"
        }
      })
      |> render_change()

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows validation error when date_to is cleared", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> form("[phx-change='update_filters']", %{
        "filters" => %{
          "time_range" => "custom",
          "date_from" => "2026-01-01T08:00",
          "date_to" => ""
        }
      })
      |> render_change()

      html = render(view)
      assert html =~ "To date is required"
    end

    test "no validation error when time_range is not custom", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/search?time_range=60")

      refute html =~ "From date is required"
      refute html =~ "To date is required"
    end
  end

  # ---------------------------------------------------------------------------
  # Collapsed filter bar
  # ---------------------------------------------------------------------------

  describe "collapsed filter bar" do
    test "switching to custom in collapsed bar fills default dates", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/search?time_range=60&search_filters_collapsed=true")

      view
      |> form("[phx-change='time_range_changed']", %{"filters" => %{"time_range" => "custom"}})
      |> render_change()

      html = render(view)
      # Both date inputs should be auto-filled (non-empty values)
      assert html =~ ~r/name="filters\[date_from\]"\s+[^>]*value="[^"]+"/
      assert html =~ ~r/name="filters\[date_to\]"\s+[^>]*value="[^"]+"/
    end

    test "validation error disables search button in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      # Load with custom range but missing date_from — should have error
      {:ok, _view, html} =
        live(
          conn,
          "/search?time_range=custom&date_to=2026-01-01T18%3A00&search_filters_collapsed=true"
        )

      # Search button should be disabled (has the disabled attribute)
      assert html =~ ~r/disabled[^>]*phx-click="search"|phx-click="search"[^>]*disabled/s or
               html =~ "cursor-not-allowed"
    end

    test "invalid date_from input shows red border in collapsed bar", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/search?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00&search_filters_collapsed=true"
        )

      # Clear date_from to trigger validation error via the collapsed date form
      view
      |> form("[phx-change='update_filters']", %{
        "filters" => %{
          "date_from" => "",
          "date_to" => "2026-01-01T18:00"
        }
      })
      |> render_change()

      html = render(view)
      # Red border class should appear on the date_from input
      assert html =~ "border-red-500"
    end

    test "custom dates restored when page reloads in collapsed state", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} =
        live(
          conn,
          "/search?time_range=custom&date_from=2026-06-01T09%3A00&date_to=2026-06-01T17%3A00&search_filters_collapsed=true"
        )

      assert html =~ "2026-06-01T09:00"
      assert html =~ "2026-06-01T17:00"
    end
  end
end
