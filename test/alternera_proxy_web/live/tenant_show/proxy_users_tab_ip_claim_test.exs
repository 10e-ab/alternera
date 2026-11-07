defmodule AlterneraProxyWeb.TenantShow.ProxyUsersTabIpClaimTest do
  @moduledoc """
  Adding a source address to a proxy user claims that address for the whole
  installation, so the Manage IP Addresses modal offers it only to a user
  the `ProxyIpAddress` create policy lets through: the licensed super admin
  anywhere, a tenant admin only while the installation has a single tenant.

  Everyone else gets one sentence where the inputs were. The list below it,
  with its toggle and delete buttons, is the same for both, and pushing the
  event without the form is answered with that sentence too.
  """

  use AlterneraProxyWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import AlterneraProxy.TestHelpers

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyIpAddress
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing
  alias AlterneraProxyWeb.TenantShow.ProxyUserForm

  @sentence "Only a super admin can add an IP address on an installation with more than one tenant."

  setup do
    tenant = create_tenant()
    proxy_user = create_proxy_user(tenant, %{auth_methods: [:password, :ip], auth_match: :any})

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, tenant: tenant, proxy_user: proxy_user, admin: admin}
  end

  defp unique_ip do
    "10.#{rem(System.unique_integer([:positive]), 250)}.78.#{:rand.uniform(250)}"
  end

  defp row_count(ip) do
    ProxyIpAddress
    |> Ash.Query.filter(ip_address == ^ip)
    |> Ash.count!(authorize?: false)
  end

  # The tab loads its rows from a Task, so the row's button is polled for.
  defp open_ip_modal(conn, user, tenant, proxy_user) do
    {:ok, view, _html} = live(log_in_user(conn, user), "/tenants/#{tenant.id}?tenants_tab=proxy")
    button = "button[phx-click='manage_ip_addresses'][phx-value-id='#{proxy_user.id}']"

    assert_eventually(fn -> assert has_element?(view, button) end)

    view |> element(button) |> render_click()
    assert has_element?(view, "#ip-management-modal")
    view
  end

  # What the Add IP button sends, pushed straight at the component so it
  # arrives whether or not the button is on the page.
  defp push_add_ip(view, proxy_user, ip) do
    view
    |> with_target("#proxy-users-tab")
    |> render_click("add_ip_address", %{
      "proxy-user-id" => proxy_user.id,
      "ip" => ip,
      "description" => ""
    })
  end

  describe "a tenant admin on an installation with several tenants" do
    test "sees the sentence instead of the inputs, and keeps the list", ctx do
      row = create_proxy_ip(ctx.proxy_user, ctx.tenant, unique_ip())
      view = open_ip_modal(ctx.conn, ctx.admin, ctx.tenant, ctx.proxy_user)

      assert has_element?(view, "#ip-claim-restricted", @sentence)
      refute has_element?(view, "#new_ip_address")
      refute has_element?(view, "#add-ip-form")

      assert has_element?(view, "button[phx-click='toggle_ip_address'][phx-value-id='#{row.id}']")
      assert has_element?(view, "button[phx-click='delete_ip_address'][phx-value-id='#{row.id}']")
    end

    test "is answered with the sentence when the event is pushed anyway", ctx do
      view = open_ip_modal(ctx.conn, ctx.admin, ctx.tenant, ctx.proxy_user)
      ip = unique_ip()

      # The test env runs at `level: :none`. The level is raised for the
      # module that logs the refusal only (`ProxyUserForm`, which the tab
      # calls), and only around the event: the tab also logs from its
      # row-loading tasks, which other tests leave running.
      Logger.put_module_level(ProxyUserForm, :warning)
      on_exit(fn -> Logger.delete_module_level(ProxyUserForm) end)
      log = capture_log(fn -> push_add_ip(view, ctx.proxy_user, ip) end)
      Logger.delete_module_level(ProxyUserForm)

      assert has_element?(view, "#ip-error", @sentence)
      assert row_count(ip) == 0

      assert log =~ "add_ip_address refused"
      assert log =~ ctx.admin.id
      assert log =~ ctx.tenant.id
    end
  end

  describe "a licensed super admin" do
    test "gets the inputs and can add an address", ctx do
      super_admin = create_user(%{is_super_admin: true})
      view = open_ip_modal(ctx.conn, super_admin, ctx.tenant, ctx.proxy_user)

      assert has_element?(view, "#new_ip_address")
      assert has_element?(view, "#add-ip-form")
      refute has_element?(view, "#ip-claim-restricted")

      # Through the form itself: the proxy user's id rides in a hidden
      # field and the two inputs are named, with no script involved.
      ip = unique_ip()

      view
      |> form("#add-ip-form", %{"ip" => ip, "description" => "office"})
      |> render_submit()

      refute has_element?(view, "#ip-error")
      assert row_count(ip) == 1
      assert render(view) =~ ip
    end
  end

  describe "a tenant admin on a single-tenant installation" do
    setup ctx do
      Licensing.put_test_override(:pro, false)
      Licensing.put_test_override(:pro_edition, false)

      # The test database carries a tenant the schema migrations created
      # outside any sandbox, so "exactly one tenant" is made here, inside
      # this test's transaction.
      keep = Ecto.UUID.dump!(ctx.tenant.id)
      AlterneraProxy.Repo.delete_all(from(t in "tenants", where: t.id != ^keep))
      1 = Ash.count!(Tenant, authorize?: false)
      :ok
    end

    test "gets the inputs and can add an address", ctx do
      view = open_ip_modal(ctx.conn, ctx.admin, ctx.tenant, ctx.proxy_user)

      assert has_element?(view, "#new_ip_address")
      refute has_element?(view, "#ip-claim-restricted")

      ip = unique_ip()
      push_add_ip(view, ctx.proxy_user, ip)

      refute has_element?(view, "#ip-error")
      assert row_count(ip) == 1
    end
  end
end
