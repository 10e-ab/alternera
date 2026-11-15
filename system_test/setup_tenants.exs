# Setup script for system test tenants
#
# Run with: mix run system_test/setup_tenants.exs
#
# This creates the pre-configured tenants used by system tests.
# System tests must NEVER create tenants dynamically!
#
# Created resources:
#   - User: system-test@example.com (password: changeme123)
#   - "System Test" tenant (127.0.0.3) - Primary system test tenant
#   - "System Test 2" tenant (127.0.0.5) - Secondary tenant for multitenancy tests

require Ash.Query
alias AlterneraProxy.Accounts.{ProxyIpAddress, ProxyUser, Tenant, User, UserTenantMembership}
# Fixed UUIDs for reproducibility (system tests reference these IDs)
system_test_user_id = "d4734fc2-6ea1-43ae-9b3d-14b47e4b9285"
system_test_tenant_id = "b2512db0-3bef-42ec-a13f-02925c297063"
system_test_proxy_user_id = "f2ffa6b7-4d2a-451c-861b-5e8c7f30c10e"
system_test_2_tenant_id = "c3623ec1-4cf0-53fd-b24a-13a36d3a8174"
system_test_2_proxy_user_id = "a3aab7c8-5e3b-562d-972c-6f9d8a41d21f"

IO.puts("Setting up system test tenants...")
IO.puts("=" |> String.duplicate(50))

