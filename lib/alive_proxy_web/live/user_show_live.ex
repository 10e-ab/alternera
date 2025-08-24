defmodule AliveProxyWeb.UserShowLive do
  @moduledoc """
  LiveView for displaying a single user's details and tenant memberships.
  Only accessible to super administrators.
  """

  use AliveProxyWeb, :live_view
  require Logger
  alias AliveProxy.Accounts.{User, UserTenantMembership}
  require Ash.Query

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => user_id}, _session, socket) do
    current_user = socket.assigns.current_user

    # Check if user is a super admin
    if current_user.is_super_admin do
      case load_user(user_id) do
        {:ok, user} ->
          socket =
            socket
            |> assign(:page_title, "User: #{user.email}")
            |> assign(:current_scope, :admin)
            |> assign(:current_user, current_user)
            |> assign(:user, user)
            |> assign(:tenant_memberships, user.tenant_memberships || [])

          {:ok, socket}

        {:error, _} ->
          socket =
            socket
            |> put_flash(:error, "User not found")
            |> redirect(to: ~p"/admin")

          {:ok, socket}
      end
    else
      socket =
        socket
        |> put_flash(:error, "You must be a super admin to access this page")
        |> redirect(to: ~p"/")

      {:ok, socket}
    end
  end

  @impl true
  def handle_params(_params, _url, socket) do
    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_super_admin", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can toggle admin status
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.update(user, %{is_super_admin: !user.is_super_admin},
             action: :update_admin_status,
             authorize?: false
           ) do
        {:ok, updated_user} ->
          socket =
            socket
            |> assign(:user, updated_user)
            |> put_flash(:info, "User admin status updated successfully")

          {:noreply, socket}

        {:error, error} ->
          require Logger
          Logger.error("Failed to update user admin status: #{inspect(error)}")
          {:noreply, put_flash(socket, :error, "Failed to update user admin status")}
      end
    else
      {:noreply, put_flash(socket, :error, "Cannot modify your own admin status")}
    end
  end

  @impl true
  def handle_event("toggle_user_disabled", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can disable/enable users
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.update(user, %{disabled: !user.disabled},
             action: :update_admin_status,
             authorize?: false
           ) do
        {:ok, updated_user} ->
          action = if user.disabled, do: "enabled", else: "disabled"

          socket =
            socket
            |> assign(:user, updated_user)
            |> put_flash(:info, "User account #{action} successfully")

          {:noreply, socket}

        {:error, error} ->
          require Logger
          Logger.error("Failed to update user disabled status: #{inspect(error)}")
          {:noreply, put_flash(socket, :error, "Failed to update user status")}
      end
    else
      {:noreply, put_flash(socket, :error, "Cannot modify your own account status")}
    end
  end

  @impl true
  def handle_event("delete_user", _params, socket) do
    user = socket.assigns.user
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can delete users
    if current_user.is_super_admin and user.id != current_user.id do
      case Ash.destroy(user, authorize?: false) do
        :ok ->
          socket =
            socket
            |> put_flash(:info, "User deleted successfully")
            |> redirect(to: ~p"/admin")

          {:noreply, socket}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "Failed to delete user")}
      end
    else
      {:noreply, put_flash(socket, :error, "Cannot delete your own account")}
    end
  end

  @impl true
  def handle_event("toggle_membership_disabled", %{"membership_id" => membership_id}, socket) do
    current_user = socket.assigns.current_user

    # Only super admins can disable/enable memberships
    if current_user.is_super_admin do
      # Find the membership
      membership = Enum.find(socket.assigns.tenant_memberships, &(&1.id == membership_id))

      if membership do
        case Ash.update(membership, %{disabled: !membership.disabled},
               action: :update,
               authorize?: false
             ) do
          {:ok, _updated_membership} ->
            # Reload user with updated memberships
            case load_user(socket.assigns.user.id) do
              {:ok, updated_user} ->
                action = if membership.disabled, do: "enabled", else: "disabled"

                socket =
                  socket
                  |> assign(:user, updated_user)
                  |> assign(:tenant_memberships, updated_user.tenant_memberships || [])
                  |> put_flash(:info, "Membership #{action} successfully")

                {:noreply, socket}

              {:error, _} ->
                {:noreply, put_flash(socket, :error, "Failed to reload user data")}
            end

          {:error, error} ->
            require Logger
            Logger.error("Failed to toggle membership status: #{inspect(error)}")
            {:noreply, put_flash(socket, :error, "Failed to update membership status")}
        end
      else
        {:noreply, put_flash(socket, :error, "Membership not found")}
      end
    else
      {:noreply, put_flash(socket, :error, "You must be a super admin to perform this action")}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_user={@current_user} current_scope={@current_scope}>
      <div class="max-w-7xl mx-auto px-4 sm:px-6 lg:px-8 py-8">
        <!-- Header -->
        <div class="mb-8">
          <nav class="mb-4">
            <.link navigate="/admin" class="text-blue-600 hover:text-blue-800 dark:text-blue-400">
              ← Back to Admin
            </.link>
          </nav>

          <div class="flex items-center justify-between">
            <div>
              <h1 class="text-3xl font-bold text-gray-900 dark:text-white">
                {@user.email}
              </h1>
              <p class="text-sm text-gray-500 dark:text-gray-400 mt-1">
                User Details
              </p>
            </div>

            <div class="flex items-center gap-3">
              <%= if @user.id != @current_user.id do %>
                <button
                  phx-click="toggle_user_disabled"
                  title={if @user.disabled, do: "Enable user account", else: "Disable user account"}
                  class={[
                    "px-3 py-2 text-sm font-medium text-white rounded-md flex items-center gap-2",
                    if(@user.disabled,
                      do: "bg-green-600 hover:bg-green-700",
                      else: "bg-orange-600 hover:bg-orange-700"
                    )
                  ]}
                >
                  <.icon
                    name={if @user.disabled, do: "hero-play", else: "hero-pause"}
                    class="w-4 h-4"
                  />
                  {if @user.disabled, do: "Enable User", else: "Disable User"}
                </button>

                <button
                  phx-click="toggle_super_admin"
                  title={if @user.is_super_admin, do: "Remove super admin", else: "Make super admin"}
                  class="px-3 py-2 text-sm font-medium text-white bg-purple-600 hover:bg-purple-700 rounded-md flex items-center gap-2"
                >
                  <.icon
                    name={
                      if @user.is_super_admin,
                        do: "hero-shield-exclamation",
                        else: "hero-shield-check"
                    }
                    class="w-4 h-4"
                  />
                  {if @user.is_super_admin, do: "Remove Admin", else: "Make Admin"}
                </button>

                <button
                  phx-click="delete_user"
                  data-confirm="Are you sure you want to delete this user?"
                  class="px-3 py-2 text-sm font-medium text-white bg-red-600 hover:bg-red-700 rounded-md flex items-center gap-2"
                >
                  <.icon name="hero-trash" class="w-4 h-4" /> Delete User
                </button>
              <% else %>
                <span class="px-3 py-2 text-sm text-gray-500 bg-gray-100 rounded-md dark:bg-gray-700 dark:text-gray-400">
                  This is your account
                </span>
              <% end %>
            </div>
          </div>
        </div>
        
    <!-- User Information -->
        <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
          <div class="px-6 py-4 border-b border-gray-200 dark:border-gray-700">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white">User Information</h2>
          </div>

          <div class="p-6">
            <dl class="grid grid-cols-1 md:grid-cols-2 gap-6">
              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Email</dt>
                <dd class="mt-1 text-sm text-gray-900 dark:text-white">{@user.email}</dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Name</dt>
                <dd class="mt-1 text-sm text-gray-900 dark:text-white">
                  {@user.name || "No name set"}
                </dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Timezone</dt>
                <dd class="mt-1 text-sm text-gray-900 dark:text-white">{@user.timezone || "UTC"}</dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                  Auto Pause on Expand
                </dt>
                <dd class="mt-1 text-sm text-gray-900 dark:text-white">
                  {if @user.auto_pause_on_expand, do: "Yes", else: "No"}
                </dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Super Admin</dt>
                <dd class="mt-1">
                  <span class={[
                    "inline-flex px-2 py-1 text-xs font-semibold rounded-full",
                    if(@user.is_super_admin,
                      do: "bg-purple-100 text-purple-800 dark:bg-purple-800 dark:text-purple-200",
                      else: "bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-200"
                    )
                  ]}>
                    {if @user.is_super_admin, do: "Yes", else: "No"}
                  </span>
                </dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Email Confirmed</dt>
                <dd class="mt-1">
                  <span class={[
                    "inline-flex px-2 py-1 text-xs font-semibold rounded-full",
                    if(@user.confirmed_at,
                      do: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200",
                      else: "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-200"
                    )
                  ]}>
                    {if @user.confirmed_at, do: "Yes", else: "Pending"}
                  </span>
                </dd>
              </div>

              <div>
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">Account Status</dt>
                <dd class="mt-1">
                  <span class={[
                    "inline-flex px-2 py-1 text-xs font-semibold rounded-full",
                    if(@user.disabled,
                      do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200",
                      else: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"
                    )
                  ]}>
                    {if @user.disabled, do: "Disabled", else: "Active"}
                  </span>
                </dd>
              </div>

              <div class="md:col-span-2">
                <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">User ID</dt>
                <dd class="mt-1 text-sm font-mono text-gray-900 dark:text-white break-all">
                  {@user.id}
                </dd>
              </div>
            </dl>
          </div>
        </div>
        
    <!-- Tenant Memberships -->
        <div class="mt-8 bg-white dark:bg-gray-800 shadow rounded-lg">
          <div class="px-6 py-4 border-b border-gray-200 dark:border-gray-700">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white">Tenant Memberships</h2>
          </div>

          <div class="p-6">
            <%= if @tenant_memberships == [] do %>
              <p class="text-sm text-gray-500 dark:text-gray-400">
                This user has no tenant memberships.
              </p>
            <% else %>
              <div class="space-y-4">
                <%= for membership <- @tenant_memberships do %>
                  <div class={[
                    "flex items-center justify-between p-4 rounded-lg",
                    if(membership.disabled,
                      do: "bg-gray-100 dark:bg-gray-800 opacity-75",
                      else: "bg-gray-50 dark:bg-gray-700"
                    )
                  ]}>
                    <div class="flex-1">
                      <h3 class="text-sm font-medium text-gray-900 dark:text-white">
                        <.link
                          navigate={~p"/tenants/#{membership.tenant.id}"}
                          class="hover:text-blue-600 dark:hover:text-blue-400"
                        >
                          {membership.tenant.name}
                        </.link>
                      </h3>
                      <div class="flex items-center gap-2 mt-1">
                        <span class="text-xs text-gray-500 dark:text-gray-400">Role:</span>
                        <span class="capitalize px-1.5 py-0.5 bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200 rounded text-xs">
                          {membership.role}
                        </span>
                        <span class={[
                          "px-1.5 py-0.5 text-xs font-semibold rounded",
                          if(membership.disabled,
                            do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200",
                            else: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"
                          )
                        ]}>
                          {if membership.disabled, do: "Disabled", else: "Active"}
                        </span>
                      </div>
                    </div>

                    <div class="flex items-center gap-2">
                      <button
                        phx-click="toggle_membership_disabled"
                        phx-value-membership_id={membership.id}
                        title={
                          if membership.disabled, do: "Enable membership", else: "Disable membership"
                        }
                        class={[
                          "px-3 py-1 text-xs font-medium rounded-md flex items-center gap-1",
                          if(membership.disabled,
                            do: "text-white bg-green-600 hover:bg-green-700",
                            else: "text-white bg-orange-600 hover:bg-orange-700"
                          )
                        ]}
                      >
                        <.icon
                          name={if membership.disabled, do: "hero-play", else: "hero-pause"}
                          class="w-3 h-3"
                        />
                        {if membership.disabled, do: "Enable", else: "Disable"}
                      </button>
                    </div>
                  </div>
                <% end %>
              </div>
            <% end %>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # Private functions

  defp load_user(user_id) do
    query =
      User
      |> Ash.Query.filter(id == ^user_id)
      |> Ash.Query.load(tenant_memberships: [:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, [user]} -> {:ok, user}
      {:ok, []} -> {:error, :not_found}
      {:error, error} -> {:error, error}
    end
  end
end
