#!/usr/bin/env elixir

# Automated test for routing rule retry_policy override
# This script creates a rule, tests it, and cleans up

# Change to project directory
File.cd!(Path.dirname(__DIR__))

# Ensure we're in the right directory
unless File.exists?("mix.exs") do
  IO.puts("❌ Error: Not in project directory")
  System.halt(1)
end

# Start the application dependencies
IO.puts("🔧 Loading application...")
{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto)

# Load config
Code.require_file("config/config.exs")
Code.require_file("config/dev.exs")

# Load the app modules
Mix.Task.run("loadpaths")
Mix.Task.run("compile")

# Start Repo
{:ok, _} = ReactiveProxy.Repo.start_link()

IO.puts("\n🧪 Testing Routing Rule Retry Policy Override\n")
IO.puts("=" |> String.duplicate(60))

# Configuration
proxy_url = "http://localhost:8888"
target_url = "http://localhost:9999/api/test-retry-#{System.system_time(:second)}"
tenant_id = "default"  # Assuming default tenant exists

IO.puts("\n📋 Test Configuration:")
IO.puts("  Proxy: #{proxy_url}")
IO.puts("  Target: #{target_url}")
IO.puts("  Tenant: #{tenant_id}")

# Step 1: Create routing rule with retry_policy override
IO.puts("\n🔧 Step 1: Creating routing rule...")

rule_attrs = %{
  tenant_id: tenant_id,
  name: "Test Retry Override - #{System.system_time(:second)}",
  host_pattern: "localhost:9999",
  description: "Test rule for retry_policy override",
  priority: 1,
  enabled: true,
  continue: false,
  conditions: [],
  request_transformations: [],
  response_transformations: [],
  metadata: %{
    "retry_policy" => "all_methods"
  }
}

# Create rule using Ash
rule =
  ReactiveProxy.RoutingRules.RoutingRule
  |> Ash.Changeset.for_create(:create, rule_attrs, authorize?: false)
  |> Ash.create!()

IO.puts("  ✅ Rule created (ID: #{rule.id})")
IO.puts("  Metadata: #{inspect(rule.metadata)}")

# Clear routing rule cache
ReactiveProxy.RoutingRules.clear_cache(tenant_id)
IO.puts("  ✅ Cache cleared")

# Step 2: Make POST request through proxy
IO.puts("\n🚀 Step 2: Making POST request...")
IO.puts("  POST #{target_url}")
IO.puts("  Expected: First request drops, proxy retries, second succeeds")

# Use curl to make the request
result = System.cmd("curl", [
  "-s",
  "-w", "\\n%{http_code}",
  "-X", "POST",
  "-x", proxy_url,
  target_url
], stderr_to_stdout: true)

case result do
  {output, 0} ->
    lines = String.split(output, "\n", trim: true)
    status_code = List.last(lines)
    body = Enum.take(lines, length(lines) - 1) |> Enum.join("\n")

    IO.puts("\n✅ Request completed!")
    IO.puts("  Status: #{status_code}")
    IO.puts("  Body: #{body}")

    if status_code in ["200", "201"] do
      # Try to parse the response to check attempt count
      case Jason.decode(body) do
        {:ok, %{"attempt" => attempt}} when attempt > 1 ->
          IO.puts("\n🎉 SUCCESS! POST was retried!")
          IO.puts("  ✅ Attempt ##{attempt} succeeded")
          IO.puts("  ✅ retry_policy override is working!")

        {:ok, data} ->
          IO.puts("\n⚠️  Response: #{inspect(data)}")
          IO.puts("  Request succeeded but cannot confirm retry")

        _ ->
          IO.puts("\n⚠️  Cannot parse response as JSON")
      end
    else
      IO.puts("\n❌ Request failed with status #{status_code}")
      IO.puts("  This suggests retry_policy override may not be working")
    end

  {output, exit_code} ->
    IO.puts("\n❌ Request failed!")
    IO.puts("  Exit code: #{exit_code}")
    IO.puts("  Output: #{output}")
end

# Step 3: Cleanup
IO.puts("\n🧹 Step 3: Cleaning up...")
Ash.destroy!(rule, authorize?: false)
ReactiveProxy.RoutingRules.clear_cache(tenant_id)
IO.puts("  ✅ Rule deleted and cache cleared")

IO.puts("\n" <> ("=" |> String.duplicate(60)))
IO.puts("✅ Test complete!\n")
