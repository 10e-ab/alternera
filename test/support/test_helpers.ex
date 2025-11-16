defmodule ReactiveProxy.TestHelpers do
  @moduledoc """
  Helper functions for creating test resources using Ash.
  """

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

  @doc """
  Create a test user using the register_with_password action.
  """
  def create_user(attrs \\ %{}) do
    unique_id = System.unique_integer([:positive])

    default_attrs = %{
      email: "user#{unique_id}@test.com",
      password: "password123",
      password_confirmation: "password123"
    }

    attrs = Map.merge(default_attrs, attrs)

    # Extract password fields for registration
    password = attrs[:password] || attrs["password"]
    password_confirmation = attrs[:password_confirmation] || attrs["password_confirmation"]
    email = attrs[:email] || attrs["email"]

    # Register the user first
    user =
      ReactiveProxy.Accounts.User
      |> Ash.Changeset.for_create(:register_with_password, %{
        email: email,
        password: password,
        password_confirmation: password_confirmation
      })
      |> Ash.create!(authorize?: false)

    # Now update other fields if provided
    update_attrs =
      Map.drop(attrs, [
        :email,
        :password,
        :password_confirmation,
        "email",
        "password",
        "password_confirmation"
      ])

    if map_size(update_attrs) > 0 do
      # Update admin status if needed
      user =
        if update_attrs[:is_super_admin] || update_attrs["is_super_admin"] do
          Ash.update!(
            user,
            %{
              is_super_admin: update_attrs[:is_super_admin] || update_attrs["is_super_admin"],
              disabled: update_attrs[:disabled] || update_attrs["disabled"] || false
            },
            action: :update_admin_status,
            authorize?: false
          )
        else
          user
        end

      # Update preferences if needed
      user =
        if update_attrs[:timezone] || update_attrs["timezone"] ||
             update_attrs[:auto_pause_on_expand] || update_attrs["auto_pause_on_expand"] do
          Ash.update!(
            user,
            %{
              timezone: update_attrs[:timezone] || update_attrs["timezone"] || "UTC",
              auto_pause_on_expand:
                update_attrs[:auto_pause_on_expand] || update_attrs["auto_pause_on_expand"] ||
                  false
            },
            action: :update_preferences,
            authorize?: false
          )
        else
          user
        end

      # Update basic info if needed
      user =
        if update_attrs[:name] || update_attrs["name"] do
          Ash.update!(
            user,
            %{
              name: update_attrs[:name] || update_attrs["name"]
            },
            action: :update,
            authorize?: false
          )
        else
          user
        end

      # Set current tenant if provided
      if update_attrs[:current_tenant_id] || update_attrs["current_tenant_id"] do
        tenant_id = update_attrs[:current_tenant_id] || update_attrs["current_tenant_id"]
        # First create membership if it doesn't exist
        create_membership(user, %{id: tenant_id}, "tenant_admin")
        # Then set as current
        Ash.update!(
          user,
          %{
            current_tenant_id: tenant_id
          },
          action: :set_current_tenant,
          authorize?: false
        )
      else
        user
      end
    else
      user
    end
  end

  @doc """
  Create a user-tenant membership.
  Valid roles: tenant_admin, test_admin, log_viewer, proxy_user
  """
  def create_membership(user, tenant, role \\ "tenant_admin") do
    ReactiveProxy.Accounts.UserTenantMembership
    |> Ash.Changeset.for_create(:create, %{
      user_id: user.id,
      tenant_id: tenant.id,
      role: role
    })
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Create an API key for a user.
  """
  def create_api_key(user, tenant, attrs \\ %{}) do
    default_attrs = %{
      user_id: user.id,
      tenant_id: tenant.id,
      name: "Test API Key #{System.unique_integer([:positive])}",
      expires_at: DateTime.utc_now() |> DateTime.add(365, :day)
    }

    attrs = Map.merge(default_attrs, attrs)

    ReactiveProxy.Accounts.ApiKey
    |> Ash.Changeset.for_create(:create, attrs)
    |> Ash.create!(authorize?: false, tenant: tenant.id)
  end

  @doc """
  Log in a user for LiveView tests.
  """
  def log_in_user(conn, user) do
    # AshAuthentication stores the token in the session with key "user_token"
    # We need to generate a token for the user

    # Generate a token for the user
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> Plug.Conn.put_session("user_token", token)
    |> Plug.Conn.assign(:current_user, user)
  end
end
