# Bootstrap system test environment
Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulHeaderCaseTest do
  @moduledoc """
  Acceptance Scenario 1 (spec § 021-implement-a-byte): Caddy with case-sensitive
  matcher accepts `Connection: Upgrade` from byte-faithful proxy.

  This is the original Caddy bug — passing it is the primary success criterion
  for this feature (FR-001, FR-011).

  Run with: ./system_test/run_system_test.sh system_test/byte_faithful_header_case_test.exs
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "header case is preserved through the byte-faithful path" do
    flunk("pending implementation of byte-faithful path (T037-T038)")
  end
end

ExUnit.run()
