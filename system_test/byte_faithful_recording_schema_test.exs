Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulRecordingSchemaTest do
  @moduledoc """
  Acceptance Scenario 3: recordings indistinguishable by schema between
  byte-faithful and parse-reserialize paths; `forwarding_mode: :byte_faithful`
  is set on records produced by the byte-faithful path.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful
  @moduletag :pending

  @tag :pending
  test "recording schema is identical and forwarding_mode is set" do
    flunk("pending implementation (T037-T038)")
  end
end

ExUnit.run()
