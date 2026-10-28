defmodule AlterneraProxyWeb.ProxyMonitor.RowExpansionUrlTest do
  @moduledoc """
  Expanded rows in the monitor tabs are round-tripped through the URL so they
  survive modals, navigation away and back, and reloads.

  Each tab publishes its own param (`http_expanded`, `connections_expanded`,
  ...) carrying exactly what is expanded AND on the current page, so ids cannot
  accumulate from result sets the user has left behind.
  """

  use AlterneraProxyWeb.ConnCase, async: true
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.ProxyMonitor.Shared.RowExpansion

  setup %{conn: conn} do
    tenant = create_tenant()

    user =
      create_user(%{
        name: "Row Expansion User",
        current_tenant_id: tenant.id,
        timezone: "UTC",
        auto_pause_on_expand: false
      })

    {:ok, conn: log_in_user(conn, user), tenant: tenant, user: user}
  end

  describe "RowExpansion helper" do
    test "round-trips a set through a param value" do
      set = MapSet.new(["b", "a"])

      # Sorted for stable URLs
      assert RowExpansion.to_param(set) == "a,b"
      assert RowExpansion.parse("a,b") == set
    end

    test "an empty set renders as an empty value so the param is dropped" do
      assert RowExpansion.to_param(MapSet.new()) == ""
    end

    test "parse tolerates missing and malformed values" do
      assert RowExpansion.parse(nil) == MapSet.new()
      assert RowExpansion.parse("") == MapSet.new()
      assert RowExpansion.parse(",,") == MapSet.new()
      assert RowExpansion.parse(%{}) == MapSet.new()
    end

    test "prune keeps only ids present in the loaded rows, comparing as strings" do
      expanded = MapSet.new(["keep", "gone"])

      assert RowExpansion.prune(expanded, ["keep", "other"]) == MapSet.new(["keep"])
      assert RowExpansion.prune(MapSet.new(["1"]), [1]) == MapSet.new(["1"])
      assert RowExpansion.prune(expanded, []) == MapSet.new()
    end

    test "the URL value is capped so a pathological set cannot blow up the URL" do
      ids = Enum.map(1..80, &String.pad_leading(to_string(&1), 3, "0"))

      count =
        MapSet.new(ids)
        |> RowExpansion.to_param()
        |> String.split(",")
        |> length()

      assert count == 50
    end
  end

  describe "HTTP tab" do
    test "expanding a row puts its id in the URL, collapsing removes it", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, exchange.id)

      view
      |> element("#http-tab [data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      assert assert_patch(view) =~ "http_expanded=#{short_id(exchange.id)}"

      view
      |> element("#http-tab [data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      refute assert_patch(view) =~ "http_expanded"
    end

    test "a reload of the patched URL restores the expanded row", %{conn: conn, tenant: tenant} do
      exchange = create_exchange(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, exchange.id)

      view
      |> element("#http-tab [data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      path = assert_patch(view)

      {:ok, view2, _html} = live(conn, path)
      render_async(view2, 5_000)
      assert_row_rendered(view2, exchange.id)

      assert has_element?(view2, "[data-row-id='#{exchange.id}'][data-expanded]"),
             "expected the row to come back expanded after a reload"
    end

    test "an id that is not in the result set is dropped from the URL", %{
      conn: conn,
      tenant: tenant
    } do
      exchange = create_exchange(tenant)
      stale_id = Ecto.UUID.generate()

      {:ok, view, _html} =
        live(conn, "/monitor?monitor_tab=http&time_range=60&http_expanded=#{stale_id}")

      render_async(view, 5_000)

      assert_row_rendered(view, exchange.id)

      # Loading prunes the id and patches it out of the URL
      refute assert_patch(view) =~ stale_id
      refute has_element?(view, "[data-expanded]")
    end
  end

  # These three tabs rendered their table without `expanded_ids`, which left the
  # client-side RowExpander hook in charge: the server's restored state could
  # never reach the markup, so expansion silently died on every re-render.
  describe "tabs that were using client-side expansion" do
    test "SSL errors expands, patches the URL, and survives a reload", %{
      conn: conn,
      tenant: tenant
    } do
      error =
        AlterneraProxy.Proxy.CertificateError
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          host: "bad.example.test",
          port: 443,
          error_type: :self_signed,
          error_message: "self signed certificate",
          occurred_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert_expand_survives_reload(
        conn,
        "/monitor?monitor_tab=ssl_errors&time_range=60",
        "#ssl-errors-tab",
        error.id,
        "ssl_errors_expanded"
      )
    end

    test "WebSocket sessions expand, patch the URL, and survive a reload", %{
      conn: conn,
      tenant: tenant
    } do
      session =
        AlterneraProxy.Proxy.WebSocketSession
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          session_id: "sess-#{System.unique_integer([:positive])}",
          client_ip: "127.0.0.1",
          client_port: 5555,
          upstream_url: "wss://ws.example.test/socket",
          upstream_host: "ws.example.test",
          upstream_port: 443,
          # status is set by the action itself ("connecting")
          connected_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert_expand_survives_reload(
        conn,
        "/monitor?monitor_tab=websocket&time_range=60",
        "#websocket-tab",
        session.id,
        "websocket_expanded"
      )
    end

    test "Connections expand, patch the URL, and survive a reload", %{
      conn: conn,
      tenant: tenant
    } do
      connection =
        AlterneraProxy.Proxy.InboundConnection
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          connection_id: "conn-#{System.unique_integer([:positive])}",
          connection_type: :https,
          client_ip: "127.0.0.1",
          client_port: 6666,
          target_host: "conn.example.test",
          target_port: 443,
          connected_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      assert_expand_survives_reload(
        conn,
        "/monitor?monitor_tab=connections&time_range=60",
        "#connections-tab",
        connection.id,
        "connections_expanded"
      )
    end
  end

  describe "Connections inbound/outbound subtabs" do
    test "switching subtabs and back keeps the expanded row", %{conn: conn, tenant: tenant} do
      # Inbound and outbound are separate lists, so they need separate params.
      # Sharing one meant the subtab on screen pruned it down to its own rows
      # and the other side's expansion was gone by the time the user returned.
      connection =
        AlterneraProxy.Proxy.InboundConnection
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          connection_id: "conn-#{System.unique_integer([:positive])}",
          connection_type: :https,
          client_ip: "127.0.0.1",
          client_port: 7777,
          target_host: "subtab.example.test",
          target_port: 443,
          connected_at: DateTime.utc_now()
        })
        |> Ash.create!(authorize?: false, tenant: tenant.id)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=connections&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, connection.id)

      view
      |> element("#connections-tab [data-row-id='#{connection.id}'] .main-row-content")
      |> render_click()

      assert assert_patch(view) =~ "connections_expanded=#{short_id(connection.id)}"

      view
      |> with_target("#connections-tab")
      |> render_click("switch_subtab", %{"subtab" => "outbound"})

      assert_patch(view)

      view
      |> with_target("#connections-tab")
      |> render_click("switch_subtab", %{"subtab" => "inbound"})

      assert_patch(view)
      assert_row_rendered(view, connection.id)

      assert has_element?(view, "[data-row-id='#{connection.id}'][data-expanded]"),
             "the inbound row should still be expanded after a trip through outbound"
    end
  end

  describe "opening a connection from an expanded exchange" do
    test "leaving for the Connections tab pushes a history entry, so back returns here", %{
      conn: conn,
      tenant: tenant
    } do
      # Filter changes replace the current entry (one entry per keystroke would
      # bury the back button), and the connection link used the same code path.
      # It therefore replaced the very entry holding the user's collapsed
      # groups and expanded rows, so pressing back skipped past that state to
      # whatever preceded it.
      exchange = create_exchange(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, exchange.id)

      # Expanding a row is same-tab state: it replaces, so a session of
      # expanding and collapsing does not bury the back button.
      view
      |> element("#http-tab [data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      assert patch_kind(view) == "replace"

      view
      |> with_target("#http-tab")
      |> render_click("show_connection", %{
        "connection-id" => Ecto.UUID.generate(),
        "type" => "inbound"
      })

      assert patch_kind(view) == "push",
             "leaving the tab must add a history entry, or back skips the state the user was in"
    end

    test "returning to the HTTP tab keeps the expanded row and the collapsed groups", %{
      conn: conn,
      tenant: tenant
    } do
      # connection_id is the Connections tab's selection AND an HTTP filter.
      # Leaving it in the URL across a tab click filtered the HTTP list down to
      # that connection, so the rows disappeared — and the expanded-row state,
      # which is pruned to the rows on screen, was destroyed with them.
      exchange = create_exchange(tenant)

      {:ok, view, _html} = live(conn, "/monitor?monitor_tab=http&time_range=60")
      render_async(view, 5_000)
      assert_row_rendered(view, exchange.id)

      view
      |> element("#http-tab [data-row-id='#{exchange.id}'] .main-row-content")
      |> render_click()

      assert_patch(view)

      render_click(view, "toggle_details_group", %{"group" => "timing"})
      assert_patch(view)

      view
      |> with_target("#http-tab")
      |> render_click("show_connection", %{
        "connection-id" => Ecto.UUID.generate(),
        "type" => "inbound"
      })

      assert assert_patch(view) =~ "monitor_tab=connections"

      render_click(view, "switch_tab", %{"tab" => "http"})
      back = assert_patch(view)

      refute back =~ "connection_id",
             "a plain tab click must not carry the Connections tab selection back as a filter"

      assert back =~ "details_collapsed=timing"
      assert_row_rendered(view, exchange.id)

      assert has_element?(view, "[data-row-id='#{exchange.id}'][data-expanded]"),
             "the expanded row should survive a trip to the connection and back"
    end
  end

  # The URL carries only the last 12 hex characters of a row id — enough to tell
  # the loaded page's rows apart. Spelled out here rather than called from
  # ExpansionIds so the assertion checks the rule instead of mirroring it.
  defp short_id(id), do: id |> to_string() |> String.slice(-12, 12)

  # Clicks the row, checks the URL carries it, then reloads that URL and checks
  # the row comes back expanded.
  defp assert_expand_survives_reload(conn, path, tab_selector, row_id, param) do
    {:ok, view, _html} = live(conn, path)
    render_async(view, 5_000)
    assert_row_rendered(view, row_id)

    view
    |> element("#{tab_selector} [data-row-id='#{row_id}'] .main-row-content")
    |> render_click()

    assert has_element?(view, "[data-row-id='#{row_id}'][data-expanded]"),
           "row did not expand server-side — is `expanded_ids` passed to the table?"

    patched = assert_patch(view)
    assert patched =~ "#{param}=#{short_id(row_id)}"

    {:ok, view2, _html} = live(conn, patched)
    render_async(view2, 5_000)
    assert_row_rendered(view2, row_id)

    assert has_element?(view2, "[data-row-id='#{row_id}'][data-expanded]"),
           "row did not come back expanded after a reload"
  end

  # Whether the next patch replaces the current history entry or pushes a new
  # one — the difference the browser's back button actually depends on, and
  # which assert_patch/1 discards.
  defp patch_kind(view) do
    # No explicit timeout: inherit :assert_receive_timeout with the rest of the
    # suite, so this one call site does not keep its own tighter budget.
    assert_receive {_ref, {:patch, _topic, %{kind: kind}}}
    # Keep the proxy's view of the current path in step with what we consumed.
    _ = render(view)
    to_string(kind)
  end

  # The monitor loads asynchronously; poll until the row lands.
  # 4s, not 1s. The row arrives through a parent-to-component `send_update` and
  # a stream operation, and under a full-suite run — twenty cases competing for
  # schedulers — a second was not always enough, so the assertion flunked on a
  # row that was merely late. The budget is only ever spent on the way to a
  # failure: the loop returns the moment the row appears.
  defp assert_row_rendered(view, id, tries \\ 200) do
    if render(view) =~ "data-row-id=\"#{id}\"" do
      :ok
    else
      if tries == 0 do
        flunk("row #{id} never appeared in the monitor")
      else
        Process.sleep(20)
        assert_row_rendered(view, id, tries - 1)
      end
    end
  end

  defp create_exchange(tenant) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: "https://expansion.example.test/api/row",
      status_code: 200,
      response_time_us: 1000,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end
end
