defmodule Alternera.DataMaskerBinaryPreviewTest do
  @moduledoc """
  A body stored as binary (a text body in a legacy charset, or with one stray
  byte or NUL) is shown as a hex preview whose ASCII column prints the
  printable bytes. The tenant's mask patterns, byte-mode regexes, apply to it
  as to text, so a value they mask is not in the preview.
  """
  use Alternera.DataCase, async: true
  import Alternera.TestHelpers

  alias Alternera.DataMasker

  setup do
    tenant = create_tenant(%{mask_body_patterns: ["password=[^&]*"]})
    Alternera.SettingsCache.update_tenant_settings_sync(tenant.id, tenant)
    {:ok, tenant: tenant}
  end

  defp record(body) do
    %{
      id: "exchange-1",
      request_storage_type: :inline_binary,
      request_binary_body: body,
      request_content_type: "application/x-www-form-urlencoded; charset=ISO-8859-1"
    }
  end

  for {name, body} <- [
        {"a Latin-1 byte", "username=jos\xE9&password=S3cret&x=1"},
        {"a NUL", "username=ann&password=S3cret&x=1\0"}
      ] do
    test "a body with #{name} is masked in its hex preview", %{tenant: tenant} do
      record = record(unquote(body))

      assert {:ok, :binary, preview} =
               DataMasker.get_displayable_body_content(record, tenant.id, "request")

      refute preview =~ "S3cret"

      assert {{:ok, :binary, flagged}, true} =
               DataMasker.get_displayable_body_content_flagged(record, tenant.id, "request")

      refute flagged =~ "S3cret"

      # Unmasked, the stored bytes show.
      assert {:ok, :binary, plain} =
               DataMasker.get_displayable_body_content(record, :unmasked, "request")

      assert plain =~ "S3cret"
    end
  end
end