# Helper to create or update a tenant
defmodule SetupHelper do
  @all_inbound_protocols [:http1, :https1, :h2c, :h2, :ws, :wss]
  @all_outbound_protocols [:http1, :https1, :h2c, :h2]

  def get_or_create_tenant(id, name, opts \\ []) do
    allowed_inbound = Keyword.get(opts, :allowed_inbound_protocols, @all_inbound_protocols)
    allowed_outbound = Keyword.get(opts, :allowed_outbound_protocols, @all_outbound_protocols)

    case Tenant
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(authorize?: false) do
      {:ok, tenant} when not is_nil(tenant) ->
        # Update settings if needed
        updates = %{}
        updates = if tenant.name != name, do: Map.put(updates, :name, name), else: updates

        updates =
          if tenant.allowed_inbound_protocols != allowed_inbound,
            do: Map.put(updates, :allowed_inbound_protocols, allowed_inbound),
            else: updates

        updates =
          if tenant.allowed_outbound_protocols != allowed_outbound,
            do: Map.put(updates, :allowed_outbound_protocols, allowed_outbound),
            else: updates

        if map_size(updates) > 0 do
          IO.puts("  Updating tenant '#{name}' with: #{inspect(updates)}")
          Ash.update!(tenant, updates, authorize?: false)
        else
          IO.puts("  Tenant '#{name}' already exists with correct settings")
          tenant
        end

      _ ->
        IO.puts("  Creating tenant '#{name}' (allowed_inbound: #{inspect(allowed_inbound)})")

        Ash.Seed.seed!(Tenant, %{
          id: id,
          name: name,
          slug: free_slug(name),
          ignored_hosts: [],
          mask_headers: [],
          mask_query_params: [],
          mask_body_patterns: [],
          allow_filter_on_masked_data: false,
          redaction_enabled: false,
          redact_headers: [],
          redact_query_params: [],
          redact_body_patterns: [],
          save_large_payload_to_file_domains: [],
          allowed_inbound_protocols: allowed_inbound,
          allowed_outbound_protocols: allowed_outbound
        })
    end
  end

  # A bare seeded row skips the create action's slug derivation, so the
  # slug is chosen here: the name's, with a suffix when another tenant has it.
  defp free_slug(name) do
    alias AlterneraProxy.Accounts.TenantSlug
    require Ash.Query

    TenantSlug.available(TenantSlug.derive(name), fn slug ->
      Tenant |> Ash.Query.filter(slug == ^slug) |> Ash.exists?(authorize?: false)
    end)
  end

  def get_or_create_proxy_user(id, tenant_id, display_name) do
    case ProxyUser
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(authorize?: false) do
      {:ok, user} when not is_nil(user) ->
        IO.puts("  Proxy user '#{display_name}' already exists")
        ensure_test_control_headers(user)

      _ ->
        IO.puts("  Creating proxy user '#{display_name}'")
        random_hex = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)
        username = "proxy_user_#{random_hex}"

        Ash.Seed.seed!(ProxyUser, %{
          id: id,
          username: username,
          display_name: display_name,
          auth_methods: [:ip],
          auth_match: :any,
          password_hash: "not_used",
          active: true,
          test_control_headers: true,
          tenant_id: tenant_id
        })
    end
  end

  # The system tests drive auto-mock creation with the ALTERNERA-PROXY-TEST-*
  # headers, which a proxy user has to be opted in to. A user left over from an
  # earlier setup run is converged, not skipped.
  defp ensure_test_control_headers(%{test_control_headers: true} = user), do: user

  defp ensure_test_control_headers(user) do
    IO.puts("  Enabling test-control headers for proxy user '#{user.display_name}'")
    Ash.Seed.update!(user, %{test_control_headers: true})
  end

  def ensure_single_ip(proxy_user_id, tenant_id, ip_address, description) do
    # Get existing IPs for this proxy user
    existing_ips =
      ProxyIpAddress
      |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
      |> Ash.read!(authorize?: false)

    # Check if the desired IP exists
    has_correct_ip = Enum.any?(existing_ips, &(&1.ip_address == ip_address))

    # Remove any IPs that aren't the one we want
    extra_ips = Enum.filter(existing_ips, &(&1.ip_address != ip_address))

    if extra_ips != [] do
      IO.puts(
        "  Removing #{length(extra_ips)} extra IP(s): #{Enum.map_join(extra_ips, ", ", & &1.ip_address)}"
      )

      Enum.each(extra_ips, fn ip ->
        Ash.destroy!(ip, authorize?: false)
      end)
    end

    # Create the IP if it doesn't exist
    if has_correct_ip do
      IO.puts("  IP #{ip_address} already configured")
    else
      IO.puts("  Adding IP #{ip_address}")

      Ash.Seed.seed!(ProxyIpAddress, %{
        ip_address: ip_address,
        proxy_user_id: proxy_user_id,
        tenant_id: tenant_id,
        active: true,
        description: description
      })
    end
  end

  def get_or_create_user(id, email, password, tenant_id) do
    case User
         |> Ash.Query.filter(id == ^id)
         |> Ash.read_one(authorize?: false) do
      {:ok, user} when not is_nil(user) ->
        IO.puts("  User '#{email}' already exists")
        user

      _ ->
        IO.puts("  Creating user '#{email}'")
        {:ok, hashed_password} = AshAuthentication.BcryptProvider.hash(password)

        Ash.Seed.seed!(User, %{
          id: id,
          email: email,
          hashed_password: hashed_password,
          confirmed_at: DateTime.utc_now(),
          is_super_admin: false,
          current_tenant_id: tenant_id
        })
    end
  end

  def ensure_tenant_membership(user_id, tenant_id, role) do
    case UserTenantMembership
         |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id)
         |> Ash.read_one(authorize?: false) do
      {:ok, membership} when not is_nil(membership) ->
        if membership.role != role do
          IO.puts("  Updating membership role to #{role}")
          Ash.update!(membership, %{role: role}, authorize?: false)
        else
          IO.puts("  User already has #{role} membership for tenant")
          membership
        end

      _ ->
        IO.puts("  Creating #{role} membership for user in tenant")

        Ash.Seed.seed!(UserTenantMembership, %{
          user_id: user_id,
          tenant_id: tenant_id,
          role: role,
          disabled: false
        })
    end
  end

  def get_or_create_role_api_key(tenant_id, user_id, role, key_name, file_path) do
    alias AlterneraProxy.Accounts.ApiKey

    # Check if file already exists and key is still valid
    case File.read(file_path) do
      {:ok, content} ->
        api_key = String.trim(content)

        if api_key != "" do
          IO.puts("  API key (#{role}) already exists in #{file_path}")
          api_key
        else
          create_role_api_key(tenant_id, user_id, role, key_name, file_path)
        end

      {:error, :enoent} ->
        create_role_api_key(tenant_id, user_id, role, key_name, file_path)

      {:error, reason} ->
        IO.puts("  Warning: could not read #{file_path}: #{inspect(reason)}, recreating...")
        create_role_api_key(tenant_id, user_id, role, key_name, file_path)
    end
  end

  defp create_role_api_key(tenant_id, user_id, role, key_name, file_path) do
    alias AlterneraProxy.Accounts.ApiKey

    IO.puts("  Creating API key '#{key_name}' with role #{role}")

    expires_at = DateTime.add(DateTime.utc_now(), 365 * 24 * 60 * 60, :second)

    {:ok, api_key} =
      ApiKey.create(
        %{
          tenant_id: tenant_id,
          user_id: user_id,
          name: key_name,
          role: role,
          expires_at: expires_at
        },
        authorize?: false
      )

    plaintext_key = api_key.__metadata__[:plaintext_api_key]

    if is_nil(plaintext_key) do
      raise "Could not retrieve plaintext key for #{key_name} — check GenerateApiKey change"
    end

    File.write!(file_path, plaintext_key)
    IO.puts("  Saved #{role} API key to #{file_path}")
    plaintext_key
  end

  def create_revoked_api_key(tenant_id, user_id, file_path) do
    alias AlterneraProxy.Accounts.ApiKey

    IO.puts("  Creating revoked (disabled) API key...")

    expires_at = DateTime.add(DateTime.utc_now(), 365 * 24 * 60 * 60, :second)

    {:ok, api_key} =
      ApiKey.create(
        %{
          tenant_id: tenant_id,
          user_id: user_id,
          name: "System Test - Revoked Key",
          role: :log_viewer,
          expires_at: expires_at
        },
        authorize?: false
      )

    {:ok, _} = ApiKey.update(api_key, %{disabled: true}, authorize?: false)

    plaintext_key = api_key.__metadata__[:plaintext_api_key]

    if is_nil(plaintext_key) do
      raise "Could not retrieve plaintext key for revoked key — check GenerateApiKey change"
    end

    File.write!(file_path, plaintext_key)
    IO.puts("  Saved revoked API key to #{file_path}")
    plaintext_key
  end

  def create_expired_api_key(tenant_id, user_id, file_path) do
    alias AlterneraProxy.Accounts.ApiKey
    import Ecto.Query

    IO.puts("  Creating expired API key...")

    # Create with a valid future date first (validation rejects past dates),
    # then backdate via Ecto to simulate an expired key.
    future_expires_at = DateTime.add(DateTime.utc_now(), 1, :day)

    {:ok, api_key} =
      ApiKey.create(
        %{
          tenant_id: tenant_id,
          user_id: user_id,
          name: "System Test - Expired Key",
          role: :log_viewer,
          expires_at: future_expires_at
        },
        authorize?: false
      )

    past_expires_at = DateTime.add(DateTime.utc_now(), -1, :day)

    AlterneraProxy.Repo.update_all(
      from(k in AlterneraProxy.Accounts.ApiKey, where: k.id == ^api_key.id),
      set: [expires_at: past_expires_at]
    )

    plaintext_key = api_key.__metadata__[:plaintext_api_key]

    if is_nil(plaintext_key) do
      raise "Could not retrieve plaintext key for expired key — check GenerateApiKey change"
    end

    File.write!(file_path, plaintext_key)
    IO.puts("  Saved expired API key to #{file_path}")
    plaintext_key
  end
