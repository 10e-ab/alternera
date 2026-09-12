defmodule ReactiveProxyWeb.Components.WebSocketMessageComponents do
  @moduledoc """
  Shared components for displaying WebSocket messages.
  Used by ProxyMonitorLive to display and filter WebSocket messages across sessions.
  """
  use Phoenix.Component
  use Gettext, backend: ReactiveProxyWeb.Gettext

  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  import ReactiveProxyWeb.Components.ReactiveDetailsView
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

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

  attr :expanded_rows, :any,
    default: nil,
    doc: "MapSet of expanded row IDs for server-side expansion tracking"

  def websocket_message_table(assigns) do
    ~H"""
    <.reactive_expandable_table
      id={@id}
      rows={@stream}
      row_id={fn message -> message.id end}
      empty_message="No WebSocket messages found matching your filters."
      timezone={@timezone}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
    >
      <:col label="Timestamp" class="hidden sm:block w-60" type="datetime" field={:timestamp}></:col>
      <:col :let={message} label="URL">
        <div class="truncate font-mono">
          <%!-- Tooltip filled in from the element's own text on first hover
                (the title-from-text listener in app.js). As a `title` the URL
                travelled twice per inserted row, and this is the highest-volume
                stream in the monitor. --%>
          <span class="cursor-help" data-title-from-text>
            {get_session_url(message)}
          </span>
        </div>
      </:col>
      <:col :let={message} label="Direction" class="w-42">
        {render_direction_badge(assigns, message.direction)}
      </:col>
      <:col :let={message} label="Size" class="hidden md:block w-24">
        {format_bytes(message.payload_size)}
      </:col>
      <:col :let={message} label="Session" class="hidden lg:block w-24">
        <span class="cursor-help font-mono" title={message.session_id}>
          {short_session_id(message.session_id)}
        </span>
      </:col>
      <:col :let={message} label="Seq" class="hidden xl:block w-20">
        #{message.sequence_number}
      </:col>
      <:col :let={message} label="Payload Preview">
        <div class="truncate">
          {format_payload_preview(message.payload_preview)}
        </div>
      </:col>
      <:expanded :let={message}>
        <%= if Map.get(message, :expanded, false) do %>
          <.details_grid>
            <%!-- Left Column: Message Details --%>
            <.details_section title="Message Details" id={"ws-details-#{message.id}"}>
              <.details_field
                label="Message ID"
                value={message.id}
                id={"copy-ws-message-id-#{message.id}"}
                monospace
                copy
              />

              <.details_field
                label="Session ID"
                value={message.session_id}
                id={"copy-ws-session-id-#{message.id}"}
                monospace
                copy
              />

              <.details_field
                label={"Timestamp (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
                value={FormatHelpers.format_timestamp(message.timestamp, @timezone)}
                monospace
              />

              <.details_field label="Sequence" value={"##{message.sequence_number}"} />

              <.details_field label="Direction">
                {render_direction_badge(assigns, message.direction)}
              </.details_field>

              <.details_field label="Message Type">
                {render_message_type_badge(assigns, message.message_type)}
              </.details_field>

              <.details_field
                label="Opcode"
                value={"#{message.opcode} (#{format_opcode_description(message.opcode)})"}
              />

              <.details_field label="Flags">
                <div class="flex gap-2">
                  <.details_badge :if={message.is_masked} value="Masked" color="blue" />
                  <.details_badge :if={message.is_compressed} value="Compressed" color="purple" />
                  <.details_badge :if={message.is_fragmented} value="Fragmented" color="orange" />
                  <span
                    :if={!message.is_masked && !message.is_compressed && !message.is_fragmented}
                    class="text-sm text-gray-500 dark:text-gray-300"
                  >
                    None
                  </span>
                </div>
              </.details_field>

              <.details_field
                :if={message.session}
                label="URL"
                value={format_session_url(message.session)}
                id={"copy-ws-url-#{message.id}"}
                monospace
                break_all
                copy
              />

              <.details_kv_list
                :if={
                  message.session && message.session.query_params &&
                    map_size(message.session.query_params) > 0
                }
                items={message.session.query_params}
                id={"ws-query-params-#{message.id}"}
                label="Query Parameters"
                format_for_copy={&format_query_params_for_copy/1}
              />

              <.details_kv_list
                :if={
                  message.session && message.session.headers &&
                    map_size(message.session.headers) > 0
                }
                items={message.session.headers}
                id={"ws-headers-#{message.id}"}
                label="Headers"
                format_for_copy={&format_headers_for_copy/1}
              />
            </.details_section>

            <%!-- Right Column: Payload --%>
            <.details_section title="Payload">
              <.details_block
                label="Size"
                id={"ws-payload-container-#{message.id}"}
                info={format_bytes(message.payload_size)}
                copy
                warning={
                  if(message.is_truncated,
                    do:
                      "Large payload truncated to 64KB - Original size: #{format_bytes(message.payload_size)}"
                  )
                }
              >
                <:controls>
                  <.details_body_controls
                    body_id={"ws-payload-#{message.id}"}
                    record_id={message.id}
                    record_type="websocket_message"
                    is_json={get_payload_info(message, :is_json)}
                    is_prettified={get_payload_info(message, :is_prettified)}
                    has_nested={get_payload_info(message, :has_nested)}
                    target={@target}
                  />
                </:controls>
                <.details_body_display
                  id={"ws-payload-#{message.id}"}
                  content={format_full_payload(message)}
                  record_id={message.id}
                  record_type="websocket_message"
                  is_json={get_payload_info(message, :is_json)}
                  is_prettified={get_payload_info(message, :is_prettified)}
                  has_nested={get_payload_info(message, :has_nested)}
                  target={@target}
                />
              </.details_block>

              <%!-- Metadata if present --%>
              <.details_collapsible
                :if={message.metadata && map_size(message.metadata) > 0}
                title="Metadata"
                id={"ws-metadata-#{message.id}"}
                copy_text={format_metadata(message.metadata)}
              >
                <pre class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono"><%= format_metadata(message.metadata) %></pre>
              </.details_collapsible>
            </.details_section>
          </.details_grid>
        <% else %>
          <div class="flex items-center justify-center py-8">
            <svg
              class="animate-spin h-6 w-6 text-blue-500 mr-3"
              xmlns="http://www.w3.org/2000/svg"
              fill="none"
              viewBox="0 0 24 24"
            >
              <circle
                class="opacity-25"
                cx="12"
                cy="12"
                r="10"
                stroke="currentColor"
                stroke-width="4"
              />
              <path
                class="opacity-75"
                fill="currentColor"
                d="M4 12a8 8 0 018-8V0C5.373 0 0 5.373 0 12h4zm2 5.291A7.962 7.962 0 014 12H0c0 3.042 1.135 5.824 3 7.938l3-2.647z"
              />
            </svg>
            <span class="text-sm text-gray-500 dark:text-gray-300">Loading details...</span>
          </div>
        <% end %>
      </:expanded>
    </.reactive_expandable_table>
    """
  end

  # Helper functions

  defp get_session_url(message) do
    case message do
      %{session: %{upstream_url: url}} when is_binary(url) ->
        strip_query_params(url)

      %{_cached_session_url: url} when is_binary(url) ->
        strip_query_params(url)

      _ ->
        "N/A"
    end
  end

  defp short_session_id(nil), do: "-"

  # Show the TAIL of the id. Session ids are UUIDv7, whose leading characters are
  # the connect timestamp: the sockets a browser opens together (an app socket
  # and a live-reload socket, say) are byte-identical for the first 8 characters,
  # so a leading slice renders two distinct sessions as one.
  defp short_session_id(session_id) when is_binary(session_id) do
    case String.length(session_id) do
      len when len > 8 -> String.slice(session_id, len - 8, 8)
      _ -> session_id
    end
  end

  defp strip_query_params(url) when is_binary(url) do
    case String.split(url, "?", parts: 2) do
      [base_url, _query] -> base_url
      [base_url] -> base_url
    end
  end

  # The arrows are written out rather than <.icon>, which builds
  # class={[@name, @class]} at runtime: that makes it a dynamic, and change
  # tracking is off inside a stream, so the same string travelled with every
  # inserted row of the monitor's highest-volume table.
  defp render_direction_badge(assigns, direction) do
    case direction do
      "client_to_server" ->
        ~H"""
        <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-blue-100 text-blue-800 dark:bg-blue-900 dark:text-blue-200">
          <span class="hero-arrow-up w-3 h-3 mr-1" /> Client → Server
        </span>
        """

      "server_to_client" ->
        ~H"""
        <span class="inline-flex items-center px-2 py-1 rounded-full text-xs font-medium bg-green-100 text-green-800 dark:bg-green-900 dark:text-green-200">
          <span class="hero-arrow-down w-3 h-3 mr-1" /> Server → Client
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
    %URI{scheme: scheme, host: host, port: port, path: path} = URI.parse(session.upstream_url)
    "#{scheme}://#{host}:#{port}#{path || "/"}"
  end

  defp get_payload_info(message, key) do
    payload = get_message_payload(message)
    info = analyze_payload(payload)
    Map.get(info, key)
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
