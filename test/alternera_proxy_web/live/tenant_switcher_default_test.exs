defmodule AlterneraProxyWeb.TenantSwitcherDefaultTest do
  @moduledoc """
  The tenant switcher's footer distinguishes the tenant this browser tab is
  looking at (`?tenant_id=`) from the user's STORED default tenant
  (`user.current_tenant_id`).

  On the stored default it states so and offers nothing; on any other tenant
  the tab is viewing it offers `#tenant-switcher-set-default`, the submit
  button of a form that POSTs to `/switch-tenant/:id` and promotes THAT
  tenant — not the one already stored — coming back to the same page with its
  query string intact. The route is POST because it writes
  `user.current_tenant_id`; the form is what carries the CSRF token.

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

  use AlterneraProxyWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.User
  alias AlterneraProxy.Accounts.UserTenantMembership
  alias AlterneraProxyWeb.Layouts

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
    AlterneraProxy.Licensing.put_test_override(:pro, true)
    AlterneraProxy.Licensing.put_test_override(:features, %{multi_tenant: true})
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
               "form[action='/switch-tenant/#{other.id}'] #tenant-switcher-set-default"
             ),
             "the form must target the tenant this tab is viewing"

      refute has_element?(
               view,
               "form[action='/switch-tenant/#{home.id}'] #tenant-switcher-set-default"
             ),
             "the form must not target the tenant that is already the default"

      # The write must not be reachable by navigation: a GET here is what the
      # route deliberately no longer serves, so nothing may render an href to
      # it. Guards against a future rewrite back to <.link method="post">,
      # whose href is exactly that GET.
      refute has_element?(view, "#tenant-switcher a[href^='/switch-tenant/']"),
             "the promote action must be a form submit, never a link"

      assert has_element?(
               view,
               "form[action='/switch-tenant/#{other.id}'] input[name='_csrf_token']"
             ),
             "the form must carry a CSRF token or protect_from_forgery will reject it"
    end
  end

  describe "POST /switch-tenant/:tenant_id" do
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
        |> post("/switch-tenant/#{other.id}")

      assert redirected_to(conn) == referer
      assert Phoenix.Flash.get(conn.assigns.flash, :info) =~ "Default tenant updated"
      assert reload_user(user).current_tenant_id == other.id
    end
  end

  # The dropdown's arrow keys walk `[data-tenant-item]` and Enter activates
  # what it finds inside the highlighted one (assets/js/hooks/tenant_switcher.js).
  # None of that runs here — this project has no JavaScript test runner — so
  # what these pin is the markup half of the contract, which is where the
  # footer fell out of the keyboard model in the first place: it sat outside
  # the index entirely and was reachable only with the mouse.
  describe "the footer's place in the roving index" do
    defp tenant_items(view) do
      view |> render() |> Floki.parse_fragment!() |> Floki.find("[data-tenant-item]")
    end

    defp index_of(item), do: item |> Floki.attribute("data-tenant-index") |> List.first()

    test "the promote action is the last item after the tenant rows", %{
      conn: conn,
      user: user,
      other: other
    } do
      enable_multi_tenant!()

      {:ok, view, _html} = live(log_in_user(conn, user), "#{@page}?tenant_id=#{other.id}")

      items = tenant_items(view)

      assert length(items) == 3,
             "two tenant rows plus the promote action should share one index"

      # Contiguous and zero-based, or ArrowDown lands on an index no element
      # claims and the highlight vanishes for a keypress.
      assert Enum.map(items, &index_of/1) == ["0", "1", "2"]

      last = List.last(items)

      assert Floki.find(last, "#tenant-switcher-set-default") != [],
             "the last item in the index should be the promote action"
    end

    test "the item holds a button, which is what Enter has to activate", %{
      conn: conn,
      user: user,
      other: other
    } do
      enable_multi_tenant!()

      {:ok, view, _html} = live(log_in_user(conn, user), "#{@page}?tenant_id=#{other.id}")

      last = view |> tenant_items() |> List.last()

      # The rows hold anchors; this one holds a submit button, because
      # promoting a tenant writes and posts a form. A handler that only
      # reaches for "a" finds nothing here and Enter silently does nothing.
      assert Floki.find(last, "button[type='submit']") != []
      assert Floki.find(last, "a") == []

      source = File.read!("assets/js/hooks/tenant_switcher.js")

      assert source =~ ~s|querySelector("a, button")|,
             "the Enter handler must activate a button as well as a link"
    end

    test "the stored-default label is not in the index", %{conn: conn, user: user} do
      enable_multi_tenant!()

      {:ok, view, _html} = live(log_in_user(conn, user), @page)

      items = tenant_items(view)

      # "Your default tenant" is a label, not an action. Indexing it would
      # give the arrow keys a stop that Enter cannot do anything with.
      assert length(items) == 2, "only the two tenant rows should be in the index"
      assert Enum.all?(items, &(Floki.find(&1, "#tenant-switcher-set-default") == []))
    end
  end
end
