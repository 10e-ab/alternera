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
      "allow_filter_on_masked_data" => settings.allow_filter_on_masked_data || false
    }

    socket =
      socket
      |> assign(:page_title, "Settings")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:settings, settings)
      |> assign(:form, to_form(form_data))
      |> assign(:saved, false)

    {:ok, socket}
  end

  @impl true
  def handle_event("save", params, socket) do
    %{
      "mask_headers" => headers_text,
      "mask_query_params" => params_text,
      "mask_body_patterns" => body_patterns_text
    } = params

    # Handle checkbox - it's either "true" or missing entirely when unchecked
    allow_filter_str = Map.get(params, "allow_filter_on_masked_data")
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

    # Parse boolean from checkbox (comes as "true" or missing)
    allow_filter_on_masked_data = allow_filter_str == "true"

    attrs = %{
      mask_headers: mask_headers,
      mask_query_params: mask_query_params,
      mask_body_patterns: mask_body_patterns,
      allow_filter_on_masked_data: allow_filter_on_masked_data
    }

    case save_settings(attrs) do
      {:ok, updated_settings} ->
        form_data = %{
          "mask_headers" => Enum.join(updated_settings.mask_headers || [], "\n"),
          "mask_query_params" => Enum.join(updated_settings.mask_query_params || [], "\n"),
          "mask_body_patterns" => Enum.join(updated_settings.mask_body_patterns || [], "\n"),
          "allow_filter_on_masked_data" => updated_settings.allow_filter_on_masked_data || false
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
      "allow_filter_on_masked_data" => false
    }

    attrs = %{
      mask_headers: [],
      mask_query_params: [],
      mask_body_patterns: [],
      allow_filter_on_masked_data: false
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
  def handle_info(:clear_saved_flag, socket) do
    {:noreply, assign(socket, :saved, false)}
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
                  Reset All
                </.button>
              </div>
            </.form>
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
          id: nil
        }

      {:error, _} ->
        %{
          mask_headers: [],
          mask_query_params: [],
          mask_body_patterns: [],
          allow_filter_on_masked_data: false,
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

      {:error, _} ->
        # Error reading, try to create
        App10eProxy.Proxy.Settings.create(attrs)
    end
  end
end
