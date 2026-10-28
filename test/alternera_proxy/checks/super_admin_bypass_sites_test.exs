defmodule AlterneraProxy.Checks.SuperAdminBypassSitesTest do
  @moduledoc """
  Four resources bypassed their `is_super_admin` flag directly
  (`actor_attribute_equals(:is_super_admin, true)`) instead of going through
  the licensed check (`AlterneraProxy.Policies.SuperAdminCheck`): an
  unlicensed installation honoured the flag anyway. All four now use
  `bypass {AlterneraProxy.Policies.SuperAdminCheck, []}`, matching every
  other super-admin bypass in the codebase. This pins each site directly: no
  bypass without the licence, the bypass returns once licensed.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  import AlterneraProxy.TestHelpers, only: [create_user: 1, create_tenant: 1]

  alias AlterneraProxy.Licensing
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.Proxy.PassthroughStats
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestExecution

  setup do
    tenant = create_tenant(%{})
    admin = create_user(%{is_super_admin: true})
    %{tenant: tenant, admin: admin}
  end

  defp create_exchange!(tenant) do
    HttpExchange
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        method: "GET",
        url: "https://example.com/",
        status_code: 200,
        requested_at: DateTime.utc_now()
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp create_stats!(tenant) do
    now = DateTime.utc_now()

    PassthroughStats
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        host: "example.com",
        period_start: now,
        period_end: DateTime.add(now, 60, :second),
        stats_type: :https_passthrough
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp create_test!(tenant) do
    TestResource
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        name: "t-#{System.unique_integer([:positive])}",
        type: :mock,
        status_code: 200
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  defp create_execution!(tenant, test) do
    TestExecution
    |> Ash.Changeset.for_create(
      :create,
      %{
        tenant_id: tenant.id,
        test_id: test.id,
        execution_type: :mock,
        match_type: :header,
        execution_result: :success
      },
      tenant: tenant.id
    )
    |> Ash.create!(authorize?: false)
  end

  # Partitioned tables require a bounded time filter (see
  # AlterneraProxy.Proxy.Errors.TimeRangeRequired) — a wide-open window is
  # fine here, this is only working around the partition-pruning
  # requirement, not testing it.
  defp recent(query, field) do
    Ash.Query.filter(query, ^Ash.Expr.ref(field) >= ^DateTime.add(DateTime.utc_now(), -1, :hour))
  end

  # Each read is scoped to a tenant the admin holds NO membership in, so the
  # read succeeding at all proves the bypass fired, not the ordinary
  # any-member read policy.
  describe "an unlicensed super admin gets no bypass" do
    setup do
      Licensing.put_test_override(:features, %{super_admin_bypass: false})
      :ok
    end

    test "HttpExchange read", %{tenant: tenant, admin: admin} do
      create_exchange!(tenant)

      assert {:ok, []} =
               HttpExchange
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:requested_at)
               |> Ash.read(actor: admin, tenant: tenant.id)
    end

    test "PassthroughStats read", %{tenant: tenant, admin: admin} do
      create_stats!(tenant)

      assert {:ok, []} =
               PassthroughStats
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:inserted_at)
               |> Ash.read(actor: admin, tenant: tenant.id)
    end

    test "Testing.Test read", %{tenant: tenant, admin: admin} do
      create_test!(tenant)

      assert {:ok, []} =
               TestResource
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> Ash.read(actor: admin, tenant: tenant.id)
    end

    test "TestExecution read", %{tenant: tenant, admin: admin} do
      test = create_test!(tenant)
      create_execution!(tenant, test)

      assert {:ok, []} =
               TestExecution
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:inserted_at)
               |> Ash.read(actor: admin, tenant: tenant.id)
    end
  end

  describe "a licensed super admin still gets the bypass" do
    setup do
      Licensing.put_test_override(:features, %{super_admin_bypass: true})
      :ok
    end

    test "HttpExchange read", %{tenant: tenant, admin: admin} do
      exchange = create_exchange!(tenant)

      assert {:ok, [read]} =
               HttpExchange
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:requested_at)
               |> Ash.read(actor: admin, tenant: tenant.id)

      assert read.id == exchange.id
    end

    test "PassthroughStats read", %{tenant: tenant, admin: admin} do
      stats = create_stats!(tenant)

      assert {:ok, [read]} =
               PassthroughStats
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:inserted_at)
               |> Ash.read(actor: admin, tenant: tenant.id)

      assert read.id == stats.id
    end

    test "Testing.Test read", %{tenant: tenant, admin: admin} do
      test = create_test!(tenant)

      assert {:ok, [read]} =
               TestResource
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> Ash.read(actor: admin, tenant: tenant.id)

      assert read.id == test.id
    end

    test "TestExecution read", %{tenant: tenant, admin: admin} do
      test = create_test!(tenant)
      execution = create_execution!(tenant, test)

      assert {:ok, [read]} =
               TestExecution
               |> Ash.Query.filter(tenant_id == ^tenant.id)
               |> recent(:inserted_at)
               |> Ash.read(actor: admin, tenant: tenant.id)

      assert read.id == execution.id
    end
  end
end
