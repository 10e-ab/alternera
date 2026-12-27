defmodule Alternera.Policies.KeyRoleFloorWritesTest do
  @moduledoc """
  An API key acts with the lower of its own role and its owner's
  membership. On resources whose write policy reads
  `authorize_if ApiKeyRole` and then the owner's membership, a log_viewer
  key of a tenant admin failed the first and passed the second: the key's
  role was no floor. Each write policy now starts with
  `forbid_if ApiKeyInsufficientRole`.

  The checks run without queries (`run_queries?: false`) on records that
  are not stored: the floor is a simple check and decides alone, while a
  membership expression is left undecided (and counted as allowed), which
  is what the write policy answered for such a key before the floor.
  """
  use Alternera.DataCase, async: true

  import Alternera.TestHelpers

  alias Alternera.Accounts.ProxyIpAddress
  alias Alternera.Pipelines.ApiDefinition
  alias Alternera.Pipelines.ApiExample
  alias Alternera.Pipelines.Convention
  alias Alternera.Pipelines.Recipe
  alias Alternera.Pipelines.Schema
  alias Alternera.Pipelines.StoreConfig
  alias Alternera.Testing.AuthProfile
  alias Alternera.Testing.SavedRequest

  @developer_writes [
    ApiDefinition,
    ApiExample,
    SavedRequest,
    Convention,
    Recipe,
    Schema,
    StoreConfig
  ]

  @tenant_admin_writes [AuthProfile]

  setup do
    tenant = create_tenant(%{})
    admin = create_user(%{})
    create_membership(admin, tenant, "tenant_admin")
    %{tenant: tenant, admin: admin}
  end

  defp may?(resource, action, actor, tenant) do
    record = struct(resource, id: Ecto.UUID.generate(), tenant_id: tenant.id)
    Ash.can?({record, action}, actor, tenant: tenant.id, run_queries?: false)
  end

  test "a log_viewer key of a tenant admin does not update or destroy", ctx do
    for resource <- @developer_writes ++ @tenant_admin_writes ++ [ProxyIpAddress],
        action <- [:update, :destroy] do
      assert may?(resource, action, with_api_key(ctx.admin, :tenant_admin), ctx.tenant),
             "#{inspect(resource)} #{action}: a tenant_admin key may"

      refute may?(resource, action, with_api_key(ctx.admin, :log_viewer), ctx.tenant),
             "#{inspect(resource)} #{action}: a log_viewer key may not"
    end
  end

  test "a developer key of a tenant admin does not write tenant-admin resources", ctx do
    for resource <- @tenant_admin_writes ++ [ProxyIpAddress] do
      refute may?(resource, :update, with_api_key(ctx.admin, :developer), ctx.tenant),
             "#{inspect(resource)}: a developer key may not update"
    end
  end

  test "a developer key of a tenant admin writes what a developer writes", ctx do
    for resource <- @developer_writes do
      assert may?(resource, :update, with_api_key(ctx.admin, :developer), ctx.tenant),
             "#{inspect(resource)}: a developer key may update"
    end
  end
end
