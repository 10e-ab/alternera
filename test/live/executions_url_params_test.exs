defmodule ReactiveProxyWeb.ExecutionsUrlParamsTest do
  @moduledoc """
  Tests that filter parameters for the Test Executions tab are preserved in
  the URL and restored on page reload, and that date validation works correctly.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Executions URL Params Test User",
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

      {:ok, view, _html} = live(conn, "/tests?tests_tab=executions&time_range=180")

      html = render(view)
      assert html =~ ~r/value="180"[^>]*selected|selected[^>]*value="180"/
    end

    test "time_range=custom with dates is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      assert html =~ "2026-01-01T18:00"
    end

    test "fills default dates when switching to custom with empty dates", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)

      {:ok, view, _html} = live(conn, "/tests?tests_tab=executions&time_range=60")

      view
      |> element("select[phx-change='change_time_range']")
      |> render_change(%{"time_range" => "custom"})

      html = render(view)
      # Date inputs should be auto-filled when switching to custom
      assert html =~ ~r/name="date_from"\s+value="[^"]+"/
      assert html =~ ~r/name="date_to"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # Date range filling defaults
  # ---------------------------------------------------------------------------

  describe "custom date range default filling" do
    test "auto-fills date_from when only date_to is in URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&time_range=custom&date_to=2026-01-01T18%3A00")

      html = render(view)
      # date_to is preserved
      assert html =~ "2026-01-01T18:00"
      # date_from should be auto-filled (not empty)
      assert html =~ ~r/name="date_from"\s+value="[^"]+"/
    end

    test "auto-fills date_to when only date_from is in URL", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00")

      html = render(view)
      assert html =~ "2026-01-01T08:00"
      # date_to should be auto-filled (not empty)
      assert html =~ ~r/name="date_to"\s+value="[^"]+"/
    end
  end

  # ---------------------------------------------------------------------------
  # Date range validation
  # ---------------------------------------------------------------------------

  describe "date range validation" do
    test "shows date_from error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows date_to error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("[name='date_to'][phx-change='change_date_range']")
      |> render_change(%{"date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"
    end

    test "clears date_from error when date is re-entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/tests?tests_tab=executions&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"

      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => "2026-01-01T06:00"})

      html = render(view)
      refute html =~ "From date is required"
    end

    test "no validation error when time_range is not custom", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, _view, html} = live(conn, "/tests?tests_tab=executions&time_range=60")

      refute html =~ "From date is required"
      refute html =~ "To date is required"
    end
  end

  # ---------------------------------------------------------------------------
  # Filter preservation
  # ---------------------------------------------------------------------------

  describe "filter URL param preservation" do
    test "result filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&tests_result=success&time_range=60")

      html = render(view)
      assert html =~ ~r/value="success"[^>]*selected|selected[^>]*value="success"/
    end

    test "type filter is restored on page reload", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(conn, "/tests?tests_tab=executions&tests_type=mock&time_range=60")

      html = render(view)
      assert html =~ ~r/value="mock"[^>]*selected|selected[^>]*value="mock"/
    end
  end
end
