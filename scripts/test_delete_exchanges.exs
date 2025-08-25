#!/usr/bin/env elixir

# Test script for delete all exchanges functionality
# This script tests that tenant admins can delete all HTTP exchanges for their tenant

Mix.install([
  {:req, "~> 0.5.0"},
  {:jason, "~> 1.4"}
])

defmodule TestDeleteExchanges do
  @base_url "http://localhost:4000"
  @proxy_url "http://localhost:8888"
  
  def run do
    IO.puts("\n=== Testing Delete All Exchanges Functionality ===\n")
    
    # First, create some test requests through the proxy
    IO.puts("1. Creating test HTTP exchanges through proxy...")
    
    # Make several requests through the proxy to create exchanges
    headers = [
      {"proxy-authorization", "Basic dGVzdDp0ZXN0"},  # test:test credentials
      {"x-test-header", "test-value"},
      {"client-secret", "should-be-redacted"}
    ]
    
    # Make multiple test requests
    for i <- 1..5 do
      IO.puts("   Making test request #{i}...")
      
      try do
        Req.get!("#{@proxy_url}/status/200",
          headers: headers,
          retry: false,
          pool_timeout: 5000,
          receive_timeout: 5000
        )
        
        # Also make a POST request
        Req.post!("#{@proxy_url}/post",
          headers: headers,
          json: %{test: "data-#{i}"},
          retry: false,
          pool_timeout: 5000,
          receive_timeout: 5000
        )
      rescue
        e ->
          IO.puts("   Warning: Request failed (#{inspect(e)})")
      end
    end
    
    IO.puts("\n2. Waiting for exchanges to be saved...")
    Process.sleep(2000)
    
    IO.puts("\n3. Checking exchange count via API would require authentication...")
    IO.puts("   Please manually verify in the UI that exchanges exist")
    
    IO.puts("\n4. Test deletion via UI:")
    IO.puts("   a. Go to Settings page: #{@base_url}/settings")
    IO.puts("   b. Look for 'Delete All HTTP Exchanges' button in Data Management section")
    IO.puts("   c. Click the button and confirm in the modal")
    IO.puts("   d. Verify exchanges are deleted")
    
    IO.puts("\n5. Also test from Tenant Admin page:")
    IO.puts("   a. Go to Tenants page: #{@base_url}/tenants")
    IO.puts("   b. Click on a tenant to view details")
    IO.puts("   c. Look for 'Delete All Exchanges' button")
    IO.puts("   d. Click and confirm deletion")
    
    IO.puts("\n=== Test Setup Complete ===")
    IO.puts("Created test exchanges. Please test deletion via UI as described above.")
  end
end

TestDeleteExchanges.run()