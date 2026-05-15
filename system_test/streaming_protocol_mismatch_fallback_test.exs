Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.StreamingProtocolMismatchFallbackTest do
  @moduledoc """
  Retired by feature 024 T074.

  This test asserted that an H2-inbound + H1-only-outbound tenant would
  flow through the parse-and-reserialize path with `forwarding_mode:
  :parse_reserialize`. T074 deleted that path; there is no
  `:parse_reserialize` outcome anymore. The H2-inbound → H1-upstream
  protocol-mediation capability the test exercised is also gone (the
  streaming holder is H2-end-to-end and does not transcode).

  When the streaming substrate gains H2-inbound → H1-upstream mediation,
  this test should be rewritten to assert that path's new
  `forwarding_mode` instead, or replaced with whatever recording-shape
  contract that flow guarantees.
  """
  use ExUnit.Case, async: false

  @moduletag :system_test
  @moduletag :skip

  test "T074 placeholder — see @moduledoc" do
    flunk("This file is intentionally skipped; tests must not run.")
  end
end
