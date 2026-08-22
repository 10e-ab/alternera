#!/usr/bin/env elixir

# Cleanup script to remove all test data created by integration tests
# This includes test tenant, proxy users, and exchanges
#
# Run from project root: elixir scripts/cleanup_test_data.exs

Mix.install([
  {:postgrex, ">= 0.0.0"}
])

defmodule TestDataCleanup do
  @test_tenant_name "integration_test_tenant"
  
  def run do
    IO.puts("\n🧹 Test Data Cleanup")
    IO.puts("=" <> String.duplicate("=", 50))
    IO.puts("This will delete:")
    IO.puts("  • Test tenant: #{@test_tenant_name}")
    IO.puts("  • All proxy users for this tenant")
    IO.puts("  • All tenant admins for this tenant") 
    IO.puts("  • All exchanges/requests/responses for this tenant")
    IO.puts("")
    
    IO.write("Do you want to continue? [y/N]: ")
    confirmation = IO.gets("") |> String.trim() |> String.downcase()
    
    unless confirmation in ["y", "yes"] do
      IO.puts("Cleanup cancelled.")
      System.halt(0)
    end
    
    IO.puts("")
    
    # Connect to database
    conn = get_db_conn()
    
    try do
      # Get tenant ID
      case get_tenant_id(conn, @test_tenant_name) do
        nil ->
          IO.puts("❌ Test tenant '#{@test_tenant_name}' not found")
          
        tenant_id ->
          IO.puts("Found tenant ID: #{format_uuid(tenant_id)}")
          IO.puts("")
          
          # Delete in correct order due to foreign key constraints
          
          # 1. Delete exchanges (and related requests/responses via cascade)
          delete_exchanges(conn, tenant_id)
          
          # 2. Delete proxy IP addresses
          delete_proxy_ip_addresses(conn, tenant_id)
          
          # 3. Delete proxy users
          delete_proxy_users(conn, tenant_id)
          
          # 4. Delete tenant users (admins)
          delete_tenant_users(conn, tenant_id)

          # 5. Delete routing rules — routing_rules.tenant_id is a foreign key
          #    with ON DELETE RESTRICT (rules are a tenant-deletion blocker),
          #    so the tenant delete below fails while any rule survives.
          delete_routing_rules(conn, tenant_id)

          # 6. Delete tenant
          delete_tenant(conn, tenant_id)
          
          IO.puts("")
          IO.puts(String.duplicate("=", 50))
          IO.puts("✅ Cleanup complete!")
      end
    after
      GenServer.stop(conn)
    end
  end
  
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
  
  defp get_tenant_id(conn, tenant_name) do
    query = "SELECT id FROM tenants WHERE name = $1"
    
    case Postgrex.query(conn, query, [tenant_name]) do
      {:ok, %{rows: [[tenant_id]]}} -> tenant_id
      {:ok, %{rows: []}} -> nil
      {:error, error} ->
        IO.puts("❌ Failed to query tenant: #{inspect(error)}")
        nil
    end
  end
  
  defp delete_exchanges(conn, tenant_id) do
    IO.write("  Deleting exchanges... ")
    
    # First count how many we're deleting
    count_query = "SELECT COUNT(*) FROM http_exchanges WHERE tenant_id = $1"
    
    count = case Postgrex.query(conn, count_query, [tenant_id]) do
      {:ok, %{rows: [[count]]}} -> count
      _ -> 0
    end
    
    if count > 0 do
      delete_query = "DELETE FROM http_exchanges WHERE tenant_id = $1"
      
      case Postgrex.query(conn, delete_query, [tenant_id]) do
        {:ok, %{num_rows: num}} ->
          IO.puts("✅ Deleted #{num} exchange(s)")
        {:error, error} ->
          IO.puts("❌ Failed: #{inspect(error)}")
      end
    else
      IO.puts("✅ No exchanges to delete")
    end
  end
  
  defp delete_proxy_ip_addresses(conn, tenant_id) do
    IO.write("  Deleting proxy IP addresses... ")
    
    delete_query = "DELETE FROM proxy_ip_addresses WHERE tenant_id = $1"
    
    case Postgrex.query(conn, delete_query, [tenant_id]) do
      {:ok, %{num_rows: 0}} ->
        IO.puts("✅ No IP addresses to delete")
      {:ok, %{num_rows: num}} ->
        IO.puts("✅ Deleted #{num} IP address(es)")
      {:error, error} ->
        IO.puts("❌ Failed: #{inspect(error)}")
    end
  end
  
  defp delete_proxy_users(conn, tenant_id) do
    IO.write("  Deleting proxy users... ")
    
    # First get the users for logging
    list_query = "SELECT username FROM proxy_users WHERE tenant_id = $1"
    
    users = case Postgrex.query(conn, list_query, [tenant_id]) do
      {:ok, %{rows: rows}} -> Enum.map(rows, fn [username] -> username end)
      _ -> []
    end
    
    if users != [] do
      delete_query = "DELETE FROM proxy_users WHERE tenant_id = $1"
      
      case Postgrex.query(conn, delete_query, [tenant_id]) do
        {:ok, %{num_rows: num}} ->
          IO.puts("✅ Deleted #{num} user(s): #{Enum.join(users, ", ")}")
        {:error, error} ->
          IO.puts("❌ Failed: #{inspect(error)}")
      end
    else
      IO.puts("✅ No proxy users to delete")
    end
  end
  
  defp delete_tenant_users(conn, tenant_id) do
    IO.write("  Deleting tenant admins... ")
    
    delete_query = "DELETE FROM tenant_users WHERE tenant_id = $1"
    
    case Postgrex.query(conn, delete_query, [tenant_id]) do
      {:ok, %{num_rows: 0}} ->
        IO.puts("✅ No tenant admins to delete")
      {:ok, %{num_rows: num}} ->
        IO.puts("✅ Deleted #{num} tenant admin(s)")
      {:error, error} ->
        IO.puts("❌ Failed: #{inspect(error)}")
    end
  end
  
  defp delete_routing_rules(conn, tenant_id) do
    IO.write("  Deleting routing rules... ")

    delete_query = "DELETE FROM routing_rules WHERE tenant_id = $1"

    case Postgrex.query(conn, delete_query, [tenant_id]) do
      {:ok, %{num_rows: 0}} ->
        IO.puts("✅ No routing rules to delete")
      {:ok, %{num_rows: num}} ->
        IO.puts("✅ Deleted #{num} routing rule(s)")
      {:error, error} ->
        IO.puts("❌ Failed: #{inspect(error)}")
    end
  end

  defp delete_tenant(conn, tenant_id) do
    IO.write("  Deleting tenant... ")
    
    delete_query = "DELETE FROM tenants WHERE id = $1"
    
    case Postgrex.query(conn, delete_query, [tenant_id]) do
      {:ok, %{num_rows: 1}} ->
        IO.puts("✅ Deleted tenant '#{@test_tenant_name}'")
      {:ok, %{num_rows: 0}} ->
        IO.puts("⚠️ Tenant was already deleted")
      {:error, error} ->
        IO.puts("❌ Failed: #{inspect(error)}")
    end
  end
  
  defp format_uuid(<<_::binary-16>> = uuid) do
    # Format binary UUID as string
    uuid
    |> Base.encode16(case: :lower)
    |> String.replace_prefix("", "")
    |> String.slice(0..7) <> "..."
  end
  
  defp format_uuid(uuid) when is_binary(uuid), do: String.slice(uuid, 0..7) <> "..."
end

# Pre-flight checks
IO.puts("\n🔍 Checking database connection...")

# Check database
case :gen_tcp.connect(~c"127.0.0.1", 5432, [:binary, active: false], 1000) do
  {:ok, socket} ->
    :gen_tcp.close(socket)
    IO.puts("✅ PostgreSQL is running")
  {:error, _} ->
    IO.puts("❌ Cannot connect to PostgreSQL on port 5432")
    System.halt(1)
end

# Run the cleanup
TestDataCleanup.run()