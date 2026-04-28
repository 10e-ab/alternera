Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2DataFidelityTest do
  @moduledoc """
  T020 — DATA-payload byte fidelity for byte-faithful H2 (FR-H-002).

  Uploads and downloads payloads of various sizes (1 KB, 64 KB, 1 MB, 64 MB)
  and asserts byte-equality between client send and upstream receive
  (and the inverse for downloads).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "DATA bytes reach upstream byte-identically across multiple sizes" do
    flunk("Awaiting T038 + T041 (frame re-fragmentation)")
  end
end
