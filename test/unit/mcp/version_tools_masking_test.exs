defmodule Alternera.Mcp.VersionToolsMaskingTest do
  @moduledoc """
  `Mcp.VersionTools`' `export_test` and `export_all` mask a test for an actor
  who may not see this tenant's recorded data unmasked
  (`Alternera.MaskingAccess`), the same way the browser/API export
  controllers do.
  """

  use Alternera.DataCase, async: true

  alias Alternera.DataMasker
  alias Alternera.ExportImport.Archive
  alias Alternera.Mcp.VersionTools
  alias Alternera.SettingsCache
  alias Alternera.TestHelpers
  alias Alternera.Testing.Test, as: TestResource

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

  # A test's version records hold what it stored; the version history in
  # the browser masks them, and these tools returned them as stored.
  describe "list_test_versions and compare_versions" do
    setup %{tenant: tenant, test_record: test_record} do
      test_record
      |> Ash.Changeset.for_update(:update, %{
        request_headers: %{"authorization" => "Bearer second-secret"}
      })
      |> Ash.update!(authorize?: false, tenant: tenant.id)

      :ok
    end

    defp versions(tenant, test_record, actor) do
      assert {:ok, %{versions: versions}} =
               run(:list_test_versions, %{test_id: test_record.id}, tenant, actor)

      versions
    end

    test "are masked for an actor who reads masked", %{tenant: tenant, test_record: record} do
      actor = TestHelpers.member_with_key(tenant, :log_viewer)
      [newer, older] = versions(tenant, record, actor)

      refute inspect(newer) =~ "second-secret"
      refute inspect(older) =~ @bearer

      assert {:ok, %{changed: changed}} =
               run(
                 :compare_versions,
                 %{version_a_id: older.id, version_b_id: newer.id, resource_type: "test"},
                 tenant,
                 actor
               )

      refute inspect(changed) =~ "second-secret"
      refute inspect(changed) =~ @bearer
    end

    test "are as stored for a tenant admin", %{tenant: tenant, test_record: record} do
      actor = TestHelpers.member_with_key(tenant, :tenant_admin)
      assert inspect(versions(tenant, record, actor)) =~ "second-secret"
    end
  end
end
