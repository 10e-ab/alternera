defmodule AlterneraProxyWeb.ExportMaskingTest do
  @moduledoc """
  Every browser export path (single test, tests-only archive, full archive)
  masks its tests for an actor who may not see this tenant's recorded data
  unmasked (`AlterneraProxy.MaskingAccess`); a permitted actor (a tenant admin)
  sees the same export as before.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxyWeb.ConnCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.{Archive, Exporter}
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestMasking

  @mask DataMasker.mask_value()
  @bearer "Bearer abc123"

  setup %{conn: conn} do
    tenant = create_tenant(%{mask_headers: ["authorization"]})
    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)

    admin = create_user(%{current_tenant_id: tenant.id})
    member = MaskingFixtures.member(tenant, "test_admin")

    test_record =
      TestResource
      |> Ash.Changeset.for_create(
        :create,
        %{
          tenant_id: tenant.id,
          name: "Exported Test",
          type: :mock,
          status_code: 200,
          request_headers: %{"authorization" => @bearer}
        },
        tenant: tenant.id,
        authorize?: false
      )
      |> Ash.create!(tenant: tenant.id)

    %{conn: conn, tenant: tenant, admin: admin, member: member, test_record: test_record}
  end

  describe "GET /export/tests/:id" do
    test "masks a non-permitted actor's export", %{conn: conn, member: member, test_record: test} do
      conn = conn |> log_in_user(member) |> get("/export/tests/#{test.id}")
      yaml = response(conn, 200)

      refute yaml =~ @bearer
      assert yaml =~ @mask
      assert yaml =~ "masked: true"
    end

    test "leaves a permitted actor's export unchanged", %{
      conn: conn,
      admin: admin,
      test_record: test
    } do
      conn = conn |> log_in_user(admin) |> get("/export/tests/#{test.id}")
      yaml = response(conn, 200)

      assert yaml =~ @bearer
      refute yaml =~ "masked: true"
    end
  end

  describe "GET /export/tests" do
    test "masks a non-permitted actor's archive", %{conn: conn, member: member} do
      conn = conn |> log_in_user(member) |> get("/export/tests")
      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      assert contents.meta["masked"] == true
      [exported] = contents.tests
      refute exported["request"]["headers"]["authorization"] == @bearer
      assert exported["request"]["headers"]["authorization"] == @mask
    end

    test "leaves a permitted actor's archive unchanged", %{conn: conn, admin: admin} do
      conn = conn |> log_in_user(admin) |> get("/export/tests")
      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      refute Map.has_key?(contents.meta, "masked")
      [exported] = contents.tests
      assert exported["request"]["headers"]["authorization"] == @bearer
    end
  end

  describe "GET /export/all" do
    test "masks tests but leaves pipelines/settings alone for a non-permitted actor", %{
      conn: conn,
      member: member
    } do
      conn = conn |> log_in_user(member) |> get("/export/all")
      {:ok, contents} = Archive.extract_archive(response(conn, 200))

      assert contents.meta["masked"] == true
      [exported] = contents.tests
      assert exported["request"]["headers"]["authorization"] == @mask
      assert contents.settings["resource_type"] == "tenant_settings"
    end
  end

  test "a masked export round-trips through Exporter.export_test/2 the same way", %{
    tenant: tenant,
    test_record: test
  } do
    masked_test = TestMasking.mask(test, tenant.id)
    direct = masked_test |> Exporter.export_test(scope: tenant.id) |> Exporter.to_yaml()

    assert direct =~ @mask
    assert direct =~ "masked: true"
  end
end
