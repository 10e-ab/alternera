defmodule AliveProxyWeb.SettingsLive do
  @moduledoc """
  Settings page for configuring data masking.
  """
  use AliveProxyWeb, :live_view
  require Logger

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    settings = get_or_create_settings()

    # Pre-populate form fields with current values from database
    form_data = %{
      "mask_headers" => Enum.join(Map.get(settings, :mask_headers, []), "\n"),
      "mask_query_params" => Enum.join(Map.get(settings, :mask_query_params, []), "\n"),
      "mask_body_patterns" => Enum.join(Map.get(settings, :mask_body_patterns, []), "\n"),
      "allow_filter_on_masked_data" => Map.get(settings, :allow_filter_on_masked_data, false),
      "auto_pause_on_expand" => Map.get(settings, :auto_pause_on_expand, false),
      "timezone" => Map.get(settings, :timezone, "UTC"),
      "ignored_hosts" => Enum.join(Map.get(settings, :ignored_hosts, []), "\n"),
      "redaction_enabled" => Map.get(settings, :redaction_enabled, false),
      "redact_headers" => Enum.join(Map.get(settings, :redact_headers, []), "\n"),
      "redact_query_params" => Enum.join(Map.get(settings, :redact_query_params, []), "\n"),
      "redact_body_patterns" => Enum.join(Map.get(settings, :redact_body_patterns, []), "\n")
    }

    # Initialize password change form data
    password_form_data = %{
      "current_password" => "",
      "password" => "",
      "password_confirmation" => ""
    }

    # Get list of common timezones
    timezone_options = get_timezone_options()

    # Load existing API keys for the current user
    current_user = socket.assigns[:current_user]
    api_keys = if current_user, do: load_user_api_keys(current_user.id), else: []

    # Load proxy credentials for the current user
    proxy_credential = if current_user, do: load_user_proxy_credential(current_user.id), else: nil

    # Load IP addresses for the current user
    proxy_ip_addresses = if current_user, do: load_user_ip_addresses(current_user.id), else: []

    # Get client's current IP from socket
    client_ip = get_client_ip(socket)

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:settings, settings)
      |> assign(:form, to_form(form_data))
      |> assign(:password_form, to_form(password_form_data))
      |> assign(:saved, false)
      |> assign(:database_reset, false)
      |> assign(:api_keys, api_keys)
      |> assign(:new_api_key, nil)
      |> assign(:show_api_keys, false)
      |> assign(:api_key_name, "")
      |> assign(:timezone_options, timezone_options)
      |> assign(:proxy_credential, proxy_credential)
      |> assign(:new_proxy_password, nil)
      |> assign(:show_proxy_password, false)
      |> assign(:proxy_ip_addresses, proxy_ip_addresses)
      |> assign(:client_ip, client_ip)
      |> assign(:new_ip_address, "")
      |> assign(:new_ip_description, "")

    {:ok, socket}
  end

  @impl true
  def handle_event("save", params, socket) do
    %{
      "mask_headers" => headers_text,
      "mask_query_params" => params_text,
      "mask_body_patterns" => body_patterns_text
    } = params

    ignored_hosts_text = Map.get(params, "ignored_hosts", "")

    # Get redaction fields
    redact_headers_text = Map.get(params, "redact_headers", "")
    redact_query_params_text = Map.get(params, "redact_query_params", "")
    redact_body_patterns_text = Map.get(params, "redact_body_patterns", "")

    # Handle checkboxes - they're either "true" or missing entirely when unchecked
    allow_filter_str = Map.get(params, "allow_filter_on_masked_data")
    auto_pause_str = Map.get(params, "auto_pause_on_expand")
    redaction_enabled_str = Map.get(params, "redaction_enabled")
    timezone = Map.get(params, "timezone", "UTC")
    # Parse newline-separated lists and clean them up
    mask_headers =
      headers_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      # Normalize to lowercase for case-insensitive matching
      |> Enum.map(&String.downcase/1)

    mask_query_params =
      params_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      # Normalize to lowercase for case-insensitive matching
      |> Enum.map(&String.downcase/1)

    mask_body_patterns =
      body_patterns_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Don't normalize patterns as they need to be exact for regex matching

    ignored_hosts =
      ignored_hosts_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Keep hosts as-is (no case normalization)

    # Parse redaction fields
    redact_headers =
      redact_headers_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      # Normalize to lowercase for case-insensitive matching
      |> Enum.map(&String.downcase/1)

    redact_query_params =
      redact_query_params_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      # Normalize to lowercase for case-insensitive matching
      |> Enum.map(&String.downcase/1)

    redact_body_patterns =
      redact_body_patterns_text
      |> String.split("\n")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    # Don't normalize patterns as they need to be exact for regex matching

    # Parse booleans from checkboxes (come as "true" or missing)
    allow_filter_on_masked_data = allow_filter_str == "true"
    auto_pause_on_expand = auto_pause_str == "true"
    redaction_enabled = redaction_enabled_str == "true"

    attrs = %{
      mask_headers: mask_headers,
      mask_query_params: mask_query_params,
      mask_body_patterns: mask_body_patterns,
      allow_filter_on_masked_data: allow_filter_on_masked_data,
      auto_pause_on_expand: auto_pause_on_expand,
      timezone: timezone,
      ignored_hosts: ignored_hosts,
      redaction_enabled: redaction_enabled,
      redact_headers: redact_headers,
      redact_query_params: redact_query_params,
      redact_body_patterns: redact_body_patterns
    }

    case save_settings(attrs) do
      {:ok, updated_settings} ->
        # Refresh the settings cache after saving
        AliveProxy.SettingsCache.refresh()

        form_data = %{
          "mask_headers" => Enum.join(Map.get(updated_settings, :mask_headers, []), "\n"),
          "mask_query_params" =>
            Enum.join(Map.get(updated_settings, :mask_query_params, []), "\n"),
          "mask_body_patterns" =>
            Enum.join(Map.get(updated_settings, :mask_body_patterns, []), "\n"),
          "allow_filter_on_masked_data" =>
            Map.get(updated_settings, :allow_filter_on_masked_data, false),
          "auto_pause_on_expand" => Map.get(updated_settings, :auto_pause_on_expand, false),
          "timezone" => Map.get(updated_settings, :timezone, "UTC"),
          "ignored_hosts" => Enum.join(Map.get(updated_settings, :ignored_hosts, []), "\n"),
          "redaction_enabled" => Map.get(updated_settings, :redaction_enabled, false),
          "redact_headers" => Enum.join(Map.get(updated_settings, :redact_headers, []), "\n"),
          "redact_query_params" =>
            Enum.join(Map.get(updated_settings, :redact_query_params, []), "\n"),
          "redact_body_patterns" =>
            Enum.join(Map.get(updated_settings, :redact_body_patterns, []), "\n")
        }

        socket =
          socket
          |> assign(:settings, updated_settings)
          |> assign(:form, to_form(form_data))
          |> assign(:saved, true)
          |> put_flash(:info, "Settings saved successfully!")

        # Clear the saved flag after 3 seconds
        Process.send_after(self(), :clear_saved_flag, 3000)

        {:noreply, socket}

      {:error, changeset} ->
        socket =
          socket
          |> assign(:form, to_form(changeset))
          |> put_flash(:error, "Failed to save settings. Please check your input.")

        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("reset", _params, socket) do
    form_data = %{
      "mask_headers" => "",
      "mask_query_params" => "",
      "mask_body_patterns" => "",
      "redact_headers" => "",
      "redact_query_params" => "",
      "redact_body_patterns" => "",
      "redaction_enabled" => false,
      "allow_filter_on_masked_data" => false,
      "auto_pause_on_expand" => false,
      "timezone" => "UTC",
      "ignored_hosts" => ""
    }

    attrs = %{
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: [],
      allow_filter_on_masked_data: false,
      auto_pause_on_expand: false,
      timezone: "UTC",
      ignored_hosts: []
    }

    case save_settings(attrs) do
      {:ok, updated_settings} ->
        # Refresh the settings cache after reset
        AliveProxy.SettingsCache.refresh()

        socket =
          socket
          |> assign(:settings, updated_settings)
          |> assign(:form, to_form(form_data))
          |> assign(:saved, true)
          |> put_flash(:info, "Settings reset successfully!")

        Process.send_after(self(), :clear_saved_flag, 3000)
        {:noreply, socket}

      {:error, _changeset} ->
        socket = put_flash(socket, :error, "Failed to reset settings.")
        {:noreply, socket}
    end
  end

  @impl true
  def handle_event("reset_database", _params, socket) do
    require Logger
    Logger.info("Database reset requested - deleting all proxy data")

    # Delete all requests and responses from the database
    delete_all_proxy_data()

    socket =
      socket
      |> assign(:database_reset, true)

    # Clear the success message after 5 seconds
    Process.send_after(self(), :clear_database_reset_flag, 5000)

    {:noreply, socket}
  end

  @impl true
  def handle_event("generate_api_key", params, socket) do
    current_user = socket.assigns.current_user
    # Get the name from either the params or the socket assigns
    name = Map.get(params, "api_key_name", socket.assigns.api_key_name)

    if current_user do
      case generate_user_api_key(current_user.id, name) do
        {:ok, _api_key, plaintext_key} ->
          # Reload API keys list
          api_keys = load_user_api_keys(current_user.id)

          socket =
            socket
            |> assign(:api_keys, api_keys)
            |> assign(:new_api_key, plaintext_key)
            |> assign(:api_key_name, "")
            |> put_flash(
              :info,
              "API key generated successfully! Save this key - it won't be shown again."
            )

          # Clear the new API key after 30 seconds
          Process.send_after(self(), :clear_new_api_key, 30000)

          {:noreply, socket}

        {:error, reason} ->
          socket = put_flash(socket, :error, "Failed to generate API key: #{inspect(reason)}")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "You must be logged in to generate API keys")
      {:noreply, socket}
    end
  end

  @impl true
  def handle_event("toggle_api_keys", _params, socket) do
    {:noreply, assign(socket, :show_api_keys, !socket.assigns.show_api_keys)}
  end

  @impl true
  def handle_event("generate_proxy_credential", _params, socket) do
    current_user = socket.assigns[:current_user]

    if current_user do
      alias AliveProxy.Accounts.ProxyCredential

      case Ash.create(ProxyCredential, %{user_id: current_user.id, active: true},
             authorize?: false
           ) do
        {:ok, credential} ->
          plaintext_password = credential.__metadata__.plaintext_password

          # Load calculations for the new credential
          credential_with_calcs =
            Ash.load!(credential, [:total_requests, :last_used_at], authorize?: false)

          # Clear auth cache for the user
          AliveProxy.Proxy.Authenticator.clear_user_cache(current_user.id)

          {:noreply,
           socket
           |> assign(:proxy_credential, credential_with_calcs)
           |> assign(:new_proxy_password, plaintext_password)
           |> assign(:show_proxy_password, true)
           |> put_flash(:info, "Proxy credentials generated successfully!")}

        {:error, _error} ->
          {:noreply, put_flash(socket, :error, "Failed to generate proxy credentials")}
      end
    else
      {:noreply, put_flash(socket, :error, "You must be logged in to generate proxy credentials")}
    end
  end

  @impl true
  def handle_event("regenerate_proxy_password", _params, socket) do
    current_user = socket.assigns[:current_user]
    credential = socket.assigns[:proxy_credential]

    if current_user && credential do
      alias AliveProxy.Accounts.ProxyCredential

      case Ash.update(credential, %{}, action: :regenerate, authorize?: false) do
        {:ok, updated_credential} ->
          plaintext_password = updated_credential.__metadata__.plaintext_password

          # Load calculations for the updated credential
          credential_with_calcs =
            Ash.load!(updated_credential, [:total_requests, :last_used_at], authorize?: false)

          # Clear auth cache for the user
          AliveProxy.Proxy.Authenticator.clear_user_cache(current_user.id)

          {:noreply,
           socket
           |> assign(:proxy_credential, credential_with_calcs)
           |> assign(:new_proxy_password, plaintext_password)
           |> assign(:show_proxy_password, true)
           |> put_flash(:info, "Proxy password regenerated successfully!")}

        {:error, _error} ->
          {:noreply, put_flash(socket, :error, "Failed to regenerate proxy password")}
      end
    else
      {:noreply, put_flash(socket, :error, "No proxy credentials to regenerate")}
    end
  end

  @impl true
  def handle_event("update_auth_mode", params, socket) do
    credential = socket.assigns[:proxy_credential]

    # Handle different param structures - now wrapped in form
    auth_mode =
      case params do
        %{"auth_form" => %{"auth_mode" => mode}} -> mode
        %{"auth_mode" => mode} -> mode
        %{"value" => mode} -> mode
        %{"_target" => ["auth_mode"], "auth_mode" => mode} -> mode
        _ -> nil
      end

    if credential && auth_mode do
      alias AliveProxy.Accounts.ProxyCredential

      # Convert string to atom safely
      auth_mode_atom =
        case auth_mode do
          "ip" -> :ip
          "basic" -> :basic
          "both" -> :both
          _ -> nil
        end

      if auth_mode_atom do
        case ProxyCredential.update(credential, %{auth_mode: auth_mode_atom}) do
          {:ok, updated_credential} ->
            # Load calculations for the updated credential
            credential_with_calcs =
              Ash.load!(updated_credential, [:total_requests, :last_used_at], authorize?: false)

            # Clear auth cache to reflect changes
            AliveProxy.Proxy.Authenticator.clear_user_cache(credential.user_id)

            {:noreply,
             socket
             |> assign(:proxy_credential, credential_with_calcs)
             |> put_flash(:info, "Authentication mode updated to #{auth_mode}")}

          {:error, error} ->
            Logger.error("Failed to update auth_mode: #{inspect(error)}")
            {:noreply, put_flash(socket, :error, "Failed to update authentication mode")}
        end
      else
        {:noreply, put_flash(socket, :error, "Invalid authentication mode")}
      end
    else
      {:noreply, put_flash(socket, :error, "No proxy credentials found")}
    end
  end

  @impl true
  def handle_event("add_ip_address", %{"ip_address" => ip, "description" => desc}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user do
      alias AliveProxy.Accounts.ProxyIpAddress

      ip_trimmed = String.trim(ip)

      if ip_trimmed != "" do
        case ProxyIpAddress.create(%{
               user_id: current_user.id,
               ip_address: ip_trimmed,
               description: desc,
               active: true
             }) do
          {:ok, _ip_address} ->
            # Refresh IP cache
            AliveProxy.Proxy.Authenticator.clear_user_cache(current_user.id)

            # Reload IP addresses
            addresses = load_user_ip_addresses(current_user.id)

            {:noreply,
             socket
             |> assign(:proxy_ip_addresses, addresses)
             |> assign(:new_ip_address, "")
             |> assign(:new_ip_description, "")
             |> put_flash(:info, "IP address #{ip_trimmed} added successfully")}

          {:error, error} ->
            message =
              case error do
                %{errors: [%{message: msg}]} ->
                  msg

                %{errors: errors} when is_list(errors) ->
                  errors |> Enum.map(& &1.message) |> Enum.join(", ")

                _ ->
                  "Failed to add IP address"
              end

            {:noreply, put_flash(socket, :error, message)}
        end
      else
        {:noreply, put_flash(socket, :error, "Please enter an IP address")}
      end
    else
      {:noreply, put_flash(socket, :error, "You must be logged in to add IP addresses")}
    end
  end

  @impl true
  def handle_event("remove_ip_address", %{"id" => ip_id}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user do
      alias AliveProxy.Accounts.ProxyIpAddress

      case Ash.get(ProxyIpAddress, ip_id, authorize?: false) do
        {:ok, ip_address} ->
          if ip_address.user_id == current_user.id do
            case Ash.destroy(ip_address, authorize?: false) do
              :ok ->
                # Refresh IP cache
                AliveProxy.Proxy.Authenticator.clear_user_cache(current_user.id)

                # Reload IP addresses
                addresses = load_user_ip_addresses(current_user.id)

                {:noreply,
                 socket
                 |> assign(:proxy_ip_addresses, addresses)
                 |> put_flash(:info, "IP address removed successfully")}

              {:error, _} ->
                {:noreply, put_flash(socket, :error, "Failed to remove IP address")}
            end
          else
            {:noreply, put_flash(socket, :error, "You can only remove your own IP addresses")}
          end

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "IP address not found")}
      end
    else
      {:noreply, put_flash(socket, :error, "You must be logged in to remove IP addresses")}
    end
  end

  @impl true
  def handle_event("toggle_ip_active", %{"id" => ip_id}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user do
      alias AliveProxy.Accounts.ProxyIpAddress

      case Ash.get(ProxyIpAddress, ip_id, authorize?: false) do
        {:ok, ip_address} ->
          if ip_address.user_id == current_user.id do
            case ProxyIpAddress.toggle_active(ip_address) do
              {:ok, _updated} ->
                # Refresh IP cache
                AliveProxy.Proxy.Authenticator.clear_user_cache(current_user.id)

                # Reload IP addresses
                addresses = load_user_ip_addresses(current_user.id)

                status = if ip_address.active, do: "deactivated", else: "activated"

                {:noreply,
                 socket
                 |> assign(:proxy_ip_addresses, addresses)
                 |> put_flash(:info, "IP address #{status}")}

              {:error, _} ->
                {:noreply, put_flash(socket, :error, "Failed to toggle IP address status")}
            end
          else
            {:noreply, put_flash(socket, :error, "You can only modify your own IP addresses")}
          end

        {:error, _} ->
          {:noreply, put_flash(socket, :error, "IP address not found")}
      end
    else
      {:noreply, put_flash(socket, :error, "You must be logged in to modify IP addresses")}
    end
  end

  @impl true
  def handle_event("toggle_proxy_password", _params, socket) do
    {:noreply, assign(socket, :show_proxy_password, !socket.assigns.show_proxy_password)}
  end

  @impl true
  def handle_event("change_password", %{"password_form" => params}, socket) do
    current_user = socket.assigns.current_user

    # Reload the user to ensure we have the hashed_password field
    case Ash.get(AliveProxy.Accounts.User, current_user.id, authorize?: false) do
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
             |> put_flash(:info, "Password changed successfully")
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

            {:noreply, put_flash(socket, :error, error_messages)}

          {:error,
           %Ash.Error.Forbidden{errors: [%AshAuthentication.Errors.AuthenticationFailed{}]}} ->
            {:noreply, put_flash(socket, :error, "Current password is incorrect")}

          {:error, error} ->
            Logger.error("Password change error: #{inspect(error)}")
            {:noreply, put_flash(socket, :error, "Failed to change password. Please try again.")}
        end

      {:error, _} ->
        {:noreply, put_flash(socket, :error, "Failed to load user data")}
    end
  end

  @impl true
  def handle_event("delete_api_key", %{"id" => key_id}, socket) do
    current_user = socket.assigns.current_user

    if current_user do
      case delete_user_api_key(key_id, current_user.id) do
        {:ok, _} ->
          api_keys = load_user_api_keys(current_user.id)

          socket =
            socket
            |> assign(:api_keys, api_keys)
            |> put_flash(:info, "API key deleted successfully")

          {:noreply, socket}

        {:error, reason} ->
          socket = put_flash(socket, :error, "Failed to delete API key: #{inspect(reason)}")
          {:noreply, socket}
      end
    else
      socket = put_flash(socket, :error, "You must be logged in to delete API keys")
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info(:clear_saved_flag, socket) do
    {:noreply, assign(socket, :saved, false)}
  end

  @impl true
  def handle_info(:clear_database_reset_flag, socket) do
    {:noreply, assign(socket, :database_reset, false)}
  end

  @impl true
  def handle_info(:clear_new_api_key, socket) do
    {:noreply, assign(socket, :new_api_key, nil)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="max-w-4xl mx-auto py-8">
        <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg">
          <div class="px-6 py-4 border-b border-gray-200 dark:border-gray-700">
            <h1 class="text-2xl font-semibold text-gray-900 dark:text-white">Settings</h1>
            <p class="mt-2 text-sm text-gray-600 dark:text-gray-400">
              Configure data masking for headers, query parameters, and request/response bodies
            </p>
          </div>

          <div class="p-6">
            <.form for={@form} phx-submit="save" class="space-y-6">
              <!-- Sensitive Headers Section -->
              <div>
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Mask Headers
                </label>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                  Enter header names (one per line) that should be masked with ********** in the UI.
                  Common examples: authorization, cookie, x-api-key, x-auth-token
                </p>
                <textarea
                  name="mask_headers"
                  rows="8"
                  placeholder="Enter one header name per line&#10;authorization&#10;cookie&#10;x-api-key&#10;x-auth-token"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm"
                ><%= @form[:mask_headers].value || "" %></textarea>
              </div>
              
    <!-- Sensitive Query Parameters Section -->
              <div>
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Mask Query Parameters
                </label>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                  Enter query parameter names (one per line) that should be masked with ********** in the UI.
                  Common examples: token, api_key, password, secret, access_token
                </p>
                <textarea
                  name="mask_query_params"
                  rows="8"
                  placeholder="Enter one parameter name per line&#10;token&#10;api_key&#10;password&#10;secret&#10;access_token"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm"
                ><%= @form[:mask_query_params].value || "" %></textarea>
              </div>
              
    <!-- Sensitive Body Patterns Section -->
              <div>
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Mask Body Patterns (Regex)
                </label>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                  Enter regex patterns (one per line) to mask data in request/response bodies.
                  Examples:
                  <code class="bg-gray-100 dark:bg-gray-800 px-1 rounded text-xs">
                    client_secret=[^&\s]+
                  </code>
                  for OAuth,
                  <code class="bg-gray-100 dark:bg-gray-800 px-1 rounded text-xs">
                    "password":\s*"[^"]*"
                  </code>
                  for JSON
                </p>
                <textarea
                  name="mask_body_patterns"
                  rows="8"
                  placeholder="Enter one regex pattern per line&#10;client_secret=[^&\s]+&#10;password=[^&\s]+&#10;&quot;password&quot;:\s*&quot;[^&quot;]*&quot;&#10;&quot;token&quot;:\s*&quot;[^&quot;]*&quot;"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm"
                ><%= @form[:mask_body_patterns].value || "" %></textarea>
              </div>
              
    <!-- Data Redaction Section -->
              <div class="border-t border-gray-200 dark:border-gray-700 pt-6">
                <h3 class="text-lg font-semibold text-gray-900 dark:text-white mb-3">
                  Data Redaction (Permanent Removal)
                </h3>
                <div class="bg-yellow-50 dark:bg-yellow-900/20 border border-yellow-200 dark:border-yellow-800 rounded-lg p-4 mb-4">
                  <div class="flex">
                    <.icon
                      name="hero-exclamation-triangle"
                      class="w-5 h-5 text-yellow-600 dark:text-yellow-400 mr-2 flex-shrink-0 mt-0.5"
                    />
                    <div class="text-sm text-yellow-800 dark:text-yellow-200">
                      <p class="font-semibold mb-1">Important: Redaction vs Masking</p>
                      <ul class="list-disc list-inside space-y-1">
                        <li>
                          <strong>Masking</strong>
                          (above): Hides sensitive data with ********** in the UI only. Original data is stored in database.
                        </li>
                        <li>
                          <strong>Redaction</strong>
                          (below): Permanently replaces sensitive data with [REDACTED] before storage. Original data is never saved.
                        </li>
                      </ul>
                      <p class="mt-2 font-medium">⚠️ Redaction is irreversible. Use with caution.</p>
                    </div>
                  </div>
                </div>
                
    <!-- Enable Redaction Checkbox -->
                <div class="mb-4">
                  <div class="flex items-start">
                    <div class="flex items-center h-5">
                      <input
                        type="checkbox"
                        name="redaction_enabled"
                        value="true"
                        checked={@form[:redaction_enabled].value}
                        class="w-4 h-4 text-red-600 bg-gray-100 border-gray-300 rounded focus:ring-red-500 dark:focus:ring-red-600 dark:ring-offset-gray-800 focus:ring-2 dark:bg-gray-700 dark:border-gray-600"
                      />
                    </div>
                    <div class="ml-3 text-sm">
                      <label class="font-medium text-gray-700 dark:text-gray-300">
                        Enable permanent data redaction
                      </label>
                      <p class="text-gray-500 dark:text-gray-400">
                        When enabled, sensitive data will be permanently replaced with [REDACTED] before being stored in the database.
                      </p>
                    </div>
                  </div>
                </div>
                
    <!-- Redact Headers -->
                <div class="mt-4">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                    Redact Headers (Permanent)
                  </label>
                  <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                    Enter header names (one per line) that should be permanently redacted before storage.
                    The values will be replaced with [REDACTED] and cannot be recovered.
                  </p>
                  <textarea
                    name="redact_headers"
                    rows="6"
                    placeholder="Enter one header name per line&#10;authorization&#10;x-api-secret&#10;x-private-key"
                    class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 focus:border-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white font-mono text-sm"
                  ><%= @form[:redact_headers].value || "" %></textarea>
                </div>
                
    <!-- Redact Query Parameters -->
                <div class="mt-4">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                    Redact Query Parameters (Permanent)
                  </label>
                  <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                    Enter query parameter names (one per line) that should be permanently redacted before storage.
                    The values will be replaced with [REDACTED] and cannot be recovered.
                  </p>
                  <textarea
                    name="redact_query_params"
                    rows="6"
                    placeholder="Enter one parameter name per line&#10;secret_token&#10;private_key&#10;client_secret"
                    class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 focus:border-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white font-mono text-sm"
                  ><%= @form[:redact_query_params].value || "" %></textarea>
                </div>
                
    <!-- Redact Body Patterns -->
                <div class="mt-4">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                    Redact Body Patterns (Permanent)
                  </label>
                  <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                    Enter regex patterns (one per line) to permanently redact sensitive data from request/response bodies.
                    Matched content will be replaced with [REDACTED] and cannot be recovered.
                  </p>
                  <textarea
                    name="redact_body_patterns"
                    rows="6"
                    placeholder="Enter one regex pattern per line&#10;client_secret=[^&\s]+&#10;&quot;private_key&quot;:\s*&quot;[^&quot;]*&quot;"
                    class="w-full px-3 py-2 border border-red-300 rounded-md focus:outline-none focus:ring-2 focus:ring-red-500 focus:border-red-500 dark:bg-gray-700 dark:border-red-600 dark:text-white font-mono text-sm"
                  ><%= @form[:redact_body_patterns].value || "" %></textarea>
                </div>
              </div>
              
    <!-- Ignored Hosts Section -->
              <div>
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Ignored Hosts (Passthrough)
                </label>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                  Enter hostnames (one per line) that should be passed through without SSL interception or recording.
                  Traffic to these hosts will not be decrypted, modified, or saved to the database.
                  Entering a domain (e.g., google.com) automatically includes all subdomains (www.google.com, mail.google.com, etc.).
                  Wildcards: *.example.com matches only subdomains, NOT example.com itself.
                </p>
                <textarea
                  name="ignored_hosts"
                  rows="8"
                  placeholder="Enter one hostname per line&#10;api.internal.com&#10;secure.example.com&#10;*.trusted-domain.com"
                  class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white font-mono text-sm"
                ><%= @form[:ignored_hosts].value || "" %></textarea>
              </div>
              
    <!-- Filter on Masked Data Setting -->
              <div class="border-t border-gray-200 dark:border-gray-700 pt-6">
                <div class="flex items-start">
                  <div class="flex items-center h-5">
                    <input
                      type="checkbox"
                      name="allow_filter_on_masked_data"
                      value="true"
                      checked={@form[:allow_filter_on_masked_data].value}
                      class="w-4 h-4 text-blue-600 bg-gray-100 border-gray-300 rounded focus:ring-blue-500 dark:focus:ring-blue-600 dark:ring-offset-gray-800 focus:ring-2 dark:bg-gray-700 dark:border-gray-600"
                    />
                  </div>
                  <div class="ml-3 text-sm">
                    <label class="font-medium text-gray-700 dark:text-gray-300">
                      Allow filtering on masked data
                    </label>
                    <p class="text-gray-500 dark:text-gray-400">
                      When enabled, allows searching/filtering using the original values of masked headers and query parameters.
                      When disabled (recommended), searching on masked fields will use the masked values (***********) instead, preventing exposure of sensitive data through search.
                    </p>
                  </div>
                </div>
              </div>
              
    <!-- Auto-pause Setting -->
              <div class="border-t border-gray-200 dark:border-gray-700 pt-6">
                <div class="flex items-start">
                  <div class="flex items-center h-5">
                    <input
                      type="checkbox"
                      name="auto_pause_on_expand"
                      value="true"
                      checked={@form[:auto_pause_on_expand].value}
                      class="w-4 h-4 text-blue-600 bg-gray-100 border-gray-300 rounded focus:ring-blue-500 dark:focus:ring-blue-600 dark:ring-offset-gray-800 focus:ring-2 dark:bg-gray-700 dark:border-gray-600"
                    />
                  </div>
                  <div class="ml-3 text-sm">
                    <label class="font-medium text-gray-700 dark:text-gray-300">
                      Auto-pause updates when viewing row details
                    </label>
                    <p class="text-gray-500 dark:text-gray-400">
                      When enabled, the monitor will automatically pause updates when you expand rows to view details, and resume when all rows are collapsed. This prevents data from shifting while you're reading.
                    </p>
                    <p class="text-amber-600 dark:text-amber-400 text-xs mt-1">
                      Note: This feature may not work well under high load conditions, especially with higher row limits. Consider reducing the row limit or manually pausing if experiencing issues.
                    </p>
                  </div>
                </div>
              </div>
              
    <!-- Timezone Setting -->
              <div class="border-t border-gray-200 dark:border-gray-700 pt-6">
                <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                  Display Timezone
                </label>
                <p class="text-sm text-gray-500 dark:text-gray-400 mb-3">
                  Select the timezone for displaying timestamps in the monitoring view
                </p>
                <select
                  name="timezone"
                  class="w-full max-w-md px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                >
                  <%= for {value, label} <- @timezone_options do %>
                    <option value={value} selected={@form[:timezone].value == value}>
                      {label}
                    </option>
                  <% end %>
                </select>
              </div>
              
    <!-- Action Buttons -->
              <div class="flex space-x-4">
                <.button
                  type="submit"
                  class={
                    if @saved,
                      do: "bg-green-600 hover:bg-green-700",
                      else: "bg-blue-600 hover:bg-blue-700"
                  }
                >
                  <%= if @saved do %>
                    <.icon name="hero-check" class="w-4 h-4 mr-2" /> Saved
                  <% else %>
                    Save Settings
                  <% end %>
                </.button>

                <.button
                  type="button"
                  phx-click="reset"
                  class="bg-gray-600 hover:bg-gray-700"
                  data-confirm="Are you sure you want to reset all settings to empty?"
                >
                  Reset All Settings
                </.button>
              </div>
            </.form>
            
    <!-- MCP API Keys Section -->
            <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
              <div class="bg-blue-50 dark:bg-blue-900/20 border border-blue-200 dark:border-blue-800 rounded-lg p-6">
                <h3 class="text-lg font-semibold text-blue-800 dark:text-blue-200 mb-3">
                  Your MCP API Keys
                </h3>
                <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                  Manage your personal API keys for accessing the MCP (Model Context Protocol) endpoint. Each key is tied to your account and allows programmatic access to proxy data.
                </p>
                
    <!-- New API Key Display -->
                <%= if @new_api_key do %>
                  <div class="mb-4 p-4 bg-green-100 dark:bg-green-900/30 border border-green-200 dark:border-green-800 rounded-lg">
                    <div class="flex items-start">
                      <.icon
                        name="hero-key"
                        class="w-5 h-5 text-green-600 dark:text-green-400 mr-2 mt-1"
                      />
                      <div class="flex-1">
                        <p class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                          New API Key Generated! Save this key now - it won't be shown again.
                        </p>
                        <div class="bg-white dark:bg-gray-800 p-3 rounded border border-green-300 dark:border-green-700">
                          <div class="flex items-center justify-between">
                            <code class="text-xs font-mono text-gray-900 dark:text-gray-100 break-all select-all flex-1">
                              {@new_api_key}
                            </code>
                            <button
                              type="button"
                              id="copy-new-api-key"
                              phx-hook="Clipboard"
                              data-clipboard-text={@new_api_key}
                              class="ml-3 px-3 py-1 bg-blue-600 hover:bg-blue-700 text-white text-xs rounded flex items-center"
                            >
                              <.icon name="hero-clipboard-document" class="w-4 h-4 mr-1" /> Copy
                            </button>
                          </div>
                        </div>
                        <p class="text-xs text-gray-600 dark:text-gray-400 mt-2">
                          Use this key with:
                          <code class="bg-gray-100 dark:bg-gray-700 px-1 rounded">
                            Authorization: Bearer YOUR_KEY
                          </code>
                        </p>
                      </div>
                    </div>
                  </div>
                <% end %>

                <div class="space-y-4">
                  <form phx-submit="generate_api_key" class="flex items-end space-x-4">
                    <div class="flex-1 max-w-sm">
                      <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                        Key Name (Optional)
                      </label>
                      <input
                        type="text"
                        name="api_key_name"
                        value={@api_key_name}
                        placeholder="e.g., Production Server, CI/CD Pipeline"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 focus:border-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white text-sm"
                      />
                    </div>
                    <.button
                      type="submit"
                      class="bg-blue-600 hover:bg-blue-700"
                    >
                      <.icon name="hero-plus" class="w-4 h-4 mr-2" /> Generate New API Key
                    </.button>
                  </form>

                  <%= if length(@api_keys) > 0 do %>
                    <div>
                      <.button
                        type="button"
                        phx-click="toggle_api_keys"
                        class="bg-gray-600 hover:bg-gray-700"
                      >
                        <%= if @show_api_keys do %>
                          <.icon name="hero-eye-slash" class="w-4 h-4 mr-2" /> Hide Keys
                        <% else %>
                          <.icon name="hero-eye" class="w-4 h-4 mr-2" />
                          Show Keys ({length(@api_keys)})
                        <% end %>
                      </.button>
                    </div>
                  <% end %>
                  
    <!-- Existing API Keys List -->
                  <%= if @show_api_keys and length(@api_keys) > 0 do %>
                    <div class="border border-gray-200 dark:border-gray-700 rounded-lg overflow-hidden">
                      <table class="min-w-full divide-y divide-gray-200 dark:divide-gray-700">
                        <thead class="bg-gray-50 dark:bg-gray-800">
                          <tr>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Name
                            </th>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Key ID
                            </th>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Created
                            </th>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Expires
                            </th>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Status
                            </th>
                            <th class="px-4 py-2 text-left text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider">
                              Actions
                            </th>
                          </tr>
                        </thead>
                        <tbody class="bg-white dark:bg-gray-900 divide-y divide-gray-200 dark:divide-gray-700">
                          <%= for key <- @api_keys do %>
                            <tr>
                              <td class="px-4 py-2 text-sm text-gray-900 dark:text-gray-100">
                                <%= if key.name && String.trim(key.name) != "" do %>
                                  <span class="font-medium">{key.name}</span>
                                <% else %>
                                  <span class="text-gray-400 italic">Unnamed</span>
                                <% end %>
                              </td>
                              <td class="px-4 py-2 text-sm font-mono text-gray-900 dark:text-gray-100">
                                <div class="flex items-center">
                                  <span>{String.slice(to_string(key.id), 0..7)}...</span>
                                  <button
                                    type="button"
                                    id={"copy-key-#{key.id}"}
                                    phx-hook="Clipboard"
                                    data-clipboard-text={to_string(key.id)}
                                    class="ml-2 p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-300"
                                    title="Copy full key ID"
                                  >
                                    <.icon name="hero-clipboard-document" class="w-4 h-4" />
                                  </button>
                                </div>
                              </td>
                              <td class="px-4 py-2 text-sm text-gray-600 dark:text-gray-400">
                                {format_datetime(key.inserted_at)}
                              </td>
                              <td class="px-4 py-2 text-sm text-gray-600 dark:text-gray-400">
                                {format_datetime(key.expires_at)}
                              </td>
                              <td class="px-4 py-2 text-sm">
                                <%= if key.valid do %>
                                  <span class="px-2 py-1 text-xs font-medium rounded-full bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200">
                                    Valid
                                  </span>
                                <% else %>
                                  <span class="px-2 py-1 text-xs font-medium rounded-full bg-red-100 text-red-800 dark:bg-red-900 dark:text-red-200">
                                    Expired
                                  </span>
                                <% end %>
                              </td>
                              <td class="px-4 py-2 text-sm">
                                <.button
                                  type="button"
                                  phx-click="delete_api_key"
                                  phx-value-id={key.id}
                                  class="bg-red-600 hover:bg-red-700 text-xs py-1 px-2"
                                  data-confirm="Are you sure you want to delete this API key?"
                                >
                                  <.icon name="hero-trash" class="w-3 h-3" />
                                </.button>
                              </td>
                            </tr>
                          <% end %>
                        </tbody>
                      </table>
                    </div>
                  <% end %>

                  <div class="text-xs text-gray-500 dark:text-gray-400 space-y-1">
                    <p>
                      • API keys are used for the MCP endpoint at
                      <code class="bg-gray-100 dark:bg-gray-700 px-1 rounded">/mcp</code>
                    </p>
                    <p>• Keys expire after 1 year by default</p>
                    <p>• Use the generated key with Bearer authentication</p>
                  </div>
                </div>
              </div>
            </div>
            
    <!-- Account Security Section -->
            <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
              <div class="bg-gray-50 dark:bg-gray-900/20 border border-gray-200 dark:border-gray-800 rounded-lg p-6">
                <h3 class="text-lg font-semibold text-gray-800 dark:text-gray-200 mb-3">
                  Account Security
                </h3>
                <p class="text-sm text-gray-600 dark:text-gray-400 mb-6">
                  Change your account password
                </p>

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
            </div>
            
    <!-- SSL Certificate Section -->
            <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
              <div class="bg-green-50 dark:bg-green-900/20 border border-green-200 dark:border-green-800 rounded-lg p-6">
                <h3 class="text-lg font-semibold text-green-800 dark:text-green-200 mb-3">
                  SSL Certificate
                </h3>
                <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                  Download and install the AliveProxy CA certificate to avoid SSL warnings in your browser when using the proxy.
                </p>

                <div class="space-y-4">
                  <div>
                    <a
                      href="/download-certificate"
                      download
                      class="inline-flex items-center px-4 py-2 bg-green-600 hover:bg-green-700 text-white rounded-md text-sm font-medium"
                    >
                      <.icon name="hero-arrow-down-tray" class="w-4 h-4 mr-2" />
                      Download CA Certificate
                    </a>
                  </div>

                  <div class="text-xs text-gray-500 dark:text-gray-400 space-y-2">
                    <p class="font-semibold">Installation Instructions:</p>
                    <p>
                      <strong>macOS:</strong>
                      Double-click the downloaded certificate, add to Keychain, then trust it in Keychain Access
                    </p>
                    <p>
                      <strong>Windows:</strong>
                      Double-click the certificate and follow the Certificate Import Wizard
                    </p>
                    <p>
                      <strong>Firefox:</strong>
                      Settings → Privacy & Security → Certificates → View Certificates → Import
                    </p>
                    <p>
                      <strong>Chrome/Edge:</strong>
                      Uses system certificate store (follow OS instructions above)
                    </p>
                  </div>
                </div>
              </div>
            </div>
            
    <!-- Proxy Credentials Section -->
            <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
              <div class="bg-purple-50 dark:bg-purple-900/20 border border-purple-200 dark:border-purple-800 rounded-lg p-6">
                <h3 class="text-lg font-semibold text-purple-800 dark:text-purple-200 mb-3">
                  Proxy Authentication Credentials
                </h3>
                <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                  These credentials are used to authenticate with the HTTP proxy (port 8080). Configure your browser or application to use these credentials with the proxy.
                </p>

                <%= if @proxy_credential do %>
                  <!-- Existing Credentials -->
                  <div class="bg-white dark:bg-gray-800 rounded-lg p-4 border border-gray-200 dark:border-gray-700">
                    <div class="space-y-3">
                      <div>
                        <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                          Username
                        </label>
                        <div class="flex items-center">
                          <code class="flex-1 px-3 py-2 bg-gray-100 dark:bg-gray-700 rounded text-sm font-mono">
                            {@proxy_credential.username}
                          </code>
                        </div>
                      </div>

                      <div>
                        <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                          Password
                        </label>
                        <%= if @new_proxy_password do %>
                          <!-- Show new password -->
                          <div class="bg-green-50 dark:bg-green-900/30 border border-green-200 dark:border-green-800 rounded-lg p-3">
                            <p class="text-sm font-medium text-green-800 dark:text-green-200 mb-2">
                              New password generated! Save it now - it won't be shown again.
                            </p>
                            <code class="block px-3 py-2 bg-white dark:bg-gray-800 rounded text-sm font-mono border border-green-300 dark:border-green-700">
                              {@new_proxy_password}
                            </code>
                          </div>
                        <% else %>
                          <div class="flex items-center gap-2">
                            <input
                              type={if @show_proxy_password, do: "text", else: "password"}
                              value="••••••••••••••••"
                              readonly
                              class="flex-1 px-3 py-2 bg-gray-100 dark:bg-gray-700 rounded text-sm font-mono"
                            />
                            <button
                              type="button"
                              phx-click="regenerate_proxy_password"
                              class="px-4 py-2 bg-yellow-600 hover:bg-yellow-700 text-white rounded-md text-sm font-medium"
                            >
                              <.icon name="hero-arrow-path" class="w-4 h-4 mr-1 inline" />
                              Regenerate Password
                            </button>
                          </div>
                        <% end %>
                      </div>
                      
    <!-- Usage Statistics -->
                      <div class="mt-4 pt-4 border-t border-gray-200 dark:border-gray-700">
                        <h4 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                          Usage Statistics
                        </h4>
                        <div class="grid grid-cols-2 gap-4 text-sm">
                          <div>
                            <span class="text-gray-500 dark:text-gray-400">Total Requests:</span>
                            <span class="ml-2 font-medium text-gray-900 dark:text-white">
                              {@proxy_credential.total_requests || 0}
                            </span>
                          </div>
                          <div>
                            <span class="text-gray-500 dark:text-gray-400">Last Used:</span>
                            <span class="ml-2 font-medium text-gray-900 dark:text-white">
                              <%= if @proxy_credential.last_used_at do %>
                                {format_datetime(@proxy_credential.last_used_at)}
                              <% else %>
                                Never
                              <% end %>
                            </span>
                          </div>
                        </div>
                      </div>
                    </div>
                  </div>
                  
    <!-- Proxy Configuration Help -->
                  <div class="mt-4 p-3 bg-blue-50 dark:bg-blue-900/20 rounded-lg">
                    <p class="text-xs font-medium text-blue-800 dark:text-blue-200 mb-1">
                      Configure your proxy:
                    </p>
                    <code class="text-xs text-gray-700 dark:text-gray-300">
                      HTTP Proxy: localhost:8080 | Username: {@proxy_credential.username}
                    </code>
                  </div>
                <% else %>
                  <!-- No Credentials -->
                  <div class="bg-white dark:bg-gray-800 rounded-lg p-4 border border-gray-200 dark:border-gray-700">
                    <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                      You don't have proxy credentials yet. Generate them to start using the authenticated proxy.
                    </p>
                    <button
                      type="button"
                      phx-click="generate_proxy_credential"
                      class="px-4 py-2 bg-purple-600 hover:bg-purple-700 text-white rounded-md text-sm font-medium"
                    >
                      <.icon name="hero-key" class="w-4 h-4 mr-1 inline" /> Generate Proxy Credentials
                    </button>
                  </div>
                <% end %>
              </div>
            </div>
            
    <!-- IP Address Authentication Section -->
            <%= if @proxy_credential do %>
              <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
                <div class="bg-indigo-50 dark:bg-indigo-900/20 border border-indigo-200 dark:border-indigo-800 rounded-lg p-6">
                  <h3 class="text-lg font-semibold text-indigo-800 dark:text-indigo-200 mb-3">
                    Authentication Settings
                  </h3>
                  
    <!-- Authentication Mode Selector -->
                  <div class="mb-6">
                    <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
                      Authentication Mode
                    </label>
                    <.form for={%{}} as={:auth_form} phx-change="update_auth_mode">
                      <select
                        name="auth_form[auth_mode]"
                        class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                      >
                        <option value="ip" selected={@proxy_credential.auth_mode == :ip}>
                          IP Address Only
                        </option>
                        <option value="basic" selected={@proxy_credential.auth_mode == :basic}>
                          Password Only
                        </option>
                        <option value="both" selected={@proxy_credential.auth_mode == :both}>
                          Both IP and Password
                        </option>
                      </select>
                    </.form>
                    <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                      <%= case @proxy_credential.auth_mode do %>
                        <% :ip -> %>
                          Only IP addresses in your list can access the proxy (no password required)
                        <% :basic -> %>
                          Only password authentication is required (any IP can connect)
                        <% :both -> %>
                          Either IP address OR password is accepted for authentication
                      <% end %>
                    </p>
                  </div>
                  
    <!-- IP Address Management -->
                  <div class="mt-6">
                    <h4 class="text-md font-semibold text-gray-900 dark:text-white mb-3">
                      Authorized IP Addresses ({length(@proxy_ip_addresses)}/10)
                    </h4>

                    <%= if @client_ip do %>
                      <div class="mb-4 p-3 bg-blue-50 dark:bg-blue-900/20 rounded-lg">
                        <p class="text-sm text-blue-800 dark:text-blue-200">
                          Your current IP: <span class="font-mono font-semibold">{@client_ip}</span>
                        </p>
                      </div>
                    <% end %>
                    
    <!-- Add IP Form -->
                    <div class="mb-4 p-4 bg-white dark:bg-gray-800 rounded-lg border border-gray-200 dark:border-gray-700">
                      <form phx-submit="add_ip_address" class="space-y-3">
                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            IP Address
                          </label>
                          <input
                            type="text"
                            name="ip_address"
                            value={@new_ip_address}
                            placeholder="192.168.1.1 or 10.0.0.1"
                            required
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                          <p class="mt-1 text-xs text-gray-500 dark:text-gray-400">
                            Enter the IP address you want to authorize for proxy access
                          </p>
                        </div>

                        <div>
                          <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1">
                            Description (optional)
                          </label>
                          <input
                            type="text"
                            name="description"
                            value={@new_ip_description}
                            placeholder="Home office, VPN, etc."
                            class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-indigo-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                          />
                        </div>

                        <button
                          type="submit"
                          disabled={length(@proxy_ip_addresses) >= 10}
                          class="px-4 py-2 bg-indigo-600 hover:bg-indigo-700 disabled:bg-gray-400 disabled:cursor-not-allowed text-white rounded-md text-sm font-medium"
                        >
                          <.icon name="hero-plus" class="w-4 h-4 mr-1 inline" /> Add IP Address
                        </button>
                      </form>
                    </div>
                    
    <!-- IP Address List -->
                    <%= if @proxy_ip_addresses != [] do %>
                      <div class="space-y-2">
                        <%= for ip <- @proxy_ip_addresses do %>
                          <div class="flex items-center justify-between p-3 bg-white dark:bg-gray-800 rounded-lg border border-gray-200 dark:border-gray-700">
                            <div class="flex-1">
                              <div class="flex items-center space-x-3">
                                <span class="font-mono text-sm font-medium text-gray-900 dark:text-white">
                                  {ip.ip_address}
                                </span>
                                <%= if ip.active do %>
                                  <span class="px-2 py-1 text-xs font-medium text-green-700 bg-green-100 dark:text-green-200 dark:bg-green-900/30 rounded">
                                    Active
                                  </span>
                                <% else %>
                                  <span class="px-2 py-1 text-xs font-medium text-gray-700 bg-gray-100 dark:text-gray-300 dark:bg-gray-700 rounded">
                                    Inactive
                                  </span>
                                <% end %>
                              </div>
                              <%= if ip.description && ip.description != "" do %>
                                <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                                  {ip.description}
                                </p>
                              <% end %>
                              
    <!-- Statistics -->
                              <div class="mt-2 flex items-center space-x-4 text-xs text-gray-500 dark:text-gray-400">
                                <span class="flex items-center">
                                  <.icon name="hero-server" class="w-3 h-3 mr-1" />
                                  {ip.total_requests || 0} requests
                                </span>
                                <%= if ip.last_used_at do %>
                                  <span class="flex items-center">
                                    <.icon name="hero-clock" class="w-3 h-3 mr-1" />
                                    Last used: {format_date(ip.last_used_at)}
                                  </span>
                                <% else %>
                                  <span class="flex items-center">
                                    <.icon name="hero-clock" class="w-3 h-3 mr-1" /> Never used
                                  </span>
                                <% end %>
                              </div>
                            </div>

                            <div class="flex items-center space-x-2 ml-4">
                              <button
                                type="button"
                                phx-click="toggle_ip_active"
                                phx-value-id={ip.id}
                                class="p-1.5 text-gray-600 hover:text-indigo-600 dark:text-gray-400 dark:hover:text-indigo-400"
                                title={if ip.active, do: "Deactivate", else: "Activate"}
                              >
                                <%= if ip.active do %>
                                  <.icon name="hero-pause-circle" class="w-5 h-5" />
                                <% else %>
                                  <.icon name="hero-play-circle" class="w-5 h-5" />
                                <% end %>
                              </button>

                              <button
                                type="button"
                                phx-click="remove_ip_address"
                                phx-value-id={ip.id}
                                data-confirm="Are you sure you want to remove this IP address?"
                                class="p-1.5 text-gray-600 hover:text-red-600 dark:text-gray-400 dark:hover:text-red-400"
                                title="Remove"
                              >
                                <.icon name="hero-trash" class="w-5 h-5" />
                              </button>
                            </div>
                          </div>
                        <% end %>
                      </div>
                    <% else %>
                      <p class="text-sm text-gray-500 dark:text-gray-400 italic">
                        No IP addresses configured. Add your current IP to get started.
                      </p>
                    <% end %>
                  </div>
                </div>
              </div>
            <% end %>
            
    <!-- Database Reset Section -->
            <div class="mt-8 pt-8 border-t border-gray-200 dark:border-gray-700">
              <div class="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded-lg p-6">
                <h3 class="text-lg font-semibold text-red-800 dark:text-red-200 mb-3">
                  Danger Zone
                </h3>
                <div class="space-y-4">
                  <div>
                    <h4 class="font-medium text-gray-900 dark:text-white mb-2">
                      Reset Database
                    </h4>
                    <p class="text-sm text-gray-600 dark:text-gray-400 mb-4">
                      This will permanently delete all proxy requests and responses from the database.
                      This action cannot be undone.
                    </p>

                    <%= if @database_reset do %>
                      <div class="mb-4 p-4 bg-green-100 dark:bg-green-900/30 border border-green-200 dark:border-green-800 rounded-lg">
                        <div class="flex items-center">
                          <.icon
                            name="hero-check-circle"
                            class="w-5 h-5 text-green-600 dark:text-green-400 mr-2"
                          />
                          <p class="text-sm font-medium text-green-800 dark:text-green-200">
                            Database successfully reset! All proxy data has been deleted.
                          </p>
                        </div>
                      </div>
                    <% end %>

                    <.button
                      type="button"
                      phx-click="reset_database"
                      class={
                        if @database_reset,
                          do: "bg-green-600 hover:bg-green-700",
                          else: "bg-red-600 hover:bg-red-700"
                      }
                      data-confirm="WARNING: This will permanently delete ALL proxy data from the database. This action cannot be undone. Are you sure you want to proceed?"
                    >
                      <%= if @database_reset do %>
                        <.icon name="hero-check" class="w-4 h-4 mr-2" /> Database Reset Complete!
                      <% else %>
                        <.icon name="hero-exclamation-triangle" class="w-4 h-4 mr-2" /> Reset Database
                      <% end %>
                    </.button>
                  </div>
                </div>
              </div>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp get_or_create_settings do
    # Default values for all fields
    defaults = %{
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: [],
      allow_filter_on_masked_data: false,
      auto_pause_on_expand: false,
      timezone: "UTC",
      ignored_hosts: [],
      redaction_enabled: false,
      redact_headers: [],
      redact_query_params: [],
      redact_body_patterns: [],
      id: nil
    }

    case AliveProxy.Proxy.Settings.read() do
      {:ok, [settings]} ->
        # Convert to map and merge with defaults to ensure all fields exist
        settings_map = settings_to_map(settings)
        Map.merge(defaults, settings_map)

      {:ok, [settings | _rest]} ->
        # If multiple settings exist, use the first one (oldest)
        settings_map = settings_to_map(settings)
        Map.merge(defaults, settings_map)

      {:ok, []} ->
        # Return defaults
        defaults

      {:error, _} ->
        # Return defaults on error
        defaults
    end
  end

  defp settings_to_map(settings) when is_struct(settings) do
    Map.from_struct(settings)
  end

  defp settings_to_map(settings) when is_map(settings) do
    settings
  end

  defp settings_to_map(_), do: %{}

  defp save_settings(attrs) do
    case AliveProxy.Proxy.Settings.read() do
      {:ok, []} ->
        # No settings exist, create new ones
        AliveProxy.Proxy.Settings.create(attrs)

      {:ok, [settings]} ->
        # Settings exist, update them
        AliveProxy.Proxy.Settings.update(settings, attrs)

      {:ok, [settings | _rest]} ->
        # Multiple settings exist, update the first one (oldest)
        AliveProxy.Proxy.Settings.update(settings, attrs)

      {:error, _reason} ->
        # Error reading, try to create
        AliveProxy.Proxy.Settings.create(attrs)
    end
  end

  defp delete_all_proxy_data do
    require Logger

    # Delete all responses first (due to foreign key constraints)
    try do
      AliveProxy.Repo.delete_all("proxy_responses")
      Logger.info("All proxy responses deleted")
    rescue
      error ->
        Logger.error("Failed to delete proxy responses: #{inspect(error)}")
    end

    # Then delete all requests
    try do
      AliveProxy.Repo.delete_all("proxy_requests")
      Logger.info("All proxy requests deleted")
    rescue
      error ->
        Logger.error("Failed to delete proxy requests: #{inspect(error)}")
    end
  end

  defp load_user_api_keys(user_id) do
    alias AliveProxy.Accounts.ApiKey
    require Ash.Query

    case ApiKey
         |> Ash.Query.new()
         |> Ash.Query.filter(user_id: user_id)
         |> Ash.Query.load(:valid)
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.read(authorize?: false) do
      {:ok, keys} -> keys
      _ -> []
    end
  end

  defp load_user_proxy_credential(user_id) do
    alias AliveProxy.Accounts.ProxyCredential
    require Ash.Query

    case ProxyCredential
         |> Ash.Query.new()
         |> Ash.Query.filter(user_id: user_id, active: true)
         |> Ash.Query.load([:total_requests, :last_used_at])
         |> Ash.read(authorize?: false) do
      {:ok, [credential | _]} -> credential
      _ -> nil
    end
  end

  defp load_user_ip_addresses(user_id) do
    alias AliveProxy.Accounts.ProxyIpAddress
    require Ash.Query

    case ProxyIpAddress
         |> Ash.Query.filter(user_id == ^user_id)
         |> Ash.Query.sort(inserted_at: :desc)
         |> Ash.read(authorize?: false) do
      {:ok, addresses} ->
        # Load calculations for statistics
        Ash.load!(addresses, [:total_requests, :last_used_at], authorize?: false)

      _ ->
        []
    end
  end

  defp get_client_ip(_socket) do
    # LiveView sockets don't have direct access to peer IP information
    # This would need to be passed through the session or connect params
    # For now, return nil to prevent crashes
    nil
  end

  defp generate_user_api_key(user_id, name) do
    alias AliveProxy.Accounts.ApiKey

    # Generate the API key
    expires_at = DateTime.utc_now() |> DateTime.add(365 * 24 * 60 * 60, :second)

    # Prepare attributes
    attrs = %{
      user_id: user_id,
      expires_at: expires_at
    }

    # Add name if provided
    attrs =
      if name && String.trim(name) != "" do
        Map.put(attrs, :name, String.trim(name))
      else
        attrs
      end

    case ApiKey
         |> Ash.Changeset.for_create(:create, attrs)
         |> Ash.create(authorize?: false) do
      {:ok, api_key} ->
        plaintext_key = api_key.__metadata__.plaintext_api_key
        {:ok, api_key, plaintext_key}

      error ->
        {:error, error}
    end
  end

  defp delete_user_api_key(key_id, user_id) do
    alias AliveProxy.Accounts.ApiKey
    require Ash.Query

    # Ensure the key belongs to the user before deleting
    case ApiKey
         |> Ash.Query.new()
         |> Ash.Query.filter(id: key_id)
         |> Ash.Query.filter(user_id: user_id)
         |> Ash.read(authorize?: false) do
      {:ok, [key]} ->
        Ash.destroy(key, authorize?: false)

      _ ->
        {:error, "API key not found or doesn't belong to you"}
    end
  end

  defp format_datetime(nil), do: "N/A"

  defp format_datetime(datetime) do
    Calendar.strftime(datetime, "%Y-%m-%d %H:%M UTC")
  end

  defp format_date(nil), do: "Never"

  defp format_date(%NaiveDateTime{} = naive_datetime) do
    # Convert NaiveDateTime to DateTime (assuming UTC)
    datetime = DateTime.from_naive!(naive_datetime, "Etc/UTC")
    format_date(datetime)
  end

  defp format_date(datetime) do
    # Format as relative time if recent, otherwise as date
    now = DateTime.utc_now()
    diff_seconds = DateTime.diff(now, datetime)

    cond do
      diff_seconds < 60 ->
        "Just now"

      diff_seconds < 3600 ->
        "#{div(diff_seconds, 60)}m ago"

      diff_seconds < 86400 ->
        "#{div(diff_seconds, 3600)}h ago"

      diff_seconds < 604_800 ->
        "#{div(diff_seconds, 86400)}d ago"

      true ->
        Calendar.strftime(datetime, "%b %d, %Y")
    end
  end

  defp get_timezone_options do
    # List of common timezones - curated for better UX
    [
      {"UTC", "UTC"},
      {"America/New_York", "America/New_York (Eastern)"},
      {"America/Chicago", "America/Chicago (Central)"},
      {"America/Denver", "America/Denver (Mountain)"},
      {"America/Los_Angeles", "America/Los_Angeles (Pacific)"},
      {"America/Toronto", "America/Toronto"},
      {"America/Vancouver", "America/Vancouver"},
      {"America/Mexico_City", "America/Mexico_City"},
      {"America/Sao_Paulo", "America/Sao_Paulo"},
      {"Europe/London", "Europe/London"},
      {"Europe/Paris", "Europe/Paris"},
      {"Europe/Berlin", "Europe/Berlin"},
      {"Europe/Rome", "Europe/Rome"},
      {"Europe/Madrid", "Europe/Madrid"},
      {"Europe/Amsterdam", "Europe/Amsterdam"},
      {"Europe/Stockholm", "Europe/Stockholm"},
      {"Europe/Warsaw", "Europe/Warsaw"},
      {"Europe/Moscow", "Europe/Moscow"},
      {"Asia/Dubai", "Asia/Dubai"},
      {"Asia/Kolkata", "Asia/Kolkata (India)"},
      {"Asia/Shanghai", "Asia/Shanghai"},
      {"Asia/Hong_Kong", "Asia/Hong_Kong"},
      {"Asia/Tokyo", "Asia/Tokyo"},
      {"Asia/Seoul", "Asia/Seoul"},
      {"Asia/Singapore", "Asia/Singapore"},
      {"Australia/Sydney", "Australia/Sydney"},
      {"Australia/Melbourne", "Australia/Melbourne"},
      {"Pacific/Auckland", "Pacific/Auckland"}
    ]
  end
end
