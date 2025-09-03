defmodule ReactiveProxyWeb.AdminLive do
  @moduledoc """
  Admin section for super administrators to manage users and tenants.
  """

  use ReactiveProxyWeb, :live_view
  import ReactiveProxyWeb.NotificationHelpers
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.{User, Tenant, UserTenantMembership}

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      socket =
        socket
        |> assign(:page_title, "Admin")
        |> assign(:active_tab, "users")
        |> assign(:current_scope, :admin)
        |> assign(:show_add_user_modal, false)
        |> assign(:show_add_tenant_modal, false)
        |> assign(:editing_tenant, nil)
        |> assign(:user_search, "")
        |> assign(:tenant_search, "")
        |> assign(:tenant_form, %{"name" => ""})
        |> assign(:tenant_error, nil)
        |> assign(:user_form, %{
          "email" => "",
          "name" => "",
          "password" => "",
          "password_confirmation" => ""
        })
        |> assign(:user_error, nil)
        |> load_users()
        |> load_tenants()

      {:ok, socket}
    else
      socket =
        socket
        |> notify_error("You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(%{"tab" => tab}, _uri, socket) when tab in ["users", "tenants"] do
    {:noreply, assign(socket, :active_tab, tab)}
  end

  def handle_params(_params, _uri, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply,
     socket
     |> assign(:active_tab, tab)
     |> push_patch(to: ~p"/admin?tab=#{tab}")}
  end

  def handle_event("search_users", %{"value" => query}, socket) do
    socket =
      socket
      |> assign(:user_search, query)
      |> load_users()

    {:noreply, socket}
  end

  def handle_event("search_tenants", %{"value" => query}, socket) do
    socket =
      socket
      |> assign(:tenant_search, query)
      |> load_tenants()

    {:noreply, socket}
  end

  def handle_event("show_create_tenant_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_tenant_modal, true)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_create_tenant_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_tenant_modal, false)
      |> assign(:tenant_form, %{"name" => ""})
      |> assign(:tenant_error, nil)

    {:noreply, socket}
  end

  def handle_event("create_tenant", %{"tenant" => tenant_params}, socket) do
    current_user = socket.assigns.current_user

    # Only super admins can create tenants
    if current_user.is_super_admin do
      # Use Ash.Changeset.for_create for proper handling
      result =
        Tenant
        |> Ash.Changeset.for_create(:create, %{name: tenant_params["name"]})
        |> Ash.create(authorize?: false)

      case result do
        {:ok, _tenant} ->
          socket =
            socket
            |> assign(:show_add_tenant_modal, false)
            |> assign(:tenant_form, %{"name" => ""})
            |> assign(:tenant_error, nil)
            |> notify_success("Tenant created successfully")
            |> load_tenants()

          {:noreply, socket}

        {:error, error} ->
          error_message =
            case error do
              %Ash.Error.Invalid{errors: errors} ->
                errors
                |> Enum.map_join(", ", fn
                  %Ash.Error.Changes.InvalidAttribute{message: msg} -> msg
                  %Ash.Error.Changes.Required{field: field} -> "#{field} is required"
                  error -> Exception.message(error)
                end)

              _ ->
                "Failed to create tenant"
            end

          socket =
            socket
            |> assign(:tenant_error, error_message)

          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to create tenants")}
    end
  end

  def handle_event("show_create_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_user_modal, true)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_create_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_user_modal, false)
      |> assign(:user_form, %{
        "email" => "",
        "name" => "",
        "password" => "",
        "password_confirmation" => ""
      })
      |> assign(:user_error, nil)

    {:noreply, socket}
  end

  def handle_event("create_user", %{"user" => user_params}, socket) do
    current_user = socket.assigns.current_user

    # Only super admins can create users
    if current_user.is_super_admin do
      # The register_with_password action expects arguments, not attributes
      args = %{
        email: user_params["email"],
        password: user_params["password"],
        password_confirmation: user_params["password_confirmation"]
      }

      # First create the user with the register_with_password action
      result =
        User
        |> Ash.Changeset.for_create(:register_with_password, args)
        |> Ash.create(authorize?: false)

      case result do
        {:ok, created_user} ->
          # If name was provided, update it separately
          final_user =
            if user_params["name"] && user_params["name"] != "" do
              case Ash.update(created_user, %{name: user_params["name"]}, authorize?: false) do
                {:ok, updated} -> updated
                _ -> created_user
              end
            else
              created_user
            end

          socket =
            socket
            |> assign(:show_add_user_modal, false)
            |> assign(:user_form, %{
              "email" => "",
              "name" => "",
              "password" => "",
              "password_confirmation" => ""
            })
            |> assign(:user_error, nil)
            |> notify_success("User created successfully")
            |> load_users()

          {:noreply, socket}

        {:error, error} ->
          error_message =
            case error do
              %Ash.Error.Invalid{errors: errors} ->
                errors
                |> Enum.map_join(", ", fn
                  %Ash.Error.Changes.InvalidAttribute{message: msg} ->
                    msg

                  %Ash.Error.Changes.InvalidArgument{message: msg} ->
                    msg

                  %AshAuthentication.Errors.AuthenticationFailed{} ->
                    "Authentication setup failed"

                  error ->
                    Exception.message(error)
                end)

              _ ->
                "Failed to create user"
            end

          socket =
            socket
            |> assign(:user_error, error_message)

          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to create users")}
    end
  end

  # Private functions

  defp load_users(socket) do
    query =
      User
      |> Ash.Query.new()
      |> maybe_filter_users(socket.assigns.user_search)
      |> Ash.Query.load([:tenant_memberships])
      |> Ash.Query.sort(id: :desc)

    users =
      case Ash.read(query, actor: socket.assigns.current_user, authorize?: false) do
        {:ok, users} ->
          users

        {:error, error} ->
          require Logger
          Logger.error("Failed to load users: #{inspect(error)}")
          []
      end

    assign(socket, :users, users)
  end

  defp load_tenants(socket) do
    query =
      Tenant
      |> Ash.Query.new()
      |> maybe_filter_tenants(socket.assigns.tenant_search)
      |> Ash.Query.sort(id: :desc)

    tenants =
      case Ash.read(query, actor: socket.assigns.current_user, authorize?: false) do
        {:ok, tenants} ->
          # Load member counts for each tenant
          Enum.map(tenants, fn tenant ->
            member_count =
              case UserTenantMembership
                   |> Ash.Query.filter(tenant_id == ^tenant.id)
                   |> Ash.count(authorize?: false) do
                {:ok, count} ->
                  count

                {:error, error} ->
                  require Logger

                  Logger.error(
                    "Failed to count members for tenant #{tenant.id}: #{inspect(error)}"
                  )

                  0
              end

            Map.put(tenant, :member_count, member_count)
          end)

        {:error, error} ->
          require Logger
          Logger.error("Failed to load tenants: #{inspect(error)}")
          []
      end

    assign(socket, :tenants, tenants)
  end

  defp maybe_filter_users(query, "") do
    query
  end

  defp maybe_filter_users(query, search) do
    search_pattern = "%#{search}%"

    Ash.Query.filter(
      query,
      ilike(email, ^search_pattern) or ilike(name, ^search_pattern)
    )
  end

  defp maybe_filter_tenants(query, "") do
    query
  end

  defp maybe_filter_tenants(query, search) do
    search_pattern = "%#{search}%"
    Ash.Query.filter(query, ilike(name, ^search_pattern))
  end

  defp format_date(nil), do: "-"
  defp format_date(date), do: Calendar.strftime(date, "%Y-%m-%d %H:%M")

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
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8">
        <div class="mb-8">
          <h1 class="text-3xl font-bold text-gray-900 dark:text-white">Admin Panel</h1>
          <p class="mt-2 text-sm text-gray-600 dark:text-gray-400">
            Manage users and tenants across the system
          </p>
        </div>
        
    <!-- Tab Navigation -->
        <div class="border-b border-gray-200 dark:border-gray-700 mb-6">
          <nav class="-mb-px flex space-x-8">
            <button
              phx-click="switch_tab"
              phx-value-tab="users"
              class={[
                "py-2 px-1 border-b-2 font-medium text-sm transition-colors",
                if(@active_tab == "users",
                  do: "border-indigo-500 text-indigo-600 dark:text-indigo-400",
                  else:
                    "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                )
              ]}
            >
              Users
            </button>
            <button
              phx-click="switch_tab"
              phx-value-tab="tenants"
              class={[
                "py-2 px-1 border-b-2 font-medium text-sm transition-colors",
                if(@active_tab == "tenants",
                  do: "border-indigo-500 text-indigo-600 dark:text-indigo-400",
                  else:
                    "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                )
              ]}
            >
              Tenants
            </button>
          </nav>
        </div>
        
    <!-- Users Tab -->
        <%= if @active_tab == "users" do %>
          <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
            <div class="mb-4 flex items-center justify-between gap-4">
              <input
                type="text"
                placeholder="Search users by email or name..."
                value={@user_search}
                phx-keyup="search_users"
                phx-debounce="300"
                class="flex-1 px-4 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
              <button
                phx-click="show_create_user_modal"
                class="px-4 py-2 text-sm font-medium text-white bg-blue-600 hover:bg-blue-700 rounded-md flex items-center gap-2"
              >
                <.icon name="hero-plus" class="w-4 h-4" /> Create User
              </button>
            </div>

            <div class="overflow-x-auto">
              <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
                <thead class="bg-gray-50 dark:bg-gray-900">
                  <tr>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      User
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Status
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Email Confirmed
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Tenants
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Created
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Last Sign In
                    </th>
                  </tr>
                </thead>
                <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                  <%= for user <- @users do %>
                    <tr
                      class="hover:bg-gray-50 dark:hover:bg-gray-700 cursor-pointer"
                      phx-click={JS.navigate(~p"/users/#{user.id}")}
                    >
                      <td class="px-6 py-4 whitespace-nowrap">
                        <div>
                          <div class="text-sm font-medium text-gray-900 dark:text-white">
                            {user.email}
                          </div>
                          <div class="text-sm text-gray-500 dark:text-gray-400">
                            {user.name || "No name"}
                          </div>
                        </div>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap">
                        <div class="flex items-center gap-2">
                          <span class={[
                            "px-2 py-1 text-xs rounded",
                            if(user.disabled,
                              do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200",
                              else:
                                "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"
                            )
                          ]}>
                            {if user.disabled, do: "Disabled", else: "Active"}
                          </span>
                          <%= if user.is_super_admin do %>
                            <span class="px-2 py-1 text-xs bg-purple-100 text-purple-800 dark:bg-purple-800 dark:text-purple-200 rounded">
                              Super Admin
                            </span>
                          <% end %>
                        </div>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap">
                        <span class={[
                          "px-2 py-1 text-xs rounded",
                          if(user.confirmed_at,
                            do: "bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200",
                            else:
                              "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-200"
                          )
                        ]}>
                          {if user.confirmed_at, do: "Confirmed", else: "Pending"}
                        </span>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        {length(user.tenant_memberships || [])} tenant(s)
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        -
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        -
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
              <%= if @users == [] do %>
                <div class="text-center py-8 text-gray-500 dark:text-gray-400">
                  No users found
                </div>
              <% end %>
            </div>
          </div>
        <% end %>
        
    <!-- Tenants Tab -->
        <%= if @active_tab == "tenants" do %>
          <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
            <div class="mb-4 flex items-center justify-between gap-4">
              <input
                type="text"
                placeholder="Search tenants by name..."
                value={@tenant_search}
                phx-keyup="search_tenants"
                phx-debounce="300"
                class="flex-1 px-4 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
              />
              <button
                phx-click="show_create_tenant_modal"
                class="px-4 py-2 text-sm font-medium text-white bg-green-600 hover:bg-green-700 rounded-md flex items-center gap-2"
              >
                <.icon name="hero-plus" class="w-4 h-4" /> Create Tenant
              </button>
            </div>

            <div class="overflow-x-auto">
              <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
                <thead class="bg-gray-50 dark:bg-gray-900">
                  <tr>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Tenant
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Status
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Members
                    </th>
                    <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                      Created
                    </th>
                  </tr>
                </thead>
                <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                  <%= for tenant <- @tenants do %>
                    <tr
                      class="hover:bg-gray-50 dark:hover:bg-gray-700 cursor-pointer"
                      phx-click={JS.navigate(~p"/tenants/#{tenant.id}")}
                    >
                      <td class="px-6 py-4 whitespace-nowrap">
                        <div class="text-sm font-medium text-gray-900 dark:text-white">
                          {tenant.name}
                        </div>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap">
                        <span class={[
                          "px-2 py-1 text-xs rounded",
                          if(tenant.disabled,
                            do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200",
                            else: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"
                          )
                        ]}>
                          {if tenant.disabled, do: "Disabled", else: "Active"}
                        </span>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        {tenant.member_count} member(s)
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        -
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
              <%= if @tenants == [] do %>
                <div class="text-center py-8 text-gray-500 dark:text-gray-400">
                  No tenants found
                </div>
              <% end %>
            </div>
          </div>
        <% end %>
      </div>

      <%!-- Create Tenant Modal --%>
      <%= if @show_add_tenant_modal do %>
        <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
          <div
            class="relative top-20 mx-auto p-5 border w-96 shadow-lg rounded-md bg-white dark:bg-gray-800"
            phx-click-away="hide_create_tenant_modal"
          >
            <div class="mt-3">
              <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">Create New Tenant</h3>

              <form phx-submit="create_tenant" class="space-y-4">
                <div>
                  <label
                    for="tenant_name"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Organization Name
                  </label>
                  <input
                    type="text"
                    id="tenant_name"
                    name="tenant[name]"
                    value={@tenant_form["name"]}
                    required
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    placeholder="Enter organization name"
                  />
                </div>

                <%= if @tenant_error do %>
                  <div class="text-red-600 dark:text-red-400 text-sm">
                    {@tenant_error}
                  </div>
                <% end %>

                <div class="flex justify-end space-x-3">
                  <button
                    type="button"
                    phx-click="hide_create_tenant_modal"
                    class="px-4 py-2 text-gray-700 bg-gray-200 rounded-md hover:bg-gray-300 dark:bg-gray-600 dark:text-gray-300 dark:hover:bg-gray-500"
                  >
                    Cancel
                  </button>
                  <button
                    type="submit"
                    class="px-4 py-2 bg-green-600 text-white rounded-md hover:bg-green-700 flex items-center gap-2"
                  >
                    <.icon name="hero-plus" class="w-4 h-4" /> Create Tenant
                  </button>
                </div>
              </form>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- Create User Modal --%>
      <%= if @show_add_user_modal do %>
        <div class="fixed inset-0 bg-gray-600 bg-opacity-50 overflow-y-auto h-full w-full z-50">
          <div
            class="relative top-20 mx-auto p-5 border w-96 shadow-lg rounded-md bg-white dark:bg-gray-800"
            phx-click-away="hide_create_user_modal"
          >
            <div class="mt-3">
              <h3 class="text-lg font-bold text-gray-900 dark:text-white mb-4">Create New User</h3>

              <form phx-submit="create_user" class="space-y-4">
                <div>
                  <label
                    for="user_email"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Email Address
                  </label>
                  <input
                    type="email"
                    id="user_email"
                    name="user[email]"
                    value={@user_form["email"]}
                    required
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    placeholder="Enter email address"
                  />
                </div>

                <div>
                  <label
                    for="user_name"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Name (Optional)
                  </label>
                  <input
                    type="text"
                    id="user_name"
                    name="user[name]"
                    value={@user_form["name"]}
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    placeholder="Enter full name"
                  />
                </div>

                <div>
                  <label
                    for="user_password"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Password
                  </label>
                  <input
                    type="password"
                    id="user_password"
                    name="user[password]"
                    value={@user_form["password"]}
                    required
                    minlength="8"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    placeholder="Enter password (minimum 8 characters)"
                  />
                </div>

                <div>
                  <label
                    for="user_password_confirmation"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Confirm Password
                  </label>
                  <input
                    type="password"
                    id="user_password_confirmation"
                    name="user[password_confirmation]"
                    value={@user_form["password_confirmation"]}
                    required
                    minlength="8"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    placeholder="Confirm password"
                  />
                </div>

                <%= if @user_error do %>
                  <div class="text-red-600 dark:text-red-400 text-sm">
                    {@user_error}
                  </div>
                <% end %>

                <div class="flex justify-end space-x-3">
                  <button
                    type="button"
                    phx-click="hide_create_user_modal"
                    class="px-4 py-2 text-gray-700 bg-gray-200 rounded-md hover:bg-gray-300 dark:bg-gray-600 dark:text-gray-300 dark:hover:bg-gray-500"
                  >
                    Cancel
                  </button>
                  <button
                    type="submit"
                    class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 flex items-center gap-2"
                  >
                    <.icon name="hero-plus" class="w-4 h-4" /> Create User
                  </button>
                </div>
              </form>
            </div>
          </div>
        </div>
      <% end %>
    </Layouts.app>
    """
  end
end
