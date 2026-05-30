defmodule ReactiveProxy.Proxy.HttpProxyServerAlpnTest do
  @moduledoc """
  Unit coverage for `HttpProxyServer.compute_alpn_protocols/2` — the pure MITM
  ALPN advertise mapping. Pins the streaming-holder bridge cases so the two
  symmetric bridge regressions can't reappear:

    * **T099** — advertise `h2` for an h2-in / h1-out tenant (H2→H1 bridge).
    * **WS-over-h2-upstream** — advertise `http/1.1` for an https1-in / h2-out
      tenant (H1→H2 bridge). Without this, the wss TLS handshake fails with
      `no_application_protocol` and WebSocket is dead before any HTTP.
  """
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.HttpProxyServer

  defp alpn(inbound, outbound) do
    HttpProxyServer.compute_alpn_protocols(MapSet.new(inbound), MapSet.new(outbound))
  end

  describe "compute_alpn_protocols/2 — bridge regression pins" do
    test "https1-in + h2-only-out advertises http/1.1 (H1→H2 bridge; WS fix)" do
      result = alpn([:https1, :h2], [:h2, :h2c])
      # The regression: before the fix this returned ["h2"] only, so a browser
      # WebSocket (http/1.1 ALPN over TLS) could not negotiate → no_application_protocol.
      assert "http/1.1" in result, "h2-only-outbound tenant must still advertise http/1.1"
      assert "h2" in result
    end

    test "https1-in only + h2-only-out still advertises http/1.1 (not nil)" do
      # The starkest form: inbound is HTTPS/1.1 only, outbound is h2 only.
      # The H1→H2 bridge serves it, so http/1.1 MUST be advertised.
      assert alpn([:https1], [:h2]) == ["http/1.1"]
    end

    test "h2-in + h1-only-out advertises h2 (T099)" do
      assert "h2" in alpn([:h2], [:http1, :https1])
    end
  end

  describe "compute_alpn_protocols/2 — general matrix" do
    test "both inbound + full outbound advertises both, h2 preferred first" do
      assert alpn([:https1, :h2], [:http1, :https1, :h2c, :h2]) == ["h2", "http/1.1"]
    end

    test "https1-in + h1-out advertises http/1.1" do
      assert alpn([:https1], [:http1, :https1]) == ["http/1.1"]
    end

    test "no HTTP outbound at all → nil (nothing serviceable)" do
      assert alpn([:https1, :h2], []) == nil
    end

    test "plaintext-only inbound (no https1/h2) → nil (ALPN is TLS-only)" do
      # :http1 / :h2c are cleartext and never gate a TLS ALPN advertisement.
      assert alpn([:http1, :h2c], [:h2, :http1]) == nil
    end

    test "empty inbound → nil" do
      assert alpn([], [:h2, :http1]) == nil
    end
  end
end
