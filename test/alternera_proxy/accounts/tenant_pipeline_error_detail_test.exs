defmodule AlterneraProxy.Accounts.TenantPipelineErrorDetailTest do
  @moduledoc """
  `pipeline_error_detail`: what the answer to an unanswered pipeline
  failure tells the client (`Pipelines.ErrorAnswer`). `:none` by default,
  `:none`, `:pipeline` or `:full`, versioned like any tenant setting.
  """
  use AlterneraProxy.DataCase, async: true

  require Ash.Query

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.Settings
  alias AlterneraProxy.SettingsCache

  setup do
    {:ok, tenant} =
      Tenant
      |> Ash.Changeset.for_create(:create, %{
        name: "Error Detail #{System.unique_integer([:positive])}"
      })
      |> Ash.create(authorize?: false)

    {:ok, tenant: tenant}
  end

  defp save(tenant, attrs) do
    tenant
    |> Ash.Changeset.for_update(:update_protocol, attrs)
    |> Ash.update(authorize?: false)
  end

  defp reload_cache(tenant) do
    :ok = SettingsCache.invalidate_tenant_sync(tenant.id)
    fresh = Ash.get!(Tenant, tenant.id, authorize?: false)
    SettingsCache.update_tenant_settings_sync(tenant.id, fresh)
  end

  test "defaults to none", %{tenant: tenant} do
    assert tenant.pipeline_error_detail == :none
    reload_cache(tenant)
    assert Settings.get_pipeline_error_detail(tenant.id) == :none
  end

  test "is set through update_protocol and read through Settings", %{tenant: tenant} do
    Enum.reduce([:pipeline, :full, :none], tenant, fn level, tenant ->
      assert {:ok, saved} = save(tenant, %{pipeline_error_detail: level})
      assert saved.pipeline_error_detail == level
      reload_cache(saved)
      assert Settings.get_pipeline_error_detail(saved.id) == level
      saved
    end)
  end

  test "a value it does not know is refused", %{tenant: tenant} do
    assert {:error, error} = save(tenant, %{pipeline_error_detail: :all})
    assert Enum.any?(error.errors, &(Map.get(&1, :field) == :pipeline_error_detail))
  end

  test "a change is in the tenant's version history", %{tenant: tenant} do
    assert {:ok, _} = save(tenant, %{pipeline_error_detail: :full})

    versions =
      Tenant.Version
      |> Ash.Query.filter(version_source_id == ^tenant.id)
      |> Ash.read!(authorize?: false)

    assert Enum.any?(versions, &(&1.changes["pipeline_error_detail"] == "full"))
  end

  test "an unknown tenant, and no tenant, read none" do
    assert Settings.get_pipeline_error_detail(nil) == :none
    assert Settings.get_pipeline_error_detail(Ecto.UUID.generate()) == :none
  end
end
