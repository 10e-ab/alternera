defmodule AlterneraProxy.Mcp.VersionToolsMaskingTest do
  @moduledoc """
  `Mcp.VersionTools`' `export_test` and `export_all` mask a test for an actor
  who may not see this tenant's recorded data unmasked
  (`AlterneraProxy.MaskingAccess`), the same way the browser/API export
  controllers do.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.Mcp.VersionTools
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.TestHelpers
  alias AlterneraProxy.Testing.Test, as: TestResource

  @mask DataMasker.mask_value()
  @bearer "Bearer abc123"

  setup do
    tenant = TestHelpers.create_tenant(%{mask_headers: ["authorization"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    test_record =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "MCP Exported Test",
          type: :mock,
          status_code: 200,
          request_headers: %{"authorization" => @bearer}
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)

    %{tenant: tenant, test_record: test_record}
  end

  defp run(action, args, tenant, actor) do
    VersionTools
    |> Ash.ActionInput.for_action(action, args, actor: actor, tenant: tenant.id)
    |> Ash.run_action()
  end

  test "export_test masks a non-permitted actor's export", %{
    tenant: tenant,
    test_record: test_record
  } do
    actor = TestHelpers.member_with_key(tenant, :test_admin)

    assert {:ok, %{yaml: yaml}} =
             run(:export_test, %{test_id: test_record.id}, tenant, actor)

    refute yaml =~ @bearer
    assert yaml =~ @mask
    assert yaml =~ "masked: true"
  end

  test "export_test leaves a tenant_admin's export unchanged", %{
    tenant: tenant,
    test_record: test_record
  } do
    actor = TestHelpers.member_with_key(tenant, :tenant_admin)

    assert {:ok, %{yaml: yaml}} =
             run(:export_test, %{test_id: test_record.id}, tenant, actor)

    assert yaml =~ @bearer
    refute yaml =~ "masked: true"
  end

  test "export_all masks tests for a non-permitted actor", %{tenant: tenant} do
    actor = TestHelpers.member_with_key(tenant, :test_admin)

    assert {:ok, %{data: encoded}} = run(:export_all, %{}, tenant, actor)
    {:ok, zip} = Base.decode64(encoded)
    {:ok, contents} = Archive.extract_archive(zip)

    assert contents.meta["masked"] == true
    [exported] = contents.tests
    assert exported["request"]["headers"]["authorization"] == @mask
  end
end
