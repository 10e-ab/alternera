Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulKeepAliveTest do
  @moduledoc """
  Acceptance Scenario 6: multiple requests on one inbound connection share a
  single upstream connection (1:1 inbound-to-upstream, no pooling on the
  byte-faithful path).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "keep-alive reuses a single upstream connection" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
