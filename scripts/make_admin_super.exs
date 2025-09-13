# Script to update admin user to super_admin
# Run with: docker exec reactive_proxy_app mix run scripts/make_admin_super.exs

require Ash.Query

# Find and update the admin user
admin_user =
  ReactiveProxy.Accounts.User
  |> Ash.Query.filter(email: "admin@example.com")
  |> Ash.read_one!(authorize?: false)

if admin_user do
  if admin_user.is_super_admin do
    IO.puts("✓ Admin user is already a super_admin")
  else
    admin_user
    |> Ash.Changeset.for_update(:update_admin_status, %{is_super_admin: true}, authorize?: false)
    |> Ash.update!(authorize?: false)

    IO.puts("✓ Admin user updated to super_admin")
  end
else
  IO.puts("✗ Admin user not found")
end
