Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2MaxFrameSizeMismatchTest do
  @moduledoc """
  T029 — MAX_FRAME_SIZE mismatch (FR-H-007).

  Inbound `MAX_FRAME_SIZE = 16384`; upstream `MAX_FRAME_SIZE = 65535`
  (or vice versa). Send 100 KB+ DATA per stream; assert re-fragmentation
  works correctly and DATA bytes remain identical end-to-end.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "DATA-heavy stream survives MAX_FRAME_SIZE mismatch with byte equality" do
    flunk("Awaiting T041 (DATA re-fragmentation)")
  end
end
