defmodule AlterneraProxy.Proxy.HttpProxyServerAlpnTest do
  @moduledoc """
  Unit coverage for `Connect.compute_alpn_protocols/3` — the pure MITM
  ALPN advertise mapping. Pins the streaming-holder bridge cases so the two
  symmetric bridge regressions can't reappear:

    * **T099** — advertise `h2` for an h2-in / h1-out tenant (H2→H1 bridge).
    * **WS-over-h2-upstream** — advertise `http/1.1` for an https1-in / h2-out
      tenant (H1→H2 bridge). Without this, the wss TLS handshake fails with
      `no_application_protocol` and WebSocket is dead before any HTTP.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Connect

  defp alpn(inbound, outbound) do
    Connect.compute_alpn_protocols(MapSet.new(inbound), MapSet.new(outbound))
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

  # The server picks its first listed protocol the client also offers: when
  # an HTTP/2 request would be refused and an HTTP/1.1 one served, http/1.1
  # leads. Nothing is dropped, so an h2-only client still connects, reaches
  # mocks and rules, and gets the 502 that names the refusal instead of a
  # failed handshake.
  describe "compute_alpn_protocols/3 — the served version leads" do
    defp alpn(inbound, outbound, bridging),
      do: Connect.compute_alpn_protocols(MapSet.new(inbound), MapSet.new(outbound), bridging)

    test "h1-only outbound with the H2→H1 bridge disabled puts http/1.1 first" do
      assert alpn([:https1, :h2], [:https1], %{h2_to_h1: :disabled}) == ["http/1.1", "h2"]
    end

    test "h1-only outbound with a policy that forbids the downgrade puts http/1.1 first" do
      for policy <- [:same_only, :upgrade_only] do
        assert alpn([:https1, :h2], [:https1], %{protocol_bridging: policy}) ==
                 ["http/1.1", "h2"]
      end

      assert alpn([:https1, :h2], [:https1], %{protocol_bridging: :explicit}) ==
               ["http/1.1", "h2"]

      assert alpn([:https1, :h2], [:https1], %{
               protocol_bridging: :explicit,
               allowed_protocol_bridges: [:h2_https1]
             }) == ["h2", "http/1.1"]
    end

    test "h2 stays first while it is served, or while neither is" do
      # Direct HTTP/2 outbound: served whatever the bridge says.
      assert alpn([:https1, :h2], [:h2, :https1], %{h2_to_h1: :disabled}) == ["h2", "http/1.1"]
      # The bridge serves it.
      assert alpn([:https1, :h2], [:https1], %{}) == ["h2", "http/1.1"]

      # h2-only outbound with both bridges off: neither version is served,
      # so the order is left as it was.
      assert alpn([:https1, :h2], [:h2c], %{h2_to_h1: :disabled, h1_to_h2: :disabled}) ==
               ["h2", "http/1.1"]
    end

    # With :https1 allowed the codec checks an HTTP/2 request's policy
    # against :https1 even though :h2 could serve it directly
    # (`H2HolderCodec.resolve_h2_policy_atom/2`), so a policy that forbids
    # the downgrade refuses every HTTP/2 request here too.
    test "h2 and https1 outbound with a policy that forbids the downgrade puts http/1.1 first" do
      for policy <- [:same_only, :upgrade_only, :explicit] do
        assert alpn([:https1, :h2], [:h2, :https1], %{protocol_bridging: policy}) ==
                 ["http/1.1", "h2"]
      end

      assert alpn([:https1, :h2], [:h2, :https1], %{
               protocol_bridging: :explicit,
               allowed_protocol_bridges: [:h2_https1, :https1_https1]
             }) == ["h2", "http/1.1"]
    end

    # `:explicit` naming h2_https1 auto-engages the H2→H1 bridge, and a
    # `:disabled` bridge then refuses every HTTP/2 stream, :h2 or not.
    test "a disabled H2→H1 bridge the explicit list engages puts http/1.1 first" do
      assert alpn([:https1, :h2], [:h2, :https1], %{
               h2_to_h1: :disabled,
               protocol_bridging: :explicit,
               allowed_protocol_bridges: [:h2_https1, :https1_https1]
             }) == ["http/1.1", "h2"]
    end

    test "a forced H2→H1 bridge serves HTTP/2 only where https1 is allowed" do
      assert alpn([:https1, :h2], [:h2, :https1], %{h2_to_h1: :force_on}) == ["h2", "http/1.1"]

      # Forced onto :https1, which the tenant does not allow; the H1→H2
      # bridge still serves HTTP/1.1.
      assert alpn([:https1, :h2], [:h2], %{h2_to_h1: :force_on}) == ["http/1.1", "h2"]
    end

    test "only the offered version is listed, whatever is refused" do
      assert alpn([:h2], [:https1], %{h2_to_h1: :disabled}) == ["h2"]
    end
  end
end
