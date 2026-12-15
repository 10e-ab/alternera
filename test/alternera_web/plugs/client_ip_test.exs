defmodule AlterneraWeb.Plugs.ClientIpTest do
  @moduledoc """
  `conn.remote_ip` is what `AuthRateLimiter` blocks on, so what this plug will
  and will not believe is a security boundary, not a convenience.

  Two properties carry it: nothing changes unless an operator names the proxies
  in front of the endpoint, and even then only the part of the
  `X-Forwarded-For` chain that a named proxy wrote is believed. Both are
  pinned below, including the forged-prefix case that makes the difference
  between a rate limiter and an ornament.
  """
  # async: false — `TrustedProxies.configure!/1` writes a VM-global persistent
  # term, which `ClientIp` reads for every other test's requests too.
  use ExUnit.Case, async: false

  import Plug.Test, only: [conn: 3]

  alias Alternera.TrustedProxies
  alias AlterneraWeb.Plugs.ClientIp

  setup do
    on_exit(fn -> TrustedProxies.configure!(nil) end)
    :ok
  end

  defp trust(entries), do: TrustedProxies.configure!(entries)

  defp call(peer, forwarded_values) do
    conn =
      Enum.reduce(forwarded_values, %{conn(:post, "/", "") | remote_ip: peer}, fn value, acc ->
        Plug.Conn.put_req_header(acc, "x-forwarded-for", value)
      end)

    ClientIp.call(conn, ClientIp.init([])).remote_ip
  end

  # `put_req_header/3` replaces, so a genuinely repeated header needs the raw list.
  defp call_with_repeated_header(peer, values) do
    conn = %{conn(:post, "/", "") | remote_ip: peer}
    headers = conn.req_headers ++ Enum.map(values, &{"x-forwarded-for", &1})

    ClientIp.call(%{conn | req_headers: headers}, ClientIp.init([])).remote_ip
  end

  describe "with no trusted proxies configured (the default)" do
    test "the header is ignored and the peer address stands" do
      TrustedProxies.configure!(nil)

      assert call({203, 0, 113, 9}, ["1.2.3.4"]) == {203, 0, 113, 9}
    end

    test "an empty list behaves the same as unset" do
      trust("")

      assert call({203, 0, 113, 9}, ["1.2.3.4"]) == {203, 0, 113, 9}
    end
  end

  describe "when the peer is not a trusted proxy" do
    test "its own claim about itself is ignored" do
      trust("10.0.0.0/8")

      # The whole point: a caller reaching the endpoint directly cannot pick
      # its rate-limit bucket by writing a header.
      assert call({203, 0, 113, 9}, ["1.2.3.4"]) == {203, 0, 113, 9}
    end

    test "an address just outside the configured block is not trusted" do
      trust("10.1.0.0/16")

      assert call({10, 2, 0, 1}, ["1.2.3.4"]) == {10, 2, 0, 1}
    end
  end

  describe "when the peer is a trusted proxy" do
    setup do
      trust("10.0.0.0/8, 2001:db8::/32")
      :ok
    end

    test "the forwarded address becomes the client address" do
      assert call({10, 0, 0, 5}, ["203.0.113.9"]) == {203, 0, 113, 9}
    end

    # The sign-in throttle resolves a LiveView's client from its socket's
    # connect info, and a form POST's from AshAuthentication's request
    # context: no conn in either, same rules.
    test "resolve/2 applies the same rules without a conn" do
      assert TrustedProxies.resolve({10, 0, 0, 5}, ["1.2.3.4, 203.0.113.9"]) == {203, 0, 113, 9}
      assert TrustedProxies.resolve({192, 0, 2, 7}, ["203.0.113.9"]) == {192, 0, 2, 7}
      assert TrustedProxies.resolve({10, 0, 0, 5}, []) == {10, 0, 0, 5}
    end

    test "a forged prefix is discarded and the proxy's own appended entry wins" do
      # What a caller sending `X-Forwarded-For: 1.2.3.4` gets once an
      # appending proxy has added the address it actually observed.
      assert call({10, 0, 0, 5}, ["1.2.3.4, 203.0.113.9"]) == {203, 0, 113, 9}
    end

    test "several forged entries change nothing" do
      assert call({10, 0, 0, 5}, ["9.9.9.9, 8.8.8.8, 1.2.3.4, 203.0.113.9"]) == {203, 0, 113, 9}
    end

    test "further trusted hops are walked past, right to left" do
      # Two proxies in front: the last entry is the inner one, not the client.
      assert call({10, 0, 0, 5}, ["203.0.113.9, 10.0.0.9"]) == {203, 0, 113, 9}
    end

    test "repeated header lines are one chain, in order" do
      assert call_with_repeated_header({10, 0, 0, 5}, ["1.2.3.4", "203.0.113.9, 10.0.0.9"]) ==
               {203, 0, 113, 9}
    end

    test "a chain of nothing but trusted hops leaves the peer address alone" do
      # No untrusted address was ever observed, so there is nothing better to
      # report than who actually connected.
      assert call({10, 0, 0, 5}, ["10.0.0.9, 10.0.0.7"]) == {10, 0, 0, 5}
    end

    test "an absent header leaves the peer address alone" do
      assert call({10, 0, 0, 5}, []) == {10, 0, 0, 5}
    end

    # F43: an entry the walk cannot read may be the trusted hop's own; what
    # lies left of it is the client's writing, so the walk stops there and
    # the peer stands.
    test "an unparseable entry ends the walk at the peer" do
      assert call({10, 0, 0, 5}, ["203.0.113.9, not-an-ip"]) == {10, 0, 0, 5}
      assert call({10, 0, 0, 5}, ["_hidden, unknown"]) == {10, 0, 0, 5}
      assert call({10, 0, 0, 5}, ["198.51.100.9, unknown, 10.0.0.2"]) == {10, 0, 0, 5}
    end

    test "an IPv4 entry with a port is read as its address" do
      # A balancer that appends `ip:port`: the client's forged entry to its
      # left must not win.
      assert call({10, 0, 0, 5}, ["198.51.100.9, 203.0.113.7:51234"]) == {203, 0, 113, 7}
      assert call({10, 0, 0, 5}, ["198.51.100.9, 203.0.113.7:"]) == {10, 0, 0, 5}
    end

    test "IPv6 clients and bracketed literals are parsed" do
      # Outside the trusted 2001:db8::/32, so it is the client rather than a hop.
      assert call({10, 0, 0, 5}, ["2001:4860:4860::8888"]) ==
               {8193, 18_528, 18_528, 0, 0, 0, 0, 34_952}

      assert call({10, 0, 0, 5}, ["[2001:4860:4860::8888]:4711"]) ==
               {8193, 18_528, 18_528, 0, 0, 0, 0, 34_952}
    end

    test "an IPv4-mapped IPv6 peer matches its IPv4 block" do
      # A dual-stack listener reports an IPv4 peer either way; both sides fold
      # to IPv4 before matching, so the trust decision does not depend on it.
      assert call({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0005}, ["203.0.113.9"]) == {203, 0, 113, 9}
    end

    test "a trusted IPv6 proxy reporting an IPv6 client works end to end" do
      assert call({8193, 3512, 0, 0, 0, 0, 0, 1}, ["2001:4860:4860::8888, 2001:db8::9"]) ==
               {8193, 18_528, 18_528, 0, 0, 0, 0, 34_952}
    end
  end

  describe "parse_trusted_proxies/1" do
    test "accepts a bare address as a single-address block" do
      assert TrustedProxies.parse_trusted_proxies("192.168.1.5") == [{{192, 168, 1, 5}, 32}]

      assert TrustedProxies.parse_trusted_proxies("2001:db8::1") == [
               {{8193, 3512, 0, 0, 0, 0, 0, 1}, 128}
             ]
    end

    test "accepts CIDR blocks and a comma-separated list with spaces" do
      assert TrustedProxies.parse_trusted_proxies(" 10.0.0.0/8 ,192.168.1.5 ") ==
               [{{10, 0, 0, 0}, 8}, {{192, 168, 1, 5}, 32}]
    end

    test "unset is an empty list" do
      assert TrustedProxies.parse_trusted_proxies(nil) == []
      assert TrustedProxies.parse_trusted_proxies("") == []
    end

    test "raises on an unparseable entry rather than trusting nothing quietly" do
      assert_raise ArgumentError, ~r/not an IP address or CIDR block/, fn ->
        TrustedProxies.parse_trusted_proxies("10.0.0.0/8,haproxy.internal")
      end
    end

    test "raises on a prefix length outside the address family's range" do
      assert_raise ArgumentError, ~r/prefix length outside 0\.\.32/, fn ->
        TrustedProxies.parse_trusted_proxies("10.0.0.0/33")
      end

      assert_raise ArgumentError, ~r/prefix length outside 0\.\.128/, fn ->
        TrustedProxies.parse_trusted_proxies("2001:db8::/129")
      end
    end
  end
end
