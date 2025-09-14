#!/usr/bin/env elixir

# Simple test script for the new :by_hosts action in PassthroughStats
# This test checks if the action compiles and is accessible

# Start the application
Application.ensure_all_started(:reactive_proxy)

require Logger

IO.puts("=== Testing PassthroughStats :by_hosts action ===")

# Test 1: Check if the action exists and compiles
IO.puts("\n1. Checking action definition...")
try do
  actions = ReactiveProxy.Proxy.PassthroughStats.__ash_config__()[:actions]
  by_hosts_action = Enum.find(actions, &(&1.name == :by_hosts))

  if by_hosts_action do
    IO.puts("✓ :by_hosts action found")
    IO.puts("  - Type: #{by_hosts_action.type}")
    IO.puts("  - Primary?: #{by_hosts_action.primary?}")
    IO.puts("  - Arguments: #{inspect(Enum.map(by_hosts_action.arguments, &(&1.name)))}")
    IO.puts("  - Pagination: #{inspect(by_hosts_action.pagination)}")
  else
    IO.puts("✗ :by_hosts action not found")
  end
rescue
  e -> IO.puts("Error accessing action config: #{inspect(e)}")
end

# Test 2: Check if the calculations exist
IO.puts("\n2. Checking calculations...")
try do
  calculations = ReactiveProxy.Proxy.PassthroughStats.__ash_config__()[:calculations]
  calculation_names = Enum.map(calculations, &(&1.name))

  expected_calculations = [:host_entries, :host_count, :total_bytes_transferred]

  for calc_name <- expected_calculations do
    if calc_name in calculation_names do
      calc = Enum.find(calculations, &(&1.name == calc_name))
      IO.puts("✓ #{calc_name} calculation found (type: #{inspect(calc.type)})")
    else
      IO.puts("✗ #{calc_name} calculation not found")
    end
  end
rescue
  e -> IO.puts("Error accessing calculation config: #{inspect(e)}")
end

# Test 3: Try to build a query (without executing)
IO.puts("\n3. Testing query building...")
try do
  # This should work even without data
  query = Ash.Query.for_read(ReactiveProxy.Proxy.PassthroughStats, :by_hosts, %{
    sort_by: :request_count,
    sort_order: :desc
  })

  if query do
    IO.puts("✓ Query built successfully")
    IO.puts("  - Resource: #{query.resource}")
    IO.puts("  - Action: #{query.action.name}")
    IO.puts("  - Arguments: #{inspect(query.arguments)}")
  end
rescue
  e -> IO.puts("Error building query: #{inspect(e)}")
end

# Test 4: Check if the code interface was added
IO.puts("\n4. Checking code interface...")
try do
  if function_exported?(ReactiveProxy.Proxy.PassthroughStats, :by_hosts!, 1) do
    IO.puts("✓ by_hosts!/1 function exported")
  else
    IO.puts("✗ by_hosts!/1 function not exported")
  end

  if function_exported?(ReactiveProxy.Proxy.PassthroughStats, :by_hosts!, 2) do
    IO.puts("✓ by_hosts!/2 function exported")
  else
    IO.puts("✗ by_hosts!/2 function not exported")
  end
rescue
  e -> IO.puts("Error checking function exports: #{inspect(e)}")
end

IO.puts("\n=== Test completed ===")
IO.puts("\nNote: This test only checks if the action is properly defined.")
IO.puts("To test with actual data, create some PassthroughStats records first.")

IO.puts("\nExample usage:")
IO.puts("  # Basic query (empty result if no data)")
IO.puts("  results = ReactiveProxy.Proxy.PassthroughStats.by_hosts!(%{})")
IO.puts("")
IO.puts("  # With arguments and pagination")
IO.puts("  results = ReactiveProxy.Proxy.PassthroughStats.by_hosts!(%{")
IO.puts("    sort_by: :request_count,")
IO.puts("    sort_order: :desc")
IO.puts("  }, page: [limit: 10, offset: 0])")