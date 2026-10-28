defmodule AlterneraProxyWeb.SearchWebSocketMessagesTest do
  @moduledoc """
  The WebSocket Messages type on the Search page, end to end: the simple
  filters, the message_id deep link, expanding a row and prettifying its
  payload, sorting, the tree levels and the Bytes graph.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures

  @type_path "/search?search_type=websocket_messages&time_range=60"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-ws-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    chat =
      ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://alpha.example.test/chat"})

    feed = ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://beta.example.test/feed"})

    alpha =
      ListFixtures.create_ws_message(tenant, chat, %{
        payload_text: "alpha-payload-one",
        payload_size: 17
      })

    beta =
      ListFixtures.create_ws_message(tenant, chat, %{
        payload_text: "beta-payload-two",
        direction: "server_to_client",
        message_type: "binary",
        payload_size: 4_096
      })

    gamma =
      ListFixtures.create_ws_message(tenant, feed, %{
        payload_text: "gamma-payload-three",
        payload_size: 19
      })

    {:ok,
     user: user, tenant: tenant, chat: chat, feed: feed, alpha: alpha, beta: beta, gamma: gamma}
  end

  test "a payload filter with alternatives finds both", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&payload=alpha-payload|gamma-payload")

    await(view, &(&1 =~ "alpha-payload-one" and &1 =~ "gamma-payload-three"))
    html = render(view)
    assert html =~ "alpha-payload-one"
    assert html =~ "gamma-payload-three"
    refute html =~ "beta-payload-two"
  end

  test "the URL filter matches the session's path", ctx do
    {:ok, view, _html} = live(log_in_user(ctx.conn, ctx.user), @type_path <> "&url=/feed")

    await(view, &(&1 =~ "gamma-payload-three"))
    html = render(view)
    assert html =~ "gamma-payload-three"
    refute html =~ "alpha-payload-one"
  end

  test "direction, type, size and session id filter", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @type_path <> "&direction=server_to_client&message_type=binary"
      )

    await(view, &(&1 =~ "beta-payload-two"))
    html = render(view)
    assert html =~ "beta-payload-two"
    refute html =~ "alpha-payload-one"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&payload_size=>18%26<1KB")

    await(view, &(&1 =~ "gamma-payload-three"))
    html = render(view)
    assert html =~ "gamma-payload-three"
    refute html =~ "alpha-payload-one"
    refute html =~ "beta-payload-two"

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&session_id=#{ctx.feed.id}")

    await(view, &(&1 =~ "gamma-payload-three"))
    refute render(view) =~ "alpha-payload-one"
  end

  test "a message_id link fills the id and derives a range around the message", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        "/search?search_type=websocket_messages&message_id=#{ctx.alpha.id}"
      )

    assert input_value(view, "filters[id]") == ctx.alpha.id
    assert selected_time_range(view) == "custom"
    await(view, &(&1 =~ "alpha-payload-one"))
    assert render(view) =~ "alpha-payload-one"
    refute render(view) =~ "gamma-payload-three"
  end

  test "a row expands into the message details and its payload prettifies", ctx do
    json =
      ListFixtures.create_ws_message(ctx.tenant, ctx.chat, %{
        payload_text: ~s({"outer":{"inner":1}})
      })

    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&session_id=#{ctx.chat.id}")

    await(view, &(&1 =~ "alpha-payload-one"))

    render_click(view, "toggle_expand", %{"id" => json.id})
    assert has_element?(view, "#ws-details-#{json.id}")

    render_click(view, "prettify_body", %{
      "body_id" => "ws-payload-#{json.id}",
      "record_id" => json.id,
      "record_type" => "websocket_message"
    })

    assert_push_event(view, "update_body_display", %{
      "is_prettified" => true,
      "content" => content
    })

    assert content =~ "\"outer\""

    render_click(view, "toggle_expand", %{"id" => json.id})
    refute has_element?(view, "#ws-details-#{json.id}")
  end

  test "the table sorts by payload size and the URL records it", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&session_id=#{ctx.chat.id}")

    await(view, &(&1 =~ "alpha-payload-one"))

    render_click(view, "sort", %{"field" => "payload_size", "direction" => "asc"})
    path = assert_patch(view)
    assert path =~ "search_sort=payload_size"
    assert path =~ "search_dir=asc"

    html = render(view)
    {alpha_at, _} = :binary.match(html, "alpha-payload-one")
    {beta_at, _} = :binary.match(html, "beta-payload-two")
    assert alpha_at < beta_at
  end

  test "the tree groups by the session's host and by direction", ctx do
    {:ok, view, _html} =
      live(
        log_in_user(ctx.conn, ctx.user),
        @type_path <>
          "&search_view=tree&search_group_by=host,direction&direction=client_to_server"
      )

    await(view, &(&1 =~ "alpha.example.test"))
    assert has_element?(view, "#search-remove-group-key-host")
    assert has_element?(view, "#search-remove-group-key-direction")
    assert has_element?(view, "#search-tree-sort-form option[value=size]")
    html = render(view)
    assert html =~ "alpha.example.test"
    assert html =~ "beta.example.test"
  end

  test "the timeline switches to the Bytes graph", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), @type_path <> "&session_id=#{ctx.chat.id}")

    await(view, &(&1 =~ "alpha-payload-one"))

    render_click(view, "switch_timeline_graph", %{"graph" => "bytes"})
    path = assert_patch(view)
    assert path =~ "timeline_graph=bytes"
    assert_push_event(view, "timeline:init", %{graph_type: "bytes"})

    # An HTTP graph is refused on this type.
    render_click(view, "switch_timeline_graph", %{"graph" => "status_codes"})
    refute_patched(view)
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
