Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2HpackTableMismatchTest do
  @moduledoc """
  T028 — HPACK HEADER_TABLE_SIZE mismatch (FR-H-005).

  Inbound advertises `HEADER_TABLE_SIZE = 4096`; upstream advertises
  `65536` (or vice versa). Send header-heavy requests and assert zero
  stream failures plus header-set fidelity preserved verbatim.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "header-heavy multiplexed requests survive HPACK table-size mismatch with full fidelity" do
    flunk("Awaiting T038 + T035 (HpackCodecPair apply_settings)")
  end
end
