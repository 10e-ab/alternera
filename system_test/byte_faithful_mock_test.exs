Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulMockTest do
  @moduledoc """
  Acceptance Scenario 5: a mock fires on the byte-faithful path and no
  upstream connection is observed (verified via Caddy access logs in CI).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "mock match short-circuits without opening upstream" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
