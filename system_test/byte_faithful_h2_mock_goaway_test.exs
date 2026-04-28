Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2MockGoawayTest do
  @moduledoc """
  T023 — Mock-triggered GOAWAY fallback (FR-H-013, FR-H-013a).

  Sequence:
    1. Configure a mock for one path on a tenant.
    2. Open one client H2 connection; fire several sequential streams.
    3. Pre-mock streams record `forwarding_mode :: :byte_faithful`.
    4. The mock-matching stream triggers GOAWAY with
       `last_stream_id` = the previous stream's inbound ID.
    5. The mock response is delivered correctly to the client.
    6. Post-GOAWAY streams arrive on a fresh client connection (or the test
       client doesn't auto-reconnect — exercise both shapes).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "mock match triggers GOAWAY-and-reconnect with correct last_stream_id" do
    flunk("Awaiting T040 (GOAWAY fallback) and T049 (mock integration)")
  end
end
