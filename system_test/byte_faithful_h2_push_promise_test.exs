Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2PushPromiseTest do
  @moduledoc """
  T025 — PUSH_PROMISE refusal (FR-H-008).

  An upstream that initiates server push must have its PUSH_PROMISE refused
  with RST_STREAM(REFUSED_STREAM). The original stream completes normally
  and the client never sees the pushed resource.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "upstream PUSH_PROMISE is refused with RST_STREAM and never reaches client" do
    flunk("Awaiting T038 (PUSH_PROMISE handling in handle_connection)")
  end
end
