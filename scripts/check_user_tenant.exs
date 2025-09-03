#!/usr/bin/env elixir

# Script to check and fix user tenant membership
# Run with: mix run scripts/check_user_tenant.exs

require Logger
require Ash.Query

# Get the first user (or you can specify an email)
case ReactiveProxy.Accounts.User.read(actor: :system) do
  {:ok, users} when users != [] ->
    user = List.first(users)
    IO.puts("\n=== User Information ===")
    IO.puts("User ID: #{user.id}")
    IO.puts("Email: #{user.email}")
    IO.puts("Current Tenant ID: #{user.current_tenant_id || "None"}")
    IO.puts("Is Super Admin: #{user.is_super_admin || false}")
    
    # Check tenant memberships
    IO.puts("\n=== Checking Tenant Memberships ===")
    
    query = 
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user.id)
      |> Ash.Query.load([:tenant])
    
    case Ash.read(query, actor: :system) do
      {:ok, memberships} when memberships != [] ->
        IO.puts("User has #{length(memberships)} tenant membership(s):")
        Enum.each(memberships, fn membership ->
          IO.puts("  - Tenant: #{membership.tenant.name}, Role: #{membership.role}")
        end)
        
      _ ->
        IO.puts("User has NO tenant memberships!")
        IO.puts("\n=== Creating Default Tenant Membership ===")
        
        # Get or create default tenant
        case ReactiveProxy.Accounts.Tenant.read(actor: :system) do
          {:ok, [tenant | _]} ->
            IO.puts("Found existing tenant: #{tenant.name}")
            
            # Create membership
            case Ash.create(
              ReactiveProxy.Accounts.UserTenantMembership,
              %{
                user_id: user.id,
                tenant_id: tenant.id,
                role: :tenant_admin
              },
              actor: :system
            ) do
              {:ok, membership} ->
                IO.puts("✅ Created tenant membership with role: #{membership.role}")
                
                # Update user's current tenant
                case Ash.update(user, %{current_tenant_id: tenant.id}, 
                       action: :set_current_tenant, actor: :system) do
                  {:ok, updated_user} ->
                    IO.puts("✅ Set current tenant to: #{tenant.name}")
                    IO.puts("\n=== Success! ===")
                    IO.puts("User is now connected to tenant: #{tenant.name}")
                    IO.puts("Role: tenant_admin")
                    IO.puts("You should now be able to use the tenant switcher!")
                    
                  {:error, error} ->
                    IO.puts("❌ Failed to set current tenant: #{inspect(error)}")
                end
                
              {:error, error} ->
                IO.puts("❌ Failed to create membership: #{inspect(error)}")
            end
            
          _ ->
            IO.puts("No tenants found! Creating default tenant...")
            
            case Ash.create(
              ReactiveProxy.Accounts.Tenant,
              %{name: "Default Organization"},
              actor: :system
            ) do
              {:ok, tenant} ->
                IO.puts("✅ Created tenant: #{tenant.name}")
                
                # Now create membership
                case Ash.create(
                  ReactiveProxy.Accounts.UserTenantMembership,
                  %{
                    user_id: user.id,
                    tenant_id: tenant.id,
                    role: :tenant_admin
                  },
                  actor: :system
                ) do
                  {:ok, membership} ->
                    IO.puts("✅ Created tenant membership with role: #{membership.role}")
                    
                    # Update user's current tenant
                    case Ash.update(user, %{current_tenant_id: tenant.id}, 
                           action: :set_current_tenant, actor: :system) do
                      {:ok, _updated_user} ->
                        IO.puts("✅ Set current tenant to: #{tenant.name}")
                        IO.puts("\n=== Success! ===")
                        IO.puts("User is now connected to tenant: #{tenant.name}")
                        IO.puts("Role: tenant_admin")
                        IO.puts("You should now be able to use the tenant switcher!")
                        
                      {:error, error} ->
                        IO.puts("❌ Failed to set current tenant: #{inspect(error)}")
                    end
                    
                  {:error, error} ->
                    IO.puts("❌ Failed to create membership: #{inspect(error)}")
                end
                
              {:error, error} ->
                IO.puts("❌ Failed to create tenant: #{inspect(error)}")
            end
        end
    end
    
  _ ->
    IO.puts("No users found in the system!")
end