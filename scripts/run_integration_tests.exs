#!/usr/bin/env elixir

# Integration test suite for ReactiveProxy
# Requires the proxy server to be running on port 8888
# Will automatically start the mock server on port 9999 if not running

Mix.install([{:req, "~> 0.5"}])

defmodule IntegrationTests do
  # Get test client IP from environment or use default
  # Can be overridden with TEST_CLIENT_IP environment variable
  @test_client_ip System.get_env("TEST_CLIENT_IP", "127.0.0.2")
  @proxy_opts [proxy: {:http, @test_client_ip, 8888, []}]
  @mock_server_host "localhost:9999"
  @mock_server_port 9999
  
  def get_test_client_ip do
    @test_client_ip
  end
  
  def get_proxy_opts do
    # Check if we had to fall back to 127.0.0.1
    Process.get(:proxy_opts, @proxy_opts)
  end
  
  def run do
    IO.puts("\n🧪 ReactiveProxy Integration Test Suite")
    IO.puts("=" <> String.duplicate("=", 50))
    IO.puts("🌐 Client IP: #{get_test_client_ip()}")
    
    results = [
      run_test("Basic GET request", &test_basic_get/0),
      run_test("POST with JSON body", &test_post_json/0),
      run_test("Different HTTP methods", &test_http_methods/0),
      run_test("404 error handling", &test_404_error/0),
      run_test("Non-existent domain", &test_nonexistent_domain/0),
      run_test("Connection refused", &test_connection_refused/0),
      run_test("Query parameters", &test_query_params/0),
      run_test("Custom headers", &test_custom_headers/0),
      run_test("Status codes", &test_status_codes/0),
      run_test("Large response (>64KB no truncation)", &test_large_response/0),
      run_test("Delayed response", &test_delayed_response/0)
    ]
    
    passed = Enum.count(results, & &1 == :passed)
    failed = Enum.count(results, & &1 == :failed)
    
    IO.puts("\n" <> String.duplicate("=", 50))
    IO.puts("📊 Test Results: #{passed} passed, #{failed} failed")
    
    if failed > 0 do
      IO.puts("❌ Some tests failed")
      System.halt(1)
    else
      IO.puts("✅ All tests passed!")
    end
  end
  
  defp run_test(name, test_fn) do
    IO.write("  #{name}... ")
    
    try do
      test_fn.()
      IO.puts("✅")
      :passed
    rescue
      e ->
        IO.puts("❌")
        IO.puts("    Error: #{Exception.message(e)}")
        :failed
    end
  end
  
  # Test implementations
  
  defp test_basic_get do
    response = Req.get!("http://#{@mock_server_host}/get", 
      connect_options: get_proxy_opts(),
      headers: [{"User-Agent", "IntegrationTest/1.0"}]
    )
    
    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end
    
    # Verify the echo response contains our headers
    unless response.body["headers"]["user-agent"] == "IntegrationTest/1.0" do
      raise "Headers not passed correctly through proxy"
    end
  end
  
  defp test_post_json do
    response = Req.post!("http://#{@mock_server_host}/post",
      json: %{test: "data", value: 123},
      connect_options: get_proxy_opts()
    )
    
    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end
    
    # Verify the echo back
    unless response.body["json"]["test"] == "data" do
      raise "POST body not echoed correctly"
    end
  end
  
  defp test_http_methods do
    methods = [:get, :post, :put, :patch, :delete]

    for method <- methods do
      url = "http://#{@mock_server_host}/#{method}"

      response = case method do
        :get -> Req.get!(url, connect_options: get_proxy_opts(), retry: false)
        :post -> Req.post!(url, body: "test", connect_options: get_proxy_opts(), retry: false)
        :put -> Req.put!(url, body: "test", connect_options: get_proxy_opts(), retry: false)
        :patch -> Req.patch!(url, body: "test", connect_options: get_proxy_opts(), retry: false)
        :delete -> Req.delete!(url, connect_options: get_proxy_opts(), retry: false)
      end

      unless response.status == 200 do
        raise "Method #{method} failed with status #{response.status}"
      end

      # Verify the method was correctly passed
      unless String.upcase(to_string(method)) == response.body["method"] do
        raise "Method #{method} not correctly passed through proxy (got: #{inspect(response.body["method"])})"
      end
    end
  end
  
  defp test_404_error do
    response = Req.get!("http://#{@mock_server_host}/status/404",
      connect_options: get_proxy_opts()
    )
    
    unless response.status == 404 do
      raise "Expected status 404, got #{response.status}"
    end
  end
  
  defp test_nonexistent_domain do
    # This should return a 502 Bad Gateway
    response = Req.get!("http://this-domain-definitely-does-not-exist-99999.com/test",
      connect_options: get_proxy_opts(),
      retry: false,
      receive_timeout: 2000
    )

    unless response.status == 502 do
      raise "Expected status 502 for non-existent domain, got #{response.status}"
    end

    unless response.body =~ ":nxdomain" do
      raise "Expected DNS resolution error message (got: #{inspect(response.body)})"
    end
  end
  
  defp test_connection_refused do
    # Port 54321 is unlikely to be open - should return 502
    response = Req.get!("http://localhost:54321/test",
      connect_options: get_proxy_opts(),
      retry: false,
      receive_timeout: 1000
    )

    unless response.status == 502 do
      raise "Expected status 502 for connection refused, got #{response.status}"
    end

    unless response.body =~ ":econnrefused" do
      raise "Expected connection refused error message (got: #{inspect(response.body)})"
    end
  end
  
  defp test_query_params do
    response = Req.get!("http://#{@mock_server_host}/get?foo=bar&test=123",
      connect_options: get_proxy_opts()
    )
    
    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end
    
    # Verify query params were passed through
    unless response.body["args"]["foo"] == "bar" do
      raise "Query parameters not passed correctly"
    end
  end
  
  defp test_custom_headers do
    test_id = "test-#{System.unique_integer([:positive])}"
    
    response = Req.get!("http://#{@mock_server_host}/headers",
      connect_options: get_proxy_opts(),
      headers: [
        {"X-Test-ID", test_id},
        {"X-Custom-Header", "custom-value"}
      ]
    )
    
    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end
    
    # Verify headers were passed through
    headers = response.body["headers"]
    unless headers["x-test-id"] == test_id do
      raise "Custom headers not passed correctly"
    end
  end
  
  defp test_status_codes do
    # Test various status codes
    codes = [200, 201, 400, 401, 403, 404, 500, 502, 503]
    
    for code <- codes do
      response = Req.get!("http://#{@mock_server_host}/status/#{code}",
        connect_options: get_proxy_opts(),
        retry: false  # Don't retry on error status codes
      )
      
      unless response.status == code do
        raise "Expected status #{code}, got #{response.status}"
      end
    end
  end
  
  defp test_large_response do
    # Test with a 100KB response to ensure responses >64KB are fully transmitted
    # This catches the bug where responses between 64KB-1MB were truncated
    response = Req.get!("http://#{@mock_server_host}/large/100",
      connect_options: get_proxy_opts(),
      receive_timeout: 5000
    )

    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end

    unless response.body["size_kb"] == 100 do
      raise "Large response metadata incorrect"
    end

    # CRITICAL: Verify the full response body was received, not truncated at 64KB
    # The data field contains base64 encoded random bytes (100KB * 1024 bytes * 4/3 for base64)
    expected_data_size = 100 * 1024
    actual_data = response.body["data"]
    actual_decoded_size = byte_size(Base.decode64!(actual_data))

    unless actual_decoded_size == expected_data_size do
      raise "Response truncated! Expected #{expected_data_size} bytes, got #{actual_decoded_size} bytes"
    end

    # Verify the entire JSON response wasn't truncated
    full_body_size = byte_size(Jason.encode!(response.body))
    unless full_body_size > 100_000 do
      raise "Response body appears truncated (size: #{full_body_size} bytes)"
    end
  end
  
  defp test_delayed_response do
    # Test with a 500ms delay
    start_time = System.monotonic_time(:millisecond)
    
    response = Req.get!("http://#{@mock_server_host}/delay/500",
      connect_options: get_proxy_opts(),
      receive_timeout: 2000
    )
    
    elapsed = System.monotonic_time(:millisecond) - start_time
    
    unless response.status == 200 do
      raise "Expected status 200, got #{response.status}"
    end
    
    unless elapsed >= 500 do
      raise "Delay not respected, elapsed: #{elapsed}ms"
    end
  end
  
  def start_mock_server do
    # Check if mock server script exists
    mock_server_path = Path.join([File.cwd!(), "scripts", "mock_server.exs"])
    
    unless File.exists?(mock_server_path) do
      IO.puts("❌ Mock server script not found at: #{mock_server_path}")
      System.halt(1)
    end
    
    IO.puts("🚀 Starting mock server on port #{@mock_server_port}...")
    
    # Start the mock server as a background process
    port = Port.open({:spawn, "elixir #{mock_server_path}"}, [
      :binary,
      :exit_status,
      :hide,
      :use_stdio,
      :stderr_to_stdout
    ])
    
    # Wait for the server to start (checking every 100ms, up to 5 seconds)
    wait_for_server(@mock_server_port, 50)
    
    port
  end
  
  defp wait_for_server(_port, 0) do
    IO.puts("❌ Mock server failed to start within timeout")
    System.halt(1)
  end
  
  defp wait_for_server(port, retries) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 100) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        IO.puts("✅ Mock server started successfully")
      {:error, _} ->
        Process.sleep(100)
        wait_for_server(port, retries - 1)
    end
  end
