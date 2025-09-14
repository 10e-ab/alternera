#!/usr/bin/env elixir

# Test script for the new :by_hosts action in PassthroughStats

# Start the application
Application.ensure_all_started(:reactive_proxy)

alias ReactiveProxy.Proxy.PassthroughStats
alias ReactiveProxy.Proxy

# Create a test tenant if needed
tenant = ReactiveProxy.Accounts.create_tenant!("Test Tenant for Host Stats", %{
  domain: "test-host-stats.example.com"
})

# Create some test statistics with host data
test_stats = [
  %{
    tenant_id: tenant.id,
    period_start: DateTime.utc_now() |> DateTime.add(-3600, :second),
    period_end: DateTime.utc_now() |> DateTime.add(-3300, :second),
    stats_type: :http,
    request_count: 150,
    bytes_sent: 50000,
    bytes_received: 25000,
    top_hosts: %{
      "example.com" => 100,
      "api.example.com" => 30,
      "cdn.example.com" => 20
    },
    last_request_at: DateTime.utc_now() |> DateTime.add(-3300, :second),
    last_request_host: "example.com"
  },
  %{
    tenant_id: tenant.id,
    period_start: DateTime.utc_now() |> DateTime.add(-3300, :second),
    period_end: DateTime.utc_now() |> DateTime.add(-3000, :second),
    stats_type: :http,
    request_count: 200,
    bytes_sent: 75000,
    bytes_received: 40000,
    top_hosts: %{
      "example.com" => 120,
      "api.example.com" => 50,
      "new.example.com" => 30
    },
    last_request_at: DateTime.utc_now() |> DateTime.add(-3000, :second),
    last_request_host: "new.example.com"
  }
]

# Create the test statistics
IO.puts("Creating test statistics...")
created_stats =
  test_stats
  |> Enum.map(fn stat_data ->
    {:ok, stat} = Proxy.create(stat_data)
    stat
  end)

IO.puts("Created #{length(created_stats)} test statistics records")

# Test the new :by_hosts action
IO.puts("\n=== Testing :by_hosts action ===")

# Test 1: Basic query with default sorting
IO.puts("\n1. Basic query (default sort by last_request_at desc):")
try do
  results = PassthroughStats.by_hosts!(%{}, tenant: tenant.id)
  IO.puts("Found #{length(results)} records")

  results
  |> Enum.take(3)
  |> Enum.each(fn stat ->
    IO.puts("  - ID: #{stat.id}")
    IO.puts("    Last request: #{stat.last_request_at}")
    IO.puts("    Host entries: #{inspect(stat.host_entries)}")
    IO.puts("    Host count: #{stat.host_count}")
    IO.puts("    Request count: #{stat.request_count}")
    IO.puts("    Total bytes: #{stat.total_bytes_transferred}")
    IO.puts("")
  end)
rescue
  e -> IO.puts("Error: #{inspect(e)}")
end

# Test 2: Sort by request count
IO.puts("\n2. Sort by request count (desc):")
try do
  results = PassthroughStats.by_hosts!(%{
    sort_by: :request_count,
    sort_order: :desc
  }, tenant: tenant.id)

  IO.puts("Found #{length(results)} records")
  results
  |> Enum.take(2)
  |> Enum.each(fn stat ->
    IO.puts("  - Request count: #{stat.request_count}, Last request: #{stat.last_request_at}")
  end)
rescue
  e -> IO.puts("Error: #{inspect(e)}")
end

# Test 3: With pagination
IO.puts("\n3. With pagination (limit 1):")
try do
  results = PassthroughStats.by_hosts!(%{},
    tenant: tenant.id,
    page: [limit: 1, offset: 0]
  )

  IO.puts("Found #{length(results)} records (should be 1)")
  if length(results) > 0 do
    stat = List.first(results)
    IO.puts("  - ID: #{stat.id}")
    IO.puts("    Request count: #{stat.request_count}")
  end
rescue
  e -> IO.puts("Error: #{inspect(e)}")
end

# Clean up test data
IO.puts("\n=== Cleaning up test data ===")
created_stats
|> Enum.each(fn stat ->
  try do
    Proxy.destroy(stat)
    IO.puts("Deleted stat record #{stat.id}")
  rescue
    e -> IO.puts("Error deleting #{stat.id}: #{inspect(e)}")
  end
end)

try do
  ReactiveProxy.Accounts.destroy_tenant!(tenant)
  IO.puts("Deleted test tenant #{tenant.id}")
rescue
  e -> IO.puts("Error deleting tenant: #{inspect(e)}")
end

IO.puts("\nTest completed!")