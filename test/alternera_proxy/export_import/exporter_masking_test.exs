defmodule AlterneraProxy.ExportImport.ExporterMaskingTest do
  @moduledoc """
  A masked export of a test (`Exporter.export_test/2` with a non-`:unmasked`
  `scope`): the export is marked so an importer can tell it apart from one
  that really stored a literal mask token, and a file-stored body is masked
  the same way a body download is, since `AlterneraProxy.Testing.TestMasking`
  never touches disk.
  """

  # async: false — DataMasker reads the tenant's mask lists through the
  # application-wide SettingsCache, not a per-test instance.
  use AlterneraProxy.DataCase, async: false

  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.DataMasker
  alias AlterneraProxy.ExportImport.Exporter
  alias AlterneraProxy.SettingsCache
  alias AlterneraProxy.Testing.Test, as: TestResource

  @mask DataMasker.mask_value()
  @card "4111-5555-6666"

  setup do
    tenant = create_tenant(%{mask_body_patterns: [~s("card":\\s*"[^"]*")]})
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

  describe "marking" do
    test "an unmasked export carries no masked field, byte for byte", %{tenant: t, user: u} do
      test_record = create_test_resource(t, u, %{response_text_body: ~s({"card": "#{@card}"})})

      unmasked = Exporter.export_test(test_record)
      explicit = Exporter.export_test(test_record, scope: :unmasked)

      refute Map.has_key?(unmasked, "masked")
      refute Map.has_key?(unmasked, "mask_token")
      assert unmasked == explicit
    end

    test "a masked export is marked with the mask token", %{tenant: t, user: u} do
      test_record = create_test_resource(t, u, %{})

      result = Exporter.export_test(test_record, scope: t.id)

      assert result["masked"] == true
      assert result["mask_token"] == @mask
    end
  end

  describe "file-stored bodies" do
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
      %{test_record: test_record, body: body}
    end

    test "a permitted actor's export reads the stored file unmasked", %{
      test_record: test_record,
      body: body
    } do
      assert {:text, ^body} = Exporter.effective_body(test_record, :response, :unmasked)
    end

    test "a non-permitted actor's export masks the file content", %{
      tenant: tenant,
      test_record: test_record
    } do
      assert {:text, masked} = Exporter.effective_body(test_record, :response, tenant.id)
      refute masked =~ @card
      assert masked =~ @mask
    end

    test "export_test/2 inlines the masked file content", %{
      tenant: tenant,
      test_record: test_record
    } do
      result = Exporter.export_test(test_record, scope: tenant.id)
      refute result["response"]["body"] =~ @card
      assert result["response"]["body"] =~ @mask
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

      assert test_record.response_storage_type == :file

      # Corrupt the stored file in place so it looks gzip-encoded (per the
      # content-encoding header above) but does not actually decompress —
      # simulating a body the tenant enabled decompression for that cannot
      # be decompressed.
      File.write!(test_record.response_body_file_path, "not actually gzip")

      %{test_record: test_record}
    end

    test "is left out of the export rather than leaked compressed", %{
      tenant: tenant,
      test_record: test_record
    } do
      assert {:unavailable, "not actually gzip"} ==
               Exporter.effective_body(test_record, :response, tenant.id)
    end

    test "export_test/2 exports it as an unresolvable body_ref", %{
      tenant: tenant,
      test_record: test_record
    } do
      result = Exporter.export_test(test_record, scope: tenant.id)
      assert %{"body_ref" => "sha256:" <> _} = result["response"]["body"]
    end

    test "a permitted actor's export is unaffected (no patterns to apply)", %{
      test_record: test_record
    } do
      # Unmasked: the plain UTF-8-validity check, unchanged — "not actually
      # gzip" is valid UTF-8 text, so it is read as stored, uninterpreted.
      assert {:text, "not actually gzip"} ==
               Exporter.effective_body(test_record, :response, :unmasked)
    end
  end

  describe "binary bodies pass as stored" do
    test "an inline binary body is never masked", %{tenant: t, user: u} do
      test_record =
        create_test_resource(t, u, %{
          response_binary_body: <<0, 1, 2, "card: #{@card}">>,
          response_content_type: "application/octet-stream"
        })

      assert {:binary, body} = Exporter.effective_body(test_record, :response, t.id)
      assert body == <<0, 1, 2, "card: #{@card}">>
    end
  end
end
