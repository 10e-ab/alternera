defmodule ReactiveProxy.TestHelpers do
  @moduledoc """
  Helper functions for creating test resources using Ash.
  """

  alias ReactiveProxy.Accounts
  alias ReactiveProxy.Accounts.{Tenant, ProxyUser, ProxyIpAddress}
  alias ReactiveProxy.Proxy.Settings

  @doc """
  Create a test tenant.
  """
  def create_tenant(attrs \\ %{}) do
    default_attrs = %{
      name: "Tenant #{System.unique_integer([:positive])}",
      disabled: false
    }

    attrs = Map.merge(default_attrs, attrs)

    Tenant.create(attrs, authorize?: false)
  end

  @doc """
  Create a test proxy user.
  """
  def create_proxy_user(tenant, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      display_name: "Proxy User #{System.unique_integer([:positive])}",
      auth_mode: :basic,
      active: true
    }

    attrs = Map.merge(default_attrs, attrs)

    ProxyUser.create(attrs, authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create a test IP address for a proxy user.
  """
  def create_proxy_ip(proxy_user, tenant, ip_address, attrs \\ %{}) do
    default_attrs = %{
      proxy_user_id: proxy_user.id,
      tenant_id: tenant.id,
      ip_address: ip_address,
      description: "Test IP",
      active: true
    }

    attrs = Map.merge(default_attrs, attrs)

    ProxyIpAddress.create(attrs, authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create test settings for a tenant.
  """
  def create_settings(tenant, attrs \\ %{}) do
    default_attrs = %{
      tenant_id: tenant.id,
      redaction_enabled: false,
      redact_headers: [],
      redact_query_params: [],
      redact_body_patterns: [],
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: []
    }

    attrs = Map.merge(default_attrs, attrs)

    Settings.create(attrs, authorize?: false, tenant: tenant.id)
  end
end