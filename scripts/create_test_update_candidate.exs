#!/usr/bin/env elixir

# Script to create a fake test update candidate for demonstration purposes
# Usage: mix run scripts/create_test_update_candidate.exs

alias ReactiveProxy.Testing.{Test, TestUpdateCandidate}
alias ReactiveProxy.Proxy.HttpExchange
alias ReactiveProxy.Accounts.Tenant

IO.puts("🔍 Creating a test update candidate for demonstration...")

# Get the first tenant
{:ok, tenants} = Ash.read(Tenant, authorize?: false)

tenant =
  case tenants do
    [tenant | _] ->
      IO.puts("✓ Using tenant: #{tenant.name} (#{tenant.id})")
      tenant

    [] ->
      IO.puts("❌ No tenants found. Please create a tenant first.")
      System.halt(1)
  end

# Get or create a mock test
{:ok, tests} =
  Test
  |> Ash.Query.filter(type == :mock and enabled == true)
  |> Ash.Query.limit(1)
  |> Ash.read(tenant: tenant.id, authorize?: false)

test =
  case tests do
    [test | _] ->
      IO.puts("✓ Using existing test: #{test.name} (#{test.id})")
      test

    [] ->
      IO.puts("📝 Creating a new demo test...")

      {:ok, test} =
        Test.create(
          %{
            tenant_id: tenant.id,
            name: "Demo API Test",
            description: "Demo test for staleness detection",
            type: :mock,
            enabled: true,
            priority: 100,
            status_code: 200,
            response_headers: %{"content-type" => "application/json"},
            response_text_body: Jason.encode!(%{
              "id" => 123,
              "name" => "John Doe",
              "email" => "john@example.com"
            }),
            url: "https://api.example.com/users/123",
            method: "GET"
          },
          tenant: tenant.id,
          authorize?: false
        )

      IO.puts("✓ Created test: #{test.name} (#{test.id})")
      test
  end

# Get or create a sample HTTP exchange
{:ok, exchanges} =
  HttpExchange
  |> Ash.Query.filter(method == "GET")
  |> Ash.Query.limit(1)
  |> Ash.read(tenant: tenant.id, authorize?: false)

exchange =
  case exchanges do
    [exchange | _] ->
      IO.puts("✓ Using existing exchange: #{exchange.url} (#{exchange.id})")
      exchange

    [] ->
      IO.puts("📝 Creating a demo exchange...")

      {:ok, exchange} =
        HttpExchange.create(
          %{
            tenant_id: tenant.id,
            url: "https://api.example.com/users/123",
            method: "GET",
            request_headers: %{"accept" => "application/json"},
            response_status_code: 200,
            response_headers: %{"content-type" => "application/json"},
            response_text_body: Jason.encode!(%{
              "id" => 123,
              "name" => "Jane Doe",
              "email" => "jane@example.com",
              "phone" => "+1234567890",
              "updated_at" => "2025-01-19T20:00:00Z"
            }),
            response_time_ms: 145,
            client_address: "127.0.0.1",
            timestamp: DateTime.utc_now()
          },
          tenant: tenant.id,
          authorize?: false
        )

      IO.puts("✓ Created exchange: #{exchange.url} (#{exchange.id})")
      exchange
  end

# Create the update candidate with a realistic diff
IO.puts("📊 Generating diff...")

diff_summary = %{
  "fields_added" => 2,
  "fields_changed" => 1,
  "fields_removed" => 0,
  "total_changes" => 3,
  "size_change_bytes" => 87
}

response_diff = """
{
  "id": 123,
- "name": "John Doe",
+ "name": "Jane Doe",
- "email": "john@example.com"
+ "email": "jane@example.com",
+ "phone": "+1234567890",
+ "updated_at": "2025-01-19T20:00:00Z"
}
"""

headers_diff = %{}

IO.puts("💾 Creating test update candidate...")

{:ok, candidate} =
  TestUpdateCandidate.create(
    %{
      tenant_id: tenant.id,
      test_id: test.id,
      exchange_id: exchange.id,
      similarity_score: 0.85,
      diff_summary: diff_summary,
      response_diff: response_diff,
      headers_diff: headers_diff,
      status_code_changed: false,
      detected_at: DateTime.utc_now()
    },
    tenant: tenant.id,
    authorize?: false
  )

IO.puts("✓ Created update candidate with #{Float.round(candidate.similarity_score * 100, 1)}% similarity")

# Update the test to mark it as having updates available
{:ok, _updated_test} =
  Test.update(test, %{update_available: true}, tenant: tenant.id, authorize?: false)

IO.puts("✓ Marked test as having updates available")

IO.puts("""

✅ Done! Test update candidate created successfully!

📋 Summary:
   Test: #{test.name}
   Exchange: #{exchange.url}
   Similarity: #{Float.round(candidate.similarity_score * 100, 1)}%
   Changes: #{diff_summary["fields_added"]} added, #{diff_summary["fields_changed"]} changed, #{diff_summary["fields_removed"]} removed

🌐 View it in the UI:
   1. Go to http://localhost:4000/tests
   2. Look for the test "#{test.name}"
   3. You should see a yellow "Update" badge
   4. Click to expand the row
   5. Scroll down to see the "Available Updates" section

🎯 Try the actions:
   - Click "View Diff" to see the placeholder message
   - Click "Apply Update" to update the test with the newer response
   - Click "Dismiss" to remove the update candidate
   - Click "Check Again" to manually trigger staleness check
""")
