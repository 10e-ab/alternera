defmodule AlterneraProxy.Accounts.ProxyIpAddressClaimPolicyTest do
  @moduledoc """
  A `ProxyIpAddress` binds a source address to a proxy user, and addresses
  are unique across the installation, so creating one claims the address for
  that user's tenant. Who may claim:

    * the licensed super admin and the system actor, always;
    * a `tenant_admin` / `test_admin` member only on a single-tenant
      installation, where there is no other tenant's address to claim.

  Updating (`active`, `description`) and releasing an address stay with the
  tenant's admins: that is not a claim.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AlterneraProxy.Accounts.ProxyIpAddress
  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Licensing

  setup do
    tenant = create_tenant(%{})
    proxy_user = create_proxy_user(tenant, %{auth_methods: [:password, :ip], auth_match: :any})
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")

    %{tenant: tenant, proxy_user: proxy_user, admin: admin}
  end

  defp attrs(proxy_user, tenant, ip) do
    %{proxy_user_id: proxy_user.id, tenant_id: tenant.id, ip_address: ip}
  end

  defp claim(actor, proxy_user, tenant, ip) do
    ProxyIpAddress.create(attrs(proxy_user, tenant, ip), actor: actor, tenant: tenant.id)
  end

  defp unique_ip,
    do: "10.#{rem(System.unique_integer([:positive]), 250)}.77.#{:rand.uniform(250)}"

  defp row_count(ip) do
    ProxyIpAddress
    |> Ash.Query.filter(ip_address == ^ip)
    |> Ash.count!(authorize?: false)
  end

  # The test database carries a tenant the schema migrations created outside
  # any sandbox, so "exactly one tenant" has to be made, inside this test's
  # transaction, rather than assumed.
  defp only_tenant!(tenant) do
    keep = Ecto.UUID.dump!(tenant.id)

    AlterneraProxy.Repo.delete_all(from(t in "tenants", where: t.id != ^keep))
    1 = Ash.count!(Tenant, authorize?: false)
    :ok
  end

  defp go_free do
    Licensing.put_test_override(:pro, false)
    Licensing.put_test_override(:pro_edition, false)
  end

  describe "licensed installation" do
    test "a tenant admin member cannot claim an address", ctx do
      ip = unique_ip()

      assert {:error, %Ash.Error.Forbidden{}} = claim(ctx.admin, ctx.proxy_user, ctx.tenant, ip)
      assert row_count(ip) == 0
    end

    test "a test admin member cannot claim an address", ctx do
      tester = create_user(%{})
      create_membership(tester, ctx.tenant, "test_admin")
      ip = unique_ip()

      assert {:error, %Ash.Error.Forbidden{}} = claim(tester, ctx.proxy_user, ctx.tenant, ip)
      assert row_count(ip) == 0
    end

    test "a licensed super admin can claim an address", ctx do
      super_admin = create_user(%{is_super_admin: true})
      ip = unique_ip()

      assert {:ok, %ProxyIpAddress{ip_address: ^ip}} =
               claim(super_admin, ctx.proxy_user, ctx.tenant, ip)
    end

    test "the system actor can claim an address", ctx do
      ip = unique_ip()
      actor = AlterneraProxy.SystemActor.new()

      assert {:ok, %ProxyIpAddress{ip_address: ^ip}} =
               claim(actor, ctx.proxy_user, ctx.tenant, ip)
    end

    test "a tenant admin can still toggle and release an address", ctx do
      row = create_proxy_ip(ctx.proxy_user, ctx.tenant, unique_ip())

      assert {:ok, %ProxyIpAddress{active: false}} =
               ProxyIpAddress.update(row, %{active: false},
                 actor: ctx.admin,
                 tenant: ctx.tenant.id
               )

      assert :ok = ProxyIpAddress.destroy(row, actor: ctx.admin, tenant: ctx.tenant.id)
    end
  end

  describe "free installation" do
    setup do
      go_free()
      :ok
    end

    test "a tenant admin member can claim an address while there is a single tenant", ctx do
      only_tenant!(ctx.tenant)
      ip = unique_ip()

      assert {:ok, %ProxyIpAddress{ip_address: ^ip}} =
               claim(ctx.admin, ctx.proxy_user, ctx.tenant, ip)
    end

    test "a tenant admin member cannot claim an address once a second tenant exists", ctx do
      only_tenant!(ctx.tenant)
      _other = create_tenant(%{})
      ip = unique_ip()

      assert {:error, %Ash.Error.Forbidden{}} = claim(ctx.admin, ctx.proxy_user, ctx.tenant, ip)
      assert row_count(ip) == 0
    end
  end
end
