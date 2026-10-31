defmodule AlterneraProxy.Factory do
  @moduledoc """
  Factory module for generating test data using ExMachina.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `AlterneraProxy.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]
  use ExMachina.Ecto, repo: AlterneraProxy.Repo

  alias AlterneraProxy.Accounts.{ApiKey, ProxyUser, Tenant, User}
  alias AlterneraProxy.Proxy.HttpExchange
  alias AlterneraProxy.SSL.TenantCertificate

  def user_factory do
    %User{
      email: sequence(:email, &"user#{&1}@example.com"),
      name: sequence(:name, &"User #{&1}"),
      hashed_password: Bcrypt.hash_pwd_salt("password123"),
      disabled: false,
      is_super_admin: false
    }
  end

  def admin_user_factory do
    struct!(
      user_factory(),
      %{is_super_admin: true}
    )
  end

  def tenant_factory do
    %Tenant{
      name: sequence(:tenant_name, &"Tenant #{&1}"),
      disabled: false
    }
  end

  def proxy_user_factory do
    # Generate a random 16-character hex string for the username suffix
    hex_suffix = :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower)

    %ProxyUser{
      username: "proxy_user_#{hex_suffix}",
      display_name: sequence(:display_name, &"Proxy User #{&1}"),
      password_hash: Bcrypt.hash_pwd_salt("proxy_password"),
      active: true,
      auth_methods: [:password],
      auth_match: :any,
      tenant_id: build(:tenant).id
    }
  end

  def api_key_factory do
    api_key = Ecto.UUID.generate()

    %ApiKey{
      name: sequence(:api_key_name, &"API Key #{&1}"),
      api_key_hash: :crypto.hash(:sha256, api_key),
      expires_at: DateTime.add(DateTime.utc_now(), 30, :day),
      disabled: false,
      user_id: build(:user).id
    }
  end

  def tenant_certificate_factory do
    %TenantCertificate{
      name: sequence(:cert_name, &"Certificate #{&1}"),
      description: "Test certificate",
      cert_type: :uploaded,
      ca_cert_pem: certificate_pem(),
      ca_key_pem_encrypted: Base.encode64("encrypted_key"),
      active: true,
      tenant_id: build(:tenant).id
    }
  end

  def http_exchange_factory do
    %HttpExchange{
      method: "GET",
      url: "https://example.com/api/test",
      request_headers: %{"User-Agent" => "Test Client"},
      query_params: %{},
      request_text_body: nil,
      status_code: 200,
      response_headers: %{"Content-Type" => "application/json"},
      response_text_body: "{\"success\": true}",
      response_time_us: 125,
      tenant_id: build(:tenant).id,
      proxy_user_id: build(:proxy_user).id
    }
  end

  # Helper functions for generating test certificates
  defp certificate_pem do
    """
    -----BEGIN CERTIFICATE-----
    MIIDXTCCAkWgAwIBAgIJAKLdQVPy90WjMA0GCSqGSIb3DQEBCwUAMEUxCzAJBgNV
    BAYTAkFVMRMwEQYDVQQIDApTb21lLVN0YXRlMSEwHwYDVQQKDBhJbnRlcm5ldCBX
    aWRnaXRzIFB0eSBMdGQwHhcNMjQwMTAxMDAwMDAwWhcNMjUwMTAxMDAwMDAwWjBF
    MQswCQYDVQQGEwJBVTETMBEGA1UECAwKU29tZS1TdGF0ZTEhMB8GA1UECgwYSW50
    ZXJuZXQgV2lkZ2l0cyBQdHkgTHRkMIIBIjANBgkqhkiG9w0BAQEFAAOCAQ8AMIIB
    CgKCAQEA0Z3VS5JJcds3xfn/ygWyF5dBw0qPKPHm
    -----END CERTIFICATE-----
    """
  end
end
