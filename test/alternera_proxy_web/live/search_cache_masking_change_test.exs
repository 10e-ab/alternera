defmodule AlterneraProxyWeb.SearchCacheMaskingChangeTest do
  @moduledoc """
  A Search result held across a type switch (`type_cache`) or a trip to
  another page (`ResultCache`) holds rows already masked for display, and a
  row set matched under the tenant's filter-on-masked-data setting. Once
  the tenant's masking changes, neither cache restores it: the type searches
  afresh, so a newly masked value is not shown from before the change.
  """

  # async: false — the LiveView process reads the application-wide settings
  # cache, so the masking change has to land in the global one.
  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.ListFixtures
  alias AlterneraProxy.SettingsCache

  setup do
    tenant = create_tenant(%{mask_body_patterns: []})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    user =
      create_user(%{
        email: "search-cache-mask-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id,
        timezone: "UTC"
      })

    ex = ListFixtures.create_http_exchange(tenant, %{url: "https://maskchange.example.test/a"})
    tab = "tab-#{System.unique_integer([:positive])}"
    {:ok, user: user, tenant: tenant, ex: ex, tab: tab}
  end

  defp change_masking(tenant) do
    SettingsCache.update_tenant_settings_sync(
      tenant.id,
      %{tenant | mask_body_patterns: [~s("secret":\\s*"[^"]*")]}
    )
  end

  test "a type switched back to after a masking change searches again", ctx do
    {:ok, view, _html} =
      live(log_in_user(ctx.conn, ctx.user), "/search?url=maskchange.example.test")

    assert_row_rendered(view, ctx.ex.id)
    wait_until(view, &settled?/1)

    render_click(view, "switch_search_type", %{"tab" => "websocket_messages"})
    assert_patch(view)
    assert %{"http" => _} = assigns(view).type_cache

    change_masking(ctx.tenant)

    # Only a fresh query can find this row; the held rows predate it. (Reading
    # `search_loading` right after the switch raced a fast search to its end.)
    later =
      ListFixtures.create_http_exchange(ctx.tenant, %{url: "https://maskchange.example.test/b"})

    render_click(view, "switch_search_type", %{"tab" => "http"})
    # Back on its own filters, but searched afresh rather than re-cut from
    # the held rows.
    assert assert_patch(view) =~ "url=maskchange.example.test"

    back = assigns(view)
    assert back.type_cache == %{}
    assert back.filters["url"] == "maskchange.example.test"
    wait_until(view, &settled?/1)
    assert_row_rendered(view, ctx.ex.id)
    assert_row_rendered(view, later.id)
  end

  test "a page reopened after a masking change searches again", ctx do
    conn = in_tab(ctx)
    {:ok, view, _html} = live(conn, "/search?url=maskchange.example.test")
    assert_row_rendered(view, ctx.ex.id)
    wait_until(view, &settled?/1)

    change_masking(ctx.tenant)

    # Without the change, a bare URL reopens the snapshot without a query
    # (SearchResultCacheLiveTest); after it the page starts empty.
    {:ok, back_view, _html} = live(conn, "/search")
    back = assigns(back_view)
    assert back.accumulated_results == []
    refute back.current_uri =~ "url=maskchange.example.test"
  end

  # -- Helpers --

  defp in_tab(ctx),
    do: ctx.conn |> log_in_user(ctx.user) |> put_connect_params(%{"tab_id" => ctx.tab})

  defp settled?(assigns) do
    not assigns.search_loading and assigns.timeline_pending_request == nil and
      not assigns.timeline_loading
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  defp wait_until(view, pred, tries \\ 400) do
    assigns = assigns(view)

    cond do
      pred.(assigns) -> assigns
      tries == 0 -> flunk("condition never held")
      true -> Process.sleep(20) && wait_until(view, pred, tries - 1)
    end
  end

  defp assert_row_rendered(view, exchange_id, tries \\ 200) do
    cond do
      render(view) =~ "data-row-id=\"#{exchange_id}\"" -> :ok
      tries == 0 -> flunk("exchange #{exchange_id} never appeared in the view")
      true -> Process.sleep(20) && assert_row_rendered(view, exchange_id, tries - 1)
    end
  end
end
