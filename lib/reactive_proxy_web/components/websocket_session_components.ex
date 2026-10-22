defmodule ReactiveProxyWeb.Components.WebSocketSessionComponents do
  @moduledoc """
  Shared components for displaying WebSocket sessions.

  Used by the monitor's WebSocket Sessions tab and by the Search page's
  WebSocket Sessions target. The table renders a row from the session's
  scalar columns; `websocket_session_details/1` is the expanded panel,
  which also reads the headers, query parameters and metadata.

  `actions` decides what the expanded panel's two buttons do. The monitor
  handles **Show** (the inbound connection) and **View Messages** as its own
  events; a page without those handlers passes `actions={false}`, which
  drops **Show** and turns **View Messages** into a link to the Search
  page's WebSocket Messages type, filtered to the session over the span it
  was open.
  """
  use Phoenix.Component

  import ReactiveProxyWeb.CoreComponents, only: [icon: 1]
  import ReactiveProxyWeb.Components.ReactiveExpandableTable
  import ReactiveProxyWeb.Components.ReactiveDetailsView
  import ReactiveProxyWeb.ProxyMonitor.Shared.FormatHelpers

  alias ReactiveProxyWeb.Components.HttpExchangeComponents
  alias ReactiveProxyWeb.Components.MaskedValue
  alias ReactiveProxyWeb.Search.SpanLink

  @doc """
  A table of WebSocket sessions with expandable rows.

  Sorting is opt-in: without a `sort_event` the Connected At, Status and
  Upstream Host headers render as plain labels, as the monitor shows them.
  """
  attr :stream, :any, required: true
  attr :id, :string, default: "websocket-sessions-stream"
  attr :timezone, :string, default: "UTC"
  attr :empty_message, :string, default: "No WebSocket sessions found"
  attr :sort_field, :atom, default: :id
  attr :sort_direction, :atom, default: :desc
  attr :sort_event, :string, default: nil
  attr :sort_restricted, :boolean, default: false
  attr :unrestricted_sort_fields, :list, default: [:id]
  attr :target, :any, default: nil, doc: "phx-target for the row and panel events"
  attr :expanded_rows, :any, default: nil, doc: "MapSet of expanded row ids"

  attr :peek, :map,
    default: nil,
    doc: """
    `t:ReactiveProxyWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  attr :actions, :boolean,
    default: true,
    doc: "Whether the panel's buttons are the monitor's events (see the moduledoc)"

  attr :table_layout, :string,
    default: nil,
    doc: "`reactive_expandable_table/1`'s `layout`: the Search page's table layout, as JSON"

  attr :column_widths_event, :string,
    default: nil,
    doc: "`reactive_expandable_table/1`'s `widths_event`"

  attr :extra_columns, :list,
    default: [],
    doc:
      "The Search page's extra columns (`ReactiveProxyWeb.Search.ExtraColumns`), hidden until a table layout shows them"

  def websocket_session_table(assigns) do
    ~H"""
    <.reactive_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@id}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      expand_target={@target}
      rows={@stream}
      row_id={fn session -> session.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event={@sort_event}
      sort_target={@target}
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={@unrestricted_sort_fields}
    >
      <:col
        label="Connected At"
        class="hidden sm:block w-60"
        type="datetime"
        field={:connected_at}
        sortable
      >
      </:col>
      <:col :let={session} label="URL">
        <div class="truncate font-mono">
          <span class="cursor-help" title={session.upstream_url}>
            {strip_query_params(session.upstream_url)}
          </span>
        </div>
      </:col>
      <:col :let={session} label="Status" class="w-40" field={:status} sortable>
        <.websocket_session_status_badge status={session.status} />
      </:col>
      <:col
        :let={session}
        label="Upstream Host"
        class="hidden lg:block w-48"
        field={:upstream_host}
        sortable
      >
        <div class="truncate" data-title-from-text>
          {session.upstream_host}:{session.upstream_port}
        </div>
      </:col>
      <:col :let={session} label="Duration" class="hidden md:block w-32">
        {format_duration(session)}
      </:col>
      <:col :let={session} label="Messages" class="hidden lg:block w-40">
        ↑ {session.messages_sent} ↓ {session.messages_received}
      </:col>
      <:col :let={session} label="Bytes" class="hidden xl:block w-40">
        ↑ {format_bytes(session.bytes_sent)} ↓ {format_bytes(session.bytes_received)}
      </:col>
      <:col
        :let={row}
        :for={extra <- @extra_columns}
        label={extra.label}
        class={extra.class}
        field={extra.field}
        sortable={extra.sortable}
      >
        <ReactiveProxyWeb.Search.ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:expanded :let={session}>
        <.websocket_session_details
          session={session}
          timezone={@timezone}
          target={@target}
          actions={@actions}
          peek={@peek}
        />
      </:expanded>
    </.reactive_expandable_table>
    """
  end

  @doc "The expanded details of one session."
  attr :session, :map, required: true
  attr :timezone, :string, default: "UTC"
  attr :target, :any, default: nil
  attr :actions, :boolean, default: true

  attr :peek, :map,
    default: nil,
    doc: """
    `t:ReactiveProxyWeb.Components.MaskedValue.peek/0` for a viewer who may
    look at masked values; nil renders no peek button.
    """

  def websocket_session_details(assigns) do
    assigns = assign_url_peek(assigns)

    ~H"""
    <div id={"ws-session-details-#{@session.id}"}>
      <.details_grid>
        <%!-- Left Column: Session Details --%>
        <.details_section title="Session Details">
          <%!-- The row's own id: what message rows reference and what the
              Search page's Session ID filter takes. The field below is the
              recorder's handler id. --%>
          <.details_field
            label="ID"
            value={@session.id}
            id={"copy-session-uuid-#{@session.id}"}
            monospace
            copy
          />

          <.details_field
            label="Session ID"
            value={@session.session_id}
            id={"copy-session-id-#{@session.id}"}
            monospace
            copy
          />

          <.details_field label="Status" value={to_string(@session.status)} />

          <.details_field
            label="Client"
            value={"#{@session.client_ip}:#{@session.client_port}"}
          />

          <.details_field label="Protocol" value={@session.protocol} />

          <.details_field
            label="Upstream"
            value={"#{@session.upstream_host}:#{@session.upstream_port}"}
          />

          <.details_field
            label={"Connected At (#{get_timezone_abbreviation(@timezone)})"}
            value={format_timestamp(@session.connected_at, @timezone)}
            monospace
          />

          <.details_field
            :if={@session.disconnected_at}
            label={"Disconnected At (#{get_timezone_abbreviation(@timezone)})"}
            value={format_timestamp(@session.disconnected_at, @timezone)}
            monospace
          />

          <.details_field label="Duration" value={format_duration(@session)} />

          <.details_field
            label="URL"
            value={@url_shown}
            id={"copy-session-url-#{@session.id}"}
            copy_value={@url_copied}
            peek_ref={@url_peek != :none && @url_ref}
            peek_shown={@url_peek == :shown}
            peek_target={@peek && @peek.target}
            monospace
            break_all
            copy
          />

          <.details_field
            :if={@session.close_code}
            label="Close Code"
            value={to_string(@session.close_code)}
          />

          <.details_field
            :if={@session.close_reason}
            label="Close Reason"
            value={@session.close_reason}
          />

          <.details_field
            :if={@session.instance_id}
            label="Instance"
            value={@session.instance_id}
            monospace
          />
        </.details_section>

        <%!-- Right Column: Traffic + Headers & Metadata --%>
        <div class="space-y-6">
          <.details_section title="Traffic">
            <.details_field
              label="Messages"
              value={"↑ #{@session.messages_sent} ↓ #{@session.messages_received}"}
            />

            <.details_field
              label="Bytes"
              value={"↑ #{format_bytes(@session.bytes_sent)} ↓ #{format_bytes(@session.bytes_received)}"}
            />

            <.details_field
              :if={@session.messages_recording_skipped && @session.messages_recording_skipped > 0}
              label="Messages Not Recorded"
              value={to_string(@session.messages_recording_skipped)}
            />

            <.details_field
              :if={@session.recording_stopped_reason}
              label="Recording Stopped"
              value={to_string(@session.recording_stopped_reason)}
            />
          </.details_section>

          <.details_section title="Headers & Metadata">
            <.details_kv_list
              :if={@session.query_params && map_size(@session.query_params) > 0}
              items={@session.query_params}
              value_class_fn={&HttpExchangeComponents.masked_value_class/1}
              peek={@peek}
              peek_ref={@peek && session_peek_ref(@session, "query_param")}
              id={"ws-session-query-params-#{@session.id}"}
              label="Query Parameters"
              copy_pair_sep="="
              copy_line_sep="&"
            />

            <.details_kv_list
              :if={@session.headers && map_size(@session.headers) > 0}
              items={@session.headers}
              value_class_fn={&HttpExchangeComponents.masked_value_class/1}
              peek={@peek}
              peek_ref={@peek && session_peek_ref(@session, "header")}
              id={"ws-session-headers-#{@session.id}"}
              label="Headers"
            />

            <.details_empty
              :if={!@session.headers || map_size(@session.headers) == 0}
              message="No headers"
              icon="hero-document"
            />

            <.details_collapsible
              :if={@session.metadata && map_size(@session.metadata) > 0}
              title="Metadata"
              id={"ws-session-metadata-#{@session.id}"}
              copy_text={Jason.encode!(@session.metadata, pretty: true)}
            >
              <pre class="text-xs text-gray-800 dark:text-gray-200 whitespace-pre-wrap break-words font-mono">{Jason.encode!(@session.metadata, pretty: true)}</pre>
            </.details_collapsible>
          </.details_section>
        </div>
      </.details_grid>

      <%!-- Connection Info --%>
      <div :if={@session.inbound_connection_id} class="mt-4">
        <h2 class="text-sm font-medium text-gray-700 dark:text-gray-300 mb-2">
          Connection
        </h2>
        <div class="flex items-center gap-2">
          <span class="text-xs text-gray-500 dark:text-gray-300">Inbound:</span>
          <code class="text-xs font-mono text-gray-700 dark:text-gray-300">
            {@session.inbound_connection_id}
          </code>
          <button
            :if={@actions}
            type="button"
            data-no-expand
            phx-click="show_connection"
            phx-target={@target}
            phx-value-connection-id={@session.inbound_connection_id}
            class="inline-flex items-center px-2 py-0.5 text-xs font-medium text-blue-600 dark:text-blue-400 hover:text-blue-800 dark:hover:text-blue-300 hover:underline"
          >
            Show <.icon name="hero-arrow-right" class="w-3 h-3 ml-0.5" />
          </button>
        </div>
      </div>

      <%!-- Actions --%>
      <div class="mt-6 pt-4 border-t border-gray-300 dark:border-gray-600">
        <button
          :if={@actions}
          phx-click="view_ws_messages"
          phx-target={@target}
          phx-value-session-id={@session.id}
          data-no-expand
          class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-blue-600 hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:bg-blue-500 dark:hover:bg-blue-600"
        >
          View Messages
        </button>
        <.link
          :if={!@actions}
          navigate={messages_search_path(@session, @timezone)}
          id={"ws-session-messages-link-#{@session.id}"}
          class="inline-flex items-center px-4 py-2 border border-transparent text-sm font-medium rounded-md shadow-sm text-white bg-blue-600 hover:bg-blue-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-blue-500 dark:bg-blue-500 dark:hover:bg-blue-600"
        >
          View Messages
        </.link>
      </div>
    </div>
    """
  end

  @doc "The session's status pill, with a pulsing dot while it is open."
  attr :status, :string, required: true

  def websocket_session_status_badge(assigns) do
    ~H"""
    <div class="flex items-center gap-2">
      <span
        :if={@status in ["connected", "connecting"]}
        class="relative flex h-3 w-3 flex-shrink-0"
      >
        <span class={[
          "animate-ping absolute inline-flex h-full w-full rounded-full opacity-75",
          if(@status == "connected", do: "bg-green-400", else: "bg-yellow-400")
        ]} />
        <span class={[
          "relative inline-flex rounded-full h-3 w-3",
          if(@status == "connected", do: "bg-green-500", else: "bg-yellow-500")
        ]} />
      </span>
      <span class={[
        "px-2 inline-flex text-xs leading-5 font-semibold rounded-full whitespace-nowrap",
        case @status do
          "connected" ->
            "bg-green-100 text-green-800 dark:bg-green-800 dark:text-green-100"

          "connecting" ->
            "bg-yellow-100 text-yellow-800 dark:bg-yellow-800 dark:text-yellow-100"

          "closed" ->
            "bg-gray-100 text-gray-800 dark:bg-gray-800 dark:text-gray-100"

          _ ->
            "bg-red-100 text-red-800 dark:bg-red-800 dark:text-red-100"
        end
      ]}>
        {@status}
      </span>
    </div>
    """
  end

  defp session_peek_ref(session, field),
    do: MaskedValue.peek_ref("wss", session.id, session.id, field)

  # The URL is drawn without its query string, and its copy button carries
  # it whole, with the values of masked query params replaced. A viewer who
  # may look at them gets a peek button when there are any; while the page
  # holds the stored URL for the ref, that is what is drawn and copied.
  defp assign_url_peek(%{session: session, peek: peek} = assigns) do
    ref = session_peek_ref(session, "url")

    {state, shown, copied} =
      case MaskedValue.peeked(peek, ref) do
        {:ok, stored} when is_binary(stored) ->
          {:shown, stored, stored}

        _not_peeked ->
          masked? = peek != nil and MaskedValue.contains_token?(session.upstream_url)

          {if(masked?, do: :masked, else: :none), format_session_url(session.upstream_url),
           session.upstream_url}
      end

    assigns
    |> assign(:url_ref, ref)
    |> assign(:url_peek, state)
    |> assign(:url_shown, shown)
    |> assign(:url_copied, copied)
  end

  @doc "The session URL as `scheme://host:port/path`, without the query string."
  @spec format_session_url(String.t() | nil) :: String.t()
  def format_session_url(url) when is_binary(url) do
    %URI{scheme: scheme, host: host, port: port, path: path} = URI.parse(url)
    "#{scheme}://#{host}:#{port}#{path || "/"}"
  end

  def format_session_url(_), do: ""

  @doc """
  The Search page's WebSocket Messages type filtered to this session over
  the span it was open (`ReactiveProxyWeb.Search.SpanLink`).
  """
  @spec messages_search_path(map(), String.t()) :: String.t()
  def messages_search_path(session, timezone),
    do: SpanLink.path("websocket_messages", "session_id", session.id, session, timezone)
end
