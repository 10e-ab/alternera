defmodule ReactiveProxyWeb.Components.MockDetailsComponents do
  @moduledoc """
  Shared components for displaying mock details.
  Used by MocksLive to maintain consistency with search and monitor views.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  alias ReactiveProxy.DataMasker

  # Import all Mishka components including icon and badge
  use ReactiveProxyWeb.Components.MishkaComponents

  import ReactiveProxyWeb.Components.HttpExchangeComponents,
    only: [
      method_badge: 1,
      status_badge: 1,
      body_display: 1
    ]

  @doc """
  Renders a table of mocks with expandable rows for details.

  ## Attributes
  - `stream` - The mocks stream
  - `timezone` - Timezone for timestamp formatting
  - `displayed_count` - Number of items displayed
  - `masking_enabled` - Whether to mask sensitive data
  - `mask_headers` - List of header names to mask
  - `mask_query_params` - List of query param names to mask
  - `tenant_id` - Tenant ID for data masking
  - `id` - Optional table ID
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :masking_enabled, :boolean, default: false
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil
  attr :id, :string, default: "mocks-stream"

  def mock_table(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
      <div class="overflow-x-auto">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-50 dark:bg-gray-700">
            <tr>
              <th class="w-80 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Mock ID
              </th>
              <th class="w-20 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Status
              </th>
              <th class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Method
              </th>
              <th class="min-w-0 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                URL / Name
              </th>
              <th class="w-20 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Response
              </th>
              <th class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Usage
              </th>
              <th class="w-32 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                Actions
              </th>
            </tr>
          </thead>
          <tbody
            id={@id}
            phx-update="stream"
            phx-hook="RowExpander"
            class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700"
          >
            <tr
              :for={{dom_id, mock} <- @stream}
              id={dom_id}
              data-row-id={mock.id}
              class="group transition-colors duration-150 hover:bg-gray-50 dark:hover:bg-gray-700"
            >
              <td colspan="7" class="p-0">
                <!-- Main row content using table layout for perfect alignment -->
                <div class="main-row-content table table-fixed w-full cursor-pointer">
                  <div class="table-cell w-80 px-6 py-4 whitespace-nowrap text-sm align-middle">
                    <div class="flex items-center">
                      <code
                        class="text-xs text-gray-600 dark:text-gray-400 font-mono truncate max-w-[250px]"
                        title={mock.id}
                      >
                        {mock.id}
                      </code>
                      <button
                        type="button"
                        onclick={"navigator.clipboard.writeText('#{mock.id}')"}
                        class="ml-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                        title="Copy mock ID"
                      >
                        <.icon name="hero-clipboard-document" class="w-4 h-4" />
                      </button>
                    </div>
                  </div>
                  <div class="table-cell w-20 px-6 py-4 whitespace-nowrap align-middle">
                    <button
                      type="button"
                      phx-click="toggle_enabled"
                      phx-value-mock-id={mock.id}
                      class={[
                        "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium cursor-pointer",
                        if(mock.enabled,
                          do: "bg-green-100 text-green-800 hover:bg-green-200",
                          else: "bg-gray-100 text-gray-800 hover:bg-gray-200"
                        )
                      ]}
                    >
                      {if mock.enabled, do: "Enabled", else: "Disabled"}
                    </button>
                  </div>
                  <div class="table-cell w-24 px-6 py-4 whitespace-nowrap align-middle">
                    <.method_badge method={mock.method} />
                  </div>
                  <div class="table-cell px-6 py-4 text-sm align-middle">
                    <div class="space-y-1">
                      <div :if={mock.name} class="font-medium text-gray-900 dark:text-white">
                        {mock.name}
                      </div>
                      <div
                        class="text-gray-600 dark:text-gray-400 font-mono text-xs truncate"
                        title={mock.url}
                      >
                        {mock.url}
                      </div>
                      <div :if={mock.description} class="text-gray-500 dark:text-gray-400 text-xs">
                        {mock.description}
                      </div>
                    </div>
                  </div>
                  <div class="table-cell w-20 px-6 py-4 whitespace-nowrap align-middle">
                    <.status_badge status_code={mock.status_code} />
                  </div>
                  <div class="table-cell w-24 px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400 align-middle">
                    <div class="flex items-center">
                      <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" />
                      {mock.mock_count || 0}
                    </div>
                  </div>
                  <div class="table-cell w-32 px-6 py-4 whitespace-nowrap text-sm align-middle">
                    <div class="flex items-center space-x-2">
                      <button
                        type="button"
                        phx-click="edit_mock"
                        phx-value-mock-id={mock.id}
                        class="text-indigo-600 hover:text-indigo-900 dark:text-indigo-400 dark:hover:text-indigo-300"
                        title="Edit mock"
                      >
                        <.icon name="hero-pencil-square" class="w-5 h-5" />
                      </button>
                      <button
                        type="button"
                        phx-click="delete_mock"
                        phx-value-mock-id={mock.id}
                        data-confirm="Are you sure you want to delete this mock?"
                        class="text-red-600 hover:text-red-900 dark:text-red-400 dark:hover:text-red-300"
                        title="Delete mock"
                      >
                        <.icon name="hero-trash" class="w-5 h-5" />
                      </button>
                    </div>
                  </div>
                </div>
                
    <!-- Expanded details (always in DOM, hidden by default) -->
                <div
                  class="row-details px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                  style="display: none;"
                >
                  <!-- Collapse header -->
                  <div class="flex items-center mb-4">
                    <button
                      type="button"
                      class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                      title="Collapse details"
                      aria-label="Collapse row details"
                    >
                      <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                      <span class="hidden sm:inline">Collapse</span>
                    </button>
                    <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                      Mock Details
                    </h3>
                  </div>
                  <!-- Mock details -->
                  <.mock_details
                    mock={mock}
                    timezone={@timezone}
                    masking_enabled={@masking_enabled}
                    mask_headers={@mask_headers}
                    mask_query_params={@mask_query_params}
                    tenant_id={@tenant_id}
                  />
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>

      <div :if={@displayed_count == 0} class="text-center py-8 text-gray-500">
        No mocks found
      </div>
    </div>
    """
  end

  @doc """
  Renders the detailed view of a mock.
  """
  attr :mock, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :masking_enabled, :boolean, default: false
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil

  def mock_details(assigns) do
    ~H"""
    <div class="space-y-6">
      <!-- Mock Configuration -->
      <div class="bg-gray-50 dark:bg-gray-900 rounded-lg p-4">
        <h4 class="font-semibold text-gray-900 dark:text-white mb-3">
          Mock Configuration
        </h4>

        <div class="grid grid-cols-1 md:grid-cols-2 gap-4">
          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Mock ID:</span>
            <div class="mt-1 flex items-center">
              <p class="text-sm text-gray-600 dark:text-gray-400 font-mono break-all">
                {show_value(@mock.id)}
              </p>
              <button
                type="button"
                onclick={"navigator.clipboard.writeText('#{@mock.id}')"}
                class="ml-2 text-gray-400 hover:text-gray-600 dark:hover:text-gray-300"
                title="Copy mock ID"
              >
                <.icon name="hero-clipboard-document" class="w-4 h-4" />
              </button>
            </div>
          </div>

          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
            <p class="mt-1">
              <span class={[
                "inline-flex items-center px-2.5 py-0.5 rounded-full text-xs font-medium",
                if(@mock.enabled,
                  do: "bg-green-100 text-green-800",
                  else: "bg-gray-100 text-gray-800"
                )
              ]}>
                {if @mock.enabled, do: "Enabled", else: "Disabled"}
              </span>
            </p>
          </div>

          <div :if={@mock.name}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Name:</span>
            <p class="mt-1 text-sm text-gray-900 dark:text-white">
              {show_value(@mock.name)}
            </p>
          </div>

          <div :if={@mock.description}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Description:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {show_value(@mock.description)}
            </p>
          </div>

          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Usage Count:</span>
            <p class="mt-1 text-sm text-gray-900 dark:text-white">
              {show_value(@mock.mock_count || 0)} times
            </p>
          </div>

          <div :if={@mock.created_from_request_id}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Created From Request:
            </span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
              {show_value(@mock.created_from_request_id)}
            </p>
          </div>

          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Created At:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
              {format_timestamp(@mock.inserted_at, @timezone)}
            </p>
          </div>

          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Last Updated:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
              {format_timestamp(@mock.updated_at, @timezone)}
            </p>
          </div>
        </div>
      </div>
      
    <!-- Request and Response Details -->
      <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
        <!-- Request Details -->
        <div class="space-y-4">
          <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Mocked Request</h4>

          <div class="space-y-3">
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Method:</span>
              <p class="mt-1">
                <.method_badge method={@mock.method} />
              </p>
            </div>

            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">URL:</span>
              <p class="mt-1 text-sm text-gray-900 dark:text-white font-mono break-all">
                {show_value(@mock.url)}
              </p>
            </div>

            <div :if={@mock.client_ip}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP:</span>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                {show_value(@mock.client_ip)}
              </p>
            </div>

            <div :if={@mock.user_agent}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">User Agent:</span>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                {show_value(@mock.user_agent)}
              </p>
            </div>

            <div :if={@mock.request_headers && map_size(@mock.request_headers) > 0}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Request Headers:
              </span>
              <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <%= for {key, value} <- mask_sensitive_data(@mock.request_headers, @masking_enabled, :headers, @tenant_id) do %>
                    <%= if is_list(value) do %>
                      <%!-- Handle headers with multiple values --%>
                      <%= for single_value <- value do %>
                        <div class="flex">
                          <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                            {key}:
                          </dt>
                          <dd class={[
                            "break-all",
                            if(is_masked_value?(single_value),
                              do: "font-mono text-red-600 dark:text-red-400",
                              else: "text-gray-600 dark:text-gray-400"
                            )
                          ]}>
                            {show_value(single_value)}
                          </dd>
                        </div>
                      <% end %>
                    <% else %>
                      <%!-- Handle single value headers --%>
                      <div class="flex">
                        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                          {key}:
                        </dt>
                        <dd class={[
                          "break-all",
                          if(is_masked_value?(value),
                            do: "font-mono text-red-600 dark:text-red-400",
                            else: "text-gray-600 dark:text-gray-400"
                          )
                        ]}>
                          {show_value(value)}
                        </dd>
                      </div>
                    <% end %>
                  <% end %>
                </dl>
              </div>
            </div>

            <div :if={@mock.query_params && map_size(@mock.query_params) > 0}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Query Parameters:
              </span>
              <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <div
                    :for={
                      {key, value} <-
                        mask_sensitive_data(
                          @mock.query_params,
                          @masking_enabled,
                          :query_params,
                          @tenant_id
                        )
                    }
                    class="flex"
                  >
                    <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                      {key}:
                    </dt>
                    <dd class={[
                      "break-all",
                      if(is_masked_value?(value),
                        do: "font-mono text-red-600 dark:text-red-400",
                        else: "text-gray-600 dark:text-gray-400"
                      )
                    ]}>
                      {show_value(value)}
                    </dd>
                  </div>
                </dl>
              </div>
            </div>

            <div :if={has_request_body?(@mock)}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Request Body:</span>
              <.mock_body_display
                mock={@mock}
                body_type="request"
                body_id={"mock-request-body-#{@mock.id}"}
              />
            </div>
          </div>
        </div>
        
    <!-- Response Details -->
        <div class="space-y-4">
          <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Mocked Response</h4>

          <div class="space-y-3">
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
              <p class="mt-1">
                <.status_badge status_code={@mock.status_code} />
              </p>
            </div>

            <div :if={@mock.response_time_ms}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Response Time:</span>
              <p class="mt-1 text-sm text-gray-900 dark:text-white">
                {show_value(@mock.response_time_ms)}ms
              </p>
            </div>

            <div :if={@mock.response_headers && map_size(@mock.response_headers) > 0}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                Response Headers:
              </span>
              <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
                <dl class="text-xs space-y-1">
                  <%= for {key, value} <- mask_sensitive_data(@mock.response_headers, @masking_enabled, :headers, @tenant_id) do %>
                    <%= if is_list(value) do %>
                      <%!-- Handle headers with multiple values (like Set-Cookie) --%>
                      <%= for single_value <- value do %>
                        <div class="flex">
                          <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                            {key}:
                          </dt>
                          <dd class={[
                            "break-all",
                            if(is_masked_value?(single_value),
                              do: "font-mono text-red-600 dark:text-red-400",
                              else: "text-gray-600 dark:text-gray-400"
                            )
                          ]}>
                            {show_value(single_value)}
                          </dd>
                        </div>
                      <% end %>
                    <% else %>
                      <%!-- Handle single value headers --%>
                      <div class="flex">
                        <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                          {key}:
                        </dt>
                        <dd class={[
                          "break-all",
                          if(is_masked_value?(value),
                            do: "font-mono text-red-600 dark:text-red-400",
                            else: "text-gray-600 dark:text-gray-400"
                          )
                        ]}>
                          {show_value(value)}
                        </dd>
                      </div>
                    <% end %>
                  <% end %>
                </dl>
              </div>
            </div>

            <div :if={has_response_body?(@mock)}>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Response Body:</span>
              <.mock_body_display
                mock={@mock}
                body_type="response"
                body_id={"mock-response-body-#{@mock.id}"}
              />
            </div>
          </div>
        </div>
      </div>
    </div>
    """
  end

  @doc """
  Displays the body content of a mock request or response.
  """
  attr :mock, :map, required: true
  # "request" or "response"
  attr :body_type, :string, required: true
  attr :body_id, :string, required: true

  def mock_body_display(assigns) do
    # Build a record-like structure for the body_display component
    record = build_body_record(assigns.mock, assigns.body_type)
    assigns = assign(assigns, :record, record)

    ~H"""
    <.body_display record={@record} />
    """
  end

  # Helper functions
  defp has_request_body?(mock) do
    mock.request_text_body || mock.request_binary_body || mock.request_body_file_path
  end

  defp has_response_body?(mock) do
    mock.response_text_body || mock.response_binary_body || mock.response_body_file_path
  end

  defp build_body_record(mock, "request") do
    %{
      __struct__: ReactiveProxy.Proxy.ProxyRequest,
      id: "mock-request-#{mock.id}",
      text_body: mock.request_text_body,
      binary_body: mock.request_binary_body,
      body_file_path: mock.request_body_file_path,
      content_type: mock.request_content_type,
      body_size: mock.request_body_size,
      storage_type: mock.request_storage_type,
      is_truncated: mock.request_is_truncated || false
    }
  end

  defp build_body_record(mock, "response") do
    %{
      __struct__: ReactiveProxy.Proxy.ProxyResponse,
      id: "mock-response-#{mock.id}",
      text_body: mock.response_text_body,
      binary_body: mock.response_binary_body,
      body_file_path: mock.response_body_file_path,
      content_type: mock.response_content_type,
      body_size: mock.response_body_size,
      storage_type: mock.response_storage_type,
      is_truncated: mock.response_is_truncated || false
    }
  end

  defp format_timestamp(nil, _timezone), do: "-"

  defp format_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")

      {:error, _} ->
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end

  defp show_value(nil), do: "-"
  defp show_value(""), do: "-"
  defp show_value(value) when is_binary(value), do: value
  defp show_value(value), do: to_string(value)

  # Helper functions for masking - using DataMasker like proxy_request_components
  defp mask_sensitive_data(data, true, :headers, tenant_id) when is_map(data) do
    # When masking is enabled for headers, use DataMasker
    DataMasker.mask_headers(data, tenant_id)
  end

  defp mask_sensitive_data(data, true, :query_params, tenant_id) when is_map(data) do
    # When masking is enabled for query params, use DataMasker
    DataMasker.mask_query_params(data, tenant_id)
  end

  defp mask_sensitive_data(data, false, _type, _tenant_id) when is_map(data) do
    # When masking is disabled, return data as-is
    data
  end

  defp mask_sensitive_data(data, _, _, _), do: data

  defp is_masked_value?(value) do
    # Use DataMasker's mask value
    value == DataMasker.mask_value()
  end
end
