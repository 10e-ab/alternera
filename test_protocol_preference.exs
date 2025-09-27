#!/usr/bin/env elixir

require Ash.Query

IO.puts("\n=== Testing HTTP Protocol Preference Settings ===\n")

# Check if tenant exists
query =
  ReactiveProxy.Accounts.Tenant
  |> Ash.Query.filter(name == ^"Protocol Test Tenant")
  |> Ash.Query.limit(1)

tenant =
  case Ash.read(query, authorize?: false) do
    {:ok, [existing_tenant | _]} ->
      IO.puts("Using existing test tenant: #{existing_tenant.id}")
      existing_tenant

    _ ->
      # Create test tenant
      case ReactiveProxy.Accounts.Tenant.create(
             %{
               name: "Protocol Test Tenant"
             },
             authorize?: false
           ) do
        {:ok, new_tenant} ->
          IO.puts("Created new test tenant: #{new_tenant.id}")
          new_tenant

        {:error, error} ->
          IO.puts("Failed to create tenant: #{inspect(error)}")
          exit(:error)
      end
  end

# Test 1: Default (auto) mode
IO.puts("\n1. Testing AUTO mode (default)...")
IO.puts("   Current protocol preference: #{tenant.protocol_preference || :auto}")

{:ok, response} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://httpbin.org/status/200",
    [],
    nil,
    tenant_id: tenant.id
  )

protocol = get_in(response.private, [:protocol_version]) || "Unknown"
IO.puts("   Response protocol: #{protocol}")

# Test 2: Force HTTP/1.1
IO.puts("\n2. Testing FORCED HTTP/1.1...")

{:ok, updated_tenant} =
  ReactiveProxy.Accounts.Tenant.update(
    tenant,
    %{protocol_preference: :http1},
    authorize?: false
  )

# Update the cache
ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, updated_tenant)
:timer.sleep(100)

IO.puts("   Updated protocol preference to: #{updated_tenant.protocol_preference}")

{:ok, response} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://httpbin.org/status/201",
    [],
    nil,
    tenant_id: tenant.id
  )

protocol = get_in(response.private, [:protocol_version]) || "Unknown"
IO.puts("   Response protocol: #{protocol}")

# Test 3: Prefer HTTP/2
IO.puts("\n3. Testing PREFER HTTP/2...")

{:ok, updated_tenant} =
  ReactiveProxy.Accounts.Tenant.update(
    tenant,
    %{protocol_preference: :http2},
    authorize?: false
  )

# Update the cache
ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, updated_tenant)
:timer.sleep(100)

IO.puts("   Updated protocol preference to: #{updated_tenant.protocol_preference}")

{:ok, response} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://httpbin.org/status/202",
    [],
    nil,
    tenant_id: tenant.id
  )

protocol = get_in(response.private, [:protocol_version]) || "Unknown"
IO.puts("   Response protocol: #{protocol}")

# Test 4: Test with a known HTTP/2 endpoint (Google)
IO.puts("\n4. Testing HTTP/2 with Google (known HTTP/2 support)...")

{:ok, response} =
  ReactiveProxy.Proxy.HttpClientAdapter.request(
    :get,
    "https://www.google.com/",
    [],
    nil,
    tenant_id: tenant.id
  )

protocol = get_in(response.private, [:protocol_version]) || "Unknown"
multiplexed = get_in(response.private, [:http2_multiplexed]) || false
IO.puts("   Response protocol: #{protocol}")
IO.puts("   HTTP/2 Multiplexed: #{multiplexed}")

# Reset to auto mode
IO.puts("\n5. Resetting to AUTO mode...")

{:ok, updated_tenant} =
  ReactiveProxy.Accounts.Tenant.update(
    tenant,
    %{protocol_preference: :auto},
    authorize?: false
  )

ReactiveProxy.SettingsCache.update_tenant_settings(tenant.id, updated_tenant)
IO.puts("   Reset protocol preference to: #{updated_tenant.protocol_preference}")

# Check database for recorded exchanges
IO.puts("\n📊 Checking recorded exchanges...")
# Wait for recordings
:timer.sleep(2000)

query = """
SELECT url, protocol_version, status_code
FROM http_exchanges
WHERE tenant_id::text = $1
ORDER BY created_at DESC
LIMIT 5
"""

case ReactiveProxy.Repo.query(query, [to_string(tenant.id)]) do
  {:ok, %{rows: rows}} ->
    IO.puts("\nRecent requests:")

    Enum.each(rows, fn [url, protocol, status] ->
      IO.puts("  #{status} - #{protocol || "Unknown"} - #{url}")
    end)

  {:error, error} ->
    IO.puts("Database error: #{inspect(error)}")
end

IO.puts("\n✅ Protocol preference testing complete!")
