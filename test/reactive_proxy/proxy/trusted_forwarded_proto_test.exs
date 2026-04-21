defmodule ReactiveProxy.Proxy.TrustedForwardedProtoTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.TrustedForwardedProto

  # ---------------------------------------------------------------------------
  # loopback?/1
  # ---------------------------------------------------------------------------

  describe "loopback?/1" do
    test "recognises IPv4 loopback" do
      assert TrustedForwardedProto.loopback?("127.0.0.1")
    end

    test "recognises IPv6 loopback" do
      assert TrustedForwardedProto.loopback?("::1")
    end

    test "recognises localhost hostname" do
      assert TrustedForwardedProto.loopback?("localhost")
    end

    test "rejects public IPv4" do
      refute TrustedForwardedProto.loopback?("8.8.8.8")
    end

    test "rejects private RFC-1918 addresses" do
      refute TrustedForwardedProto.loopback?("10.0.0.1")
      refute TrustedForwardedProto.loopback?("172.16.0.1")
      refute TrustedForwardedProto.loopback?("192.168.1.1")
    end

    test "rejects other loopback range addresses (127.x.x.x that are not 127.0.0.1)" do
      # Only the canonical 127.0.0.1 is trusted; other 127/8 addresses are not matched.
      refute TrustedForwardedProto.loopback?("127.0.0.2")
      refute TrustedForwardedProto.loopback?("127.1.2.3")
    end

    test "rejects IPv4-mapped IPv6 loopback — known gap, not trusted" do
      # ::ffff:127.0.0.1 is not in the explicit allowlist.
      # If the OS starts reporting this form, loopback? must be extended.
      refute TrustedForwardedProto.loopback?("::ffff:127.0.0.1")
    end

    test "rejects empty string" do
      refute TrustedForwardedProto.loopback?("")
    end
  end

  # ---------------------------------------------------------------------------
  # https?/1 — security invariants
  # ---------------------------------------------------------------------------

  describe "https?/1 — TRUST GRANTED" do
    test "grants trust when loopback sends X-Forwarded-Proto: https" do
      assert TrustedForwardedProto.https?(req("127.0.0.1", "https"))
    end

    test "grants trust from IPv6 loopback" do
      assert TrustedForwardedProto.https?(req("::1", "https"))
    end

    test "grants trust from localhost hostname" do
      assert TrustedForwardedProto.https?(req("localhost", "https"))
    end

    test "is case-insensitive in header value — HTTPS" do
      assert TrustedForwardedProto.https?(req("127.0.0.1", "HTTPS"))
    end

    test "is case-insensitive in header value — Https" do
      assert TrustedForwardedProto.https?(req("127.0.0.1", "Https"))
    end

    test "trims whitespace around header value" do
      assert TrustedForwardedProto.https?(req("127.0.0.1", "  https  "))
    end

    test "is case-insensitive in header name" do
      request = %{client_ip: "127.0.0.1", headers: [{"X-Forwarded-Proto", "https"}]}
      assert TrustedForwardedProto.https?(request)
    end

    test "reads first value from chained header — https, http" do
      # First entry is the original client scheme; intermediary added 'http' for its leg.
      assert TrustedForwardedProto.https?(req("127.0.0.1", "https, http"))
    end

    test "reads first value from chained header with no spaces" do
      assert TrustedForwardedProto.https?(req("127.0.0.1", "https,http"))
    end
  end

  describe "https?/1 — TRUST DENIED (security)" do
    test "denies when client is a public IP, even with correct header" do
      # Primary attack surface: remote client spoofs X-Forwarded-Proto: https.
      refute TrustedForwardedProto.https?(req("8.8.8.8", "https"))
    end

    test "denies when client is a private RFC-1918 IP, even with correct header" do
      # Proxy behind an internal load-balancer must not inherit the header blindly.
      refute TrustedForwardedProto.https?(req("10.0.0.1", "https"))
      refute TrustedForwardedProto.https?(req("172.16.0.1", "https"))
      refute TrustedForwardedProto.https?(req("192.168.1.1", "https"))
    end

    test "denies when loopback client sends X-Forwarded-Proto: http" do
      refute TrustedForwardedProto.https?(req("127.0.0.1", "http"))
    end

    test "denies when chained header starts with http — http, https" do
      # A malicious intermediary cannot escalate to https by appending it later in the chain.
      refute TrustedForwardedProto.https?(req("127.0.0.1", "http, https"))
    end

    test "denies when loopback client sends no X-Forwarded-Proto header" do
      request = %{client_ip: "127.0.0.1", headers: [{"content-type", "text/plain"}]}
      refute TrustedForwardedProto.https?(request)
    end

    test "denies when loopback client sends empty header list" do
      request = %{client_ip: "127.0.0.1", headers: []}
      refute TrustedForwardedProto.https?(request)
    end

    test "denies when loopback sends X-Forwarded-Proto with arbitrary value" do
      refute TrustedForwardedProto.https?(req("127.0.0.1", "ftp"))
      refute TrustedForwardedProto.https?(req("127.0.0.1", "ws"))
      refute TrustedForwardedProto.https?(req("127.0.0.1", "wss"))
    end

    test "denies when request_data has no client_ip key" do
      refute TrustedForwardedProto.https?(%{headers: [{"x-forwarded-proto", "https"}]})
    end

    test "denies when request_data has no headers key" do
      refute TrustedForwardedProto.https?(%{client_ip: "127.0.0.1"})
    end

    test "denies non-map input" do
      refute TrustedForwardedProto.https?(nil)
      refute TrustedForwardedProto.https?("127.0.0.1")
    end
  end

  # ---------------------------------------------------------------------------
  # Helpers
  # ---------------------------------------------------------------------------

  defp req(client_ip, proto_value) do
    %{client_ip: client_ip, headers: [{"x-forwarded-proto", proto_value}]}
  end
end
