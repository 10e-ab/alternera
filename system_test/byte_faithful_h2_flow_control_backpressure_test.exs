Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2FlowControlBackpressureTest do
  @moduledoc """
  T032 — Flow-control backpressure with bounded memory (FR-H-012).

  Slow client + fast upstream large download. The proxy's resident memory
  MUST NOT grow unboundedly during the transfer (sample
  `:erlang.process_info(self(), :memory)` periodically).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "slow client backpressure keeps proxy memory bounded during large download" do
    flunk("Awaiting T037 (FlowControl) + T038")
  end
end
