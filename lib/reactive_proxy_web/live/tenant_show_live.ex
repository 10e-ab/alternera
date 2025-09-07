defmodule ReactiveProxyWeb.TenantShowLive do
  @moduledoc """
  LiveView for displaying and editing a single tenant's details and settings.
  Uses a tabbed interface similar to the settings page.
  """

  use ReactiveProxyWeb, :live_view
  require Logger
  alias ReactiveProxy.Accounts.{Tenant, User, UserTenantMembership, ProxyUser}
  alias ReactiveProxy.Accounts.ApiKey
  alias ReactiveProxy.SSL.{TenantCertificate, CertificateHelper}
  import ReactiveProxyWeb.NotificationHelpers
  require Ash.Query

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => tenant_id}, _session, socket) do
    current_user = socket.assigns.current_user

    # Check if user is a super admin or tenant admin for this specific tenant
    cond do
      current_user.is_super_admin ->
        mount_tenant_page(tenant_id, current_user, socket, true)

      is_tenant_admin_for?(current_user, tenant_id) ->
        mount_tenant_page(tenant_id, current_user, socket, false)

      true ->
        socket =
          socket
          |> notify_error("You don't have permission to access this tenant page")
          |> redirect(to: ~p"/")

        {:ok, socket}
    end
  end

  defp mount_tenant_page(tenant_id, current_user, socket, is_super_admin) do
    case load_tenant(tenant_id) do
      {:ok, tenant} ->
        socket =
          socket
          |> assign(:page_title, "Tenant: #{tenant.name}")
          |> assign(:current_scope, current_user)
          |> assign(:current_user, current_user)
          |> assign(:tenant, tenant)
          |> assign(:is_super_admin, is_super_admin)
          |> assign(:active_tab, "settings")
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> assign(:editing_member_id, nil)
          |> assign(:editing_member_role, nil)
          |> assign(:show_add_member_modal, false)
          |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
          |> assign(:add_member_error, nil)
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
          |> assign(:storage_stats, %{file_count: 0, total_size_bytes: 0, total_size_mb: 0})
          |> assign(:show_cleanup_confirmation, false)
          |> assign(:certificates, [])
          |> assign(:has_certificates, false)
          |> assign(:show_generate_cert_form, false)
          |> assign(:show_upload_cert_form, false)
          |> assign(:selected_certificate, nil)
          |> load_tenant_stats(tenant)
          |> load_tenant_users(tenant)
          |> load_proxy_users(tenant)
          |> load_api_keys(tenant)
          |> load_certificates(tenant)
          |> load_storage_stats(tenant)

        {:ok, socket}

      {:error, _} ->
        redirect_path = if is_super_admin, do: ~p"/admin", else: ~p"/"

        socket =
          socket
          |> notify_error("Tenant not found")
          |> redirect(to: redirect_path)

        {:ok, socket}
    end
  end

  @impl true
  def handle_event("switch_tab", %{"tab" => tab}, socket) do
    {:noreply, assign(socket, :active_tab, tab)}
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

      {:error, _} ->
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

        {:error, _} ->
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

    # First, find or create the user
    email = form_params["email"]
    role = String.to_existing_atom(form_params["role"])

    case find_or_create_user(email) do
      {:ok, user} ->
        # Check if user is already a member - compare both user_id and email
        existing_membership =
          Enum.find(socket.assigns.members, fn member ->
            member.user_id == user.id ||
              (member.user &&
                 String.downcase(to_string(member.user.email)) == String.downcase(email))
          end)

        if existing_membership do
          socket =
            socket
            |> assign(:add_member_error, "User is already a member of this organization")
            |> assign(:show_add_member_modal, true)

          {:noreply, socket}
        else
          # Add user to tenant
          case UserTenantMembership.create(
                 %{
                   user_id: user.id,
                   tenant_id: tenant.id,
                   role: role
                 },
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
              error_message =
                cond do
                  String.contains?(
                    inspect(error),
                    "user_tenant_memberships_user_id_tenant_id_index"
                  ) ->
                    "User is already a member of this organization"

                  String.contains?(inspect(error), "unique_constraint") ->
                    "This user is already a member"

                  true ->
                    format_changeset_errors(error)
                end

              socket = assign(socket, :add_member_error, error_message)
              {:noreply, socket}
          end
        end

      {:error, reason} ->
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

        {:error, _} ->
          socket = notify_error(socket, "Failed to update member status")
          {:noreply, socket}
      end
    end
  end

  # Proxy User Management Events
  def handle_event(
        "create_proxy_user",
        %{"display_name" => display_name, "auth_mode" => auth_mode},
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
          |> assign(:new_proxy_user, new_proxy_user)
          |> assign(:show_proxy_password, false)
          |> load_proxy_users(tenant)
          |> notify_success("Proxy user created successfully")

        {:noreply, socket}

      {:error, error} ->
        socket =
          notify_error(
            socket,
            "Failed to create proxy user: #{format_changeset_errors(error)}"
          )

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

        {:error, _} ->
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

        {:error, _} ->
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

        {:error, _} ->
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
      case ReactiveProxy.Accounts.ProxyIpAddress.create(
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

      {:error, _} ->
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

      {:error, _} ->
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
    tenant = socket.assigns.tenant

    form_data =
      case section do
        "basic" ->
          %{"name" => tenant.name}

        "masking" ->
          %{
            "mask_headers" => Enum.join(tenant.mask_headers || [], "\n"),
            "mask_query_params" => Enum.join(tenant.mask_query_params || [], "\n"),
            "allow_filter_on_masked_data" =>
              to_string(tenant.allow_filter_on_masked_data || false)
          }

        "redaction" ->
          %{
            "redaction_enabled" => to_string(tenant.redaction_enabled || false),
            "redact_headers" => Enum.join(tenant.redact_headers || [], "\n"),
            "redact_query_params" => Enum.join(tenant.redact_query_params || [], "\n")
          }

        "proxy" ->
          %{
            "ignored_hosts" => Enum.join(tenant.ignored_hosts || [], "\n")
          }

        "file_storage" ->
          %{
            "save_large_payload_to_file_domains" =>
              Enum.join(tenant.save_large_payload_to_file_domains || [], "\n")
          }

        _ ->
          %{}
      end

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

  def handle_event("save_section", %{"form" => form_params}, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user
    section = socket.assigns.editing_section

    update_params =
      case section do
        "basic" ->
          %{name: form_params["name"]}

        "masking" ->
          %{
            mask_headers: parse_list_field(form_params["mask_headers"]),
            mask_query_params: parse_list_field(form_params["mask_query_params"]),
            allow_filter_on_masked_data: form_params["allow_filter_on_masked_data"] == "true"
          }

        "redaction" ->
          %{
            redaction_enabled: form_params["redaction_enabled"] == "true",
            redact_headers: parse_list_field(form_params["redact_headers"]),
            redact_query_params: parse_list_field(form_params["redact_query_params"])
          }

        "proxy" ->
          %{
            ignored_hosts: parse_list_field(form_params["ignored_hosts"])
          }

        "file_storage" ->
          %{
            save_large_payload_to_file_domains:
              parse_list_field(form_params["save_large_payload_to_file_domains"])
          }

        _ ->
          %{}
      end

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        # Update the settings cache with the new tenant data
        ReactiveProxy.SettingsCache.update_tenant_settings(updated_tenant.id, updated_tenant)

        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> notify_success("Settings updated successfully")

        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)

        socket =
          socket
          |> assign(:error, error_message)

        {:noreply, socket}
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

            {:error, _} ->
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
        ReactiveProxy.Proxy.HttpExchange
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

  def handle_event("show_delete_exchanges_modal", _params, socket) do
    tenant = socket.assigns.tenant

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
        ReactiveProxy.Proxy.HttpExchange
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

  @impl true
  def handle_event("toggle_tenant_disabled", _params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    # Manual authorization check - only super admins can disable/enable tenants
    if current_user.is_super_admin do
      case Ash.update(tenant, %{disabled: !tenant.disabled}, action: :update, authorize?: false) do
        {:ok, updated_tenant} ->
          # If disabling tenant, cascade disable to API keys and proxy users
          if updated_tenant.disabled do
            disable_tenant_cascade(updated_tenant.id)
          end

          # Reload tenant with fresh data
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

            {:error, _} ->
              {:noreply, notify_error(socket, "Failed to reload tenant data")}
          end

        {:error, error} ->
          require Logger
          Logger.error("Failed to toggle tenant status: #{inspect(error)}")
          {:noreply, notify_error(socket, "Failed to update tenant status")}
      end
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
          ReactiveProxy.SSL.CertificateManager.activate_tenant_certificate(tenant_id, cert.id)

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate activated successfully")

          {:noreply, socket}

        {:error, _} ->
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
          ReactiveProxy.SSL.CertificateManager.deactivate_tenant_certificate(
            socket.assigns.tenant.id
          )

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate deactivated")

          {:noreply, socket}

        {:error, _} ->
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
          ReactiveProxy.SSL.CertificateManager.delete_tenant_certificate(
            socket.assigns.tenant.id,
            cert.id
          )

          socket =
            socket
            |> load_certificates(socket.assigns.tenant)
            |> notify_success("Certificate deleted")

          {:noreply, socket}

        {:error, _} ->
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

  defp load_tenant(tenant_id) do
    Ash.get(Tenant, tenant_id, actor: :system, authorize?: false)
  end

  defp is_tenant_admin_for?(user, tenant_id) do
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

  defp load_tenant_stats(socket, _tenant) do
    # Load basic statistics (simplified for now)
    stats = %{
      member_count: 0,
      proxy_user_count: 0,
      exchange_count: 0,
      mock_count: 0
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
      ReactiveProxy.Accounts.ApiKey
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

  defp format_changeset_errors(%Ash.Changeset{errors: errors}) when errors != [] do
    errors
    |> Enum.map(fn error ->
      case error do
        %{field: field, message: message} -> "#{field}: #{message}"
        %{message: message} -> message
        _ -> "Unknown error"
      end
    end)
    |> Enum.join(", ")
  end

  defp format_changeset_errors(_), do: "Unknown error"

  defp find_or_create_user(email) do
    alias ReactiveProxy.Accounts.User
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
    strategy = AshAuthentication.Info.strategy!(ReactiveProxy.Accounts.User, :confirm_new_user)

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
  defp format_role(:mock_admin), do: "Mock Admin"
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

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope} current_user={@current_user}>
      <div class="max-w-6xl mx-auto">
        <%!-- Header --%>
        <div class="mb-6">
          <div class="flex items-center justify-between">
            <div>
              <div class="flex items-center gap-3">
                <h1 class="text-3xl font-bold text-gray-900 dark:text-white">{@tenant.name}</h1>
                <span class={[
                  "px-3 py-1 text-sm font-semibold rounded-full",
                  if(@tenant.disabled,
                    do: "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200",
                    else: "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200"
                  )
                ]}>
                  {if @tenant.disabled, do: "Disabled", else: "Active"}
                </span>
              </div>
              <p class="text-gray-600 dark:text-gray-400 mt-2">
                Created {Calendar.strftime(@tenant.inserted_at, "%B %d, %Y at %I:%M %p")}
              </p>
            </div>
            <div class="flex items-center gap-3">
              <%= if @is_super_admin do %>
                <.link
                  navigate="/admin"
                  class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                >
                  <.icon name="hero-arrow-left" class="w-4 h-4 inline mr-1" /> Back to Admin
                </.link>
              <% end %>

              <%= if @is_super_admin do %>
                <div class="flex items-center gap-3">
                  <button
                    phx-click="toggle_tenant_disabled"
                    title={
                      if @tenant.disabled,
                        do: "Enable tenant and restore access",
                        else: "Disable tenant and all its resources"
                    }
                    class={[
                      "px-4 py-2 text-sm font-medium text-white rounded-md flex items-center gap-2",
                      if(@tenant.disabled,
                        do: "bg-green-600 hover:bg-green-700",
                        else: "bg-orange-600 hover:bg-orange-700"
                      )
                    ]}
                  >
                    <.icon
                      name={if @tenant.disabled, do: "hero-play", else: "hero-pause"}
                      class="w-4 h-4"
                    />
                    {if @tenant.disabled, do: "Enable Tenant", else: "Disable Tenant"}
                  </button>

                  <button
                    phx-click="delete_tenant"
                    data-confirm="Are you sure you want to delete this tenant? This action cannot be undone."
                    class="px-4 py-2 text-sm font-medium text-white bg-red-600 hover:bg-red-700 rounded-md flex items-center gap-2"
                  >
                    <.icon name="hero-trash" class="w-4 h-4" /> Delete Tenant
                  </button>
                </div>
              <% end %>
            </div>
          </div>
        </div>

        <%!-- Statistics Summary --%>
        <div class="grid grid-cols-1 gap-4 sm:grid-cols-2 lg:grid-cols-4 mb-6">
          <div class="bg-white dark:bg-gray-800 rounded-lg shadow p-4">
            <div class="flex items-center">
              <div class="flex-shrink-0">
                <.icon name="hero-user-group" class="h-6 w-6 text-gray-400" />
              </div>
              <div class="ml-3">
                <p class="text-sm font-medium text-gray-500 dark:text-gray-400">Members</p>
                <p class="text-lg font-semibold text-gray-900 dark:text-white">{length(@members)}</p>
              </div>
            </div>
          </div>

          <div class="bg-white dark:bg-gray-800 rounded-lg shadow p-4">
            <div class="flex items-center">
              <div class="flex-shrink-0">
                <.icon name="hero-shield-check" class="h-6 w-6 text-gray-400" />
              </div>
              <div class="ml-3">
                <p class="text-sm font-medium text-gray-500 dark:text-gray-400">Proxy Users</p>
                <p class="text-lg font-semibold text-gray-900 dark:text-white">
                  {length(@proxy_users)}
                </p>
              </div>
            </div>
          </div>

          <div class="bg-white dark:bg-gray-800 rounded-lg shadow p-4">
            <div class="flex items-center">
              <div class="flex-shrink-0">
                <.icon name="hero-arrow-path" class="h-6 w-6 text-gray-400" />
              </div>
              <div class="ml-3">
                <p class="text-sm font-medium text-gray-500 dark:text-gray-400">Requests</p>
                <p class="text-lg font-semibold text-gray-900 dark:text-white">
                  {@stats.exchange_count}
                </p>
              </div>
            </div>
          </div>

          <div class="bg-white dark:bg-gray-800 rounded-lg shadow p-4">
            <div class="flex items-center">
              <div class="flex-shrink-0">
                <.icon name="hero-beaker" class="h-6 w-6 text-gray-400" />
              </div>
              <div class="ml-3">
                <p class="text-sm font-medium text-gray-500 dark:text-gray-400">Mocks</p>
                <p class="text-lg font-semibold text-gray-900 dark:text-white">{@stats.mock_count}</p>
              </div>
            </div>
          </div>
        </div>

        <%!-- Tab Navigation --%>
        <div class="border-b border-gray-200 dark:border-gray-700 mb-6">
          <nav class="-mb-px flex space-x-8">
            <button
              phx-click="switch_tab"
              phx-value-tab="settings"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "settings" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              Organization Settings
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

            <button
              phx-click="switch_tab"
              phx-value-tab="users"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "users" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              Organization Users
            </button>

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

            <button
              phx-click="switch_tab"
              phx-value-tab="certificates"
              class={"whitespace-nowrap py-2 px-1 border-b-2 font-medium text-sm " <>
                if @active_tab == "certificates" do
                  "border-blue-500 text-blue-600 dark:text-blue-400"
                else
                  "border-transparent text-gray-500 hover:text-gray-700 hover:border-gray-300 dark:text-gray-400 dark:hover:text-gray-300"
                end}
            >
              Certificates
            </button>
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
          </nav>
        </div>

        <%!-- Tab Content --%>
        <div class="space-y-6">
          <%!-- Organization Settings Tab --%>
          <%= if @active_tab == "settings" do %>
            <div class="space-y-6">
              <%!-- Basic Information --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <div class="flex items-center justify-between mb-4">
                    <div>
                      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                        Basic Information
                      </h3>
                    </div>
                    <%= if @editing_section != "basic" do %>
                      <button
                        phx-click="edit_section"
                        phx-value-section="basic"
                        class="text-sm text-indigo-600 hover:text-indigo-500 dark:text-indigo-400"
                      >
                        Edit
                      </button>
                    <% end %>
                  </div>

                  <%= if @editing_section == "basic" do %>
                    <form phx-submit="save_section" phx-change="update_form">
                      <div class="space-y-4">
                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Organization Name
                          </label>
                          <input
                            type="text"
                            name="form[name]"
                            value={@form_data["name"]}
                            required
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>

                        <%= if @error do %>
                          <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                            <p class="text-sm text-red-800 dark:text-red-200">{@error}</p>
                          </div>
                        <% end %>

                        <div class="flex justify-end space-x-3">
                          <button
                            type="button"
                            phx-click="cancel_edit"
                            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                          >
                            Cancel
                          </button>
                          <button
                            type="submit"
                            class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                          >
                            Save
                          </button>
                        </div>
                      </div>
                    </form>
                  <% else %>
                    <dl class="space-y-3">
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Organization Name
                        </dt>
                        <dd class="mt-1 text-sm">
                          <span class="text-gray-900 dark:text-white">{@tenant.name}</span>
                        </dd>
                      </div>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Tenant ID
                        </dt>
                        <dd class="mt-1 text-sm">
                          <code class="text-xs bg-gray-100 dark:bg-gray-700 px-2 py-1 rounded">
                            {@tenant.id}
                          </code>
                        </dd>
                      </div>
                    </dl>
                  <% end %>
                </div>
              </div>

              <%!-- Data Masking Settings --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <div class="flex items-center justify-between mb-4">
                    <div>
                      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                        Data Masking Settings
                      </h3>
                      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                        Configure which data should be masked in the UI (data is still stored in full)
                      </p>
                    </div>
                    <%= if @editing_section != "masking" do %>
                      <button
                        phx-click="edit_section"
                        phx-value-section="masking"
                        class="text-sm text-indigo-600 hover:text-indigo-500 dark:text-indigo-400"
                      >
                        Edit
                      </button>
                    <% end %>
                  </div>

                  <%= if @editing_section == "masking" do %>
                    <form phx-submit="save_section" phx-change="update_form">
                      <div class="space-y-4">
                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Masked Headers
                          </label>
                          <textarea
                            name="form[mask_headers]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="Authorization\nX-API-Key\nCookie"
                          >{@form_data["mask_headers"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One header name per line
                          </p>
                        </div>

                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Masked Query Parameters
                          </label>
                          <textarea
                            name="form[mask_query_params]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="api_key\ntoken\nsecret"
                          >{@form_data["mask_query_params"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One parameter name per line
                          </p>
                        </div>

                        <div>
                          <label class="flex items-center">
                            <input
                              type="checkbox"
                              name="form[allow_filter_on_masked_data]"
                              value="true"
                              checked={@form_data["allow_filter_on_masked_data"] == "true"}
                              class="rounded border-gray-300 text-indigo-600 focus:ring-indigo-500 dark:border-gray-600 dark:bg-gray-700"
                            />
                            <span class="ml-2 text-sm text-gray-700 dark:text-gray-300">
                              Allow filtering on masked data
                            </span>
                          </label>
                        </div>

                        <%= if @error do %>
                          <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                            <p class="text-sm text-red-800 dark:text-red-200">{@error}</p>
                          </div>
                        <% end %>

                        <div class="flex justify-end space-x-3">
                          <button
                            type="button"
                            phx-click="cancel_edit"
                            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                          >
                            Cancel
                          </button>
                          <button
                            type="submit"
                            class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                          >
                            Save
                          </button>
                        </div>
                      </div>
                    </form>
                  <% else %>
                    <dl class="space-y-3">
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Masked Headers
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.mask_headers && @tenant.mask_headers != [] do %>
                            <span class="text-gray-900 dark:text-white">
                              {Enum.join(@tenant.mask_headers, ", ")}
                            </span>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Masked Query Parameters
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.mask_query_params && @tenant.mask_query_params != [] do %>
                            <span class="text-gray-900 dark:text-white">
                              {Enum.join(@tenant.mask_query_params, ", ")}
                            </span>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Allow Filter on Masked Data
                        </dt>
                        <dd class="mt-1 text-sm">
                          <span class="text-gray-900 dark:text-white">
                            {if @tenant.allow_filter_on_masked_data, do: "Yes", else: "No"}
                          </span>
                        </dd>
                      </div>
                    </dl>
                  <% end %>
                </div>
              </div>

              <%!-- Data Redaction Settings --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <div class="flex items-center justify-between mb-4">
                    <div>
                      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                        Data Redaction Settings
                      </h3>
                      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                        Configure permanent data removal before storage
                      </p>
                    </div>
                    <%= if @editing_section != "redaction" do %>
                      <button
                        phx-click="edit_section"
                        phx-value-section="redaction"
                        class="text-sm text-indigo-600 hover:text-indigo-500 dark:text-indigo-400"
                      >
                        Edit
                      </button>
                    <% end %>
                  </div>

                  <%= if @editing_section == "redaction" do %>
                    <form phx-submit="save_section" phx-change="update_form">
                      <div class="space-y-4">
                        <div>
                          <label class="flex items-center">
                            <input
                              type="checkbox"
                              name="form[redaction_enabled]"
                              value="true"
                              checked={@form_data["redaction_enabled"] == "true"}
                              class="rounded border-gray-300 text-indigo-600 focus:ring-indigo-500 dark:border-gray-600 dark:bg-gray-700"
                            />
                            <span class="ml-2 text-sm font-medium text-gray-700 dark:text-gray-300">
                              Enable permanent data redaction
                            </span>
                          </label>
                        </div>

                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Redact Headers
                          </label>
                          <textarea
                            name="form[redact_headers]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="Authorization\nCookie\nX-Session-Token"
                          >{@form_data["redact_headers"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One header name per line. These will be permanently removed.
                          </p>
                        </div>

                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Redact Query Parameters
                          </label>
                          <textarea
                            name="form[redact_query_params]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="password\nssn\ncredit_card"
                          >{@form_data["redact_query_params"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One parameter name per line. These will be permanently removed.
                          </p>
                        </div>

                        <%= if @error do %>
                          <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                            <p class="text-sm text-red-800 dark:text-red-200">{@error}</p>
                          </div>
                        <% end %>

                        <div class="flex justify-end space-x-3">
                          <button
                            type="button"
                            phx-click="cancel_edit"
                            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                          >
                            Cancel
                          </button>
                          <button
                            type="submit"
                            class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                          >
                            Save
                          </button>
                        </div>
                      </div>
                    </form>
                  <% else %>
                    <dl class="space-y-3">
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Redaction Enabled
                        </dt>
                        <dd class="mt-1 text-sm">
                          <span class="text-gray-900 dark:text-white">
                            {if @tenant.redaction_enabled, do: "Yes", else: "No"}
                          </span>
                        </dd>
                      </div>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Redacted Headers
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.redact_headers && @tenant.redact_headers != [] do %>
                            <span class="text-gray-900 dark:text-white">
                              {Enum.join(@tenant.redact_headers, ", ")}
                            </span>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Redacted Query Parameters
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.redact_query_params && @tenant.redact_query_params != [] do %>
                            <span class="text-gray-900 dark:text-white">
                              {Enum.join(@tenant.redact_query_params, ", ")}
                            </span>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                    </dl>
                  <% end %>
                </div>
              </div>

              <%!-- Proxy Settings --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <div class="flex items-center justify-between mb-4">
                    <div>
                      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                        Proxy Settings
                      </h3>
                      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                        Configure proxy behavior for this organization
                      </p>
                    </div>
                    <%= if @editing_section != "proxy" do %>
                      <button
                        phx-click="edit_section"
                        phx-value-section="proxy"
                        class="text-sm text-indigo-600 hover:text-indigo-500 dark:text-indigo-400"
                      >
                        Edit
                      </button>
                    <% end %>
                  </div>

                  <%= if @editing_section == "proxy" do %>
                    <form phx-submit="save_section" phx-change="update_form">
                      <div class="space-y-4">
                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Ignored Hosts
                          </label>
                          <textarea
                            name="form[ignored_hosts]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="internal-api.com\ntrusted-service.com"
                          >{@form_data["ignored_hosts"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One hostname per line. These hosts will bypass proxy interception.
                          </p>
                        </div>

                        <%= if @error do %>
                          <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                            <p class="text-sm text-red-800 dark:text-red-200">{@error}</p>
                          </div>
                        <% end %>

                        <div class="flex justify-end space-x-3">
                          <button
                            type="button"
                            phx-click="cancel_edit"
                            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                          >
                            Cancel
                          </button>
                          <button
                            type="submit"
                            class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                          >
                            Save
                          </button>
                        </div>
                      </div>
                    </form>
                  <% else %>
                    <dl>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          Ignored Hosts
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.ignored_hosts && @tenant.ignored_hosts != [] do %>
                            <div class="space-y-1">
                              <%= for host <- @tenant.ignored_hosts do %>
                                <div class="font-mono text-xs bg-gray-100 dark:bg-gray-700 px-2 py-1 rounded inline-block mr-2">
                                  {host}
                                </div>
                              <% end %>
                            </div>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                    </dl>
                  <% end %>
                </div>
              </div>

              <%!-- File Storage Settings --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <div class="flex items-center justify-between mb-4">
                    <div>
                      <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                        Large Payload File Storage
                      </h3>
                      <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                        Domains listed here will save large payloads (>64KB) to files. Without this setting, large payloads are truncated to 64KB
                      </p>
                    </div>
                    <%= if @editing_section != "file_storage" do %>
                      <button
                        phx-click="edit_section"
                        phx-value-section="file_storage"
                        class="text-sm text-indigo-600 hover:text-indigo-500 dark:text-indigo-400"
                      >
                        Edit
                      </button>
                    <% end %>
                  </div>

                  <%= if @editing_section == "file_storage" do %>
                    <form phx-submit="save_section" phx-change="update_form">
                      <div class="space-y-4">
                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Domain Patterns
                          </label>
                          <textarea
                            name="form[save_large_payload_to_file_domains]"
                            rows="3"
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                            placeholder="api.google.com\n*.googleapis.com"
                          >{@form_data["save_large_payload_to_file_domains"]}</textarea>
                          <p class="text-xs text-gray-500 dark:text-gray-400 mt-1">
                            One domain pattern per line. Supports wildcards (e.g., *.example.com) and base domains (e.g., google.com matches all subdomains)
                          </p>
                        </div>

                        <%= if @error do %>
                          <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                            <p class="text-sm text-red-800 dark:text-red-200">{@error}</p>
                          </div>
                        <% end %>

                        <div class="flex justify-end space-x-3">
                          <button
                            type="button"
                            phx-click="cancel_edit"
                            class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                          >
                            Cancel
                          </button>
                          <button
                            type="submit"
                            class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                          >
                            Save
                          </button>
                        </div>
                      </div>
                    </form>
                  <% else %>
                    <dl>
                      <div>
                        <dt class="text-sm font-medium text-gray-500 dark:text-gray-400">
                          File Storage Domains
                        </dt>
                        <dd class="mt-1 text-sm">
                          <%= if @tenant.save_large_payload_to_file_domains && @tenant.save_large_payload_to_file_domains != [] do %>
                            <div class="space-y-1">
                              <%= for domain <- @tenant.save_large_payload_to_file_domains do %>
                                <div class="font-mono text-xs bg-gray-100 dark:bg-gray-700 px-2 py-1 rounded inline-block mr-2">
                                  {domain}
                                </div>
                              <% end %>
                            </div>
                          <% else %>
                            <span class="text-gray-400 dark:text-gray-500 italic">
                              None configured
                            </span>
                          <% end %>
                        </dd>
                      </div>
                    </dl>
                  <% end %>
                </div>
              </div>
            </div>
          <% end %>

          <%!-- API & Integration Tab --%>
          <%= if @active_tab == "api" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
              <div class="px-4 py-5 sm:p-6">
                <h3 class="text-lg font-medium text-gray-900 dark:text-white mb-4">
                  API Keys
                </h3>
                <p class="text-sm text-gray-500 dark:text-gray-400">
                  API keys for this organization will be displayed here when implemented.
                </p>
              </div>
            </div>
          <% end %>

          <%!-- Organization Users Tab --%>
          <%= if @active_tab == "users" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
              <div class="px-4 py-5 sm:p-6">
                <div class="flex items-center justify-between mb-4">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                    Organization Members
                  </h3>
                  <button
                    type="button"
                    phx-click="show_add_member_modal"
                    class="inline-flex items-center px-3 py-1.5 border border-transparent text-xs font-medium rounded-md text-white bg-indigo-600 hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500"
                  >
                    <.icon name="hero-plus" class="w-4 h-4 mr-1.5" /> Add Member
                  </button>
                </div>
                <%= if @members == [] do %>
                  <p class="text-gray-500 dark:text-gray-400 text-sm">
                    No members in this organization.
                  </p>
                <% else %>
                  <div class="overflow-hidden shadow ring-1 ring-black ring-opacity-5 md:rounded-lg">
                    <table class="min-w-full divide-y divide-gray-300 dark:divide-gray-700">
                      <thead class="bg-gray-50 dark:bg-gray-900">
                        <tr>
                          <th
                            scope="col"
                            class="px-6 py-3 text-left text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400"
                          >
                            User
                          </th>
                          <th
                            scope="col"
                            class="px-6 py-3 text-left text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400"
                          >
                            Role
                          </th>
                          <th
                            scope="col"
                            class="px-6 py-3 text-left text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400"
                          >
                            Joined
                          </th>
                          <th
                            scope="col"
                            class="px-6 py-3 text-right text-xs font-medium uppercase tracking-wide text-gray-500 dark:text-gray-400"
                          >
                            Actions
                          </th>
                        </tr>
                      </thead>
                      <tbody class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800">
                        <%= for membership <- @members do %>
                          <tr>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-900 dark:text-gray-100">
                              <div>
                                <div class={[
                                  "font-medium",
                                  membership.disabled &&
                                    "line-through text-gray-500 dark:text-gray-400"
                                ]}>
                                  {membership.user.email}
                                </div>
                                <div class="flex items-center gap-2">
                                  <%= if membership.user.is_super_admin do %>
                                    <span class="text-xs text-purple-600 dark:text-purple-400">
                                      Super Admin
                                    </span>
                                  <% end %>
                                  <%= if membership.disabled do %>
                                    <span class="text-xs text-red-600 dark:text-red-400 font-medium">
                                      Disabled
                                    </span>
                                  <% end %>
                                  <%= if !membership.user.confirmed_at do %>
                                    <span class="text-xs text-orange-600 dark:text-orange-400 font-medium">
                                      <.icon name="hero-exclamation-triangle" class="w-3 h-3 inline" />
                                      Unverified
                                    </span>
                                  <% end %>
                                </div>
                              </div>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-500 dark:text-gray-400">
                              <%= if @editing_member_id == membership.id do %>
                                <form phx-submit="update_member_role" class="flex items-center gap-2">
                                  <input type="hidden" name="member-id" value={membership.id} />
                                  <select
                                    name="role"
                                    class="text-sm rounded-md border-gray-300 dark:border-gray-600 dark:bg-gray-700 dark:text-gray-200"
                                    value={@editing_member_role}
                                  >
                                    <option value="tenant_admin">Administrator</option>
                                    <option value="mock_admin">Mock Admin</option>
                                    <option value="log_viewer">Log Viewer</option>
                                    <option value="proxy_user">Proxy User</option>
                                  </select>
                                  <button
                                    type="submit"
                                    class="px-2 py-1 text-xs bg-green-600 text-white rounded hover:bg-green-700"
                                  >
                                    Save
                                  </button>
                                  <button
                                    type="button"
                                    phx-click="cancel_edit_role"
                                    class="px-2 py-1 text-xs bg-gray-500 text-white rounded hover:bg-gray-600"
                                  >
                                    Cancel
                                  </button>
                                </form>
                              <% else %>
                                <span class="px-2 py-1 text-xs bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200 rounded">
                                  {format_role(membership.role)}
                                </span>
                              <% end %>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-500 dark:text-gray-400">
                              {Calendar.strftime(membership.joined_at, "%b %d, %Y")}
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-right">
                              <%= if membership.user_id != @current_user.id do %>
                                <%= if !membership.user.confirmed_at do %>
                                  <button
                                    type="button"
                                    phx-click="resend_invitation"
                                    phx-value-user-id={membership.user_id}
                                    class="text-orange-600 hover:text-orange-900 dark:text-orange-400 dark:hover:text-orange-300 mr-2"
                                    title="Resend invitation email"
                                  >
                                    <.icon name="hero-envelope" class="w-4 h-4" />
                                  </button>
                                <% end %>
                                <button
                                  type="button"
                                  phx-click="edit_member_role"
                                  phx-value-member-id={membership.id}
                                  class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 mr-2"
                                  title="Edit role"
                                >
                                  <.icon name="hero-pencil-square" class="w-4 h-4" />
                                </button>
                                <button
                                  type="button"
                                  phx-click="toggle_member_status"
                                  phx-value-member-id={membership.id}
                                  class={[
                                    "mr-2",
                                    if(membership.disabled,
                                      do:
                                        "text-green-600 hover:text-green-900 dark:text-green-400 dark:hover:text-green-300",
                                      else:
                                        "text-yellow-600 hover:text-yellow-900 dark:text-yellow-400 dark:hover:text-yellow-300"
                                    )
                                  ]}
                                  title={
                                    if membership.disabled,
                                      do: "Enable member",
                                      else: "Disable member"
                                  }
                                >
                                  <.icon
                                    name={
                                      if membership.disabled,
                                        do: "hero-check-circle",
                                        else: "hero-no-symbol"
                                    }
                                    class="w-4 h-4"
                                  />
                                </button>
                                <button
                                  type="button"
                                  phx-click="delete_member"
                                  phx-value-member-id={membership.id}
                                  onclick="return confirm('Are you sure you want to remove this member?');"
                                  class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
                                  title="Remove member"
                                >
                                  <.icon name="hero-trash" class="w-4 h-4" />
                                </button>
                              <% else %>
                                <span class="text-xs text-gray-400 dark:text-gray-500 italic">
                                  Current user
                                </span>
                              <% end %>
                            </td>
                          </tr>
                        <% end %>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>
            </div>
          <% end %>

          <%!-- Proxy Users Tab --%>
          <%= if @active_tab == "proxy" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg p-6">
              <h2 class="text-lg font-semibold mb-4 text-gray-900 dark:text-white">Proxy Users</h2>

              <%!-- Create new proxy user --%>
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

              <%!-- New proxy user credentials display --%>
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

              <%!-- Existing proxy users list --%>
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

          <%!-- API & Integration Tab --%>
          <%= if @active_tab == "api" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
              <div class="px-4 py-5 sm:p-6">
                <div class="flex items-center justify-between mb-4">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                    API Keys
                  </h3>
                  <button
                    type="button"
                    phx-click="show_add_api_key_modal"
                    class="inline-flex items-center px-3 py-1.5 border border-transparent text-xs font-medium rounded-md text-white bg-indigo-600 hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500"
                  >
                    <.icon name="hero-plus" class="w-4 h-4 mr-1.5" /> Generate API Key
                  </button>
                </div>
                <%= if @api_keys == [] do %>
                  <p class="text-gray-500 dark:text-gray-400 text-sm">
                    No API keys configured for this organization.
                  </p>
                <% else %>
                  <div class="overflow-hidden shadow ring-1 ring-black ring-opacity-5 md:rounded-lg">
                    <table class="min-w-full divide-y divide-gray-300 dark:divide-gray-700">
                      <thead class="bg-gray-50 dark:bg-gray-900">
                        <tr>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Name
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Created By
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Expires
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Status
                          </th>
                          <th class="px-6 py-3 text-right text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Actions
                          </th>
                        </tr>
                      </thead>
                      <tbody class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800">
                        <%= for api_key <- @api_keys do %>
                          <tr>
                            <td class="whitespace-nowrap px-6 py-4 text-sm">
                              <div class="font-medium text-gray-900 dark:text-gray-100">
                                {api_key.name || "Unnamed Key"}
                              </div>
                              <div class="text-gray-500 dark:text-gray-400 text-xs">
                                Created {Calendar.strftime(api_key.inserted_at, "%Y-%m-%d")}
                              </div>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-900 dark:text-gray-100">
                              <%= if api_key.user do %>
                                {api_key.user.email}
                              <% else %>
                                <span class="text-gray-500 dark:text-gray-400">Unknown</span>
                              <% end %>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-500 dark:text-gray-400">
                              {Calendar.strftime(api_key.expires_at, "%Y-%m-%d")}
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm">
                              <%= if DateTime.compare(api_key.expires_at, DateTime.utc_now()) == :gt do %>
                                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200">
                                  Valid
                                </span>
                              <% else %>
                                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-200">
                                  Expired
                                </span>
                              <% end %>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-right">
                              <button
                                type="button"
                                phx-click="delete_api_key"
                                phx-value-api-key-id={api_key.id}
                                onclick="return confirm('Are you sure you want to delete this API key?');"
                                class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
                                title="Delete"
                              >
                                <.icon name="hero-trash" class="w-4 h-4" />
                              </button>
                            </td>
                          </tr>
                        <% end %>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>
            </div>
          <% end %>

          <%!-- Certificates Tab --%>
          <%= if @active_tab == "certificates" do %>
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
              <div class="px-4 py-5 sm:p-6">
                <div class="flex justify-between items-center mb-6">
                  <h2 class="text-lg font-medium text-gray-900 dark:text-gray-100">
                    SSL Certificates
                  </h2>
                  <div class="flex space-x-3">
                    <button
                      phx-click="show_generate_cert_form"
                      class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-blue-600 hover:bg-blue-700"
                    >
                      Generate New
                    </button>
                    <button
                      phx-click="show_upload_cert_form"
                      class="inline-flex items-center px-4 py-2 border border-gray-300 text-sm font-medium rounded-md text-gray-700 bg-white hover:bg-gray-50"
                    >
                      Upload Existing
                    </button>
                  </div>
                </div>

                <%= if not @has_certificates do %>
                  <div class="text-center py-12">
                    <svg
                      class="mx-auto h-12 w-12 text-gray-400"
                      fill="none"
                      viewBox="0 0 24 24"
                      stroke="currentColor"
                    >
                      <path
                        stroke-linecap="round"
                        stroke-linejoin="round"
                        stroke-width="2"
                        d="M9 12l2 2 4-4m5.618-4.016A11.955 11.955 0 0112 2.944a11.955 11.955 0 01-8.618 3.04A12.02 12.02 0 003 9c0 5.591 3.824 10.29 9 11.622 5.176-1.332 9-6.03 9-11.622 0-1.042-.133-2.052-.382-3.016z"
                      />
                    </svg>
                    <h3 class="mt-2 text-sm font-medium text-gray-900 dark:text-gray-100">
                      No certificates
                    </h3>
                    <p class="mt-1 text-sm text-gray-500 dark:text-gray-400">
                      Get started by generating or uploading a certificate.
                    </p>
                  </div>
                <% else %>
                  <div class="overflow-hidden shadow ring-1 ring-black ring-opacity-5 md:rounded-lg">
                    <table class="min-w-full divide-y divide-gray-300 dark:divide-gray-700">
                      <thead class="bg-gray-50 dark:bg-gray-900">
                        <tr>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Name
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Type
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Valid Until
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Status
                          </th>
                          <th class="relative px-6 py-3">
                            <span class="sr-only">Actions</span>
                          </th>
                        </tr>
                      </thead>
                      <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                        <%= for cert <- @certificates do %>
                          <tr id={"cert-#{cert.id}"}>
                            <td class="px-6 py-4 whitespace-nowrap">
                              <div>
                                <div class="text-sm font-medium text-gray-900 dark:text-gray-100">
                                  {cert.name}
                                </div>
                                <%= if cert.description do %>
                                  <div class="text-sm text-gray-500 dark:text-gray-400">
                                    {cert.description}
                                  </div>
                                <% end %>
                              </div>
                            </td>
                            <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                              {String.capitalize(to_string(cert.cert_type))}
                            </td>
                            <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                              <%= if cert.valid_until do %>
                                {Calendar.strftime(cert.valid_until, "%B %d, %Y")}
                              <% else %>
                                -
                              <% end %>
                            </td>
                            <td class="px-6 py-4 whitespace-nowrap">
                              <%= if cert.active do %>
                                <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-green-100 text-green-800">
                                  Active
                                </span>
                              <% else %>
                                <span class="inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium bg-gray-100 text-gray-800">
                                  Inactive
                                </span>
                              <% end %>
                            </td>
                            <td class="px-6 py-4 whitespace-nowrap text-right text-sm font-medium">
                              <div class="flex justify-end space-x-2">
                                <button
                                  phx-click="view_cert_details"
                                  phx-value-id={cert.id}
                                  class="text-blue-600 hover:text-blue-900"
                                >
                                  Details
                                </button>
                                <%= if not cert.active do %>
                                  <button
                                    phx-click="activate_cert"
                                    phx-value-id={cert.id}
                                    class="text-green-600 hover:text-green-900"
                                  >
                                    Activate
                                  </button>
                                <% else %>
                                  <button
                                    phx-click="deactivate_cert"
                                    phx-value-id={cert.id}
                                    class="text-yellow-600 hover:text-yellow-900"
                                  >
                                    Deactivate
                                  </button>
                                <% end %>
                                <button
                                  phx-click="download_cert"
                                  phx-value-id={cert.id}
                                  class="text-gray-600 hover:text-gray-900"
                                >
                                  Download
                                </button>
                                <%= if not cert.active do %>
                                  <button
                                    phx-click="delete_cert"
                                    phx-value-id={cert.id}
                                    data-confirm="Are you sure you want to delete this certificate?"
                                    class="text-red-600 hover:text-red-900"
                                  >
                                    Delete
                                  </button>
                                <% end %>
                              </div>
                            </td>
                          </tr>
                        <% end %>
                      </tbody>
                    </table>
                  </div>
                <% end %>
              </div>
            </div>
          <% end %>

          <%!-- Data Tab --%>
          <%= if @active_tab == "data" do %>
            <div class="space-y-6">
              <%!-- Storage Section --%>
              <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
                <div class="px-4 py-5 sm:p-6">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white mb-4">
                    Storage Cleanup
                  </h3>

                  <%!-- Storage Statistics --%>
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

              <%!-- HTTP Exchanges Section --%>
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

      <%!-- Add Member Modal --%>
      <%= if @show_add_member_modal do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <h2 class="text-lg font-bold mb-4 text-gray-900 dark:text-white">Add Member</h2>

              <form phx-submit="add_member">
                <div class="space-y-4">
                  <%= if @add_member_error do %>
                    <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                      <p class="text-sm text-red-800 dark:text-red-200">{@add_member_error}</p>
                    </div>
                  <% end %>

                  <div class="rounded-md bg-blue-50 dark:bg-blue-900/20 p-3 mb-4">
                    <p class="text-sm text-blue-800 dark:text-blue-200">
                      If the user doesn't exist, they will receive an invitation email to join the organization.
                    </p>
                  </div>

                  <div>
                    <label
                      for="email"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                    >
                      Email Address
                    </label>
                    <input
                      type="email"
                      id="email"
                      name="email"
                      required
                      class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      placeholder="user@example.com"
                    />
                  </div>

                  <div>
                    <label
                      for="role"
                      class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                    >
                      Role
                    </label>
                    <select
                      id="role"
                      name="role"
                      required
                      class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                    >
                      <option value="tenant_admin">Tenant Admin</option>
                      <option value="mock_admin">Mock Admin</option>
                      <option value="log_viewer">Log Viewer</option>
                      <option value="proxy_user">Proxy User</option>
                    </select>
                  </div>

                  <div class="flex justify-end space-x-3 pt-4">
                    <button
                      type="button"
                      phx-click="hide_add_member_modal"
                      class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                    >
                      Cancel
                    </button>
                    <button
                      type="submit"
                      class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 rounded-md hover:bg-indigo-700"
                    >
                      Add/Invite Member
                    </button>
                  </div>
                </div>
              </form>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- Add API Key Modal --%>
      <%= if @show_add_api_key_modal do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <h2 class="text-lg font-bold mb-4 text-gray-900 dark:text-white">Generate API Key</h2>

              <%= if @api_key_credentials do %>
                <div class="space-y-4">
                  <div class="rounded-md bg-green-50 dark:bg-green-900/20 p-4">
                    <h3 class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                      API Key Generated Successfully!
                    </h3>
                    <p class="text-sm text-green-700 dark:text-green-300 mb-3">
                      Save this API key now. You won't be able to see it again.
                    </p>
                    <div class="bg-white dark:bg-gray-900 p-3 rounded border border-green-300 dark:border-green-700">
                      <code class="block text-sm font-mono text-gray-900 dark:text-gray-100 break-all">
                        {@api_key_credentials}
                      </code>
                    </div>
                  </div>

                  <button
                    type="button"
                    phx-click="hide_add_api_key_modal"
                    class="w-full px-4 py-2 text-sm font-medium text-white bg-indigo-600 border border-transparent rounded-md hover:bg-indigo-700"
                  >
                    Close
                  </button>
                </div>
              <% else %>
                <form phx-submit="add_api_key">
                  <div class="space-y-4">
                    <%= if @add_api_key_error do %>
                      <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                        <p class="text-sm text-red-800 dark:text-red-200">{@add_api_key_error}</p>
                      </div>
                    <% end %>

                    <div>
                      <label
                        for="api_key_name"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                      >
                        Key Name (Optional)
                      </label>
                      <input
                        type="text"
                        id="api_key_name"
                        name="name"
                        class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="e.g., Production API Key"
                      />
                    </div>

                    <div>
                      <label
                        for="expires_in_days"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                      >
                        Expires In (Days)
                      </label>
                      <select
                        id="expires_in_days"
                        name="expires_in_days"
                        required
                        class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="7">7 days</option>
                        <option value="30" selected>30 days</option>
                        <option value="90">90 days</option>
                        <option value="180">180 days</option>
                        <option value="365">1 year</option>
                      </select>
                    </div>

                    <div class="flex justify-end space-x-3 pt-4">
                      <button
                        type="button"
                        phx-click="hide_add_api_key_modal"
                        class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                      >
                        Cancel
                      </button>
                      <button
                        type="submit"
                        class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 border border-transparent rounded-md hover:bg-indigo-700"
                      >
                        Generate API Key
                      </button>
                    </div>
                  </div>
                </form>
              <% end %>
            </div>
          </div>
        </div>
      <% end %>

      <%!-- IP Address Management Modal --%>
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

            <%!-- Add new IP address --%>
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

            <%!-- Existing IP addresses --%>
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

      <%!-- Delete Exchanges Confirmation Modal --%>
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
                      Are you sure you want to delete all HTTP exchange records for {@tenant.name}?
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

      <%!-- Storage Cleanup Confirmation Modal --%>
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
                      Are you sure you want to delete all stored body files for {@tenant.name}?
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

  # Certificate helper functions
  defp load_certificates(socket, tenant) do
    query =
      TenantCertificate
      |> Ash.Query.for_read(:read)
      |> Ash.Query.filter(tenant_id: tenant.id)
      |> Ash.Query.sort(inserted_at: :desc)

    certificates =
      case Ash.read(query, authorize?: false) do
        {:ok, certs} -> certs
        _ -> []
      end

    socket
    |> assign(:certificates, certificates)
    |> assign(:has_certificates, length(certificates) > 0)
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

  defp format_cert_date(nil), do: "-"

  defp format_cert_date(date) do
    Calendar.strftime(date, "%B %d, %Y")
  end
end