end

# Get the test client IP
test_client_ip = IntegrationTests.get_test_client_ip()

# Check if proxy is accessible
IO.puts("\n🔍 Checking proxy server on port 8888...")
IO.puts("📍 Using test client IP: #{test_client_ip}")

# Try to connect using the test client IP
case :gen_tcp.connect(String.to_charlist(test_client_ip), 8888, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Proxy server is accessible from #{test_client_ip}:8888")
    
  {:error, reason} ->
    # If test IP fails, try localhost as fallback
    IO.puts("⚠️  Cannot connect to proxy via #{test_client_ip}: #{reason}")
    IO.puts("    Trying localhost as fallback...")
    
    case :gen_tcp.connect(~c"127.0.0.1", 8888, [:binary, active: false], 1000) do
      {:ok, socket} ->
        :gen_tcp.close(socket)
        IO.puts("⚠️  Proxy is running but not accessible from #{test_client_ip}")
        IO.puts("\nTo use a different client IP for testing, run:")
        IO.puts("  bash integration_tests/support/setup_test_network.sh")
        IO.puts("\nContinuing with 127.0.0.1 (limited auth testing)...")
        # Override the module attribute by updating the proxy opts
        Process.put(:proxy_opts, [proxy: {:http, "127.0.0.1", 8888, []}])
      
      {:error, _} ->
        IO.puts("❌ Cannot connect to proxy on port 8888")
        IO.puts("\nPlease start the proxy server with:")
        IO.puts("  mix phx.server")
        System.halt(1)
    end
end

# Check if mock server is running, start it if not
IO.puts("🔍 Checking mock server on port 9999...")
mock_server_port = case :gen_tcp.connect(~c"127.0.0.1", 9999, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ Mock server is already running")
    nil
    
  {:error, _reason} ->
    IO.puts("⚠️  Mock server not running, starting it now...")
    IntegrationTests.start_mock_server()
end

# Set up cleanup handler if we started the mock server
if mock_server_port do
  # Trap exit signals to clean up the mock server
  Process.flag(:trap_exit, true)
  
  # Register cleanup
  spawn(fn ->
    ref = Process.monitor(self())
    receive do
      {:DOWN, ^ref, _, _, _} ->
        Port.close(mock_server_port)
    end
  end)
end

# Run the tests
try do
  IntegrationTests.run()
after
  # Clean up the mock server if we started it
  if mock_server_port do
    IO.puts("\n🧹 Stopping mock server...")
    Port.close(mock_server_port)
  end
end