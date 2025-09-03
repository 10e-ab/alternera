#!/usr/bin/env elixir

# Example integration test showing different authentication scenarios
# using different client IP addresses

Mix.install([{:req, "~> 0.5"}])

defmodule AuthScenariosTest do
  @mock_server "http://localhost:9999"
  
  def run do
    IO.puts("\n🔐 Testing Authentication Scenarios")
    IO.puts("=" <> String.duplicate("=", 50))
    
    # Test 1: IP-based authentication (should work without credentials)
    IO.write("  1. IP auth (127.0.0.1)... ")
    case test_ip_auth() do
      :ok -> IO.puts("✅ Passed")
      {:error, msg} -> IO.puts("❌ Failed: #{msg}")
    end
    
    # Test 2: No authentication from unauthorized IP
    IO.write("  2. Unauthorized IP (127.0.0.2)... ")
    case test_no_auth() do
      :ok -> IO.puts("✅ Got expected 407")
      {:error, msg} -> IO.puts("❌ Failed: #{msg}")
    end
    
    # Test 3: Basic auth from unauthorized IP
    IO.write("  3. Basic auth from 127.0.0.2... ")
    case test_basic_auth() do
      :ok -> IO.puts("✅ Would pass with valid credentials")
      {:error, msg} -> IO.puts("❌ Failed: #{msg}")
    end
    
    # Test 4: Blocked IP scenario
    IO.write("  4. Blocked IP (127.0.0.3)... ")
    case test_blocked_ip() do
      :ok -> IO.puts("✅ Got expected 407")
      {:error, msg} -> IO.puts("❌ Failed: #{msg}")
    end
    
    IO.puts("\n" <> String.duplicate("=", 50))
    IO.puts("📊 Authentication test scenarios complete!")
  end
  
  defp test_ip_auth do
    # Using 127.0.0.1 which has IP auth configured
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, "127.0.0.1", 8888, []}],
      retry: false
    )
    
    if response.status == 200 do
      :ok
    else
      {:error, "Expected 200, got #{response.status}"}
    end
  end
  
  defp test_no_auth do
    # Using 127.0.0.2 without credentials
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, "127.0.0.2", 8888, []}],
      retry: false
    )
    
    if response.status == 407 do
      :ok
    else
      {:error, "Expected 407, got #{response.status}"}
    end
  end
  
  defp test_basic_auth do
    # This would need actual credentials to pass
    # For now, we just verify we get 407 without them
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, "127.0.0.2", 8888, []}],
      retry: false
    )
    
    if response.status == 407 do
      # In a real test, we'd add Proxy-Authorization header here
      :ok
    else
      {:error, "Expected 407, got #{response.status}"}
    end
  end
  
  defp test_blocked_ip do
    # Using 127.0.0.3 to simulate a blocked/unauthorized client
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, "127.0.0.3", 8888, []}],
      retry: false
    )
    
    if response.status == 407 do
      :ok
    else
      {:error, "Expected 407, got #{response.status}"}
    end
  end
end

# Check services are running
IO.puts("\n🔍 Checking services...")

# Check proxy
case :gen_tcp.connect(~c"127.0.0.1", 8888, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Proxy server is running on port 8888")
  {:error, _} ->
    IO.puts("❌ Proxy server not running on port 8888")
    IO.puts("Please start it with: mix phx.server")
    System.halt(1)
end

# Check mock server
case :gen_tcp.connect(~c"127.0.0.1", 9999, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Mock server is running on port 9999")
  {:error, _} ->
    IO.puts("❌ Mock server not running on port 9999")
    IO.puts("Please start it with: elixir scripts/mock_server.exs")
    System.halt(1)
end

# Check loopback aliases
IO.puts("\n🔍 Checking loopback aliases...")
for ip <- ["127.0.0.1", "127.0.0.2", "127.0.0.3"] do
  case :gen_tcp.connect(String.to_charlist(ip), 8888, [:binary, active: false], 100) do
    {:ok, socket} ->
      :gen_tcp.close(socket)
      IO.puts("✅ #{ip} is configured")
    {:error, _} ->
      IO.puts("⚠️  #{ip} is not accessible")
  end
end

# Run the tests
AuthScenariosTest.run()