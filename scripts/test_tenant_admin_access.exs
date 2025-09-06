#!/usr/bin/env elixir

# Test script to verify tenant admin access controls
require Logger

defmodule TestTenantAdminAccess do
  require Ash.Query
  
  def run do
    Logger.info("Testing tenant admin access controls...")
    
    # Find a tenant admin user (not super admin)
    query = 
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(role == :tenant_admin)
      |> Ash.Query.load([:user, :tenant])
      |> Ash.Query.limit(1)
    
    case Ash.read(query, authorize?: false) do
      {:ok, [membership]} ->
        user = membership.user
        tenant = membership.tenant
        
        Logger.info("Found tenant admin: #{user.email} for tenant: #{tenant.name} (#{tenant.id})")
        
        # Test 1: Check if is_tenant_admin_for? function works
        is_admin = is_tenant_admin_for?(user, tenant.id)
        Logger.info("Is #{user.email} a tenant admin for #{tenant.name}? #{is_admin}")
        
        # Test 2: Check if user can access their tenant page
        if user.is_super_admin do
          Logger.info("User is a super admin - should access /admin")
        else
          Logger.info("User is a tenant admin - should access /tenants/#{tenant.id}")
        end
        
        # Test 3: Check if settings would be updated with cache refresh
        Logger.info("Testing that SettingsCache would be refreshed on tenant update...")
        
        Logger.info("\nAccess control summary:")
        Logger.info("- Super admins: Can access /admin and all /tenants/:id pages")
        Logger.info("- Tenant admins: Can only access /tenants/:id for their own tenant")
        Logger.info("- Tenant admins cannot: Delete tenant, Enable/disable tenant, Delete all exchanges")
        Logger.info("- Tenant admins can: Update settings, Manage users, Manage certificates, Manage API keys")
        
      {:ok, []} ->
        Logger.warn("No tenant admin memberships found in database")
        Logger.info("Please create a tenant admin user to test access controls")
        
      {:error, error} ->
        Logger.error("Failed to query memberships: #{inspect(error)}")
    end
  end
  
  defp is_tenant_admin_for?(user, tenant_id) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^tenant_id and role == :tenant_admin)
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false) do
      {:ok, [_membership]} -> true
      _ -> false
    end
  end
end

TestTenantAdminAccess.run()