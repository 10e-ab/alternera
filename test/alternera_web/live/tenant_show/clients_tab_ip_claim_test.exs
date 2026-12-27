defmodule AlterneraWeb.TenantShow.ClientsTabIpClaimTest do
  @moduledoc """
  Adding a source address to a client claims that address for the whole
  installation, so the client tab offers it only to a client
  the `ProxyIpAddress` create policy lets through: the licensed super admin
  anywhere, a tenant admin only while the installation has a single tenant.

  Everyone else gets one sentence where the inputs were. The list below it,
  with its toggle and delete buttons, is the same for both, and pushing the
  event without the form is answered with that sentence too.
  """

  use AlterneraWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import AlterneraWeb.WorkbenchHelpers, only: [open_client: 3]
  import Phoenix.LiveViewTest
  import Alternera.TestHelpers

  require Ash.Query

  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Accounts.Tenant
  alias Alternera.Licensing
  alias AlterneraWeb.TenantShow.ClientForm
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.ClientItem

  @sentence "Only a super admin can add an IP address on an installation with more than one tenant."

  setup do
    tenant = create_tenant()
    client = create_client(tenant, %{auth_methods: [:password, :ip], auth_match: :any})

    # create_user(current_tenant_id:) creates a tenant_admin membership.
    admin = create_user(%{current_tenant_id: tenant.id})

    {:ok, tenant: tenant, client: client, admin: admin}
  end

  defp unique_ip do
    "10.#{rem(System.unique_integer([:positive]), 250)}.78.#{:rand.uniform(250)}"
  end

  defp row_count(ip) do
    ProxyIpAddress
    |> Ash.Query.filter(ip_address == ^ip)
    |> Ash.count!(authorize?: false)
  end

  # What the Add IP button sends, pushed straight at the component so it
  # arrives whether or not the button is on the page.
  defp push_add_ip(view, client, ip) do
    view
    |> with_target("#" <> Workbench.item_dom_id(ClientItem.key(client.tenant_id, client.id)))
    |> render_click("add_ip", %{"ip" => ip, "description" => ""})
  end

  describe "a tenant admin on an installation with several tenants" do
    test "sees the sentence instead of the inputs, and keeps the list", ctx do
      row = create_proxy_ip(ctx.client, ctx.tenant, unique_ip())
      view = open_client(log_in_user(ctx.conn, ctx.admin), ctx.tenant, ctx.client)

      assert has_element?(view, "#p0-client-ip-claim-restricted", @sentence)
      refute has_element?(view, "#p0-client-ip-address")
      refute has_element?(view, "#p0-client-add-ip")

      assert has_element?(view, "#p0-client-toggle-ip-#{row.id}")
      assert has_element?(view, "#p0-client-delete-ip-#{row.id}")
    end

    test "is answered with the sentence when the event is pushed anyway", ctx do
      view = open_client(log_in_user(ctx.conn, ctx.admin), ctx.tenant, ctx.client)
      ip = unique_ip()

      # The test env runs at `level: :none`. The level is raised for the
      # module that logs the refusal only (`ClientForm`, which the tab
      # calls), and only around the event: the tab also logs from its
      # row-loading tasks, which other tests leave running.
      Logger.put_module_level(ClientForm, :warning)
      on_exit(fn -> Logger.delete_module_level(ClientForm) end)
      log = capture_log(fn -> push_add_ip(view, ctx.client, ip) end)
      Logger.delete_module_level(ClientForm)

      assert has_element?(view, "#p0-client-ip-error", @sentence)
      assert row_count(ip) == 0

      assert log =~ "add_ip_address refused"
      assert log =~ ctx.admin.id
      assert log =~ ctx.tenant.id
    end
  end

  describe "a licensed super admin" do
    test "gets the inputs and can add an address", ctx do
      super_admin = create_user(%{is_super_admin: true})
      view = open_client(log_in_user(ctx.conn, super_admin), ctx.tenant, ctx.client)

      assert has_element?(view, "#p0-client-ip-address")
      assert has_element?(view, "#p0-client-add-ip")
      refute has_element?(view, "#p0-client-ip-claim-restricted")

      # Through the form itself.
      ip = unique_ip()

      view
      |> form("#p0-client-add-ip", %{"ip" => ip, "description" => "office"})
      |> render_submit()

      refute has_element?(view, "#p0-client-ip-error")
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
      Alternera.Repo.delete_all(from(t in "tenants", where: t.id != ^keep))
      1 = Ash.count!(Tenant, authorize?: false)
      :ok
    end

    test "gets the inputs and can add an address", ctx do
      view = open_client(log_in_user(ctx.conn, ctx.admin), ctx.tenant, ctx.client)

      assert has_element?(view, "#p0-client-ip-address")
      refute has_element?(view, "#p0-client-ip-claim-restricted")

      ip = unique_ip()
      push_add_ip(view, ctx.client, ip)

      refute has_element?(view, "#p0-client-ip-error")
      assert row_count(ip) == 1
    end
  end
end
