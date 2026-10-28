defmodule AlterneraProxyWeb.SearchConnectionsTest do
  @moduledoc """
  The Inbound and Outbound Connections types on the Search page, end to
  end: the simple filters, the connection id in both of its forms, the
  deep link, expanding a row into the monitor's details with its traffic
  buttons turned into Search links, sorting, the tree and the graphs.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Search.QueryEncoder

  @inbound "/search?search_type=inbound_connections&time_range=60"
  @outbound "/search?search_type=outbound_connections&time_range=60"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-conn-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    api =
      ListFixtures.create_inbound_connection(tenant, %{
        connection_type: "http2",
        target_host: "alpha-api.example.test",
        auth_method: "alpha-auth-marker"
      })

    tunnel =
      ListFixtures.create_inbound_connection(tenant, %{
        connection_type: "passthrough",
        target_host: "beta-tunnel.example.test",
        disconnected_at: DateTime.utc_now(),
        close_reason: "idle_timeout"
      })

    plain =
      ListFixtures.create_inbound_connection(tenant, %{
        connection_type: "http",
        target_host: "gamma-plain.example.test",
        disconnected_at: DateTime.utc_now(),
        close_reason: "normal"
      })

    upstream_a =
      ListFixtures.create_outbound_connection(tenant, %{
        pool_type: :streaming_h2_holder,
        host: "delta-up.example.test"
      })

    upstream_b =
      ListFixtures.create_outbound_connection(tenant, %{
        pool_type: :http1,
        host: "epsilon-up.example.test",
        disconnected_at: DateTime.utc_now(),
        close_reason: "closed"
      })

    {:ok,
     user: user,
     tenant: tenant,
     api: api,
     tunnel: tunnel,
     plain: plain,
     upstream_a: upstream_a,
     upstream_b: upstream_b}
  end

  describe "inbound" do
    test "host alternatives, the All HTTP type and status", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), @inbound <> "&host=alpha-api|beta-tunnel")

      await(view, &(&1 =~ "alpha-api.example.test" and &1 =~ "beta-tunnel.example.test"))
      refute render(view) =~ "gamma-plain.example.test"

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @inbound <> "&type=all_http")
      await(view, &(&1 =~ "alpha-api.example.test" and &1 =~ "gamma-plain.example.test"))
      refute render(view) =~ "beta-tunnel.example.test"

      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), @inbound <> "&status=closed&close_reason=idle")

      await(view, &(&1 =~ "beta-tunnel.example.test"))
      refute render(view) =~ "gamma-plain.example.test"
    end

    test "the connection id takes the handler id or the row uuid", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), @inbound <> "&id=#{ctx.plain.connection_id}")

      await(view, &(&1 =~ "gamma-plain.example.test"))
      refute render(view) =~ "alpha-api.example.test"

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @inbound <> "&id=#{ctx.api.id}")
      await(view, &(&1 =~ "alpha-api.example.test"))
      refute render(view) =~ "gamma-plain.example.test"

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @inbound <> "&id=abc")
      Process.sleep(100)
      assert render(view) =~ "Enter a full connection UUID"
      refute render(view) =~ "alpha-api.example.test"
    end

    test "a connection_id link fills the id and derives a range around it", ctx do
      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.user),
          "/search?search_type=inbound_connections&connection_id=#{ctx.tunnel.id}"
        )

      assert input_value(view, "filters[id]") == ctx.tunnel.id
      assert selected_time_range(view) == "custom"
      await(view, &(&1 =~ "beta-tunnel.example.test"))
      refute render(view) =~ "alpha-api.example.test"
    end

    test "a row expands into the details, with the traffic buttons as Search links", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), @inbound <> "&host=alpha-api")

      await(view, &(&1 =~ "alpha-api.example.test"))
      render_click(view, "toggle_expand", %{"id" => ctx.api.id})

      assert has_element?(view, "#conn-details-#{ctx.api.id}")
      # Not in the row's select; expanding reads the whole record.
      # Shown upper-cased under Client Identity.
      assert render(view) =~ "ALPHA-AUTH-MARKER"
      refute has_element?(view, ~s|#conn-details-#{ctx.api.id} [phx-click="show_traffic"]|)

      assert link_query(view, "#conn-http-link-#{ctx.api.id}")
             |> Map.take(~w(search_type connection_id)) ==
               %{"search_type" => "http", "connection_id" => ctx.api.id}

      assert %{"search_type" => "websocket_sessions", "inbound_connection_id" => id} =
               link_query(view, "#conn-ws-link-#{ctx.api.id}")

      assert id == ctx.api.id

      assert %{"search_type" => "ssl_errors", "time_range" => "custom"} =
               link_query(view, "#conn-ssl-link-#{ctx.api.id}")
    end

    test "the table sorts by target host and the tree groups by type", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @inbound <> "&host=example.test")
      await(view, &(&1 =~ "gamma-plain.example.test" and &1 =~ "alpha-api.example.test"))

      render_click(view, "sort", %{"field" => "target_host", "direction" => "desc"})
      assert assert_patch(view) =~ "search_sort=target_host"

      html = render(view)
      {gamma_at, _} = :binary.match(html, "gamma-plain.example.test")
      {alpha_at, _} = :binary.match(html, "alpha-api.example.test")
      assert gamma_at < alpha_at

      {:ok, view, _html} =
        live(
          log_in_user(ctx.conn, ctx.user),
          @inbound <> "&host=example.test&search_view=tree&search_group_by=type,host"
        )

      await(view, &(&1 =~ "type: passthrough"))
      labels = group_labels(view)
      assert Enum.any?(labels, &(&1 =~ "type: http2"))
      assert Enum.any?(labels, &(&1 =~ "type: passthrough"))
    end

    test "the timeline offers Connections and Bytes, not HTTP's graphs", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @inbound <> "&host=example.test")
      await(view, &(&1 =~ "alpha-api.example.test"))

      render_click(view, "switch_timeline_graph", %{"graph" => "transfer_bytes"})
      assert assert_patch(view) =~ "timeline_graph=transfer_bytes"
      assert_push_event(view, "timeline:init", %{graph_type: "transfer_bytes"})

      render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
      refute_patched(view)
    end

    test "an advanced status condition narrows to the open connection", ctx do
      query = tree([%{"field" => "status", "operator" => "eq", "value" => "open"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced("inbound", query))

      await(view, &(&1 =~ "alpha-api.example.test"))
      refute render(view) =~ "beta-tunnel.example.test"
      assert has_element?(view, "#advanced-search-tab select option[value=sni_hostname]")
    end
  end

  describe "outbound" do
    test "host, pool and status", ctx do
      {:ok, view, _html} =
        live(log_in_user(ctx.conn, ctx.user), @outbound <> "&pool=streaming_h2_holder")

      await(view, &(&1 =~ "delta-up.example.test"))
      refute render(view) =~ "epsilon-up.example.test"

      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @outbound <> "&status=closed")
      await(view, &(&1 =~ "epsilon-up.example.test"))
      refute render(view) =~ "delta-up.example.test"
    end

    test "a row expands with an HTTP Traffic link", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @outbound <> "&host=delta-up")
      await(view, &(&1 =~ "delta-up.example.test"))

      render_click(view, "toggle_expand", %{"id" => ctx.upstream_a.id})
      assert has_element?(view, "#conn-details-#{ctx.upstream_a.id}")

      assert %{"search_type" => "http", "connection_id" => id} =
               link_query(view, "#conn-http-link-#{ctx.upstream_a.id}")

      assert id == ctx.upstream_a.id
    end

    test "an advanced pool condition and the outbound fields", ctx do
      query = tree([%{"field" => "pool", "operator" => "eq", "value" => "http1"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced("outbound", query))

      await(view, &(&1 =~ "epsilon-up.example.test"))
      refute render(view) =~ "delta-up.example.test"
      assert has_element?(view, "#advanced-search-tab select option[value=goaway_error_code]")
      refute has_element?(view, "#advanced-search-tab select option[value=sni_hostname]")
    end
  end

  defp tree(conditions) do
    %{
      "combinator" => "and",
      "not" => false,
      "enabled" => true,
      "conditions" => Enum.map(conditions, &Map.put(&1, "enabled", true)),
      "groups" => []
    }
  end

  defp advanced(direction, query) do
    "/search?search_type=#{direction}_connections&search_tab=advanced&time_range=60" <>
      "&advanced_query=" <> URI.encode_www_form(QueryEncoder.encode(query))
  end

  defp link_query(view, selector) do
    [href] =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find(selector)
      |> Floki.attribute("href")

    href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
  end

  defp group_labels(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|[data-tree-node="group"]|)
    |> Floki.attribute("aria-label")
  end

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 150) do
    cond do
      pred.(render(view)) ->
        :ok

      tries == 0 ->
        :ok

      true ->
        Process.sleep(20)
        await(view, pred, tries - 1)
    end
  end

  defp selected_time_range(view) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|select[name="filters[time_range]"] option[selected]|)
    |> Floki.attribute("value")
    |> List.first()
  end

  defp input_value(view, name) do
    view
    |> render()
    |> Floki.parse_fragment!()
    |> Floki.find(~s|input[name="#{name}"]|)
    |> Floki.attribute("value")
    |> List.first()
  end
end
