# Script for populating the database. You can run it as:
#
#     mix run priv/repo/seeds.exs
#
# This will create an initial admin user and client for new installations.

# Get or create the default tenant first
# Creation lives in Alternera.Seeds so it can be tested. It goes through
# the :create action, which applies the configured :default_settings — the
# tenant must not be seeded with explicit empty masking lists.
default_tenant = Alternera.Seeds.default_tenant!()

# Check if any users exist
existing_users =
  Alternera.Accounts.User
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_users) do
  IO.puts("No users found. Creating initial admin user...")

  email = Alternera.Admin.seeded_email()

  # First-run setup: no usable password is created. The first visit to the
  # web UI claims the installation by setting one (/setup, gated by
  # setup_pending below). The throwaway is random and never printed.
  throwaway_password = :crypto.strong_rand_bytes(32) |> Base.encode64()
  {:ok, hashed_password} = AshAuthentication.BcryptProvider.hash(throwaway_password)

  # Seed the admin user using Ash.Seed - this bypasses actions and validations
  # including email sending, while still working within the Ash framework
  admin_user =
    Ash.Seed.seed!(Alternera.Accounts.User, %{
      email: email,
      hashed_password: hashed_password,
      confirmed_at: DateTime.utc_now(),
      is_super_admin: true,
      current_tenant_id: default_tenant.id,
      setup_pending: true
    })

  # Add admin user as tenant_admin of the default organization
  Ash.Seed.seed!(Alternera.Accounts.UserTenantMembership, %{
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

# Check if any clients exist
existing_clients =
  Alternera.Accounts.Client
  |> Ash.read!(authorize?: false)

if Enum.empty?(existing_clients) do
  IO.puts("No clients found. Creating initial client with IP authentication...")

  # Create a client with IP-only authentication for localhost
  # Generate a valid username matching the pattern client_[a-f0-9]{16}
  random_hex = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
  username = "client_#{random_hex}"

  client =
    Ash.Seed.seed!(Alternera.Accounts.Client, %{
      username: username,
      display_name: "Localhost Client",
      auth_methods: [:ip],
      auth_match: :any,
      password_hash: "not_used",
      active: true,
      tenant_id: default_tenant.id
    })

  # The addresses admitted with no credential: 127.0.0.1, and outside a
  # release the Docker bridge gateway too. The list lives in Alternera.Seeds
  # so that it can be tested: a release must never seed the bridge address.
  addresses = Alternera.Seeds.localhost_client_addresses()

  for {ip_address, description} <- addresses do
    Ash.Seed.seed!(Alternera.Accounts.ProxyIpAddress, %{
      ip_address: ip_address,
      client_id: client.id,
      tenant_id: default_tenant.id,
      active: true,
      description: description
    })
  end

  authorized = Enum.map_join(addresses, "\n", fn {ip, text} -> "    - #{ip} (#{text})" end)

  IO.puts("""

  =====================================
  ✓ Client created!

  Username: #{username}
  Display Name: Localhost Client
  Auth Mode: IP Only
  Authorized IPs:
  #{authorized}

  A client at these addresses uses the proxy without authentication.
  =====================================
  """)
else
  IO.puts("Clients already exist (#{length(existing_clients)} found). Skipping client creation.")
end
