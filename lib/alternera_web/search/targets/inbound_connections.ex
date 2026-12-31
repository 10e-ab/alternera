defmodule AlterneraWeb.Search.Targets.InboundConnections do
  @moduledoc """
  The inbound connection search target: `/search?search_type=inbound_connections`,
  a client's connections to the proxy.

  The monitor's Connections tab has Inbound and Outbound sub-tabs over two
  tables; the Search page makes them two types, because a target has one
  resource and one table (the chunk boundary and the timeline base query
  read `table/0`). Rows render through the tab's
  `ConnectionComponents` with its traffic buttons turned into links to
  the other Search types (`AlterneraWeb.Search.SpanLink`).

  A connection belongs to a range when it opened in it; see
  `AlterneraWeb.Search.Targets.ConnectionRows`.
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Ash.Query
  require Logger

  import AlterneraWeb.Components.ConnectionComponents,
    only: [
      inbound_connection_table: 1,
      inbound_connection_details: 1,
      connection_type_badge: 1,
      connection_status_badge: 1
    ]

  alias Alternera.Accounts.Client
  alias Alternera.Proxy.InboundConnection
  alias Alternera.Search.{Fields, Timeline, TimelineTransferBytes}
  alias Alternera.Search.Types
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Search.ExtraColumns
  alias AlterneraWeb.Search.Targets.ConnectionRows

  @default_filters %{
    "id" => "",
    "host" => "",
    "type" => "",
    "status" => "",
    "close_reason" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id host type status close_reason]

  # What a table row renders; the expanded details read the whole record.
  @row_fields [
    :id,
    :connection_id,
    :connection_type,
    :client_ip,
    :client_port,
    :target_host,
    :target_port,
    :tls_version,
    :tls_to_proxy,
    :client_cert_fingerprint,
    :handshake_duration_us,
    :connected_at,
    :disconnected_at,
    :close_reason,
    :bytes_sent,
    :bytes_received,
    # Extra columns (`table_columns/0`)
    :cipher_suite,
    :alpn_protocol,
    :sni_hostname,
    :auth_method,
    :total_request_count,
    :close_initiator,
    :goaway_error_code,
    :tls_session_resumed,
    :key_exchange,
    :client_offered_post_quantum,
    :local_port,
    :time_to_first_request_ms,
    :idle_ms_at_close,
    :streams_refused_count,
    :instance_id
  ]

  @timeline_graphs [
    {"connections", "Connections", "hero-chart-bar"},
    {"transfer_bytes", "Bytes", "hero-scale"}
  ]

  # The HTTP family the monitor's "All HTTP" option groups.
  @http_types [:http, :https, :http2]

  # -- identity --

  @impl true
  def id, do: "inbound_connections"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical client connections to the proxy"
  @impl true
  def empty_message, do: "No inbound connections found"
  @impl true
  def help_topic, do: :search_inbound_connections
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "connection_id"
  @impl true
  def timestamp_field, do: :connected_at

  @impl true
  def log_summary(c) do
    %{id: String.slice(c.id, 0, 8), connected_at: c.connected_at, host: c.target_host}
  end

  # -- simple mode --

  @impl true
  def default_filters, do: @default_filters
  @impl true
  def filter_keys, do: @filter_keys

  # The Connection ID box takes the row's uuid or the handler id the
  # details panel shows, as the monitor's does.
  @impl true
  def validate_filters(filters) do
    case filters["id"] do
      value when is_binary(value) and value != "" ->
        if connection_id_kind(value) == :invalid,
          do: %{id: "Enter a full connection UUID or the numeric Connection ID"},
          else: %{}

      _ ->
        %{}
    end
  end

  defp connection_id_kind(value) do
    value = String.trim(value)

    cond do
      value =~ ~r/^\d+$/ -> :number
      match?({:ok, _}, Ecto.UUID.cast(value)) -> :uuid
      true -> :invalid
    end
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> apply_id_filter(filters["id"])
    |> ConnectionRows.apply_text_filter(:target_host, filters["host"])
    |> apply_type_filter(filters["type"])
    |> ConnectionRows.apply_status_filter(filters["status"])
    |> ConnectionRows.apply_text_filter(:close_reason, filters["close_reason"])
  end

  # A malformed id shows validate_filters/1's message and matches nothing.
  defp apply_id_filter(query, value) when is_binary(value) and value != "" do
    value = String.trim(value)

    case connection_id_kind(value) do
      :number -> Ash.Query.filter(query, connection_id == ^value)
      :uuid -> Ash.Query.filter(query, id == ^value)
      :invalid -> Ash.Query.filter(query, false)
    end
  end

  defp apply_id_filter(query, _value), do: query

  defp apply_type_filter(query, "all_http"),
    do: Ash.Query.filter(query, connection_type in ^@http_types)

  defp apply_type_filter(query, value),
    do:
      ConnectionRows.apply_atom_filter(
        query,
        :connection_type,
        value,
        Fields.InboundConnection.types()
      )

  # -- rows --

  @impl true
  def select_fields(_filters), do: @row_fields
  @impl true
  def row_loads, do: []

  @impl true
  def prepare_rows(records, _tenant_id),
    do:
      Enum.map(records, &(&1 |> ConnectionRows.to_row(@row_fields) |> Map.put(:expanded, false)))

  @impl true
  def load_row_details(id, actor, tenant_id) do
    with {:ok, record} <-
           ConnectionRows.read_one(
             InboundConnection,
             id,
             nil,
             actor,
             tenant_id,
             "inbound connection"
           ) do
      {:ok,
       record
       |> ConnectionRows.to_row()
       |> Map.put(
         :client_display_name,
         client_name(record.client_id, actor, tenant_id)
       )
       |> Map.put(:expanded, true)}
    end
  end

  @impl true
  def load_row(id, actor, tenant_id) do
    with {:ok, record} <-
           ConnectionRows.read_one(
             InboundConnection,
             id,
             @row_fields,
             actor,
             tenant_id,
             "inbound connection"
           ) do
      {:ok, ConnectionRows.to_row(record, @row_fields)}
    end
  end

  # The monitor joins the client's display name onto the row; there is
  # no relationship to load (the column is deliberately not a foreign key),
  # so the details read it once. A missing user shows the raw id instead.
  defp client_name(nil, _actor, _tenant_id), do: nil

  defp client_name(client_id, actor, tenant_id) do
    case Ash.get(Client, client_id, actor: actor, tenant: tenant_id) do
      {:ok, user} ->
        user.display_name

      {:error, reason} ->
        Logger.warning(
          "[Search] Client #{client_id} of an inbound connection not readable: #{inspect(reason)}"
        )

        nil
    end
  end

  @impl true
  def body_content(_assigns, _body_id, _record_id), do: :error

  # -- sort --

  @impl true
  def sort_fields,
    do:
      ~w(id connected_at target_host connection_type)a ++
        ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :connected_at]
  @impl true
  def default_sort, do: {:connected_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host type status close_reason)
  @impl true
  def default_tree_group_keys, do: ~w(host type)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:type, "Type"},
      {:status, "Status"},
      {:bytes, "Bytes"}
    ]
  end

  @impl true
  def tree_group_value("host", %{target_host: host}) when is_binary(host) and host != "",
    do: String.downcase(host)

  def tree_group_value("host", _row), do: "(no host)"
  def tree_group_value("type", row), do: to_string(row.connection_type || "(unknown)")
  def tree_group_value("status", row), do: ConnectionRows.status_label(row)
  def tree_group_value("close_reason", row), do: ConnectionRows.close_reason_label(row)

  @impl true
  def tree_leaf_sort_key(:host, row), do: tree_group_value("host", row)
  def tree_leaf_sort_key(:type, row), do: tree_group_value("type", row)
  def tree_leaf_sort_key(:status, row), do: ConnectionRows.status_label(row)
  def tree_leaf_sort_key(:bytes, row), do: ConnectionRows.total_bytes(row)

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "connections"

  @impl true
  def timeline_batch("connections", request, continuation),
    do: Timeline.load_timeline_batch(request, continuation)

  def timeline_batch("transfer_bytes", request, continuation),
    do: TimelineTransferBytes.load_timeline_batch(request, continuation)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets(graph, buckets),
    do: ConnectionRows.format_timeline_buckets(graph, buckets)

  # -- rendering --

  attr :dom_prefix, :string, default: ""
  attr :filters, :map, required: true
  attr :filter_errors, :map, default: %{}

  @impl true
  def simple_fields(assigns) do
    ~H"""
    <.alternera_filter_text_input
      label="Target Host"
      id={FilterField.dom_id(@dom_prefix, "filters[host]")}
      name="filters[host]"
      value={@filters["host"] || ""}
      placeholder="api.example.com|cdn"
    />
    <.alternera_filter_select
      label="Type"
      name="filters[type]"
      value={@filters["type"] || ""}
      options={[
        {"All", ""},
        {"All HTTP", "all_http"},
        {"HTTP", "http"},
        {"HTTPS", "https"},
        {"HTTP/2", "http2"},
        {"WebSocket", "websocket"},
        {"Passthrough", "passthrough"}
      ]}
      id={@dom_prefix <> "inbound-type-filter"}
    />
    <.alternera_filter_select
      label="Status"
      name="filters[status]"
      value={@filters["status"] || ""}
      options={[{"All", ""}, {"Open", "open"}, {"Closed", "closed"}]}
      id={@dom_prefix <> "inbound-status-filter"}
    />
    <.alternera_filter_text_input
      label="Close Reason"
      id={FilterField.dom_id(@dom_prefix, "filters[close_reason]")}
      name="filters[close_reason]"
      value={@filters["close_reason"] || ""}
      placeholder="normal|idle_timeout"
    />
    <.alternera_filter_text_input
      label="Connection ID"
      id={FilterField.dom_id(@dom_prefix, "filters[id]")}
      name="filters[id]"
      value={@filters["id"] || ""}
      placeholder="UUID or number"
      error={Map.get(@filter_errors, :id)}
    />
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :open_rows?, :boolean, default: false
  attr :stream, :any, required: true
  attr :timezone, :string, required: true
  attr :displayed_count, :integer, required: true
  attr :empty_message, :string, required: true
  attr :sort_field, :atom, required: true
  attr :sort_direction, :atom, required: true
  attr :sort_restricted, :boolean, required: true
  attr :expanded_rows, :any, required: true
  attr :table_layout, :string, default: nil
  attr :column_widths_event, :string, default: nil
  attr :operator, :boolean, default: false
  attr :rest, :global, include: ~w()

  @impl true
  def results_table(assigns) do
    ~H"""
    <.inbound_connection_table
      dom_prefix={@dom_prefix}
      table_layout={@table_layout}
      column_widths_event={@column_widths_event}
      extra_columns={ExtraColumns.of(table_columns())}
      stream={@stream}
      timezone={@timezone}
      displayed_count={@displayed_count}
      empty_message={@empty_message}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event="sort"
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={unrestricted_sort_fields()}
      expanded_rows={@expanded_rows}
      actions={false}
      operator={@operator}
    />
    """
  end

  # The keys are the `data-col-id`s `inbound_connection_table/1` gives its columns
  # (their labels, slugified), in its order.
  @impl true
  def table_columns do
    [
      %{key: "connected", label: "Connected", display: "block"},
      %{key: "type", label: "Type", display: "block"},
      %{key: "client-ip", label: "Client IP", display: "block"},
      %{key: "target-host", label: "Target Host", display: "block", fill: true},
      %{key: "tls", label: "TLS", display: "block"},
      %{key: "key-exchange", label: "Key Exchange", display: "block"},
      %{key: "to-proxy", label: "To proxy", display: "block"},
      %{key: "handshake", label: "Handshake", display: "block"},
      %{key: "duration", label: "Duration", display: "block"},
      %{key: "status", label: "Status", display: "block"},
      %{key: "close-reason", label: "Close Reason", display: "block"},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Connection UUID", :id, :mono, "w-80"),
      ExtraColumns.column("Connection ID", :connection_id, :mono, "w-32"),
      ExtraColumns.column("Disconnected", :disconnected_at, :datetime, "w-48"),
      ExtraColumns.column("Client Port", :client_port, :integer, "w-24"),
      ExtraColumns.column("Target Port", :target_port, :integer, "w-24"),
      ExtraColumns.column("Local Port", :local_port, :integer, "w-24"),
      ExtraColumns.column("Cipher Suite", :cipher_suite, :mono, "w-64"),
      ExtraColumns.column("ALPN", :alpn_protocol, :text, "w-24"),
      ExtraColumns.column("SNI Hostname", :sni_hostname, :text, "w-48"),
      ExtraColumns.column("TLS Resumed", :tls_session_resumed, :bool, "w-28"),
      ExtraColumns.column("Key Exchange Group", :key_exchange, :mono, "w-44"),
      ExtraColumns.column("Client Offered PQ", :client_offered_post_quantum, :bool, "w-36"),
      ExtraColumns.column("Client Cert", :client_cert_fingerprint, :mono, "w-64"),
      ExtraColumns.column("Auth Method", :auth_method, :text, "w-32"),
      ExtraColumns.column("Requests", :total_request_count, :integer, "w-24"),
      ExtraColumns.column("Bytes Sent", :bytes_sent, :bytes, "w-28"),
      ExtraColumns.column("Bytes Received", :bytes_received, :bytes, "w-28"),
      ExtraColumns.column("First Request After", :time_to_first_request_ms, :duration_ms, "w-36"),
      ExtraColumns.column("Idle At Close", :idle_ms_at_close, :duration_ms, "w-32"),
      ExtraColumns.column("Close Initiator", :close_initiator, :text, "w-32"),
      ExtraColumns.column("GOAWAY Error", :goaway_error_code, :text, "w-32"),
      ExtraColumns.column("Streams Refused", :streams_refused_count, :integer, "w-32"),
      ExtraColumns.column("Instance", :instance_id, :text, "w-48")
    ]
  end

  attr :row, :map, required: true
  attr :timezone, :string, required: true

  @impl true
  def tree_leaf(assigns) do
    ~H"""
    <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
      {ConnectionRows.format_timestamp(@row.connected_at, @timezone)}
    </span>
    <.connection_type_badge type={@row.connection_type} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {@row.client_ip} → {@row.target_host}{if @row.target_port, do: ":#{@row.target_port}"}
    </span>
    <.connection_status_badge
      connected_at={@row.connected_at}
      disconnected_at={@row.disconnected_at}
    />
    <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap flex-shrink-0">
      {FormatHelpers.format_bytes(ConnectionRows.total_bytes(@row))}
    </span>
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :row, :map, required: true
  attr :timezone, :string, required: true
  attr :operator, :boolean, default: false
  attr :rest, :global, include: ~w()

  @impl true
  def row_details(assigns) do
    ~H"""
    <.inbound_connection_details
      dom_prefix={@dom_prefix}
      conn={@row}
      timezone={@timezone}
      actions={false}
      operator={@operator}
    />
    """
  end
end
