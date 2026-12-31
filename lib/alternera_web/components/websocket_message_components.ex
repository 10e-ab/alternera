defmodule AlterneraWeb.Components.WebSocketMessageComponents do
  @moduledoc """
  Shared components for displaying WebSocket messages.

  Used by the monitor's WebSocket Messages tab and by the Search page's
  WebSocket target. The table renders rows from the fields
  `AlterneraWeb.Live.Shared.WebSocketMessageLoader.base_fields/0`
  selects; `websocket_message_details/1` renders the expanded panel from the
  loader's `load_expanded/3` result and shows a spinner until it arrives.
  """
  use Phoenix.Component
  use Gettext, backend: AlterneraWeb.Gettext

  import AlterneraWeb.Components.AlterneraExpandableTable
  import AlterneraWeb.Components.AlterneraDetailsView
  alias AlterneraWeb.Components.EditorFind
  alias AlterneraWeb.Components.HttpExchangeComponents
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  import AlterneraWeb.ProxyMonitor.Shared.FormatHelpers, only: [format_bytes: 1]

  @doc """
  Renders a table of WebSocket messages with expandable rows.

  Sorting is opt-in: without a `sort_event` the Timestamp, Direction and
  Size headers render as plain labels, exactly as the monitor shows them.
  With one, they become sortable and the `sort_*` attrs are forwarded to
  `alternera_expandable_table/1` as `http_exchange_table/1` does.

  ## Attributes
  - `stream` - The WebSocket messages stream
  - `timezone` - Timezone for timestamp formatting
  - `displayed_count` - Number of items displayed
  - `id` - Optional table ID
  - `empty_message` - Text shown when the stream is empty
  - `sort_field`, `sort_direction`, `sort_event`, `sort_restricted`,
    `unrestricted_sort_fields` - see `alternera_expandable_table/1`
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :stream, :any, required: true
  attr :timezone, :string, default: "UTC"
  attr :displayed_count, :integer, default: 0
  attr :id, :string, default: "ws-messages-stream"
  attr :empty_message, :string, default: "No WebSocket messages found matching your filters."
  attr :sort_field, :atom, default: :id
  attr :sort_direction, :atom, default: :desc
  attr :sort_event, :string, default: nil
  attr :sort_restricted, :boolean, default: false
  attr :unrestricted_sort_fields, :list, default: [:id]

  attr :target, :any,
    default: nil,
    doc: "Target for action events (e.g., @myself for LiveComponent)"

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  attr :expanded_rows, :any,
    default: nil,
    doc: "MapSet of expanded row IDs for server-side expansion tracking"

  attr :table_layout, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`alternera_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`AlterneraWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  def websocket_message_table(assigns) do
    ~H"""
    <.alternera_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@id}
      rows={@stream}
      row_id={fn message -> message.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
    >
      <:col label="Timestamp" class="hidden sm:block w-60" type="datetime" field={:timestamp} sortable>
      </:col>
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
      <:col :let={message} label="Direction" class="w-42" field={:direction} sortable>
        {render_direction_badge(assigns, message.direction)}
      </:col>
      <:col :let={message} label="Size" class="hidden md:block w-24" field={:payload_size} sortable>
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
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <AlterneraWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:expanded :let={message}>
        <.websocket_message_details
          dom_prefix={@dom_prefix}
          message={message}
          timezone={@timezone}
          target={@target}
          peek={@peek}
        />
      </:expanded>
    </.alternera_expandable_table>
    """
  end

  @doc """
  The expanded panel of a WebSocket message: message details on the left,
  the payload (with the raw/prettify/expand controls) and metadata on the
  right.

  Renders a spinner until the message carries `expanded: true`, which is
  what `WebSocketMessageLoader.load_expanded/3` sets once the detail fields
  are loaded; a row fresh from the list query has no `:opcode` or
  `:payload_text` to show.
  """
  attr :dom_prefix, :string,
    default: "",
    doc: "goes before every DOM id, for a second one on the page"

  attr :message, :map, required: true
  attr :timezone, :string, default: "UTC"

  attr :peek, :map,
    default: nil,
    doc: """
    `t:AlterneraWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  attr :target, :any,
    default: nil,
    doc: "Target for the payload control events (e.g., @myself for LiveComponent)"

  def websocket_message_details(assigns) do
    ref = MaskedValue.peek_ref("wsm", assigns.message.id, assigns.message.id, "payload")

    {payload_peek, shown} =
      case peek_payload(assigns.message, assigns.peek, ref) do
        {:shown, stored} -> {:shown, Map.put(assigns.message, :payload_text, stored)}
        state -> {state, assigns.message}
      end

    assigns =
      assigns
      |> assign(:payload_ref, ref)
      |> assign(:payload_peek, payload_peek)
      |> assign(:shown, shown)

    ~H"""
    <%= if Map.get(@message, :expanded, false) do %>
      <.details_grid>
        <%!-- Left Column: Message Details --%>
        <.details_section title="Message Details" id={"#{@dom_prefix}ws-details-#{@message.id}"}>
          <.details_field
            label="Message ID"
            value={@message.id}
            id={"#{@dom_prefix}copy-ws-message-id-#{@message.id}"}
            monospace
            copy
          />

          <.details_field
            label="Session ID"
            value={@message.session_id}
            id={"#{@dom_prefix}copy-ws-session-id-#{@message.id}"}
            monospace
            copy
          />

          <.details_field
            label={"Timestamp (#{FormatHelpers.get_timezone_abbreviation(@timezone)})"}
            value={FormatHelpers.format_timestamp(@message.timestamp, @timezone)}
            monospace
          />

          <.details_field label="Sequence" value={"##{@message.sequence_number}"} />

          <.details_field label="Direction">
            <.websocket_direction_badge direction={@message.direction} />
          </.details_field>

          <.details_field label="Message Type">
            {render_message_type_badge(assigns, @message.message_type)}
          </.details_field>

          <.details_field
            label="Opcode"
            value={"#{@message.opcode} (#{format_opcode_description(@message.opcode)})"}
          />

          <.details_field label="Flags">
            <div class="flex gap-2">
              <.details_badge :if={@message.is_masked} value="Masked" color="blue" />
              <.details_badge :if={@message.is_compressed} value="Compressed" color="purple" />
              <.details_badge :if={@message.is_fragmented} value="Fragmented" color="orange" />
              <span
                :if={!@message.is_masked && !@message.is_compressed && !@message.is_fragmented}
                class="text-sm text-gray-500 dark:text-gray-300"
              >
                None
              </span>
            </div>
          </.details_field>

          <.details_field
            :if={@message.session}
            label="URL"
            value={format_session_url(@message.session)}
            id={"#{@dom_prefix}copy-ws-url-#{@message.id}"}
            monospace
            break_all
            copy
          />

          <.details_kv_list
            :if={
              @message.session && @message.session.query_params &&
                map_size(@message.session.query_params) > 0
            }
            items={@message.session.query_params}
            value_class_fn={&HttpExchangeComponents.masked_value_class/1}
            peek={@peek}
            peek_ref={@peek && session_peek_ref(@message, "query_param")}
            id={"#{@dom_prefix}ws-query-params-#{@message.id}"}
            label="Query Parameters"
            copy_pair_sep="="
            copy_line_sep="&"
          />

          <.details_kv_list
            :if={
              @message.session && @message.session.headers &&
                map_size(@message.session.headers) > 0
            }
            items={@message.session.headers}
            value_class_fn={&HttpExchangeComponents.masked_value_class/1}
            peek={@peek}
            peek_ref={@peek && session_peek_ref(@message, "header")}
            id={"#{@dom_prefix}ws-headers-#{@message.id}"}
            label="Headers"
          />
        </.details_section>

        <%!-- Right Column: Payload --%>
        <.details_section title="Payload">
          <.details_block
            label="Size"
            id={"#{@dom_prefix}ws-payload-container-#{@message.id}"}
            info={format_bytes(@message.payload_size)}
            copy
            warning={
              if(@message.is_truncated,
                do:
                  "Large payload truncated to 64KB - Original size: #{format_bytes(@message.payload_size)}"
              )
            }
          >
            <:controls>
              <div class="flex items-start gap-2">
                <MaskedValue.peek_button
                  :if={@payload_peek != :none}
                  id={"#{@dom_prefix}peek-ws-payload-#{@message.id}"}
                  ref={@payload_ref}
                  shown={@payload_peek == :shown}
                  target={@peek.target}
                  class="mb-2"
                />
                <.details_body_controls
                  body_id={"#{@dom_prefix}ws-payload-#{@message.id}"}
                  record_id={@message.id}
                  record_type="websocket_message"
                  is_json={get_payload_info(@shown, :is_json)}
                  is_prettified={get_payload_info(@shown, :is_prettified)}
                  has_nested={get_payload_info(@shown, :has_nested)}
                  target={@target}
                />
                <%!-- Marks every match in the payload as shown (the
                  EditorFind hook in its text mode). --%>
                <EditorFind.editor_find
                  id={"#{@dom_prefix}ws-payload-#{@message.id}-find"}
                  target_id={"#{@dom_prefix}ws-payload-#{@message.id}"}
                  mode="text"
                  placeholder="Find in payload"
                  input_class="w-44"
                  class="ml-auto mb-2"
                />
              </div>
            </:controls>
            <.details_body_display
              id={"#{@dom_prefix}ws-payload-#{@message.id}"}
              content={format_full_payload(@shown)}
              record_id={@message.id}
              record_type="websocket_message"
              is_json={get_payload_info(@shown, :is_json)}
              is_prettified={get_payload_info(@shown, :is_prettified)}
              has_nested={get_payload_info(@shown, :has_nested)}
              target={@target}
            />
          </.details_block>

          <%!-- Metadata if present --%>
          <.details_collapsible
            :if={@message.metadata && map_size(@message.metadata) > 0}
            title="Metadata"
            id={"#{@dom_prefix}ws-metadata-#{@message.id}"}
            copy_text={format_metadata(@message.metadata)}
          >
            <pre class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono"><%= format_metadata(@message.metadata) %></pre>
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
    """
  end

  @doc """
  The direction badge of a message (`"client_to_server"`,
  `"server_to_client"`, anything else renders "Unknown").

  The table's own Direction column calls the underlying `render_direction_badge/2`
  directly, since that column sits inside the stream; use this component
  from any other template.
  """
  attr :direction, :string, required: true

  def websocket_direction_badge(assigns) do
    render_direction_badge(assigns, assigns.direction)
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

  @doc """
  The last 8 characters of a session id, for the Session column.

  Shows the TAIL of the id. Session ids are UUIDv7, whose leading characters
  are the connect timestamp: the sockets a browser opens together (an app
  socket and a live-reload socket, say) are byte-identical for the first 8
  characters, so a leading slice renders two distinct sessions as one.
  `nil` renders as `"-"`.
  """
  @spec short_session_id(String.t() | nil) :: String.t()
  def short_session_id(nil), do: "-"

  def short_session_id(session_id) when is_binary(session_id) do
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
  # The arrow is written out rather than <.icon>, which builds class={[@name,
  # @class]} at runtime. That makes it a dynamic, and with change tracking off
  # inside a stream this identical string is re-sent for every message row. As
  # a literal it is a template static shared across the whole diff. See the
  # icon carve-out in CLAUDE.md.
  defp render_direction_badge(assigns, direction) do
    case direction do
      "client_to_server" ->
        ~H"""
        <span class="alternera-pill alternera-pill-round alternera-pill-blue">
          <span class="hero-arrow-up w-3 h-3 mr-1" /> Client → Server
        </span>
        """

      "server_to_client" ->
        ~H"""
        <span class="alternera-pill alternera-pill-round alternera-pill-green">
          <span class="hero-arrow-down w-3 h-3 mr-1" /> Server → Client
        </span>
        """

      _ ->
        ~H"""
        <span class="alternera-pill alternera-pill-round alternera-pill-gray">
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

  defp format_payload_preview(nil), do: "-"
  defp format_payload_preview(""), do: "(empty)"

  defp format_payload_preview(preview) when is_binary(preview) do
    if String.printable?(preview) do
      preview
    else
      "[Binary data]"
    end
  end

  # The refs of the masked values a message's panel shows: the row is the
  # message, the record the message itself or its session.
  defp session_peek_ref(message, field),
    do: MaskedValue.peek_ref("wss", message.id, message.session_id, field)

  # `{payload_peek, shown}`: whether the payload gets a peek button (`:none`,
  # `:masked`, `:shown`) and the message as the payload pane draws it, which
  # carries the stored payload only while the page holds it for this ref.
  # The row in the stream is masked either way.
  defp peek_payload(_message, nil, _ref), do: :none

  defp peek_payload(message, peek, ref) do
    case MaskedValue.peeked(peek, ref) do
      {:ok, stored} when is_binary(stored) ->
        {:shown, stored}

      _not_peeked ->
        if MaskedValue.contains_token?(get_message_payload(message)),
          do: :masked,
          else: :none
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
end
