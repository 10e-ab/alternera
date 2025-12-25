defmodule ReactiveProxyWeb.TenantShowLive do
  @moduledoc """
  LiveView for displaying and editing a single tenant's details and settings.
  Uses a tabbed interface similar to the settings page.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.Accounts.ProxyIpAddress
  alias ReactiveProxy.Accounts.{ProxyUser, Tenant, User, UserTenantMembership}
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Proxy.PassthroughStats
  alias ReactiveProxy.Proxy.RuleExecution
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Proxy.WebSocketSession
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.SSL.CertificateError
  alias ReactiveProxy.SSL.CertificateManager

  alias ReactiveProxy.SSL.{
    CertificateExtractor,
    CertificateHelper,
    TenantCertificate,
    UpstreamCaCertificate
  }

  alias ReactiveProxy.Testing.Test
  alias ReactiveProxy.Testing.TestExecution
  alias ReactiveProxy.Workers.DataCleanupWorker

  import ReactiveProxyWeb.NotificationHelpers
  require Ash.Query
  import Ash.Expr

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => tenant_id} = params, _session, socket) do
    current_user = socket.assigns.current_user
    current_uri = build_tenant_uri(tenant_id, params)

    # Check if user is a super admin or tenant admin for this specific tenant
    cond do
      current_user.is_super_admin ->
        mount_tenant_page(tenant_id, current_user, socket, true, current_uri, params)

      tenant_admin_for?(current_user, tenant_id) ->
        mount_tenant_page(tenant_id, current_user, socket, false, current_uri, params)

      true ->
        socket =
          socket
          |> notify_error("You don't have permission to access this tenant page")
          |> redirect(to: ~p"/")

        {:ok, socket}
    end
  end

  defp mount_tenant_page(tenant_id, current_user, socket, is_super_admin, current_uri, params) do
    case load_tenant(tenant_id) do
      {:ok, tenant} ->
        mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params)

      {:error, error} ->
        mount_tenant_error(socket, tenant_id, error, is_super_admin)
    end
  end

  defp mount_tenant_success(socket, tenant, current_user, is_super_admin, current_uri, params) do
    {show_extract_form, extract_form_data} = extract_mount_cert_form_state(params)
    active_tab = params["tenants_tab"] || "settings"

    socket =
      socket
      |> assign_base_tenant_state(tenant, current_user, is_super_admin, current_uri, active_tab)
      |> assign_modal_states()
      |> assign_cert_form_states(show_extract_form, extract_form_data)
      |> load_tenant_stats(tenant)
      |> load_tenant_users(tenant)
      |> load_proxy_users(tenant)
      |> load_api_keys(tenant)
      |> load_certificates(tenant)
      |> load_storage_stats(tenant)
      |> load_ca_certificates(tenant)
      |> load_environments_and_variables(tenant)
      |> maybe_load_data_stats(active_tab)

    {:ok, socket}
  end

  defp mount_tenant_error(socket, tenant_id, error, is_super_admin) do
    Logger.error("Failed to load tenant #{tenant_id}: #{inspect(error)}")
    redirect_path = if is_super_admin, do: ~p"/admin", else: ~p"/"

    socket =
      socket
      |> notify_error("Tenant not found")
      |> redirect(to: redirect_path)

    {:ok, socket}
  end

  defp extract_mount_cert_form_state(params) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {false, %{}}
    end
  end

  defp assign_base_tenant_state(
         socket,
         tenant,
         current_user,
         is_super_admin,
         current_uri,
         active_tab
       ) do
    socket
    |> assign(:page_title, "Tenant: #{tenant.name}")
    |> assign(:current_scope, current_user)
    |> assign(:current_user, current_user)
    |> assign(:current_uri, current_uri)
    |> assign(:query_string, get_query_string(current_uri))
    |> assign(:tenant, tenant)
    |> assign(:is_super_admin, is_super_admin)
    |> assign(:active_tab, active_tab)
    |> assign(:editing_section, nil)
    |> assign(:form_data, %{})
    |> assign(:error, nil)
    |> assign(:defaults, Defaults.all())
  end

  defp assign_modal_states(socket) do
    socket
    |> assign(:editing_member_id, nil)
    |> assign(:editing_member_role, nil)
    |> assign(:show_add_member_modal, false)
    |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
    |> assign(:add_member_error, nil)
    |> assign(:show_create_proxy_user_modal, false)
    |> assign(:create_proxy_user_form, %{"display_name" => "", "auth_mode" => "basic"})
    |> assign(:create_proxy_user_error, nil)
    |> assign(:new_proxy_user, nil)
    |> assign(:show_proxy_password, false)
    |> assign(:managing_ip_user, nil)
    |> assign(:managing_ip_addresses, [])
    |> assign(:show_add_api_key_modal, false)
    |> assign(:add_api_key_form, %{"name" => "", "expires_in_days" => "30"})
    |> assign(:add_api_key_error, nil)
    |> assign(:api_key_credentials, nil)
    |> assign(:editing_proxy_user_id, nil)
    |> assign(:show_proxy_ip_modal, false)
    |> assign(:selected_proxy_user, nil)
    |> assign(:proxy_ip_addresses, [])
    |> assign(:add_ip_form, %{"ip_address" => "", "description" => ""})
    |> assign(:add_ip_error, nil)
    |> assign(:show_delete_exchanges_modal, false)
    |> assign(:exchanges_count, 0)
    |> assign(:data_stats, nil)
    |> assign(:storage_stats, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0})
    |> assign(:show_cleanup_confirmation, false)
    # Environment modal state
    |> assign(:show_environment_modal, false)
    |> assign(:editing_environment, nil)
    |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
    |> assign(:environment_form_error, nil)
    # Variable modal state
    |> assign(:show_variable_modal, false)
    |> assign(:editing_variable, nil)
    |> assign(:variable_form, %{
      "key" => "",
      "value" => "",
      "description" => "",
      "is_secret" => "false",
      "is_global" => "false",
      "environment_id" => nil
    })
    |> assign(:variable_form_error, nil)
  end

  defp assign_cert_form_states(socket, show_extract_form, extract_form_data) do
    socket
    |> assign(:certificates, [])
    |> assign(:has_certificates, false)
    |> assign(:show_generate_cert_form, false)
    |> assign(:show_upload_cert_form, false)
    |> assign(:selected_certificate, nil)
    |> assign(:ca_certificates, [])
    |> assign(:show_ca_cert_modal, false)
    |> assign(:selected_ca_cert, nil)
    |> assign(:show_extract_cert_form, show_extract_form)
    |> assign(:extract_form_data, extract_form_data)
    |> assign(:extracted_cert_info, nil)
    |> assign(:show_extracted_cert_review, false)
  end

  @impl true
  def handle_params(params, uri, socket) do
    active_tab = params["tenants_tab"] || socket.assigns.active_tab || "settings"
    {show_extract_form, extract_form_data} = extract_cert_form_state(params, socket)

    socket =
      socket
      |> assign(:active_tab, active_tab)
      |> assign(:current_uri, uri)
      |> assign(:show_extract_cert_form, show_extract_form)
      |> assign(:extract_form_data, extract_form_data)
      |> maybe_load_data_stats(active_tab)

    {:noreply, socket}
  end

  defp extract_cert_form_state(params, socket) do
    case {params["extract_host"], params["extract_port"]} do
      {host, port} when is_binary(host) and is_binary(port) ->
        {true, %{"host" => host, "port" => port}}

      {host, nil} when is_binary(host) ->
        {true, %{"host" => host, "port" => "443"}}

      _ ->
        {socket.assigns[:show_extract_cert_form] || false,
         socket.assigns[:extract_form_data] || %{}}
    end
  end

  defp maybe_load_data_stats(socket, "data") do
    if is_nil(socket.assigns[:data_stats]) do
      case count_data_stats(socket.assigns.tenant) do
        {:ok, stats} -> assign(socket, :data_stats, stats)
        {:error, _error} -> assign(socket, :data_stats, %{})
      end
    else
      socket
    end
  end

  defp maybe_load_data_stats(socket, _active_tab), do: socket

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    # Parse current URI to get existing query params
    uri = URI.parse(socket.assigns.current_uri)

    existing_params =
      case uri.query do
        nil -> %{}
        query -> URI.decode_query(query)
      end

    # Update tab parameter
    updated_params = Map.put(existing_params, "tenants_tab", tab)

    # Build new URI with tenant_id
    tenant_id = socket.assigns.tenant.id
    new_uri = build_tenant_uri(tenant_id, updated_params)

    {:noreply, push_patch(socket, to: new_uri)}
  end

  def handle_event("edit_member_role", %{"member-id" => member_id}, socket) do
    member = Enum.find(socket.assigns.members, &(&1.id == member_id))

    socket =
      socket
      |> assign(:editing_member_id, member_id)
      |> assign(:editing_member_role, to_string(member.role))

    {:noreply, socket}
  end

  def handle_event("cancel_edit_role", _params, socket) do
    socket =
      socket
      |> assign(:editing_member_id, nil)
      |> assign(:editing_member_role, nil)

    {:noreply, socket}
  end

  def handle_event("update_member_role", %{"member-id" => member_id, "role" => role}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    case UserTenantMembership.update(membership, %{role: String.to_existing_atom(role)},
           actor: current_user
         ) do
      {:ok, _updated_membership} ->
        socket =
          socket
          |> assign(:editing_member_id, nil)
          |> assign(:editing_member_role, nil)
          |> notify_success("Role updated successfully")
          |> load_tenant_users(socket.assigns.tenant)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update member role for #{member_id}: #{inspect(error)}")
        socket = notify_error(socket, "Failed to update role")
        {:noreply, socket}
    end
  end

  def handle_event("delete_member", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow deleting yourself
    if membership.user_id == current_user.id do
      socket = notify_error(socket, "You cannot remove yourself from the organization")
      {:noreply, socket}
    else
      case UserTenantMembership.destroy(membership, actor: current_user) do
        :ok ->
          socket =
            socket
            |> notify_success("Member removed successfully")
            |> load_tenant_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete member #{member_id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to remove member")
          {:noreply, socket}
      end
    end
  end

  def handle_event("show_add_member_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_member_modal, true)
      |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
      |> assign(:add_member_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_member_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_member_modal, false)
      |> assign(:add_member_error, nil)

    {:noreply, socket}
  end

  def handle_event("update_add_member_form", %{"add_member_form" => form_params}, socket) do
    socket = assign(socket, :add_member_form, form_params)
    {:noreply, socket}
  end

  def handle_event("add_member", params, socket) do
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    # Handle both nested and flat param structures
    form_params = params["add_member_form"] || params
    email = form_params["email"]
    role = String.to_existing_atom(form_params["role"])

    case find_or_create_user(email) do
      {:ok, user} ->
        if member_exists?(socket.assigns.members, user, email) do
          socket =
            socket
            |> assign(:add_member_error, "User is already a member of this organization")
            |> assign(:show_add_member_modal, true)

          {:noreply, socket}
        else
          create_tenant_membership(user, tenant, role, current_user, socket)
        end

      {:error, reason} ->
        Logger.error("Failed to find or create user for email #{email}: #{inspect(reason)}")
        socket = assign(socket, :add_member_error, reason)
        {:noreply, socket}
    end
  end

  def handle_event("resend_invitation", %{"user-id" => user_id}, socket) do
    # Find the user who needs invitation resent
    membership = Enum.find(socket.assigns.members, &(&1.user_id == user_id))

    if membership && membership.user do
      resend_user_invitation(membership.user)

      socket =
        notify_info(
          socket,
          "Invitation email has been resent to #{membership.user.email}"
        )

      {:noreply, socket}
    else
      socket = notify_error(socket, "User not found")
      {:noreply, socket}
    end
  end

  def handle_event("toggle_member_status", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow disabling yourself
    if membership.user_id == current_user.id do
      socket = notify_error(socket, "You cannot disable yourself")
      {:noreply, socket}
    else
      new_status = !membership.disabled

      case UserTenantMembership.update(membership, %{disabled: new_status}, actor: current_user) do
        {:ok, _updated_membership} ->
          status_text = if new_status, do: "disabled", else: "enabled"

          socket =
            socket
            |> notify_success("Member #{status_text} successfully")
            |> load_tenant_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to toggle member status for #{member_id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update member status")
          {:noreply, socket}
      end
    end
  end

  # Proxy User Management Events
  def handle_event("show_create_proxy_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_create_proxy_user_modal, true)
      |> assign(:create_proxy_user_form, %{"display_name" => "", "auth_mode" => "basic"})
      |> assign(:create_proxy_user_error, nil)

    {:noreply, socket}
  end

  def handle_event("hide_create_proxy_user_modal", _params, socket) do
    {:noreply, assign(socket, :show_create_proxy_user_modal, false)}
  end

  def handle_event(
        "update_create_proxy_user_form",
        %{"create_proxy_user_form" => form_params},
        socket
      ) do
    socket = assign(socket, :create_proxy_user_form, form_params)
    {:noreply, socket}
  end

  def handle_event(
        "create_proxy_user",
        %{
          "create_proxy_user_form" => %{"display_name" => display_name, "auth_mode" => auth_mode}
        },
        socket
      ) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    case ProxyUser.create(
           %{
             tenant_id: tenant.id,
             display_name: display_name,
             auth_mode: String.to_existing_atom(auth_mode),
             active: true
           },
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, proxy_user} ->
        new_proxy_user = %{
          id: proxy_user.id,
          username: proxy_user.username,
          password: proxy_user.__metadata__[:plaintext_password],
          display_name: proxy_user.display_name,
          auth_mode: proxy_user.auth_mode
        }

        socket =
          socket
          |> assign(:show_create_proxy_user_modal, false)
          |> assign(:new_proxy_user, new_proxy_user)
          |> assign(:show_proxy_password, false)
          |> load_proxy_users(tenant)
          |> notify_success("Proxy user created successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create proxy user: #{inspect(error)}")

        socket =
          socket
          |> assign(:create_proxy_user_error, format_changeset_errors(error))

        {:noreply, socket}
    end
  end

  def handle_event("close_new_proxy_user", _params, socket) do
    {:noreply, assign(socket, :new_proxy_user, nil)}
  end

  def handle_event("toggle_proxy_password", _params, socket) do
    {:noreply, assign(socket, :show_proxy_password, !socket.assigns.show_proxy_password)}
  end

  def handle_event("toggle_proxy_user", %{"id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))
    current_user = socket.assigns.current_user

    if proxy_user do
      new_status = !proxy_user.active

      case ProxyUser.update(proxy_user, %{active: new_status},
             actor: current_user,
             tenant: socket.assigns.tenant.id
           ) do
        {:ok, _} ->
          status_text = if new_status, do: "enabled", else: "disabled"

          socket =
            socket
            |> notify_success("Proxy user #{status_text} successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to toggle proxy user #{proxy_user_id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to update proxy user status")
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("delete_proxy_user", %{"id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))
    current_user = socket.assigns.current_user

    if proxy_user do
      case ProxyUser.destroy(proxy_user, actor: current_user, tenant: socket.assigns.tenant.id) do
        :ok ->
          socket =
            socket
            |> notify_success("Proxy user deleted successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, %Ash.Error.Invalid{errors: errors}} ->
          # Extract the specific error message
          error_msg =
            case errors do
              [%{message: msg} | _] when is_binary(msg) -> msg
              _ -> "Cannot delete this proxy user. Please disable it instead."
            end

          socket = notify_error(socket, error_msg)
          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete proxy user #{proxy_user_id}: #{inspect(error)}")

          socket =
            notify_warning(
              socket,
              "Cannot delete this proxy user. Please disable it instead to preserve audit trail."
            )

          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("regenerate_proxy_password", %{"proxy-user-id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))
    current_user = socket.assigns.current_user

    if proxy_user && proxy_user.auth_mode != :ip do
      case ProxyUser.regenerate(proxy_user, actor: current_user) do
        {:ok, updated_proxy_user} ->
          credentials = %{
            username: updated_proxy_user.username,
            password: updated_proxy_user.__metadata__[:plaintext_password]
          }

          socket =
            socket
            |> assign(:proxy_user_credentials, credentials)
            |> notify_success("Password regenerated successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          Logger.error(
            "Failed to regenerate password for proxy user #{proxy_user_id}: #{inspect(error)}"
          )

          socket = notify_error(socket, "Failed to regenerate password")
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  # API Key Management Events
  def handle_event("show_add_api_key_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_api_key_modal, true)
      |> assign(:add_api_key_form, %{"name" => "", "expires_in_days" => "30"})
      |> assign(:add_api_key_error, nil)
      |> assign(:api_key_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_api_key_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_api_key_modal, false)
      |> assign(:add_api_key_error, nil)
      |> assign(:api_key_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("add_api_key", params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    form_params = params["add_api_key_form"] || params
    expires_in_days = String.to_integer(form_params["expires_in_days"] || "30")
    expires_at = DateTime.add(DateTime.utc_now(), expires_in_days, :day)

    case ApiKey.create(
           %{
             tenant_id: tenant.id,
             name: form_params["name"],
             expires_at: expires_at,
             # Optional: track who created it
             user_id: current_user.id
           },
           actor: current_user,
           tenant: tenant.id
         ) do
      {:ok, api_key} ->
        # The plaintext API key is in metadata from AshAuthentication.Strategy.ApiKey.GenerateApiKey
        api_key_string = api_key.__metadata__[:plaintext_api_key]

        socket =
          socket
          |> assign(:api_key_credentials, api_key_string)
          |> assign(:add_api_key_error, nil)
          # Keep modal open to show credentials
          |> assign(:show_add_api_key_modal, true)
          |> load_api_keys(tenant)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to create API key: #{inspect(error)}")
        socket = assign(socket, :add_api_key_error, format_changeset_errors(error))
        {:noreply, socket}
    end
  end

  def handle_event("close_credentials_modal", _params, socket) do
    socket = assign(socket, :proxy_user_credentials, nil)
    {:noreply, socket}
  end

  def handle_event("manage_ip_addresses", %{"id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))

    if proxy_user do
      # Load IP addresses for this proxy user
      ip_addresses = load_proxy_user_ip_addresses(proxy_user.id, socket.assigns.tenant.id)

      {:noreply,
       socket
       |> assign(:managing_ip_user, proxy_user)
       |> assign(:managing_ip_addresses, ip_addresses)
       |> assign(:ip_error, nil)}
    else
      {:noreply, socket}
    end
  end

  def handle_event("close_ip_management", _params, socket) do
    {:noreply,
     socket
     |> assign(:managing_ip_user, nil)
     |> assign(:managing_ip_addresses, [])
     |> assign(:ip_error, nil)}
  end

  def handle_event("clear_ip_error", _params, socket) do
    {:noreply, assign(socket, :ip_error, nil)}
  end

  def handle_event("add_ip_address", params, socket) do
    proxy_user_id = params["proxy-user-id"]
    ip_address = params["ip"]
    description = params["description"]

    if String.trim(ip_address) == "" do
      {:noreply, assign(socket, :ip_error, "Please enter an IP address")}
    else
      case ProxyIpAddress.create(
             %{
               proxy_user_id: proxy_user_id,
               tenant_id: socket.assigns.tenant.id,
               ip_address: ip_address,
               description: if(String.trim(description) == "", do: nil, else: description),
               active: true
             },
             authorize?: false,
             tenant: socket.assigns.tenant.id
           ) do
        {:ok, _ip_address} ->
          # Reload IP addresses
          ip_addresses =
            load_proxy_user_ip_addresses(proxy_user_id, socket.assigns.tenant.id)

          # Reload proxy users to update the main list
          socket = load_proxy_users(socket, socket.assigns.tenant)

          {:noreply,
           socket
           |> assign(:managing_ip_addresses, ip_addresses)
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

  def handle_event("toggle_ip_address", %{"id" => ip_id}, socket) do
    case find_and_toggle_ip_address(ip_id, socket.assigns.managing_ip_addresses) do
      {:ok, _} ->
        # Reload IP addresses
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id
          )

        # Reload proxy users to update the main list
        socket = load_proxy_users(socket, socket.assigns.tenant)

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)
         |> notify_success("IP address status updated")}

      {:error, error} ->
        Logger.error("Failed to toggle IP address #{ip_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to update IP address")}
    end
  end

  def handle_event("delete_ip_address", %{"id" => ip_id}, socket) do
    case find_and_delete_ip_address(ip_id, socket.assigns.managing_ip_addresses) do
      {:ok, _} ->
        # Reload IP addresses
        ip_addresses =
          load_proxy_user_ip_addresses(
            socket.assigns.managing_ip_user.id,
            socket.assigns.tenant.id
          )

        # Reload proxy users to update the main list
        socket = load_proxy_users(socket, socket.assigns.tenant)

        {:noreply,
         socket
         |> assign(:managing_ip_addresses, ip_addresses)
         |> notify_success("IP address deleted successfully")}

      {:error, error} ->
        Logger.error("Failed to delete IP address #{ip_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to delete IP address")}
    end
  end

  def handle_event("delete_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    if api_key do
      case ApiKey.destroy(api_key, actor: current_user, tenant: tenant.id) do
        :ok ->
          socket =
            socket
            |> notify_success("API key deleted successfully")
            |> load_api_keys(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          socket = notify_error(socket, "Failed to delete API key: #{inspect(error)}")
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("edit_section", %{"section" => section}, socket) do
    form_data = build_section_form_data(section, socket.assigns.tenant)

    socket =
      socket
      |> assign(:editing_section, section)
      |> assign(:form_data, form_data)
      |> assign(:error, nil)

    {:noreply, socket}
  end

  def handle_event("cancel_edit", _params, socket) do
    socket =
      socket
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)

    {:noreply, socket}
  end

  def handle_event("update_form", %{"form" => form_params}, socket) do
    socket = assign(socket, :form_data, form_params)
    {:noreply, socket}
  end

  def handle_event("save_retention_policies", params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    update_params = %{
      retention_http_exchanges_days: parse_integer_field(params["retention_http_exchanges_days"]),
      retention_websocket_sessions_days:
        parse_integer_field(params["retention_websocket_sessions_days"]),
      retention_rule_executions_days:
        parse_integer_field(params["retention_rule_executions_days"]),
      retention_passthrough_stats_days:
        parse_integer_field(params["retention_passthrough_stats_days"]),
      retention_certificate_errors_days:
        parse_integer_field(params["retention_certificate_errors_days"]),
      retention_test_executions_days:
        parse_integer_field(params["retention_test_executions_days"]),
      max_http_exchanges_storage_mb: parse_integer_field(params["max_http_exchanges_storage_mb"]),
      max_websocket_messages_storage_mb:
        parse_integer_field(params["max_websocket_messages_storage_mb"])
    }

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        # Update the settings cache with the new tenant data
        Settings.update_tenant_settings(updated_tenant.id, updated_tenant)

        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> notify_success("Retention policies updated successfully")

        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)

        socket =
          socket
          |> assign(:error, error_message)
          |> notify_error(error_message)

        {:noreply, socket}
    end
  end

  def handle_event("trigger_cleanup_job", _params, socket) do
    tenant = socket.assigns.tenant

    # Enqueue cleanup job for this specific tenant
    # Add manual_trigger flag to bypass uniqueness constraint for manual triggers
    case DataCleanupWorker.new(
           %{tenant_id: tenant.id, manual_trigger: true},
           unique: [period: 60]
         )
         |> Oban.insert() do
      {:ok, job} ->
        Logger.info("Manually triggered cleanup job #{job.id} for tenant #{tenant.id}")

        socket =
          socket
          |> notify_success(
            "Cleanup job has been queued and will run shortly. You can monitor progress in the Oban dashboard at /dev/oban"
          )

        {:noreply, socket}

      {:error, changeset} ->
        Logger.error(
          "Failed to enqueue cleanup job for tenant #{tenant.id}: #{inspect(changeset)}"
        )

        socket =
          socket
          |> notify_error("Failed to queue cleanup job. Please try again.")

        {:noreply, socket}
    end
  end

  def handle_event("refresh_data_stats", _params, socket) do
    tenant = socket.assigns.tenant
    Logger.info("Refreshing data stats for tenant #{tenant.id}")

    case count_data_stats(tenant) do
      {:ok, stats} ->
        Logger.info("Data stats refreshed successfully: #{inspect(stats)}")

        socket =
          socket
          |> assign(:data_stats, stats)
          |> notify_success("Data statistics refreshed")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to refresh data stats: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to refresh statistics")

        {:noreply, socket}
    end
  end

  def handle_event("save_section", %{"form" => form_params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    section = socket.assigns.editing_section

    update_params = build_section_update_params(section, form_params)

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        handle_successful_section_update(socket, updated_tenant, section, update_params, tenant)

      {:error, changeset} ->
        {:noreply, assign(socket, :error, format_changeset_errors(changeset))}
    end
  end

  def handle_event("refresh_storage_stats", _params, socket) do
    socket = load_storage_stats(socket, socket.assigns.tenant)
    {:noreply, notify_success(socket, "Storage stats refreshed")}
  end

  def handle_event("show_cleanup_confirmation", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, true)}
  end

  def handle_event("cancel_cleanup", _params, socket) do
    {:noreply, assign(socket, :show_cleanup_confirmation, false)}
  end

  def handle_event("confirm_cleanup", _params, socket) do
    tenant = socket.assigns.tenant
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
        Logger.error("Failed to cleanup storage for tenant #{tenant_id}: #{inspect(reason)}")

        socket =
          socket
          |> assign(:show_cleanup_confirmation, false)
          |> notify_error("Failed to cleanup storage: #{inspect(reason)}")

        {:noreply, socket}
    end
  end

  def handle_event("load_defaults", %{"section" => section}, socket) do
    defaults = Defaults.section(String.to_atom(section))
    tenant = socket.assigns.tenant

    # Update form data to reflect the loaded defaults (without saving to database)
    form_data =
      case section do
        "masking" ->
          %{
            "mask_headers" => Enum.join(defaults.mask_headers || [], "\n"),
            "mask_query_params" => Enum.join(defaults.mask_query_params || [], "\n"),
            "mask_body_patterns" => Enum.join(defaults.mask_body_patterns || [], "\n"),
            "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data)
          }

        "redaction" ->
          %{
            "redaction_enabled" => to_string(tenant.redaction_enabled),
            "redact_headers" => Enum.join(defaults.redact_headers || [], "\n"),
            "redact_query_params" => Enum.join(defaults.redact_query_params || [], "\n"),
            "redact_body_patterns" => Enum.join(defaults.redact_body_patterns || [], "\n")
          }

        _ ->
          %{}
      end

    socket =
      socket
      |> assign(:form_data, form_data)
      |> assign(:error, nil)
      |> put_flash(:info, "Default #{section} settings loaded. Click Save to apply.")

    {:noreply, socket}
  end

  def handle_event("delete_tenant", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can delete tenants
    if current_user.is_super_admin do
      # Check if tenant has any users
      query =
        UserTenantMembership
        |> Ash.Query.filter(tenant_id == ^tenant.id)
        |> Ash.Query.limit(1)

      case Ash.read(query, authorize?: false) do
        {:ok, []} ->
          # No users, safe to delete
          case Ash.destroy(tenant, authorize?: false) do
            :ok ->
              socket =
                socket
                |> notify_success("Tenant deleted successfully")
                |> redirect(to: ~p"/admin")

              {:noreply, socket}

            {:error, error} ->
              Logger.error("Failed to delete tenant #{tenant.id}: #{inspect(error)}")
              {:noreply, notify_error(socket, "Failed to delete tenant")}
          end

        _ ->
          {:noreply,
           notify_error(
             socket,
             "Cannot delete tenant with existing users. Remove all users first."
           )}
      end
    else
      {:noreply, notify_error(socket, "You must be a super admin to delete tenants")}
    end
  end

  def handle_event("delete_all_exchanges", _params, socket) do
    require Logger
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    Logger.debug("Delete all exchanges clicked for tenant #{tenant.id}")

    # Only super admins can delete exchanges from tenant admin page
    if current_user.is_super_admin do
      # Delete all exchanges for this tenant
      query =
        HttpExchange
        |> Ash.Query.new()

      Logger.debug("Executing bulk_destroy for tenant #{tenant.id}")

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
           |> notify_success("All HTTP exchanges have been deleted successfully")
           |> load_tenant_stats(tenant)}

        result ->
          Logger.error("Failed to delete exchanges: #{inspect(result)}")

          {:noreply,
           socket
           |> notify_error("Failed to delete exchanges: #{inspect(result.errors)}")}
      end
    else
      Logger.warning("User #{current_user.id} is not super admin, cannot delete exchanges")
      {:noreply, notify_error(socket, "You must be a super admin to delete exchanges")}
    end
  end

  def handle_event("delete_all_test_executions", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    Logger.debug("Delete all test executions clicked for tenant #{tenant.id}")

    # Only super admins can delete test executions from tenant admin page
    if current_user.is_super_admin do
      query =
        TestExecution
        |> Ash.Query.new()

      Logger.debug("Executing bulk_destroy for test executions, tenant #{tenant.id}")

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted all test executions for tenant #{tenant.id}")

          {:noreply,
           socket
           |> notify_success("All test executions have been deleted successfully")
           |> load_tenant_stats(tenant)}

        result ->
          Logger.error("Failed to delete test executions: #{inspect(result)}")

          {:noreply,
           socket
           |> notify_error("Failed to delete test executions: #{inspect(result.errors)}")}
      end
    else
      Logger.warning("User #{current_user.id} is not super admin, cannot delete test executions")
      {:noreply, notify_error(socket, "You must be a super admin to delete test executions")}
    end
  end

  def handle_event("show_delete_exchanges_modal", _params, socket) do
    tenant = socket.assigns.tenant

    # Count the exchanges for this tenant
    query =
      HttpExchange
      |> Ash.Query.new()

    case Ash.count(query, tenant: tenant.id, authorize?: false) do
      {:ok, count} ->
        {:noreply,
         socket
         |> assign(:exchanges_count, count)
         |> assign(:show_delete_exchanges_modal, true)}

      {:error, error} ->
        Logger.error("Failed to count exchanges for tenant #{tenant.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to count exchanges")}
    end
  end

  def handle_event("cancel_delete_exchanges", _params, socket) do
    {:noreply, assign(socket, :show_delete_exchanges_modal, false)}
  end

  def handle_event("confirm_delete_exchanges", _params, socket) do
    require Logger
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    Logger.debug(
      "Attempting to delete exchanges for tenant #{tenant.id}, user is_super_admin: #{current_user.is_super_admin}"
    )

    # Only super admins can delete exchanges from tenant admin page
    if current_user.is_super_admin do
      # Delete all exchanges for this tenant
      query =
        HttpExchange
        |> Ash.Query.new()

      Logger.debug("Executing bulk_destroy for tenant #{tenant.id}")

      case Ash.bulk_destroy(query, :destroy, %{},
             tenant: tenant.id,
             actor: current_user,
             return_errors?: true,
             return_records?: false
           ) do
        %Ash.BulkResult{status: :success} ->
          Logger.info("Successfully deleted exchanges for tenant #{tenant.id}")

          {:noreply,
           socket
           |> assign(:show_delete_exchanges_modal, false)
           |> assign(:exchanges_count, 0)
           |> notify_success("All HTTP exchanges have been deleted successfully")
           |> load_tenant_stats(tenant)}

        result ->
          Logger.error("Failed to delete exchanges: #{inspect(result)}")

          {:noreply,
           socket
           |> assign(:show_delete_exchanges_modal, false)
           |> notify_error("Failed to delete exchanges: #{inspect(result.errors)}")}
      end
    else
      Logger.warning("User #{current_user.id} is not super admin, cannot delete exchanges")
      {:noreply, notify_error(socket, "You must be a super admin to delete exchanges")}
    end
  end

  def handle_event("toggle_tenant_disabled", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    if current_user.is_super_admin do
      toggle_tenant_status(socket, tenant)
    else
      {:noreply, notify_error(socket, "You must be a super admin to perform this action")}
    end
  end

  # Certificate Management Events
  def handle_event("show_generate_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_cert_form, true)}
  end

  def handle_event("hide_generate_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_generate_cert_form, false)}
  end

  def handle_event("show_upload_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_cert_form, true)}
  end

  def handle_event("hide_upload_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_upload_cert_form, false)}
  end

  def handle_event("view_cert_details", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    {:noreply, assign(socket, :selected_certificate, cert)}
  end

  def handle_event("close_cert_details", _params, socket) do
    {:noreply, assign(socket, :selected_certificate, nil)}
  end

  def handle_event("generate_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.tenant
    Logger.info("Generating certificate with params: #{inspect(params)}")

    case generate_and_save_certificate(params, tenant.id) do
      {:ok, cert} ->
        Logger.info("Certificate generated successfully: #{inspect(cert.id)}")

        socket =
          socket
          |> load_certificates(tenant)
          |> assign(:show_generate_cert_form, false)
          |> notify_success("Certificate generated successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to generate certificate: #{inspect(reason)}")
        socket = notify_error(socket, "Failed to generate certificate: #{inspect(reason)}")
        {:noreply, socket}
    end
  end

  def handle_event("upload_certificate", %{"certificate" => params}, socket) do
    tenant = socket.assigns.tenant

    case upload_and_save_certificate(params, tenant.id) do
      {:ok, _cert} ->
        socket =
          socket
          |> load_certificates(tenant)
          |> assign(:show_upload_cert_form, false)
          |> notify_success("Certificate uploaded successfully")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to upload certificate for tenant #{tenant.id}: #{inspect(reason)}")
        socket = notify_error(socket, "Failed to upload certificate: #{reason}")
        {:noreply, socket}
    end
  end

  def handle_event("activate_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))
    tenant_id = socket.assigns.tenant.id

    if cert do
      # Deactivate any currently active certificates
      Enum.each(socket.assigns.certificates, fn c ->
        if c.active && c.id != cert.id do
          TenantCertificate.deactivate(c, authorize?: false)
        end
      end)

      # Activate the selected certificate
      case TenantCertificate.activate(cert, authorize?: false) do
        {:ok, _} ->
          # Update filesystem and clear cache
          CertificateManager.activate_tenant_certificate(tenant_id, cert.id)

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate activated successfully")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to activate certificate #{cert.id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to activate certificate")
          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "Certificate not found")}
    end
  end

  def handle_event("deactivate_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.deactivate(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files and cache
          CertificateManager.deactivate_tenant_certificate(socket.assigns.tenant.id)

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate deactivated")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to deactivate certificate #{cert.id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to deactivate certificate")
          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "Certificate not found")}
    end
  end

  def handle_event("delete_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert do
      case TenantCertificate.destroy(cert, authorize?: false) do
        {:ok, _} ->
          # Clean up certificate files from disk
          CertificateManager.delete_tenant_certificate(
            socket.assigns.tenant.id,
            cert.id
          )

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate deleted")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete certificate #{cert.id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete certificate")
          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "Certificate not found")}
    end
  end

  def handle_event("download_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.certificates, &(&1.id == id))

    if cert && cert.ca_cert_pem do
      # Base64 encode the certificate content for the DownloadHook
      content_base64 = Base.encode64(cert.ca_cert_pem)

      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      socket = notify_error(socket, "Certificate not found")
      {:noreply, socket}
    end
  end

  # SSL Verification Management Events
  def handle_event("update_verification_mode", %{"mode" => mode}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    update_params = %{
      ssl_verification_mode: String.to_existing_atom(mode)
    }

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        # Update SettingsCache with new tenant settings
        Settings.update_tenant_settings(tenant.id, updated_tenant)

        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> notify_success("SSL verification mode updated successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update SSL verification mode: #{inspect(error)}")
        socket = notify_error(socket, "Failed to update verification mode")
        {:noreply, socket}
    end
  end

  def handle_event("update_hostname_skip_list", %{"hostnames" => hostnames}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    hostname_list =
      hostnames
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case Tenant.update(tenant, %{ssl_skip_verification_hostnames: hostname_list},
           actor: current_user
         ) do
      {:ok, updated_tenant} ->
        # Update SettingsCache with new tenant settings
        Settings.update_tenant_settings(tenant.id, updated_tenant)

        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> notify_success("Hostname skip list updated successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to update hostname skip list: #{inspect(error)}")
        socket = notify_error(socket, "Failed to update hostname skip list")
        {:noreply, socket}
    end
  end

  def handle_event("show_extract_cert_form", _params, socket) do
    {:noreply, assign(socket, :show_extract_cert_form, true)}
  end

  def handle_event("hide_extract_cert_form", _params, socket) do
    socket =
      socket
      |> assign(:show_extract_cert_form, false)
      |> assign(:extract_form_data, %{})

    {:noreply, socket}
  end

  def handle_event("upload_ca_certificate", %{"ca_certificate" => params}, socket) do
    tenant = socket.assigns.tenant

    case upload_ca_certificate(params, tenant.id) do
      {:error, reason} ->
        Logger.error("Failed to upload CA certificate: #{inspect(reason)}")
        socket = notify_error(socket, "Failed to upload CA certificate: #{reason}")
        {:noreply, socket}
    end
  end

  def handle_event("extract_certificate_from_host", %{"extract" => params}, socket) do
    host = params["host"]
    port = String.to_integer(params["port"] || "443")

    case CertificateExtractor.extract_from_host(host, port) do
      {:ok, cert_info} ->
        # Store extracted certificate for user review
        extracted_cert = Map.put(cert_info, :extracted_from, "#{host}:#{port}")

        socket =
          socket
          |> assign(:extracted_cert_info, extracted_cert)
          |> assign(:show_extract_cert_form, false)
          |> assign(:show_extracted_cert_review, true)
          |> notify_success("Certificate extracted successfully from #{host}")

        {:noreply, socket}

      {:error, reason} ->
        Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
        socket = notify_error(socket, "Failed to extract certificate: #{reason}")
        {:noreply, socket}
    end
  end

  def handle_event(
        "save_extracted_certificate",
        %{"name" => name, "description" => description},
        socket
      ) do
    tenant = socket.assigns.tenant
    cert_info = socket.assigns.extracted_cert_info

    case UpstreamCaCertificate.create(
           %{
             tenant_id: tenant.id,
             name: name,
             description: description,
             cert_pem: cert_info.pem,
             subject: cert_info.subject,
             issuer: cert_info.issuer,
             valid_from: cert_info.valid_from,
             valid_until: cert_info.valid_until,
             serial_number: cert_info.serial_number,
             fingerprint_sha256: cert_info.fingerprint_sha256,
             key_type: cert_info.key_type,
             key_size: cert_info.key_size
           },
           authorize?: false
         ) do
      {:ok, _cert} ->
        socket =
          socket
          |> load_ca_certificates(tenant)
          |> assign(:show_extracted_cert_review, false)
          |> assign(:extracted_cert_info, nil)
          |> notify_success("Certificate saved successfully")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save extracted certificate: #{inspect(error)}")
        socket = notify_error(socket, "Failed to save certificate")
        {:noreply, socket}
    end
  end

  def handle_event("cancel_extracted_certificate", _params, socket) do
    socket =
      socket
      |> assign(:show_extracted_cert_review, false)
      |> assign(:extracted_cert_info, nil)

    {:noreply, socket}
  end

  def handle_event("view_ca_cert_details", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.ca_certificates, &(&1.id == id))
    {:noreply, assign(socket, :selected_ca_cert, cert)}
  end

  def handle_event("close_ca_cert_modal", _params, socket) do
    {:noreply, assign(socket, :selected_ca_cert, nil)}
  end

  def handle_event("download_ca_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.ca_certificates, &(&1.id == id))

    if cert && cert.cert_pem do
      content_base64 = Base.encode64(cert.cert_pem)

      socket =
        socket
        |> push_event("download", %{
          content: content_base64,
          filename: "#{cert.name |> String.replace(" ", "_") |> String.downcase()}_ca.crt",
          content_type: "application/x-x509-ca-cert"
        })

      {:noreply, socket}
    else
      socket = notify_error(socket, "CA certificate not found")
      {:noreply, socket}
    end
  end

  def handle_event("delete_ca_cert", %{"id" => id}, socket) do
    cert = Enum.find(socket.assigns.ca_certificates, &(&1.id == id))
    tenant = socket.assigns.tenant

    if cert do
      case UpstreamCaCertificate.destroy(cert, authorize?: false) do
        :ok ->
          socket =
            socket
            |> load_ca_certificates(tenant)
            |> notify_success("CA certificate deleted successfully")

          {:noreply, socket}

        {:error, error} ->
          Logger.error("Failed to delete CA certificate #{cert.id}: #{inspect(error)}")
          socket = notify_error(socket, "Failed to delete CA certificate")
          {:noreply, socket}
      end
    else
      {:noreply, notify_error(socket, "CA certificate not found")}
    end
  end

  # Catch-all handler for events like stop_propagation that we don't need to handle
  def handle_event("stop_propagation", _params, socket) do
    {:noreply, socket}
  end

  # Environment tab selection
  def handle_event("select_env_tab", %{"id" => env_id}, socket) do
    env_variables = load_env_variables(socket.assigns.tenant.id, env_id)

    socket =
      socket
      |> assign(:selected_env_id, env_id)
      |> assign(:env_variables, env_variables)

    {:noreply, socket}
  end

  # Delete environment
  def handle_event("delete_environment", %{"id" => env_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case Ash.get(ReactiveProxy.Testing.Environment, env_id,
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, env} ->
        case Ash.destroy(env, tenant: tenant_id, authorize?: false) do
          :ok ->
            environments = load_environments(tenant_id)
            selected_env_id = if(environments != [], do: hd(environments).id, else: nil)

            env_variables =
              if selected_env_id, do: load_env_variables(tenant_id, selected_env_id), else: []

            socket =
              socket
              |> assign(:environments, environments)
              |> assign(:selected_env_id, selected_env_id)
              |> assign(:env_variables, env_variables)
              |> notify_success("Environment deleted")

            {:noreply, socket}

          {:error, error} ->
            Logger.error("Failed to delete environment #{env_id}: #{inspect(error)}")
            {:noreply, notify_error(socket, "Failed to delete environment")}
        end

      {:error, _} ->
        {:noreply, notify_error(socket, "Environment not found")}
    end
  end

  # Delete variable
  def handle_event("delete_variable", %{"id" => var_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case Ash.get(ReactiveProxy.Testing.Variable, var_id,
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, var} ->
        case Ash.destroy(var, tenant: tenant_id, authorize?: false) do
          :ok ->
            socket = reload_variables(socket)
            {:noreply, notify_success(socket, "Variable deleted")}

          {:error, error} ->
            Logger.error("Failed to delete variable #{var_id}: #{inspect(error)}")
            {:noreply, notify_error(socket, "Failed to delete variable")}
        end

      {:error, _} ->
        {:noreply, notify_error(socket, "Variable not found")}
    end
  end

  # Environment modal handlers
  def handle_event("show_create_environment_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_environment_modal, true)
      |> assign(:editing_environment, nil)
      |> assign(:environment_form, %{"name" => "", "description" => "", "color" => "#6B7280"})
      |> assign(:environment_form_error, nil)

    {:noreply, socket}
  end

  def handle_event("edit_environment", %{"id" => env_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case ReactiveProxy.Testing.Environment
         |> Ash.get(env_id, tenant: tenant_id, authorize?: false) do
      {:ok, env} ->
        socket =
          socket
          |> assign(:show_environment_modal, true)
          |> assign(:editing_environment, env)
          |> assign(:environment_form, %{
            "name" => env.name || "",
            "description" => env.description || "",
            "color" => env.color || "#6B7280"
          })
          |> assign(:environment_form_error, nil)

        {:noreply, socket}

      {:error, error} ->
        require Logger
        Logger.error("Failed to load environment #{env_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Environment not found")}
    end
  end

  def handle_event("hide_environment_modal", _params, socket) do
    {:noreply, assign(socket, :show_environment_modal, false)}
  end

  def handle_event("update_environment_form", %{"environment_form" => params}, socket) do
    {:noreply, assign(socket, :environment_form, params)}
  end

  def handle_event("save_environment", %{"environment_form" => params}, socket) do
    tenant_id = socket.assigns.tenant.id

    case socket.assigns.editing_environment do
      nil ->
        # Creating new environment
        create_attrs = %{
          name: params["name"],
          description: params["description"],
          color: params["color"],
          tenant_id: tenant_id
        }

        case ReactiveProxy.Testing.Environment
             |> Ash.Changeset.for_create(:create, create_attrs,
               tenant: tenant_id,
               authorize?: false
             )
             |> Ash.create() do
          {:ok, _env} ->
            socket =
              socket
              |> assign(:show_environment_modal, false)
              |> reload_environments_and_variables()
              |> notify_success("Environment created")

            {:noreply, socket}

          {:error, error} ->
            require Logger
            Logger.error("Failed to create environment: #{inspect(error)}")
            {:noreply, assign(socket, :environment_form_error, format_ash_error(error))}
        end

      env ->
        # Updating existing environment
        update_attrs = %{
          name: params["name"],
          description: params["description"],
          color: params["color"]
        }

        case env
             |> Ash.Changeset.for_update(:update, update_attrs,
               tenant: tenant_id,
               authorize?: false
             )
             |> Ash.update() do
          {:ok, _updated_env} ->
            socket =
              socket
              |> assign(:show_environment_modal, false)
              |> reload_environments_and_variables()
              |> notify_success("Environment updated")

            {:noreply, socket}

          {:error, error} ->
            require Logger
            Logger.error("Failed to update environment #{env.id}: #{inspect(error)}")
            {:noreply, assign(socket, :environment_form_error, format_ash_error(error))}
        end
    end
  end

  # Variable modal handlers
  def handle_event("show_create_variable_modal", params, socket) do
    is_global = params["is-global"] == "true"
    environment_id = params["environment-id"]

    socket =
      socket
      |> assign(:show_variable_modal, true)
      |> assign(:editing_variable, nil)
      |> assign(:variable_form, %{
        "key" => "",
        "value" => "",
        "description" => "",
        "is_secret" => "false",
        "is_global" => to_string(is_global),
        "environment_id" => environment_id
      })
      |> assign(:variable_form_error, nil)

    {:noreply, socket}
  end

  def handle_event("edit_variable", %{"id" => var_id}, socket) do
    tenant_id = socket.assigns.tenant.id

    case ReactiveProxy.Testing.Variable
         |> Ash.get(var_id, tenant: tenant_id, authorize?: false) do
      {:ok, var} ->
        socket =
          socket
          |> assign(:show_variable_modal, true)
          |> assign(:editing_variable, var)
          |> assign(:variable_form, %{
            "key" => var.key || "",
            "value" => if(var.is_secret, do: "", else: var.value || ""),
            "description" => var.description || "",
            "is_secret" => to_string(var.is_secret),
            "is_global" => to_string(var.is_global),
            "environment_id" => var.environment_id
          })
          |> assign(:variable_form_error, nil)

        {:noreply, socket}

      {:error, error} ->
        require Logger
        Logger.error("Failed to load variable #{var_id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Variable not found")}
    end
  end

  def handle_event("hide_variable_modal", _params, socket) do
    {:noreply, assign(socket, :show_variable_modal, false)}
  end

  def handle_event("update_variable_form", %{"variable_form" => params}, socket) do
    {:noreply, assign(socket, :variable_form, params)}
  end

  def handle_event("save_variable", %{"variable_form" => params}, socket) do
    tenant_id = socket.assigns.tenant.id
    is_secret = params["is_secret"] == "true"
    is_global = params["is_global"] == "true"
    environment_id = if is_global, do: nil, else: params["environment_id"]

    case socket.assigns.editing_variable do
      nil ->
        # Creating new variable
        create_attrs = %{
          key: params["key"],
          value: params["value"],
          description: params["description"],
          is_secret: is_secret,
          is_global: is_global,
          environment_id: environment_id,
          tenant_id: tenant_id
        }

        case ReactiveProxy.Testing.Variable
             |> Ash.Changeset.for_create(:create, create_attrs,
               tenant: tenant_id,
               authorize?: false
             )
             |> Ash.create() do
          {:ok, _var} ->
            socket =
              socket
              |> assign(:show_variable_modal, false)
              |> reload_variables()
              |> notify_success("Variable created")

            {:noreply, socket}

          {:error, error} ->
            require Logger
            Logger.error("Failed to create variable: #{inspect(error)}")
            {:noreply, assign(socket, :variable_form_error, format_ash_error(error))}
        end

      var ->
        # Updating existing variable
        # For secrets, only update value if a new value was provided
        update_attrs =
          if is_secret and params["value"] == "" do
            %{
              key: params["key"],
              description: params["description"],
              is_secret: is_secret,
              is_global: is_global,
              environment_id: environment_id
            }
          else
            %{
              key: params["key"],
              value: params["value"],
              description: params["description"],
              is_secret: is_secret,
              is_global: is_global,
              environment_id: environment_id
            }
          end

        case var
             |> Ash.Changeset.for_update(:update, update_attrs,
               tenant: tenant_id,
               authorize?: false
             )
             |> Ash.update() do
          {:ok, _updated_var} ->
            socket =
              socket
              |> assign(:show_variable_modal, false)
              |> reload_variables()
              |> notify_success("Variable updated")

            {:noreply, socket}

          {:error, error} ->
            require Logger
            Logger.error("Failed to update variable #{var.id}: #{inspect(error)}")
            {:noreply, assign(socket, :variable_form_error, format_ash_error(error))}
        end
    end
  end

  defp reload_variables(socket) do
    tenant_id = socket.assigns.tenant.id
    global_variables = load_global_variables(tenant_id)

    env_variables =
      if socket.assigns.selected_env_id,
        do: load_env_variables(tenant_id, socket.assigns.selected_env_id),
        else: []

    socket
    |> assign(:global_variables, global_variables)
    |> assign(:env_variables, env_variables)
  end

  defp reload_environments_and_variables(socket) do
    tenant_id = socket.assigns.tenant.id
    environments = load_environments(tenant_id)
    global_variables = load_global_variables(tenant_id)

    # Select first environment if any exist
    selected_env_id =
      case environments do
        [first | _] -> first.id
        _ -> nil
      end

    env_variables =
      if selected_env_id,
        do: load_env_variables(tenant_id, selected_env_id),
        else: []

    socket
    |> assign(:environments, environments)
    |> assign(:global_variables, global_variables)
    |> assign(:env_variables, env_variables)
    |> assign(:selected_env_id, selected_env_id)
  end

  defp format_ash_error(%Ash.Error.Invalid{} = error) do
    error.errors
    |> Enum.map(fn
      %{field: field, message: message} when not is_nil(field) ->
        "#{field}: #{message}"

      %{message: message} ->
        message

      err ->
        inspect(err)
    end)
    |> Enum.join(", ")
  end

  defp format_ash_error(error) when is_binary(error), do: error
  defp format_ash_error(error), do: inspect(error)

  defp build_section_update_params("basic", params), do: %{name: params["name"]}

  defp build_section_update_params("masking", params) do
    %{
      mask_headers: parse_list_field(params["mask_headers"]),
      mask_query_params: parse_list_field(params["mask_query_params"]),
      mask_body_patterns: parse_list_field(params["mask_body_patterns"]),
      allow_filter_on_masked_data: params["allow_filter_on_masked_data"] == "true"
    }
  end

  defp build_section_update_params("redaction", params) do
    %{
      redaction_enabled: params["redaction_enabled"] == "true",
      redact_headers: parse_list_field(params["redact_headers"]),
      redact_query_params: parse_list_field(params["redact_query_params"]),
      redact_body_patterns: parse_list_field(params["redact_body_patterns"])
    }
  end

  defp build_section_update_params("proxy", params) do
    %{
      recording_mode: String.to_existing_atom(params["recording_mode"]),
      ignored_hosts: parse_list_field(params["ignored_hosts"]),
      recorded_hosts: parse_list_field(params["recorded_hosts"]),
      protocol_preference: String.to_existing_atom(params["protocol_preference"]),
      client_protocol_preference: String.to_existing_atom(params["client_protocol_preference"]),
      websocket_enabled: params["websocket_enabled"] == "true",
      retry_policy: String.to_existing_atom(params["retry_policy"])
    }
  end

  defp build_section_update_params("file_storage", params) do
    %{
      save_large_payload_to_file_domains:
        parse_list_field(params["save_large_payload_to_file_domains"])
    }
  end

  defp build_section_update_params("rate_limits", params) do
    %{
      rate_limit_enabled: params["rate_limit_enabled"] == "true",
      rate_limit_http_per_second: parse_integer_field(params["rate_limit_http_per_second"]),
      rate_limit_http_per_minute: parse_integer_field(params["rate_limit_http_per_minute"]),
      rate_limit_http_per_hour: parse_integer_field(params["rate_limit_http_per_hour"]),
      rate_limit_http_per_day: parse_integer_field(params["rate_limit_http_per_day"]),
      rate_limit_http_per_week: parse_integer_field(params["rate_limit_http_per_week"]),
      rate_limit_http_per_month: parse_integer_field(params["rate_limit_http_per_month"]),
      rate_limit_websocket_per_second:
        parse_integer_field(params["rate_limit_websocket_per_second"]),
      rate_limit_websocket_per_minute:
        parse_integer_field(params["rate_limit_websocket_per_minute"]),
      rate_limit_websocket_per_hour: parse_integer_field(params["rate_limit_websocket_per_hour"]),
      rate_limit_websocket_per_day: parse_integer_field(params["rate_limit_websocket_per_day"]),
      rate_limit_websocket_per_week: parse_integer_field(params["rate_limit_websocket_per_week"]),
      rate_limit_websocket_per_month:
        parse_integer_field(params["rate_limit_websocket_per_month"])
    }
  end

  defp build_section_update_params(_section, _params), do: %{}

  defp handle_successful_section_update(
         socket,
         updated_tenant,
         section,
         update_params,
         original_tenant
       ) do
    Settings.update_tenant_settings(updated_tenant.id, updated_tenant)
    maybe_clear_connection_pools(section, update_params, original_tenant)

    socket =
      socket
      |> assign(:tenant, updated_tenant)
      |> assign(:editing_section, nil)
      |> assign(:form_data, %{})
      |> assign(:error, nil)
      |> notify_success("Settings updated successfully")

    {:noreply, socket}
  end

  defp maybe_clear_connection_pools("proxy", update_params, tenant) do
    protocol_changed = protocol_preference_changed?(update_params, tenant)
    client_protocol_changed = client_protocol_preference_changed?(update_params, tenant)

    if protocol_changed || client_protocol_changed do
      MintPoolHttpClient.remove_pools(tenant.id)
      reason = pool_clear_reason(protocol_changed, client_protocol_changed)
      Logger.info("Cleared connection pools for tenant #{tenant.id} due to #{reason}")
    end
  end

  defp maybe_clear_connection_pools(_section, _update_params, _tenant), do: :ok

  defp protocol_preference_changed?(params, tenant) do
    Map.has_key?(params, :protocol_preference) &&
      params.protocol_preference != tenant.protocol_preference
  end

  defp client_protocol_preference_changed?(params, tenant) do
    Map.has_key?(params, :client_protocol_preference) &&
      params.client_protocol_preference != tenant.client_protocol_preference
  end

  defp pool_clear_reason(true, true),
    do: "protocol preference and client protocol preference changes"

  defp pool_clear_reason(true, false), do: "protocol preference change"
  defp pool_clear_reason(false, true), do: "client protocol preference change"

  defp toggle_tenant_status(socket, tenant) do
    case Ash.update(tenant, %{disabled: !tenant.disabled}, action: :update, authorize?: false) do
      {:ok, updated_tenant} -> handle_tenant_toggle_success(socket, tenant, updated_tenant)
      {:error, error} -> handle_tenant_toggle_error(socket, error)
    end
  end

  defp handle_tenant_toggle_success(socket, tenant, updated_tenant) do
    if updated_tenant.disabled, do: disable_tenant_cascade(updated_tenant.id)

    case load_tenant(updated_tenant.id) do
      {:ok, fresh_tenant} ->
        action = if tenant.disabled, do: "enabled", else: "disabled"

        socket =
          socket
          |> assign(:tenant, fresh_tenant)
          |> notify_success("Tenant #{action} successfully")
          |> load_api_keys(fresh_tenant)
          |> load_proxy_users(fresh_tenant)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to reload tenant #{updated_tenant.id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to reload tenant data")}
    end
  end

  defp handle_tenant_toggle_error(socket, error) do
    Logger.error("Failed to toggle tenant status: #{inspect(error)}")
    {:noreply, notify_error(socket, "Failed to update tenant status")}
  end

  # Form data builders for edit_section handler
  defp build_section_form_data("basic", tenant) do
    %{"name" => tenant.name}
  end

  defp build_section_form_data("masking", tenant) do
    %{
      "mask_headers" => Enum.join(tenant.mask_headers || [], "\n"),
      "mask_query_params" => Enum.join(tenant.mask_query_params || [], "\n"),
      "mask_body_patterns" => Enum.join(tenant.mask_body_patterns || [], "\n"),
      "allow_filter_on_masked_data" => to_string(tenant.allow_filter_on_masked_data || false)
    }
  end

  defp build_section_form_data("redaction", tenant) do
    %{
      "redaction_enabled" => to_string(tenant.redaction_enabled || false),
      "redact_headers" => Enum.join(tenant.redact_headers || [], "\n"),
      "redact_query_params" => Enum.join(tenant.redact_query_params || [], "\n"),
      "redact_body_patterns" => Enum.join(tenant.redact_body_patterns || [], "\n")
    }
  end

  defp build_section_form_data("proxy", tenant) do
    %{
      "recording_mode" => to_string(tenant.recording_mode || :record_all),
      "ignored_hosts" => Enum.join(tenant.ignored_hosts || [], "\n"),
      "recorded_hosts" => Enum.join(tenant.recorded_hosts || [], "\n"),
      "protocol_preference" => to_string(tenant.protocol_preference || :auto),
      "client_protocol_preference" => to_string(tenant.client_protocol_preference || :http1_only),
      "websocket_enabled" => tenant.websocket_enabled || false,
      "retry_policy" => to_string(tenant.retry_policy || :safe)
    }
  end

  defp build_section_form_data("file_storage", tenant) do
    %{
      "save_large_payload_to_file_domains" =>
        Enum.join(tenant.save_large_payload_to_file_domains || [], "\n")
    }
  end

  @rate_limit_fields [
    :rate_limit_enabled,
    :rate_limit_http_per_second,
    :rate_limit_http_per_minute,
    :rate_limit_http_per_hour,
    :rate_limit_http_per_day,
    :rate_limit_http_per_week,
    :rate_limit_http_per_month,
    :rate_limit_websocket_per_second,
    :rate_limit_websocket_per_minute,
    :rate_limit_websocket_per_hour,
    :rate_limit_websocket_per_day,
    :rate_limit_websocket_per_week,
    :rate_limit_websocket_per_month
  ]

  defp build_section_form_data("rate_limits", tenant) do
    Map.new(@rate_limit_fields, fn field ->
      default = if field == :rate_limit_enabled, do: false, else: ""
      {to_string(field), to_string(Map.get(tenant, field) || default)}
    end)
  end

  defp build_section_form_data(_section, _tenant), do: %{}

  defp load_tenant(tenant_id) do
    Ash.get(Tenant, tenant_id, actor: :system, authorize?: false)
  end

  defp tenant_admin_for?(user, tenant_id) do
    query =
      UserTenantMembership
      |> Ash.Query.filter(
        user_id == ^user.id and tenant_id == ^tenant_id and role == :tenant_admin
      )
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false) do
      {:ok, [_membership]} -> true
      _ -> false
    end
  end

  defp disable_tenant_cascade(tenant_id) do
    require Logger

    try do
      # Disable all API keys for this tenant
      case ApiKey.read(filter: [tenant_id: tenant_id], authorize?: false) do
        {:ok, api_keys} ->
          Enum.each(api_keys, fn api_key ->
            case Ash.update(api_key, %{disabled: true}, action: :update, authorize?: false) do
              {:ok, _} ->
                :ok

              {:error, error} ->
                Logger.error("Failed to disable API key #{api_key.id}: #{inspect(error)}")
            end
          end)

        {:error, error} ->
          Logger.error("Failed to load API keys for tenant #{tenant_id}: #{inspect(error)}")
      end

      # Disable all proxy users for this tenant
      case ProxyUser.read(filter: [tenant_id: tenant_id], authorize?: false) do
        {:ok, proxy_users} ->
          Enum.each(proxy_users, fn proxy_user ->
            case Ash.update(proxy_user, %{active: false}, action: :update, authorize?: false) do
              {:ok, _} ->
                :ok

              {:error, error} ->
                Logger.error("Failed to disable proxy user #{proxy_user.id}: #{inspect(error)}")
            end
          end)

        {:error, error} ->
          Logger.error("Failed to load proxy users for tenant #{tenant_id}: #{inspect(error)}")
      end
    rescue
      error ->
        Logger.error("Error in disable_tenant_cascade: #{inspect(error)}")
    end
  end

  defp load_tenant_stats(socket, tenant) do
    # Count HTTP exchanges for this tenant
    exchange_count =
      try do
        HttpExchange
        |> Ash.Query.new()
        |> Ash.count!(authorize?: false, tenant: tenant.id)
      rescue
        _ -> 0
      end

    # Count tests (mocks/asserts) for this tenant
    mock_count =
      try do
        Test
        |> Ash.Query.new()
        |> Ash.count!(authorize?: false, tenant: tenant.id)
      rescue
        _ -> 0
      end

    stats = %{
      member_count: length(socket.assigns[:members] || []),
      proxy_user_count: length(socket.assigns[:proxy_users] || []),
      exchange_count: exchange_count,
      mock_count: mock_count
    }

    assign(socket, :stats, stats)
  end

  defp load_tenant_users(socket, tenant) do
    # Load tenant members
    query =
      UserTenantMembership
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.load([:user])

    members =
      case Ash.read(query, actor: :system, authorize?: false) do
        {:ok, results} ->
          # Ensure disabled field has a value
          Enum.map(results, fn member ->
            Map.put_new(member, :disabled, false)
          end)

        _ ->
          []
      end

    assign(socket, :members, members)
  end

  defp load_proxy_users(socket, tenant) do
    query =
      ProxyUser
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.load([:total_requests, :last_used_at, :ip_addresses])

    proxy_users =
      case Ash.read(query, actor: :system, authorize?: false, tenant: tenant.id) do
        {:ok, results} -> results
        _ -> []
      end

    assign(socket, :proxy_users, proxy_users)
  end

  defp load_storage_stats(socket, tenant) do
    {:ok, stats} = ReactiveProxy.BodyStorage.get_tenant_storage_stats(tenant.id)
    assign(socket, :storage_stats, stats)
  end

  defp load_api_keys(socket, tenant) do
    Logger.info("Loading API keys for tenant: #{tenant.id}")

    query =
      ApiKey
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.load([:user])
      |> Ash.Query.sort(inserted_at: :desc)

    api_keys =
      case Ash.read(query, actor: :system, authorize?: false, tenant: tenant.id) do
        {:ok, results} ->
          Logger.info("Found #{length(results)} API keys")
          results

        {:error, error} ->
          Logger.error("Error loading API keys: #{inspect(error)}")
          []
      end

    assign(socket, :api_keys, api_keys)
  end

  defp parse_list_field(string) when is_binary(string) do
    string
    |> String.split("\n")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp parse_list_field(_), do: []

  defp parse_integer_field(nil), do: nil
  defp parse_integer_field(""), do: nil

  defp parse_integer_field(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_integer_field(value) when is_integer(value), do: value

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    Enum.map_join(errors, ", ", fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
  end

  defp format_changeset_errors(_), do: "Unknown error"

  # Check if a user is already a member of the tenant
  defp member_exists?(members, user, email) do
    Enum.find(members, fn member ->
      member.user_id == user.id ||
        (member.user && String.downcase(to_string(member.user.email)) == String.downcase(email))
    end)
  end

  # Format membership creation error messages
  defp format_membership_error(error) do
    cond do
      String.contains?(inspect(error), "user_tenant_memberships_user_id_tenant_id_index") ->
        "User is already a member of this organization"

      String.contains?(inspect(error), "unique_constraint") ->
        "This user is already a member"

      true ->
        format_changeset_errors(error)
    end
  end

  # Create a new tenant membership
  defp create_tenant_membership(user, tenant, role, current_user, socket) do
    case UserTenantMembership.create(
           %{user_id: user.id, tenant_id: tenant.id, role: role},
           actor: current_user
         ) do
      {:ok, _membership} ->
        socket =
          socket
          |> assign(:show_add_member_modal, false)
          |> assign(:add_member_error, nil)
          |> notify_success("Member added successfully")
          |> load_tenant_users(tenant)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to add member to tenant #{tenant.id}: #{inspect(error)}")
        error_message = format_membership_error(error)
        socket = assign(socket, :add_member_error, error_message)
        {:noreply, socket}
    end
  end

  defp find_or_create_user(email) do
    alias User
    require Ash.Query

    # Try to find existing user by email using proper Ash query
    query =
      User
      |> Ash.Query.filter(email == ^email)
      |> Ash.Query.limit(1)

    case Ash.read(query, authorize?: false) do
      {:ok, []} ->
        # User doesn't exist, create an invitation
        # Generate a random temporary password for the user
        temp_password = :crypto.strong_rand_bytes(32) |> Base.encode64()

        case Ash.Changeset.for_create(User, :register_with_password, %{
               email: email,
               password: temp_password,
               password_confirmation: temp_password
             })
             |> Ash.create(authorize?: false) do
          {:ok, user} ->
            # The user has been created, they will receive a confirmation email
            # due to the confirm_new_user add-on in the User resource
            {:ok, user}

          {:error, %Ash.Changeset{} = changeset} ->
            # Try to extract a meaningful error message
            error = format_changeset_errors(changeset)
            {:error, error}

          {:error, error} ->
            # Handle non-changeset errors
            {:error, "Failed to create user: #{inspect(error)}"}
        end

      {:ok, [user | _]} ->
        # User already exists
        {:ok, user}

      {:error, _error} ->
        {:error, "Failed to lookup user"}
    end
  end

  defp resend_user_invitation(user) do
    # Get the confirmation strategy
    strategy = AshAuthentication.Info.strategy!(User, :confirm_new_user)

    # Create a token manually
    claims = %{
      "act" => to_string(strategy.name),
      "pur" => "confirm",
      "sub" => AshAuthentication.user_to_subject(user)
    }

    # Generate the token using Joken - pass lifetime as tuple
    case AshAuthentication.Jwt.token_for_user(user, claims,
           # This is already a tuple like {3, :days}
           token_lifetime: strategy.token_lifetime,
           purpose: :confirm
         ) do
      {:ok, token, _claims} ->
        # Send the confirmation email
        {sender_module, _opts} = strategy.sender
        sender_module.send(user, token, nil)
        :ok

      _ ->
        # Fallback: just send with a simple token
        token = Base.url_encode64(:crypto.strong_rand_bytes(32))
        {sender_module, _opts} = strategy.sender
        sender_module.send(user, token, nil)
        :ok
    end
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

  defp format_role(:tenant_admin), do: "Administrator"
  defp format_role(:test_admin), do: "Test Admin"
  defp format_role(:log_viewer), do: "Log Viewer"
  defp format_role(:proxy_user), do: "Proxy User"
  defp format_role(role), do: Phoenix.Naming.humanize(to_string(role))

  defp format_auth_mode(:basic), do: "Password"
  defp format_auth_mode(:ip), do: "IP Only"
  defp format_auth_mode(:both), do: "Password + IP"
  defp format_auth_mode(_), do: "Unknown"

  defp load_proxy_user_ip_addresses(proxy_user_id, tenant_id) do
    query =
      ReactiveProxy.Accounts.ProxyIpAddress
      |> Ash.Query.filter(proxy_user_id == ^proxy_user_id)
      |> Ash.Query.load([:total_requests, :last_used_at])

    case Ash.read(query, authorize?: false, tenant: tenant_id) do
      {:ok, addresses} -> addresses
      _ -> []
    end
  end

  defp find_and_toggle_ip_address(ip_id, ip_addresses) do
    case Enum.find(ip_addresses, &(&1.id == ip_id)) do
      nil ->
        {:error, :not_found}

      ip_address ->
        ProxyIpAddress.update(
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
        case ProxyIpAddress.destroy(
               ip_address,
               authorize?: false,
               tenant: ip_address.tenant_id
             ) do
          :ok -> {:ok, ip_address}
          error -> error
        end
    end
  end

  # Certificate helper functions
  defp load_certificates(socket, tenant) do
    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.sort(inserted_at: :desc)

    certificates =
      case Ash.read(query, authorize?: false, tenant: tenant.id) do
        {:ok, certs} -> certs
        _ -> []
      end

    socket
    |> assign(:certificates, certificates)
    |> assign(:has_certificates, certificates != [])
  end

  defp load_ca_certificates(socket, tenant) do
    query =
      UpstreamCaCertificate
      |> Ash.Query.filter(tenant_id == ^tenant.id)
      |> Ash.Query.sort(inserted_at: :desc)

    ca_certificates =
      case Ash.read(query, domain: ReactiveProxy.SSL, authorize?: false) do
        {:ok, certs} ->
          certs

        {:error, error} ->
          Logger.error(
            "Failed to load CA certificates for tenant #{tenant.id}: #{inspect(error)}"
          )

          []
      end

    assign(socket, :ca_certificates, ca_certificates)
  end

  defp upload_ca_certificate(_params, _tenant_id) do
    # TODO: This function needs to be implemented once the CA certificate upload UI is ready
    {:error, "CA certificate upload not yet implemented"}
  end

  defp generate_and_save_certificate(params, tenant_id) do
    # Generate the certificate
    gen_params = %{
      organization: params["organization"],
      common_name: params["common_name"] || "#{params["organization"]} Root CA",
      country: params["country"],
      state: params["state"],
      city: params["city"],
      validity_days: String.to_integer(params["validity_days"]),
      key_size: String.to_integer(params["key_size"])
    }

    Logger.info("Generating certificate with params: #{inspect(gen_params)}")

    case CertificateHelper.generate_ca_certificate(gen_params) do
      {:ok, %{cert_pem: cert_pem, key_pem: key_pem, metadata: metadata}} ->
        Logger.info("Certificate generated, encrypting key...")
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :generated,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            organization: params["organization"],
            common_name: gen_params.common_name,
            country: params["country"],
            state: params["state"],
            city: params["city"],
            validity_days: gen_params.validity_days,
            key_size: gen_params.key_size,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp upload_and_save_certificate(params, tenant_id) do
    cert_pem = params["cert_pem"]
    key_pem = params["key_pem"]

    # Validate the certificate and key
    case CertificateHelper.validate_certificate_pair(cert_pem, key_pem) do
      {:ok, metadata} ->
        # Encrypt the private key
        encrypted_key = CertificateHelper.encrypt_private_key(key_pem, tenant_id)

        # Save to database
        TenantCertificate.create(
          %{
            tenant_id: tenant_id,
            name: params["name"],
            description: params["description"],
            cert_type: :uploaded,
            ca_cert_pem: cert_pem,
            ca_key_pem_encrypted: encrypted_key,
            subject_info: metadata.subject_info,
            issuer_info: metadata.issuer_info,
            valid_from: metadata.valid_from,
            valid_until: metadata.valid_until,
            fingerprint: metadata.fingerprint,
            serial_number: metadata.serial_number
          },
          authorize?: false
        )

      error ->
        error
    end
  end

  defp build_tenant_uri(tenant_id, params) do
    # Filter out routing params (like "id") but keep other query params
    query_params =
      params
      |> Map.drop(["id"])
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.into(%{})

    if map_size(query_params) > 0 do
      "/tenants/#{tenant_id}?" <> URI.encode_query(query_params)
    else
      "/tenants/#{tenant_id}"
    end
  end

  # Helper function to count data older than retention policy and total count
  defp count_data_stats(tenant) do
    stats = %{
      http_exchanges:
        count_resource_stats(
          HttpExchange,
          tenant,
          tenant.retention_http_exchanges_days,
          :requested_at
        ),
      websocket_sessions:
        count_resource_stats(
          WebSocketSession,
          tenant,
          tenant.retention_websocket_sessions_days,
          :connected_at
        ),
      websocket_messages:
        count_resource_stats(
          WebSocketMessage,
          tenant,
          tenant.retention_websocket_sessions_days,
          :timestamp
        ),
      rule_executions:
        count_resource_stats(
          RuleExecution,
          tenant,
          tenant.retention_rule_executions_days,
          :inserted_at
        ),
      passthrough_stats:
        count_resource_stats(
          PassthroughStats,
          tenant,
          tenant.retention_passthrough_stats_days,
          :period_start
        ),
      certificate_errors:
        count_resource_stats(
          CertificateError,
          tenant,
          tenant.retention_certificate_errors_days,
          :occurred_at
        ),
      test_executions:
        count_resource_stats(
          TestExecution,
          tenant,
          tenant.retention_test_executions_days,
          :inserted_at
        )
    }

    {:ok, stats}
  rescue
    error ->
      Logger.error("Failed to count data stats for tenant #{tenant.id}: #{inspect(error)}")
      {:error, error}
  end

  defp count_resource_stats(resource_module, tenant, retention_days, timestamp_field) do
    # Special handling for WebSocketMessage which doesn't have tenant_id
    # It needs to filter through the session relationship
    is_websocket_message = resource_module == WebSocketMessage

    # Count total records
    total_query =
      if is_websocket_message do
        resource_module
        |> Ash.Query.filter(expr(session.tenant_id == ^tenant.id))
      else
        resource_module |> Ash.Query.new()
      end

    total_count =
      if is_websocket_message do
        Ash.count!(total_query, authorize?: false)
      else
        Ash.count!(total_query, authorize?: false, tenant: tenant.id)
      end

    # Count old records if retention policy is set
    old_count =
      if is_nil(retention_days) || retention_days == 0 do
        0
      else
        # Use midnight cutoff to match cleanup worker behavior
        cutoff_date =
          Date.utc_today() |> Date.add(-retention_days) |> DateTime.new!(~T[00:00:00])

        old_query =
          if is_websocket_message do
            resource_module
            |> Ash.Query.filter(
              expr(session.tenant_id == ^tenant.id and ^ref(timestamp_field) < ^cutoff_date)
            )
          else
            resource_module
            |> Ash.Query.filter(expr(^ref(timestamp_field) < ^cutoff_date))
          end

        if is_websocket_message do
          Ash.count!(old_query, authorize?: false)
        else
          Ash.count!(old_query, authorize?: false, tenant: tenant.id)
        end
      end

    result = %{total: total_count, old: old_count, retention_days: retention_days}

    Logger.debug(
      "Count for #{inspect(resource_module)} using #{timestamp_field}: #{inspect(result)}"
    )

    result
  rescue
    error ->
      Logger.warning(
        "Failed to count #{inspect(resource_module)} for tenant #{tenant.id}: #{inspect(error)}"
      )

      %{total: 0, old: 0, retention_days: retention_days}
  end

  # Helper function to extract query string from current_uri for use in navigation links
  defp get_query_string(current_uri) when is_binary(current_uri) do
    uri = URI.parse(current_uri)
    if uri.query, do: "?" <> uri.query, else: ""
  end

  defp get_query_string(_), do: ""

  # Environment and Variable loading
  defp load_environments_and_variables(socket, tenant) do
    environments = load_environments(tenant.id)
    global_variables = load_global_variables(tenant.id)

    # Select first environment if any exist
    selected_env_id =
      case environments do
        [first | _] -> first.id
        _ -> nil
      end

    env_variables =
      if selected_env_id,
        do: load_env_variables(tenant.id, selected_env_id),
        else: []

    socket
    |> assign(:environments, environments)
    |> assign(:global_variables, global_variables)
    |> assign(:env_variables, env_variables)
    |> assign(:selected_env_id, selected_env_id)
  end

  defp load_environments(tenant_id) do
    case ReactiveProxy.Testing.Environment.by_tenant(tenant_id,
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, environments} -> environments
      {:error, _} -> []
    end
  end

  defp load_global_variables(tenant_id) do
    case ReactiveProxy.Testing.Variable.by_tenant(tenant_id, tenant: tenant_id, authorize?: false) do
      {:ok, variables} -> Enum.filter(variables, & &1.is_global)
      {:error, _} -> []
    end
  end

  defp load_env_variables(tenant_id, environment_id) do
    case ReactiveProxy.Testing.Variable.list_by_environment(environment_id,
           tenant: tenant_id,
           authorize?: false
         ) do
      {:ok, variables} -> variables
      {:error, _} -> []
    end
  end
end
