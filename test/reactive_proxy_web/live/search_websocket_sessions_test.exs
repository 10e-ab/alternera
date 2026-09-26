defmodule ReactiveProxyWeb.SearchWebSocketSessionsTest do
  @moduledoc """
  The WebSocket Sessions type on the Search page, end to end: the simple
  filters, the "opened in the range" rule, the session_id deep link,
  expanding a row and its View Messages link, sorting, the tree, the Bytes
  graph and advanced mode.
  """
  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.ListFixtures
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Search.QueryEncoder

  @type_path "/search?search_type=websocket_sessions&time_range=60"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-wss-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    connection = ListFixtures.create_inbound_connection(tenant)

    chat =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://alpha-chat.example.test/room?token=secret",
        upstream_host: "alpha-chat.example.test",
        status: "connected",
        inbound_connection_id: connection.id,
        headers: %{"x-upgrade-marker" => "alpha-header"},
        bytes_sent: 10,
        bytes_received: 20
      })

    feed =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://beta-feed.example.test/stream",
        upstream_host: "beta-feed.example.test",
        status: "closed",
        disconnected_at: DateTime.utc_now(),
        close_code: 1000,
        bytes_sent: 5_000,
        bytes_received: 9_000
      })

    broken =
      ListFixtures.create_ws_session(tenant, %{
        upstream_url: "wss://gamma-feed.example.test/broken",
        upstream_host: "gamma-feed.example.test",
        status: "closed",
        disconnected_at: DateTime.utc_now(),
        close_code: 1006
      })

    {:ok,
     user: user, tenant: tenant, connection: connection, chat: chat, feed: feed, broken: broken}
  end

  test "a URL filter matches the path, not the query string", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&url=/room")

    await(view, &(&1 =~ "alpha-chat.example.test"))
    refute render(view) =~ "beta-feed.example.test"

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&url=token")
    await(view, &(&1 =~ "0 results" or &1 =~ "No WebSocket sessions found"))
    refute render(view) =~ "alpha-chat.example.test"
  end

  test "host alternatives, status and close codes", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&upstream_host=alpha-chat|gamma-feed")

    await(view, &(&1 =~ "alpha-chat.example.test" and &1 =~ "gamma-feed.example.test"))
    refute render(view) =~ "beta-feed.example.test"

    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&status=open")
    await(view, &(&1 =~ "alpha-chat.example.test"))
    refute render(view) =~ "beta-feed.example.test"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&close_code=1006,1011")

    await(view, &(&1 =~ "gamma-feed.example.test"))
    refute render(view) =~ "beta-feed.example.test"

    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @type_path <> "&inbound_connection_id=#{ctx.connection.id}"
      )

    await(view, &(&1 =~ "alpha-chat.example.test"))
    refute render(view) =~ "gamma-feed.example.test"
  end

  test "a close code that is not a number shows an error and matches nothing", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&close_code=abnormal")

    Process.sleep(100)
    assert render(view) =~ "Close codes are whole numbers"
    refute render(view) =~ "gamma-feed.example.test"
  end

  test "a session that opened before the range is not listed, though it is still open", ctx do
    three_hours_ago = DateTime.add(DateTime.utc_now(), -3, :hour)

    old =
      ListFixtures.create_ws_session(ctx.tenant, %{
        id: uuid_at(three_hours_ago),
        upstream_url: "wss://delta-old.example.test/long",
        upstream_host: "delta-old.example.test",
        status: "connected",
        connected_at: three_hours_ago
      })

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&upstream_host=example.test")

    await(view, &(&1 =~ "alpha-chat.example.test"))
    refute render(view) =~ "delta-old.example.test"

    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        "/search?search_type=websocket_sessions&session_id=#{old.id}"
      )

    await(view, &(&1 =~ "delta-old.example.test"))
    assert render(view) =~ "delta-old.example.test"
  end

  test "a session_id link fills the id and derives a range around the session", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        "/search?search_type=websocket_sessions&session_id=#{ctx.feed.id}"
      )

    assert input_value(view, "filters[id]") == ctx.feed.id
    assert selected_time_range(view) == "custom"
    await(view, &(&1 =~ "beta-feed.example.test"))
    refute render(view) =~ "alpha-chat.example.test"
  end

  test "a row expands into the details, with View Messages as a link to that type", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&status=open")

    await(view, &(&1 =~ "alpha-chat.example.test"))

    render_click(view, "toggle_expand", %{"id" => ctx.chat.id})
    assert has_element?(view, "#ws-session-details-#{ctx.chat.id}")
    # Headers are not in the row's select; expanding reads them.
    assert render(view) =~ "alpha-header"
    # Show connection is the monitor's event.
    refute has_element?(
             view,
             ~s|#ws-session-details-#{ctx.chat.id} [phx-click="show_connection"]|
           )

    refute has_element?(
             view,
             ~s|#ws-session-details-#{ctx.chat.id} [phx-click="view_ws_messages"]|
           )

    [href] =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find("#ws-session-messages-link-#{ctx.chat.id}")
      |> Floki.attribute("href")

    query = href |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["search_type"] == "websocket_messages"
    assert query["session_id"] == ctx.chat.id
    assert query["time_range"] == "custom"

    render_click(view, "toggle_expand", %{"id" => ctx.chat.id})
    refute has_element?(view, "#ws-session-details-#{ctx.chat.id}")
  end

  test "the table sorts by upstream host and the URL records it", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path)

    await(view, &(&1 =~ "gamma-feed.example.test" and &1 =~ "alpha-chat.example.test"))

    render_click(view, "sort", %{"field" => "upstream_host", "direction" => "asc"})
    path = assert_patch(view)
    assert path =~ "search_sort=upstream_host"

    html = render(view)
    {alpha_at, _} = :binary.match(html, "alpha-chat.example.test")
    {gamma_at, _} = :binary.match(html, "gamma-feed.example.test")
    assert alpha_at < gamma_at
  end

  test "the tree groups by close code and host", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @type_path <>
          "&upstream_host=example.test&search_view=tree&search_group_by=close_code,host"
      )

    await(view, &(&1 =~ "close_code: (open)"))
    assert has_element?(view, "#search-remove-group-key-close_code")
    assert has_element?(view, "#search-tree-sort-form option[value=bytes]")

    labels =
      view
      |> render()
      |> Floki.parse_fragment!()
      |> Floki.find(~s|[data-tree-node="group"]|)
      |> Floki.attribute("aria-label")

    assert Enum.any?(labels, &(&1 =~ "close_code: (open)"))
    assert Enum.any?(labels, &(&1 =~ "close_code: 1006"))
    assert Enum.any?(labels, &(&1 =~ "close_code: 1000"))
  end

  test "the timeline switches to the Bytes graph and refuses HTTP's", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path)

    await(view, &(&1 =~ "alpha-chat.example.test"))

    render_click(view, "switch_timeline_graph", %{"graph" => "transfer_bytes"})
    path = assert_patch(view)
    assert path =~ "timeline_graph=transfer_bytes"
    assert_push_event(view, "timeline:init", %{graph_type: "transfer_bytes"})

    render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
    refute_patched(view)
  end

  describe "advanced mode" do
    test "a negated close code keeps the open session", ctx do
      query = tree([%{"field" => "close_code", "operator" => "not_eq", "value" => "1006"}])
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(query))

      await(view, &(&1 =~ "alpha-chat.example.test" and &1 =~ "beta-feed.example.test"))
      refute render(view) =~ "gamma-feed.example.test"
    end

    test "the condition rows offer this type's fields and a new one starts on url", ctx do
      {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), advanced_path(tree([])))

      view |> element("button", "+ Add Condition") |> render_click()
      path = assert_patch(view)

      %{"advanced_query" => encoded} =
        path |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      {:ok, decoded} = QueryEncoder.decode(encoded)
      assert [%{"field" => "url", "operator" => "contains"}] = decoded["conditions"]

      assert has_element?(view, "#advanced-search-tab select option[value=close_code]")
      assert has_element?(view, "#advanced-search-tab select option[value=bytes_received]")
      refute has_element?(view, "#advanced-search-tab select option[value=status_code]")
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

  defp advanced_path(query) do
    "/search?search_type=websocket_sessions&search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

  # A random UUIDv7 dated at `dt`: the timestamp prefix `from_datetime/1`
  # gives, the random bits of a fresh id. `from_datetime/1` alone is the
  # millisecond's lowest id, the same for every caller in that millisecond,
  # and the session partitions are shared by every async test.
  defp uuid_at(dt) do
    String.slice(UUIDv7.from_datetime(dt), 0, 14) <>
      String.slice(Ash.UUIDv7.generate(), 14..-1//1)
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
