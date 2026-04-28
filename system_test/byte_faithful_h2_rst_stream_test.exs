Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2RstStreamTest do
  @moduledoc """
  T027 — RST_STREAM propagation (FR-H-010).

  RST_STREAM from one side mid-flight must result in the corresponding
  remapped stream being reset on the other side.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "RST_STREAM on inbound is propagated to upstream's remapped stream" do
    flunk("Awaiting T038")
  end

  test "RST_STREAM from upstream is propagated to inbound's remapped stream" do
    flunk("Awaiting T038")
  end
end
