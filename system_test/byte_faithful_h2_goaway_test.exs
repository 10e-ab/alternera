Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2GoawayTest do
  @moduledoc """
  T026 — Upstream-initiated GOAWAY (FR-H-009).

  When the upstream sends GOAWAY mid-flight, in-flight streams ≤
  `last_stream_id` complete normally; new streams initiated by the client
  after GOAWAY are routed correctly per the implementation choice (either
  the client connection closes too, or the proxy opens a fresh upstream).
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "upstream GOAWAY: in-flight streams complete; new streams are handled" do
    flunk("Awaiting T038")
  end
end
