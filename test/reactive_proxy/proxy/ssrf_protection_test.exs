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
