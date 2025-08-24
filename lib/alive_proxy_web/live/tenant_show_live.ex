defmodule AliveProxyWeb.TenantShowLive do
  @moduledoc """
  LiveView for displaying and editing a single tenant's details and settings.
  Uses a tabbed interface similar to the settings page.
  """

  use AliveProxyWeb, :live_view
  require Logger
  alias AliveProxy.Accounts.{Tenant, User, UserTenantMembership, ProxyUser}
  alias AliveProxy.Accounts.ApiKey
  require Ash.Query

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(%{"id" => tenant_id}, _session, socket) do
    current_user = socket.assigns.current_user

    # Check if user is a super admin
    if current_user.is_super_admin do
      case load_tenant(tenant_id) do
        {:ok, tenant} ->
          socket =
            socket
            |> assign(:page_title, "Tenant: #{tenant.name}")
            |> assign(:current_scope, current_user)
            |> assign(:current_user, current_user)
            |> assign(:tenant, tenant)
            |> assign(:active_tab, "settings")
            |> assign(:editing_section, nil)
            |> assign(:form_data, %{})
            |> assign(:error, nil)
            |> assign(:editing_member_id, nil)
            |> assign(:editing_member_role, nil)
            |> assign(:show_add_member_modal, false)
            |> assign(:add_member_form, %{"email" => "", "role" => "log_viewer"})
            |> assign(:add_member_error, nil)
            |> assign(:show_add_proxy_user_modal, false)
            |> assign(:add_proxy_user_form, %{"display_name" => "", "auth_mode" => "ip"})
            |> assign(:add_proxy_user_error, nil)
            |> assign(:proxy_user_credentials, nil)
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
            |> load_tenant_stats(tenant)
            |> load_tenant_users(tenant)
            |> load_proxy_users(tenant)
            |> load_api_keys(tenant)

          {:ok, socket}

        {:error, _} ->
          socket =
            socket
            |> put_flash(:error, "Tenant not found")
            |> redirect(to: ~p"/tenants")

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
          |> put_flash(:info, "Role updated successfully")
          |> load_tenant_users(socket.assigns.tenant)

        {:noreply, socket}

      {:error, _} ->
        socket = put_flash(socket, :error, "Failed to update role")
        {:noreply, socket}
    end
  end

  def handle_event("delete_member", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow deleting yourself
    if membership.user_id == current_user.id do
      socket = put_flash(socket, :error, "You cannot remove yourself from the organization")
      {:noreply, socket}
    else
      case UserTenantMembership.destroy(membership, actor: current_user) do
        :ok ->
          socket =
            socket
            |> put_flash(:info, "Member removed successfully")
            |> load_tenant_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to remove member")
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
                |> put_flash(:info, "Member added successfully")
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
      case resend_user_invitation(membership.user) do
        :ok ->
          socket =
            put_flash(
              socket,
              :info,
              "Invitation email has been resent to #{membership.user.email}"
            )

          {:noreply, socket}

        {:error, _reason} ->
          socket = put_flash(socket, :error, "Failed to resend invitation")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "User not found")
      {:noreply, socket}
    end
  end

  def handle_event("toggle_member_status", %{"member-id" => member_id}, socket) do
    current_user = socket.assigns.current_user

    membership = Enum.find(socket.assigns.members, &(&1.id == member_id))

    # Don't allow disabling yourself
    if membership.user_id == current_user.id do
      socket = put_flash(socket, :error, "You cannot disable yourself")
      {:noreply, socket}
    else
      new_status = !membership.disabled

      case UserTenantMembership.update(membership, %{disabled: new_status}, actor: current_user) do
        {:ok, _updated_membership} ->
          status_text = if new_status, do: "disabled", else: "enabled"

          socket =
            socket
            |> put_flash(:info, "Member #{status_text} successfully")
            |> load_tenant_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to update member status")
          {:noreply, socket}
      end
    end
  end

  # Proxy User Management Events
  def handle_event("show_add_proxy_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_proxy_user_modal, true)
      |> assign(:add_proxy_user_form, %{"display_name" => "", "auth_mode" => "ip"})
      |> assign(:add_proxy_user_error, nil)
      |> assign(:proxy_user_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("hide_add_proxy_user_modal", _params, socket) do
    socket =
      socket
      |> assign(:show_add_proxy_user_modal, false)
      |> assign(:add_proxy_user_error, nil)
      |> assign(:proxy_user_credentials, nil)

    {:noreply, socket}
  end

  def handle_event("add_proxy_user", params, socket) do
    tenant = socket.assigns.tenant
    current_user = socket.assigns.current_user

    form_params = params["add_proxy_user_form"] || params

    case ProxyUser.create(
           %{
             tenant_id: tenant.id,
             display_name: form_params["display_name"],
             auth_mode: String.to_existing_atom(form_params["auth_mode"]),
             active: true
           },
           actor: current_user
         ) do
      {:ok, proxy_user} ->
        credentials =
          if proxy_user.__metadata__[:plaintext_password] do
            %{
              username: proxy_user.username,
              password: proxy_user.__metadata__[:plaintext_password]
            }
          else
            %{username: proxy_user.username}
          end

        socket =
          socket
          |> assign(:proxy_user_credentials, credentials)
          |> assign(:add_proxy_user_error, nil)
          |> load_proxy_users(tenant)

        {:noreply, socket}

      {:error, error} ->
        socket = assign(socket, :add_proxy_user_error, format_changeset_errors(error))
        {:noreply, socket}
    end
  end

  def handle_event("toggle_proxy_user", %{"proxy-user-id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))
    current_user = socket.assigns.current_user

    if proxy_user do
      new_status = !proxy_user.active

      case ProxyUser.update(proxy_user, %{active: new_status}, actor: current_user) do
        {:ok, _} ->
          status_text = if new_status, do: "enabled", else: "disabled"

          socket =
            socket
            |> put_flash(:info, "Proxy user #{status_text} successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to update proxy user status")
          {:noreply, socket}
      end
    else
      {:noreply, socket}
    end
  end

  def handle_event("delete_proxy_user", %{"proxy-user-id" => proxy_user_id}, socket) do
    proxy_user = Enum.find(socket.assigns.proxy_users, &(&1.id == proxy_user_id))
    current_user = socket.assigns.current_user

    if proxy_user do
      case ProxyUser.destroy(proxy_user, actor: current_user) do
        :ok ->
          socket =
            socket
            |> put_flash(:info, "Proxy user deleted successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to delete proxy user")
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
            |> put_flash(:info, "Password regenerated successfully")
            |> load_proxy_users(socket.assigns.tenant)

          {:noreply, socket}

        {:error, _} ->
          socket = put_flash(socket, :error, "Failed to regenerate password")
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

  def handle_event("delete_api_key", %{"api-key-id" => api_key_id}, socket) do
    api_key = Enum.find(socket.assigns.api_keys, &(&1.id == api_key_id))
    current_user = socket.assigns.current_user
    tenant = socket.assigns.tenant

    if api_key do
      case ApiKey.destroy(api_key, actor: current_user, tenant: tenant.id) do
        :ok ->
          socket =
            socket
            |> put_flash(:info, "API key deleted successfully")
            |> load_api_keys(socket.assigns.tenant)

          {:noreply, socket}

        {:error, error} ->
          socket = put_flash(socket, :error, "Failed to delete API key: #{inspect(error)}")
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

        _ ->
          %{}
      end

    case Tenant.update(tenant, update_params, actor: current_user) do
      {:ok, updated_tenant} ->
        socket =
          socket
          |> assign(:tenant, updated_tenant)
          |> assign(:editing_section, nil)
          |> assign(:form_data, %{})
          |> assign(:error, nil)
          |> put_flash(:info, "Settings updated successfully")

        {:noreply, socket}

      {:error, changeset} ->
        error_message = format_changeset_errors(changeset)

        socket =
          socket
          |> assign(:error, error_message)

        {:noreply, socket}
    end
  end

  defp load_tenant(tenant_id) do
    Ash.get(Tenant, tenant_id, actor: :system, authorize?: false)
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

    proxy_users =
      case Ash.read(query, actor: :system, authorize?: false) do
        {:ok, results} -> results
        _ -> []
      end

    assign(socket, :proxy_users, proxy_users)
  end

  defp load_api_keys(socket, tenant) do
    Logger.info("Loading API keys for tenant: #{tenant.id}")

    query =
      AliveProxy.Accounts.ApiKey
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
    alias AliveProxy.Accounts.User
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
    strategy = AshAuthentication.Info.strategy!(AliveProxy.Accounts.User, :confirm_new_user)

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

  defp format_role(:tenant_admin), do: "Administrator"
  defp format_role(:mock_admin), do: "Mock Admin"
  defp format_role(:log_viewer), do: "Log Viewer"
  defp format_role(:proxy_user), do: "Proxy User"
  defp format_role(role), do: Phoenix.Naming.humanize(to_string(role))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-6xl mx-auto">
        <%!-- Header --%>
        <div class="mb-6">
          <div class="flex items-center justify-between">
            <div>
              <h1 class="text-3xl font-bold text-gray-900 dark:text-white">{@tenant.name}</h1>
              <p class="text-gray-600 dark:text-gray-400 mt-2">
                Created {Calendar.strftime(@tenant.inserted_at, "%B %d, %Y at %I:%M %p")}
              </p>
            </div>
            <div>
              <.link
                navigate="/tenants"
                class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
              >
                <.icon name="hero-arrow-left" class="w-4 h-4 inline mr-1" /> Back to Tenants
              </.link>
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
            <div class="bg-white dark:bg-gray-800 shadow rounded-lg">
              <div class="px-4 py-5 sm:p-6">
                <div class="flex items-center justify-between mb-4">
                  <h3 class="text-lg font-medium text-gray-900 dark:text-white">
                    Proxy Users
                  </h3>
                  <button
                    type="button"
                    phx-click="show_add_proxy_user_modal"
                    class="inline-flex items-center px-3 py-1.5 border border-transparent text-xs font-medium rounded-md text-white bg-indigo-600 hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500"
                  >
                    <.icon name="hero-plus" class="w-4 h-4 mr-1.5" /> Add Proxy User
                  </button>
                </div>
                <%= if @proxy_users == [] do %>
                  <p class="text-gray-500 dark:text-gray-400 text-sm">
                    No proxy users configured for this organization.
                  </p>
                <% else %>
                  <div class="overflow-hidden shadow ring-1 ring-black ring-opacity-5 md:rounded-lg">
                    <table class="min-w-full divide-y divide-gray-300 dark:divide-gray-700">
                      <thead class="bg-gray-50 dark:bg-gray-900">
                        <tr>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Display Name / Username
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Auth Mode
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Status
                          </th>
                          <th class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Created
                          </th>
                          <th class="px-6 py-3 text-right text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                            Actions
                          </th>
                        </tr>
                      </thead>
                      <tbody class="divide-y divide-gray-200 bg-white dark:divide-gray-800 dark:bg-gray-800">
                        <%= for proxy_user <- @proxy_users do %>
                          <tr>
                            <td class="whitespace-nowrap px-6 py-4 text-sm">
                              <div>
                                <div class="font-medium text-gray-900 dark:text-gray-100">
                                  {proxy_user.display_name}
                                </div>
                                <div class="text-gray-500 dark:text-gray-400">
                                  <code class="text-xs font-mono">{proxy_user.username}</code>
                                </div>
                              </div>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-900 dark:text-gray-100">
                              <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-800 dark:text-blue-200">
                                <%= case proxy_user.auth_mode do %>
                                  <% :basic -> %>
                                    Password
                                  <% :ip -> %>
                                    IP Address
                                  <% :both -> %>
                                    Password + IP
                                <% end %>
                              </span>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm">
                              <%= if proxy_user.active do %>
                                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-200">
                                  Active
                                </span>
                              <% else %>
                                <span class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-600 dark:text-gray-300">
                                  Inactive
                                </span>
                              <% end %>
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-gray-500 dark:text-gray-400">
                              {Calendar.strftime(proxy_user.inserted_at, "%Y-%m-%d")}
                            </td>
                            <td class="whitespace-nowrap px-6 py-4 text-sm text-right">
                              <%= if proxy_user.auth_mode != :ip do %>
                                <button
                                  type="button"
                                  phx-click="regenerate_proxy_password"
                                  phx-value-proxy-user-id={proxy_user.id}
                                  class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300 mr-2"
                                  title="Regenerate password"
                                >
                                  <.icon name="hero-key" class="w-4 h-4" />
                                </button>
                              <% end %>
                              <button
                                type="button"
                                phx-click="toggle_proxy_user"
                                phx-value-proxy-user-id={proxy_user.id}
                                class={[
                                  "mr-2",
                                  if(proxy_user.active,
                                    do:
                                      "text-yellow-600 hover:text-yellow-900 dark:text-yellow-400 dark:hover:text-yellow-300",
                                    else:
                                      "text-green-600 hover:text-green-900 dark:text-green-400 dark:hover:text-green-300"
                                  )
                                ]}
                                title={if proxy_user.active, do: "Disable", else: "Enable"}
                              >
                                <.icon
                                  name={if proxy_user.active, do: "hero-pause", else: "hero-play"}
                                  class="w-4 h-4"
                                />
                              </button>
                              <button
                                type="button"
                                phx-click="delete_proxy_user"
                                phx-value-proxy-user-id={proxy_user.id}
                                onclick="return confirm('Are you sure you want to delete this proxy user?');"
                                class="text-red-600 hover:text-red-900 dark:text-red-400 dark:text-red-300"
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

      <%!-- Add Proxy User Modal --%>
      <%= if @show_add_proxy_user_modal do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <h2 class="text-lg font-bold mb-4 text-gray-900 dark:text-white">Add Proxy User</h2>

              <%= if @proxy_user_credentials do %>
                <div class="space-y-4">
                  <div class="rounded-md bg-green-50 dark:bg-green-900/20 p-4">
                    <h3 class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                      Proxy User Created Successfully!
                    </h3>
                    <p class="text-sm text-green-700 dark:text-green-300 mb-3">
                      Save these credentials now. The password cannot be retrieved later.
                    </p>
                    <div class="space-y-2 bg-white dark:bg-gray-900 p-3 rounded border border-green-300 dark:border-green-700">
                      <div>
                        <span class="text-xs text-gray-600 dark:text-gray-400">Username:</span>
                        <code class="block text-sm font-mono text-gray-900 dark:text-gray-100">
                          {@proxy_user_credentials.username}
                        </code>
                      </div>
                      <%= if Map.has_key?(@proxy_user_credentials, :password) do %>
                        <div>
                          <span class="text-xs text-gray-600 dark:text-gray-400">Password:</span>
                          <code class="block text-sm font-mono text-gray-900 dark:text-gray-100 break-all">
                            {@proxy_user_credentials.password}
                          </code>
                        </div>
                      <% else %>
                        <div class="text-sm text-gray-600 dark:text-gray-400">
                          This proxy user uses IP-based authentication only.
                        </div>
                      <% end %>
                    </div>
                  </div>

                  <button
                    type="button"
                    phx-click="hide_add_proxy_user_modal"
                    class="w-full px-4 py-2 text-sm font-medium text-white bg-indigo-600 border border-transparent rounded-md hover:bg-indigo-700"
                  >
                    Close
                  </button>
                </div>
              <% else %>
                <form phx-submit="add_proxy_user">
                  <div class="space-y-4">
                    <%= if @add_proxy_user_error do %>
                      <div class="rounded-md bg-red-50 dark:bg-red-900/20 p-3">
                        <p class="text-sm text-red-800 dark:text-red-200">{@add_proxy_user_error}</p>
                      </div>
                    <% end %>

                    <div>
                      <label
                        for="display_name"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                      >
                        Display Name
                      </label>
                      <input
                        type="text"
                        id="display_name"
                        name="display_name"
                        required
                        class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                        placeholder="e.g., CI/CD Pipeline"
                      />
                    </div>

                    <div>
                      <label
                        for="auth_mode"
                        class="block text-sm font-medium text-gray-700 dark:text-gray-300"
                      >
                        Authentication Mode
                      </label>
                      <select
                        id="auth_mode"
                        name="auth_mode"
                        required
                        class="mt-1 block w-full px-3 py-2 border border-gray-300 rounded-md shadow-sm focus:outline-none focus:ring-indigo-500 focus:border-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="basic">Password Only</option>
                        <option value="ip">IP Address Only</option>
                        <option value="both">Password + IP Address</option>
                      </select>
                    </div>

                    <div class="flex justify-end space-x-3 pt-4">
                      <button
                        type="button"
                        phx-click="hide_add_proxy_user_modal"
                        class="px-4 py-2 text-sm font-medium text-gray-700 bg-white border border-gray-300 rounded-md hover:bg-gray-50 dark:bg-gray-800 dark:text-gray-300 dark:border-gray-600"
                      >
                        Cancel
                      </button>
                      <button
                        type="submit"
                        class="px-4 py-2 text-sm font-medium text-white bg-indigo-600 border border-transparent rounded-md hover:bg-indigo-700"
                      >
                        Create Proxy User
                      </button>
                    </div>
                  </div>
                </form>
              <% end %>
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

      <%!-- Credentials Display Modal (for regenerated proxy passwords) --%>
      <%= if @proxy_user_credentials && !@show_add_proxy_user_modal do %>
        <div class="fixed inset-0 z-50 overflow-y-auto bg-gray-500 bg-opacity-75">
          <div class="flex items-center justify-center min-h-screen p-4">
            <div class="bg-white dark:bg-gray-800 rounded-lg p-6 max-w-md w-full">
              <h2 class="text-lg font-bold mb-4 text-gray-900 dark:text-white">
                New Password Generated
              </h2>
              <div class="space-y-4">
                <div class="rounded-md bg-yellow-50 dark:bg-yellow-900/20 p-4">
                  <p class="text-sm text-yellow-800 dark:text-yellow-200 mb-3">
                    Save this password now. It cannot be retrieved later.
                  </p>
                  <div class="space-y-2 bg-white dark:bg-gray-900 p-3 rounded border border-yellow-300 dark:border-yellow-700">
                    <div>
                      <span class="text-xs text-gray-600 dark:text-gray-400">Username:</span>
                      <code class="block text-sm font-mono text-gray-900 dark:text-gray-100">
                        {@proxy_user_credentials.username}
                      </code>
                    </div>
                    <div>
                      <span class="text-xs text-gray-600 dark:text-gray-400">New Password:</span>
                      <code class="block text-sm font-mono text-gray-900 dark:text-gray-100 break-all">
                        {@proxy_user_credentials.password}
                      </code>
                    </div>
                  </div>
                </div>

                <button
                  type="button"
                  phx-click="close_credentials_modal"
                  class="w-full px-4 py-2 text-sm font-medium text-white bg-indigo-600 border border-transparent rounded-md hover:bg-indigo-700"
                >
                  Close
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
