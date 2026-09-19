defmodule ReactiveProxyWeb.TenantSwitcherDefaultTest do
  @moduledoc """
  The tenant switcher's footer distinguishes the tenant this browser tab is
  looking at (`?tenant_id=`) from the user's STORED default tenant
  (`user.current_tenant_id`).

  On the stored default it states so and offers nothing; on any other tenant
  the tab is viewing it offers `#tenant-switcher-set-default`, a plain GET to
  `/switch-tenant/:id` that promotes THAT tenant — not the one already
  stored — and comes back to the same page with its query string intact.

  The distinction only exists because `LiveUserAuth.mount_required_user/2`
  assigns `:default_tenant_id` separately: the `?tenant_id=` branch rewrites
  `current_tenant_id` on the in-memory `@current_user`, so the layout cannot
  read the stored default off the user struct.

  ## Why a mounted page and not only `render_component/2`

  `Layouts.app/1` declares `attr :default_tenant_id` with a nil default, which
  reads like it picks up the socket assign. It does not: a function component
  receives only what its tag writes, so the assign reaches
  `Layouts.tenant_switcher/1` solely because every page that renders the
  navbar passes `default_tenant_id={@default_tenant_id}`. Miss that on one
  page and its footer offers "Make this my default" while you are already on
  your default, with no warning and no crash.

  A component-level test cannot see that — it hands the value in directly and
  passes either way. So the first test below drives
  `Layouts.tenant_switcher/1` in isolation to pin the component's own logic,
  and the rest mount a real page, which is what pins the wiring.
  """

  use ReactiveProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import ReactiveProxy.TestHelpers

  alias ReactiveProxy.Accounts.User
  alias ReactiveProxy.Accounts.UserTenantMembership
  alias ReactiveProxyWeb.Layouts

  # The cheapest authenticated page that renders the navbar: DocsLive's mount
  # touches no database at all (its pages are compiled in at build time), so
  # what these tests exercise is the switcher and nothing else.
  @page "/docs"

  setup do
    home = create_tenant()
    other = create_tenant()

    # create_user/1 with :current_tenant_id also creates the membership.
    user = create_user(%{current_tenant_id: home.id})
    create_membership(user, other)

    %{home: home, other: other, user: reload_user(user)}
  end

  # The switcher is behind :multi_tenant, and so is switching to a tenant other
  # than the current one. The override is process-scoped and reaches the
  # LiveView through `$callers`, which is what keeps this file async.
  defp enable_multi_tenant! do
    ReactiveProxy.Licensing.put_test_override(:pro, true)
    ReactiveProxy.Licensing.put_test_override(:features, %{multi_tenant: true})
  end

  defp reload_user(user), do: Ash.get!(User, user.id, authorize?: false)

  defp memberships_of(user) do
    UserTenantMembership
    |> Ash.Query.for_read(:enabled_for_user, %{user_id: user.id})
    |> Ash.Query.load(tenant: [:id, :name, :disabled])
    |> Ash.read!(authorize?: false)
  end

  defp select(html, selector) do
    html |> Floki.parse_fragment!() |> Floki.find(selector)
  end

  describe "the dropdown footer" do
    test "the component marks the stored default when it is given one", %{
      user: user,
      home: home
    } do
      enable_multi_tenant!()

      html =
        render_component(&Layouts.tenant_switcher/1,
          current_user: user,
          current_uri: @page,
          user_tenants: memberships_of(user),
          default_tenant_id: home.id
        )

      assert select(html, "#tenant-switcher .hero-star-solid") != [],
             "the footer should mark the current tenant as the stored default"

      assert select(html, "#tenant-switcher-set-default") == [],
             "the stored default must not be offered for promotion again"
    end

    test "on the stored default tenant the page says so and offers no action", %{
      conn: conn,
      user: user
    } do
      enable_multi_tenant!()

      {:ok, view, _html} = live(log_in_user(conn, user), @page)

      # Sanity: the switcher rendered at all, so what the footer does below is
      # the footer's decision and not a hidden navbar.
      assert has_element?(view, "#tenant-switcher-button")

      refute has_element?(view, "#tenant-switcher-set-default"),
             "already on the stored default, yet the footer offers to set it again — " <>
               "check that this page passes default_tenant_id into <Layouts.app>"

      assert has_element?(view, "#tenant-switcher .hero-star-solid"),
             "the footer should mark the current tenant as the stored default"

      assert has_element?(view, "#tenant-switcher", "Your default tenant")
    end

    test "with ?tenant_id= it offers to promote the TAB's tenant", %{
      conn: conn,
      user: user,
      home: home,
      other: other
    } do
      enable_multi_tenant!()

      {:ok, view, _html} = live(log_in_user(conn, user), "#{@page}?tenant_id=#{other.id}")

      assert has_element?(view, "#tenant-switcher-set-default"),
             "a non-default tenant the user belongs to should be promotable"

      assert has_element?(
               view,
               "#tenant-switcher-set-default[href='/switch-tenant/#{other.id}']"
             ),
             "the link must target the tenant this tab is viewing"

      refute has_element?(
               view,
               "#tenant-switcher-set-default[href='/switch-tenant/#{home.id}']"
             ),
             "the link must not target the tenant that is already the default"
    end
  end

  describe "GET /switch-tenant/:tenant_id" do
    test "promotes the tab's tenant and returns to the same page and query", %{
      conn: conn,
      user: user,
      home: home,
      other: other
    } do
      enable_multi_tenant!()

      assert user.current_tenant_id == home.id

      referer = "/settings?tenant_id=#{other.id}"

      conn =
        conn
        |> log_in_user(user)
        |> put_req_header("referer", referer)
        |> get("/switch-tenant/#{other.id}")

      assert redirected_to(conn) == referer
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Default tenant updated"
      assert reload_user(user).current_tenant_id == other.id
    end
  end
end
