Code.require_file("system_test/support/system_test_bootstrap.ex")
ReactiveProxy.SystemTest.Bootstrap.start()

ExUnit.start(autorun: false)

defmodule ReactiveProxy.SystemTest.ByteFaithfulH2AltsvcOriginDropTest do
  @moduledoc """
  T031 — ALTSVC and ORIGIN frames are dropped (FR-H-011).

  Upstream sends ALTSVC and ORIGIN frames. Neither must be forwarded to the
  client.
  """
  use ExUnit.Case, async: false
  @moduletag :system_test
  @moduletag :byte_faithful_h2

  test "ALTSVC and ORIGIN frames from upstream are silently dropped" do
    flunk("Awaiting T038")
  end
end
