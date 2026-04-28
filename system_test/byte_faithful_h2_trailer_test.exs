Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2TrailerTest do
  @moduledoc """
  T021 — Trailer fidelity for byte-faithful H2 (FR-H-003).

  Sends a request with trailers (HEADERS-with-END_STREAM after DATA) and
  asserts trailers are preserved verbatim end-to-end.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "request trailers survive byte-faithful H2 forwarding verbatim" do
    flunk("Awaiting T038")
  end
end
