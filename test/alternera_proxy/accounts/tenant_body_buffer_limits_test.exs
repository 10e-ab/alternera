defmodule AlterneraProxy.Accounts.TenantBodyBufferLimitsTest do
  @moduledoc """
  The two per-tenant body buffer sizes have a maximum: a tenant admin
  cannot make the proxy hold an arbitrary amount per request in memory.
  A value stored before the maximum existed is bounded on read.
  """
  use AlterneraProxy.DataCase, async: true

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Repo
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  @inspect_max 2_097_152
  @match_max 1_048_576

  setup do
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Body Limits #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    {:ok, tenant: tenant}
  end

  defp save(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_protocol, attrs)
    |> Ash.update(authorize?: false)
  end

  defp field_error?(error, field) do
    Enum.any?(error.errors, fn e -> Map.get(e, :field) == field end)
  end

  describe "body_inspect_max_bytes" do
    test "above the maximum is refused on that field", %{tenant: tenant} do
      assert {:error, error} = save(tenant, %{body_inspect_max_bytes: @inspect_max + 1})
      assert field_error?(error, :body_inspect_max_bytes)
    end

    test "exactly the maximum is accepted", %{tenant: tenant} do
      assert {:ok, t} = save(tenant, %{body_inspect_max_bytes: @inspect_max})
      assert t.body_inspect_max_bytes == @inspect_max
    end

    test "a stored value above the maximum reads back clamped", %{tenant: tenant} do
      Repo.query!("UPDATE tenants SET body_inspect_max_bytes = $1 WHERE id = $2", [
        50_000_000,
        Ecto.UUID.dump!(tenant.id)
      ])

      reload_cache(tenant)
      assert Settings.get_body_inspect_max_bytes(tenant.id) == @inspect_max
    end
  end

  describe "body_match_max_bytes" do
    test "above the maximum is refused on that field", %{tenant: tenant} do
      assert {:error, error} = save(tenant, %{body_match_max_bytes: @match_max + 1})
      assert field_error?(error, :body_match_max_bytes)
    end

    test "exactly the maximum is accepted", %{tenant: tenant} do
      assert {:ok, t} = save(tenant, %{body_match_max_bytes: @match_max})
      assert t.body_match_max_bytes == @match_max
    end

    test "a stored value above the maximum reads back clamped", %{tenant: tenant} do
      Repo.query!("UPDATE tenants SET body_match_max_bytes = $1 WHERE id = $2", [
        50_000_000,
        Ecto.UUID.dump!(tenant.id)
      ])

      reload_cache(tenant)
      assert Settings.get_body_match_max_bytes(tenant.id) == @match_max
    end
  end

  defp reload_cache(tenant) do
    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)
    fresh = Ash.get!(Tenant, tenant.id, authorize?: false)
    SettingsCache.update_tenant_settings_sync(tenant.id, fresh)
  end
end
