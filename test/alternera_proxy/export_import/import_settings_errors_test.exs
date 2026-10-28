defmodule AlterneraProxy.ExportImport.ImportSettingsErrorsTest do
  @moduledoc """
  A settings group the tenant actions refused was logged, dropped and still
  counted as an updated settings block. The results now count the groups that
  landed and the ones that failed, with the refusal spelled out per group.
  """
  use AlterneraProxy.DataCase, async: true

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.Accounts.Tenant
  alias AlterneraProxy.ExportImport.{Exporter, Importer}

  test "a refused group is reported and the others still apply" do
    tenant = create_tenant()

    yaml =
      Exporter.to_yaml(%{
        "format_version" => 1,
        "resource_type" => "tenant_settings",
        "recording" => %{"recording_mode" => "record_selected"},
        "connection_quota" => %{"max_concurrent_connections" => 0}
      })

    assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)

    assert results.settings.updated == 1
    assert results.settings.failed == 1
    assert [error] = results.settings.errors
    assert error =~ "connection quota:"
    assert error =~ "max_concurrent_connections"

    reloaded = Ash.get!(Tenant, tenant.id, authorize?: false)
    assert reloaded.recording_mode == :record_selected
    assert reloaded.max_concurrent_connections == tenant.max_concurrent_connections
  end
end
