defmodule AlterneraProxy.DataMaskerInvalidPatternTest do
  @moduledoc """
  Runtime safety net for invalid mask regex patterns: a bad pattern must not
  crash — the body passes through unchanged and a warning is logged by the
  shared engine, `AlterneraProxy.BodyPatterns`, with DataMasker's own wording.
  """

  # The test env runs with `config :logger, level: :none`; raise it so the
  # warnings under test reach the capture handler. This module is async: false
  # because Logger.configure is global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias AlterneraProxy.DataMasker

  @invalid_pattern "[invalid(regex"
  @body ~s({"password": "secret123"})

  setup do
    # Module-scoped: the primary level is global, so raising it here would
    # unmute every other test and background worker for the duration.
    Logger.put_module_level(AlterneraProxy.BodyPatterns, :warning)
    on_exit(fn -> Logger.delete_module_level(AlterneraProxy.BodyPatterns) end)
    :ok
  end

  test "mask_body_with_patterns returns the body unchanged and logs a warning" do
    log =
      capture_log(fn ->
        assert DataMasker.mask_body_with_patterns(@body, [@invalid_pattern]) == @body
      end)

    assert log =~ "UNMASKED"
    assert log =~ @invalid_pattern
  end

  test "mask_body_with_empty_strings returns the body unchanged and logs a warning" do
    log =
      capture_log(fn ->
        assert DataMasker.mask_body_with_empty_strings(@body, [@invalid_pattern]) == @body
      end)

    assert log =~ "unmasked for search"
    assert log =~ @invalid_pattern
  end

  test "body_contains_masked_data_with_patterns? returns false and logs a warning" do
    log =
      capture_log(fn ->
        refute DataMasker.body_contains_masked_data_with_patterns?(@body, [@invalid_pattern])
      end)

    assert log =~ "contains-masked-data check"
    assert log =~ @invalid_pattern
  end

  test "valid patterns still mask alongside the logged invalid one" do
    valid = ~s("password":\\s*"[^"]*")

    result =
      capture_log(fn ->
        masked = DataMasker.mask_body_with_patterns(@body, [@invalid_pattern, valid])
        send(self(), {:masked, masked})
      end)

    assert result =~ "UNMASKED"
    assert_received {:masked, masked}
    refute masked =~ "secret123"
  end
end
