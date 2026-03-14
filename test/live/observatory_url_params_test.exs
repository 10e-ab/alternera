defmodule ReactiveProxyWeb.ObservatoryUrlParamsTest do
  @moduledoc """
  Tests that URL parameters for the Observatory page are preserved and
  restored correctly, and that date validation works for custom ranges.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Observatory URL Params Test User",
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

      {:ok, view, _html} = live(conn, "/observatory?time_range=720")

      html = render(view)
      assert html =~ ~r/value="720"[^>]*selected|selected[^>]*value="720"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      assert html =~ "2026-01-01T18:00"
    end

    test "fills default dates when switching to custom", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/observatory?time_range=1440")

      view
      |> element("[phx-change='change_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      # Date inputs should be auto-filled with defaults
      assert html =~ ~r/name="date_from"\s+value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # Date range default filling
  # ---------------------------------------------------------------------------

  describe "custom date range default filling" do
    test "auto-fills date_from when only date_to is in URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/observatory?time_range=custom&date_to=2026-01-01T18%3A00")

      html = render(view)
      assert html =~ "2026-01-01T18:00"
      # date_from auto-filled (non-empty value)
      assert html =~ ~r/name="date_from"\s+value="[^"]+"/
    end

    test "auto-fills date_to when only date_from is in URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/observatory?time_range=custom&date_from=2026-01-01T08%3A00")

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      # date_to auto-filled (non-empty value)
      assert html =~ ~r/name="date_to"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # Date range validation
  # ---------------------------------------------------------------------------

  describe "date range validation" do
    test "shows date_from error when date_from is cleared in custom range", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows date_to error when date_to is cleared in custom range", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/observatory?time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("[name='date_to'][phx-change='change_date_range']")
      |> render_change(%{"date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"
    end

    test "no validation error when time_range is not custom", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/observatory?time_range=1440")

      refute html =~ "From date is required"
      refute html =~ "To date is required"
    end
  end

  # ---------------------------------------------------------------------------
  # Tab preservation
  # ---------------------------------------------------------------------------

  describe "tab preservation" do
    test "load tab is default", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/observatory")

      assert html =~ "load" or html =~ "Load"
    end

    test "system tab is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/observatory?tab=system")

      assert html =~ "system" or html =~ "System"
    end
  end
end
