#!/usr/bin/env elixir

# Simple test to verify delete functionality

# Start the application
{:ok, _} = Application.ensure_all_started(:reactive_proxy)

IO.puts("\n=== Testing Delete All Exchanges Functionality ===\n")

# Count existing exchanges
try do
  exchanges = ReactiveProxy.Proxy.HttpExchange |> Ash.read!()
  count = Enum.count(exchanges)
  IO.puts("Current exchange count: #{count}")
  
  if count > 0 do
    IO.puts("\nThere are #{count} exchanges in the database.")
    IO.puts("\nYou can now test the delete functionality:")
    IO.puts("1. Go to Settings page: http://localhost:4000/settings")
    IO.puts("2. Look for 'Delete All HTTP Exchanges' button in Data Management section")
    IO.puts("3. Click the button and confirm in the modal")
    IO.puts("4. The exchanges should be deleted")
    
    IO.puts("\nOr test from Tenant Admin page:")
    IO.puts("1. Go to Tenants page: http://localhost:4000/tenants")
    IO.puts("2. Click on a tenant to view details")
    IO.puts("3. Look for 'Delete All Exchanges' button")
    IO.puts("4. Click and confirm deletion")
  else
    IO.puts("\nNo exchanges found in database.")
    IO.puts("Create some exchanges by making requests through the proxy first.")
    IO.puts("The proxy runs on port 8888 by default.")
  end
rescue
  e ->
    IO.puts("Error reading exchanges: #{inspect(e)}")
end

IO.puts("\n=== Test Complete ===")