defmodule Alternera.SsrfProtectionTest do
  use ExUnit.Case, async: true
  alias Alternera.SsrfProtection

  describe "resolve_connection/3 - Public IPs" do
    test "allows connection to public IPv4 addresses" do
      assert {:ok, _} = SsrfProtection.resolve_connection("8.8.8.8", 80)
      assert {:ok, _} = SsrfProtection.resolve_connection("1.1.1.1", 443)
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", 80)
    end

    test "allows valid port numbers" do
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", 80)
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", 443)
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", 8080)
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", 65_535)
    end
  end

  describe "resolve_connection/3 - SSRF Protection" do
    test "blocks loopback addresses (127.0.0.0/8)" do
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("127.0.0.1", 80)
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("127.0.0.2", 22)
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("127.1.1.1", 3000)

      assert {:error, :loopback_address} =
               SsrfProtection.resolve_connection("127.255.255.255", 80)
    end

    test "blocks private IP ranges (RFC 1918)" do
      # 10.0.0.0/8
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("10.0.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("10.10.10.10", 22)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("10.255.255.255", 80)

      # 172.16.0.0/12
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("172.16.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("172.20.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("172.31.255.255", 80)

      # 192.168.0.0/16
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("192.168.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("192.168.1.1", 22)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("192.168.255.255", 80)
    end

    test "blocks AWS/cloud metadata service (169.254.169.254)" do
      assert {:error, :metadata_service} =
               SsrfProtection.resolve_connection("169.254.169.254", 80)
    end

    test "blocks link-local addresses (169.254.0.0/16)" do
      assert {:error, :link_local} = SsrfProtection.resolve_connection("169.254.1.1", 80)
      assert {:error, :link_local} = SsrfProtection.resolve_connection("169.254.100.100", 80)
      assert {:error, :link_local} = SsrfProtection.resolve_connection("169.254.255.255", 80)
    end

    test "blocks broadcast address" do
      assert {:error, :broadcast_address} =
               SsrfProtection.resolve_connection("255.255.255.255", 80)
    end

    test "blocks multicast addresses (224.0.0.0/4)" do
      assert {:error, :multicast_address} = SsrfProtection.resolve_connection("224.0.0.1", 80)

      assert {:error, :multicast_address} =
               SsrfProtection.resolve_connection("239.255.255.255", 80)
    end

    test "blocks reserved addresses (240.0.0.0/4)" do
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("240.0.0.1", 80)

      assert {:error, :reserved_address} =
               SsrfProtection.resolve_connection("255.255.255.254", 80)
    end
  end

  describe "resolve_connection/3 - 0.0.0.0/8 (loopback reach)" do
    # Linux routes connect(0.0.0.0) to 127.0.0.1, so allowing this range is a
    # loopback reach that bypasses the 127/8 check entirely. Both the dotted
    # form and the short forms resolve through :inet.getaddrs/2.
    test "blocks 0.0.0.0 and the rest of 0.0.0.0/8" do
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("0.0.0.0", 5432)
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("0.0.0.0", 4000)
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("0.1.2.3", 80)
    end

    test "blocks the bare short form 0" do
      # "0" resolves to {0,0,0,0} — the same destination by a different spelling.
      assert {:error, reason} = SsrfProtection.resolve_connection("0", 6379)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end
  end

  describe "resolve_connection/3 - allocated-but-internal IPv4 ranges" do
    test "blocks carrier-grade NAT (100.64.0.0/10)" do
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("100.64.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("100.127.255.255", 80)
    end

    test "allows 100.x just outside the CGNAT range" do
      assert {:ok, _} = SsrfProtection.resolve_connection("100.63.255.255", 80)
      assert {:ok, _} = SsrfProtection.resolve_connection("100.128.0.1", 80)
    end

    test "blocks IETF protocol assignments (192.0.0.0/24)" do
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("192.0.0.1", 80)
    end

    test "blocks benchmarking range (198.18.0.0/15)" do
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("198.18.0.1", 80)

      assert {:error, :reserved_address} =
               SsrfProtection.resolve_connection("198.19.255.255", 80)
    end

    test "blocks documentation ranges (TEST-NET-1/2/3)" do
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("192.0.2.1", 80)
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("198.51.100.1", 80)
      assert {:error, :reserved_address} = SsrfProtection.resolve_connection("203.0.113.1", 80)
    end

    test "still allows neighbouring public addresses" do
      assert {:ok, _} = SsrfProtection.resolve_connection("192.0.1.1", 80)
      assert {:ok, _} = SsrfProtection.resolve_connection("198.20.0.1", 80)
      assert {:ok, _} = SsrfProtection.resolve_connection("203.0.114.1", 80)
    end
  end

  describe "validate_ip/1 via literals - IPv6 embedded and unspecified forms" do
    # These are literal-form checks. Whether a given literal is *reachable*
    # through resolve_connection/3 depends on the resolver (resolve_host/1
    # fails closed when the A lookup fails), so each assertion accepts the
    # fail-closed outcome as well — the point is that none of them return :ok.
    test "blocks IPv4-mapped loopback (::ffff:127.0.0.1)" do
      assert {:error, reason} =
               SsrfProtection.resolve_connection("::ffff:127.0.0.1", 5432)

      assert reason in [:loopback_address, :dns_resolution_failed]
    end

    test "blocks IPv4-mapped private and metadata addresses" do
      assert {:error, r1} = SsrfProtection.resolve_connection("::ffff:10.0.0.1", 80)
      assert r1 in [:private_ip, :dns_resolution_failed]

      assert {:error, r2} = SsrfProtection.resolve_connection("::ffff:169.254.169.254", 80)
      assert r2 in [:metadata_service, :dns_resolution_failed]
    end

    test "blocks the unspecified address (::)" do
      assert {:error, reason} = SsrfProtection.resolve_connection("::", 80)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end

    test "blocks ::1, link-local and ULA" do
      assert {:error, r1} = SsrfProtection.resolve_connection("::1", 80)
      assert r1 in [:loopback_address, :dns_resolution_failed]

      assert {:error, r2} = SsrfProtection.resolve_connection("fe80::1", 80)
      assert r2 in [:link_local, :dns_resolution_failed]

      assert {:error, r3} = SsrfProtection.resolve_connection("fc00::1", 80)
      assert r3 in [:private_ip, :dns_resolution_failed]
    end

    test "blocks NAT64-embedded loopback (64:ff9b::127.0.0.1)" do
      assert {:error, reason} = SsrfProtection.resolve_connection("64:ff9b::7f00:1", 80)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end
  end

  describe "resolve_connection/3 - Port Validation" do
    test "blocks invalid port numbers" do
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", 0)
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", -1)
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", 65_536)
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", 100_000)
    end

    test "accepts port as string" do
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", "80")
      assert {:ok, _} = SsrfProtection.resolve_connection("example.com", "443")
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", "abc")
      assert {:error, :invalid_port} = SsrfProtection.resolve_connection("example.com", "")
    end
  end

  describe "resolve_connection/3 - Edge Cases" do
    test "allows connection to 172.15.x.x (just outside private range)" do
      assert {:ok, _} = SsrfProtection.resolve_connection("172.15.255.255", 80)
    end

    test "allows connection to 172.32.x.x (just outside private range)" do
      assert {:ok, _} = SsrfProtection.resolve_connection("172.32.0.1", 80)
    end

    test "blocks hostname that resolves to private IP (localhost)" do
      # This test might be environment-dependent
      # localhost usually resolves to 127.0.0.1
      result = SsrfProtection.resolve_connection("localhost", 80)

      assert result == {:error, :loopback_address} or
               result == {:error, :dns_resolution_failed}
    end
  end

  describe "resolve_connection/3 - Real-world Attack Scenarios" do
    test "prevents SSRF to internal database" do
      # Attacker trying to access internal PostgreSQL
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("127.0.0.1", 5432)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("10.0.0.5", 5432)
    end

    test "prevents SSRF to AWS metadata service" do
      # Attacker trying to steal AWS credentials
      assert {:error, :metadata_service} =
               SsrfProtection.resolve_connection("169.254.169.254", 80)
    end

    test "prevents internal network scanning" do
      # Attacker trying to scan internal network
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("192.168.1.1", 22)
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("192.168.1.100", 80)
    end

    test "prevents access to internal APIs" do
      # Attacker trying to access internal API server
      assert {:error, :private_ip} = SsrfProtection.resolve_connection("10.0.0.100", 8080)
      assert {:error, :loopback_address} = SsrfProtection.resolve_connection("127.0.0.1", 3000)
    end
  end

  # The guard and the dial used to resolve the name separately, so the
  # address that was checked and the address that was dialed could differ.
  # `resolve_connection/3` looks the name up once and hands back exactly the
  # addresses it checked; `connect_tcp/4` dials those.
  describe "resolve_connection/3" do
    test "an address literal comes back as the address to dial" do
      assert {:ok, [{8, 8, 8, 8}]} = SsrfProtection.resolve_connection("8.8.8.8", 443)
    end

    test "a name comes back as the IPv4 addresses that were checked, in resolver order" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}, {93, 184, 216, 35}])

      assert {:ok, [{93, 184, 216, 34}, {93, 184, 216, 35}]} =
               SsrfProtection.resolve_connection("name.example", 80, resolver: resolver)
    end

    test "a name is looked up once per address family" do
      resolver =
        stub_resolver(inet: [{93, 184, 216, 34}], inet6: [{0x2606, 0x2800, 0, 0, 0, 0, 0, 1}])

      assert {:ok, [{93, 184, 216, 34}]} =
               SsrfProtection.resolve_connection("name.example", 80, resolver: resolver)

      assert_received {:lookup, ~c"name.example", :inet}
      assert_received {:lookup, ~c"name.example", :inet6}
      refute_received {:lookup, _host, _family}
    end

    test "one internal answer among public ones refuses the name" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}, {10, 0, 0, 1}])

      assert {:error, :private_ip} =
               SsrfProtection.resolve_connection("name.example", 80, resolver: resolver)
    end

    test "an internal IPv6 answer refuses a name whose IPv4 answers are public" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}], inet6: [{0xFE80, 0, 0, 0, 0, 0, 0, 1}])

      assert {:error, :link_local} =
               SsrfProtection.resolve_connection("name.example", 80, resolver: resolver)
    end

    test "a name that does not resolve is refused" do
      assert {:error, :dns_resolution_failed} =
               SsrfProtection.resolve_connection("name.example", 80, resolver: stub_resolver([]))
    end

    test "a host allowed at the forward door is looked up and dialed at those addresses" do
      resolver = stub_resolver(inet: [{127, 0, 0, 1}])

      assert {:ok, [{127, 0, 0, 1}]} =
               SsrfProtection.resolve_connection("localhost", 80,
                 allowlist: ["localhost@forward"],
                 resolver: resolver
               )

      assert_received {:lookup, ~c"localhost", :inet}
    end

    test "an entry for the reverse door does not allow a forward target" do
      resolver = stub_resolver(inet: [{127, 0, 0, 1}])

      for entry <- ["localhost", "localhost@reverse"] do
        assert {:error, :loopback_address} =
                 SsrfProtection.resolve_connection("localhost", 80,
                   allowlist: [entry],
                   resolver: resolver
                 )
      end
    end

    test "an entry with a port allows that port alone" do
      resolver = stub_resolver(inet: [{10, 0, 0, 7}])
      opts = [allowlist: ["db.internal:5432@forward"], resolver: resolver]

      assert {:ok, [{10, 0, 0, 7}]} = SsrfProtection.resolve_connection("db.internal", 5432, opts)

      assert {:ok, [{10, 0, 0, 7}]} =
               SsrfProtection.resolve_connection("db.internal", "5432", opts)

      assert {:error, :private_ip} = SsrfProtection.resolve_connection("db.internal", 4369, opts)
    end

    test "an allowed forward host that resolves to a metadata address is refused" do
      resolver = stub_resolver(inet: [{169, 254, 169, 254}])

      assert {:error, :metadata_service} =
               SsrfProtection.resolve_connection("meta.internal", 80,
                 allowlist: ["meta.internal@both"],
                 resolver: resolver
               )
    end

    test "an invalid port is refused before any lookup" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}])

      assert {:error, :invalid_port} =
               SsrfProtection.resolve_connection("name.example", 0, resolver: resolver)

      refute_received {:lookup, _host, _family}
    end
  end

  describe "resolve_connection/3 - IPv6 transition prefixes" do
    # Each embeds or maps an IPv4 address that a translating gateway or a
    # tunnel endpoint would deliver to.
    test "6to4 (2002::/16) is checked as the IPv4 address it embeds" do
      assert {:error, :loopback_address} = resolve_aaaa({0x2002, 0x7F00, 0x0001, 0, 0, 0, 0, 1})
      assert {:error, :private_ip} = resolve_aaaa({0x2002, 0x0A00, 0x0001, 0, 0, 0, 0, 1})
      assert {:ok, _} = resolve_aaaa({0x2002, 0x0808, 0x0808, 0, 0, 0, 0, 1})
    end

    test "Teredo (2001::/32) is checked as the client address it carries" do
      # The client IPv4 address is the last 32 bits, inverted.
      assert {:error, :loopback_address} =
               resolve_aaaa({0x2001, 0, 0x4136, 0xE378, 0x8000, 0x63BF, 0x80FF, 0xFFFE})

      assert {:ok, _} = resolve_aaaa({0x2001, 0, 0x4136, 0xE378, 0x8000, 0x63BF, 0xF7F7, 0xF7F7})
    end

    test "the local-use NAT64 prefix (64:ff9b:1::/48) is refused whole" do
      assert {:error, :reserved_address} =
               resolve_aaaa({0x0064, 0xFF9B, 0x0001, 0, 0, 0, 0x0808, 0x0808})
    end

    defp resolve_aaaa(ipv6) do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}], inet6: [ipv6])
      SsrfProtection.resolve_connection("name.example", 80, resolver: resolver)
    end
  end

  describe "resolve_reverse_upstream/3" do
    test "a public upstream comes back as the addresses that were checked" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}])

      assert {:ok, [{93, 184, 216, 34}]} =
               SsrfProtection.resolve_reverse_upstream("origin.example", 443, resolver: resolver)
    end

    test "loopback and private upstreams are refused when the host is not allowlisted" do
      assert {:error, :loopback_address} =
               SsrfProtection.resolve_reverse_upstream("127.0.0.1", 80)

      assert {:error, :private_ip} = SsrfProtection.resolve_reverse_upstream("10.0.0.5", 80)
      assert {:error, :private_ip} = SsrfProtection.resolve_reverse_upstream("192.168.1.10", 80)

      resolver = stub_resolver(inet: [{10, 0, 0, 5}])

      assert {:error, :private_ip} =
               SsrfProtection.resolve_reverse_upstream("app.internal", 80, resolver: resolver)
    end

    test "an allowlisted loopback or private upstream is dialed at the address that was looked up" do
      assert {:ok, [{127, 0, 0, 1}]} =
               SsrfProtection.resolve_reverse_upstream("127.0.0.1", 80, allowlist: ["127.0.0.1"])

      resolver = stub_resolver(inet: [{10, 0, 0, 5}])

      assert {:ok, [{10, 0, 0, 5}]} =
               SsrfProtection.resolve_reverse_upstream("app.internal", 80,
                 allowlist: ["app.internal"],
                 resolver: resolver
               )

      assert_received {:lookup, ~c"app.internal", :inet}
    end

    test "the metadata address is refused, allowlisted or not" do
      assert {:error, :metadata_service} =
               SsrfProtection.resolve_reverse_upstream("169.254.169.254", 80)

      assert {:error, :metadata_service} =
               SsrfProtection.resolve_reverse_upstream("169.254.169.254", 80,
                 allowlist: ["169.254.169.254"]
               )

      resolver = stub_resolver(inet: [{169, 254, 169, 254}])

      assert {:error, :metadata_service} =
               SsrfProtection.resolve_reverse_upstream("metadata.internal", 80,
                 allowlist: ["metadata.internal"],
                 resolver: resolver
               )

      v6 = stub_resolver(inet: [{10, 0, 0, 5}], inet6: [{0xFD00, 0x0EC2, 0, 0, 0, 0, 0, 0x0254}])

      assert {:error, :metadata_service} =
               SsrfProtection.resolve_reverse_upstream("metadata.internal", 80,
                 allowlist: ["metadata.internal"],
                 resolver: v6
               )
    end

    test "a link-local address is refused, allowlisted or not" do
      assert {:error, :link_local} = SsrfProtection.resolve_reverse_upstream("169.254.10.1", 80)

      assert {:error, :link_local} =
               SsrfProtection.resolve_reverse_upstream("169.254.10.1", 80,
                 allowlist: ["169.254.10.1"]
               )

      v6 = stub_resolver(inet: [{10, 0, 0, 5}], inet6: [{0xFE80, 0, 0, 0, 0, 0, 0, 1}])

      assert {:error, :link_local} =
               SsrfProtection.resolve_reverse_upstream("app.internal", 80,
                 allowlist: ["app.internal"],
                 resolver: v6
               )
    end

    test "one refused answer among allowed ones refuses an allowlisted name" do
      resolver = stub_resolver(inet: [{10, 0, 0, 5}, {169, 254, 169, 254}])

      assert {:error, :metadata_service} =
               SsrfProtection.resolve_reverse_upstream("app.internal", 80,
                 allowlist: ["app.internal"],
                 resolver: resolver
               )
    end

    test "a name that does not resolve is refused, allowlisted or not" do
      assert {:error, :dns_resolution_failed} =
               SsrfProtection.resolve_reverse_upstream("app.internal", 80,
                 allowlist: ["app.internal"],
                 resolver: stub_resolver([])
               )
    end

    test "an invalid port is refused before any lookup" do
      resolver = stub_resolver(inet: [{93, 184, 216, 34}])

      assert {:error, :invalid_port} =
               SsrfProtection.resolve_reverse_upstream("origin.example", 0, resolver: resolver)

      refute_received {:lookup, _host, _family}
    end
  end

  describe "check_reverse_upstream_literal/2" do
    test "a name is left to the dial" do
      assert :ok = SsrfProtection.check_reverse_upstream_literal("origin.example")
      assert :ok = SsrfProtection.check_reverse_upstream_literal("localhost")
    end

    test "a public address literal passes" do
      assert :ok = SsrfProtection.check_reverse_upstream_literal("93.184.216.34")
    end

    test "a loopback or private literal passes only when it is allowlisted" do
      assert {:error, :loopback_address} =
               SsrfProtection.check_reverse_upstream_literal("127.0.0.1")

      assert {:error, :private_ip} = SsrfProtection.check_reverse_upstream_literal("10.0.0.5")

      assert :ok =
               SsrfProtection.check_reverse_upstream_literal("127.0.0.1",
                 allowlist: ["127.0.0.1"]
               )
    end

    test "a short form of an address is read as the address the dial would reach" do
      assert {:error, :loopback_address} = SsrfProtection.check_reverse_upstream_literal("127.1")
    end

    test "a link-local or metadata literal never passes" do
      assert {:error, :metadata_service} =
               SsrfProtection.check_reverse_upstream_literal("169.254.169.254",
                 allowlist: ["169.254.169.254"]
               )

      assert {:error, :link_local} =
               SsrfProtection.check_reverse_upstream_literal("169.254.10.1",
                 allowlist: ["169.254.10.1"]
               )
    end
  end

  describe "connect_tcp/4" do
    test "dials the address it is given" do
      {:ok, listener} =
        :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

      {:ok, port} = :inet.port(listener)

      assert {:ok, socket} =
               SsrfProtection.connect_tcp([{127, 0, 0, 1}], port, [:binary, active: false], 1_000)

      assert {:ok, {{127, 0, 0, 1}, ^port}} = :inet.peername(socket)
      :gen_tcp.close(socket)
      :gen_tcp.close(listener)
    end
  end

  describe "dial/3" do
    test "tries the next address when one fails, and stops at the first that connects" do
      connect = fn address, _timeout ->
        send(self(), {:dialed, address})
        if address == {192, 0, 2, 2}, do: {:ok, :socket}, else: {:error, :econnrefused}
      end

      assert {:ok, :socket} =
               SsrfProtection.dial(
                 [{192, 0, 2, 1}, {192, 0, 2, 2}, {192, 0, 2, 3}],
                 1_000,
                 connect
               )

      assert_received {:dialed, {192, 0, 2, 1}}
      assert_received {:dialed, {192, 0, 2, 2}}
      refute_received {:dialed, _address}
    end

    test "answers the last error when every address fails" do
      connect = fn
        {192, 0, 2, 1}, _timeout -> {:error, :econnrefused}
        {192, 0, 2, 2}, _timeout -> {:error, :ehostunreach}
      end

      assert {:error, :ehostunreach} =
               SsrfProtection.dial([{192, 0, 2, 1}, {192, 0, 2, 2}], 1_000, connect)
    end

    test "one timeout covers all the addresses together" do
      # The first fails with most of the time left, so that a slow machine
      # still gets to the second, which uses up what it was given.
      connect = fn address, timeout ->
        send(self(), {:dialed, address, timeout})
        Process.sleep(if address == {192, 0, 2, 1}, do: 50, else: timeout + 1)
        {:error, :timeout}
      end

      assert {:error, :timeout} =
               SsrfProtection.dial(
                 [{192, 0, 2, 1}, {192, 0, 2, 2}, {192, 0, 2, 3}],
                 1_000,
                 connect
               )

      assert_received {:dialed, {192, 0, 2, 1}, 1_000}
      assert_received {:dialed, {192, 0, 2, 2}, second} when second <= 950
      refute_received {:dialed, {192, 0, 2, 3}, _timeout}
    end
  end

  # A resolver that answers from `answers` and reports every lookup to the
  # test process.
  defp stub_resolver(answers) do
    test = self()

    fn host, family ->
      send(test, {:lookup, host, family})

      case Keyword.get(answers, family, []) do
        [] -> {:error, :nxdomain}
        addresses -> {:ok, addresses}
      end
    end
  end
end
