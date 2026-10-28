defmodule AlterneraProxy.Policies.SingleTenantInstallationTest do
  @moduledoc """
  `SingleTenantInstallation` counts the `tenants` table with
  `Repo.aggregate/2` rather than `Ash.count(Tenant)`, so that it does not
  depend on `Tenant` at compile time. The two counts are the same only while
  `Tenant` reads every row of that table: no base filter, no schema prefix,
  the same table. These tests fail when that stops being true, instead of
  the check quietly counting something else.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers, only: [create_tenant: 1]

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Repo
  alias AshPostgres.DataLayer.Info, as: DataLayerInfo

  test "Tenant reads every row of the tenants table" do
    assert Ash.Resource.Info.base_filter(Tenant) == nil
    assert DataLayerInfo.table(Tenant) == "tenants"
    assert DataLayerInfo.schema(Tenant) == nil
  end

  test "the table count is the resource count" do
    create_tenant(%{name: "STI one #{System.unique_integer([:positive])}"})
    create_tenant(%{name: "STI two #{System.unique_integer([:positive])}"})

    assert Repo.aggregate("tenants", :count) == Ash.count!(Tenant, authorize?: false)
  end
end
