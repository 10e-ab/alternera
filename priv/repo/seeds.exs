# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# This will create an initial admin user and proxy user for new installations.

# Get or create the default tenant first
# Creation lives in AlterneraProxy.Seeds so it can be tested. It goes through
# the :create action, which applies the configured :default_settings — the
# tenant must not be seeded with explicit empty masking lists.
default_tenant = AlterneraProxy.Seeds.default_tenant!()

# Check if any users exist
existing_users =
  AlterneraProxy.Accounts.User
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_users) do
  IO.puts("No users found. Creating initial admin user...")

  email = AlterneraProxy.Admin.seeded_email()

  # First-run setup: no usable password is created. The first visit to the
  # web UI claims the installation by setting one (/setup, gated by
  # setup_pending below). The throwaway is random and never printed.
  throwaway_password = :crypto.strong_rand_bytes(32) |> Base.encode64()
  {:ok, hashed_password} = AshAuthentication.BcryptProvider.hash(throwaway_password)

  # Seed the admin user using Ash.Seed - this bypasses actions and validations
  # including email sending, while still working within the Ash framework
  admin_user =
    Ash.Seed.seed!(AlterneraProxy.Accounts.User, %{
      email: email,
      hashed_password: hashed_password,
      confirmed_at: DateTime.utc_now(),
      is_super_admin: true,
      current_tenant_id: default_tenant.id,
      setup_pending: true
    })

  # Add admin user as tenant_admin of the default organization
  Ash.Seed.seed!(AlterneraProxy.Accounts.UserTenantMembership, %{
    user_id: admin_user.id,
    tenant_id: default_tenant.id,
    role: :tenant_admin
  })

  IO.puts("""

  =====================================
  Initial admin user created and confirmed!

  Login: #{email} (PRO) / admin (Free mode)

  No password has been set. Open the web UI and complete first-run setup —
  you will be asked to set the admin password on your first visit.

  IMPORTANT: Complete setup before exposing the instance to a network;
  until then, the first visitor to the web UI can claim it.
  =====================================
  """)
else
  IO.puts("Users already exist (#{length(existing_users)} found). Skipping admin user creation.")
end

# Check if any proxy users exist
existing_proxy_users =
  AlterneraProxy.Accounts.ProxyUser
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_proxy_users) do
  IO.puts("No proxy users found. Creating initial proxy user with IP authentication...")

  # Create a proxy user with IP-only authentication for localhost
  # Generate a valid username matching the pattern proxy_user_[a-f0-9]{16}
  random_hex = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  username = "proxy_user_#{random_hex}"

  proxy_user =
    Ash.Seed.seed!(AlterneraProxy.Accounts.ProxyUser, %{
      username: username,
      display_name: "Localhost Proxy User",
      auth_methods: [:ip],
      auth_match: :any,
      password_hash: "not_used",
      active: true,
      tenant_id: default_tenant.id
    })

  # Create IP address authorization for 127.0.0.1
  _ip_address =
    Ash.Seed.seed!(AlterneraProxy.Accounts.ProxyIpAddress, %{
      ip_address: "127.0.0.1",
      proxy_user_id: proxy_user.id,
      tenant_id: default_tenant.id,
      active: true,
      description: "Localhost IP for development"
    })

  # Also add Docker bridge IP for container access
  _docker_ip =
    Ash.Seed.seed!(AlterneraProxy.Accounts.ProxyIpAddress, %{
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
