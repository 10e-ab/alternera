defmodule ReactiveProxyWeb.Components.WebSocketMessageComponents do
  @moduledoc """
  Shared components for displaying WebSocket messages.
  Used by ProxyMonitorLive to display and filter WebSocket messages across sessions.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  require Logger

  use ReactiveProxyWeb.Components.MishkaComponents
  alias ReactiveProxyWeb.JsonFormatter

  @doc """
  Renders a table of WebSocket messages with expandable rows.

  ## Attributes
  - `stream` - The WebSocket messages stream
  - `timezone` - Timezone for timestamp formatting
  - `displayed_count` - Number of items displayed
  - `id` - Optional table ID
  """
  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :id, :string, default: "ws-messages-stream"

  attr :target, :any,
    default: nil,
    doc: "Target for action events (e.g., @myself for LiveComponent)"

  def websocket_message_table(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
      <div class="overflow-x-auto">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
            <tr>
              <th colspan="6" class="p-0">
                <div class="flex items-center w-full">
                  <%!-- Timestamp: show on sm+ --%>
                  <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Timestamp
                    <span class="text-[10px] text-gray-400 normal-case">
                      ({get_timezone_abbreviation(@timezone)})
                    </span>
                  </div>
                  <%!-- URL: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    URL
                  </div>
                  <%!-- Direction: always visible --%>
                  <div class="w-36 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Direction
                  </div>
                  <%!-- Size: show on md+ --%>
                  <div class="hidden md:block w-20 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Size
                  </div>
                  <%!-- Session: show on lg+ --%>
                  <div class="hidden lg:block w-24 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Session
                  </div>
                  <%!-- Seq: show on xl+ --%>
                  <div class="hidden xl:block w-16 flex-shrink-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Seq
                  </div>
                  <%!-- Payload Preview: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                    Payload Preview
                  </div>
                </div>
              </th>
            </tr>
          </thead>
          <tbody
            id={@id}
            phx-update="stream"
            phx-hook="RowExpander"
            class="bg-white dark:bg-gray-800 divide-y divide-gray-300 dark:divide-gray-600"
          >
            <tr
              :for={{dom_id, message} <- @stream}
              id={dom_id}
              data-row-id={message.id}
              class={[
                "group transition-all duration-150",
                if(Map.get(message, :expanded, false),
                  do:
                    "bg-gray-50 dark:bg-gray-700 ring-1 ring-gray-300 dark:ring-gray-600 border-l-2 border-gray-300 dark:border-gray-600",
                  else:
                    "hover:bg-gray-50 dark:hover:bg-gray-700/50 border-l-2 border-transparent hover:border-gray-300 dark:hover:border-gray-600"
                )
              ]}
            >
              <td colspan="6" class="p-0">
                <!-- Main row content using flexbox for proper alignment -->
                <div class="main-row-content flex items-center w-full cursor-pointer">
                  <%!-- Timestamp: show on sm+ --%>
                  <div class="hidden sm:block w-48 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                    {format_timestamp(message.timestamp, @timezone)}
                  </div>
                  <%!-- URL: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-sm text-gray-900 dark:text-white font-mono">
                    <div class="truncate">
                      <span class="cursor-help" title={get_session_url(message)}>
                        {get_session_url(message)}
                      </span>
                    </div>
                  </div>
                  <%!-- Direction: always visible --%>
                  <div class="w-36 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm">
                    {render_direction_badge(assigns, message.direction)}
                  </div>
                  <%!-- Size: show on md+ --%>
                  <div class="hidden md:block w-20 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                    {format_bytes(message.payload_size)}
                  </div>
                  <%!-- Session: show on lg+ --%>
                  <div class="hidden lg:block w-24 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300 font-mono">
                    <span class="cursor-help" title={message.session_id}>
                      {short_session_id(message.session_id)}
                    </span>
                  </div>
                  <%!-- Seq: show on xl+ --%>
                  <div class="hidden xl:block w-16 flex-shrink-0 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300">
                    #{message.sequence_number}
                  </div>
                  <%!-- Payload Preview: always visible, flexible --%>
                  <div class="flex-1 min-w-0 px-6 py-4 text-sm text-gray-600 dark:text-gray-300 truncate">
                    {format_payload_preview(message.payload_preview)}
                  </div>
                </div>
                
    <!-- Expanded details section (shown when expanded) -->
                <div
                  class="row-details bg-gray-50 dark:bg-gray-800 px-6 py-4 border-t border-gray-300 dark:border-gray-600"
                  style="display: none;"
                >
                  <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
                    <!-- Left Column: Message Details -->
                    <div class="space-y-4 w-full" id={"ws-details-#{message.id}"}>
                      <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">
                        Message Details
                      </h4>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Message ID:
                        </span>
                        <div class="mt-1 flex items-center gap-2">
                          <p class="text-sm text-gray-600 dark:text-gray-400 font-mono">
                            {message.id}
                          </p>
                          <button
                            type="button"
                            phx-hook="CopyContent"
                            id={"copy-ws-message-id-#{message.id}"}
                            data-copy-text={message.id}
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy message ID to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                      </div>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Session ID:
                        </span>
                        <div class="mt-1 flex items-center gap-2">
                          <p class="text-sm text-gray-600 dark:text-gray-400 font-mono">
                            {message.session_id}
                          </p>
                          <button
                            type="button"
                            phx-hook="CopyContent"
                            id={"copy-ws-session-id-#{message.id}"}
                            data-copy-text={message.session_id}
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy session ID to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                      </div>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Sequence:
                        </span>
                        <div class="mt-1">
                          <p class="text-sm text-gray-600 dark:text-gray-400">
                            #{message.sequence_number}
                          </p>
                        </div>
                      </div>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Message Type:
                        </span>
                        <div class="mt-1">
                          {render_message_type_badge(assigns, message.message_type)}
                        </div>
                      </div>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Opcode:
                        </span>
                        <div class="mt-1">
                          <p class="text-sm text-gray-600 dark:text-gray-400">
                            {message.opcode} ({format_opcode_description(message.opcode)})
                          </p>
                        </div>
                      </div>

                      <div>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Flags:
                        </span>
                        <div class="mt-1 flex gap-2">
                          <span
                            :if={message.is_masked}
                            class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200"
                          >
                            Masked
                          </span>
                          <span
                            :if={message.is_compressed}
                            class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-purple-100 text-purple-800 dark:bg-purple-900 dark:text-purple-200"
                          >
                            Compressed
                          </span>
                          <span
                            :if={message.is_fragmented}
                            class="inline-flex items-center px-2 py-0.5 rounded text-xs font-medium bg-orange-100 text-orange-800 dark:bg-orange-900 dark:text-orange-200"
                          >
                            Fragmented
                          </span>
                          <span
                            :if={
                              !message.is_masked && !message.is_compressed &&
                                !message.is_fragmented
                            }
                            class="text-sm text-gray-500 dark:text-gray-400"
                          >
                            None
                          </span>
                        </div>
                      </div>

                      <div :if={message.session}>
                        <div class="flex items-center justify-between mb-1">
                          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                            URL:
                          </span>
                        </div>
                        <div class="mt-1 flex items-center gap-2">
                          <p class="text-sm text-gray-600 dark:text-gray-400 font-mono break-all">
                            {format_session_url(message.session)}
                          </p>
                          <button
                            type="button"
                            phx-hook="CopyContent"
                            id={"copy-ws-url-#{message.id}"}
                            data-copy-text={format_session_url(message.session)}
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy URL to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                      </div>

                      <div :if={
                        message.session && message.session.query_params &&
                          map_size(message.session.query_params) > 0
                      }>
                        <div class="flex items-center justify-between">
                          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                            Query Parameters:
                          </span>
                          <button
                            type="button"
                            phx-hook="CopyContent"
                            id={"copy-ws-query-params-#{message.id}"}
                            data-copy-text={
                              format_query_params_for_copy(message.session.query_params)
                            }
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy all query parameters to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                        <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-48 overflow-y-auto">
                          <dl class="text-xs space-y-1">
                            <div
                              :for={{key, value} <- message.session.query_params}
                              class="flex items-start"
                            >
                              <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                                {key}:
                              </dt>
                              <dd class="text-gray-600 dark:text-gray-400 break-all flex-1">
                                {value}
                              </dd>
                            </div>
                          </dl>
                        </div>
                      </div>

                      <div :if={
                        message.session && message.session.headers &&
                          map_size(message.session.headers) > 0
                      }>
                        <div class="flex items-center justify-between">
                          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                            Headers:
                          </span>
                          <button
                            type="button"
                            phx-hook="CopyContent"
                            id={"copy-ws-headers-#{message.id}"}
                            data-copy-text={format_headers_for_copy(message.session.headers)}
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy all headers to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                        <div class="mt-1 bg-white dark:bg-gray-800 border border-gray-200 dark:border-gray-700 rounded p-3 max-h-48 overflow-y-auto">
                          <dl class="text-xs space-y-1">
                            <%= for {key, value} <- message.session.headers do %>
                              <%= if is_list(value) do %>
                                <%!-- Handle headers with multiple values --%>
                                <%= for single_value <- value do %>
                                  <div class="flex items-start">
                                    <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                                      {key}:
                                    </dt>
                                    <dd class="text-gray-600 dark:text-gray-400 break-all flex-1">
                                      {single_value}
                                    </dd>
                                  </div>
                                <% end %>
                              <% else %>
                                <%!-- Handle single value headers --%>
                                <div class="flex items-start">
                                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                                    {key}:
                                  </dt>
                                  <dd class="text-gray-600 dark:text-gray-400 break-all flex-1">
                                    {value}
                                  </dd>
                                </div>
                              <% end %>
                            <% end %>
                          </dl>
                        </div>
                      </div>
                    </div>
                    
    <!-- Right Column: Payload -->
                    <div class="space-y-4 w-full min-w-0">
                      <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">
                        Payload
                      </h4>

                      <div>
                        <div class="flex items-start justify-between mb-2">
                          <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                            Size: {format_bytes(message.payload_size)}
                          </span>
                          <button
                            phx-hook="CopyContent"
                            id={"copy-ws-payload-#{message.id}"}
                            data-container-id={"ws-payload-container-#{message.id}"}
                            class="inline-flex items-center p-1 text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-700 rounded transition-colors duration-150"
                            title="Copy payload to clipboard"
                          >
                            <.icon name="hero-clipboard-document" class="w-4 h-4" />
                          </button>
                        </div>
                        <div class="bg-white dark:bg-gray-800 rounded border border-gray-200 dark:border-gray-600 p-3">
                          <div
                            :if={message.is_truncated}
                            class="mb-2 text-xs text-amber-600 dark:text-amber-400"
                          >
                            ⚠️ Large payload truncated to 64KB - Original size: {format_bytes(
                              message.payload_size
                            )}
                          </div>
                          {render_payload_controls(assigns, message)}
                          <pre
                            id={"ws-payload-#{message.id}"}
                            phx-hook="BodyDisplay"
                            data-original-content={get_raw_payload(message)}
                            data-is-prettified={to_string(get_payload_info(message, :is_prettified))}
                            data-has-nested={to_string(get_payload_info(message, :has_nested))}
                            data-is-json={to_string(get_payload_info(message, :is_json))}
                            data-is-xml="false"
                            data-is-html="false"
                            data-record-id={message.id}
                            data-record-type="websocket_message"
                            data-target={@target}
                            class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono max-h-[70vh] overflow-y-auto"
                          ><%= format_full_payload(message) %></pre>
                        </div>
                      </div>
                      
    <!-- Metadata if present -->
                      <div :if={message.metadata && map_size(message.metadata) > 0}>
                        <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
                          Metadata:
                        </span>
                        <div class="mt-1 bg-white dark:bg-gray-800 rounded border border-gray-200 dark:border-gray-600 p-3">
                          <pre class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono"><%= format_metadata(
                              message.metadata
                            ) %></pre>
                        </div>
                      </div>
                    </div>
                  </div>
                </div>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
      
    <!-- Empty State -->
      <div :if={@displayed_count == 0} class="px-6 py-12 text-center">
        <p class="text-gray-500 dark:text-gray-400">
          No WebSocket messages found matching your filters.
        </p>
      </div>
    </div>
    """
  end

  # Helper functions

  defp format_timestamp(timestamp, timezone) do
    if timezone && timezone != "UTC" do
      case DateTime.shift_zone(timestamp, timezone) do
        {:ok, shifted} ->
          Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S.%f")
          |> String.slice(0..-5//1)

        {:error, _} ->
          Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S.%f")
          |> String.slice(0..-5//1)
      end
    else
      Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S.%f")
      |> String.slice(0..-5//1)
    end
  end

  defp get_timezone_abbreviation(timezone) do
    case DateTime.now(timezone) do
      {:ok, datetime} ->
        Calendar.strftime(datetime, "%Z")

      {:error, _} ->
        # Fallback to extracting city name if timezone lookup fails
        timezone
        |> String.split("/")
        |> List.last()
        |> String.replace("_", " ")
    end
  end

  defp get_session_url(message) do
    case message do
      %{session: %{upstream_url: url}} when is_binary(url) -> strip_query_params(url)
      _ -> "N/A"
    end
  end

  defp short_session_id(nil), do: "-"
  defp short_session_id(session_id) when is_binary(session_id), do: String.slice(session_id, 0, 8)

  defp strip_query_params(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [base_url, _query] -> base_url
      [base_url] -> base_url
    end
  end

  defp strip_query_params(_), do: ""

  defp render_direction_badge(assigns, direction) do
    case direction do
      "client_to_server" ->
        ~H"""
        <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200">
          <.icon name="hero-arrow-up" class="w-3 h-3 mr-1" /> Client → Server
        </span>
        """

      "server_to_client" ->
        ~H"""
        <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200">
          <.icon name="hero-arrow-down" class="w-3 h-3 mr-1" /> Server → Client
        </span>
        """

      _ ->
        ~H"""
        <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-gray-100 text-gray-800 dark:bg-gray-900 dark:text-gray-200">
          Unknown
        </span>
        """
    end
  end

  defp render_message_type_badge(assigns, message_type) do
    assigns =
      case message_type do
        "text" -> assign(assigns, color: "blue", label: "Text")
        "binary" -> assign(assigns, color: "purple", label: "Binary")
        "close" -> assign(assigns, color: "red", label: "Close")
        "ping" -> assign(assigns, color: "yellow", label: "Ping")
        "pong" -> assign(assigns, color: "yellow", label: "Pong")
        "continuation" -> assign(assigns, color: "gray", label: "Continuation")
        _ -> assign(assigns, color: "gray", label: message_type)
      end

    ~H"""
    <span class={"inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-#{@color}-100 text-#{@color}-800 dark:bg-#{@color}-900 dark:text-#{@color}-200"}>
      {@label}
    </span>
    """
  end

  defp format_bytes(nil), do: "0 B"
  defp format_bytes(0), do: "0 B"

  defp format_bytes(bytes) when is_integer(bytes) do
    cond do
      bytes < 1024 -> "#{bytes} B"
      bytes < 1024 * 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      bytes < 1024 * 1024 * 1024 -> "#{Float.round(bytes / (1024 * 1024), 2)} MB"
      true -> "#{Float.round(bytes / (1024 * 1024 * 1024), 2)} GB"
    end
  end

  defp format_payload_preview(nil), do: "-"
  defp format_payload_preview(""), do: "(empty)"

  defp format_payload_preview(preview) when is_binary(preview) do
    if String.printable?(preview) do
      preview
    else
      "[Binary data]"
    end
  end

  defp format_full_payload(message) do
    # Get full payload from proper storage fields
    payload =
      cond do
        message.payload_text -> message.payload_text
        message.payload_binary -> message.payload_binary
        true -> message.payload_preview
      end

    cond do
      is_nil(payload) ->
        "-"

      payload == "" ->
        "(empty)"

      String.printable?(payload) ->
        # Try to format as JSON (syntax highlighting done client-side)
        case JsonFormatter.prettify_json(payload) do
          {:ok, prettified} -> prettified
          :error -> payload
        end

      true ->
        "[Binary data: #{byte_size(payload)} bytes]"
    end
  end

  defp format_metadata(metadata) when is_map(metadata) do
    # Remove payload from metadata display (it's shown separately)
    metadata_without_payload = Map.delete(metadata, "payload")

    # Try to encode and prettify the metadata as JSON
    # Note: Syntax highlighting done client-side
    try do
      json_string = Jason.encode!(metadata_without_payload, pretty: true)

      case JsonFormatter.prettify_json(json_string) do
        {:ok, prettified} -> prettified
        :error -> json_string
      end
    rescue
      _ -> inspect(metadata_without_payload, pretty: true)
    end
  end

  defp format_opcode_description(opcode) do
    case opcode do
      0 -> "Continuation"
      1 -> "Text"
      2 -> "Binary"
      8 -> "Close"
      9 -> "Ping"
      10 -> "Pong"
      _ -> "Reserved/Unknown"
    end
  end

  defp format_session_url(session) do
    case URI.parse(session.upstream_url) do
      %URI{scheme: scheme, host: host, port: port, path: path} ->
        "#{scheme}://#{host}:#{port}#{path || "/"}"

      _ ->
        session.upstream_url
    end
  end

  defp render_payload_controls(assigns, message) do
    payload_info = get_payload_info(message)

    assigns =
      assigns
      |> assign(:message, message)
      |> assign(:is_json, payload_info.is_json)
      |> assign(:is_prettified, payload_info.is_prettified)
      |> assign(:has_nested, payload_info.has_nested)
      |> assign(:body_id, "ws-payload-#{message.id}")

    ~H"""
    <div :if={@is_json} class="mb-2 flex gap-2">
      <button
        :if={!@is_prettified}
        type="button"
        phx-click="prettify_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@message.id}
        phx-value-record-type="websocket_message"
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Prettify JSON"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Prettify
      </button>

      <button
        :if={@is_prettified}
        type="button"
        phx-click="show_raw_body"
        phx-target={@target}
        phx-value-body-id={@body_id}
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Show raw JSON"
      >
        <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" /> Raw
      </button>

      <button
        :if={@has_nested && @is_prettified}
        id={"expand-button-#{@body_id}"}
        type="button"
        phx-click="expand_nested_json"
        phx-target={@target}
        phx-value-body-id={@body_id}
        phx-value-record-id={@message.id}
        phx-value-record-type="websocket_message"
        class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
        title="Expand nested JSON strings"
      >
        <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" /> Expand nested
      </button>
    </div>
    """
  end

  defp get_raw_payload(message) do
    cond do
      message.payload_text -> message.payload_text
      message.payload_binary -> message.payload_binary
      true -> message.payload_preview || ""
    end
  end

  defp get_payload_info(message, key \\ nil) do
    payload = get_message_payload(message)
    info = analyze_payload(payload)
    if key, do: Map.get(info, key), else: info
  end

  defp get_message_payload(message) do
    message.payload_text || message.payload_binary || message.payload_preview
  end

  defp analyze_payload(nil), do: build_payload_info(nil, false, false)
  defp analyze_payload(""), do: build_payload_info("", false, false)

  defp analyze_payload(payload) do
    if String.printable?(payload) do
      analyze_printable_payload(payload)
    else
      build_payload_info(payload, false, false)
    end
  end

  defp analyze_printable_payload(payload) do
    case Jason.decode(payload) do
      {:ok, json} ->
        has_nested = JsonFormatter.has_nested_json?(json)
        build_payload_info(payload, true, has_nested)

      {:error, _} ->
        build_payload_info(payload, false, false)
    end
  end

  defp build_payload_info(payload, is_json, has_nested) do
    %{
      is_json: is_json,
      is_prettified: is_json,
      has_nested: has_nested,
      raw_payload: payload
    }
  end

  defp format_query_params_for_copy(params) when is_map(params) do
    Enum.map_join(params, "\n", fn {key, value} -> "#{key}=#{value}" end)
  end

  defp format_query_params_for_copy(_), do: ""

  defp format_headers_for_copy(headers) when is_map(headers) do
    Enum.map_join(headers, "\n", fn
      {key, value} when is_list(value) ->
        # For headers with multiple values, format each on its own line
        Enum.map_join(value, "\n", fn v -> "#{key}: #{v}" end)

      {key, value} ->
        "#{key}: #{value}"
    end)
  end

  defp format_headers_for_copy(_), do: ""
end
