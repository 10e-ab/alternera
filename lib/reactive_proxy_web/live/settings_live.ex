defmodule ReactiveProxyWeb.SettingsLive do
  @moduledoc """
  Settings page for managing user preferences and tenant configuration.
  Split into user-level settings (password, timezone, auto-pause) and
  tenant-level settings (masking, redaction, ignored hosts).
  """
  use ReactiveProxyWeb, :live_view
  require Logger
  require Ash.Query
  import ReactiveProxyWeb.NotificationHelpers

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(params, _session, socket) do
    current_user = socket.assigns[:current_user]

    # Get the user's current tenant
    tenant = get_current_tenant(current_user)

    # Get user's membership in the current tenant
    membership = get_user_membership(current_user, tenant)

    # Initialize user settings form
    user_form_data = %{
      "timezone" => current_user.timezone || "UTC",
      "auto_pause_on_expand" => current_user.auto_pause_on_expand || false
    }

    # Initialize password change form
    password_form_data = %{
      "current_password" => "",
      "password" => "",
      "password_confirmation" => ""
    }

    # Get list of common timezones
    timezone_options = get_timezone_options()

    # Load API keys for the current user in this tenant
    api_keys = if tenant, do: load_user_api_keys(current_user.id, tenant.id), else: []

    # Read active tab from URL params, default to "user"
    active_tab = Map.get(params, "settings_tab", "user")

    # Build current_uri from params to preserve query params from other pages
    url_params = Map.put(params, "settings_tab", active_tab)
    current_uri = build_settings_uri(url_params)

    # Build tabs list (conditionally include rate limits for super admins)
    base_tabs = [
      %{id: "user", label: "Personal Settings"},
      %{id: "security", label: "Security"},
      %{id: "api", label: "API & Integration"}
    ]

    tabs =
      if current_user.is_super_admin do
        base_tabs ++ [%{id: "rate_limits", label: "Rate Limiting"}]
      else
        base_tabs
      end

    # Load rate limit settings if super admin
    rate_limit_form_data =
      if current_user.is_super_admin && tenant do
        load_rate_limit_settings(tenant)
      else
        %{}
      end

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:url_params, url_params)
      |> assign(:current_uri, current_uri)
      |> assign(:current_tenant, tenant)
      |> assign(:current_membership, membership)
      |> assign(:tabs, tabs)
      |> assign(:user_form, to_form(user_form_data))
      |> assign(:password_form, to_form(password_form_data))
      |> assign(:rate_limit_form, to_form(rate_limit_form_data))
      |> assign(:saved, false)
      |> assign(:api_keys, api_keys)
      |> assign(:new_api_key, nil)
      |> assign(:show_api_keys, false)
      |> assign(:api_key_name, "")
      |> assign(:timezone_options, timezone_options)
      |> assign(:active_tab, active_tab)
      |> assign(:is_super_admin, current_user.is_super_admin || false)

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    new_tab = Map.get(params, "settings_tab", "user")

    if new_tab != socket.assigns.active_tab do
      url_params = Map.put(params, "settings_tab", new_tab)
      current_uri = build_settings_uri(url_params)

      {:noreply,
       socket
       |> assign(:url_params, url_params)
       |> assign(:active_tab, new_tab)
       |> assign(:current_uri, current_uri)}
    else
      {:noreply, assign(socket, :url_params, params)}
    end
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Update settings_tab parameter and push to URL
    url_params = Map.put(socket.assigns.url_params, "settings_tab", tab)
    path = build_settings_uri(url_params)

    {:noreply, push_patch(socket, to: path)}
  end

  @impl true
  def handle_event("save_user_settings", params, socket) do
    current_user = socket.assigns.current_user

    # Update user preferences - safe because we're updating the authenticated user's own record
    # The LiveView requires authentication and we're only updating current_user
    case Ash.update(
           current_user,
           %{
             timezone: params["timezone"],
             auto_pause_on_expand: params["auto_pause_on_expand"] == "true"
           },
           action: :update_preferences,
           # Safe: LiveView authenticated, updating own record only
           authorize?: false
         ) do
      {:ok, updated_user} ->
        {:noreply,
         socket
         |> assign(:current_user, updated_user)
         |> assign(:current_scope, updated_user)
         |> notify_success("User preferences updated successfully")
         |> assign(:saved, true)}

      {:error, error} ->
        Logger.error("Failed to update user preferences: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to update user preferences")}
    end
  end

  @impl true
  def handle_event("change_password", %{"password_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Reload the user to ensure we have the hashed_password field
    case Ash.get(ReactiveProxy.Accounts.User, current_user.id, authorize?: false) do
      {:ok, user_with_password} ->
        case Ash.update(user_with_password, params, action: :change_password, authorize?: false) do
          {:ok, _updated_user} ->
            # Clear the password form
            password_form_data = %{
              "current_password" => "",
              "password" => "",
              "password_confirmation" => ""
            }

            {:noreply,
             socket
             |> notify_success("Password changed successfully")
             |> assign(:password_form, to_form(password_form_data))}

          {:error, %Ash.Error.Invalid{errors: errors}} ->
            error_messages =
              errors
              |> Enum.map(fn error ->
                field = Map.get(error, :field) || "password"
                message = Map.get(error, :message) || "Invalid input"
                "#{Phoenix.Naming.humanize(to_string(field))}: #{message}"
              end)
              |> Enum.join(", ")

            {:noreply, notify_error(socket, error_messages)}

          {:error,
           %Ash.Error.Forbidden{errors: [%AshAuthentication.Errors.AuthenticationFailed{}]}} ->
            {:noreply, notify_error(socket, "Current password is incorrect")}

          {:error, error} ->
            Logger.error("Password change error: #{inspect(error)}")
            {:noreply, notify_error(socket, "Failed to change password. Please try again.")}
        end

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to load user data")}
    end
  end

  @impl true
  def handle_event("create_api_key", %{"name" => name}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant

    expires_at =
      DateTime.utc_now()
      |> DateTime.add(365, :day)
      |> DateTime.truncate(:second)

    case Ash.create(
           ReactiveProxy.Accounts.ApiKey,
           %{
             user_id: current_user.id,
             tenant_id: current_tenant.id,
             name: name,
             expires_at: expires_at
           },
           actor: current_user
         ) do
      {:ok, api_key} ->
        # Get the generated key from metadata - same as tenant_show_live.ex
        generated_key = api_key.__metadata__[:plaintext_api_key]

        {:noreply,
         socket
         |> assign(:api_keys, [api_key | socket.assigns.api_keys])
         |> assign(:new_api_key, generated_key)
         |> assign(:api_key_name, "")
         |> notify_success("API key created successfully")}

      {:error, error} ->
        Logger.error("Failed to create API key: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to create API key")}
    end
  end

  @impl true
  def handle_event("delete_api_key", %{"id" => key_id}, socket) do
    case find_and_delete_api_key(key_id, socket.assigns.api_keys) do
      {:ok, deleted_key} ->
        {:noreply,
         socket
         |> assign(:api_keys, Enum.reject(socket.assigns.api_keys, &(&1.id == deleted_key.id)))
         |> notify_success("API key deleted successfully")}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to delete API key")}
    end
  end

  @impl true
  def handle_event("update_api_key_name", %{"value" => name}, socket) do
    {:noreply, assign(socket, :api_key_name, name)}
  end

  @impl true
  def handle_event("toggle_api_keys", _params, socket) do
    {:noreply, assign(socket, :show_api_keys, !socket.assigns.show_api_keys)}
  end

  @impl true
  def handle_event("close_new_api_key", _params, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
  end

  @impl true
  def handle_event("save_rate_limits", params, socket) do
    current_tenant = socket.assigns.current_tenant
    current_user = socket.assigns.current_user

    # Only allow super admins to update rate limits
    if current_user.is_super_admin do
      # Convert string values to integers, handling empty strings as nil
      rate_limit_params = %{
        rate_limit_enabled: params["rate_limit_enabled"] == "true",
        rate_limit_http_per_second: parse_int_or_nil(params["rate_limit_http_per_second"]),
        rate_limit_http_per_minute: parse_int_or_nil(params["rate_limit_http_per_minute"]),
        rate_limit_http_per_hour: parse_int_or_nil(params["rate_limit_http_per_hour"]),
        rate_limit_http_per_day: parse_int_or_nil(params["rate_limit_http_per_day"]),
        rate_limit_http_per_week: parse_int_or_nil(params["rate_limit_http_per_week"]),
        rate_limit_http_per_month: parse_int_or_nil(params["rate_limit_http_per_month"]),
        rate_limit_websocket_per_second:
          parse_int_or_nil(params["rate_limit_websocket_per_second"]),
        rate_limit_websocket_per_minute:
          parse_int_or_nil(params["rate_limit_websocket_per_minute"]),
        rate_limit_websocket_per_hour: parse_int_or_nil(params["rate_limit_websocket_per_hour"]),
        rate_limit_websocket_per_day: parse_int_or_nil(params["rate_limit_websocket_per_day"]),
        rate_limit_websocket_per_week: parse_int_or_nil(params["rate_limit_websocket_per_week"]),
        rate_limit_websocket_per_month:
          parse_int_or_nil(params["rate_limit_websocket_per_month"]),
        rate_limit_persist_second: params["rate_limit_persist_second"] == "true",
        rate_limit_persist_minute: params["rate_limit_persist_minute"] == "true",
        rate_limit_persist_hour: params["rate_limit_persist_hour"] == "true",
        rate_limit_persist_day: params["rate_limit_persist_day"] == "true",
        rate_limit_persist_week: params["rate_limit_persist_week"] == "true",
        rate_limit_persist_month: params["rate_limit_persist_month"] == "true"
      }

      case Ash.update(current_tenant, rate_limit_params, action: :update, authorize?: false) do
        {:ok, updated_tenant} ->
          # Refresh the settings cache
          ReactiveProxy.SettingsCache.update_tenant_settings(
            updated_tenant.id,
            updated_tenant
          )

          {:noreply,
           socket
           |> assign(:current_tenant, updated_tenant)
           |> assign(:rate_limit_form, to_form(load_rate_limit_settings(updated_tenant)))
           |> notify_success("Rate limit settings updated successfully")}

        {:error, error} ->
          Logger.error("Failed to update rate limit settings: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update rate limit settings")}
      end
    else
      {:noreply, notify_error(socket, "Unauthorized: Super admin access required")}
    end
  end

  # Private helper functions

  defp get_current_tenant(user) do
    tenant_id = user.current_tenant_id

    if tenant_id do
      case Ash.get(ReactiveProxy.Accounts.Tenant, tenant_id, authorize?: false) do
        {:ok, tenant} -> tenant
        _ -> create_or_get_default_tenant(user)
      end
    else
      create_or_get_default_tenant(user)
    end
  end

  defp create_or_get_default_tenant(user) do
    # Get the first tenant the user belongs to
    user_id = user.id

    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user_id)
      |> Ash.Query.load([:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, [membership | _]} ->
        tenant = membership.tenant
        # Set as current tenant
        Ash.update(
          user,
          %{current_tenant_id: tenant.id},
          action: :set_current_tenant,
          authorize?: false
        )

        tenant

      _ ->
        # This shouldn't happen if migration ran correctly
        Logger.error("User #{user.id} has no tenant memberships!")
        nil
    end
  end

  defp get_user_membership(_user, nil), do: nil

  defp get_user_membership(user, tenant) do
    user_id = user.id
    tenant_id = tenant.id

    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id == ^user_id and tenant_id == ^tenant_id)

    case Ash.read(query, authorize?: false) do
      {:ok, [membership | _]} -> membership
      _ -> nil
    end
  end

  # Allow super admins to access certificates even without tenant_admin role

  defp load_user_api_keys(user_id, tenant_id) do
    query =
      ReactiveProxy.Accounts.ApiKey
      |> Ash.Query.filter(user_id: user_id, tenant_id: tenant_id)
      |> Ash.Query.load([:valid])

    case Ash.read(query, authorize?: false) do
      {:ok, keys} -> keys
      _ -> []
    end
  end

  defp find_and_delete_api_key(key_id, api_keys) do
    case Enum.find(api_keys, &(&1.id == key_id)) do
      nil ->
        {:error, :not_found}

      api_key ->
        case Ash.destroy(api_key, authorize?: false) do
          :ok -> {:ok, api_key}
          error -> error
        end
    end
  end

  defp get_timezone_options do
    [
      # UTC
      {"UTC", "UTC"},

      # US & Canada
      {"US/Eastern", "US/Eastern (New York)"},
      {"US/Central", "US/Central (Chicago)"},
      {"US/Mountain", "US/Mountain (Denver)"},
      {"US/Pacific", "US/Pacific (Los Angeles)"},
      {"US/Alaska", "US/Alaska"},
      {"US/Hawaii", "US/Hawaii"},
      {"Canada/Atlantic", "Canada/Atlantic (Halifax)"},
      {"Canada/Newfoundland", "Canada/Newfoundland"},

      # Europe
      {"Europe/London", "Europe/London (GMT)"},
      {"Europe/Dublin", "Europe/Dublin"},
      {"Europe/Paris", "Europe/Paris (CET)"},
      {"Europe/Berlin", "Europe/Berlin"},
      {"Europe/Rome", "Europe/Rome"},
      {"Europe/Madrid", "Europe/Madrid"},
      {"Europe/Amsterdam", "Europe/Amsterdam"},
      {"Europe/Brussels", "Europe/Brussels"},
      {"Europe/Vienna", "Europe/Vienna"},
      {"Europe/Stockholm", "Europe/Stockholm"},
      {"Europe/Copenhagen", "Europe/Copenhagen"},
      {"Europe/Oslo", "Europe/Oslo"},
      {"Europe/Helsinki", "Europe/Helsinki"},
      {"Europe/Athens", "Europe/Athens"},
      {"Europe/Istanbul", "Europe/Istanbul"},
      {"Europe/Moscow", "Europe/Moscow"},
      {"Europe/Warsaw", "Europe/Warsaw"},
      {"Europe/Prague", "Europe/Prague"},
      {"Europe/Budapest", "Europe/Budapest"},
      {"Europe/Lisbon", "Europe/Lisbon"},
      {"Europe/Zurich", "Europe/Zurich"},

      # Asia
      {"Asia/Tokyo", "Asia/Tokyo (JST)"},
      {"Asia/Shanghai", "Asia/Shanghai (CST)"},
      {"Asia/Hong_Kong", "Asia/Hong Kong"},
      {"Asia/Singapore", "Asia/Singapore"},
      {"Asia/Seoul", "Asia/Seoul"},
      {"Asia/Taipei", "Asia/Taipei"},
      {"Asia/Bangkok", "Asia/Bangkok"},
      {"Asia/Jakarta", "Asia/Jakarta"},
      {"Asia/Manila", "Asia/Manila"},
      {"Asia/Kuala_Lumpur", "Asia/Kuala Lumpur"},
      {"Asia/Dubai", "Asia/Dubai (GST)"},
      {"Asia/Jerusalem", "Asia/Jerusalem"},
      {"Asia/Kolkata", "Asia/Kolkata (IST)"},
      {"Asia/Mumbai", "Asia/Mumbai"},
      {"Asia/Delhi", "Asia/Delhi"},
      {"Asia/Karachi", "Asia/Karachi"},
      {"Asia/Tehran", "Asia/Tehran"},
      {"Asia/Baghdad", "Asia/Baghdad"},
      {"Asia/Riyadh", "Asia/Riyadh"},

      # Australia & Pacific
      {"Australia/Sydney", "Australia/Sydney (AEDT)"},
      {"Australia/Melbourne", "Australia/Melbourne"},
      {"Australia/Brisbane", "Australia/Brisbane"},
      {"Australia/Perth", "Australia/Perth (AWST)"},
      {"Australia/Adelaide", "Australia/Adelaide"},
      {"Australia/Darwin", "Australia/Darwin"},
      {"Australia/Hobart", "Australia/Hobart"},
      {"Pacific/Auckland", "Pacific/Auckland (NZDT)"},
      {"Pacific/Fiji", "Pacific/Fiji"},
      {"Pacific/Guam", "Pacific/Guam"},
      {"Pacific/Honolulu", "Pacific/Honolulu"},

      # South America
      {"America/Sao_Paulo", "America/São Paulo (BRT)"},
      {"America/Buenos_Aires", "America/Buenos Aires"},
      {"America/Santiago", "America/Santiago"},
      {"America/Lima", "America/Lima"},
      {"America/Bogota", "America/Bogotá"},
      {"America/Caracas", "America/Caracas"},
      {"America/La_Paz", "America/La Paz"},
      {"America/Montevideo", "America/Montevideo"},

      # Central America & Caribbean
      {"America/Mexico_City", "America/Mexico City"},
      {"America/Cancun", "America/Cancún"},
      {"America/Guatemala", "America/Guatemala"},
      {"America/Costa_Rica", "America/Costa Rica"},
      {"America/Panama", "America/Panama"},
      {"America/Havana", "America/Havana"},
      {"America/Jamaica", "America/Jamaica"},

      # Africa
      {"Africa/Cairo", "Africa/Cairo (EET)"},
      {"Africa/Johannesburg", "Africa/Johannesburg"},
      {"Africa/Lagos", "Africa/Lagos"},
      {"Africa/Nairobi", "Africa/Nairobi"},
      {"Africa/Casablanca", "Africa/Casablanca"},
      {"Africa/Algiers", "Africa/Algiers"},
      {"Africa/Tunis", "Africa/Tunis"}
    ]
  end

  # Build current URI to preserve query params from other pages
  defp build_settings_uri(params) do
    # Keep all params as settings page doesn't use any routing params
    query_params =
      params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> length(list) > 0
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/settings?" <> URI.encode_query(query_params)
    else
      "/settings"
    end
  end

  defp load_rate_limit_settings(tenant) do
    %{
      "rate_limit_enabled" => tenant.rate_limit_enabled || false,
      "rate_limit_http_per_second" => tenant.rate_limit_http_per_second,
      "rate_limit_http_per_minute" => tenant.rate_limit_http_per_minute,
      "rate_limit_http_per_hour" => tenant.rate_limit_http_per_hour,
      "rate_limit_http_per_day" => tenant.rate_limit_http_per_day,
      "rate_limit_http_per_week" => tenant.rate_limit_http_per_week,
      "rate_limit_http_per_month" => tenant.rate_limit_http_per_month,
      "rate_limit_websocket_per_second" => tenant.rate_limit_websocket_per_second,
      "rate_limit_websocket_per_minute" => tenant.rate_limit_websocket_per_minute,
      "rate_limit_websocket_per_hour" => tenant.rate_limit_websocket_per_hour,
      "rate_limit_websocket_per_day" => tenant.rate_limit_websocket_per_day,
      "rate_limit_websocket_per_week" => tenant.rate_limit_websocket_per_week,
      "rate_limit_websocket_per_month" => tenant.rate_limit_websocket_per_month,
      "rate_limit_persist_second" => tenant.rate_limit_persist_second || false,
      "rate_limit_persist_minute" => tenant.rate_limit_persist_minute || false,
      "rate_limit_persist_hour" => tenant.rate_limit_persist_hour || true,
      "rate_limit_persist_day" => tenant.rate_limit_persist_day || true,
      "rate_limit_persist_week" => tenant.rate_limit_persist_week || true,
      "rate_limit_persist_month" => tenant.rate_limit_persist_month || true
    }
  end

  defp parse_int_or_nil(""), do: nil
  defp parse_int_or_nil(nil), do: nil

  defp parse_int_or_nil(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, ""} -> int
      _ -> nil
    end
  end

  defp parse_int_or_nil(value) when is_integer(value), do: value

  @impl true
end
