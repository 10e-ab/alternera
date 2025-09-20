#!/usr/bin/env elixir

# Test script to verify routing rule conditions update through simulated UI operations
require Logger

# Get the first tenant and admin user
tenant = ReactiveProxy.Accounts.Tenant |> Ash.read_one!(authorize?: false)
admin_user = ReactiveProxy.Accounts.User
  |> Ash.Query.filter(is_super_admin == true)
  |> Ash.read_one!(authorize?: false)

if !tenant || !admin_user do
  Logger.error("No tenant or admin user found. Please ensure your database is seeded.")
  System.halt(1)
end

Logger.info("Using tenant: #{tenant.name} and admin user: #{admin_user.email}")

# Create a test routing rule with initial conditions
Logger.info("Creating a test routing rule with initial conditions...")

rule = ReactiveProxy.RoutingRules.RoutingRule
  |> Ash.Changeset.for_create(:create, %{
    tenant_id: tenant.id,
    name: "Test Conditions Rule #{System.unique_integer([:positive])}",
    description: "Testing condition updates",
    host_pattern: "*.test.com",
    priority: 50,
    enabled: true,
    conditions: [
      %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"},
      %{"type" => "method", "value" => "GET"}
    ],
    request_transformations: [],
    response_transformations: []
  }, actor: admin_user)
  |> Ash.create!()

Logger.info("Created rule: #{rule.name} with #{length(rule.conditions)} conditions")
Logger.info("Initial conditions: #{inspect(rule.conditions)}")

# Test 1: Add a new condition
Logger.info("\nTest 1: Adding a new condition...")

updated_rule = rule
  |> Ash.Changeset.for_update(:update, %{
    conditions: rule.conditions ++ [
      %{"type" => "headers", "name" => "Authorization", "pattern" => "Bearer *"}
    ]
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("After adding condition: #{length(updated_rule.conditions)} conditions")
Logger.info("Updated conditions: #{inspect(updated_rule.conditions)}")

# Test 2: Modify an existing condition
Logger.info("\nTest 2: Modifying existing conditions...")

modified_conditions = [
  %{"type" => "path", "pattern" => "/v2/api/*", "operator" => "matches"},  # Modified path
  %{"type" => "method", "value" => "POST"},  # Changed from GET to POST
  %{"type" => "headers", "name" => "Authorization", "pattern" => "Bearer *"}
]

updated_rule = updated_rule
  |> Ash.Changeset.for_update(:update, %{
    conditions: modified_conditions
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("After modifying: #{length(updated_rule.conditions)} conditions")
Logger.info("Modified conditions: #{inspect(updated_rule.conditions)}")

# Test 3: Remove a condition
Logger.info("\nTest 3: Removing a condition...")

updated_rule = updated_rule
  |> Ash.Changeset.for_update(:update, %{
    conditions: Enum.take(updated_rule.conditions, 2)  # Keep only first 2 conditions
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("After removing: #{length(updated_rule.conditions)} conditions")
Logger.info("Final conditions: #{inspect(updated_rule.conditions)}")

# Test 4: Clear all conditions
Logger.info("\nTest 4: Clearing all conditions...")

updated_rule = updated_rule
  |> Ash.Changeset.for_update(:update, %{
    conditions: []
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("After clearing: #{length(updated_rule.conditions)} conditions")

# Test 5: Complex update with conditions and transformations
Logger.info("\nTest 5: Complex update with conditions and transformations...")

updated_rule = updated_rule
  |> Ash.Changeset.for_update(:update, %{
    conditions: [
      %{"type" => "path", "pattern" => "/admin/*", "operator" => "matches"},
      %{"type" => "port", "value" => 443}
    ],
    request_transformations: [
      %{"type" => "headers", "add" => %{"X-Custom" => "value"}}
    ],
    response_transformations: [
      %{"type" => "headers", "remove" => ["Server"]}
    ]
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("Complex update completed:")
Logger.info("  Conditions: #{inspect(updated_rule.conditions)}")
Logger.info("  Request transformations: #{inspect(updated_rule.request_transformations)}")
Logger.info("  Response transformations: #{inspect(updated_rule.response_transformations)}")

# Clean up
Logger.info("\nCleaning up test rule...")
updated_rule |> Ash.destroy!(actor: admin_user)

Logger.info("\n✅ All condition update tests passed successfully!")