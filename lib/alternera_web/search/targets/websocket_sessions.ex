defmodule AlterneraWeb.Search.Targets.WebSocketSessions do
  @moduledoc """
  The WebSocket session search target: `/search?search_type=websocket_sessions`.

  The monitor's WebSocket Sessions tab lists the sessions that were open
  during its window. This searches the ones that OPENED in the range: like
  every Search type it bounds on the row id, a UUIDv7 minted at connect
  time, so the chunked scan, the timeline count and the table agree. A
  session that opened before the range and was still open inside it is
  not listed; the guide says so.

  The simple form carries the tab's filters (URL, Upstream Host, Status,
  Inbound Conn ID) plus the close code and the row's own id, the advanced
  tree uses `Alternera.Search.Fields.WebSocketSession`, and rows render
  through `WebSocketSessionComponents` with the monitor's buttons turned
  off: **View Messages** becomes a link to the WebSocket Messages type.
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Ash.Query
  require Logger

  import AlterneraWeb.Components.WebSocketSessionComponents,
    only: [
      websocket_session_table: 1,
      websocket_session_details: 1,
      websocket_session_status_badge: 1
    ]

  alias Alternera.DataMasker
  alias Alternera.Proxy.WebSocketSession
  alias Alternera.Search.{QueryBuilder, Timeline, TimelineTransferBytes}
  alias Alternera.Search.Types
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Search.ExtraColumns

  @default_filters %{
    "id" => "",
    "url" => "",
    "upstream_host" => "",
    "status" => "",
    "close_code" => "",
    "inbound_connection_id" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id url upstream_host status close_code inbound_connection_id]

  # Everything a table row renders. Headers, query parameters and metadata
  # are maps of arbitrary size that only the expanded details show.
  @row_fields [
    :id,
    :session_id,
    :client_ip,
    :client_port,
    :upstream_url,
    :upstream_host,
    :upstream_port,
    :protocol,
    :status,
    :connected_at,
    :disconnected_at,
    :bytes_sent,
    :bytes_received,
    :messages_sent,
    :messages_received,
    :messages_recording_skipped,
    :recording_stopped_reason,
    :close_code,
    :close_reason,
    :inbound_connection_id,
    :instance_id
  ]

  @timeline_graphs [
    {"sessions", "Sessions", "hero-chart-bar"},
    {"transfer_bytes", "Bytes", "hero-scale"}
  ]

  # Close codes that end a session normally: 1000 (normal closure) and 1001
  # (going away). Anything else counts towards a tree group's error badge.
  @normal_close_codes [1000, 1001]

  # -- identity --

  @impl true
  def id, do: "websocket_sessions"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical WebSocket sessions"
  @impl true
  def empty_message, do: "No WebSocket sessions found"
  @impl true
  def help_topic, do: :search_websocket_sessions
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "session_id"
  @impl true
  def timestamp_field, do: :connected_at

  @impl true
  def log_summary(s) do
    %{
      id: String.slice(s.id, 0, 8),
      connected_at: s.connected_at,
      host: s.upstream_host,
      status: s.status
    }
  end

  # -- simple mode --

  @impl true
  def default_filters, do: @default_filters
  @impl true
  def filter_keys, do: @filter_keys

  @impl true
  def validate_filters(filters) do
    %{}
    |> FilterHelpers.validate_uuid_field(filters, "id", :id)
    |> FilterHelpers.validate_uuid_field(filters, "inbound_connection_id", :inbound_connection_id)
    |> validate_close_codes(filters["close_code"])
  end

  defp validate_close_codes(errors, value) when is_binary(value) and value != "" do
    case parse_close_codes(value) do
      {:ok, _codes} ->
        errors

      :error ->
        Map.put(errors, :close_code, "Close codes are whole numbers, e.g. 1006 or 1000,1011")
    end
  end

  defp validate_close_codes(errors, _value), do: errors

  defp parse_close_codes(value) do
    value
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.reduce_while({:ok, []}, fn term, {:ok, acc} ->
      case Integer.parse(term) do
        {code, ""} -> {:cont, {:ok, [code | acc]}}
        _ -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, []} -> :error
      {:ok, codes} -> {:ok, Enum.reverse(codes)}
      :error -> :error
    end
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> QueryBuilder.apply_uuid_filter(:id, filters["id"])
    |> QueryBuilder.apply_uuid_filter(
      :inbound_connection_id,
      filters["inbound_connection_id"]
    )
    |> apply_url_filter(filters["url"])
    |> apply_host_filter(filters["upstream_host"])
    |> apply_status_filter(filters["status"])
    |> apply_close_code_filter(filters["close_code"])
  end

  defp apply_url_filter(query, url) when is_binary(url) and url != "",
    do:
      QueryBuilder.apply_url_path_filter(
        query,
        QueryBuilder.parse_or_terms(url),
        Ash.Expr.ref(:upstream_url)
      )

  defp apply_url_filter(query, _url), do: query

  defp apply_host_filter(query, host) when is_binary(host) and host != "",
    do:
      QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(host), :upstream_host)

  defp apply_host_filter(query, _host), do: query

  # Open is either of the two live states, as on the monitor tab.
  defp apply_status_filter(query, "open"),
    do: Ash.Query.filter(query, status in ["connecting", "connected"])

  defp apply_status_filter(query, "closed"), do: Ash.Query.filter(query, status == "closed")
  defp apply_status_filter(query, _status), do: query

  # A malformed list shows validate_filters/1's message and matches
  # nothing, as a malformed id does; dropping it would widen the search to
  # every session under a filter the user believes is applied.
  defp apply_close_code_filter(query, value) when is_binary(value) and value != "" do
    case parse_close_codes(value) do
      {:ok, codes} -> Ash.Query.filter(query, close_code in ^codes)
      :error -> Ash.Query.filter(query, false)
    end
  end

  defp apply_close_code_filter(query, _value), do: query

  # -- rows --

  @impl true
  def select_fields(_filters), do: @row_fields
  @impl true
  def row_loads, do: []

  # A row's URL tooltip carries the whole URL, so the masked params' values
  # are replaced as on the monitor's Sessions tab.
  @impl true
  def prepare_rows(sessions, tenant_id) do
    Enum.map(sessions, fn session ->
      session
      |> DataMasker.mask_session_for_display(tenant_id)
      |> Map.put(:expanded, false)
    end)
  end

  # The expanded row shows the upgrade request's headers and query params,
  # masked by the tenant's lists as the monitor's Sessions tab masks them.
  @impl true
  def load_row_details(id, actor, tenant_id) do
    with {:ok, session} <- read_one(id, nil, actor, tenant_id) do
      {:ok,
       session
       |> DataMasker.mask_session_for_display(tenant_id)
       |> Map.put(:expanded, true)}
    end
  end

  # The collapsed row carries the URL tooltip too, so it is masked as
  # `prepare_rows/2` masks the rows of a page.
  @impl true
  def load_row(id, actor, tenant_id) do
    with {:ok, session} <- read_one(id, @row_fields, actor, tenant_id) do
      {:ok, DataMasker.mask_session_for_display(session, tenant_id)}
    end
  end

  # Filters on the primary key, a UUIDv7, which the resource's
  # RequireTimeRange preparation accepts as a partition bound.
  defp read_one(id, select, actor, tenant_id) do
    with {:ok, id} <- cast_id(id) do
      query =
        WebSocketSession
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.limit(1)

      query = if select, do: Ash.Query.select(query, select), else: query

      case Ash.read_one(query, actor: actor, tenant: tenant_id) do
        {:ok, %WebSocketSession{} = session} ->
          {:ok, session}

        {:ok, nil} ->
          Logger.warning("[Search] WebSocket session #{id} not found")
          {:error, :not_found}

        {:error, reason} ->
          Logger.error("[Search] Failed to load WebSocket session #{id}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("[Search] Ignoring non-UUID WebSocket session id #{inspect(id)}")
        {:error, :invalid_id}
    end
  end

  # A session has no body for Prettify, Raw or Expand nested.
  @impl true
  def body_content(_assigns, _body_id, _record_id), do: :error

  # -- sort --

  @impl true
  def sort_fields,
    do: ~w(id connected_at status upstream_host)a ++ ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :connected_at]
  @impl true
  def default_sort, do: {:connected_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host path status close_code)
  @impl true
  def default_tree_group_keys, do: ~w(host path)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:path, "Path"},
      {:status, "Status"},
      {:close_code, "Close Code"},
      {:bytes, "Bytes"}
    ]
  end

  @impl true
  def tree_group_value("host", %{upstream_host: host}) when is_binary(host) and host != "",
    do: String.downcase(host)

  def tree_group_value("host", _session), do: "(no host)"

  def tree_group_value("path", session) do
    case URI.parse(session.upstream_url || "") do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  def tree_group_value("status", session), do: to_string(session.status || "(unknown)")

  def tree_group_value("close_code", %{close_code: nil}), do: "(open)"
  def tree_group_value("close_code", session), do: to_string(session.close_code)

  @impl true
  def tree_leaf_sort_key(:host, session), do: tree_group_value("host", session)
  def tree_leaf_sort_key(:path, session), do: String.downcase(tree_group_value("path", session))
  def tree_leaf_sort_key(:status, session), do: to_string(session.status || "")
  def tree_leaf_sort_key(:close_code, session), do: session.close_code || 0
  def tree_leaf_sort_key(:bytes, session), do: total_bytes(session)

  @impl true
  def tree_error?(%{close_code: code}) when is_integer(code), do: code not in @normal_close_codes
  def tree_error?(_session), do: false

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "sessions"

  @impl true
  def timeline_batch("sessions", request, continuation),
    do: Timeline.load_timeline_batch(request, continuation)

  def timeline_batch("transfer_bytes", request, continuation),
    do: TimelineTransferBytes.load_timeline_batch(request, continuation)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets("transfer_bytes", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        sent: b.bytes_sent,
        received: b.bytes_received
      }
    end)
  end

  def format_timeline_buckets(_sessions, buckets) do
    Enum.map(buckets, fn b ->
      %{t: DateTime.to_iso8601(b.bucket_start), count: b.count}
    end)
  end

  # -- rendering --

  attr :dom_prefix, :string, default: ""
  attr :filters, :map, required: true
  attr :filter_errors, :map, default: %{}

  @impl true
  def simple_fields(assigns) do
    ~H"""
    <.alternera_filter_text_input
      label="URL"
      id={FilterField.dom_id(@dom_prefix, "filters[url]")}
      name="filters[url]"
      value={@filters["url"] || ""}
      placeholder="wss://echo|/chat"
    />
    <.alternera_filter_text_input
      label="Upstream Host"
      id={FilterField.dom_id(@dom_prefix, "filters[upstream_host]")}
      name="filters[upstream_host]"
      value={@filters["upstream_host"] || ""}
      placeholder="echo.example.com|api"
    />
    <.alternera_filter_select
      label="Status"
      name="filters[status]"
      value={@filters["status"] || ""}
      options={[{"All", ""}, {"Open", "open"}, {"Closed", "closed"}]}
      id={@dom_prefix <> "ws-session-status-filter"}
    />
    <.alternera_filter_text_input
      label="Close Code"
      id={FilterField.dom_id(@dom_prefix, "filters[close_code]")}
      name="filters[close_code]"
      value={@filters["close_code"] || ""}
      placeholder="1006 or 1000,1011"
      error={Map.get(@filter_errors, :close_code)}
    />
    <.alternera_filter_text_input
      label="Inbound Conn ID"
      id={FilterField.dom_id(@dom_prefix, "filters[inbound_connection_id]")}
      name="filters[inbound_connection_id]"
      value={@filters["inbound_connection_id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :inbound_connection_id)}
    />
    <.alternera_filter_text_input
      label="Session ID"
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
  attr :peek, :map, default: nil
  attr :table_layout, :string, default: nil
  attr :column_widths_event, :string, default: nil
  attr :rest, :global, include: ~w()

  @impl true
  def results_table(assigns) do
    ~H"""
    <.websocket_session_table
      dom_prefix={@dom_prefix}
      table_layout={@table_layout}
      column_widths_event={@column_widths_event}
      extra_columns={ExtraColumns.of(table_columns())}
      id={@dom_prefix <> "ws-sessions-stream"}
      stream={@stream}
      timezone={@timezone}
      empty_message={@empty_message}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event="sort"
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={unrestricted_sort_fields()}
      expanded_rows={@expanded_rows}
      actions={false}
      peek={assigns[:peek]}
    />
    """
  end

  # The keys are the `data-col-id`s `websocket_session_table/1` gives its columns
  # (their labels, slugified), in its order.
  @impl true
  def table_columns do
    [
      %{key: "connected-at", label: "Connected At", display: "block"},
      %{key: "url", label: "URL", display: "block", fill: true},
      %{key: "status", label: "Status", display: "block"},
      %{key: "upstream-host", label: "Upstream Host", display: "block"},
      %{key: "duration", label: "Duration", display: "block"},
      %{key: "messages", label: "Messages", display: "block"},
      %{key: "bytes", label: "Bytes", display: "block"},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Session ID", :id, :mono, "w-80"),
      ExtraColumns.column("Disconnected At", :disconnected_at, :datetime, "w-48"),
      ExtraColumns.column("Client IP", :client_ip, :mono, "w-36"),
      ExtraColumns.column("Client Port", :client_port, :integer, "w-24"),
      ExtraColumns.column("Upstream Port", :upstream_port, :integer, "w-28"),
      ExtraColumns.column("Protocol", :protocol, :text, "w-32"),
      ExtraColumns.column("Bytes Sent", :bytes_sent, :bytes, "w-28"),
      ExtraColumns.column("Bytes Received", :bytes_received, :bytes, "w-28"),
      ExtraColumns.column("Messages Sent", :messages_sent, :integer, "w-28"),
      ExtraColumns.column("Messages Received", :messages_received, :integer, "w-32"),
      ExtraColumns.column("Recording Skipped", :messages_recording_skipped, :integer, "w-32"),
      ExtraColumns.column("Recording Stopped", :recording_stopped_reason, :text, "w-40"),
      ExtraColumns.column("Close Code", :close_code, :integer, "w-24"),
      ExtraColumns.column("Close Reason", :close_reason, :text, "w-48"),
      ExtraColumns.column("Inbound Connection", :inbound_connection_id, :mono, "w-80"),
      ExtraColumns.column("Instance", :instance_id, :text, "w-48")
    ]
  end

  attr :row, :map, required: true
  attr :timezone, :string, required: true

  @impl true
  def tree_leaf(assigns) do
    ~H"""
    <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
      {format_tree_timestamp(@row.connected_at, @timezone)}
    </span>
    <.websocket_session_status_badge status={@row.status} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {FormatHelpers.strip_query_params(@row.upstream_url)}
    </span>
    <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap flex-shrink-0">
      {FormatHelpers.format_bytes(total_bytes(@row))}
    </span>
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :row, :map, required: true
  attr :timezone, :string, required: true
  attr :peek, :map, default: nil
  attr :rest, :global, include: ~w()

  @impl true
  def row_details(assigns) do
    ~H"""
    <.websocket_session_details
      dom_prefix={@dom_prefix}
      session={@row}
      timezone={@timezone}
      actions={false}
      peek={assigns[:peek]}
    />
    """
  end

  # -- helpers --

  defp total_bytes(session), do: (session.bytes_sent || 0) + (session.bytes_received || 0)

  defp format_tree_timestamp(nil, _timezone), do: "-"

  defp format_tree_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end
end
