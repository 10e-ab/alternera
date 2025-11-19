#!/usr/bin/env elixir

# Script to verify demo staleness data was created
alias ReactiveProxy.Testing.{Test, TestUpdateCandidate}
alias ReactiveProxy.Accounts.Tenant

IO.puts("🔍 Verifying demo staleness data...")

# Get ACME tenant or first available
require Ash.Query
import Ash.Expr

tenant = case Tenant |> Ash.Query.filter(name == "ACME") |> Ash.read(authorize?: false) do
  {:ok, [tenant | _]} ->
    IO.puts("✓ Found tenant: #{tenant.name} (#{tenant.id})")
    tenant
  {:ok, []} ->
    case Ash.read(Tenant, authorize?: false) do
      {:ok, [first_tenant | _]} ->
        IO.puts("✓ Found tenant: #{first_tenant.name} (#{first_tenant.id})")
        first_tenant
      {:ok, []} ->
        IO.puts("❌ No tenants found")
        System.halt(1)
    end
end

# Check for tests with update_available flag
{:ok, tests_with_updates} =
  Test
  |> Ash.Query.for_read(:read, %{}, tenant: tenant.id)
  |> Ash.Query.filter(update_available == true)
  |> Ash.read(tenant: tenant.id, authorize?: false)

IO.puts("\n📊 Tests with updates available: #{length(tests_with_updates)}")

for test <- tests_with_updates do
  IO.puts("  - #{test.name} (#{test.id})")

  # Get update candidates for this test
  {:ok, candidates} =
    TestUpdateCandidate
    |> Ash.Query.for_read(:list_for_test, %{test_id: test.id}, tenant: tenant.id)
    |> Ash.read(tenant: tenant.id, authorize?: false)

  IO.puts("    Update candidates: #{length(candidates)}")

  for candidate <- candidates do
    score_pct = Float.round(candidate.similarity_score * 100, 1)
    IO.puts("      - Similarity: #{score_pct}%, Detected: #{candidate.detected_at}")
    IO.puts("        Pending: #{is_nil(candidate.applied_at) and is_nil(candidate.dismissed_at)}")
  end
end

if tests_with_updates == [] do
  IO.puts("\n⚠️  No tests with updates found. Demo data may not have been created.")
  IO.puts("   Try running: Code.eval_file(\"scripts/demo_staleness.exs\")")
else
  IO.puts("\n✅ Demo data verified successfully!")
  IO.puts("\n🌐 Next steps:")
  IO.puts("   1. Go to http://localhost:4000/tests")
  IO.puts("   2. Look for the \"Demo User API\" test with yellow \"Update\" badge")
  IO.puts("   3. Click to expand and see the update candidate")
end
