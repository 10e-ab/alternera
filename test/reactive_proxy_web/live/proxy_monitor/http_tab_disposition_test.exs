defmodule ReactiveProxyWeb.ProxyMonitor.HttpTabDispositionTest do
  @moduledoc """
  Monitor HTTP tab surface for exchange disposition (feature 038).

  A row now says how the exchange ENDED: `delivered` (or nil, recorded before
  the feature), `client_aborted`, `upstream_aborted` or `proxy_error`. The
  tab must:

    * keep the pulsing "Pending" badge for in-flight rows only — nil
      `status_code` AND nil `disposition`; an aborted row with no status line
      gets a neutral "No response" chip instead;
    * follow the status badge with a small disposition chip on aborted rows;
    * mute the response time on aborted rows (it is not a latency sample);
    * show `delivered / advertised` bytes in the Size column on aborted rows;
    * offer a `disposition` filter that narrows loaded rows, live rows and
      survives in the URL, exactly like `direction`;
    * show a Disposition block in the expanded row, on aborted rows only.
  """

  use ReactiveProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  @delivered_nil_url "https://disposition.example.test/delivered-nil"
  @delivered_explicit_url "https://disposition.example.test/delivered-explicit"
  @client_aborted_url "https://disposition.example.test/client-aborted"
  @no_response_url "https://disposition.example.test/upstream-no-response"
  @pending_url "https://disposition.example.test/in-flight"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Disposition User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Recorded before the feature: every disposition field nil.
    delivered_nil = create_http_exchange(tenant, %{url: @delivered_nil_url})

    delivered_explicit =
      create_http_exchange(tenant, %{url: @delivered_explicit_url, disposition: :delivered})

    client_aborted =
      create_http_exchange(tenant, %{
        url: @client_aborted_url,
        status_code: 200,
        disposition: :client_aborted,
        abort_phase: :response_body,
        abort_reason: :inbound_closed,
        response_body_size: 1024,
        response_delivered_bytes: 1024,
        response_advertised_bytes: 8_000_000
      })

    # Upstream went away before a head: nothing was ever sent to the client.
    no_response =
      create_http_exchange(tenant, %{
        url: @no_response_url,
        status_code: nil,
        disposition: :upstream_aborted,
        abort_phase: :awaiting_response_head,
        abort_reason: :upstream_closed,
        response_body_size: 0,
        response_delivered_bytes: 0,
        response_advertised_bytes: nil
      })

    # In flight: no status yet AND no disposition yet.
    pending = create_http_exchange(tenant, %{url: @pending_url, status_code: nil})

    {:ok,
     conn: log_in_user(conn, user),
     tenant: tenant,
     user: user,
     delivered_nil: delivered_nil,
     delivered_explicit: delivered_explicit,
     client_aborted: client_aborted,
     no_response: no_response,
     pending: pending}
  end

  defp row(id), do: "[data-row-id='#{id}']"

  defp toggle_row(view, exchange_id) do
    view
    |> element("#{row(exchange_id)} .main-row-content")
    |> render_click()
  end

  # Mirrors what the recorder broadcasts through StreamBuffer for a completed
  # exchange (see http_tab_live_filter_test.exs).
  defp broadcast_exchange(view, url, overrides \\ %{}) do
    exchange =
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          method: "GET",
          url: url,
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
          rules_applied: false,
          applied_rule_ids: []
        },
        overrides
      )

    send(
      view.pid,
      {:stream_batch, :http_exchanges,
       %{messages: [{:new_exchange, exchange}], count: 1, dropped: 0}}
    )

    render(view)
    exchange
  end

  describe "status column" do
    test "an in-flight row (nil status, nil disposition) keeps the pulsing Pending badge",
         %{conn: conn, pending: pending} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(view, "#{row(pending.id)} #status-pending-#{pending.id}.animate-pulse")
      refute has_element?(view, "#{row(pending.id)} #status-no-response-#{pending.id}")
      refute has_element?(view, "#{row(pending.id)} #disposition-chip-#{pending.id}")
    end

    test "an aborted row with no status line shows a neutral No response chip, never Pending",
         %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(
               view,
               "#{row(no_response.id)} #status-no-response-#{no_response.id}",
               "No response"
             )

      refute has_element?(view, "#{row(no_response.id)} #status-pending-#{no_response.id}")
      refute has_element?(view, "#{row(no_response.id)} .animate-pulse")
    end

    test "an aborted row with a status keeps the status, amber, with the outcome in its title",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")

      badge = "#{row(client_aborted.id)} #status-aborted-#{client_aborted.id}"
      assert has_element?(view, badge, "200")
      assert has_element?(view, ~s(#{badge}[title="client aborted — not delivered"]))

      refute has_element?(
               view,
               "#{row(client_aborted.id)} #disposition-chip-#{client_aborted.id}"
             )
    end

    test "delivered rows (explicit or nil) render no disposition chip",
         %{conn: conn, delivered_nil: delivered_nil, delivered_explicit: delivered_explicit} do
      {:ok, view, _html} = live(conn, "/monitor")

      refute has_element?(view, "#status-aborted-#{delivered_nil.id}")
      refute has_element?(view, "#status-aborted-#{delivered_explicit.id}")
      refute has_element?(view, "#status-no-response-#{delivered_nil.id}")
      refute has_element?(view, "#status-pending-#{delivered_nil.id}")
    end
  end

  describe "time column" do
    test "an aborted row renders the response time muted with an explanatory title",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(
               view,
               "#{row(client_aborted.id)} span[title='Not a latency sample — client aborted']"
             )
    end

    test "a delivered row carries no such title", %{conn: conn, delivered_nil: delivered_nil} do
      {:ok, view, _html} = live(conn, "/monitor")

      refute has_element?(view, "#{row(delivered_nil.id)} span[title^='Not a latency sample']")
    end
  end

  describe "size column" do
    test "an aborted row shows delivered / advertised bytes",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert view |> element(row(client_aborted.id)) |> render() =~ "1.0 KB / 7.63 MB"
    end

    test "a missing advertised size renders as a dash", %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert view |> element(row(no_response.id)) |> render() =~ "0 B / —"
    end
  end

  describe "disposition filter" do
    test "select is rendered inside the filter form with every option", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      assert has_element?(view, "#filter-form #disposition-filter")

      for value <- ~w(delivered client_aborted upstream_aborted proxy_error not_delivered) do
        assert has_element?(view, "#disposition-filter option[value='#{value}']")
      end
    end

    test "client_aborted narrows to that disposition", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"disposition" => "client_aborted"}})
      |> render_change()

      html = render(view)
      assert html =~ "client-aborted"
      refute html =~ "upstream-no-response"
      refute html =~ "delivered-nil"
      refute html =~ "delivered-explicit"
    end

    test "delivered includes rows recorded before the feature (nil disposition)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"disposition" => "delivered"}})
      |> render_change()

      html = render(view)
      assert html =~ "delivered-nil"
      assert html =~ "delivered-explicit"
      refute html =~ "client-aborted"
      refute html =~ "upstream-no-response"
    end

    test "not_delivered matches every abort kind and nothing delivered", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"disposition" => "not_delivered"}})
      |> render_change()

      html = render(view)
      assert html =~ "client-aborted"
      assert html =~ "upstream-no-response"
      refute html =~ "delivered-nil"
      refute html =~ "delivered-explicit"
    end

    test "round-trips through URL params", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?disposition=client_aborted")

      assert has_element?(view, "#disposition-filter option[value='client_aborted'][selected]")

      html = render(view)
      assert html =~ "client-aborted"
      refute html =~ "delivered-nil"
    end

    test "form changes are written back to the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"disposition" => "not_delivered"}})
      |> render_change()

      assert_patch(view)
      |> then(fn path -> assert path =~ "disposition=not_delivered" end)
    end
  end

  describe "disposition filter on live exchanges" do
    test "a broadcast map without a disposition key passes a delivered filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?disposition=delivered")

      broadcast_exchange(view, "https://live.example.test/no-key")

      assert render(view) =~ "live.example.test/no-key"
    end

    test "a client-aborted broadcast is hidden by a delivered filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?disposition=delivered")

      broadcast_exchange(view, "https://live.example.test/aborted", %{
        disposition: :client_aborted,
        abort_phase: :response_body,
        abort_reason: :inbound_closed
      })

      refute render(view) =~ "live.example.test/aborted"
    end

    test "a client_aborted filter admits the aborted broadcast and hides the keyless one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?disposition=client_aborted")

      broadcast_exchange(view, "https://live.example.test/no-key")

      broadcast_exchange(view, "https://live.example.test/aborted", %{
        disposition: :client_aborted,
        abort_phase: :response_body,
        abort_reason: :inbound_closed
      })

      html = render(view)
      assert html =~ "live.example.test/aborted"
      refute html =~ "live.example.test/no-key"
    end

    test "a not_delivered filter set through the form applies to live rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")

      view
      |> form("#filter-form", %{"filters" => %{"disposition" => "not_delivered"}})
      |> render_change()

      broadcast_exchange(view, "https://live.example.test/no-key")

      broadcast_exchange(view, "https://live.example.test/proxy-error", %{
        status_code: 502,
        disposition: :proxy_error,
        abort_phase: :awaiting_response_head,
        abort_reason: :upstream_unreachable
      })

      html = render(view)
      assert html =~ "live.example.test/proxy-error"
      refute html =~ "live.example.test/no-key"
    end
  end

  describe "expanded row detail" do
    test "an aborted row shows a Disposition block with phase, reason and bytes",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")

      toggle_row(view, client_aborted.id)

      block = "#exchange-disposition-#{client_aborted.id}"
      assert has_element?(view, block)

      html = view |> element(block) |> render()
      assert html =~ "client aborted"
      assert html =~ "response body"
      assert html =~ "inbound closed"
      assert html =~ "1.0 KB / 7.63 MB"
    end

    test "a no-response row humanises the reason and phase",
         %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")

      toggle_row(view, no_response.id)

      html = view |> element("#exchange-disposition-#{no_response.id}") |> render()
      assert html =~ "upstream aborted"
      assert html =~ "awaiting response head"
      assert html =~ "upstream closed"
    end

    test "a delivered row shows the Outcome block too, as delivered",
         %{conn: conn, delivered_nil: delivered_nil, delivered_explicit: delivered_explicit} do
      {:ok, view, _html} = live(conn, "/monitor")

      toggle_row(view, delivered_explicit.id)
      html = view |> element("#exchange-disposition-#{delivered_explicit.id}") |> render()
      assert html =~ "delivered"
      assert html =~ "response delivered in full"

      # Recorded before the feature: NULL disposition reads as delivered.
      toggle_row(view, delivered_nil.id)
      html = view |> element("#exchange-disposition-#{delivered_nil.id}") |> render()
      assert html =~ "delivered"
      assert html =~ "recorded before outcomes were tracked"
    end
  end

  defp create_http_exchange(tenant, attrs) do
    default_attrs = %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://example.com",
      status_code: 200,
      response_time_us: 100,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    }

    # Seeded past the `:create` action: the disposition fields are written by
    # the recorder's `insert_all`, not accepted by any action, so a plain
    # create cannot lay down an aborted row.
    Ash.Seed.seed!(ReactiveProxy.Proxy.HttpExchange, Map.merge(default_attrs, attrs),
      tenant: tenant.id
    )
  end
end
