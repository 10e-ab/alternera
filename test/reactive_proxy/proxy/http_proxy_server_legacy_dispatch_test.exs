defmodule ReactiveProxy.Proxy.HttpProxyServerLegacyDispatchTest do
  @moduledoc """
  Stage 1, Route 2b (legacy-removal): streaming-front-door auth classification.

  `authenticate_for_streaming/2` must distinguish a DEFINITIVE auth failure
  (`:unauthenticated` → safe to reject with 407 at the front door) from an
  indeterminate partial head (`:incomplete` → a `Proxy-Authorization` tenant
  may still be in the unread bytes, so callers must NOT 407). This guards the
  regression where an authenticated request whose head is split across packets
  would be wrongly rejected. See docs/LEGACY_CODE_REMOVAL_PLAN.md.
  """
  use ReactiveProxy.DataCase, async: true

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.HttpProxyServer

  # TEST-NET-1 (RFC 5737); guaranteed not bound to any tenant in a clean DB.
  @unbound_ip "192.0.2.123"

  setup do
    Authenticator.start_test_instance(self())
    :ok
  end

  describe "authenticate_for_streaming/2 classification" do
    test "full head with no resolvable tenant → :unauthenticated" do
      data =
        "GET / HTTP/1.1\r\n" <>
          "Host: x.example\r\n" <>
          "User-Agent: curl\r\n\r\n"

      assert :unauthenticated = HttpProxyServer.authenticate_for_streaming(data, @unbound_ip)
    end

    test "partial head (no terminator) → :incomplete, never :unauthenticated" do
      # Head split across packets: a Proxy-Authorization tenant may still be in
      # the unread bytes, so this must NOT be classified as unauthenticated
      # (which would 407 a legitimate, authenticated request).
      partial = "GET / HTTP/1.1\r\nHost: x.example\r\n"

      assert :incomplete = HttpProxyServer.authenticate_for_streaming(partial, @unbound_ip)
    end

    test "full head with a bogus Proxy-Authorization → :unauthenticated (not :incomplete)" do
      data =
        "GET / HTTP/1.1\r\n" <>
          "Host: x.example\r\n" <>
          "Proxy-Authorization: Basic bm9wZTpub3Bl\r\n\r\n"

      assert :unauthenticated = HttpProxyServer.authenticate_for_streaming(data, @unbound_ip)
    end
  end
end
