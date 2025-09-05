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

    # Initialize tenant settings form (only if user has permission and tenant exists)
    tenant_form_data =
      if tenant && can_edit_tenant_settings?(membership) do
        %{
          "name" => tenant.name,
          "mask_headers" => Enum.join(tenant.mask_headers || [], "\n"),
          "mask_query_params" => Enum.join(tenant.mask_query_params || [], "\n"),
          "mask_body_patterns" => Enum.join(tenant.mask_body_patterns || [], "\n"),
          "allow_filter_on_masked_data" => tenant.allow_filter_on_masked_data || false,
          "ignored_hosts" => Enum.join(tenant.ignored_hosts || [], "\n"),
          "redaction_enabled" => tenant.redaction_enabled || false,
          "redact_headers" => Enum.join(tenant.redact_headers || [], "\n"),
          "redact_query_params" => Enum.join(tenant.redact_query_params || [], "\n"),
          "redact_body_patterns" => Enum.join(tenant.redact_body_patterns || [], "\n")
        }
      else
        nil
      end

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

    # Load proxy users for this tenant (if user has permission)
    proxy_users =
      if tenant && can_manage_proxy_users?(membership) do
        load_tenant_proxy_users(tenant.id)
      else
        []
      end

    # Load user's tenants for switching
    user_tenants = load_user_tenants(current_user.id)

    # Get client's current IP from socket
    client_ip = get_client_ip(socket)

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:current_tenant, tenant)
      |> assign(:current_membership, membership)
      |> assign(:user_tenants, user_tenants)
      |> assign(:user_form, to_form(user_form_data))
      |> assign(:tenant_form, if(tenant_form_data, do: to_form(tenant_form_data), else: nil))
      |> assign(:password_form, to_form(password_form_data))
      |> assign(:saved, false)
      |> assign(:api_keys, api_keys)
      |> assign(:new_api_key, nil)
      |> assign(:show_api_keys, false)
      |> assign(:api_key_name, "")
      |> assign(:timezone_options, timezone_options)
      |> assign(:proxy_users, proxy_users)
      |> assign(:new_proxy_user, nil)
      |> assign(:show_proxy_password, false)
      |> assign(:client_ip, client_ip)
      # Default to user tab
      |> assign(:active_tab, "user")
      |> assign(:can_edit_tenant, can_edit_tenant_settings?(membership))
      |> assign(:can_manage_proxy, can_manage_proxy_users?(membership))
      |> assign(:can_manage_certificates, can_manage_certificates?(current_user, membership))
      |> assign(:is_super_admin, current_user.is_super_admin || false)
      # IP address management state
      |> assign(:managing_ip_user, nil)
      |> assign(:managing_ip_addresses, [])
      |> assign(:ip_error, nil)
      # Delete exchanges modal state
      |> assign(:show_delete_exchanges_modal, false)
      |> assign(:exchanges_count, 0)
      # Storage management state
      |> assign(:storage_stats, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0})
      |> assign(:show_cleanup_confirmation, false)
      |> then(fn socket ->
        if tenant do
          load_storage_stats(socket, tenant)
        else
          socket
        end
      end)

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
  def handle_event("save_tenant_settings", params, socket) do
    # Check permission
    unless socket.assigns.can_edit_tenant do
      {:noreply, notify_error(socket, "You don't have permission to edit tenant settings")}
    end

    tenant = socket.assigns.current_tenant

    # Parse the form data
    tenant_attrs = %{
      name: params["name"],
      mask_headers: parse_list_field(params["mask_headers"]),
      mask_query_params: parse_list_field(params["mask_query_params"]),
      mask_body_patterns: parse_list_field(params["mask_body_patterns"]),
      allow_filter_on_masked_data: params["allow_filter_on_masked_data"] == "true",
      ignored_hosts: parse_list_field(params["ignored_hosts"]),
      redaction_enabled: params["redaction_enabled"] == "true",
      redact_headers: parse_list_field(params["redact_headers"]),
      redact_query_params: parse_list_field(params["redact_query_params"]),
      redact_body_patterns: parse_list_field(params["redact_body_patterns"])
    }

    # Update tenant settings
    case ReactiveProxy.Accounts.Tenant.update(tenant, tenant_attrs, authorize?: false) do
      {:ok, updated_tenant} ->
        # Update settings cache
        ReactiveProxy.SettingsCache.refresh()

        {:noreply,
         socket
         |> assign(:current_tenant, updated_tenant)
         |> notify_success("Tenant settings updated successfully")
         |> assign(:saved, true)}

      {:error, error} ->
        Logger.error("Failed to update tenant settings: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to update tenant settings")}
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

  @impl true
  def handle_event("create_proxy_user", params, socket) do
    if !socket.assigns.can_manage_proxy do
      {:noreply, notify_error(socket, "You don't have permission to manage proxy users")}
    else
      current_tenant = socket.assigns.current_tenant
      display_name = params["display_name"]
      auth_mode = String.to_atom(params["auth_mode"] || "basic")

      Logger.info(
        "Creating proxy user with display_name: #{display_name}, auth_mode: #{auth_mode}"
      )

      case ReactiveProxy.Accounts.ProxyUser.create(
             %{
               tenant_id: current_tenant.id,
               display_name: display_name,
               active: true,
               auth_mode: auth_mode
             },
             authorize?: false,
             tenant: current_tenant.id
           ) do
        {:ok, proxy_user} ->
          # Get the generated password from metadata (if any)
          generated_password = Map.get(proxy_user.__metadata__ || %{}, :plaintext_password)

          proxy_users = load_tenant_proxy_users(current_tenant.id)

          new_proxy_user =
            if auth_mode == :ip do
              %{
                display_name: display_name,
                auth_mode: :ip,
                id: proxy_user.id
              }
            else
              %{
                username: proxy_user.username,
                password: generated_password,
                display_name: display_name,
                auth_mode: auth_mode
              }
            end

          {:noreply,
           socket
           |> assign(:proxy_users, proxy_users)
           |> assign(:new_proxy_user, new_proxy_user)
           |> notify_success("Proxy user created successfully")}

        {:error, error} ->
          Logger.error("Failed to create proxy user: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to create proxy user")}
      end
    end
  end

  @impl true
  def handle_event("regenerate_proxy_password", %{"id" => proxy_user_id}, socket) do
    unless socket.assigns.can_manage_proxy do
      {:noreply, notify_error(socket, "You don't have permission to manage proxy users")}
    end

    case find_and_regenerate_proxy_user(proxy_user_id, socket.assigns.proxy_users) do
      {:ok, updated_proxy_user} ->
        generated_password = Map.get(updated_proxy_user.__metadata__ || %{}, :plaintext_password)
        proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

        {:noreply,
         socket
         |> assign(:proxy_users, proxy_users)
         |> assign(:new_proxy_user, %{
           username: updated_proxy_user.username,
           password: generated_password,
           display_name: updated_proxy_user.display_name
         })
         |> notify_success("Proxy password regenerated successfully")}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to regenerate proxy password")}
    end
  end

  @impl true
  def handle_event("toggle_proxy_user", %{"id" => proxy_user_id}, socket) do
    unless socket.assigns.can_manage_proxy do
      {:noreply, notify_error(socket, "You don't have permission to manage proxy users")}
    end

    case find_and_toggle_proxy_user(proxy_user_id, socket.assigns.proxy_users) do
      {:ok, _} ->
        proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

        {:noreply,
         socket
         |> assign(:proxy_users, proxy_users)
         |> notify_success("Proxy user status updated")}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to update proxy user")}
    end
  end

  @impl true
  def handle_event("delete_proxy_user", %{"id" => proxy_user_id}, socket) do
    unless socket.assigns.can_manage_proxy do
      {:noreply, notify_error(socket, "You don't have permission to manage proxy users")}
    end

    case find_and_delete_proxy_user(proxy_user_id, socket.assigns.proxy_users) do
      {:ok, _} ->
        proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

        {:noreply,
         socket
         |> assign(:proxy_users, proxy_users)
         |> notify_success("Proxy user deleted successfully")}

      {:error, %Ash.Error.Invalid{errors: errors}} ->
        # Extract the specific error message
        error_msg =
          case errors do
            [%{message: msg} | _] when is_binary(msg) -> msg
            _ -> "Cannot delete this proxy user. Please disable it instead."
          end

        {:noreply, notify_error(socket, error_msg)}

      {:error, _} ->
        {:noreply,
         notify_warning(
           socket,
           "Cannot delete this proxy user. Please disable it instead to preserve audit trail."
         )}
    end
  end

  @impl true
  def handle_event("close_new_proxy_user", _params, socket) do
    {:noreply, assign(socket, :new_proxy_user, nil)}
  end

  @impl true
  def handle_event("manage_ip_addresses", %{"id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))

    if proxy_user do
      # Load IP addresses for this proxy user
      ip_addresses = load_proxy_user_ip_addresses(proxy_user.id, socket.assigns.current_tenant.id)

      {:noreply,
       socket
       |> assign(:managing_ip_user, proxy_user)
       |> assign(:managing_ip_addresses, ip_addresses)
       |> assign(:ip_error, nil)}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("close_ip_management", _params, socket) do
    {:noreply,
     socket
     |> assign(:managing_ip_user, nil)
     |> assign(:managing_ip_addresses, [])
     |> assign(:ip_error, nil)}
  end

  @impl true
  def handle_event("clear_ip_error", _params, socket) do
    {:noreply, assign(socket, :ip_error, nil)}
  end

  @impl true
  def handle_event("add_ip_address", params, socket) do
    proxy_user_id = params["proxy-user-id"]
    ip_address = params["ip"]
    description = params["description"]

    if String.trim(ip_address) == "" do
      {:noreply, assign(socket, :ip_error, "Please enter an IP address")}
    else
      case ReactiveProxy.Accounts.ProxyIpAddress.create(
             %{
               proxy_user_id: proxy_user_id,
               tenant_id: socket.assigns.current_tenant.id,
               ip_address: ip_address,
               description: if(String.trim(description) == "", do: nil, else: description),
               active: true
             },
             authorize?: false,
             tenant: socket.assigns.current_tenant.id
           ) do
        {:ok, _ip_address} ->
          # Reload IP addresses
          ip_addresses =
            load_proxy_user_ip_addresses(proxy_user_id, socket.assigns.current_tenant.id)

          # Reload proxy users to update the main list
          proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

          {:noreply,
           socket
           |> assign(:managing_ip_addresses, ip_addresses)
           |> assign(:proxy_users, proxy_users)
           |> assign(:ip_error, nil)
           |> notify_success("IP address added successfully")}

        {:error, %Ash.Error.Invalid{errors: errors}} ->
          # Extract specific error message
          error_msg =
            case errors do
              [%{message: msg} | _] when is_binary(msg) ->
                msg

              _ ->
                "This IP address is already in use or is invalid. Each IP can only be assigned once."
            end

          Logger.error("Failed to add IP address: #{inspect(errors)}")
          {:noreply, assign(socket, :ip_error, error_msg)}

        {:error, error} ->
          Logger.error("Failed to add IP address: #{inspect(error)}")

          {:noreply,
           assign(
             socket,
             :ip_error,
             "This IP address is already in use or is invalid. Each IP can only be assigned once."
           )}
      end
    end
  end

  @impl true
  def handle_event("toggle_ip_address", %{"id" => ip_id}, socket) do
    case find_and_toggle_ip_address(ip_id, socket.assigns.managing_ip_addresses) do
      {:ok, _} ->
        # Reload IP addresses
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.current_tenant.id
          )

        # Reload proxy users to update the main list
        proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)
         |> assign(:proxy_users, proxy_users)
         |> notify_success("IP address status updated")}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to update IP address")}
    end
  end

  @impl true
  def handle_event("delete_ip_address", %{"id" => ip_id}, socket) do
    case find_and_delete_ip_address(ip_id, socket.assigns.managing_ip_addresses) do
      {:ok, _} ->
        # Reload IP addresses
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.current_tenant.id
          )

        # Reload proxy users to update the main list
        proxy_users = load_tenant_proxy_users(socket.assigns.current_tenant.id)

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)
         |> assign(:proxy_users, proxy_users)
         |> notify_success("IP address deleted successfully")}

      {:error, _} ->
        {:noreply, notify_error(socket, "Failed to delete IP address")}
    end
  end

  @impl true
  def handle_event("toggle_proxy_password", _params, socket) do
    {:noreply, assign(socket, :show_proxy_password, !socket.assigns.show_proxy_password)}
  end

  def handle_event("delete_all_exchanges", _params, socket) do
    require Logger

    # Check permission
    if socket.assigns.can_edit_tenant do
      tenant = socket.assigns.current_tenant
      current_user = socket.assigns.current_user

      if tenant do
        Logger.debug("Delete all exchanges clicked for tenant #{tenant.id} in settings")

        # Delete all exchanges for this tenant
        query =
          ReactiveProxy.Proxy.HttpExchange
          |> Ash.Query.new()

        case Ash.bulk_destroy(query, :destroy, %{},
               tenant: tenant.id,
               actor: current_user,
               return_errors?: true,
               return_records?: false
             ) do
          %Ash.BulkResult{status: :success} ->
            Logger.info("Successfully deleted all exchanges for tenant #{tenant.id}")

            {:noreply,
             socket
             |> notify_success("All HTTP exchanges have been deleted successfully")}

          result ->
            Logger.error("Failed to delete exchanges: #{inspect(result)}")

            {:noreply,
             socket
             |> notify_error("Failed to delete exchanges")}
        end
      else
        {:noreply, notify_error(socket, "No tenant selected")}
      end
    else
      {:noreply, notify_error(socket, "You don't have permission to delete exchanges")}
    end
  end

  def handle_event("show_delete_exchanges_modal", _params, socket) do
    tenant = socket.assigns.current_tenant

    if tenant do
      # Count the exchanges for this tenant
      query =
        ReactiveProxy.Proxy.HttpExchange
        |> Ash.Query.new()

      case Ash.count(query, tenant: tenant.id, authorize?: false) do
        {:ok, count} ->
          {:noreply,
           socket
           |> assign(:exchanges_count, count)
           |> assign(:show_delete_exchanges_modal, true)}

        {:error, _} ->
          {:noreply, notify_error(socket, "Failed to count exchanges")}
      end
    else
      {:noreply, put_flash(socket, :error, "No tenant selected")}
    end
  end

  def handle_event("cancel_delete_exchanges", _params, socket) do
    {:noreply, assign(socket, :show_delete_exchanges_modal, false)}
  end

  def handle_event("confirm_delete_exchanges", _params, socket) do
    # Check permission
    if socket.assigns.can_edit_tenant do
      tenant = socket.assigns.current_tenant
      current_user = socket.assigns.current_user

      if tenant do
        # Delete all exchanges for this tenant
        query =
          ReactiveProxy.Proxy.HttpExchange
          |> Ash.Query.new()

        case Ash.bulk_destroy(query, :destroy, %{},
               tenant: tenant.id,
               actor: current_user,
               return_errors?: false
             ) do
          %Ash.BulkResult{status: :success, records: _records} ->
            {:noreply,
             socket
             |> assign(:show_delete_exchanges_modal, false)
             |> assign(:exchanges_count, 0)
             |> notify_success("All HTTP exchanges have been deleted successfully")}

          _ ->
            {:noreply,
             socket
             |> assign(:show_delete_exchanges_modal, false)
             |> notify_error("Failed to delete exchanges")}
        end
      else
        {:noreply, notify_error(socket, "No tenant selected")}
      end
    else
      {:noreply, notify_error(socket, "You don't have permission to delete exchanges")}
    end
  end

  @impl true
  def handle_event("refresh_storage_stats", _params, socket) do
    socket = load_storage_stats(socket, socket.assigns.current_tenant)
    {:noreply, notify_success(socket, "Storage stats refreshed")}
  end

  @impl true
  def handle_event("show_cleanup_confirmation", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, true)}
  end

  @impl true
  def handle_event("cancel_cleanup", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, false)}
  end

  @impl true
  def handle_event("confirm_cleanup", _params, socket) do
    tenant = socket.assigns.current_tenant
    Logger.info("Cleaning up storage for tenant: #{inspect(tenant.id)}")

    # Ensure tenant_id is a string
    tenant_id =
      case tenant.id do
        <<_::128>> = uuid -> Ecto.UUID.cast!(uuid)
        id when is_binary(id) -> id
        _ -> to_string(tenant.id)
      end

    case ReactiveProxy.BodyStorage.cleanup_tenant_files(tenant_id) do
      {:ok, file_count} ->
        Logger.info("Successfully cleaned up #{file_count} files for tenant #{tenant_id}")

        socket =
          socket
          |> assign(:show_cleanup_confirmation, false)
          |> load_storage_stats(tenant)
          |> notify_success("Cleaned up #{file_count} files successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to cleanup tenant files: #{inspect(reason)}")

        socket =
          socket
          |> assign(:show_cleanup_confirmation, false)
          |> notify_error("Failed to cleanup files: #{inspect(reason)}")

        {:noreply, socket}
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

  defp can_edit_tenant_settings?(nil), do: false

  defp can_edit_tenant_settings?(membership) do
    membership.role in [:tenant_admin]
  end

  # Allow super admins to access certificates even without tenant_admin role
  defp can_manage_certificates?(user, membership) do
    (user && user.is_super_admin) || can_edit_tenant_settings?(membership)
  end

  defp can_manage_proxy_users?(nil), do: false

  defp can_manage_proxy_users?(membership) do
    membership.role in [:tenant_admin, :mock_admin]
  end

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

  defp load_tenant_proxy_users(tenant_id) do
    query =
      ReactiveProxy.Accounts.ProxyUser
      |> Ash.Query.filter(tenant_id == ^tenant_id)
      |> Ash.Query.load([:total_requests, :last_used_at, :ip_addresses])

    # Add tenant context to the read operation
    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, users} ->
        Logger.info("Loaded #{length(users)} proxy users for tenant #{tenant_id}")
        users

      {:error, error} ->
        Logger.error("Failed to load proxy users: #{inspect(error)}")
        []
    end
  end

  defp load_user_tenants(user_id) do
    query =
      ReactiveProxy.Accounts.UserTenantMembership
      |> Ash.Query.filter(user_id: user_id)
      |> Ash.Query.load([:tenant])

    case Ash.read(query, authorize?: false) do
      {:ok, memberships} ->
        Enum.map(memberships, fn m ->
          %{
            id: m.tenant.id,
            name: m.tenant.name,
            role: m.role
          }
        end)

      _ ->
        []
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

  defp find_and_regenerate_proxy_user(proxy_user_id, proxy_users) do
    case Enum.find(proxy_users, &(&1.id == proxy_user_id)) do
      nil ->
        {:error, :not_found}

      proxy_user ->
        ReactiveProxy.Accounts.ProxyUser.regenerate(
          proxy_user,
          authorize?: false,
          tenant: proxy_user.tenant_id
        )
    end
  end

  defp find_and_toggle_proxy_user(proxy_user_id, proxy_users) do
    case Enum.find(proxy_users, &(&1.id == proxy_user_id)) do
      nil ->
        {:error, :not_found}

      proxy_user ->
        ReactiveProxy.Accounts.ProxyUser.update(
          proxy_user,
          %{active: !proxy_user.active},
          authorize?: false,
          tenant: proxy_user.tenant_id
        )
    end
  end

  defp find_and_delete_proxy_user(proxy_user_id, proxy_users) do
    case Enum.find(proxy_users, &(&1.id == proxy_user_id)) do
      nil ->
        {:error, :not_found}

      proxy_user ->
        case ReactiveProxy.Accounts.ProxyUser.destroy(
               proxy_user,
               authorize?: false,
               tenant: proxy_user.tenant_id
             ) do
          :ok -> {:ok, proxy_user}
          error -> error
        end
    end
  end

  defp load_proxy_user_ip_addresses(proxy_user_id, tenant_id) do
    query =
      ReactiveProxy.Accounts.ProxyIpAddress
      |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
      |> Ash.Query.load([:total_requests, :last_used_at])

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, addresses} ->
        addresses

      {:error, error} ->
        Logger.error("Failed to load IP addresses: #{inspect(error)}")
        []
    end
  end

  defp find_and_toggle_ip_address(ip_id, ip_addresses) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        ReactiveProxy.Accounts.ProxyIpAddress.update(
          ip_address,
          %{active: !ip_address.active},
          authorize?: false,
          tenant: ip_address.tenant_id
        )
    end
  end

  defp find_and_delete_ip_address(ip_id, ip_addresses) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        case ReactiveProxy.Accounts.ProxyIpAddress.destroy(
               ip_address,
               authorize?: false,
               tenant: ip_address.tenant_id
             ) do
          :ok -> {:ok, ip_address}
          error -> error
        end
    end
  end

  defp format_auth_mode(:basic), do: "Password"
  defp format_auth_mode(:ip), do: "IP Only"
  defp format_auth_mode(:both), do: "Password + IP"
  defp format_auth_mode(_), do: "Unknown"

  defp parse_list_field(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_list_field(_), do: []

  defp get_client_ip(socket) do
    case socket.assigns[:peer_data] do
      %{address: {a, b, c, d}} -> "#{a}.#{b}.#{c}.#{d}"
      _ -> "Unknown"
    end
  end

  defp load_storage_stats(socket, tenant) do
    {:ok, stats} = ReactiveProxy.BodyStorage.get_tenant_storage_stats(tenant.id)
    assign(socket, :storage_stats, stats)
  end

  defp format_bytes(bytes) when is_integer(bytes) do
    bytes
    |> Integer.to_string()
    |> String.graphemes()
    |> Enum.reverse()
    |> Enum.chunk_every(3)
    |> Enum.map(&Enum.reverse/1)
    |> Enum.reverse()
    |> Enum.join(",")
  end

  defp format_bytes(_), do: "0"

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
        
    <!-- Tenant Switcher (if user has multiple tenants) -->
        <%= if length(@user_tenants) > 1 do %>
          <div class="mb-6 p-4 bg-blue-50 dark:bg-blue-900/20 rounded-lg border border-blue-200 dark:border-blue-800">
            <div class="flex items-center justify-between">
              <div>
                <label class="text-sm font-medium text-gray-700 dark:text-gray-300">
                  Current Organization:
                </label>
                <span class="ml-2 text-lg font-semibold text-gray-900 dark:text-white">
                  {@current_tenant.name}
                </span>
                <span class="ml-2 px-2 py-1 text-xs bg-blue-100 dark:bg-blue-800 text-blue-800 dark:text-blue-200 rounded">
                  {@current_membership.role}
                </span>
              </div>
              <div class="flex gap-2">
                <%= for tenant <- @user_tenants, tenant.id != @current_tenant.id do %>
                <% end %>
              </div>
            </div>
          </div>
        <% end %>
        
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

            <%= if @can_edit_tenant do %>
              <button
                phx-click="switch_tab"
                phx-value-tab="tenant"
                class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                  if @active_tab == "tenant" do
                    "border-blue-500 text-blue-600 dark:text-blue-400"
                  else
                    "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                  end}
              >
                Organization Settings
              </button>
            <% end %>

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

            <%= if @can_manage_proxy do %>
              <button
                phx-click="switch_tab"
                phx-value-tab="proxy"
                class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                  if @active_tab == "proxy" do
                    "border-blue-500 text-blue-600 dark:text-blue-400"
                  else
                    "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                  end}
              >
                Proxy Users
              </button>
            <% end %>

            <%= if @can_manage_certificates do %>
              <.link
                navigate={~p"/certificates"}
                class="whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
              >
                SSL Certificates
              </.link>
            <% end %>

            <%= if @can_edit_tenant do %>
              <button
                phx-click="switch_tab"
                phx-value-tab="data"
                class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                  if @active_tab == "data" do
                    "border-blue-500 text-blue-600 dark:text-blue-400"
                  else
                    "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                  end}
              >
                Data
              </button>
            <% end %>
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
          
    <!-- Tenant Settings Tab -->
          <%= if @active_tab == "tenant" && @can_edit_tenant do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
              <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">
                Organization Settings - {@current_tenant.name}
              </h2>

              <.form for={@tenant_form} phx-submit="save_tenant_settings" class="space-y-6">
                <!-- Organization Name -->
                <div>
                  <label
                    for="name"
                    class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                  >
                    Organization Name
                  </label>
                  <input
                    type="text"
                    name="name"
                    id="name"
                    value={@tenant_form[:name].value}
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>
                
    <!-- Data Masking Section -->
                <div class="border-t pt-4">
                  <h3 class="text-md font-semibold mb-3 text-gray-800 dark:text-gray-200">
                    Data Masking (UI Display Only)
                  </h3>

                  <div class="space-y-4">
                    <div>
                      <label
                        for="mask_headers"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Masked Headers
                      </label>
                      <textarea
                        name="mask_headers"
                        id="mask_headers"
                        rows="3"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="Authorization&#10;X-API-Key&#10;Cookie"
                      ><%= @tenant_form[:mask_headers].value %></textarea>
                      <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                        One header name per line. These will be masked in the UI but stored in full.
                      </p>
                    </div>

                    <div>
                      <label
                        for="mask_query_params"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Masked Query Parameters
                      </label>
                      <textarea
                        name="mask_query_params"
                        id="mask_query_params"
                        rows="3"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="api_key&#10;token&#10;secret"
                      ><%= @tenant_form[:mask_query_params].value %></textarea>
                      <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                        One parameter name per line.
                      </p>
                    </div>

                    <div>
                      <label
                        for="mask_body_patterns"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                      >
                        Body Masking Patterns (Regex)
                      </label>
                      <textarea
                        name="mask_body_patterns"
                        id="mask_body_patterns"
                        rows="3"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder='"password":\s*"[^"]*"&#10;"apiKey":\s*"[^"]*"'
                      ><%= @tenant_form[:mask_body_patterns].value %></textarea>
                      <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                        One regex pattern per line.
                      </p>
                    </div>

                    <div>
                      <label class="flex items-center">
                        <input
                          type="checkbox"
                          name="allow_filter_on_masked_data"
                          value="true"
                          checked={@tenant_form[:allow_filter_on_masked_data].value}
                          class="mr-2 rounded border-gray-300 text-blue-600 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600"
                        />
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Allow filtering on masked data
                        </span>
                      </label>
                      <p class="text-xs text-gray-500 dark:text-gray-400 mt-1 ml-6">
                        When enabled, users can search for masked values using the original data
                      </p>
                    </div>
                  </div>
                </div>
                
    <!-- Data Redaction Section -->
                <div class="border-t pt-4">
                  <h3 class="text-md font-semibold mb-3 text-gray-800 dark:text-gray-200">
                    Data Redaction (Permanent Removal)
                  </h3>

                  <div class="bg-red-50 dark:bg-red-900/20 p-4 rounded-md mb-4">
                    <p class="text-sm text-red-800 dark:text-red-200">
                      <strong>Warning:</strong>
                      Redaction permanently removes data before storage. This cannot be undone.
                    </p>
                  </div>

                  <div class="space-y-4">
                    <div>
                      <label class="flex items-center">
                        <input
                          type="checkbox"
                          name="redaction_enabled"
                          value="true"
                          checked={@tenant_form[:redaction_enabled].value}
                          class="mr-2 rounded border-gray-300 text-red-600 focus:ring-red-500 dark:bg-gray-700 dark:border-gray-600"
                        />
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Enable permanent data redaction
                        </span>
                      </label>
                    </div>

                    <%= if @tenant_form[:redaction_enabled].value do %>
                      <div>
                        <label
                          for="redact_headers"
                          class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                        >
                          Redacted Headers
                        </label>
                        <textarea
                          name="redact_headers"
                          id="redact_headers"
                          rows="3"
                          class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white"
                        ><%= @tenant_form[:redact_headers].value %></textarea>
                      </div>

                      <div>
                        <label
                          for="redact_query_params"
                          class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                        >
                          Redacted Query Parameters
                        </label>
                        <textarea
                          name="redact_query_params"
                          id="redact_query_params"
                          rows="3"
                          class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white"
                        ><%= @tenant_form[:redact_query_params].value %></textarea>
                      </div>

                      <div>
                        <label
                          for="redact_body_patterns"
                          class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                        >
                          Body Redaction Patterns (Regex)
                        </label>
                        <textarea
                          name="redact_body_patterns"
                          id="redact_body_patterns"
                          rows="3"
                          class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white"
                        ><%= @tenant_form[:redact_body_patterns].value %></textarea>
                      </div>
                    <% end %>
                  </div>
                </div>
                
    <!-- Ignored Hosts Section -->
                <div class="border-t pt-4">
                  <h3 class="text-md font-semibold mb-3 text-gray-800 dark:text-gray-200">
                    Proxy Configuration
                  </h3>

                  <div>
                    <label
                      for="ignored_hosts"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1"
                    >
                      Ignored Hosts (Passthrough)
                    </label>
                    <textarea
                      name="ignored_hosts"
                      id="ignored_hosts"
                      rows="3"
                      class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="*.internal.com&#10;localhost&#10;192.168.*"
                    ><%= @tenant_form[:ignored_hosts].value %></textarea>
                    <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                      One hostname pattern per line. These hosts will not be intercepted or recorded.
                    </p>
                  </div>
                </div>

                <div class="pt-4">
                  <button
                    type="submit"
                    class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-blue-500"
                  >
                    Save Organization Settings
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
                  download="alive-proxy-ca.crt"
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
          
    <!-- Proxy Users Tab -->
          <%= if @active_tab == "proxy" && @can_manage_proxy do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
              <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">Proxy Users</h2>
              
    <!-- Create new proxy user -->
              <div class="mb-6">
                <div class="flex gap-2">
                  <input
                    type="text"
                    id="new_proxy_display_name"
                    placeholder="Display name (shown in logs)"
                    class="flex-1 px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                  <select
                    id="new_proxy_auth_mode"
                    class="px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <option value="basic">Password Only</option>
                    <option value="ip">IP Address Only</option>
                    <option value="both">Password + IP Address</option>
                  </select>
                  <button
                    phx-click="create_proxy_user"
                    phx-value-display_name=""
                    phx-value-auth_mode=""
                    onclick="this.setAttribute('phx-value-display_name', document.getElementById('new_proxy_display_name').value); this.setAttribute('phx-value-auth_mode', document.getElementById('new_proxy_auth_mode').value)"
                    class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700"
                  >
                    Create Proxy User
                  </button>
                </div>
              </div>
              
    <!-- New proxy user credentials display -->
              <%= if @new_proxy_user do %>
                <div class="mb-6 p-4 bg-green-50 dark:bg-green-900/20 border border-green-200 dark:border-green-800 rounded-lg">
                  <div class="flex items-start justify-between">
                    <div class="flex-1">
                      <p class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                        <%= if @new_proxy_user.auth_mode == :ip do %>
                          Proxy user created! Configure IP addresses below to enable access.
                        <% else %>
                          Proxy user created! Save these credentials - the password won't be shown again.
                        <% end %>
                      </p>
                      <div class="space-y-2">
                        <div>
                          <span class="text-sm text-gray-600 dark:text-gray-400">Display Name:</span>
                          <code class="ml-2 px-2 py-1 bg-white dark:bg-gray-800 border border-green-300 dark:border-green-700 rounded text-sm">
                            {@new_proxy_user.display_name}
                          </code>
                        </div>
                        <div>
                          <span class="text-sm text-gray-600 dark:text-gray-400">Auth Mode:</span>
                          <code class="ml-2 px-2 py-1 bg-white dark:bg-gray-800 border border-green-300 dark:border-green-700 rounded text-sm">
                            {format_auth_mode(@new_proxy_user.auth_mode)}
                          </code>
                        </div>
                        <%= if @new_proxy_user.auth_mode != :ip do %>
                          <div>
                            <span class="text-sm text-gray-600 dark:text-gray-400">Username:</span>
                            <code class="ml-2 px-2 py-1 bg-white dark:bg-gray-800 border border-green-300 dark:border-green-700 rounded text-sm font-mono">
                              {@new_proxy_user.username}
                            </code>
                          </div>
                          <div>
                            <span class="text-sm text-gray-600 dark:text-gray-400">Password:</span>
                            <code class="ml-2 px-2 py-1 bg-white dark:bg-gray-800 border border-green-300 dark:border-green-700 rounded text-sm font-mono">
                              <%= if @show_proxy_password do %>
                                {@new_proxy_user.password}
                              <% else %>
                                ••••••••••••••••
                              <% end %>
                            </code>
                            <button
                              phx-click="toggle_proxy_password"
                              class="ml-2 text-blue-600 hover:text-blue-800 dark:text-blue-400"
                            >
                              <.icon
                                name={if @show_proxy_password, do: "hero-eye-slash", else: "hero-eye"}
                                class="w-4 h-4"
                              />
                            </button>
                            <button
                              onclick={"navigator.clipboard.writeText('#{@new_proxy_user.password}')"}
                              class="ml-2 text-green-600 hover:text-green-800 dark:text-green-400"
                            >
                              <.icon name="hero-clipboard-document" class="w-4 h-4" />
                            </button>
                          </div>
                        <% end %>
                      </div>
                    </div>
                    <button
                      phx-click="close_new_proxy_user"
                      class="ml-4 text-green-600 hover:text-green-800 dark:text-green-400 dark:hover:text-green-200"
                    >
                      <.icon name="hero-x-mark" class="w-5 h-5" />
                    </button>
                  </div>
                </div>
              <% end %>
              
    <!-- Existing proxy users list -->
              <div class="space-y-2">
                <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Active Proxy Users
                </h3>

                <%= if @proxy_users == [] do %>
                  <p class="text-gray-500 dark:text-gray-400 text-sm">No proxy users created yet.</p>
                <% else %>
                  <div class="space-y-2">
                    <%= for user <- @proxy_users do %>
                      <div class="flex items-center justify-between p-3 bg-gray-50 dark:bg-gray-700 rounded-lg">
                        <div class="flex-1">
                          <div class="flex items-center gap-2">
                            <span class="font-medium text-gray-900 dark:text-white">
                              {user.display_name}
                            </span>
                            <code class="text-xs text-gray-600 dark:text-gray-400 font-mono">
                              {user.username}
                            </code>
                            <%= if user.active do %>
                              <span class="px-2 py-0.5 text-xs bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200 rounded">
                                Active
                              </span>
                            <% else %>
                              <span class="px-2 py-0.5 text-xs bg-gray-100 text-gray-800 dark:bg-gray-600 dark:text-gray-300 rounded">
                                Inactive
                              </span>
                            <% end %>
                            <span class="px-2 py-0.5 text-xs bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200 rounded">
                              {format_auth_mode(user.auth_mode)}
                            </span>
                          </div>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            Requests: {user.total_requests || 0}
                            <%= if user.last_used_at do %>
                              • Last used: {Calendar.strftime(user.last_used_at, "%Y-%m-%d %H:%M")}
                            <% end %>
                          </p>
                          <%= if user.auth_mode in [:ip, :both] do %>
                            <p class="text-xs text-blue-600 dark:text-blue-400 mt-1">
                              IP Addresses:
                              <%= if user.ip_addresses && length(user.ip_addresses) > 0 do %>
                                {Enum.map_join(user.ip_addresses, ", ", & &1.ip_address)}
                              <% else %>
                                None configured - proxy access disabled
                              <% end %>
                            </p>
                          <% end %>
                        </div>
                        <div class="flex items-center gap-2">
                          <%= if user.auth_mode in [:ip, :both] do %>
                            <button
                              phx-click="manage_ip_addresses"
                              phx-value-id={user.id}
                              title="Manage IP addresses"
                              class="text-green-600 hover:text-green-800 dark:text-green-400"
                            >
                              <.icon name="hero-globe-alt" class="w-4 h-4" />
                            </button>
                          <% end %>
                          <%= if user.auth_mode in [:basic, :both] do %>
                            <button
                              phx-click="regenerate_proxy_password"
                              phx-value-id={user.id}
                              title="Regenerate password"
                              class="text-blue-600 hover:text-blue-800 dark:text-blue-400"
                            >
                              <.icon name="hero-key" class="w-4 h-4" />
                            </button>
                          <% end %>
                          <button
                            phx-click="toggle_proxy_user"
                            phx-value-id={user.id}
                            title={if user.active, do: "Deactivate", else: "Activate"}
                            class="text-gray-600 hover:text-gray-800 dark:text-gray-400"
                          >
                            <.icon
                              name={if user.active, do: "hero-pause", else: "hero-play"}
                              class="w-4 h-4"
                            />
                          </button>
                          <button
                            phx-click="delete_proxy_user"
                            phx-value-id={user.id}
                            data-confirm="Are you sure you want to delete this proxy user?"
                            class="text-red-600 hover:text-red-800 dark:text-red-400"
                          >
                            <.icon name="hero-trash" class="w-4 h-4" />
                          </button>
                        </div>
                      </div>
                    <% end %>
                  </div>
                <% end %>
              </div>
            </div>
          <% end %>
          
    <!-- Data Tab -->
          <%= if @active_tab == "data" && @can_edit_tenant do %>
            <div class="space-y-6">
              <!-- Storage Section -->
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white mb-4">
                    Storage Cleanup
                  </h3>
                  
    <!-- Storage Statistics -->
                  <div class="mb-6">
                    <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-3">
                      Storage Usage
                    </h4>
                    <dl class="grid grid-cols-1 gap-4 sm:grid-cols-3 p-4 bg-gray-50 dark:bg-gray-700 rounded-md">
                      <div>
                        <dt class="text-xs font-medium text-gray-500 dark:text-gray-400">
                          Total Files
                        </dt>
                        <dd class="text-2xl font-semibold text-gray-900 dark:text-white">
                          {Map.get(@storage_stats, :file_count, 0)}
                        </dd>
                      </div>
                      <div>
                        <dt class="text-xs font-medium text-gray-500 dark:text-gray-400">
                          Storage Used
                        </dt>
                        <dd class="text-2xl font-semibold text-gray-900 dark:text-white">
                          {Map.get(@storage_stats, :total_size_mb, 0)} MB
                        </dd>
                      </div>
                      <div>
                        <dt class="text-xs font-medium text-gray-500 dark:text-gray-400">
                          Total Bytes
                        </dt>
                        <dd class="text-2xl font-semibold text-gray-900 dark:text-white">
                          {format_bytes(Map.get(@storage_stats, :total_size_bytes, 0))}
                        </dd>
                      </div>
                    </dl>
                  </div>

                  <p class="text-sm text-gray-500 dark:text-gray-400 mb-4">
                    Remove all stored HTTP request and response bodies for this organization.
                    This action cannot be undone.
                  </p>
                  <div class="flex items-center gap-3">
                    <button
                      type="button"
                      phx-click="show_cleanup_confirmation"
                      class="px-4 py-2 text-sm font-medium text-white bg-red-600 hover:bg-red-700 rounded-md focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-red-500"
                    >
                      <.icon name="hero-trash" class="w-4 h-4 inline mr-1.5" /> Clean Up Storage
                    </button>
                    <button
                      type="button"
                      phx-click="refresh_storage_stats"
                      class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                    >
                      <.icon name="hero-arrow-path" class="w-4 h-4 inline mr-1.5" /> Refresh Stats
                    </button>
                  </div>
                </div>
              </div>
              
    <!-- HTTP Exchanges Section -->
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white mb-4">
                    HTTP Exchanges
                  </h3>
                  <p class="text-sm text-gray-500 dark:text-gray-400 mb-4">
                    Delete all HTTP exchange records for this organization. This will remove all request and response data including metadata.
                    This action cannot be undone.
                  </p>
                  <button
                    type="button"
                    phx-click="show_delete_exchanges_modal"
                    class="px-4 py-2 text-sm font-medium text-white bg-red-600 hover:bg-red-700 rounded-md focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-red-500"
                  >
                    <.icon name="hero-trash" class="w-4 h-4 inline mr-1.5" /> Delete All Exchanges
                  </button>
                </div>
              </div>
            </div>
          <% end %>
        </div>
      </div>
      
    <!-- IP Address Management Modal -->
      <%= if @managing_ip_user do %>
        <div class="fixed inset-0 bg-black bg-opacity-50 flex items-center justify-center z-50">
          <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-2xl w-full mx-4 max-h-[80vh] overflow-y-auto">
            <div class="flex justify-between items-center mb-4">
              <h3 class="text-lg font-semibold text-gray-900 dark:text-white">
                Manage IP Addresses for {@managing_ip_user.display_name}
              </h3>
              <button
                phx-click="close_ip_management"
                class="text-gray-400 hover:text-gray-600 dark:hover:text-gray-200"
              >
                <.icon name="hero-x-mark" class="w-5 h-5" />
              </button>
            </div>
            
    <!-- Add new IP address -->
            <div class="mb-4">
              <div class="flex gap-2">
                <input
                  type="text"
                  id="new_ip_address"
                  placeholder="Enter IP address (e.g., 192.168.1.100)"
                  phx-keyup="clear_ip_error"
                  phx-debounce="500"
                  class={"flex-1 px-3 py-2 border rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:text-white " <> 
                    if @ip_error do
                      "border-red-500 dark:border-red-500"
                    else
                      "border-gray-300 dark:border-gray-600"
                    end}
                />
                <input
                  type="text"
                  id="new_ip_description"
                  placeholder="Description (optional)"
                  class="flex-1 px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                />
                <button
                  phx-click="add_ip_address"
                  phx-value-proxy-user-id={@managing_ip_user.id}
                  phx-value-ip=""
                  phx-value-description=""
                  onclick="this.setAttribute('phx-value-ip', document.getElementById('new_ip_address').value); this.setAttribute('phx-value-description', document.getElementById('new_ip_description').value)"
                  class="px-4 py-2 bg-blue-600 text-white rounded-md hover:bg-blue-700"
                >
                  Add IP
                </button>
              </div>
              <%= if @ip_error do %>
                <div class="mt-2 p-3 bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded-md">
                  <div class="flex">
                    <div class="flex-shrink-0">
                      <svg class="h-5 w-5 text-red-400" viewBox="0 0 20 20" fill="currentColor">
                        <path
                          fill-rule="evenodd"
                          d="M10 18a8 8 0 100-16 8 8 0 000 16zM8.707 7.293a1 1 0 00-1.414 1.414L8.586 10l-1.293 1.293a1 1 0 101.414 1.414L10 11.414l1.293 1.293a1 1 0 001.414-1.414L11.414 10l1.293-1.293a1 1 0 00-1.414-1.414L10 8.586 8.707 7.293z"
                          clip-rule="evenodd"
                        />
                      </svg>
                    </div>
                    <div class="ml-3">
                      <p class="text-sm text-red-800 dark:text-red-200">
                        {@ip_error}
                      </p>
                    </div>
                  </div>
                </div>
              <% else %>
                <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                  Maximum 10 IP addresses per proxy user. Each IP can only be assigned once across all users.
                </p>
              <% end %>
            </div>
            
    <!-- Existing IP addresses -->
            <div class="space-y-2">
              <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Configured IP Addresses
              </h4>
              <%= if @managing_ip_addresses == [] do %>
                <p class="text-gray-500 dark:text-gray-400 text-sm">
                  No IP addresses configured. Add at least one IP address to enable proxy access.
                </p>
              <% else %>
                <div class="space-y-2">
                  <%= for ip_addr <- @managing_ip_addresses do %>
                    <div class="flex items-center justify-between p-3 bg-gray-50 dark:bg-gray-700 rounded-lg">
                      <div class="flex-1">
                        <div class="flex items-center gap-2">
                          <code class="font-mono text-sm text-gray-900 dark:text-white">
                            {ip_addr.ip_address}
                          </code>
                          <%= if ip_addr.active do %>
                            <span class="px-2 py-0.5 text-xs bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200 rounded">
                              Active
                            </span>
                          <% else %>
                            <span class="px-2 py-0.5 text-xs bg-gray-100 text-gray-800 dark:bg-gray-600 dark:text-gray-300 rounded">
                              Inactive
                            </span>
                          <% end %>
                        </div>
                        <%= if ip_addr.description do %>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            {ip_addr.description}
                          </p>
                        <% end %>
                        <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                          Requests: {ip_addr.total_requests || 0}
                          <%= if ip_addr.last_used_at do %>
                            • Last used: {Calendar.strftime(ip_addr.last_used_at, "%Y-%m-%d %H:%M")}
                          <% end %>
                        </p>
                      </div>
                      <div class="flex items-center gap-2">
                        <button
                          phx-click="toggle_ip_address"
                          phx-value-id={ip_addr.id}
                          title={if ip_addr.active, do: "Deactivate", else: "Activate"}
                          class="text-gray-600 hover:text-gray-800 dark:text-gray-400"
                        >
                          <.icon
                            name={if ip_addr.active, do: "hero-pause", else: "hero-play"}
                            class="w-4 h-4"
                          />
                        </button>
                        <button
                          phx-click="delete_ip_address"
                          phx-value-id={ip_addr.id}
                          data-confirm="Are you sure you want to delete this IP address?"
                          class="text-red-600 hover:text-red-800 dark:text-red-400"
                        >
                          <.icon name="hero-trash" class="w-4 h-4" />
                        </button>
                      </div>
                    </div>
                  <% end %>
                </div>
              <% end %>
            </div>
          </div>
        </div>
      <% end %>
      
    <!-- Delete Exchanges Confirmation Modal -->
      <%= if @show_delete_exchanges_modal do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <div class="sm:flex sm:items-start">
                <div class="mx-auto flex h-12 w-12 flex-shrink-0 items-center justify-center rounded-full bg-red-100 sm:mx-0 sm:h-10 sm:w-10">
                  <.icon name="hero-exclamation-triangle" class="h-6 w-6 text-red-600" />
                </div>
                <div class="mt-3 text-center sm:ml-4 sm:mt-0 sm:text-left">
                  <h3 class="text-base font-semibold leading-6 text-gray-900 dark:text-white">
                    Delete All HTTP Exchanges
                  </h3>
                  <div class="mt-2">
                    <p class="text-sm text-gray-500 dark:text-gray-400">
                      Are you sure you want to delete all HTTP exchange records for this organization?
                      This will permanently remove
                      <span class="font-semibold">{@exchanges_count}</span>
                      records.
                    </p>
                    <p class="text-sm text-red-600 dark:text-red-400 mt-2 font-medium">
                      This action cannot be undone. All request and response data including metadata will be lost.
                    </p>
                  </div>
                </div>
              </div>
              <div class="mt-5 sm:mt-4 sm:flex sm:flex-row-reverse">
                <button
                  type="button"
                  phx-click="confirm_delete_exchanges"
                  class="inline-flex w-full justify-center rounded-md bg-red-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-red-500 sm:ml-3 sm:w-auto"
                >
                  Delete All Records
                </button>
                <button
                  type="button"
                  phx-click="cancel_delete_exchanges"
                  class="mt-3 inline-flex w-full justify-center rounded-md bg-white dark:bg-gray-800 px-3 py-2 text-sm font-semibold text-gray-900 dark:text-gray-200 shadow-sm ring-1 ring-inset ring-gray-300 dark:ring-gray-700 hover:bg-gray-50 dark:hover:bg-gray-700 sm:mt-0 sm:w-auto"
                >
                  Cancel
                </button>
              </div>
            </div>
          </div>
        </div>
      <% end %>
      
    <!-- Storage Cleanup Confirmation Modal -->
      <%= if @show_cleanup_confirmation do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <div class="sm:flex sm:items-start">
                <div class="mx-auto flex h-12 w-12 flex-shrink-0 items-center justify-center rounded-full bg-red-100 sm:mx-0 sm:h-10 sm:w-10">
                  <.icon name="hero-trash" class="h-6 w-6 text-red-600" />
                </div>
                <div class="mt-3 text-center sm:ml-4 sm:mt-0 sm:text-left">
                  <h3 class="text-base font-semibold leading-6 text-gray-900 dark:text-white">
                    Clean Up Storage
                  </h3>
                  <div class="mt-2">
                    <p class="text-sm text-gray-500 dark:text-gray-400">
                      Are you sure you want to delete all stored body files for {@current_tenant.name}?
                      This will permanently remove
                      <span class="font-semibold">{Map.get(@storage_stats, :file_count, 0)}</span>
                      files totaling <span class="font-semibold">{Map.get(@storage_stats, :total_size_mb, 0)} MB</span>.
                    </p>
                    <p class="text-sm text-red-600 dark:text-red-400 mt-2 font-medium">
                      This action cannot be undone. HTTP exchange metadata will be preserved, but the body content will be lost.
                    </p>
                  </div>
                </div>
              </div>
              <div class="mt-5 sm:mt-4 sm:flex sm:flex-row-reverse">
                <button
                  type="button"
                  phx-click="confirm_cleanup"
                  class="inline-flex w-full justify-center rounded-md bg-red-600 px-3 py-2 text-sm font-semibold text-white shadow-sm hover:bg-red-500 sm:ml-3 sm:w-auto"
                >
                  Delete All Files
                </button>
                <button
                  type="button"
                  phx-click="cancel_cleanup"
                  class="mt-3 inline-flex w-full justify-center rounded-md bg-white dark:bg-gray-800 px-3 py-2 text-sm font-semibold text-gray-900 dark:text-gray-200 shadow-sm ring-1 ring-inset ring-gray-300 dark:ring-gray-700 hover:bg-gray-50 dark:hover:bg-gray-700 sm:mt-0 sm:w-auto"
                >
                  Cancel
                </button>
              </div>
            </div>
          </div>
        </div>
      <% end %>
    </Layouts.app>
    """
  end
end
