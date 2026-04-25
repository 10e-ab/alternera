Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulWebsocketTest do
  @moduledoc """
  FR-011: WebSocket handshake byte fidelity. Validates that
  `Sec-WebSocket-Key`, `Sec-WebSocket-Version`, `Upgrade`, and `Connection`
  headers reach the upstream with original case.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "WebSocket handshake bytes preserved verbatim" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
