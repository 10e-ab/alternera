defmodule AlterneraWeb.Search.Targets.OutboundConnections do
  @moduledoc """
  The outbound connection search target: `/search?search_type=outbound_connections`,
  the proxy's connections to upstreams.

  The Outbound sub-tab of the monitor's Connections tab as a Search type;
  see `AlterneraWeb.Search.Targets.InboundConnections` for why the two
  directions are two types, and `AlterneraWeb.Search.Targets.ConnectionRows`
  for the row shape and the "opened in the range" rule.
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Ash.Query

  import AlterneraWeb.Components.ConnectionComponents,
    only: [
      outbound_connection_table: 1,
      outbound_connection_details: 1,
      pool_type_badge: 1,
      connection_status_badge: 1
    ]

  alias Alternera.Proxy.OutboundConnection
  alias Alternera.Search.{Fields, Timeline, TimelineTransferBytes}
  alias Alternera.Search.Types
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Search.ExtraColumns
  alias AlterneraWeb.Search.Targets.ConnectionRows

  @default_filters %{
    "id" => "",
    "host" => "",
    "pool" => "",
    "status" => "",
    "close_reason" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id host pool status close_reason]

  @row_fields [
    :id,
    :pool_type,
    :host,
    :port,
    :connection_type,
    :tls_version,
    :handshake_duration_us,
    :connected_at,
    :disconnected_at,
    :close_reason,
    :bytes_sent,
    :bytes_received,
    # Extra columns (`table_columns/0`)
    :cipher_suite,
    :alpn_protocol,
    :server_cert_subject,
    :server_cert_issuer,
    :server_cert_valid_until,
    :total_request_count,
    :connection_reuse_count,
    :tcp_connect_duration_us,
    :goaway_error_code,
    :tls_session_resumed,
    :key_exchange,
    :max_concurrent_streams,
    :instance_id
  ]

  @timeline_graphs [
    {"connections", "Connections", "hero-chart-bar"},
    {"transfer_bytes", "Bytes", "hero-scale"}
  ]

  # -- identity --

  @impl true
  def id, do: "outbound_connections"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical proxy connections to upstreams"
  @impl true
  def empty_message, do: "No outbound connections found"
  @impl true
  def help_topic, do: :search_outbound_connections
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
  def log_summary(c),
    do: %{id: String.slice(c.id, 0, 8), connected_at: c.connected_at, host: c.host}

  # -- simple mode --

  @impl true
  def default_filters, do: @default_filters
  @impl true
  def filter_keys, do: @filter_keys

  @impl true
  def validate_filters(filters), do: FilterHelpers.validate_uuid_field(%{}, filters, "id", :id)

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> apply_id_filter(filters["id"])
    |> ConnectionRows.apply_text_filter(:host, filters["host"])
    |> ConnectionRows.apply_atom_filter(
      :pool_type,
      filters["pool"],
      Fields.OutboundConnection.pools()
    )
    |> ConnectionRows.apply_status_filter(filters["status"])
    |> ConnectionRows.apply_text_filter(:close_reason, filters["close_reason"])
  end

  # A malformed id shows validate_filters/1's message and matches nothing.
  defp apply_id_filter(query, value) when is_binary(value) and value != "" do
    # Untrimmed, as `validate_filters/1`'s `validate_uuid_filter/1` reads it.
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> Ash.Query.filter(query, id == ^uuid)
      :error -> Ash.Query.filter(query, false)
    end
  end

  defp apply_id_filter(query, _value), do: query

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
             OutboundConnection,
             id,
             nil,
             actor,
             tenant_id,
             "outbound connection"
           ) do
      {:ok, record |> ConnectionRows.to_row() |> Map.put(:expanded, true)}
    end
  end

  @impl true
  def load_row(id, actor, tenant_id) do
    with {:ok, record} <-
           ConnectionRows.read_one(
             OutboundConnection,
             id,
             @row_fields,
             actor,
             tenant_id,
             "outbound connection"
           ) do
      {:ok, ConnectionRows.to_row(record, @row_fields)}
    end
  end

  @impl true
  def body_content(_assigns, _body_id, _record_id), do: :error

  # -- sort --

  @impl true
  def sort_fields,
    do: ~w(id connected_at host pool_type)a ++ ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :connected_at]
  @impl true
  def default_sort, do: {:connected_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host pool status close_reason)
  @impl true
  def default_tree_group_keys, do: ~w(host pool)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:pool, "Pool"},
      {:status, "Status"},
      {:bytes, "Bytes"}
    ]
  end

  @impl true
  def tree_group_value("host", %{host: host}) when is_binary(host) and host != "",
    do: String.downcase(host)

  def tree_group_value("host", _row), do: "(no host)"
  def tree_group_value("pool", row), do: to_string(row.pool_type || "(unknown)")
  def tree_group_value("status", row), do: ConnectionRows.status_label(row)
  def tree_group_value("close_reason", row), do: ConnectionRows.close_reason_label(row)

  @impl true
  def tree_leaf_sort_key(:host, row), do: tree_group_value("host", row)
  def tree_leaf_sort_key(:pool, row), do: tree_group_value("pool", row)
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
      label="Host"
      id={FilterField.dom_id(@dom_prefix, "filters[host]")}
      name="filters[host]"
      value={@filters["host"] || ""}
      placeholder="api.example.com|cdn"
    />
    <.alternera_filter_select
      label="Pool"
      name="filters[pool]"
      value={@filters["pool"] || ""}
      options={[
        {"All", ""},
        {"HTTP/1", "http1"},
        {"HTTP/2", "http2"},
        {"Streaming H1", "streaming_h1_pool"},
        {"Streaming H2", "streaming_h2_holder"}
      ]}
      id={@dom_prefix <> "outbound-pool-filter"}
    />
    <.alternera_filter_select
      label="Status"
      name="filters[status]"
      value={@filters["status"] || ""}
      options={[{"All", ""}, {"Open", "open"}, {"Closed", "closed"}]}
      id={@dom_prefix <> "outbound-status-filter"}
    />
    <.alternera_filter_text_input
      label="Close Reason"
      id={FilterField.dom_id(@dom_prefix, "filters[close_reason]")}
      name="filters[close_reason]"
      value={@filters["close_reason"] || ""}
      placeholder="normal|closed"
    />
    <.alternera_filter_text_input
      label="Connection ID"
      id={FilterField.dom_id(@dom_prefix, "filters[id]")}
      name="filters[id]"
      value={@filters["id"] || ""}
      placeholder="UUID..."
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
  attr :rest, :global, include: ~w()

  @impl true
  def results_table(assigns) do
    ~H"""
    <.outbound_connection_table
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
    />
    """
  end

  # The keys are the `data-col-id`s `outbound_connection_table/1` gives its columns
  # (their labels, slugified), in its order.
  @impl true
  def table_columns do
    [
      %{key: "connected", label: "Connected", display: "block"},
      %{key: "pool", label: "Pool", display: "block"},
      %{key: "host", label: "Host", display: "block", fill: true},
      %{key: "type", label: "Type", display: "block"},
      %{key: "tls", label: "TLS", display: "block"},
      %{key: "key-exchange", label: "Key Exchange", display: "block"},
      %{key: "handshake", label: "Handshake", display: "block"},
      %{key: "duration", label: "Duration", display: "block"},
      %{key: "status", label: "Status", display: "block"},
      %{key: "close-reason", label: "Close Reason", display: "block"},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Connection ID", :id, :mono, "w-80"),
      ExtraColumns.column("Port", :port, :integer, "w-20"),
      ExtraColumns.column("Disconnected", :disconnected_at, :datetime, "w-48"),
      ExtraColumns.column("TCP Connect", :tcp_connect_duration_us, :duration_us, "w-28"),
      ExtraColumns.column("Cipher Suite", :cipher_suite, :mono, "w-64"),
      ExtraColumns.column("ALPN", :alpn_protocol, :text, "w-24"),
      ExtraColumns.column("TLS Resumed", :tls_session_resumed, :bool, "w-28"),
      ExtraColumns.column("Key Exchange Group", :key_exchange, :mono, "w-44"),
      ExtraColumns.column("Server Cert Subject", :server_cert_subject, :text, "w-64"),
      ExtraColumns.column("Server Cert Issuer", :server_cert_issuer, :text, "w-64"),
      ExtraColumns.column("Cert Valid Until", :server_cert_valid_until, :datetime, "w-48"),
      ExtraColumns.column("Requests", :total_request_count, :integer, "w-24"),
      ExtraColumns.column("Reuse Count", :connection_reuse_count, :integer, "w-28"),
      ExtraColumns.column("Max Streams", :max_concurrent_streams, :integer, "w-28"),
      ExtraColumns.column("Bytes Sent", :bytes_sent, :bytes, "w-28"),
      ExtraColumns.column("Bytes Received", :bytes_received, :bytes, "w-28"),
      ExtraColumns.column("GOAWAY Error", :goaway_error_code, :text, "w-32"),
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
    <.pool_type_badge type={@row.pool_type} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {@row.host}:{@row.port}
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
  attr :rest, :global, include: ~w()

  @impl true
  def row_details(assigns) do
    ~H"""
    <.outbound_connection_details
      dom_prefix={@dom_prefix}
      conn={@row}
      timezone={@timezone}
      actions={false}
    />
    """
  end
end
