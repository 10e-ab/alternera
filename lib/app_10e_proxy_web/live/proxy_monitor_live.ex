defmodule App10eProxyWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use App10eProxyWeb, :live_view

  alias App10eProxy.Proxy.{ProxyRequest, ProxyResponse}

  on_mount {App10eProxyWeb.LiveUserAuth, :live_user_required}

  @impl true
  def mount(_params, _session, socket) do
    # Load initial data
    request_pairs = load_request_response_pairs()

    socket =
      socket
      |> assign(:page_title, "Proxy Monitor")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:last_request_id, get_last_request_id(request_pairs))
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:request_pairs, request_pairs)

    if connected?(socket) do
      # Set up a timer to poll for new data every 2 seconds
      Process.send_after(self(), :poll_new_data, 2000)
    end

    {:ok, socket}
  end

  @impl true
  def handle_info(:poll_new_data, socket) do
    # Poll for new data and update the stream
    socket = poll_and_update(socket)

    # Schedule next poll
    Process.send_after(self(), :poll_new_data, 2000)

    {:noreply, socket}
  end

  @impl true
  def handle_event("refresh", _params, socket) do
    # Reload all data
    request_pairs = load_request_response_pairs()
    
    socket =
      socket
      |> assign(:last_request_id, get_last_request_id(request_pairs))
      |> assign(:request_pairs, request_pairs)

    {:noreply, socket}
  end

  @impl true
  def handle_event("toggle_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    
    updated_rows = 
      if MapSet.member?(expanded_rows, row_id) do
        MapSet.delete(expanded_rows, row_id)
      else
        MapSet.put(expanded_rows, row_id)
      end
    
    {:noreply, assign(socket, :expanded_rows, updated_rows)}
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="min-h-screen bg-gray-50 dark:bg-gray-900">
        <div class="w-full px-4 py-6">
          <div class="mb-6 flex justify-between items-center">
            <div>
              <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
                Proxy Monitor
              </h1>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                Real-time monitoring of proxy requests and responses
              </p>
            </div>
            <.button type="button" phx-click="refresh" class="bg-blue-600 hover:bg-blue-700">
              Refresh
            </.button>
          </div>

          <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
            <div class="overflow-x-auto">
              <table class="w-full table-auto divide-y divide-gray-200 dark:divide-gray-700">
                <thead class="bg-gray-50 dark:bg-gray-700">
                  <tr>
                    <th scope="col" class="w-40 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Timestamp
                    </th>
                    <th scope="col" class="w-20 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Method
                    </th>
                    <th scope="col" class="px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      URL
                    </th>
                    <th scope="col" class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Status
                    </th>
                    <th scope="col" class="w-32 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider">
                      Response Time
                    </th>
                  </tr>
                </thead>
                <tbody class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700">
                  <%= for pair <- @request_pairs do %>
                    <tr id={"row-#{pair.id}"} 
                        class="hover:bg-gray-50 dark:hover:bg-gray-700 cursor-pointer"
                        phx-click="toggle_row" 
                        phx-value-id={pair.id}>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400">
                        {format_timestamp(pair.request.requested_at)}
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap">
                        <.badge color={method_color(pair.request.method)} variant="solid" class="text-xs">
                          {pair.request.method}
                        </.badge>
                      </td>
                      <td class="px-6 py-4 text-sm text-gray-900 dark:text-white font-mono">
                        {pair.request.url}
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap">
                        <%= if pair.response do %>
                          <.badge color={status_color(pair.response.status_code)} variant="solid" class="text-xs">
                            {pair.response.status_code}
                          </.badge>
                        <% else %>
                          <span class="text-gray-400 text-sm">Pending...</span>
                        <% end %>
                      </td>
                      <td class="px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white">
                        <%= if pair.response && pair.response.response_time_ms do %>
                          {pair.response.response_time_ms}ms
                        <% else %>
                          <span class="text-gray-400">-</span>
                        <% end %>
                      </td>
                    </tr>
                    <!-- Expanded row details -->
                    <%= if MapSet.member?(@expanded_rows, pair.id) do %>
                      <tr id={"details-#{pair.id}"} 
                          class="bg-gray-50 dark:bg-gray-750">
                        <td colspan="5" class="px-6 py-4">
                          <.row_details pair={pair} />
                        </td>
                      </tr>
                    <% end %>
                  <% end %>
                </tbody>
              </table>
            </div>
            
            <div :if={@request_pairs == []} class="text-center py-12">
              <div class="text-gray-500 dark:text-gray-400">
                <h3 class="text-lg font-medium">No requests yet</h3>
                <p class="mt-1">Proxy requests and responses will appear here in real-time.</p>
              </div>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp request_response_card(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 rounded-lg shadow-sm border border-gray-200 dark:border-gray-700 overflow-hidden">
      <div class="flex">
        <!-- Request Section -->
        <div class="flex-1 p-6 border-r border-gray-200 dark:border-gray-700">
          <div class="flex items-center justify-between mb-4">
            <div class="flex items-center space-x-3">
              <.badge color="blue" variant="outline">
                REQUEST
              </.badge>
              <.badge color={method_color(@pair.request.method)} variant="solid">
                {@pair.request.method}
              </.badge>
            </div>
            <time class="text-sm text-gray-500 dark:text-gray-400">
              {format_timestamp(@pair.timestamp)}
            </time>
          </div>

          <div class="space-y-3">
            <div>
              <label class="text-sm font-medium text-gray-700 dark:text-gray-300">URL</label>
              <p class="mt-1 text-sm font-mono text-gray-900 dark:text-white break-all">
                {@pair.request.url}
              </p>
            </div>

            <div :if={@pair.request.client_ip}>
              <label class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP</label>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                {@pair.request.client_ip}
              </p>
            </div>

            <div :if={@pair.request.headers && map_size(@pair.request.headers) > 0}>
              <.collapsible_headers 
                id={"req-headers-#{@pair.id}"} 
                label="Request Headers" 
                headers={@pair.request.headers}
                expanded={@req_headers_expanded} />
            </div>

            <div :if={@pair.request.body && String.trim(@pair.request.body) != ""}>
              <.collapsible_body 
                id={"req-body-#{@pair.id}"} 
                label="Request Body" 
                body={@pair.request.body}
                expanded={@req_body_expanded} />
            </div>
          </div>
        </div>
        
    <!-- Response Section -->
        <div class="flex-1 p-6">
          <div :if={@pair.response} class="h-full">
            <div class="flex items-center justify-between mb-4">
              <div class="flex items-center space-x-3">
                <.badge color="green" variant="outline">
                  RESPONSE
                </.badge>
                <.badge color={status_color(@pair.response.status_code)} variant="solid">
                  {@pair.response.status_code}
                </.badge>
              </div>
              <div class="text-sm text-gray-500 dark:text-gray-400">
                {format_response_time(@pair.response.response_time_ms)}
              </div>
            </div>

            <div class="space-y-3">
              <div :if={@pair.response.headers && map_size(@pair.response.headers) > 0}>
                <.collapsible_headers 
                  id={"resp-headers-#{@pair.id}"} 
                  label="Response Headers" 
                  headers={@pair.response.headers}
                  expanded={@resp_headers_expanded} />
              </div>

              <div :if={@pair.response.body && String.trim(@pair.response.body) != ""}>
                <.collapsible_body 
                  id={"resp-body-#{@pair.id}"} 
                  label="Response Body" 
                  body={@pair.response.body}
                  expanded={@resp_body_expanded} />
              </div>

              <div :if={@pair.response.retry_count > 0}>
                <label class="text-sm font-medium text-gray-700 dark:text-gray-300">Retries</label>
                <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
                  {@pair.response.retry_count}
                </p>
              </div>
            </div>
          </div>

          <div :if={!@pair.response} class="h-full flex items-center justify-center">
            <div class="text-center">
              <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-gray-900 dark:border-white mx-auto mb-2"></div>
              <p class="text-sm text-gray-500 dark:text-gray-400">
                Waiting for response...
              </p>
            </div>
          </div>
        </div>
      </div>
      
    <!-- Visual Link -->
      <div class="bg-gray-50 dark:bg-gray-900 px-6 py-2 border-t border-gray-200 dark:border-gray-700">
        <div class="flex items-center justify-center">
          <div class="flex-1 h-px bg-gradient-to-r from-blue-500 to-green-500"></div>
          <.icon name="hero-arrow-right" class="mx-2 h-4 w-4 text-gray-400" />
          <div class="flex-1 h-px bg-gradient-to-r from-blue-500 to-green-500"></div>
        </div>
      </div>
    </div>
    """
  end

  defp collapsible_headers(assigns) do
    ~H"""
    <div>
      <button 
        type="button"
        phx-click="toggle_headers" 
        phx-value-id={@id}
        class="flex items-center space-x-2 text-sm font-medium text-gray-700 dark:text-gray-300 hover:text-gray-900 dark:hover:text-white"
      >
        <.icon 
          name={if @expanded, do: "hero-chevron-down", else: "hero-chevron-right"} 
          class="w-4 h-4" 
        />
        <span>{@label} ({map_size(@headers)})</span>
      </button>
      
      <div :if={@expanded} class="mt-2 max-h-32 overflow-y-auto">
        <dl class="text-sm bg-gray-50 dark:bg-gray-800 rounded p-2">
          <div :for={{key, value} <- @headers} class="flex py-1">
            <dt class="w-1/3 font-medium text-gray-700 dark:text-gray-300 truncate pr-2">
              {key}:
            </dt>
            <dd class="w-2/3 text-gray-600 dark:text-gray-400 break-all">
              {value}
            </dd>
          </div>
        </dl>
      </div>
    </div>
    """
  end

  defp collapsible_body(assigns) do
    body_preview = if String.length(assigns.body) > 100 do
      String.slice(assigns.body, 0, 100) <> "..."
    else
      assigns.body
    end
    
    assigns = assign(assigns, :body_preview, body_preview)
    
    ~H"""
    <div>
      <button 
        type="button"
        phx-click="toggle_headers" 
        phx-value-id={@id}
        class="flex items-center space-x-2 text-sm font-medium text-gray-700 dark:text-gray-300 hover:text-gray-900 dark:hover:text-white"
      >
        <.icon 
          name={if @expanded, do: "hero-chevron-down", else: "hero-chevron-right"} 
          class="w-4 h-4" 
        />
        <span>{@label} ({String.length(@body)} chars)</span>
      </button>
      
      <div :if={!@expanded} class="mt-1 text-xs text-gray-500 dark:text-gray-400 italic">
        {@body_preview}
      </div>
      
      <div :if={@expanded} class="mt-2">
        <pre class="text-xs text-gray-600 dark:text-gray-400 bg-gray-50 dark:bg-gray-800 rounded p-2 max-h-64 overflow-auto whitespace-pre-wrap break-all">
          {@body}
        </pre>
      </div>
    </div>
    """
  end

  defp headers_display(assigns) do
    ~H"""
    <div class="mt-1 max-h-32 overflow-y-auto">
      <dl class="text-sm">
        <div :for={{key, value} <- @headers} class="flex py-1">
          <dt class="w-1/3 font-medium text-gray-700 dark:text-gray-300 truncate pr-2">
            {key}:
          </dt>
          <dd class="w-2/3 text-gray-600 dark:text-gray-400 break-all">
            {value}
          </dd>
        </div>
      </dl>
    </div>
    """
  end

  defp body_display(assigns) do
    ~H"""
    <div class="mt-1">
      <pre class="text-xs text-gray-600 dark:text-gray-400 bg-gray-50 dark:bg-gray-900 rounded p-2 max-h-32 overflow-auto whitespace-pre-wrap break-all">
    {@body}
      </pre>
    </div>
    """
  end

  defp method_color("GET"), do: "green"
  defp method_color("POST"), do: "blue"
  defp method_color("PUT"), do: "yellow"
  defp method_color("PATCH"), do: "orange"
  defp method_color("DELETE"), do: "red"
  defp method_color(_), do: "gray"

  defp status_color(code) when code in 200..299, do: "green"
  defp status_color(code) when code in 300..399, do: "yellow"
  defp status_color(code) when code in 400..499, do: "orange"
  defp status_color(code) when code >= 500, do: "red"
  defp status_color(_), do: "gray"

  defp row_details(assigns) do
    ~H"""
    <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
      <!-- Request Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Request</h4>
        
        <div class="space-y-3">
          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">URL:</span>
            <p class="mt-1 text-sm text-gray-900 dark:text-white font-mono break-all">
              {@pair.request.url}
            </p>
          </div>

          <div :if={@pair.request.client_ip}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.request.client_ip}
            </p>
          </div>

          <div :if={@pair.request.user_agent}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">User Agent:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 break-all">
              {@pair.request.user_agent}
            </p>
          </div>

          <div :if={@pair.request.headers && map_size(@pair.request.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-100 dark:bg-gray-700 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- @pair.request.headers} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class="text-gray-600 dark:text-gray-400 break-all">
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>

          <div :if={@pair.request.body && String.trim(@pair.request.body) != ""}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <pre class="mt-1 text-xs text-gray-600 dark:text-gray-400 bg-gray-100 dark:bg-gray-700 rounded p-3 max-h-48 overflow-auto whitespace-pre-wrap break-all">{@pair.request.body}</pre>
          </div>
        </div>
      </div>

      <!-- Response Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Response</h4>
        
        <div :if={@pair.response} class="space-y-3">
          <div class="grid grid-cols-2 gap-4">
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
              <p class="mt-1">
                <.badge color={status_color(@pair.response.status_code)} variant="solid">
                  {@pair.response.status_code}
                </.badge>
              </p>
            </div>
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Response Time:</span>
              <p class="mt-1 text-sm text-gray-900 dark:text-white">
                {format_response_time(@pair.response.response_time_ms)}
              </p>
            </div>
          </div>

          <div :if={@pair.response.retry_count > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Retries:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.response.retry_count}
            </p>
          </div>

          <div :if={@pair.response.headers && map_size(@pair.response.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-100 dark:bg-gray-700 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- @pair.response.headers} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class="text-gray-600 dark:text-gray-400 break-all">
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>

          <div :if={@pair.response.body && String.trim(@pair.response.body) != ""}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <pre class="mt-1 text-xs text-gray-600 dark:text-gray-400 bg-gray-100 dark:bg-gray-700 rounded p-3 max-h-48 overflow-auto whitespace-pre-wrap break-all">{@pair.response.body}</pre>
          </div>
        </div>

        <div :if={!@pair.response} class="flex items-center justify-center py-8">
          <div class="text-center">
            <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-gray-900 dark:border-white mx-auto mb-2"></div>
            <p class="text-sm text-gray-500 dark:text-gray-400">
              Waiting for response...
            </p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp format_timestamp(timestamp) do
    timestamp
    |> DateTime.to_time()
    |> Time.to_string()
  end

  defp format_response_time(nil), do: ""
  defp format_response_time(ms), do: "#{ms}ms"

  defp load_request_response_pairs do
    # Load recent requests with their responses, ordered by newest first
    case Ash.read(ProxyRequest, 
          actor: :system, 
          authorize?: false
        ) do
      {:ok, requests} ->
        # Sort and limit in memory for now
        sorted_requests = 
          requests
          |> Enum.sort_by(& &1.requested_at, {:desc, DateTime})
          |> Enum.take(20)
        
        build_pairs(sorted_requests)

      {:error, reason} ->
        require Logger
        Logger.error("Failed to load initial requests: #{inspect(reason)}")
        []
    end
  end

  defp get_last_request_id([]), do: nil
  defp get_last_request_id([%{request: %{id: id}} | _]), do: id

  defp poll_and_update(socket) do
    current_last_id = socket.assigns.last_request_id

    # Load new requests since the last known ID
    socket_with_new = case load_new_requests(current_last_id) do
      [] ->
        socket

      new_pairs ->
        new_last_id = get_last_request_id(new_pairs)

        # Add new pairs to the beginning of the existing list
        updated_pairs = new_pairs ++ socket.assigns.request_pairs

        socket
        |> assign(:request_pairs, updated_pairs)
        |> assign(:last_request_id, new_last_id)
    end

    # Also check for response updates to existing requests
    update_existing_responses(socket_with_new)
  end

  defp load_new_requests(nil) do
    # If no last_request_id, return empty (we already loaded initial data)
    []
  end

  defp load_new_requests(last_request_id) do    
    # For now, let's use a simpler approach - load all recent requests and filter in memory
    case Ash.read(ProxyRequest,
           actor: :system,
           authorize?: false
         ) do
      {:ok, all_requests} ->        
        # Sort by newest first
        sorted_requests = Enum.sort_by(all_requests, & &1.requested_at, {:desc, DateTime})
        
        case last_request_id do
          nil -> 
            []
          _ ->
            # Find the index of the last known request
            last_index = Enum.find_index(sorted_requests, fn req -> req.id == last_request_id end)
            
            case last_index do
              nil -> 
                build_pairs(Enum.take(sorted_requests, 3))
              0 ->
                []
              index ->
                new_requests = Enum.take(sorted_requests, index)
                build_pairs(new_requests)
            end
        end

      {:error, reason} ->
        require Logger
        Logger.error("Failed to load requests: #{inspect(reason)}")
        []
    end
  end

  defp build_pairs(requests) do
    Enum.map(requests, fn request ->
      # Load the response relationship using Ash.load
      response = 
        case Ash.load(request, :response, actor: :system, authorize?: false) do
          {:ok, loaded_request} ->
            case loaded_request.response do
              %ProxyResponse{} = resp -> resp
              nil -> nil
            end
          {:error, reason} ->
            require Logger
            Logger.error("Failed to load response for request #{request.id}: #{inspect(reason)}")
            nil
        end

      %{
        id: request.id,
        request: request,
        response: response,
        timestamp: request.requested_at
      }
    end)
  end

  defp update_existing_responses(socket) do
    # Get pairs that don't have responses yet
    pairs_without_responses = 
      socket.assigns.request_pairs
      |> Enum.filter(fn pair -> is_nil(pair.response) end)
      |> Enum.take(5)  # Only check the 5 most recent pairs without responses

    # Check if any of them now have responses and update the list
    updated_pairs = Enum.map(socket.assigns.request_pairs, fn pair ->
      if is_nil(pair.response) && Enum.any?(pairs_without_responses, &(&1.id == pair.id)) do
        case Ash.load(pair.request, :response, actor: :system, authorize?: false) do
          {:ok, loaded_request} ->
            case loaded_request.response do
              %ProxyResponse{} = response ->
                %{pair | response: response}
              nil ->
                pair
            end
          _ ->
            pair
        end
      else
        pair
      end
    end)

    assign(socket, :request_pairs, updated_pairs)
  end
end
