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
  def mount(_params, _session, socket) do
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

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:current_tenant, tenant)
      |> assign(:current_membership, membership)
      |> assign(:user_form, to_form(user_form_data))
      |> assign(:password_form, to_form(password_form_data))
      |> assign(:saved, false)
      |> assign(:api_keys, api_keys)
      |> assign(:new_api_key, nil)
      |> assign(:show_api_keys, false)
      |> assign(:api_key_name, "")
      |> assign(:timezone_options, timezone_options)
      # Default to user tab
      |> assign(:active_tab, "user")
      |> assign(:is_super_admin, current_user.is_super_admin || false)

    {:ok, socket}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :active_tab, tab)}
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
        # Get the generated key from metadata
        generated_key = Map.get(api_key.__metadata__ || %{}, :key)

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
  def handle_event("toggle_api_keys", _params, socket) do
    {:noreply, assign(socket, :show_api_keys, !socket.assigns.show_api_keys)}
  end

  @impl true
  def handle_event("close_new_api_key", _params, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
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

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_user={@current_user}>
      <div class="max-w-6xl mx-auto">
        <div class="mb-6">
          <h1 class="text-3xl font-bold text-gray-900 dark:text-white">Settings</h1>
          <p class="text-gray-600 dark:text-gray-400 mt-2">
            Manage your personal preferences and organization settings
          </p>
        </div>
        
    <!-- Tab Navigation -->
        <div class="border-b border-gray-200 dark:border-gray-700 mb-6">
          <nav class="-mb-px flex space-x-8">
            <button
              phx-click="switch_tab"
              phx-value-tab="user"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "user" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              Personal Settings
            </button>

            <button
              phx-click="switch_tab"
              phx-value-tab="security"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "security" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              Security
            </button>

            <button
              phx-click="switch_tab"
              phx-value-tab="api"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "api" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              API & Integration
            </button>
          </nav>
        </div>
        
    <!-- Tab Content -->
        <div class="space-y-6">
          <!-- User Settings Tab -->
          <%= if @active_tab == "user" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
              <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">
                Personal Preferences
              </h2>

              <.form for={@user_form} phx-submit="save_user_settings" class="space-y-4">
                <div>
                  <label
                    for="timezone"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Display Timezone
                  </label>
                  <select
                    name="timezone"
                    id="timezone"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <%= for {value, label} <- @timezone_options do %>
                      <option value={value} selected={@user_form[:timezone].value == value}>
                        {label}
                      </option>
                    <% end %>
                  </select>
                </div>

                <div>
                  <label class="flex items-center">
                    <input
                      type="checkbox"
                      name="auto_pause_on_expand"
                      value="true"
                      checked={@user_form[:auto_pause_on_expand].value}
                      class="mr-2 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                    />
                    <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                      Auto-pause monitor when expanding rows
                    </span>
                  </label>
                  <p class="text-xs text-gray-500 dark:text-gray-400 mt-1 ml-6">
                    Automatically pause real-time updates when you expand a request for detailed viewing
                  </p>
                </div>

                <div class="pt-4">
                  <button
                    type="submit"
                    class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                  >
                    Save Preferences
                  </button>
                </div>
              </.form>
            </div>
          <% end %>
          
    <!-- Security Tab -->
          <%= if @active_tab == "security" do %>
            <div class="space-y-6">
              <!-- Password Change -->
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
                <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">
                  Change Password
                </h2>

                <.form for={@password_form} phx-submit="change_password" class="space-y-4 max-w-md">
                  <div>
                    <label
                      for="current_password"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Current Password
                    </label>
                    <input
                      type="password"
                      name="password_form[current_password]"
                      id="current_password"
                      value={@password_form[:current_password].value || ""}
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      required
                    />
                  </div>

                  <div>
                    <label
                      for="new_password"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      New Password
                    </label>
                    <input
                      type="password"
                      name="password_form[password]"
                      id="new_password"
                      value={@password_form[:password].value || ""}
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="Minimum 8 characters"
                      required
                    />
                  </div>

                  <div>
                    <label
                      for="password_confirmation"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Confirm New Password
                    </label>
                    <input
                      type="password"
                      name="password_form[password_confirmation]"
                      id="password_confirmation"
                      value={@password_form[:password_confirmation].value || ""}
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      required
                    />
                  </div>

                  <button
                    type="submit"
                    class="inline-flex items-center px-4 py-2 bg-blue-600 hover:bg-blue-700 text-white rounded-md text-sm font-medium"
                  >
                    <.icon name="hero-key" class="w-4 h-4 mr-2" /> Change Password
                  </button>
                </.form>
              </div>
              
    <!-- SSL Certificate Download -->
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
                <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">
                  SSL Certificate
                </h2>
                <p class="text-gray-600 dark:text-gray-400 mb-4">
                  Download and install the proxy's root certificate to avoid SSL warnings.
                </p>
                <a
                  href="/api/certificate"
                  download="reactive-proxy-ca.crt"
                  class="inline-flex items-center px-4 py-2 bg-green-600 hover:bg-green-700 text-white rounded-md text-sm font-medium"
                >
                  <.icon name="hero-arrow-down-tray" class="w-4 h-4 mr-2" /> Download Certificate
                </a>
              </div>
            </div>
          <% end %>
          
    <!-- API & Integration Tab -->
          <%= if @active_tab == "api" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
              <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">API Keys</h2>
              
    <!-- Create new API key -->
              <div class="mb-6">
                <div class="flex gap-2">
                  <input
                    type="text"
                    phx-keyup="update_api_key_name"
                    phx-value-name={@api_key_name}
                    value={@api_key_name}
                    placeholder="API key name (optional)"
                    class="flex-1 px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                  <button
                    phx-click="create_api_key"
                    phx-value-name={@api_key_name}
                    class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700"
                  >
                    Generate New API Key
                  </button>
                </div>
              </div>
              
    <!-- New API key display -->
              <%= if @new_api_key do %>
                <div class="mb-6 p-4 bg-green-50 dark:bg-green-900/20 border border-green-200 dark:border-green-800 rounded-lg">
                  <div class="flex items-start justify-between">
                    <div class="flex-1">
                      <p class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                        New API key created! Copy it now - it won't be shown again.
                      </p>
                      <div class="flex items-center gap-2">
                        <code class="flex-1 px-3 py-2 bg-white dark:bg-gray-800 border border-green-300 dark:border-green-700 rounded text-sm font-mono">
                          {@new_api_key}
                        </code>
                        <button
                          onclick={"navigator.clipboard.writeText('#{@new_api_key}')"}
                          class="px-3 py-2 bg-green-600 text-white rounded hover:bg-green-700"
                        >
                          <.icon name="hero-clipboard-document" class="w-4 h-4" />
                        </button>
                      </div>
                    </div>
                    <button
                      phx-click="close_new_api_key"
                      class="ml-4 text-green-600 hover:text-green-800 dark:text-green-400 dark:hover:text-green-200"
                    >
                      <.icon name="hero-x-mark" class="w-5 h-5" />
                    </button>
                  </div>
                </div>
              <% end %>
              
    <!-- Existing API keys list -->
              <div class="space-y-2">
                <div class="flex items-center justify-between mb-2">
                  <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                    Active API Keys
                  </h3>
                  <button
                    phx-click="toggle_api_keys"
                    class="text-sm text-blue-600 hover:text-blue-800 dark:text-blue-400"
                  >
                    {if @show_api_keys, do: "Hide", else: "Show"} Keys
                  </button>
                </div>

                <%= if @api_keys == [] do %>
                  <p class="text-gray-500 dark:text-gray-400 text-sm">No API keys created yet.</p>
                <% else %>
                  <div class="space-y-2">
                    <%= for key <- @api_keys do %>
                      <div class="flex items-center justify-between p-3 bg-gray-50 dark:bg-gray-700 rounded-lg">
                        <div class="flex-1">
                          <div class="flex items-center gap-2">
                            <span class="font-medium text-gray-900 dark:text-white">
                              {key.name || "Unnamed key"}
                            </span>
                            <%= if key.valid do %>
                              <span class="px-2 py-0.5 text-xs bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200 rounded">
                                Active
                              </span>
                            <% else %>
                              <span class="px-2 py-0.5 text-xs bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200 rounded">
                                Expired
                              </span>
                            <% end %>
                          </div>
                          <%= if @show_api_keys do %>
                            <code class="text-xs text-gray-600 dark:text-gray-400 font-mono">
                              ID: {key.id}
                            </code>
                          <% end %>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            Expires: {Calendar.strftime(key.expires_at, "%Y-%m-%d %H:%M UTC")}
                          </p>
                        </div>
                        <button
                          phx-click="delete_api_key"
                          phx-value-id={key.id}
                          data-confirm="Are you sure you want to delete this API key?"
                          class="ml-4 text-red-600 hover:text-red-800 dark:text-red-400"
                        >
                          <.icon name="hero-trash" class="w-4 h-4" />
                        </button>
                      </div>
                    <% end %>
                  </div>
                <% end %>
              </div>
            </div>
          <% end %>
        </div>
      </div>
    </Layouts.app>
    """
  end
end
