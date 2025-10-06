defmodule ReactiveProxyWeb.Components.WebSocketMessageComponents do
  @moduledoc """
  Shared components for displaying WebSocket messages.
  Used by ProxyMonitorLive to display and filter WebSocket messages across sessions.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  require Logger

  use ReactiveProxyWeb.Components.MishkaComponents
  alias ReactiveProxyWeb.Components.JsonFormatter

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

  def websocket_message_table(assigns) do
    ~H"""
    <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
      <div class="overflow-x-auto">
        <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
          <thead class="bg-gray-100 dark:bg-gray-700/90 border-b-2 border-gray-300 dark:border-gray-500">
            <tr>
              <th class="w-48 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Timestamp
                <span :if={@timezone != "UTC"} class="text-gray-400 normal-case">
                  ({get_timezone_abbreviation(@timezone)})
                </span>
              </th>
              <th class="w-32 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                URL
              </th>
              <th class="w-32 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Direction
              </th>
              <th class="w-28 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Type
              </th>
              <th class="w-24 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Size
              </th>
              <th class="w-24 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Sequence
              </th>
              <th class="min-w-0 px-6 py-4 text-left text-xs font-semibold text-gray-700 dark:text-gray-100 uppercase tracking-wider">
                Payload Preview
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
              <td colspan="7" class="p-0">
                <!-- Main row content using table layout for perfect alignment -->
                <div class="main-row-content table table-fixed w-full cursor-pointer">
                  <div class="table-cell w-48 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300 align-middle">
                    {format_timestamp(message.timestamp, @timezone)}
                  </div>
                  <div class="table-cell w-32 px-6 py-4 text-sm text-gray-900 dark:text-white font-mono align-middle">
                    <div class="truncate max-w-xs">
                      <span class="cursor-help" title={get_session_url(message)}>
                        {get_session_url(message)}
                      </span>
                    </div>
                  </div>
                  <div class="table-cell w-32 px-6 py-4 whitespace-nowrap text-sm align-middle">
                    {render_direction_badge(assigns, message.direction)}
                  </div>
                  <div class="table-cell w-28 px-6 py-4 whitespace-nowrap text-sm align-middle">
                    {render_message_type_badge(assigns, message.message_type)}
                  </div>
                  <div class="table-cell w-24 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300 align-middle">
                    {format_bytes(message.payload_size)}
                  </div>
                  <div class="table-cell w-24 px-6 py-4 whitespace-nowrap text-sm text-gray-600 dark:text-gray-300 align-middle">
                    #{message.sequence_number}
                  </div>
                  <div class="table-cell min-w-0 px-6 py-4 text-sm text-gray-600 dark:text-gray-300 truncate align-middle">
                    {format_payload_preview(message.payload_preview)}
                  </div>
                </div>
                
    <!-- Expanded details section (shown when expanded) -->
                <div
                  class="row-details px-6 pb-4 border-t border-gray-200 dark:border-gray-600 bg-gray-50 dark:bg-gray-700"
                  style="display: none;"
                >
                  <div class="grid grid-cols-1 lg:grid-cols-2 gap-6 mt-4">
                    <!-- Left Column: Message Details -->
                    <div class="space-y-4">
                      <div>
                        <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-200 mb-2">
                          Message Details
                        </h4>
                        <dl class="space-y-2">
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Message ID:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 font-mono">
                              {message.id}
                            </dd>
                          </div>
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Session ID:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 font-mono">
                              {message.session_id}
                            </dd>
                          </div>
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Sequence:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100">
                              #{message.sequence_number}
                            </dd>
                          </div>
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Opcode:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100">
                              {message.opcode} ({format_opcode_description(message.opcode)})
                            </dd>
                          </div>
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Flags:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 flex gap-2">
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
                                class="text-gray-500 dark:text-gray-400"
                              >
                                None
                              </span>
                            </dd>
                          </div>
                        </dl>
                      </div>
                      
    <!-- Session Details -->
                      <div :if={message.session}>
                        <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-200 mb-2">
                          Session Details
                        </h4>
                        <dl class="space-y-2">
                          <div class="flex items-start">
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              URL:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100 font-mono break-all">
                              {format_session_url(message.session)}
                            </dd>
                          </div>
                          <div
                            :if={
                              message.session.query_params &&
                                map_size(message.session.query_params) > 0
                            }
                            class="flex items-start"
                          >
                            <dt class="text-sm font-medium text-gray-600 dark:text-gray-400 w-32">
                              Query Params:
                            </dt>
                            <dd class="text-sm text-gray-900 dark:text-gray-100">
                              <div
                                :for={{key, value} <- message.session.query_params}
                                class="font-mono"
                              >
                                <span class="text-gray-600 dark:text-gray-400">{key}:</span> {value}
                              </div>
                            </dd>
                          </div>
                        </dl>
                      </div>
                    </div>
                    
    <!-- Right Column: Payload -->
                    <div class="space-y-4">
                      <div>
                        <div class="flex items-center justify-between mb-2">
                          <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-200">
                            Payload ({format_bytes(message.payload_size)})
                          </h4>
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
                            data-record-id={message.id}
                            data-record-type="websocket_message"
                            class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono max-h-64 overflow-y-auto"
                          ><%= format_full_payload(message) %></pre>
                        </div>
                      </div>
                      
    <!-- Metadata if present -->
                      <div :if={message.metadata && map_size(message.metadata) > 0}>
                        <h4 class="text-sm font-semibold text-gray-700 dark:text-gray-200 mb-2">
                          Metadata
                        </h4>
                        <div class="bg-white dark:bg-gray-800 rounded border border-gray-200 dark:border-gray-600 p-3">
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
    case timezone do
      "America/New_York" -> "ET"
      "America/Chicago" -> "CT"
      "America/Denver" -> "MT"
      "America/Los_Angeles" -> "PT"
      "Europe/London" -> "GMT"
      "Europe/Paris" -> "CET"
      "Asia/Tokyo" -> "JST"
      "UTC" -> "UTC"
      _ -> String.slice(timezone, 0..2)
    end
  end

  defp format_session_id(session_id) when is_binary(session_id) do
    String.slice(session_id, 0, 8) <> "..."
  end

  defp format_session_id(_), do: "N/A"

  defp get_session_url(message) do
    case message do
      %{session: %{url: url}} when is_binary(url) -> url
      _ -> "N/A"
    end
  end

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
        # Try to format as JSON with colorization
        case JsonFormatter.prettify_json_colored(payload) do
          {:ok, colorized} -> Phoenix.HTML.raw(colorized)
          :error -> payload
        end

      true ->
        "[Binary data: #{byte_size(payload)} bytes]"
    end
  end

  defp format_metadata(metadata) when is_map(metadata) do
    # Remove payload from metadata display (it's shown separately)
    metadata_without_payload = Map.delete(metadata, "payload")

    # Try to encode and colorize the metadata as JSON
    try do
      json_string = Jason.encode!(metadata_without_payload, pretty: true)

      case JsonFormatter.prettify_json_colored(json_string) do
        {:ok, colorized} -> Phoenix.HTML.raw(colorized)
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
    # Get full payload from proper storage fields
    payload =
      cond do
        message.payload_text -> message.payload_text
        message.payload_binary -> message.payload_binary
        true -> message.payload_preview
      end

    info =
      cond do
        is_nil(payload) or payload == "" ->
          %{is_json: false, is_prettified: false, has_nested: false, raw_payload: payload}

        String.printable?(payload) ->
          is_json =
            case Jason.decode(payload) do
              {:ok, _} -> true
              {:error, _} -> false
            end

          has_nested =
            if is_json do
              case Jason.decode(payload) do
                {:ok, json} -> JsonFormatter.has_nested_json?(json)
                _ -> false
              end
            else
              false
            end

          # Prettify by default if it's JSON
          is_prettified = is_json

          %{
            is_json: is_json,
            is_prettified: is_prettified,
            has_nested: has_nested,
            raw_payload: payload
          }

        true ->
          %{is_json: false, is_prettified: false, has_nested: false, raw_payload: payload}
      end

    if key, do: Map.get(info, key), else: info
  end
end
