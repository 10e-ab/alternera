Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2RuleGoawayTest do
  @moduledoc """
  T024 — Rule-mutation-triggered GOAWAY fallback (FR-H-013, FR-H-013a).

  A header-mutating rule on one path triggers the same GOAWAY pattern as
  T023, with the mutated stream recorded as `:parse_reserialize`.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "rule mutation triggers GOAWAY and records mutated stream as :parse_reserialize" do
    flunk("Awaiting T040 + T050 (rule integration)")
  end
end
