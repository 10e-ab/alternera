# Demo script to create test update candidates
# Run this in IEx console with: Code.eval_file("scripts/demo_staleness.exs")

alias ReactiveProxy.Testing.{Test, TestUpdateCandidate}
alias ReactiveProxy.Proxy.HttpExchange
alias ReactiveProxy.Accounts.Tenant

# Get ACME tenant or first available
require Ash.Query
import Ash.Expr

tenant = case Tenant |> Ash.Query.filter(name == "ACME") |> Ash.read(authorize?: false) do
  {:ok, [tenant | _]} ->
    IO.puts("✓ Using tenant: #{tenant.name} (#{tenant.id})")
    tenant
  {:ok, []} ->
    IO.puts("ACME tenant not found. Looking for any tenant...")
    case Ash.read(Tenant, authorize?: false) do
      {:ok, [first_tenant | _]} ->
        IO.puts("✓ Using tenant: #{first_tenant.name} (#{first_tenant.id})")
        first_tenant
      {:ok, []} ->
        IO.puts("❌ No tenants found in database. Please create a tenant first.")
        IO.puts("   You can do this via the web UI at http://localhost:4000")
        System.halt(1)
      {:error, error} ->
        IO.puts("❌ Error reading tenants: #{inspect(error)}")
        System.halt(1)
    end
  {:error, error} ->
    IO.puts("❌ Error querying tenants: #{inspect(error)}")
    System.halt(1)
end

# Get or create a test
require Ash.Query
{:ok, tests} = Test |> Ash.Query.for_read(:read, %{}, tenant: tenant.id) |> Ash.Query.limit(1) |> Ash.read(tenant: tenant.id, authorize?: false)

test = case tests do
  [test | _] -> test
  [] ->
    {:ok, test} = Test.create(%{
      tenant_id: tenant.id,
      name: "Demo User API",
      type: :mock,
      enabled: true,
      status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"id":123,"name":"John Doe","email":"john@example.com"}),
      url: "https://api.example.com/users/123",
      method: "GET"
    }, tenant: tenant.id, authorize?: false)
    test
end

# Get or create an exchange
{:ok, exchanges} = HttpExchange |> Ash.Query.for_read(:read, %{}, tenant: tenant.id) |> Ash.Query.limit(1) |> Ash.read(tenant: tenant.id, authorize?: false)

exchange = case exchanges do
  [ex | _] -> ex
  [] ->
    {:ok, ex} = HttpExchange.create(%{
      tenant_id: tenant.id,
      url: "https://api.example.com/users/123",
      method: "GET",
      response_status_code: 200,
      response_headers: %{"content-type" => "application/json"},
      response_text_body: ~s({"id":123,"name":"Jane Doe","email":"jane@example.com","phone":"+1234567890","updated_at":"2025-01-19T20:00:00Z"}),
      response_time_ms: 145,
      client_address: "127.0.0.1",
      timestamp: DateTime.utc_now()
    }, tenant: tenant.id, authorize?: false)
    ex
end

# Create update candidate
{:ok, _candidate} = TestUpdateCandidate.create(%{
  tenant_id: tenant.id,
  test_id: test.id,
  exchange_id: exchange.id,
  similarity_score: 0.85,
  diff_summary: %{"fields_added" => 2, "fields_changed" => 1, "fields_removed" => 0},
  response_diff: ~s({
  "id": 123,
- "name": "John Doe",
+ "name": "Jane Doe",
  "email": "jane@example.com",
+ "phone": "+1234567890",
+ "updated_at": "2025-01-19T20:00:00Z"
}),
  headers_diff: %{},
  status_code_changed: false,
  detected_at: DateTime.utc_now()
}, tenant: tenant.id, authorize?: false)

# Mark test as having updates
{:ok, _} = Test.update(test, %{update_available: true}, tenant: tenant.id, authorize?: false)

IO.puts """

✅ Demo data created!

Go to: http://localhost:4000/tests
Look for: "#{test.name}"
You'll see: Yellow "Update" badge

Expand the row to see the update candidate!
"""
