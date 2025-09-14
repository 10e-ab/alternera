defmodule ReactiveProxy.Test.IntegrationTestHelper do
  @moduledoc """
  Helper functions for integration tests. Provides utilities for creating
  test data (tenants, users, proxy users) and cleaning up after tests.
  All test data is created with specific prefixes to ensure easy identification
  and cleanup without affecting production data.
  """

  require Logger
  require Ash.Query
  alias ReactiveProxy.Accounts
  alias ReactiveProxy.Accounts.{Tenant, User, ProxyUser, ProxyIpAddress}
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.Mock

  @test_prefix "test_"
  # @proxy_base_url "http://127.0.0.1:8888" # Unused - kept for reference
  @echo_base_url "http://localhost:9999"

  # Resource tracking for cleanup
  defmodule ResourceTracker do
    use Agent

    def start_link(_opts \\ []) do
      Agent.start_link(fn -> %{tenants: [], proxy_users: [], api_keys: [], mocks: []} end,
        name: __MODULE__
      )
    end

    def track_tenant(tenant_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :tenants, [tenant_id], &[tenant_id | &1])
      end)
    end

    def track_proxy_user(proxy_user_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :proxy_users, [proxy_user_id], &[proxy_user_id | &1])
      end)
    end

    def track_api_key(api_key_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :api_keys, [api_key_id], &[api_key_id | &1])
      end)
    end

    def track_mock(mock_id) do
      Agent.update(__MODULE__, fn state ->
        Map.update(state, :mocks, [mock_id], &[mock_id | &1])
      end)
    end

    def get_all() do
      Agent.get(__MODULE__, & &1)
    end

    def clear() do
      Agent.update(__MODULE__, fn _ ->
        %{tenants: [], proxy_users: [], api_keys: [], mocks: []}
      end)
    end
  end

  # Test data creation functions

  @doc """
  Create a test tenant with a unique name.
  """
  def create_test_tenant(name_suffix \\ "") do
    unique_id = generate_test_id()
    tenant_name = "#{@test_prefix}#{unique_id}_#{name_suffix}"

    {:ok, tenant} =
      Tenant.create(
        %{
          name: tenant_name,
          disabled: false
        },
        authorize?: false
      )

    ResourceTracker.track_tenant(tenant.id)
    Logger.info("Created test tenant: #{tenant_name} (#{tenant.id})")

    tenant
  end

  @doc """
  Create a test user with admin access to a tenant.
  """
  def create_test_user(tenant, opts \\ []) do
    unique_id = generate_test_id()
    email = Keyword.get(opts, :email, "#{@test_prefix}user_#{unique_id}@test.com")
    role = Keyword.get(opts, :role, :tenant_admin)

    {:ok, user} =
      User
      |> Ash.Changeset.for_create(
        :register_with_password,
        %{
          email: email,
          password: "TestPassword123!",
          password_confirmation: "TestPassword123!",
          name: "Test User #{unique_id}"
        }
      )
      |> Ash.create!(authorize?: false)

    # Add user to tenant
    {:ok, _membership} =
      Accounts.UserTenantMembership.create(
        %{
          user_id: user.id,
          tenant_id: tenant.id,
          role: role
        },
        authorize?: false
      )

    Logger.info("Created test user: #{email} with role #{role} in tenant #{tenant.id}")

    user
  end

  @doc """
  Create a test proxy user for authentication testing.
  """
  def create_test_proxy_user(tenant, opts \\ []) do
    auth_mode = Keyword.get(opts, :auth_mode, :basic)
    display_name = Keyword.get(opts, :display_name, "Test Proxy User")

    {:ok, proxy_user} =
      ProxyUser.create(
        %{
          tenant_id: tenant.id,
          display_name: display_name,
          auth_mode: auth_mode,
          active: true
        },
        authorize?: false,
        tenant: tenant.id
      )

    ResourceTracker.track_proxy_user(proxy_user.id)

    # Extract plaintext password from metadata if available
    password = proxy_user.__metadata__[:plaintext_password]

    Logger.info("Created test proxy user: #{proxy_user.username} (auth_mode: #{auth_mode})")

    %{
      proxy_user: proxy_user,
      username: proxy_user.username,
      password: password,
      credentials: build_basic_auth_header(proxy_user.username, password)
    }
  end

  @doc """
  Add an IP address to a proxy user for IP-based authentication.
  """
  def add_test_ip_address(proxy_user, ip_address \\ "127.0.0.1") do
    {:ok, ip} =
      ProxyIpAddress.create(
        %{
          proxy_user_id: proxy_user.id,
          tenant_id: proxy_user.tenant_id,
          ip_address: ip_address,
          description: "Test IP",
          active: true
        },
        authorize?: false,
        tenant: proxy_user.tenant_id
      )

    Logger.info("Added IP address #{ip_address} to proxy user #{proxy_user.id}")

    ip
  end

  @doc """
  Update tenant settings for testing masking and redaction.
  """
  def update_test_tenant_settings(tenant, settings) do
    # Get existing settings or create new ones
    case ReactiveProxy.Proxy.Settings
         |> Ash.Query.filter(tenant_id == ^tenant.id)
         |> Ash.read(authorize?: false, tenant: tenant.id) do
      {:ok, [existing_settings]} ->
        {:ok, updated} =
          ReactiveProxy.Proxy.Settings.update(
            existing_settings,
            settings,
            authorize?: false,
            tenant: tenant.id
          )

        # Clear settings cache to ensure changes take effect
        ReactiveProxy.SettingsCache.refresh()

        Logger.info("Updated settings for tenant #{tenant.id}")
        updated

      _ ->
        # Create new settings
        settings_with_tenant = Map.put(settings, :tenant_id, tenant.id)

        {:ok, created} =
          ReactiveProxy.Proxy.Settings.create(
            settings_with_tenant,
            authorize?: false,
            tenant: tenant.id
          )

        # Clear settings cache to ensure changes take effect
        ReactiveProxy.SettingsCache.refresh()

        Logger.info("Created settings for tenant #{tenant.id}")
        created
    end
  end

  @doc """
  Make a request through the proxy for testing.
  """
  def make_proxy_request(opts) do
    url = Keyword.get(opts, :to, "#{@echo_base_url}/echo")
    method = Keyword.get(opts, :method, :get)
    auth = Keyword.get(opts, :auth)
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, "")

    # Build headers list
    all_headers =
      if auth do
        [{"Proxy-Authorization", auth} | headers]
      else
        headers
      end

    # Configure Req to use proxy
    req_opts = [
      connect_options: [proxy: {:http, "127.0.0.1", 8888, []}],
      headers: all_headers,
      retry: false,
      receive_timeout: 5000
    ]

    # Add body if present
    req_opts =
      if body != "" do
        Keyword.put(req_opts, :body, body)
      else
        req_opts
      end

    # Make the request
    case method do
      :get -> Req.get!(url, req_opts)
      :post -> Req.post!(url, req_opts)
      :put -> Req.put!(url, req_opts)
      :patch -> Req.patch!(url, req_opts)
      :delete -> Req.delete!(url, req_opts)
    end
  end

  @doc """
  Get the latest HTTP exchange for a tenant.
  """
  def get_latest_exchange(tenant_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.Query.limit(1)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, [exchange]} -> exchange
      _ -> nil
    end
  end

  @doc """
  Get all exchanges for a tenant.
  """
  def get_tenant_exchanges(tenant_id) do
    case HttpExchange
         |> Ash.Query.filter(tenant_id == ^tenant_id)
         |> Ash.Query.sort(requested_at: :desc)
         |> Ash.read(authorize?: false, tenant: tenant_id) do
      {:ok, exchanges} -> exchanges
      _ -> []
    end
  end

  @doc """
  Clean up a specific test tenant and all its associated data.
  """
  def cleanup_test_tenant(tenant) do
    tenant_id = tenant.id

    Logger.info("Cleaning up test tenant #{tenant_id}")

    # Delete HTTP exchanges
    {:ok, _} =
      HttpExchange
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    # Delete mocks
    {:ok, _} =
      Mock
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    # Delete proxy IP addresses
    {:ok, _} =
      ProxyIpAddress
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    # Delete proxy users
    {:ok, _} =
      ProxyUser
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    # Delete settings
    {:ok, _} =
      ReactiveProxy.Proxy.Settings
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.bulk_destroy(:destroy, %{},
        authorize?: false,
        tenant: tenant_id,
        return_errors?: false
      )

    # Delete tenant itself
    {:ok, _} = Tenant.destroy(tenant, authorize?: false)

    Logger.info("Cleaned up test tenant #{tenant_id}")
  end

  @doc """
  Clean up all tracked test resources.
  """
  def cleanup_all_tracked_resources() do
    resources = ResourceTracker.get_all()

    Logger.info("Cleaning up all tracked test resources...")

    # Clean up in reverse order of dependencies
    for mock_id <- resources.mocks do
      try do
        case Mock |> Ash.get(mock_id, authorize?: false) do
          {:ok, mock} -> Mock.destroy(mock, authorize?: false)
          _ -> :ok
        end
      rescue
        _ -> :ok
      end
    end

    for proxy_user_id <- resources.proxy_users do
      try do
        case ProxyUser |> Ash.get(proxy_user_id, authorize?: false) do
          {:ok, proxy_user} -> ProxyUser.destroy(proxy_user, authorize?: false)
          _ -> :ok
        end
      rescue
        _ -> :ok
      end
    end

    for tenant_id <- resources.tenants do
      try do
        case Tenant |> Ash.get(tenant_id, authorize?: false) do
          {:ok, tenant} -> cleanup_test_tenant(tenant)
          _ -> :ok
        end
      rescue
        _ -> :ok
      end
    end

    ResourceTracker.clear()

    Logger.info("Cleaned up all tracked resources")
  end

  @doc """
  Find and clean up any abandoned test data (emergency cleanup).
  """
  def cleanup_abandoned_test_data() do
    Logger.info("Looking for abandoned test data...")

    # Find all test tenants (with test_ prefix)
    case Tenant
         |> Ash.Query.filter(like(name, "#{@test_prefix}%"))
         |> Ash.read(authorize?: false) do
      {:ok, test_tenants} ->
        Logger.info("Found #{length(test_tenants)} test tenants to clean up")

        for tenant <- test_tenants do
          cleanup_test_tenant(tenant)
        end

        Logger.info("Abandoned test data cleanup complete")

      _ ->
        Logger.info("No abandoned test tenants found")
    end
  end

  # Utility functions

  defp generate_test_id() do
    :crypto.strong_rand_bytes(4) |> Base.encode16(case: :lower)
  end

  defp build_basic_auth_header(username, password) do
    credentials = Base.encode64("#{username}:#{password}")
    "Basic #{credentials}"
  end

  @doc """
  Start the echo server for testing.
  """
  def start_echo_server(port \\ 9999) do
    case ReactiveProxy.Test.EchoServer.start_link(port: port) do
      {:ok, pid} ->
        Logger.info("Echo server started on port #{port}")
        {:ok, pid}

      {:error, {:already_started, pid}} ->
        Logger.info("Echo server already running")
        {:ok, pid}

      error ->
        Logger.error("Failed to start echo server: #{inspect(error)}")
        error
    end
  end

  @doc """
  Verify that required services are running.
  """
  def verify_services_running() do
    # Check proxy on port 8888
    proxy_running =
      case :gen_tcp.connect(~c"127.0.0.1", 8888, [:binary, active: false], 1000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        _ ->
          false
      end

    # Check Phoenix on port 4000
    phoenix_running =
      case :gen_tcp.connect(~c"127.0.0.1", 4000, [:binary, active: false], 1000) do
        {:ok, socket} ->
          :gen_tcp.close(socket)
          true

        _ ->
          false
      end

    if not proxy_running do
      Logger.error("Proxy server not running on port 8888!")
      Logger.error("Please start it with: mix phx.server")
    end

    if not phoenix_running do
      Logger.error("Phoenix server not running on port 4000!")
      Logger.error("Please start it with: mix phx.server")
    end

    {proxy_running, phoenix_running}
  end
end
