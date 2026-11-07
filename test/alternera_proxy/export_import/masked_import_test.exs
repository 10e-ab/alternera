defmodule AlterneraProxy.ExportImport.MaskedImportTest do
  @moduledoc """
  Importing a file `AlterneraProxy.ExportImport.Exporter` marked
  `"masked" => true`: its mask tokens mean "keep the stored value" for EVERY
  importer, permitted or not, because the file itself never held the
  values — never a literal to write back. A file without that mark is
  imported exactly as before.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.{Archive, Exporter, Importer}
  alias AlterneraProxy.MaskingFixtures
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource
  alias AlterneraProxy.Testing.TestMasking

  @mask DataMasker.mask_value()
  @bearer "Bearer abc123"
  @card ~s("card": "4111")

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    admin = create_user(%{current_tenant_id: tenant.id})
    member = MaskingFixtures.member(tenant, "test_admin")
    %{tenant: tenant, admin: admin, member: member}
  end

  defp create_test_resource(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Test #{System.unique_integer([:positive])}",
      type: :mock,
      status_code: 200
    }

    TestResource
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  defp masked_yaml(test_record, scope) do
    test_record
    |> TestMasking.mask(scope)
    |> Exporter.export_test(scope: scope)
    |> Exporter.to_yaml()
  end

  describe "creating a new test from a masked document" do
    test "is refused, naming the test, and counted as failed", %{tenant: tenant, member: member} do
      test_record =
        create_test_resource(tenant, member, %{
          request_headers: %{"authorization" => @bearer},
          name: "Login Mock"
        })

      yaml = masked_yaml(test_record, tenant.id)

      # Import into a DIFFERENT (empty) tenant, so there is no existing test
      # of that name/id to restore the header's stored value from.
      other_tenant = create_tenant()

      assert {:ok, results} = Importer.apply_import(yaml, other_tenant.id, :create_only)
      assert results.tests.created == 0
      assert results.tests.failed == 1

      assert {:ok, []} = Ash.read(TestResource, authorize?: false, tenant: other_tenant.id)
    end

    test "is refused for a PERMITTED importer too — the file never held the value", %{
      tenant: tenant,
      member: member
    } do
      test_record =
        create_test_resource(tenant, member, %{
          request_headers: %{"authorization" => @bearer},
          name: "Login Mock"
        })

      yaml = masked_yaml(test_record, tenant.id)
      other_tenant = create_tenant()
      other_admin = create_user(%{current_tenant_id: other_tenant.id})

      assert {:ok, results} =
               Importer.apply_import(yaml, other_tenant.id, :create_only, actor: other_admin)

      assert results.tests.created == 0
      assert results.tests.failed == 1
    end

    test "the preview reports it before anything is applied", %{tenant: tenant, member: member} do
      test_record =
        create_test_resource(tenant, member, %{request_headers: %{"authorization" => @bearer}})

      yaml = masked_yaml(test_record, tenant.id)
      other_tenant = create_tenant()

      assert {:ok, preview} = Importer.validate(yaml, other_tenant.id, mode: :create_only)
      assert preview.valid == false
      assert Enum.any?(preview.errors, &(&1 =~ "no existing test"))
    end

    test "a masked document with nothing actually masked creates normally", %{tenant: _tenant} do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Plain Masked Doc",
          "type" => "mock",
          "masked" => true,
          "mask_token" => @mask,
          "response" => %{"status_code" => 200}
        })

      other_tenant = create_tenant()
      assert {:ok, results} = Importer.apply_import(yaml, other_tenant.id, :create_only)
      assert results.tests.created == 1
      assert results.tests.failed == 0
    end
  end

  describe "updating an existing test from a masked document" do
    test "a mask token restores the stored value rather than being written literally", %{
      tenant: tenant,
      member: member
    } do
      existing =
        create_test_resource(tenant, member, %{
          request_headers: %{"authorization" => @bearer},
          name: "Update Me"
        })

      yaml = masked_yaml(existing, tenant.id)

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :update_existing)
      # The token keeps the stored value, so the test is written unchanged.
      assert results.tests.unchanged == 1
      assert results.tests.failed == 0

      reloaded = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert reloaded.request_headers["authorization"] == @bearer
    end

    test "an unmasked field edited in the file lands, the masked one stays untouched (round trip)",
         %{tenant: tenant, member: member} do
      existing =
        create_test_resource(tenant, member, %{
          request_headers: %{"authorization" => @bearer},
          response_text_body: ~s({#{@card}}),
          name: "Round Trip Me"
        })

      yaml = masked_yaml(existing, tenant.id)
      edited_yaml = String.replace(yaml, "Round Trip Me", "Round Trip Me Renamed")

      assert {:ok, results} = Importer.apply_import(edited_yaml, tenant.id, :update_existing)
      assert results.tests.updated == 1
      assert results.tests.failed == 0

      reloaded = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert reloaded.name == "Round Trip Me Renamed"
      assert reloaded.request_headers["authorization"] == @bearer
      assert reloaded.response_text_body == ~s({#{@card}})
    end

    test "a masked body edited around its masked span is refused, not applied", %{
      tenant: tenant,
      member: member
    } do
      existing =
        create_test_resource(tenant, member, %{
          response_text_body: ~s({#{@card}}),
          name: "Body Edit Me"
        })

      yaml = masked_yaml(existing, tenant.id)
      tampered = String.replace(yaml, @mask, @mask <> "-tampered")

      assert {:ok, results} = Importer.apply_import(tampered, tenant.id, :update_existing)
      assert results.tests.updated == 0
      assert results.tests.failed == 1

      reloaded = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert reloaded.response_text_body == ~s({#{@card}})
    end

    test "a permitted importer applying a masked file does not write the token literally", %{
      tenant: tenant,
      member: member,
      admin: admin
    } do
      existing =
        create_test_resource(tenant, member, %{
          request_headers: %{"authorization" => @bearer},
          name: "Permitted Import Target"
        })

      yaml = masked_yaml(existing, tenant.id)

      assert {:ok, results} =
               Importer.apply_import(yaml, tenant.id, :update_existing, actor: admin)

      assert results.tests.unchanged == 1
      assert results.tests.failed == 0

      reloaded = Ash.get!(TestResource, existing.id, authorize?: false, tenant: tenant.id)
      assert reloaded.request_headers["authorization"] == @bearer
    end
  end

  describe "a file not marked masked" do
    test "a permitted importer's literal mask-token-shaped value is stored literally", %{
      tenant: tenant,
      admin: admin
    } do
      yaml =
        Exporter.to_yaml(%{
          "format_version" => 1,
          "resource_type" => "test",
          "name" => "Literal Token Test",
          "type" => "mock",
          "request" => %{"headers" => %{"authorization" => @mask}},
          "response" => %{"status_code" => 200}
        })

      assert {:ok, results} = Importer.apply_import(yaml, tenant.id, :create_only, actor: admin)
      assert results.tests.created == 1

      [created] = Ash.read!(TestResource, authorize?: false, tenant: tenant.id)
      assert created.request_headers["authorization"] == @mask
    end
  end

  describe "an archive with several tests, one refused" do
    test "the refused test does not stop the rest of the import", %{
      tenant: tenant,
      member: member
    } do
      creatable =
        create_test_resource(tenant, member, %{name: "Creatable", response_text_body: "plain"})

      masked_no_match =
        create_test_resource(tenant, member, %{
          name: "No Stored Value",
          request_headers: %{"authorization" => @bearer}
        })

      {:ok, zip} =
        Archive.create_archive([creatable, masked_no_match], [], tenant, scope: tenant.id)

      other_tenant = create_tenant()
      assert {:ok, results} = Importer.apply_import(zip, other_tenant.id, :create_only)
      assert results.tests.created == 1
      assert results.tests.failed == 1

      names =
        TestResource
        |> Ash.read!(authorize?: false, tenant: other_tenant.id)
        |> Enum.map(& &1.name)

      assert names == ["Creatable"]
    end
  end
end
