#!/usr/bin/env elixir

# Test script to verify routing rule update works with JSONB fields
Mix.install([
  {:reactive_proxy, path: ".", env: :dev}
])

require Logger

Application.ensure_all_started(:reactive_proxy)

# Get or create a test user
admin_user = case ReactiveProxy.Accounts.User |> Ash.read_one!(filter: [is_super_admin: true]) do
  nil ->
    Logger.info("No admin user found, creating one...")
    ReactiveProxy.Accounts.User
    |> Ash.Changeset.for_create(:register_with_password, %{
      email: "test_admin@example.com",
      password: "Password123!",
      password_confirmation: "Password123!",
      is_super_admin: true
    })
    |> Ash.create!()

  user ->
    Logger.info("Using existing admin user: #{user.email}")
    user
end

# Get a tenant
tenant = case ReactiveProxy.Accounts.Tenant |> Ash.read_one!() do
  nil ->
    Logger.error("No tenant found!")
    System.halt(1)

  t ->
    Logger.info("Using tenant: #{t.name}")
    t
end

# Set the user's current tenant
admin_user = admin_user
  |> Ash.Changeset.for_update(:set_current_tenant, %{tenant_id: tenant.id})
  |> Ash.update!()

Logger.info("Creating a test routing rule...")

# Create a routing rule with JSONB fields
rule = ReactiveProxy.RoutingRules.RoutingRule
  |> Ash.Changeset.for_create(:create, %{
    tenant_id: tenant.id,
    name: "Test Rule #{System.unique_integer([:positive])}",
    description: "Test rule for update verification",
    host_pattern: "test.example.com",
    priority: 100,
    enabled: true,
    conditions: [
      %{"type" => "path", "pattern" => "/api/*", "operator" => "matches"}
    ],
    request_transformations: [
      %{"type" => "headers", "add" => %{"X-Test" => "true"}}
    ],
    response_transformations: [
      %{"type" => "headers", "add" => %{"X-Response" => "modified"}}
    ]
  }, actor: admin_user)
  |> Ash.create!()

Logger.info("Created rule: #{rule.name} (ID: #{rule.id})")

# Now try to update the rule with different JSONB data
Logger.info("Updating the routing rule...")

updated_rule = rule
  |> Ash.Changeset.for_update(:update, %{
    name: "Updated #{rule.name}",
    description: "Updated description",
    priority: 50,
    conditions: [
      %{"type" => "method", "value" => "POST"},
      %{"type" => "path", "pattern" => "/new/path/*", "operator" => "matches"}
    ],
    request_transformations: [
      %{"type" => "headers", "add" => %{"X-Updated" => "yes"}, "remove" => ["X-Old"]}
    ],
    response_transformations: []
  }, actor: admin_user)
  |> Ash.update!()

Logger.info("Successfully updated rule!")
Logger.info("  Name: #{updated_rule.name}")
Logger.info("  Priority: #{updated_rule.priority}")
Logger.info("  Conditions: #{inspect(updated_rule.conditions)}")
Logger.info("  Request Transformations: #{inspect(updated_rule.request_transformations)}")
Logger.info("  Response Transformations: #{inspect(updated_rule.response_transformations)}")

# Clean up
Logger.info("Cleaning up test rule...")
updated_rule
  |> Ash.destroy!(actor: admin_user)

Logger.info("Test completed successfully!")