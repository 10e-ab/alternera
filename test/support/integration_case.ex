defmodule ReactiveProxy.IntegrationCase do
  @moduledoc """
  This module defines the test case to be used by
  integration tests that require setting up the full
  application stack including database, proxy server,
  and mock endpoints.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      use ReactiveProxyWeb, :verified_routes

      import ReactiveProxy.IntegrationCase
      import ReactiveProxy.Factory
      import ReactiveProxy.DataCase

      alias ReactiveProxy.Repo
    end
  end

  setup tags do
    ReactiveProxy.DataCase.setup_sandbox(tags)

    # Start a mock server if needed
    bypass =
      if tags[:bypass] do
        Bypass.open()
      else
        nil
      end

    {:ok, bypass: bypass}
  end

  @doc """
  Creates a complete test tenant with user, proxy user, and certificate.
  """
  def setup_test_tenant(name \\ "Test Tenant") do
    # Create tenant
    {:ok, tenant} =
      ReactiveProxy.Accounts.Tenant
      |> Ash.Changeset.for_create(:create, %{name: name})
      |> Ash.create!(authorize?: false)

    # Create admin user
    {:ok, user} =
      ReactiveProxy.Accounts.User
      |> Ash.Changeset.for_create(:register_with_password, %{
        email: "admin#{System.unique_integer([:positive])}@example.com",
        name: "Admin User",
        password: "AdminPassword123!",
        password_confirmation: "AdminPassword123!"
      })
      |> Ash.create!(authorize?: false)

    # Add user to tenant
    {:ok, _membership} =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Changeset.for_create(:create, %{
        user_id: user.id,
        tenant_id: tenant.id
      })
      |> Ash.create!(authorize?: false)

    # Create proxy user for the tenant
    hex_suffix = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    {:ok, proxy_user} =
      ReactiveProxy.Accounts.ProxyUser
      |> Ash.Changeset.for_create(:create, %{
        username: "proxy_user_#{hex_suffix}",
        display_name: "Test Proxy User",
        password: "ProxyPass123!",
        auth_mode: :basic,
        active: true,
        tenant_id: tenant.id
      })
      |> Ash.create!(authorize?: false, tenant: tenant.id)

    # Create SSL certificate for the tenant
    {:ok, certificate} =
      ReactiveProxy.SSL.TenantCertificate
      |> Ash.Changeset.for_create(:create, %{
        name: "Test Certificate",
        description: "Test certificate for integration tests",
        cert_type: :uploaded,
        ca_cert_pem: test_certificate(),
        ca_key_pem_encrypted: Base.encode64("test_key"),
        active: true,
        tenant_id: tenant.id
      })
      |> Ash.create!(authorize?: false)

    %{
      tenant: tenant,
      user: user,
      proxy_user: proxy_user,
      certificate: certificate
    }
  end

  @doc """
  Makes an authenticated proxy request.
  """
  def make_proxy_request(url, opts \\ []) do
    method = Keyword.get(opts, :method, :get)
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body, "")
    auth = Keyword.get(opts, :auth, nil)

    base_headers =
      if auth do
        [
          {"Proxy-Authorization", "Basic #{Base.encode64("#{auth.username}:#{auth.password}")}"}
          | headers
        ]
      else
        headers
      end

    Req.request(
      method: method,
      url: url,
      headers: base_headers,
      body: body,
      proxy: "http://localhost:8888",
      ssl_verify: false
    )
  end

  @doc """
  Waits for a condition to be true, useful for async operations.
  """
  def wait_for(fun, timeout \\ 5000) do
    start_time = System.monotonic_time(:millisecond)

    result =
      Stream.interval(100)
      |> Stream.take_while(fn _ ->
        System.monotonic_time(:millisecond) - start_time < timeout
      end)
      |> Enum.find(fn _ -> fun.() end)

    if is_nil(result) and not fun.() do
      raise "Timeout waiting for condition"
    end
  end

  defp test_certificate do
    """
    -----BEGIN CERTIFICATE-----
    MIIDXTCCAkWgAwIBAgIJAKM9MGLRtpoWMA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV
    BAYTAlVTMRMwEQYDVQQIDApDYWxpZm9ybmlhMSEwHwYDVQQKDBhJbnRlcm5ldCBX
    aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMjUwMTAxMDAwMDAwWjBF
    MQswCQYDVQQGEwJVUzETMBEGA1UECAwKQ2FsaWZvcm5pYTEhMB8GA1UECgwYSW50
    ZXJuZXQgV2lkZ2l0cyBQdHkgTHRkMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIB
    CgKCAQEAx5AxIPRmjbDFnCxUv3RM3g
    -----END CERTIFICATE-----
    """
  end

  # Unused but kept for potential future use
  # defp test_private_key do
  #   """
  #   -----BEGIN PRIVATE KEY-----
  #   MIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcwggSjAgEAAoIBAQDHkDEg9GaNsMWc
  #   LFS/dEzeDy2c1KJQoN0XD7xUg==
  #   -----END PRIVATE KEY-----
  #   """
  # end
end
