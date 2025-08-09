defmodule App10eProxyWeb.SettingsLive do
  @moduledoc """
  Settings page for configuring data masking.
  """
  use App10eProxyWeb, :live_view

  @impl true
  def mount(_params, _session, socket) do
    settings = get_or_create_settings()

    # Pre-populate form fields with current values from database
    form_data = %{
      "mask_headers" => Enum.join(settings.mask_headers || [], "\n"),
      "mask_query_params" => Enum.join(settings.mask_query_params || [], "\n"),
      "mask_body_patterns" => Enum.join(settings.mask_body_patterns || [], "\n"),
      "allow_filter_on_masked_data" => settings.allow_filter_on_masked_data || false,
      "auto_pause_on_expand" => settings.auto_pause_on_expand
    }

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:settings, settings)
      |> assign(:form, to_form(form_data))
      |> assign(:saved, false)
      |> assign(:database_reset, false)

    {:ok, socket}
  end

  @impl true
  def handle_event("save", params, socket) do
    %{
      "mask_headers" => headers_text,
      "mask_query_params" => params_text,
      "mask_body_patterns" => body_patterns_text
    } = params

    # Handle checkboxes - they're either "true" or missing entirely when unchecked
    allow_filter_str = Map.get(params, "allow_filter_on_masked_data")
    auto_pause_str = Map.get(params, "auto_pause_on_expand")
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

    # Parse booleans from checkboxes (come as "true" or missing)
    allow_filter_on_masked_data = allow_filter_str == "true"
    auto_pause_on_expand = auto_pause_str == "true"

    attrs = %{
      mask_headers: mask_headers,
      mask_query_params: mask_query_params,
      mask_body_patterns: mask_body_patterns,
      allow_filter_on_masked_data: allow_filter_on_masked_data,
      auto_pause_on_expand: auto_pause_on_expand
    }

    case save_settings(attrs) do
      {:ok, updated_settings} ->
        form_data = %{
          "mask_headers" => Enum.join(updated_settings.mask_headers || [], "\n"),
          "mask_query_params" => Enum.join(updated_settings.mask_query_params || [], "\n"),
          "mask_body_patterns" => Enum.join(updated_settings.mask_body_patterns || [], "\n"),
          "allow_filter_on_masked_data" => updated_settings.allow_filter_on_masked_data || false,
          "auto_pause_on_expand" => updated_settings.auto_pause_on_expand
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
      "allow_filter_on_masked_data" => false,
      "auto_pause_on_expand" => false
    }

    attrs = %{
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: [],
      allow_filter_on_masked_data: false,
      auto_pause_on_expand: false
    }

    case save_settings(attrs) do
      {:ok, updated_settings} ->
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
  def handle_info(:clear_saved_flag, socket) do
    {:noreply, assign(socket, :saved, false)}
  end

  @impl true
  def handle_info(:clear_database_reset_flag, socket) do
    {:noreply, assign(socket, :database_reset, false)}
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
                  </div>
                </div>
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
    case App10eProxy.Proxy.Settings.read() do
      {:ok, [settings]} ->
        settings

      {:ok, [settings | _rest]} ->
        # If multiple settings exist, use the first one (oldest)
        settings

      {:ok, []} ->
        # Return a struct-like map that will work with form population
        %{
          mask_headers: [],
          mask_query_params: [],
          mask_body_patterns: [],
          allow_filter_on_masked_data: false,
          auto_pause_on_expand: false,
          id: nil
        }

      {:error, _} ->
        %{
          mask_headers: [],
          mask_query_params: [],
          mask_body_patterns: [],
          allow_filter_on_masked_data: false,
          auto_pause_on_expand: false,
          id: nil
        }
    end
  end

  defp save_settings(attrs) do
    case App10eProxy.Proxy.Settings.read() do
      {:ok, []} ->
        # No settings exist, create new ones
        App10eProxy.Proxy.Settings.create(attrs)

      {:ok, [settings]} ->
        # Settings exist, update them
        App10eProxy.Proxy.Settings.update(settings, attrs)

      {:ok, [settings | _rest]} ->
        # Multiple settings exist, update the first one (oldest)
        App10eProxy.Proxy.Settings.update(settings, attrs)

      {:error, _reason} ->
        # Error reading, try to create
        App10eProxy.Proxy.Settings.create(attrs)
    end
  end

  defp delete_all_proxy_data do
    require Logger

    # Delete all responses first (due to foreign key constraints)
    try do
      App10eProxy.Repo.delete_all("proxy_responses")
      Logger.info("All proxy responses deleted")
    rescue
      error ->
        Logger.error("Failed to delete proxy responses: #{inspect(error)}")
    end

    # Then delete all requests
    try do
      App10eProxy.Repo.delete_all("proxy_requests")
      Logger.info("All proxy requests deleted")
    rescue
      error ->
        Logger.error("Failed to delete proxy requests: #{inspect(error)}")
    end
  end
end
