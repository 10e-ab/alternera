defmodule AlterneraProxy.ExportImport.MaskedArchiveTest do
  @moduledoc """
  `Archive.create_archive/4`'s `scope` option: a masked archive marks
  `meta.yaml`, masks every test (headers, query params, bodies — including
  the `bodies/` sidecar), and leaves pipelines and tenant settings
  unchanged, since neither holds recorded values. An unmasked archive
  (`scope: :unmasked`, the default) is unaffected.
  """

  # async: false — writes the tenant's settings into SettingsCache, which is global state.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.Archive
  alias AlterneraProxy.Pipelines.Pipeline
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource

  @mask DataMasker.mask_value()
  @bearer "Bearer abc123"
  @card "4111-5555-6666"

  setup do
    tenant =
      create_tenant(%{
        mask_headers: ["authorization"],
        mask_body_patterns: [~s("card":\\s*"[^"]*")]
      })

    SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    user = create_user(%{current_tenant_id: tenant.id})
    %{tenant: tenant, user: user}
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

  defp create_pipeline_resource(tenant, user, attrs) do
    defaults = %{
      tenant_id: tenant.id,
      name: "Pipeline #{System.unique_integer([:positive])}",
      host_pattern: "example.com",
      priority: 100,
      enabled: true
    }

    Pipeline
    |> Ash.Changeset.for_create(:create, Map.merge(defaults, attrs),
      tenant: tenant.id,
      actor: user
    )
    |> Ash.create!(tenant: tenant.id)
  end

  test "scope: :unmasked is identical to the default (other than the export timestamp)", %{
    tenant: tenant,
    user: user
  } do
    test_record =
      create_test_resource(tenant, user, %{
        request_headers: %{"authorization" => @bearer},
        response_text_body: ~s({"card": "#{@card}"})
      })

    {:ok, plain} = Archive.create_archive([test_record], [], tenant)
    {:ok, explicit} = Archive.create_archive([test_record], [], tenant, scope: :unmasked)

    {:ok, plain_contents} = Archive.extract_archive(plain)
    {:ok, explicit_contents} = Archive.extract_archive(explicit)

    assert Map.delete(plain_contents.meta, "exported_at") ==
             Map.delete(explicit_contents.meta, "exported_at")

    assert plain_contents.tests == explicit_contents.tests
    assert plain_contents.settings == explicit_contents.settings
  end

  test "a masked archive marks meta.yaml", %{tenant: tenant} do
    {:ok, zip} = Archive.create_archive([], [], tenant, scope: tenant.id)
    {:ok, contents} = Archive.extract_archive(zip)

    assert contents.meta["masked"] == true
    assert contents.meta["mask_token"] == @mask
  end

  test "an unmasked archive carries no masked field", %{tenant: tenant} do
    {:ok, zip} = Archive.create_archive([], [], tenant)
    {:ok, contents} = Archive.extract_archive(zip)

    refute Map.has_key?(contents.meta, "masked")
    refute Map.has_key?(contents.meta, "mask_token")
  end

  test "a masked archive masks a test's headers, query params and body", %{
    tenant: tenant,
    user: user
  } do
    test_record =
      create_test_resource(tenant, user, %{
        request_headers: %{"authorization" => @bearer},
        response_text_body: ~s({"card": "#{@card}"})
      })

    {:ok, zip} = Archive.create_archive([test_record], [], tenant, scope: tenant.id)
    {:ok, contents} = Archive.extract_archive(zip)

    [exported] = contents.tests
    assert exported["masked"] == true
    assert exported["mask_token"] == @mask
    assert exported["request"]["headers"]["authorization"] == @mask
    refute exported["response"]["body"] =~ @card
    assert exported["response"]["body"] =~ @mask
  end

  test "a masked archive leaves pipelines and settings alone", %{tenant: tenant, user: user} do
    pipeline =
      create_pipeline_resource(tenant, user, %{conditions: [%{"type" => "path", "value" => "/x"}]})

    {:ok, unmasked_zip} = Archive.create_archive([], [pipeline], tenant)
    {:ok, masked_zip} = Archive.create_archive([], [pipeline], tenant, scope: tenant.id)

    {:ok, unmasked_contents} = Archive.extract_archive(unmasked_zip)
    {:ok, masked_contents} = Archive.extract_archive(masked_zip)

    assert unmasked_contents.pipelines == masked_contents.pipelines
    assert unmasked_contents.settings == masked_contents.settings
  end

  describe "the bodies/ sidecar" do
    setup %{tenant: tenant, user: user} do
      rows = Enum.map_join(1..8_000, ",", fn i -> ~s({"id":#{i}}) end)
      body = ~s({"card": "#{@card}", "value":[) <> rows <> "]}"
      assert byte_size(body) > BodyStorage.inline_threshold()

      test_record =
        create_test_resource(tenant, user, %{
          response_text_body: body,
          response_content_type: "application/json"
        })

      assert test_record.response_storage_type == :file
      %{test_record: test_record}
    end

    test "a file-stored body over the threshold is masked in its sidecar file", %{
      tenant: tenant,
      test_record: test_record
    } do
      {:ok, zip} = Archive.create_archive([test_record], [], tenant, scope: tenant.id)
      {:ok, contents} = Archive.extract_archive(zip)

      [exported] = contents.tests
      assert %{"body_ref" => "sha256:" <> hash} = exported["response"]["body"]
      sidecar = Map.fetch!(contents.bodies, hash)
      refute sidecar =~ @card
      assert sidecar =~ @mask
    end

    test "a permitted actor's sidecar file is the stored bytes, unmasked", %{
      tenant: tenant,
      test_record: test_record
    } do
      {:ok, zip} = Archive.create_archive([test_record], [], tenant)
      {:ok, contents} = Archive.extract_archive(zip)

      [exported] = contents.tests
      assert %{"body_ref" => "sha256:" <> hash} = exported["response"]["body"]
      sidecar = Map.fetch!(contents.bodies, hash)
      assert sidecar =~ @card
    end
  end

  describe "an undecompressable file-stored body" do
    setup %{tenant: tenant, user: user} do
      test_record =
        create_test_resource(tenant, user, %{
          response_text_body: String.duplicate("a", BodyStorage.inline_threshold() + 1),
          response_content_type: "application/json",
          response_headers: %{"content-encoding" => "gzip"}
        })

      File.write!(test_record.response_body_file_path, "not actually gzip")
      %{test_record: test_record}
    end

    test "is left out of the archive rather than leaked compressed", %{
      tenant: tenant,
      test_record: test_record
    } do
      {:ok, zip} = Archive.create_archive([test_record], [], tenant, scope: tenant.id)
      {:ok, contents} = Archive.extract_archive(zip)

      [exported] = contents.tests
      assert %{"body_ref" => "sha256:" <> hash} = exported["response"]["body"]
      refute Map.has_key?(contents.bodies, hash)
    end
  end
end
