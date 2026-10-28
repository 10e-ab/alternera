defmodule AlterneraProxyWeb.Features.MonitorSslErrorsTest do
  @moduledoc """
  The monitor's SSL errors tab, driven through its filter panel and pager the
  way a user does it, with the rows and the URL read back.

  Every URL assertion is exact, so a param that leaks through (or one the
  page forgets to write) fails the test. The monitor always carries its tab,
  time range and the two collapse flags, so those are merged into every
  expected URL.

  The tab's filters apply on every change; there is no debounce to wait out.
  """

  use AlterneraProxyWeb.FeatureCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.Live.Shared.ExpansionIds

  @page "/monitor?monitor_tab=ssl_errors"
  @form "#error-filter-form"
  @table "#certificate-errors"
  @base_params %{
    "monitor_tab" => "ssl_errors",
    "time_range" => "60",
    "stats_collapsed" => "false",
    "monitor_filters_collapsed" => "false"
  }

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{current_tenant_id: tenant.id, timezone: "UTC", auto_pause_on_expand: false})

    {:ok, conn: log_in_user(conn, user), tenant: tenant}
  end

  # Newest first, so the rows read back in reverse order of creation.
  defp seed(tenant) do
    connection = create_inbound_connection(tenant)

    upstream = create_certificate_error(tenant, %{host: "orders.example.test"})

    client =
      create_certificate_error(tenant, %{
        host: "orders.example.test",
        error_direction: :client_handshake,
        error_message: "certificate expired",
        inbound_connection_id: connection.id
      })

    billing = create_certificate_error(tenant, %{host: "billing.example.net"})

    %{upstream: upstream, client: client, billing: billing, connection: connection}
  end

  describe "filter panel" do
    test "each field narrows the rows and is written to the URL", %{conn: conn, tenant: tenant} do
      e = seed(tenant)

      session = visit(conn, @page)
      assert rows(session) == ids(e, [:billing, :client, :upstream])

      session = within(session, @form, &fill_in(&1, "Host", with: "orders"))
      assert rows(session) == ids(e, [:client, :upstream])
      assert_url(session, "/monitor", query_params: Map.put(@base_params, "error_host", "orders"))

      session = within(session, @form, &select(&1, "Direction", option: "Client"))
      assert rows(session) == ids(e, [:client])

      session = within(session, @form, &fill_in(&1, "Error Message", with: "expired"))
      assert rows(session) == ids(e, [:client])

      session =
        within(session, @form, &fill_in(&1, "Inbound Conn ID", with: e.connection.id))

      assert rows(session) == ids(e, [:client])

      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "error_host" => "orders",
            "error_direction" => "client_handshake",
            "error_message" => "expired",
            "inbound_connection_id" => e.connection.id
          })
      )
    end

    test "a deep link shows the same rows and fills the fields in", %{
      conn: conn,
      tenant: tenant
    } do
      e = seed(tenant)

      session = visit(conn, @page <> "&error_host=orders&error_direction=upstream")
      assert rows(session) == ids(e, [:upstream])

      session
      |> assert_has(~s(#{@form} input[name="error_filters[host]"][value="orders"]))
      |> assert_has(~s(#{@form} select[name="error_filters[direction]"] option[selected]),
        text: "Upstream"
      )
    end

    test "Clear brings every row back and drops the params", %{conn: conn, tenant: tenant} do
      e = seed(tenant)

      session =
        conn
        |> visit(@page <> "&error_host=orders&error_direction=upstream")
        |> click_button(~s(#ssl-errors-tab [aria-label="Clear Filters"]), "Clear")

      assert rows(session) == ids(e, [:billing, :client, :upstream])
      assert_url(session, "/monitor", query_params: @base_params)
      assert_has(session, ~s(#{@form} input[name="error_filters[host]"][value=""]))
    end
  end

  describe "pagination" do
    # Twenty per page: 22 matching errors put exactly the two oldest on page 2.
    # The list reads a 21st row to learn whether a next page exists, and once
    # counted that sentinel into the offset, which started page 2 one row late
    # and dropped the 21st-newest error from both pages.
    test "page 2 follows page 1 with no gap, survives a reload, and a filter change drops it",
         %{conn: conn, tenant: tenant} do
      matching = seed_orders(tenant, 22)
      create_certificate_error(tenant, %{host: "billing.example.net"})

      newest_first = matching |> Enum.reverse() |> Enum.map(& &1.id)
      {page_one, page_two} = Enum.split(newest_first, 20)

      session = conn |> visit(@page) |> within(@form, &fill_in(&1, "Host", with: "orders"))
      assert rows(session) == page_one

      session = click_button(session, "Next")
      assert rows(session) == page_two

      filtered = Map.put(@base_params, "error_host", "orders")
      paged = Map.put(filtered, "errors_page", "2")

      session
      |> assert_has(~s(#{@form} input[name="error_filters[host]"][value="orders"]))
      |> assert_url("/monitor", query_params: paged)

      # The page is in the URL, so a reload lands on it.
      reloaded = visit(conn, "/monitor?" <> URI.encode_query(paged))
      assert rows(reloaded) == page_two
      assert_has(reloaded, "span", text: "Page 2")

      # Previous goes back to page 1 and drops the param.
      back = click_button(reloaded, "Previous")
      assert rows(back) == page_one
      assert_url(back, "/monitor", query_params: filtered)

      # A filter change re-queries from the top and drops it too.
      session = within(session, @form, &select(&1, "Direction", option: "Upstream"))
      assert rows(session) == page_one

      assert_url(session, "/monitor",
        query_params: Map.put(filtered, "error_direction", "upstream")
      )
    end

    test "Clear drops the page along with the filters", %{conn: conn, tenant: tenant} do
      seed_orders(tenant, 22)

      session =
        conn
        |> visit(@page <> "&error_host=orders&errors_page=2")
        |> click_button(~s(#ssl-errors-tab [aria-label="Clear Filters"]), "Clear")

      assert length(rows(session)) == 20
      assert_url(session, "/monitor", query_params: @base_params)
    end

    test "a time range change keeps the filters and drops the page", %{
      conn: conn,
      tenant: tenant
    } do
      seed_orders(tenant, 22)

      session = visit(conn, @page <> "&error_host=orders&errors_page=2")
      assert length(rows(session)) == 2

      Phoenix.LiveViewTest.render_change(
        Phoenix.LiveViewTest.element(session.view, "#error-time-range-filter"),
        %{"time_range" => "1440"}
      )

      assert length(rows(session)) == 20

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"error_host" => "orders", "time_range" => "1440"})
      )
    end

    test "a page past the end shows the last page", %{conn: conn, tenant: tenant} do
      matching = seed_orders(tenant, 22)
      page_two = matching |> Enum.take(2) |> Enum.reverse() |> Enum.map(& &1.id)

      session = conn |> visit(@page <> "&error_host=orders&errors_page=9") |> settle_path()

      assert rows(session) == page_two
      assert_has(session, "span", text: "Page 2")

      assert_url(session, "/monitor",
        query_params: Map.merge(@base_params, %{"error_host" => "orders", "errors_page" => "2"})
      )
    end

    test "Go to Page 1 returns from page 2 and drops the param", %{conn: conn, tenant: tenant} do
      seed_orders(tenant, 22)

      session = visit(conn, @page <> "&error_host=orders&errors_page=2")
      assert length(rows(session)) == 2

      # A live error arriving while on page 2 is counted, not shown, and
      # offers the way back to page 1 where it is.
      live = create_certificate_error(tenant, %{host: "orders.example.test"})
      push_live(session.view, :certificate_errors, [{:certificate_error_created, live}])
      assert length(rows(session)) == 2

      session = click_button(session, "Go to Page 1")

      assert hd(rows(session)) == live.id

      assert_url(session, "/monitor", query_params: Map.put(@base_params, "error_host", "orders"))
    end
  end

  describe "arriving from a connection" do
    # "SSL Errors" on a connection opens this tab under a new filter, so a
    # page left in the URL from an earlier visit must not carry over.
    test "SSL Errors starts on page 1", %{conn: conn, tenant: tenant} do
      connection = create_inbound_connection(tenant)

      for _n <- 1..22 do
        create_certificate_error(tenant, %{
          error_direction: :client_handshake,
          inbound_connection_id: connection.id
        })
      end

      session =
        conn
        |> visit(
          "/monitor?monitor_tab=connections&connection_subtab=inbound&errors_page=2&connections_expanded=" <>
            connection.id
        )
        |> click_button(
          ~s(button[phx-click="show_traffic"][phx-value-tab="ssl_errors"]),
          "SSL Errors"
        )

      # The connection's expanded row stays in the URL for the way back.
      assert_url(session, "/monitor",
        query_params:
          Map.merge(@base_params, %{
            "inbound_connection_id" => connection.id,
            "connections_expanded" => ExpansionIds.to_param(MapSet.new([connection.id]))
          })
      )

      assert length(rows(session)) == 20
    end
  end

  describe "live errors" do
    test "only a live error matching the filter is added", %{conn: conn, tenant: tenant} do
      session = visit(conn, @page <> "&error_host=orders")
      assert rows(session) == []

      match = create_certificate_error(tenant, %{host: "orders.example.test"})
      miss = create_certificate_error(tenant, %{host: "billing.example.net"})

      push_live(session.view, :certificate_errors, [
        {:certificate_error_created, miss},
        {:certificate_error_created, match}
      ])

      assert rows(session) == [match.id]
    end
  end

  defp rows(session), do: visible_row_ids(session, @table)

  defp ids(errors, keys), do: Enum.map(keys, &Map.fetch!(errors, &1).id)

  # Oldest first.
  defp seed_orders(tenant, count) do
    for _n <- 1..count, do: create_certificate_error(tenant, %{host: "orders.example.test"})
  end
end
