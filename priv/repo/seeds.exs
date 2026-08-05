# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# This will create an initial admin user and proxy user for new installations.

# Get or create the default tenant first
# Creation lives in ReactiveProxy.Seeds so it can be tested. It goes through
# the :create action, which applies the configured :default_settings — the
# tenant must not be seeded with explicit empty masking lists.
default_tenant = ReactiveProxy.Seeds.default_tenant!()

# Check if any users exist
existing_users =
  ReactiveProxy.Accounts.User
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_users) do
  IO.puts("No users found. Creating initial admin user...")

  email = "admin@example.com"
  # Generated, not a well-known default: a fixed password would pair with the
  # documented Free-mode username "admin" into guessable credentials.
  password = :crypto.strong_rand_bytes(12) |> Base.url_encode64(padding: false)

  # Hash the password using AshAuthentication's BcryptProvider
  {:ok, hashed_password} = AshAuthentication.BcryptProvider.hash(password)

  # Seed the admin user using Ash.Seed - this bypasses actions and validations
  # including email sending, while still working within the Ash framework
  admin_user =
    Ash.Seed.seed!(ReactiveProxy.Accounts.User, %{
      email: email,
      hashed_password: hashed_password,
      confirmed_at: DateTime.utc_now(),
      is_super_admin: true,
      current_tenant_id: default_tenant.id
    })

  # Add admin user as tenant_admin of the default organization
  Ash.Seed.seed!(ReactiveProxy.Accounts.UserTenantMembership, %{
    user_id: admin_user.id,
    tenant_id: default_tenant.id,
    role: :tenant_admin
  })

  IO.puts("""

  =====================================
  Initial admin user created and confirmed!

  Email: #{email}
  Password: #{password}

  In Free (non-PRO) mode, sign in with username: admin
  (the email above is only used as the login in PRO installations)

  IMPORTANT: The password is shown only here. Store it, or change it after
  signing in. If you lose it, reset it from the server console:
  mix reactive_proxy.reset_admin_password
  =====================================
  """)
else
  IO.puts("Users already exist (#{length(existing_users)} found). Skipping admin user creation.")
end

# Check if any proxy users exist
existing_proxy_users =
  ReactiveProxy.Accounts.ProxyUser
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_proxy_users) do
  IO.puts("No proxy users found. Creating initial proxy user with IP authentication...")

  # Create a proxy user with IP-only authentication for localhost
  # Generate a valid username matching the pattern proxy_user_[a-f0-9]{16}
  random_hex = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  username = "proxy_user_#{random_hex}"

  proxy_user =
    Ash.Seed.seed!(ReactiveProxy.Accounts.ProxyUser, %{
      username: username,
      display_name: "Localhost Proxy User",
      auth_mode: :ip,
      password_hash: "not_used",
      active: true,
      tenant_id: default_tenant.id
    })

  # Create IP address authorization for 127.0.0.1
  _ip_address =
    Ash.Seed.seed!(ReactiveProxy.Accounts.ProxyIpAddress, %{
      ip_address: "127.0.0.1",
      proxy_user_id: proxy_user.id,
      tenant_id: default_tenant.id,
      active: true,
      description: "Localhost IP for development"
    })

  # Also add Docker bridge IP for container access
  _docker_ip =
    Ash.Seed.seed!(ReactiveProxy.Accounts.ProxyIpAddress, %{
      ip_address: "172.18.0.1",
      proxy_user_id: proxy_user.id,
      tenant_id: default_tenant.id,
      active: true,
      description: "Docker host bridge IP"
    })

  IO.puts("""

  =====================================
  ✓ Proxy user created!

  Username: #{username}
  Display Name: Localhost Proxy User
  Auth Mode: IP Only
  Authorized IPs:
    - 127.0.0.1 (localhost)
    - 172.18.0.1 (Docker bridge)

  This allows local development without authentication.
  =====================================
  """)
else
  IO.puts(
    "Proxy users already exist (#{length(existing_proxy_users)} found). Skipping proxy user creation."
  )
end
