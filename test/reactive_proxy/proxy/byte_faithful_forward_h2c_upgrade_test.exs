defmodule ReactiveProxy.Proxy.ByteFaithfulForwardH2cUpgradeTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.ByteFaithfulForward

  describe "h2c upgrade detection" do
    test "exposes a helper that recognizes Upgrade: h2c + HTTP2-Settings on the first request" do
      # Contract (021 extension, 022's T045): ByteFaithfulForward learns to
      # detect the h2c upgrade dance and hand off to
      # ByteFaithfulH2Forward.handle_upgrade_takeover/4. The detection is
      # internal to handle_connection/5; this test asserts the existence of
      # a test-visible helper that classifies a parsed request as
      # "h2c-upgrade-eligible". Until T045 lands, the helper does not exist.
      assert function_exported?(ByteFaithfulForward, :h2c_upgrade?, 1) or
               function_exported?(ByteFaithfulForward, :h2c_upgrade_request?, 1) or
               function_exported?(ByteFaithfulForward, :detect_h2c_upgrade, 1)
    end

    @tag :pending
    test "Upgrade: h2c + HTTP2-Settings triggers upgrade attempt with upstream" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_upgrade_test.exs (T018)"
      )
    end

    @tag :pending
    test "upstream 101 → forwarded verbatim, sockets handed to ByteFaithfulH2Forward.handle_upgrade_takeover/4" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_upgrade_test.exs (T018)"
      )
    end

    @tag :pending
    test "upstream non-101 → continue normally on byte-faithful HTTP/1.1" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_upgrade_test.exs (T018)"
      )
    end

    @tag :pending
    test "upstream connection failure → fallback to parse-reserialize for the connection" do
      flunk(
        "contract scenario — exercised by system_test/byte_faithful_h2_upgrade_test.exs (T018)"
      )
    end
  end
end
