Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2HeaderFidelityTest do
  @moduledoc """
  T019 — Header fidelity for byte-faithful H2 (FR-H-001, FR-H-006).

  Sends mixed-case headers and asserts the upstream receives the same field
  set in the same order with the same values. Lower-case wire form is
  RFC-required; the test verifies set/order/value fidelity, not case.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "client request headers reach upstream in identical set/order/value" do
    flunk("Awaiting T038 + T035 (HpackCodecPair) + T044 (Http2Handler dispatch)")
  end
end
