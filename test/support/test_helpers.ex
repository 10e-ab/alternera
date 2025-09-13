defmodule ReactiveProxy.TestHelpers do
  @moduledoc """
  Helper functions for creating test resources using Ash.
  """

  alias ReactiveProxy.Accounts
  alias ReactiveProxy.Proxy

  @doc """
  Create a test tenant.
  """
  def create_tenant(attrs \\ %{}) do
    default_attrs = %{
      name: "Tenant #{System.unique_integer([:positive])}",
      disabled: false
    }

    attrs = Map.merge(default_attrs, attrs)

    # Use Ash.create! directly with the Tenant resource
    ReactiveProxy.Accounts.Tenant
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false)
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

    # Use Ash.create! directly with the ProxyUser resource
    ReactiveProxy.Accounts.ProxyUser
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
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

    # Use Ash.create! directly with the ProxyIpAddress resource
    ReactiveProxy.Accounts.ProxyIpAddress
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create test settings (global, not tenant-specific).
  Note: Settings appear to be global configuration, not per-tenant.
  """
  def create_settings(_tenant \\ nil, attrs \\ %{}) do
    default_attrs = %{
      redaction_enabled: false,
      redact_headers: [],
      redact_query_params: [],
      redact_body_patterns: [],
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: []
    }

    attrs = Map.merge(default_attrs, attrs)

    # Use Ash.create! directly with the Settings resource
    ReactiveProxy.Proxy.Settings
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false)
  end
end