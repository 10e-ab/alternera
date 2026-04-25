Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulRuleFallbackTest do
  @moduledoc """
  Acceptance Scenario 4: header-mutating rule causes the connection to fall
  back to `forwarding_mode: :parse_reserialize`.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "header-mutating rule triggers parse-reserialize fallback" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
