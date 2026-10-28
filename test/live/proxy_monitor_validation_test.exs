defmodule AlterneraProxyWeb.ProxyMonitorValidationTest do
  @moduledoc """
  Tests for filter validation across all proxy monitor tabs.

  Covers:
  - Custom date range validation (date_from / date_to required)
  - UUID field validation (inbound_connection_id, connection_id, id)
  - Size filter validation (request_body_size, response_body_size, size_min, size_max)
  - Refresh button is disabled when validation errors are present
  - Errors clear when valid values are entered
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Validation Test User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, tenant: tenant, user: user}
  end

  # ---------------------------------------------------------------------------
  # HTTP tab – date range validation
  # ---------------------------------------------------------------------------

  describe "HTTP tab date range validation" do
    test "clears date_from error when date is entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      # Load with custom range but only date_to filled → date_from error expected after a change
      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      # Clear date_from to trigger validation error
      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"

      # Now fix it — error should clear
      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => "2026-01-01T06:00"})

      html = render(view)
      refute html =~ "From date is required"
    end

    test "clears date_to error when date is entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='date_to'][phx-change='change_date_range']")
      |> render_change(%{"date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"

      view
      |> element("[name='date_to'][phx-change='change_date_range']")
      |> render_change(%{"date_to" => "2026-01-01T20:00"})

      html = render(view)
      refute html =~ "To date is required"
    end

    test "refresh button is disabled while date errors are present", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=http&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='date_from'][phx-change='change_date_range']")
      |> render_change(%{"date_from" => ""})

      html = render(view)
      assert html =~ "Fix validation errors first"
      # Refresh button has disabled attribute
      assert html =~ ~r/disabled[^>]*Fix validation errors|Fix validation errors[^<]*disabled/
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP tab – UUID field validation
  # ---------------------------------------------------------------------------

  describe "HTTP tab UUID validation" do
    test "shows error for invalid UUID in id filter", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"id" => "not-a-uuid"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"
    end

    test "shows error for invalid UUID in connection_id filter", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"connection_id" => "bad-id"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"
    end

    test "clears UUID error when valid UUID is entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"id" => "bad"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"

      view
      |> form("#filter-form", %{"filters" => %{"id" => "550e8400-e29b-41d4-a716-446655440000"}})
      |> render_change()

      html = render(view)
      refute html =~ "Must be a valid UUID"
    end

    test "no error for empty id field", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"id" => ""}})
      |> render_change()

      html = render(view)
      refute html =~ "Must be a valid UUID"
    end
  end

  # ---------------------------------------------------------------------------
  # HTTP tab – size filter validation
  # ---------------------------------------------------------------------------

  describe "HTTP tab size filter validation" do
    test "shows error for invalid request_body_size format", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"request_body_size" => "invalid"}})
      |> render_change()

      html = render(view)
      assert html =~ "Invalid format"
    end

    test "shows error for invalid response_body_size format", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"response_body_size" => "not-a-size"}})
      |> render_change()

      html = render(view)
      assert html =~ "Invalid format"
    end

    test "accepts valid size formats", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      for valid <- [">100", ">100KB", ">=1MB", "<500KB", ">100&<1MB"] do
        view
        |> form("#filter-form", %{"filters" => %{"request_body_size" => valid}})
        |> render_change()

        html = render(view)
        refute html =~ "Invalid format", "expected no error for #{valid}"
      end
    end

    test "clears size error when field is cleared", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"request_body_size" => "bad"}})
      |> render_change()

      html = render(view)
      assert html =~ "Invalid format"

      view
      |> form("#filter-form", %{"filters" => %{"request_body_size" => ""}})
      |> render_change()

      html = render(view)
      refute html =~ "Invalid format"
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket session tab – date range & UUID validation
  # ---------------------------------------------------------------------------

  describe "WebSocket session tab validation" do
    test "shows date_from error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='ws_date_from'][phx-change='change_ws_date_range']")
      |> render_change(%{"ws_date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows date_to error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='ws_date_to'][phx-change='change_ws_date_range']")
      |> render_change(%{"ws_date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"
    end

    test "shows error for invalid UUID in inbound_connection_id", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
      render_async(view, 5_000)

      view
      |> form("#ws-session-filter-form", %{
        "filters" => %{"inbound_connection_id" => "not-a-uuid"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"
    end

    test "clears UUID error when valid UUID is entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket")
      render_async(view, 5_000)

      view
      |> form("#ws-session-filter-form", %{"filters" => %{"inbound_connection_id" => "bad"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"

      view
      |> form("#ws-session-filter-form", %{
        "filters" => %{"inbound_connection_id" => "550e8400-e29b-41d4-a716-446655440000"}
      })
      |> render_change()

      html = render(view)
      refute html =~ "Must be a valid UUID"
    end
  end

  # ---------------------------------------------------------------------------
  # SSL errors tab – date range & UUID validation
  # ---------------------------------------------------------------------------

  describe "SSL errors tab validation" do
    test "shows date_from error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='errors_date_from'][phx-change='change_errors_date_range']")
      |> render_change(%{"errors_date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows date_to error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='errors_date_to'][phx-change='change_errors_date_range']")
      |> render_change(%{"errors_date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"
    end

    test "shows error for invalid UUID in inbound_connection_id", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=ssl_errors")
      render_async(view, 5_000)

      view
      |> form("#error-filter-form", %{
        "error_filters" => %{"inbound_connection_id" => "not-a-uuid"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"
    end

    test "no error for empty inbound_connection_id", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=ssl_errors")
      render_async(view, 5_000)

      view
      |> form("#error-filter-form", %{"error_filters" => %{"inbound_connection_id" => ""}})
      |> render_change()

      html = render(view)
      refute html =~ "Must be a valid UUID"
    end

    test "refresh button is disabled while errors are present", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=ssl_errors&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='errors_date_from'][phx-change='change_errors_date_range']")
      |> render_change(%{"errors_date_from" => ""})

      html = render(view)
      assert html =~ "Fix validation errors first"
    end
  end

  # ---------------------------------------------------------------------------
  # Connections tab – date range & UUID validation
  # ---------------------------------------------------------------------------

  describe "connections tab validation" do
    test "shows date_from error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='conn_date_from'][phx-change='change_conn_date_range']")
      |> render_change(%{"conn_date_from" => ""})

      html = render(view)
      assert html =~ "From date is required"
    end

    test "shows date_to error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=connections&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      view
      |> element("[name='conn_date_to'][phx-change='change_conn_date_range']")
      |> render_change(%{"conn_date_to" => ""})

      html = render(view)
      assert html =~ "To date is required"
    end

    test "shows error for invalid connection_id filter", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=connections")
      render_async(view, 5_000)

      view
      |> form("#conn-filter-form", %{"conn_filters" => %{"connection_id" => "bad-uuid"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a numeric connection ID or a UUID"
    end

    test "accepts the numeric connection id shown in the details panel", %{
      conn: conn,
      user: user
    } do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=connections")
      render_async(view, 5_000)

      view
      |> form("#conn-filter-form", %{"conn_filters" => %{"connection_id" => "28898"}})
      |> render_change()

      html = render(view)
      refute html =~ "Must be a numeric connection ID or a UUID"
    end

    test "clears connection_id error when valid UUID is entered", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=connections")
      render_async(view, 5_000)

      view
      |> form("#conn-filter-form", %{"conn_filters" => %{"connection_id" => "bad"}})
      |> render_change()

      html = render(view)
      assert html =~ "Must be a numeric connection ID or a UUID"

      view
      |> form("#conn-filter-form", %{
        "conn_filters" => %{"connection_id" => "550e8400-e29b-41d4-a716-446655440000"}
      })
      |> render_change()

      html = render(view)
      refute html =~ "Must be a numeric connection ID or a UUID"
    end
  end

  # ---------------------------------------------------------------------------
  # WebSocket messages tab – size & UUID & date range validation
  # ---------------------------------------------------------------------------

  describe "WebSocket messages tab validation" do
    test "shows error for invalid size_min format", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"size_min" => "bad-size"}})
      |> render_change()

      html = render(view)
      assert html =~ "Invalid format"
    end

    test "shows error for invalid size_max format", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"size_max" => "xyz"}})
      |> render_change()

      html = render(view)
      assert html =~ "Invalid format"
    end

    test "accepts valid size formats for size_min", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      for valid <- [">100", ">=1KB", "<500", ">10&<1000"] do
        view
        |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"size_min" => valid}})
        |> render_change()

        html = render(view)
        refute html =~ "Invalid format", "expected no error for #{valid}"
      end
    end

    test "shows error for invalid session_id UUID", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{"session_id" => "not-a-uuid"}
      })
      |> render_change()

      html = render(view)
      assert html =~ "Must be a valid UUID"
    end

    test "no error for empty session_id", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)
      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=websocket_messages")
      render_async(view, 5_000)

      view
      |> form("#ws-message-filter-form", %{"ws_message_filters" => %{"session_id" => ""}})
      |> render_change()

      html = render(view)
      refute html =~ "Must be a valid UUID"
    end

    test "shows date_from error when cleared in custom range", %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      {:ok, view, _html} =
        live(
          conn,
          "/monitor?monitor_tab=websocket_messages&time_range=custom&date_from=2026-01-01T08%3A00&date_to=2026-01-01T18%3A00"
        )

      render_async(view, 5_000)

      # Date inputs are inside the ws-message-filter-form (phx-change on the form, not the input)
      view
      |> form("#ws-message-filter-form", %{
        "ws_message_filters" => %{
          "time_range" => "custom",
          "date_from" => "",
          "date_to" => "2026-01-01T18:00"
        }
      })
      |> render_change()

      html = render(view)
      assert html =~ "From date is required"
    end
  end
end
