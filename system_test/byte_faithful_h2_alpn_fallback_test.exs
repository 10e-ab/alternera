Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2AlpnFallbackTest do
  @moduledoc """
  T022 — Upstream ALPN-mismatch fallback (FR-H-016a, FR-H-016b).

  When the upstream advertises only `http/1.1` via ALPN, the byte-faithful
  H2 forwarder must fall back to parse-reserialize for the connection's
  full lifetime.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "ALPN-mismatch upstream causes connection-lifetime fallback to parse-reserialize" do
    flunk("Awaiting T047 (upstream ALPN handshake) and T044 (Http2Handler dispatch)")
  end
end
