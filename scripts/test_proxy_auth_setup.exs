#!/usr/bin/env elixir

# Integration test that sets up a tenant and proxy user, then tests authentication
# This tests the full auth flow with different auth modes
#
# Run from project root: elixir scripts/test_proxy_auth_setup.exs

Mix.install([
  {:req, "~> 0.5"},
  {:bcrypt_elixir, "~> 3.0"},
  {:postgrex, ">= 0.0.0"},
  {:ecto, "~> 3.12"},
  {:ash, "~> 3.4"},
  {:ash_postgres, "~> 2.4"}
])

defmodule ProxyAuthSetupTest do
  @mock_server "http://localhost:9999"
  @test_ip "127.0.0.2"
  @proxy_port 8888
  
  def run do
    IO.puts("\n🔐 Proxy Authentication Setup Test")
    IO.puts("=" <> String.duplicate("=", 50))
    
    # Generate unique names for this test run
    timestamp = System.unique_integer([:positive])
    tenant_name = "test_tenant_#{timestamp}"
    username = "test_user_#{timestamp}"
    password = "test_pass_#{timestamp}"
    
    IO.puts("📝 Test Configuration:")
    IO.puts("   Tenant: #{tenant_name}")
    IO.puts("   User: #{username}")
    IO.puts("   Client IP: #{@test_ip}")
    IO.puts("")
    
    # Track resources for cleanup
    created_tenant_id = nil
    created_proxy_user_id = nil
    
    try do
      # Step 1: Create tenant using direct database insert
      IO.write("1. Creating tenant... ")
      tenant_id = create_tenant_direct(tenant_name)
      created_tenant_id = tenant_id
      IO.puts("✅ Created")
      
      # Step 2: Create proxy user with IP-only auth for 127.0.0.2
      IO.write("2. Creating proxy user with IP-only auth... ")
      proxy_user_id = create_proxy_user_direct(tenant_id, username, password, "ip_only", @test_ip)
      created_proxy_user_id = proxy_user_id
      IO.puts("✅ Created")
      
      # Force the proxy to reload its auth cache
      IO.write("   Refreshing proxy auth cache... ")
      refresh_proxy_cache()
      IO.puts("✅")
      
      # Give the cache time to update
      Process.sleep(2000)
      
      # Step 3: Test request with IP-only auth (should succeed)
      IO.write("3. Testing request with IP-only auth from #{@test_ip}... ")
      test_ip_only_auth()
      IO.puts("✅ Success - authenticated via IP")
      
      # Step 4: Update proxy user to IP+Basic auth
      IO.write("4. Updating proxy user to IP+Basic auth... ")
      update_proxy_user_auth_mode_direct(proxy_user_id, "ip_and_basic")
      IO.puts("✅ Updated to require IP+Basic")
      
      # Force cache refresh again
      IO.write("   Refreshing proxy auth cache... ")
      refresh_proxy_cache()
      IO.puts("✅")
      Process.sleep(2000)
      
      # Step 5: Test request without Basic auth (should fail)
      IO.write("5. Testing request without Basic auth... ")
      test_ip_basic_no_auth()
      IO.puts("✅ Correctly rejected (407)")
      
      # Step 6: Test request with Basic auth (should succeed)
      IO.write("6. Testing request with Basic auth... ")
      basic_auth = Base.encode64("#{username}:#{password}")
      test_ip_basic_with_auth(basic_auth)
      IO.puts("✅ Success - authenticated via IP+Basic")
      
      # Step 7: Test from different IP with Basic auth (should fail)
      IO.write("7. Testing from wrong IP (127.0.0.3) with Basic auth... ")
      test_wrong_ip_with_auth(basic_auth)
      IO.puts("✅ Correctly rejected (407)")
      
      IO.puts("\n" <> String.duplicate("=", 50))
      IO.puts("✅ All authentication tests passed!")
      
    rescue
      e ->
        IO.puts("❌ Test failed: #{Exception.message(e)}")
        IO.inspect(e, label: "Error details")
        reraise e, __STACKTRACE__
    after
      # Cleanup
      IO.puts("\n🧹 Cleaning up test data...")
      cleanup_resources_direct(created_tenant_id, created_proxy_user_id)
    end
  end
  
  # Direct database operations using Postgrex
  
  defp get_db_conn do
    config = [
      hostname: "localhost",
      username: "postgres",
      password: "postgres",
      database: "reactive_proxy_dev",
      port: 5432
    ]
    
    case Postgrex.start_link(config) do
      {:ok, conn} -> conn
      {:error, error} -> 
        raise "Failed to connect to database: #{inspect(error)}"
    end
  end
  
  defp create_tenant_direct(name) do
    conn = get_db_conn()
    
    query = """
    INSERT INTO tenants (id, name, inserted_at, updated_at)
    VALUES (gen_random_uuid(), $1, NOW(), NOW())
    RETURNING id
    """
    
    case Postgrex.query(conn, query, [name]) do
      {:ok, %{rows: [[tenant_id]]}} ->
        GenServer.stop(conn)
        tenant_id
      {:error, error} ->
        GenServer.stop(conn)
        raise "Failed to create tenant: #{inspect(error)}"
    end
  end
  
  defp create_proxy_user_direct(tenant_id, username, password, auth_mode, ip_allowlist) do
    conn = get_db_conn()
    
    # Hash the password
    hashed_password = Bcrypt.hash_pwd_salt(password)
    
    query = """
    INSERT INTO proxy_users (id, username, password_hash, auth_mode, allowed_ips, tenant_id, active, inserted_at, updated_at)
    VALUES (gen_random_uuid(), $1, $2, $3, $4, $5, true, NOW(), NOW())
    RETURNING id
    """
    
    case Postgrex.query(conn, query, [username, hashed_password, auth_mode, [ip_allowlist], tenant_id]) do
      {:ok, %{rows: [[proxy_user_id]]}} ->
        GenServer.stop(conn)
        proxy_user_id
      {:error, error} ->
        GenServer.stop(conn)
        raise "Failed to create proxy user: #{inspect(error)}"
    end
  end
  
  defp update_proxy_user_auth_mode_direct(proxy_user_id, new_auth_mode) do
    conn = get_db_conn()
    
    query = """
    UPDATE proxy_users
    SET auth_mode = $1, updated_at = NOW()
    WHERE id = $2
    """
    
    case Postgrex.query(conn, query, [new_auth_mode, proxy_user_id]) do
      {:ok, _} ->
        GenServer.stop(conn)
        :ok
      {:error, error} ->
        GenServer.stop(conn)
        raise "Failed to update proxy user: #{inspect(error)}"
    end
  end
  
  defp cleanup_resources_direct(tenant_id, proxy_user_id) do
    conn = get_db_conn()
    
    # Delete proxy user first (due to foreign key)
    if proxy_user_id do
      IO.write("  Deleting proxy user... ")
      case Postgrex.query(conn, "DELETE FROM proxy_users WHERE id = $1", [proxy_user_id]) do
        {:ok, _} -> IO.puts("✅")
        {:error, error} -> IO.puts("⚠️  Failed: #{inspect(error)}")
      end
    end
    
    # Delete tenant
    if tenant_id do
      IO.write("  Deleting tenant... ")
      case Postgrex.query(conn, "DELETE FROM tenants WHERE id = $1", [tenant_id]) do
        {:ok, _} -> IO.puts("✅")
        {:error, error} -> IO.puts("⚠️  Failed: #{inspect(error)}")
      end
    end
    
    GenServer.stop(conn)
    
    # Force cache refresh
    IO.write("  Refreshing auth cache... ")
    refresh_proxy_cache()
    IO.puts("✅")
  end
  
  defp refresh_proxy_cache do
    # Send a request that will trigger cache check
    # The 407 response is expected and will cause cache refresh
    try do
      Req.get!("http://localhost:9999/health",
        connect_options: [proxy: {:http, "127.0.0.254", @proxy_port, []}],
        retry: false,
        receive_timeout: 500
      )
    rescue
      _ -> :ok
    end
  end
  
  defp test_ip_only_auth do
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, @test_ip, @proxy_port, []}],
      retry: false
    )
    
    unless response.status == 200 do
      raise "Expected 200, got #{response.status}"
    end
  end
  
  defp test_ip_basic_no_auth do
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, @test_ip, @proxy_port, []}],
      retry: false
    )
    
    unless response.status == 407 do
      raise "Expected 407, got #{response.status}"
    end
  end
  
  defp test_ip_basic_with_auth(basic_auth) do
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, @test_ip, @proxy_port, []}],
      headers: [{"Proxy-Authorization", "Basic #{basic_auth}"}],
      retry: false
    )
    
    unless response.status == 200 do
      raise "Expected 200, got #{response.status}. Response: #{inspect(response.body)}"
    end
  end
  
  defp test_wrong_ip_with_auth(basic_auth) do
    response = Req.get!("#{@mock_server}/health",
      connect_options: [proxy: {:http, "127.0.0.3", @proxy_port, []}],
      headers: [{"Proxy-Authorization", "Basic #{basic_auth}"}],
      retry: false
    )
    
    unless response.status == 407 do
      raise "Expected 407, got #{response.status}"
    end
  end
end

# Pre-flight checks
IO.puts("\n🔍 Running pre-flight checks...")

# Check proxy
case :gen_tcp.connect(String.to_charlist("127.0.0.2"), 8888, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Proxy accessible from 127.0.0.2")
  {:error, _} ->
    IO.puts("❌ Cannot connect to proxy from 127.0.0.2")
    IO.puts("   Please ensure proxy is running and 127.0.0.2 is configured")
    IO.puts("   Run: sudo ifconfig lo0 alias 127.0.0.2 up")
    System.halt(1)
end

# Check 127.0.0.3 for wrong IP test
case :gen_tcp.connect(String.to_charlist("127.0.0.3"), 8888, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Proxy accessible from 127.0.0.3")
  {:error, _} ->
    IO.puts("⚠️  Cannot connect from 127.0.0.3 (wrong IP test will be skipped)")
end

# Check mock server
case :gen_tcp.connect(~c"127.0.0.1", 9999, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Mock server is running")
  {:error, _} ->
    IO.puts("❌ Mock server not running")
    IO.puts("   Run: elixir scripts/mock_server.exs")
    System.halt(1)
end

# Run the test
ProxyAuthSetupTest.run()