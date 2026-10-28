defmodule AlterneraProxyWeb.Components.TenantSwitcherQueryCountTest do
  @moduledoc """
  The navbar's tenant switcher must not re-query the user's tenant memberships
  on every render.

  `LiveUserAuth.on_mount/4` loads the memberships once per render — ONE query,
  pinned exactly here — and answers both the tenant resolution and the
  `:user_tenants` assign from it. `Layouts.app/1` is a *function* component: its
  assigns map is rebuilt from the call-site attrs on every invocation, so it
  only sees `:user_tenants` if the call site forwards it. When no call site did,
  `<.tenant_switcher>` always received `:not_loaded` and fired its synchronous
  `Ash.read` of `UserTenantMembership` on every render of every navbar page —
  three patches of `/docs` cost three membership queries, and the fix took that
  to zero. Nothing fails loudly if a new call site forgets the attr, which is
  what this test is for.

  The per-render counts are exact rather than upper bounds, because every query
  that used to push them above one was a duplicate of the same read: the
  resolution path's membership check, which runs before `:user_tenants` exists,
  and the switcher's own `:not_loaded` fallback on the HTTP render.

  Not async: the counter attaches to the global Ecto query telemetry event, so a
  concurrently running test's membership query would be counted here.
  """

  use AlterneraProxyWeb.ConnCase, async: false

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxyWeb.UserDocs

  @repo_query [:alternera_proxy, :repo, :query]
  @membership_source "user_tenant_memberships"

  setup do
    tenant = create_tenant()

    user =
      create_user(%{
        email: "switcher-queries-#{System.unique_integer([:positive])}@test.com",
        current_tenant_id: tenant.id
      })

    # `create_user/1` with a `current_tenant_id` also creates the membership, so
    # this user really belongs to the tenant they are parked on — the mount
    # takes the ordinary branch, not the re-homing one, which is the render
    # this budget is about.
    {:ok, tenant: tenant, user: user}
  end

  describe "membership queries per render" do
    test "a connected mount loads memberships once and re-renders load none",
         %{conn: conn, user: user} do
      conn = log_in_user(conn, user)

      handler_id = attach_membership_counter()
      on_exit(fn -> :telemetry.detach(handler_id) end)

      conn = get(conn, "/docs")
      html = html_response(conn, 200)

      # Guard: we are measuring a page that really renders the switcher.
      assert html =~ ~s(id="tenant-switcher")

      dead_render_queries = drain_membership_queries()

      assert dead_render_queries == 1,
             "expected the disconnected HTTP render to read the memberships exactly once, " <>
               "got #{dead_render_queries} — `on_mount/4` assigns `:user_tenants` from the " <>
               "same read the tenant resolution uses, so neither the resolution path nor " <>
               "the switcher's `:not_loaded` fallback should issue one of its own"

      {:ok, view, _html} = live(conn)

      mount_queries = drain_membership_queries()

      assert mount_queries == 1,
             "expected the connected mount to read the memberships exactly once, got " <>
               "#{mount_queries} — `on_mount/4` reads them once and answers both the tenant " <>
               "resolution and the `:user_tenants` assign from that one list"

      # Re-renders driven through handle_params. Each changes `current_uri`, so
      # `Layouts.app/1` — and with it `<.tenant_switcher>` — really is
      # re-invoked rather than skipped by change tracking; the aria-current
      # assertion below is the control that the page did re-render.
      slugs = doc_slugs()

      for slug <- slugs do
        render_patch(view, "/docs/#{slug}")
        assert has_element?(view, "#docs-nav-#{slug}[aria-current=page]")
      end

      rerender_queries = drain_membership_queries()

      assert rerender_queries == 0,
             "expected no membership queries across #{length(slugs)} re-renders, got " <>
               "#{rerender_queries} — the tenant switcher fell back to a synchronous DB " <>
               "query, which means `user_tenants` is not reaching `Layouts.app/1` from " <>
               "the call site (every `<Layouts.app>` needs `user_tenants={@user_tenants}`)"
    end
  end

  # Three distinct pages, so every patch is a real navigation.
  defp doc_slugs do
    UserDocs.all()
    |> Enum.take(3)
    |> Enum.map(& &1.slug)
  end

  defp attach_membership_counter do
    test_pid = self()
    handler_id = "membership-query-counter-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler_id,
      @repo_query,
      fn _event, _measurements, metadata, _config ->
        if metadata[:source] == @membership_source do
          send(test_pid, :membership_query)
        end
      end,
      nil
    )

    handler_id
  end

  defp drain_membership_queries(count \\ 0) do
    receive do
      :membership_query -> drain_membership_queries(count + 1)
    after
      50 -> count
    end
  end
end