end

# Setup "System Test" tenant (primary)
# Enable WebSocket and HTTP/2 for system tests
IO.puts("\n1. Setting up 'System Test' tenant...")

tenant1 =
  SetupHelper.get_or_create_tenant(
    system_test_tenant_id,
    "System Test",
    allowed_inbound_protocols: [:http1, :https1, :h2c, :h2, :ws, :wss],
    allowed_outbound_protocols: [:http1, :https1, :h2c, :h2]
  )

proxy_user1 =
  SetupHelper.get_or_create_proxy_user(
    system_test_proxy_user_id,
    tenant1.id,
    "System Test User"
  )

SetupHelper.ensure_single_ip(
  proxy_user1.id,
  tenant1.id,
  "127.0.0.3",
  "System test loopback IP"
)

# Setup "System Test 2" tenant (for multitenancy tests)
IO.puts("\n2. Setting up 'System Test 2' tenant...")

tenant2 =
  SetupHelper.get_or_create_tenant(
    system_test_2_tenant_id,
    "System Test 2"
  )

proxy_user2 =
  SetupHelper.get_or_create_proxy_user(
    system_test_2_proxy_user_id,
    tenant2.id,
    "System Test 2 User"
  )

SetupHelper.ensure_single_ip(
  proxy_user2.id,
  tenant2.id,
  "127.0.0.5",
  "System test 2 loopback IP"
)

