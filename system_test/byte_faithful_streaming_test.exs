Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulStreamingTest do
  @moduledoc """
  Acceptance Scenario 8: multi-GB body uploaded; peak proxy memory bounded.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "multi-GB upload streams without ballooning memory" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
