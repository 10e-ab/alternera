defmodule AlterneraProxyWeb.SearchMcpSavedSearchTest do
  @moduledoc """
  A saved search created over MCP loads on the Search page and filters there:
  the strict validator and the normalisation write exactly the tree the page
  reads, and `search_url` opens it.
  """
  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.Mcp.SavedSearchTools

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "search-mcp-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    ListFixtures.create_http_exchange(tenant, %{url: "https://mcp-saved.example.test/match-me"})
    ListFixtures.create_http_exchange(tenant, %{url: "https://mcp-saved.example.test/skip-me"})

    {:ok, user: user, tenant: tenant}
  end

  defp create_over_mcp(user, tenant, query) do
    {:ok, saved} =
      SavedSearchTools
      |> Ash.ActionInput.for_action(
        :create_saved_search,
        %{name: "Over MCP", search_type: "http", query: query},
        actor: with_api_key(user, :tenant_admin),
        tenant: tenant.id
      )
      |> Ash.run_action()

    saved
  end

  defp match_tree do
    %{
      "combinator" => "and",
      "conditions" => [
        %{"field" => "url", "operator" => "contains", "value" => "match-me"},
        %{"field" => "status_code", "operator" => "in", "value" => [200, 201]}
      ]
    }
  end

  test "loading the search runs it and filters", %{conn: conn, user: user, tenant: tenant} do
    saved = create_over_mcp(user, tenant, match_tree())

    {:ok, view, _html} =
      live(log_in_user(conn, user), "/search?search_tab=advanced&time_range=60")

    render_hook(view, "load_search", %{"id" => saved.id})
    await(view, fn -> scan_finished?(view) end)

    html = render(view)
    assert html =~ "mcp-saved.example.test/match-me"
    refute html =~ "mcp-saved.example.test/skip-me"
    assert html =~ "Showing 1 of 1 results"
  end

  test "the returned search_url opens the same tree", %{conn: conn, user: user, tenant: tenant} do
    saved = create_over_mcp(user, tenant, match_tree())

    {:ok, view, _html} = live(log_in_user(conn, user), saved.search_url <> "&time_range=60")
    await(view, fn -> scan_finished?(view) end)

    assert :sys.get_state(view.pid).socket.assigns.query_structure == saved.query

    html = render(view)
    assert html =~ "mcp-saved.example.test/match-me"
    refute html =~ "mcp-saved.example.test/skip-me"
  end

  # The scan reached the end of the range and the timeline's count landed.
  defp scan_finished?(view) do
    assigns = :sys.get_state(view.pid).socket.assigns
    assigns.scan_complete and is_integer(assigns.total_count) and not assigns.timeline_loading
  end

  # Results and the scan status land asynchronously.
  defp await(view, pred, tries \\ 150) do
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
