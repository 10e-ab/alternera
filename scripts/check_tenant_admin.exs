require Ash.Query

user = ReactiveProxy.Accounts.User 
  |> Ash.Query.filter(email == "tenant_admin@example.com") 
  |> Ash.read!(authorize?: false) 
  |> List.first()

IO.puts("User: #{user.email}")
IO.puts("Is Super Admin: #{user.is_super_admin}")
IO.puts("Current Tenant ID: #{inspect(user.current_tenant_id)}")

# Check if tenant admin for current tenant
query = ReactiveProxy.Accounts.UserTenantMembership 
  |> Ash.Query.filter(user_id == ^user.id and tenant_id == ^user.current_tenant_id and role == :tenant_admin) 
  |> Ash.Query.limit(1)

result = Ash.read(query, authorize?: false)
IO.puts("Membership query result: #{inspect(result)}")

# Also check all memberships for this user
all_memberships = ReactiveProxy.Accounts.UserTenantMembership
  |> Ash.Query.filter(user_id == ^user.id)
  |> Ash.Query.load([:tenant])
  |> Ash.read!(authorize?: false)

IO.puts("\nAll memberships for this user:")
Enum.each(all_memberships, fn m ->
  IO.puts("  Tenant: #{m.tenant.name} (#{m.tenant_id}), Role: #{m.role}")
end)