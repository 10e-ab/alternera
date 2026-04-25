Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulNoInjectedHeadersTest do
  @moduledoc """
  Acceptance Scenario 2: no `X-Forwarded-For`, `Via`, `X-Real-IP`, or
  `X-Forwarded-Proto` injected by the proxy on the byte-faithful path.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "no proxy-injected headers reach the upstream" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
