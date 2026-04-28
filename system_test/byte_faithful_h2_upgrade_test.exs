Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2UpgradeTest do
  @moduledoc """
  T018 — Acceptance scenario for byte-faithful H2 entry point 3: HTTP/1.1
  → h2c Upgrade dance (spec § 022-byte-faithful-http, FR-H-016).

  Verifies the Upgrade dance completes (proxy forwards to upstream, observes
  101, hands off the sockets) and that subsequent stream traffic is
  byte-faithful. May skip locally if `nghttp` is unavailable.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2
  @moduletag :skip_if_no_nghttp

  test "HTTP/1.1 → h2c Upgrade hands off to ByteFaithfulH2Forward and continues byte-faithful" do
    flunk("Awaiting T039 (handle_upgrade_takeover) and T045 (ByteFaithfulForward extension)")
  end
end
