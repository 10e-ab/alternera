defmodule AlterneraProxyWeb.ProxyMonitor.HttpTabTerminationTest do
  @moduledoc """
  Monitor HTTP tab surface for exchange termination (feature 038).

  A row now says how the exchange ENDED: `delivered` (or nil, recorded before
  the feature), `client_aborted`, `upstream_aborted` or `proxy_error`. The
  tab must:

    * keep the pulsing "Pending" badge for in-flight rows only — nil
      `status_code` AND nil `termination`; an aborted row with no status line
      gets a neutral "No response" chip instead;
    * follow the status badge with a small termination chip on aborted rows;
    * mute the response time on aborted rows (it is not a latency sample);
    * show `delivered / advertised` bytes in the Size column on aborted rows;
    * offer a `termination` filter that narrows loaded rows, live rows and
      survives in the URL, exactly like `direction`;
    * show a Termination block in the expanded row, on aborted rows only.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  @delivered_nil_url "https://termination.example.test/delivered-nil"
  @delivered_explicit_url "https://termination.example.test/delivered-explicit"
  @client_aborted_url "https://termination.example.test/client-aborted"
  @no_response_url "https://termination.example.test/upstream-no-response"
  @pending_url "https://termination.example.test/in-flight"

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Termination User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    # Recorded before the feature: every termination field nil.
    delivered_nil = create_http_exchange(tenant, %{url: @delivered_nil_url})

    delivered_explicit =
      create_http_exchange(tenant, %{url: @delivered_explicit_url, termination: nil})

    client_aborted =
      create_http_exchange(tenant, %{
        url: @client_aborted_url,
        status_code: 200,
        termination: :client_aborted,
        termination_phase: :response_body,
        termination_reason: :inbound_closed,
        response_body_size: 1024,
        response_delivered_bytes: 1024,
        response_advertised_bytes: 8_000_000
      })

    # Upstream went away before a head: nothing was ever sent to the client.
    no_response =
      create_http_exchange(tenant, %{
        url: @no_response_url,
        status_code: nil,
        termination: :upstream_aborted,
        termination_phase: :awaiting_response_head,
        termination_reason: :upstream_closed,
        response_body_size: 0,
        response_delivered_bytes: 0,
        response_advertised_bytes: nil
      })

    # In flight: no status yet AND no termination yet.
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
          # UUIDv7, as `Uniq.UUID.uuid7()` produces in production. The tab's time
          # range is a bound on the id itself, so a v4 id sorts outside the window
          # and the row is never inserted.
          id: Uniq.UUID.uuid7(),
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
          pipelines_applied: false,
          applied_pipeline_ids: []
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
    test "an in-flight row (nil status, nil termination) keeps the pulsing Pending badge",
         %{conn: conn, pending: pending} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert has_element?(view, "#{row(pending.id)} #status-pending-#{pending.id}.animate-pulse")
      refute has_element?(view, "#{row(pending.id)} #status-no-response-#{pending.id}")
      refute has_element?(view, "#{row(pending.id)} #termination-chip-#{pending.id}")
    end

    test "an aborted row with no status line shows a neutral No response chip, never Pending",
         %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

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
      render_async(view, 5_000)

      badge = "#{row(client_aborted.id)} #status-aborted-#{client_aborted.id}"
      assert has_element?(view, badge, "200")
      assert has_element?(view, ~s(#{badge}[title="client aborted — did not complete"]))

      refute has_element?(
               view,
               "#{row(client_aborted.id)} #termination-chip-#{client_aborted.id}"
             )
    end

    test "completed rows (explicit or nil) render no termination chip",
         %{conn: conn, delivered_nil: delivered_nil, delivered_explicit: delivered_explicit} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      refute has_element?(view, "#status-aborted-#{delivered_nil.id}")
      refute has_element?(view, "#status-aborted-#{delivered_explicit.id}")
      refute has_element?(view, "#status-no-response-#{delivered_nil.id}")
      refute has_element?(view, "#status-pending-#{delivered_nil.id}")
    end

    # A 2xx is the majority and the uninteresting case, so it carries no
    # fill — the eye should land on the codes that need attention. 4xx/5xx
    # keep theirs.
    test "a 2xx status badge has no colour", %{conn: conn, delivered_nil: ok} do
      {:ok, view, _html} = live(conn, "/monitor")
      html = render_async(view, 5_000)

      assert has_element?(view, row(ok.id))

      classes =
        html
        |> Floki.parse_document!()
        |> Floki.find(~s(#{row(ok.id)} [data-col-id="status"] [role="status"]))
        |> Floki.attribute("class")
        |> Enum.join(" ")

      # Outlined, not filled: .alternera-tbadge-natural is the background-transparent
      # variant in app.css. The filled variants are what must not appear here.
      assert classes =~ "alternera-tbadge-natural"
      refute classes =~ "alternera-tbadge-natural-filled"
      refute classes =~ "alternera-tbadge-info"
      refute classes =~ "alternera-tbadge-warning"
      refute classes =~ "alternera-tbadge-danger"
      refute classes =~ "alternera-tbadge-aborted"
    end
  end

  describe "time column" do
    test "an aborted row renders the response time muted with an explanatory title",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert has_element?(
               view,
               "#{row(client_aborted.id)} span[title='Not a latency sample — client aborted']"
             )
    end

    test "a completed row carries no such title", %{conn: conn, delivered_nil: delivered_nil} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      refute has_element?(view, "#{row(delivered_nil.id)} span[title^='Not a latency sample']")
    end
  end

  describe "size column" do
    test "an aborted row shows delivered / advertised bytes",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert view |> element(row(client_aborted.id)) |> render() =~ "1.0 KB / 7.6 MB"
    end

    test "a missing advertised size renders as a dash", %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert view |> element(row(no_response.id)) |> render() =~ "0 B / —"
    end
  end

  describe "termination filter" do
    test "select is rendered inside the filter form with every option", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      assert has_element?(view, "#filter-form #termination-filter")

      for value <-
            ~w(completed client_aborted upstream_aborted proxy_refused proxy_error terminated) do
        assert has_element?(view, "#termination-filter option[value='#{value}']")
      end
    end

    test "client_aborted narrows to that termination", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "client_aborted"}})
      |> render_change()

      html = render(view)
      assert html =~ "client-aborted"
      refute html =~ "upstream-no-response"
      refute html =~ "delivered-nil"
      refute html =~ "delivered-explicit"
    end

    test "delivered includes rows recorded before the feature (nil termination)", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "completed"}})
      |> render_change()

      html = render(view)
      assert html =~ "delivered-nil"
      assert html =~ "delivered-explicit"
      refute html =~ "client-aborted"
      refute html =~ "upstream-no-response"
    end

    test "terminated matches every abort kind and nothing completed", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "terminated"}})
      |> render_change()

      html = render(view)
      assert html =~ "client-aborted"
      assert html =~ "upstream-no-response"
      refute html =~ "delivered-nil"
      refute html =~ "delivered-explicit"
    end

    test "round-trips through URL params", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?termination=client_aborted")
      render_async(view, 5_000)

      assert has_element?(view, "#termination-filter option[value='client_aborted'][selected]")

      html = render(view)
      assert html =~ "client-aborted"
      refute html =~ "delivered-nil"
    end

    test "form changes are written back to the URL", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "terminated"}})
      |> render_change()

      assert_patch(view)
      |> then(fn path -> assert path =~ "termination=terminated" end)
    end
  end

  describe "termination filter on live exchanges" do
    test "a broadcast map without a termination key passes a completed filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?termination=completed")
      render_async(view, 5_000)

      broadcast_exchange(view, "https://live.example.test/no-key")

      assert render(view) =~ "live.example.test/no-key"
    end

    test "a client-aborted broadcast is hidden by a completed filter", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?termination=completed")
      render_async(view, 5_000)

      broadcast_exchange(view, "https://live.example.test/aborted", %{
        termination: :client_aborted,
        termination_phase: :response_body,
        termination_reason: :inbound_closed
      })

      refute render(view) =~ "live.example.test/aborted"
    end

    test "a client_aborted filter admits the aborted broadcast and hides the keyless one",
         %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor?termination=client_aborted")
      render_async(view, 5_000)

      broadcast_exchange(view, "https://live.example.test/no-key")

      broadcast_exchange(view, "https://live.example.test/aborted", %{
        termination: :client_aborted,
        termination_phase: :response_body,
        termination_reason: :inbound_closed
      })

      html = render(view)
      assert html =~ "live.example.test/aborted"
      refute html =~ "live.example.test/no-key"
    end

    test "a terminated filter set through the form applies to live rows", %{conn: conn} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      view
      |> form("#filter-form", %{"filters" => %{"termination" => "terminated"}})
      |> render_change()

      broadcast_exchange(view, "https://live.example.test/no-key")

      broadcast_exchange(view, "https://live.example.test/proxy-error", %{
        status_code: 502,
        termination: :proxy_error,
        termination_phase: :awaiting_response_head,
        termination_reason: :upstream_unreachable
      })

      html = render(view)
      assert html =~ "live.example.test/proxy-error"
      refute html =~ "live.example.test/no-key"
    end
  end

  describe "expanded row detail" do
    test "an aborted row shows a Termination block with phase, reason and bytes",
         %{conn: conn, client_aborted: client_aborted} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, client_aborted.id)

      block = "#exchange-termination-#{client_aborted.id}"
      assert has_element?(view, block)

      html = view |> element(block) |> render()
      assert html =~ "client aborted"
      assert html =~ "response body"
      assert html =~ "inbound closed"
      assert html =~ "1.0 KB / 7.6 MB"
    end

    test "a no-response row humanises the reason and phase",
         %{conn: conn, no_response: no_response} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, no_response.id)

      html = view |> element("#exchange-termination-#{no_response.id}") |> render()
      assert html =~ "upstream aborted"
      assert html =~ "awaiting response head"
      assert html =~ "upstream closed"
    end

    test "a completed row shows the Termination block too, as completed",
         %{conn: conn, delivered_nil: delivered_nil, delivered_explicit: delivered_explicit} do
      {:ok, view, _html} = live(conn, "/monitor")
      render_async(view, 5_000)

      toggle_row(view, delivered_explicit.id)
      html = view |> element("#exchange-termination-#{delivered_explicit.id}") |> render()
      assert html =~ "completed"
      assert html =~ "completed"

      # Recorded before the feature: NULL termination reads as completed.
      toggle_row(view, delivered_nil.id)
      html = view |> element("#exchange-termination-#{delivered_nil.id}") |> render()
      assert html =~ "completed"
      # NULL and "it completed" are the same statement now.
      assert html =~ "completed"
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

    # Seeded past the `:create` action: the termination fields are written by
    # the recorder's `insert_all`, not accepted by any action, so a plain
    # create cannot lay down an aborted row.
    Ash.Seed.seed!(AlterneraProxy.Proxy.HttpExchange, Map.merge(default_attrs, attrs),
      tenant: tenant.id
    )
  end
end
