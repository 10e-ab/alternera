Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2KeepAliveMultiplexTest do
  @moduledoc """
  T030 — Keep-alive + multiplexing on a single connection pair
  (FR-H-026, FR-H-027).

  Open one client H2 connection, fire 10 concurrent streams. Assert:
    * exactly one upstream H2 connection is used (1:1 mapping)
    * all 10 streams complete byte-faithful
    * all 10 recordings share the same `inbound_connection_id`
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "one client connection multiplexes 10 streams over one upstream connection" do
    flunk("Awaiting T038")
  end
end