# Setup system test user (for UI/API access)
IO.puts("\n3. Setting up system test user...")
system_test_email = "system-test@example.com"
system_test_password = "changeme123"

user =
  SetupHelper.get_or_create_user(
    system_test_user_id,
    system_test_email,
    system_test_password,
    tenant1.id
  )

# Ensure user has tenant_admin access to both test tenants
IO.puts("\n4. Setting up tenant memberships...")
SetupHelper.ensure_tenant_membership(user.id, tenant1.id, :tenant_admin)
SetupHelper.ensure_tenant_membership(user.id, tenant2.id, :tenant_admin)

# Create role-specific API keys for the system test tenant
IO.puts("\n5. Setting up role-specific API keys for system test tenant...")

project_root = File.cwd!()

# Main system test key (tenant_admin role — needed for general CRUD in most system tests)
SetupHelper.get_or_create_role_api_key(
  system_test_tenant_id,
  user.id,
  :tenant_admin,
  "System Test Runner API Key",
  Path.join(project_root, ".system_test_api_key")
)

SetupHelper.get_or_create_role_api_key(
  system_test_tenant_id,
  user.id,
  :tenant_admin,
  "System Test - Tenant Admin",
  Path.join(project_root, ".system_test_api_key_tenant_admin")
)

SetupHelper.get_or_create_role_api_key(
  system_test_tenant_id,
  user.id,
  :test_admin,
  "System Test - Test Admin",
  Path.join(project_root, ".system_test_api_key_test_admin")
)

SetupHelper.get_or_create_role_api_key(
  system_test_tenant_id,
  user.id,
  :log_viewer,
  "System Test - Log Viewer",
  Path.join(project_root, ".system_test_api_key_log_viewer")
)

# The isolation tests (connection pooling, redaction, certificate errors)
# configure BOTH tenants, and an API key carries a single tenant_id — so the
# tenant-1 key is correctly refused when it targets tenant 2. Hence a second
# key scoped to tenant 2 rather than one privileged key spanning both: a test
# harness has no business holding super_admin.
SetupHelper.get_or_create_role_api_key(
  system_test_2_tenant_id,
  user.id,
  :tenant_admin,
  "System Test 2 Runner API Key",
  Path.join(project_root, ".system_test_2_api_key")
)

# These are always recreated since their state (disabled/expired) matters
IO.puts("  Creating revoked and expired keys (always recreated)...")

SetupHelper.create_revoked_api_key(
  system_test_tenant_id,
  user.id,
  Path.join(project_root, ".system_test_api_key_revoked")
)

SetupHelper.create_expired_api_key(
  system_test_tenant_id,
  user.id,
  Path.join(project_root, ".system_test_api_key_expired")
)

IO.puts("\n" <> String.duplicate("=", 50))

IO.puts("""
System test infrastructure configured!

User:
  - Email: #{system_test_email}
  - Password: #{system_test_password}

Tenant 1: System Test
  - ID: #{system_test_tenant_id}
  - IP: 127.0.0.3
  - Proxy User: System Test User

Tenant 2: System Test 2
  - ID: #{system_test_2_tenant_id}
  - IP: 127.0.0.5
  - Proxy User: System Test 2 User

API keys created:
  - .system_test_api_key              (role: tenant_admin — general-purpose test key)
  - .system_test_api_key_tenant_admin (role: tenant_admin)
  - .system_test_api_key_test_admin   (role: test_admin)
  - .system_test_api_key_log_viewer   (role: log_viewer)
  - .system_test_api_key_revoked      (disabled — always recreated)
  - .system_test_api_key_expired      (expired — always recreated)

Next steps:
1. Set up loopback aliases:
   sudo ifconfig lo0 alias 127.0.0.3 up
   sudo ifconfig lo0 alias 127.0.0.5 up

2. Refresh the auth cache if the proxy is running

3. Run load test setup to create the Load Test API key automatically:
   ./load_test/setup_load_test.sh
""")
