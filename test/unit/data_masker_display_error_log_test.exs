defmodule Alternera.DataMaskerDisplayErrorLogTest do
  @moduledoc """
  A body that cannot be displayed is logged by its id, tenant and body type
  only: the stored record holds the headers and bodies unmasked, and the
  error log reaches people who must not see a tenant's traffic.
  """
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Alternera.DataMasker

  @secret "Bearer s3cret-token-value"

  setup do
    Alternera.LogLevelHelpers.raise_module_level(DataMasker, :error)
  end

  # A storage type that is not an existing atom makes the display path raise.
  defp broken_record do
    %{
      id: "exchange-1",
      tenant_id: "tenant-1",
      request_storage_type: "no_such_storage_type_#{System.unique_integer([:positive])}",
      request_headers: %{"authorization" => @secret},
      request_text_body: ~s({"password":"#{@secret}"})
    }
  end

  test "get_displayable_body_content/3 logs no stored header or body" do
    log =
      capture_log(fn ->
        assert {:error, :display_error} =
                 DataMasker.get_displayable_body_content(broken_record(), :unmasked, "request")
      end)

    assert log =~ "Error displaying body content"
    assert log =~ "exchange-1"
    refute log =~ "s3cret"
    refute log =~ "no_such_storage_type"
  end

  test "get_displayable_body_content_flagged/3 logs no stored header or body" do
    log =
      capture_log(fn ->
        assert {{:error, :display_error}, false} =
                 DataMasker.get_displayable_body_content_flagged(
                   broken_record(),
                   :unmasked,
                   "request"
                 )
      end)

    assert log =~ "exchange-1"
    refute log =~ "s3cret"
    refute log =~ "no_such_storage_type"
  end
end
