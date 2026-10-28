defmodule AlterneraProxy.Mcp.DraftGuardTest do
  @moduledoc """
  `DraftGuard.stale_message/2` words a stale refusal and leaves any other
  error alone.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Mcp.DraftGuard

  test "a stale refusal names the current updated_at and who saved" do
    error = %{
      errors: [%{field: :expected_updated_at, updated_at: "2026-10-17T16:16:05Z", by: "Ada"}]
    }

    assert DraftGuard.stale_message(error, "pipeline") =~
             "stale: the pipeline was changed by Ada at 2026-10-17T16:16:05Z"
  end

  test "another error on expected_updated_at is not a stale refusal" do
    error = %{errors: [%{field: :expected_updated_at, message: "is invalid"}]}

    assert DraftGuard.stale_message(error, "pipeline") == nil
  end

  test "an error on another field, or no error list, is nil" do
    assert DraftGuard.stale_message(%{errors: [%{field: :name}]}, "test") == nil
    assert DraftGuard.stale_message(:timeout, "test") == nil
  end
end
