Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2AlpnTest do
  @moduledoc """
  T016 — Acceptance scenario for byte-faithful H2 entry point 1: ALPN h2
  inside CONNECT-MITM (spec § 022-byte-faithful-http, FR-H-014).

  Verifies a successful GET completes through the byte-faithful H2 path and
  that the recording row carries `forwarding_mode :: :byte_faithful`.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "GET via ALPN h2 in CONNECT-MITM completes byte-faithful and records :byte_faithful" do
    flunk("Awaiting T038 (ByteFaithfulH2Forward.handle_connection) and T044 (Http2Handler dispatch)")
  end
end
