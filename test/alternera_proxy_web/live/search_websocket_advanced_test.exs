defmodule AlterneraProxyWeb.SearchWebSocketAdvancedTest do
  @moduledoc """
  Advanced search on the WebSocket Messages type: a payload condition
  matches the stored text, a URL condition reaches the session, and the
  condition rows offer the WebSocket catalogue.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Search.QueryEncoder

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-ws-adv-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    chat =
      ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://adv-a.example.test/chat"})

    feed =
      ListFixtures.create_ws_session(tenant, %{upstream_url: "wss://adv-b.example.test/feed"})

    ListFixtures.create_ws_message(tenant, chat, %{payload_text: "adv-alpha-one"})

    ListFixtures.create_ws_message(tenant, chat, %{
      payload_text: "adv-beta-two",
      direction: "server_to_client"
    })

    ListFixtures.create_ws_message(tenant, feed, %{payload_text: "adv-gamma-three"})

    {:ok, user: user, tenant: tenant}
  end

  test "a payload contains condition matches the stored text", %{conn: conn, user: user} do
    # An advanced condition takes its value literally: no `|` alternatives
    # here, unlike the simple form's text boxes.
    query = tree([%{"field" => "payload", "operator" => "contains", "value" => "adv-alpha"}])
    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, &(&1 =~ "adv-alpha-one"))
    html = render(view)
    assert html =~ "adv-alpha-one"
    refute html =~ "adv-gamma-three"
    refute html =~ "adv-beta-two"
  end

  test "a URL contains condition joins the session and a direction condition narrows it", %{
    conn: conn,
    user: user
  } do
    query =
      tree([
        %{"field" => "url", "operator" => "contains", "value" => "/chat"},
        %{"field" => "direction", "operator" => "eq", "value" => "server_to_client"}
      ])

    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, &(&1 =~ "adv-beta-two"))
    html = render(view)
    assert html =~ "adv-beta-two"
    refute html =~ "adv-alpha-one"
    refute html =~ "adv-gamma-three"
  end

  test "the condition row offers the WebSocket fields, not HTTP's", %{conn: conn, user: user} do
    query = tree([%{"field" => "url", "operator" => "contains", "value" => ""}])
    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    assert has_element?(view, "#advanced-search-tab select option[value=payload]")
    assert has_element?(view, "#advanced-search-tab select option[value=payload_size]")
    refute has_element?(view, "#advanced-search-tab select option[value=status_code]")
    refute has_element?(view, "#advanced-search-tab select option[value=method]")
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

  defp search_path(query) do
    "/search?search_type=websocket_messages&search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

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
end
