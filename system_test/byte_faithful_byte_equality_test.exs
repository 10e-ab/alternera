Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulByteEqualityTest do
  @moduledoc """
  Acceptance Scenario 9: operator can verify byte equality via packet capture
  or a synthetic upstream that records exact bytes received.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "client request bytes equal upstream request bytes" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
