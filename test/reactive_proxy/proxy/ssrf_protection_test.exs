defmodule ReactiveProxy.Proxy.SsrfProtectionTest do
  use ExUnit.Case, async: true
  alias ReactiveProxy.Proxy.SsrfProtection

  describe "validate_connection/3 - Public IPs" do
    test "allows connection to public IPv4 addresses" do
      assert :ok = SsrfProtection.validate_connection("8.8.8.8", 80)
      assert :ok = SsrfProtection.validate_connection("1.1.1.1", 443)
      assert :ok = SsrfProtection.validate_connection("example.com", 80)
    end

    test "allows valid port numbers" do
      assert :ok = SsrfProtection.validate_connection("example.com", 80)
      assert :ok = SsrfProtection.validate_connection("example.com", 443)
      assert :ok = SsrfProtection.validate_connection("example.com", 8080)
      assert :ok = SsrfProtection.validate_connection("example.com", 65_535)
    end
  end

  describe "validate_connection/3 - SSRF Protection" do
    test "blocks loopback addresses (127.0.0.0/8)" do
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("127.0.0.1", 80)
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("127.0.0.2", 22)
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("127.1.1.1", 3000)

      assert {:error, :loopback_address} =
               SsrfProtection.validate_connection("127.255.255.255", 80)
    end

    test "blocks private IP ranges (RFC 1918)" do
      # 10.0.0.0/8
      assert {:error, :private_ip} = SsrfProtection.validate_connection("10.0.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("10.10.10.10", 22)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("10.255.255.255", 80)

      # 172.16.0.0/12
      assert {:error, :private_ip} = SsrfProtection.validate_connection("172.16.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("172.20.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("172.31.255.255", 80)

      # 192.168.0.0/16
      assert {:error, :private_ip} = SsrfProtection.validate_connection("192.168.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("192.168.1.1", 22)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("192.168.255.255", 80)
    end

    test "blocks AWS/cloud metadata service (169.254.169.254)" do
      assert {:error, :metadata_service} =
               SsrfProtection.validate_connection("169.254.169.254", 80)
    end

    test "blocks link-local addresses (169.254.0.0/16)" do
      assert {:error, :link_local} = SsrfProtection.validate_connection("169.254.1.1", 80)
      assert {:error, :link_local} = SsrfProtection.validate_connection("169.254.100.100", 80)
      assert {:error, :link_local} = SsrfProtection.validate_connection("169.254.255.255", 80)
    end

    test "blocks broadcast address" do
      assert {:error, :broadcast_address} =
               SsrfProtection.validate_connection("255.255.255.255", 80)
    end

    test "blocks multicast addresses (224.0.0.0/4)" do
      assert {:error, :multicast_address} = SsrfProtection.validate_connection("224.0.0.1", 80)

      assert {:error, :multicast_address} =
               SsrfProtection.validate_connection("239.255.255.255", 80)
    end

    test "blocks reserved addresses (240.0.0.0/4)" do
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("240.0.0.1", 80)

      assert {:error, :reserved_address} =
               SsrfProtection.validate_connection("255.255.255.254", 80)
    end
  end

  describe "validate_connection/3 - 0.0.0.0/8 (loopback reach)" do
    # Linux routes connect(0.0.0.0) to 127.0.0.1, so allowing this range is a
    # loopback reach that bypasses the 127/8 check entirely. Both the dotted
    # form and the short forms resolve through :inet.getaddrs/2.
    test "blocks 0.0.0.0 and the rest of 0.0.0.0/8" do
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("0.0.0.0", 5432)
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("0.0.0.0", 4000)
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("0.1.2.3", 80)
    end

    test "blocks the bare short form 0" do
      # "0" resolves to {0,0,0,0} — the same destination by a different spelling.
      assert {:error, reason} = SsrfProtection.validate_connection("0", 6379)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end
  end

  describe "validate_connection/3 - allocated-but-internal IPv4 ranges" do
    test "blocks carrier-grade NAT (100.64.0.0/10)" do
      assert {:error, :private_ip} = SsrfProtection.validate_connection("100.64.0.1", 80)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("100.127.255.255", 80)
    end

    test "allows 100.x just outside the CGNAT range" do
      assert :ok = SsrfProtection.validate_connection("100.63.255.255", 80)
      assert :ok = SsrfProtection.validate_connection("100.128.0.1", 80)
    end

    test "blocks IETF protocol assignments (192.0.0.0/24)" do
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("192.0.0.1", 80)
    end

    test "blocks benchmarking range (198.18.0.0/15)" do
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("198.18.0.1", 80)

      assert {:error, :reserved_address} =
               SsrfProtection.validate_connection("198.19.255.255", 80)
    end

    test "blocks documentation ranges (TEST-NET-1/2/3)" do
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("192.0.2.1", 80)
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("198.51.100.1", 80)
      assert {:error, :reserved_address} = SsrfProtection.validate_connection("203.0.113.1", 80)
    end

    test "still allows neighbouring public addresses" do
      assert :ok = SsrfProtection.validate_connection("192.0.1.1", 80)
      assert :ok = SsrfProtection.validate_connection("198.20.0.1", 80)
      assert :ok = SsrfProtection.validate_connection("203.0.114.1", 80)
    end
  end

  describe "validate_ip/1 via literals - IPv6 embedded and unspecified forms" do
    # These are literal-form checks. Whether a given literal is *reachable*
    # through validate_connection/3 depends on the resolver (resolve_host/1
    # fails closed when the A lookup fails), so each assertion accepts the
    # fail-closed outcome as well — the point is that none of them return :ok.
    test "blocks IPv4-mapped loopback (::ffff:127.0.0.1)" do
      assert {:error, reason} =
               SsrfProtection.validate_connection("::ffff:127.0.0.1", 5432)

      assert reason in [:loopback_address, :dns_resolution_failed]
    end

    test "blocks IPv4-mapped private and metadata addresses" do
      assert {:error, r1} = SsrfProtection.validate_connection("::ffff:10.0.0.1", 80)
      assert r1 in [:private_ip, :dns_resolution_failed]

      assert {:error, r2} = SsrfProtection.validate_connection("::ffff:169.254.169.254", 80)
      assert r2 in [:metadata_service, :dns_resolution_failed]
    end

    test "blocks the unspecified address (::)" do
      assert {:error, reason} = SsrfProtection.validate_connection("::", 80)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end

    test "blocks ::1, link-local and ULA" do
      assert {:error, r1} = SsrfProtection.validate_connection("::1", 80)
      assert r1 in [:loopback_address, :dns_resolution_failed]

      assert {:error, r2} = SsrfProtection.validate_connection("fe80::1", 80)
      assert r2 in [:link_local, :dns_resolution_failed]

      assert {:error, r3} = SsrfProtection.validate_connection("fc00::1", 80)
      assert r3 in [:private_ip, :dns_resolution_failed]
    end

    test "blocks NAT64-embedded loopback (64:ff9b::127.0.0.1)" do
      assert {:error, reason} = SsrfProtection.validate_connection("64:ff9b::7f00:1", 80)
      assert reason in [:loopback_address, :dns_resolution_failed]
    end
  end

  describe "validate_connection/3 - Port Validation" do
    test "blocks invalid port numbers" do
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", 0)
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", -1)
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", 65_536)
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", 100_000)
    end

    test "accepts port as string" do
      assert :ok = SsrfProtection.validate_connection("example.com", "80")
      assert :ok = SsrfProtection.validate_connection("example.com", "443")
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", "abc")
      assert {:error, :invalid_port} = SsrfProtection.validate_connection("example.com", "")
    end
  end

  describe "validate_connection/3 - Edge Cases" do
    test "allows connection to 172.15.x.x (just outside private range)" do
      assert :ok = SsrfProtection.validate_connection("172.15.255.255", 80)
    end

    test "allows connection to 172.32.x.x (just outside private range)" do
      assert :ok = SsrfProtection.validate_connection("172.32.0.1", 80)
    end

    test "blocks hostname that resolves to private IP (localhost)" do
      # This test might be environment-dependent
      # localhost usually resolves to 127.0.0.1
      result = SsrfProtection.validate_connection("localhost", 80)

      assert result == {:error, :loopback_address} or
               result == {:error, :dns_resolution_failed}
    end
  end

  describe "validate_connection/3 - Real-world Attack Scenarios" do
    test "prevents SSRF to internal database" do
      # Attacker trying to access internal PostgreSQL
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("127.0.0.1", 5432)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("10.0.0.5", 5432)
    end

    test "prevents SSRF to AWS metadata service" do
      # Attacker trying to steal AWS credentials
      assert {:error, :metadata_service} =
               SsrfProtection.validate_connection("169.254.169.254", 80)
    end

    test "prevents internal network scanning" do
      # Attacker trying to scan internal network
      assert {:error, :private_ip} = SsrfProtection.validate_connection("192.168.1.1", 22)
      assert {:error, :private_ip} = SsrfProtection.validate_connection("192.168.1.100", 80)
    end

    test "prevents access to internal APIs" do
      # Attacker trying to access internal API server
      assert {:error, :private_ip} = SsrfProtection.validate_connection("10.0.0.100", 8080)
      assert {:error, :loopback_address} = SsrfProtection.validate_connection("127.0.0.1", 3000)
    end
  end
end
