Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2CleartextPriorTest do
  @moduledoc """
  T017 — Acceptance scenario for byte-faithful H2 entry point 2: h2c
  cleartext prior-knowledge (spec § 022-byte-faithful-http, FR-H-015).

  Verifies preface detection on a cleartext socket, byte-faithful forwarding
  through to an h2c upstream, and recording with `forwarding_mode ::
  :byte_faithful`.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "h2c prior-knowledge GET completes byte-faithful and records :byte_faithful" do
    flunk("Awaiting T038 + T043 (ConnectionProtocolDetector wiring)")
  end
end
