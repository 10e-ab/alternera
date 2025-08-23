# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# This will create an initial admin user for new installations.

# Check if any users exist
existing_users =
  AliveProxy.Accounts.User
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_users) do
  # Create initial admin user
  result =
    AliveProxy.Accounts.User
    |> Ash.Changeset.for_create(
      :register_with_password,
      %{
        email: "admin@example.com",
        password: "changeme123",
        password_confirmation: "changeme123"
      },
      authorize?: false
    )
    |> AliveProxy.Accounts.create(authorize?: false)

  case result do
    {:ok, user} ->
      IO.puts("""

      =====================================
      Initial admin user created!

      Email: admin@example.com
      Password: changeme123

      IMPORTANT: Please change this password immediately after logging in!
      =====================================
      """)

    {:error, error} ->
      IO.puts("Failed to create admin user: #{inspect(error)}")
  end
else
  IO.puts("Users already exist. Skipping admin user creation.")
end

