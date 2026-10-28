defmodule AlterneraProxyWeb.SearchAdvancedChunkedTest do
  @moduledoc """
  Every advanced search runs the chunked scan, whatever its conditions. The
  gate used to read only the simple filter map, which the condition tree
  never fills, so an advanced `contains` ran as one statement under the 65 s
  watchdog; then it read the tree but only for text conditions, so a plain
  status or outcome condition over a large range still did.
  """
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Search.QueryEncoder

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-adv-chunk-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    {:ok, user: user, tenant: tenant}
  end

  test "a URL contains condition runs the chunked scan", %{conn: conn, user: user, tenant: tenant} do
    exchange(tenant, "https://adv-chunk.example.test/one")
    exchange(tenant, "https://adv-chunk.example.test/two")

    query =
      tree([%{"field" => "url", "operator" => "contains", "value" => "adv-chunk.example.test"}])

    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn -> scan_finished?(view) end)
    html = render(view)
    assert html =~ "Showing 2 of 2 results"
    refute html =~ "rows scanned"
    assert html =~ "adv-chunk.example.test/one"
    assert html =~ "adv-chunk.example.test/two"
  end

  test "an indexed condition runs the chunked scan too", %{conn: conn, user: user, tenant: tenant} do
    exchange(tenant, "https://adv-single.example.test/one")

    query = tree([%{"field" => "status_code", "operator" => "eq", "value" => "200"}])
    {:ok, view, _html} = live(log_in_user(conn, user), search_path(query))

    await(view, fn -> scan_finished?(view) end)
    assert render(view) =~ "adv-single.example.test/one"
    assert render(view) =~ "Showing 1 of 1 results"
  end

  # The scan reached the end of the range and the timeline's count landed.
  defp scan_finished?(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    assigns.scan_complete and is_integer(assigns.total_count) and not assigns.timeline_loading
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
    "/search?search_tab=advanced&time_range=60&advanced_query=" <>
      URI.encode_www_form(QueryEncoder.encode(query))
  end

  defp exchange(tenant, url) do
    AlterneraProxy.Proxy.HttpExchange
    |> Ash.Changeset.for_create(:create, %{
      tenant_id: tenant.id,
      method: "GET",
      url: url,
      status_code: 200,
      response_time_us: 1_000,
      client_ip: "127.0.0.1",
      request_headers: %{"user-agent" => "test-client"},
      response_headers: %{"content-type" => "application/json"},
      requested_at: DateTime.utc_now(),
      responded_at: DateTime.utc_now()
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 100) do
    cond do
      pred.() ->
        :ok

      tries == 0 ->
        :ok

      true ->
        Process.sleep(20)
        await(view, pred, tries - 1)
    end
  end
end
