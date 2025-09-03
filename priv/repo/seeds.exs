# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# This will create an initial admin user for new installations.

# Check if any users exist
existing_users =
  ReactiveProxy.Accounts.User
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_users) do
  IO.puts("No users found. Creating initial admin user...")

  email = "admin@example.com"
  password = "changeme123"

  # Hash the password using AshAuthentication's BcryptProvider
  {:ok, hashed_password} = AshAuthentication.BcryptProvider.hash(password)

  # Seed the user using Ash.Seed - this bypasses actions and validations
  # including email sending, while still working within the Ash framework
  user =
    Ash.Seed.seed!(ReactiveProxy.Accounts.User, %{
      email: email,
      hashed_password: hashed_password,
      confirmed_at: DateTime.utc_now()
    })

  IO.puts("""

  =====================================
  Initial admin user created and confirmed!

  Email: #{email}
  Password: #{password}

  IMPORTANT: Please change this password immediately after logging in!
  =====================================
  """)
else
  IO.puts("Users already exist (#{length(existing_users)} found). Skipping admin user creation.")
end
