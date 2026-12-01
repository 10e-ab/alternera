defmodule AlterneraProxy.BodyStorageContentTypeTest do
  @moduledoc """
  Vendor JSON and XML media types (`application/x-amz-json-1.0`,
  `application/problem+json`, `application/rdf+xml`) are text: stored,
  masked and shown as text, including a row recorded into the binary column
  before the type was known as text.
  """
  use AlterneraProxy.DataCase, async: true
  import AlterneraProxy.TestHelpers

  alias AlterneraProxy.BodyEgress
  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.ContentTypeDetector
  alias AlterneraProxy.DataMasker

  @json ~s({"QueueUrl":"http://sqs.erp.test:9324/000000000000/erp-outbox","password":"pw"})
  @mask DataMasker.mask_value()

  describe "vendor JSON and XML media types are text" do
    for content_type <- [
          "application/x-amz-json-1.0",
          "application/x-amz-json-1.1; charset=utf-8",
          " Application/X-AMZ-JSON-1.0",
          "application/x-ndjson",
          "application/problem+json",
          "application/vnd.api+json",
          "application/rdf+xml",
          "application/soap+xml"
        ] do
      test "#{content_type}" do
        refute BodyStorage.is_binary_content?(@json, unquote(content_type))
        assert ContentTypeDetector.text_type?(unquote(content_type))
      end
    end
  end

  test "other application/x- types and images stay binary" do
    assert BodyStorage.is_binary_content?("abc", "application/x-protobuf")
    assert BodyStorage.is_binary_content?("abc", "application/x-tar")
    assert BodyStorage.is_binary_content?("<svg/>", "image/svg+xml")
    refute ContentTypeDetector.text_type?("application/x-protobuf")
    refute ContentTypeDetector.text_type?("image/svg+xml")
  end

  describe "display and masking" do
    setup do
      tenant = create_tenant(%{mask_body_patterns: [~S("password":\s*"[^"]*")]})
      AlterneraProxy.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
      {:ok, tenant: tenant}
    end

    test "a new recording is stored in the text column" do
      assert {:ok, %{storage_type: :inline_text}} =
               BodyStorage.store_body(
                 @json,
                 "application/x-amz-json-1.0",
                 Ecto.UUID.generate(),
                 nil,
                 nil,
                 "http://sqs.erp.test:9324/"
               )
    end

    test "a row in the binary column is shown as masked text", %{tenant: tenant} do
      record = %{
        request_storage_type: :inline_binary,
        request_binary_body: @json,
        request_content_type: "application/x-amz-json-1.0"
      }

      assert {:ok, :text, shown} =
               DataMasker.get_displayable_body_content(record, tenant.id, "request")

      assert shown =~ "QueueUrl"
      assert shown =~ @mask
      refute shown =~ ~s("pw")

      assert {{:ok, :text, ^shown}, true} =
               DataMasker.get_displayable_body_content_flagged(record, tenant.id, "request")
    end

    test "a binary row of a binary type keeps the hex preview", %{tenant: tenant} do
      record = %{
        request_storage_type: :inline_binary,
        request_binary_body: <<0, 1, 2, 255>>,
        request_content_type: "application/x-amz-json-1.0"
      }

      assert {:ok, :binary, preview} =
               DataMasker.get_displayable_body_content(record, tenant.id, "request")

      assert preview =~ "00000000:"

      assert {{:ok, :binary, ^preview}, false} =
               DataMasker.get_displayable_body_content_flagged(record, tenant.id, "request")
    end

    test "egress masks a vendor JSON body", %{tenant: tenant} do
      assert {masked, true} =
               BodyEgress.mask_text(
                 @json,
                 %{content_type: "application/x-amz-json-1.0"},
                 tenant.id
               )

      refute masked =~ ~s("pw")
    end
  end
end
