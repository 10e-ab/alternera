defmodule AlterneraWeb.Search.Targets.WebSocketMessages do
  @moduledoc """
  The WebSocket message search target: `/search?search_type=websocket_messages`.

  The monitor's WebSocket Messages tab filters the live window; this
  searches everything the tenant still keeps. The simple form carries the
  tab's filters (URL through the session, payload, size, direction, type)
  plus the two ids, the advanced tree uses
  `Alternera.Search.Fields.WebSocketMessage`, and rows, details and
  payloads load through the same `WebSocketMessageLoader` the tab uses.

  The URL filter reaches the session table, so it joins per chunk; the
  payload filter reads the inline text and the preview, the
  columns the recorder fills up to the inline threshold (binary and
  file-stored payloads are not searchable).
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers

  import AlterneraWeb.Components.WebSocketMessageComponents,
    only: [
      websocket_message_table: 1,
      websocket_message_details: 1,
      websocket_direction_badge: 1,
      short_session_id: 1
    ]

  alias Alternera.Search.{QueryBuilder, Timeline, TimelineBytes}

  alias Alternera.MaskedSearch
  alias Alternera.Search.Types
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.WebSocketMessageLoader, as: Loader
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.Search.ExtraColumns

  # Every filter the simple form knows about, with its empty value. The
  # selects use "" for "All" so the generic active-filter count works.
  @default_filters %{
    "id" => "",
    "session_id" => "",
    "url" => "",
    "payload" => "",
    "payload_size" => "",
    "direction" => "",
    "message_type" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id session_id url payload payload_size direction message_type]

  @timeline_graphs [
    {"messages", "Messages", "hero-chart-bar"},
    {"bytes", "Bytes", "hero-scale"}
  ]

  # -- identity --

  @impl true
  def id, do: "websocket_messages"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical WebSocket messages"
  @impl true
  def empty_message, do: "No WebSocket messages found"
  @impl true
  def help_topic, do: :search_websocket_messages
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "message_id"
  @impl true
  def timestamp_field, do: :timestamp

  @impl true
  def log_summary(m) do
    %{
      id: String.slice(m.id, 0, 8),
      timestamp: m.timestamp,
      direction: m.direction,
      size: m.payload_size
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
    |> FilterHelpers.validate_uuid_field(filters, "session_id", :session_id)
    |> FilterHelpers.validate_size_field(filters, "payload_size", :payload_size)
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> QueryBuilder.apply_uuid_filter(:id, filters["id"])
    |> QueryBuilder.apply_uuid_filter(:session_id, filters["session_id"])
    |> apply_url_filter(filters["url"])
    |> apply_payload_filter(filters["payload"])
    |> apply_size_filter(filters["payload_size"])
    |> apply_equality_filter(:direction, filters["direction"])
    |> apply_equality_filter(:message_type, filters["message_type"])
  end

  # The URL lives on the session, so this filter joins `websocket_sessions`
  # in every chunk the scan runs and every bucket the timeline counts. That
  # is cheaper than it looks, and cheaper than a URL column on the message
  # would be: the planner filters the tenant's sessions first (a few hundred
  # rows behind the retention id floor) and reaches the messages through
  # the `session_id` index, so the cost follows the matching messages, not
  # the chunk. Measured on a 36,365-row chunk: 2.7 ms with 165 of 364
  # sessions matching, 0.3 ms with none, against 371 ms for a payload
  # ILIKE that walks the same chunk. A URL column on the message would turn
  # the index lookup into that walk. If the session side ever grows to
  # millions of rows per tenant, the fix is a trigram index on
  # `websocket_sessions.upstream_url`, still not a column here.
  defp apply_url_filter(query, url) when is_binary(url) and url != "" do
    QueryBuilder.apply_url_path_filter(
      query,
      QueryBuilder.parse_or_terms(url),
      Ash.Expr.ref([:session], :upstream_url)
    )
  end

  defp apply_url_filter(query, _url), do: query

  # Each `|` term matches the inline text or the preview, as the monitor's
  # Payload filter does, and like that filter it matches their masked forms
  # (MaskedSearch), so a payload search cannot confirm a value the row shows
  # as masked.
  defp apply_payload_filter(query, payload) when is_binary(payload) and payload != "" do
    import Ash.Query
    import Ash.Expr

    case QueryBuilder.parse_or_terms(payload) do
      [] ->
        query

      [first | rest] ->
        masked = QueryBuilder.masked_config(query)

        condition =
          Enum.reduce(rest, payload_ilike(masked, first), fn term, acc ->
            expr(^acc or ^payload_ilike(masked, term))
          end)

        filter(query, ^condition)
    end
  end

  defp apply_payload_filter(query, _payload), do: query

  defp payload_ilike(masked, term) do
    require Ash.Expr
    p = "%#{QueryBuilder.escape_like_pattern(term)}%"

    Ash.Expr.expr(
      ^MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:payload_text), p) or
        ^MaskedSearch.ash_body_ilike(masked, Ash.Expr.ref(:payload_preview), p)
    )
  end

  # The HTTP page's size syntax: `>100KB`, `>=1MB&<10MB`, a bare number is
  # an exact size.
  defp apply_size_filter(query, size) when is_binary(size) and size != "" do
    import Ash.Query

    size
    |> QueryBuilder.parse_size_conditions()
    |> Enum.reduce(query, fn
      {:ok, :gt, bytes}, q -> filter(q, payload_size > ^bytes)
      {:ok, :gte, bytes}, q -> filter(q, payload_size >= ^bytes)
      {:ok, :lt, bytes}, q -> filter(q, payload_size < ^bytes)
      {:ok, :lte, bytes}, q -> filter(q, payload_size <= ^bytes)
      {:ok, :eq, bytes}, q -> filter(q, payload_size == ^bytes)
      :error, q -> q
    end)
  end

  defp apply_size_filter(query, _size), do: query

  defp apply_equality_filter(query, field, value) when is_binary(value) and value != "" do
    import Ash.Query
    filter(query, ^Ash.Expr.ref(field) == ^value)
  end

  defp apply_equality_filter(query, _field, _value), do: query

  # -- rows --

  # The extra columns' fields (`table_columns/0`) the loader does not
  # select already.
  @extra_column_fields [:opcode, :is_masked, :is_compressed, :is_fragmented]

  @impl true
  def select_fields(_filters), do: Loader.base_fields() ++ @extra_column_fields
  @impl true
  def row_loads, do: [session: Loader.session_row_fields()]

  @impl true
  # The loader masks the payload for the tenant, as the monitor's tab does.
  def prepare_rows(messages, tenant_id) do
    Enum.map(messages, fn message ->
      message
      |> Loader.prepare_row(tenant_id)
      |> Map.put(:expanded, false)
    end)
  end

  @impl true
  def load_row_details(id, actor, tenant_id), do: Loader.load_expanded(id, actor, tenant_id)

  @impl true
  def load_row(id, actor, tenant_id), do: Loader.load_base(id, actor, tenant_id)

  # A message has one body; the DOM id the control named does not matter.
  @impl true
  def body_content(assigns, _body_id, record_id) do
    tenant_id = assigns[:current_tenant_id]

    scope = MaskingReveal.body_scope(assigns, "wsm", record_id, "payload")

    case Loader.fetch_payload(record_id, tenant_id, scope) do
      {:ok, payload} -> {:ok, :text, payload}
      {:error, _reason} -> :error
    end
  end

  # -- sort --

  @impl true
  def sort_fields,
    do: ~w(id timestamp payload_size direction)a ++ ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :timestamp]
  @impl true
  def default_sort, do: {:timestamp, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host path direction session)
  @impl true
  def default_tree_group_keys, do: ~w(host path)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:path, "Path"},
      {:direction, "Direction"},
      {:session, "Session"},
      {:size, "Size"}
    ]
  end

  @impl true
  def tree_group_value("host", message) do
    case URI.parse(session_url(message)) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> "(no host)"
    end
  end

  def tree_group_value("path", message) do
    case URI.parse(session_url(message)) do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  def tree_group_value("direction", %{direction: "client_to_server"}), do: "Client → Server"
  def tree_group_value("direction", %{direction: "server_to_client"}), do: "Server → Client"
  def tree_group_value("direction", %{direction: other}), do: to_string(other || "(unknown)")

  def tree_group_value("session", message), do: short_session_id(message.session_id)

  @impl true
  def tree_leaf_sort_key(:host, message), do: tree_group_value("host", message)
  def tree_leaf_sort_key(:path, message), do: String.downcase(tree_group_value("path", message))
  def tree_leaf_sort_key(:direction, message), do: to_string(message.direction || "")
  def tree_leaf_sort_key(:session, message), do: to_string(message.session_id || "")
  def tree_leaf_sort_key(:size, message), do: message.payload_size || 0

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "messages"

  @impl true
  def timeline_batch("messages", request, continuation),
    do: Timeline.load_timeline_batch(request, continuation)

  def timeline_batch("bytes", request, continuation),
    do: TimelineBytes.load_timeline_batch(request, continuation)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets("bytes", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        avg: b.avg_payload_size || 0,
        max: b.max_payload_size || 0,
        total: b.total_payload_size || 0
      }
    end)
  end

  def format_timeline_buckets(_messages, buckets) do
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
      placeholder="wss://echo|chat"
    />
    <.alternera_filter_text_input
      label="Payload"
      id={FilterField.dom_id(@dom_prefix, "filters[payload]")}
      name="filters[payload]"
      value={@filters["payload"] || ""}
      placeholder="error|success"
    />
    <.alternera_filter_text_input
      label="Size"
      id={FilterField.dom_id(@dom_prefix, "filters[payload_size]")}
      name="filters[payload_size]"
      value={@filters["payload_size"] || ""}
      placeholder=">100&<1MB"
      error={Map.get(@filter_errors, :payload_size)}
    />
    <.alternera_filter_text_input
      label="Session ID"
      id={FilterField.dom_id(@dom_prefix, "filters[session_id]")}
      name="filters[session_id]"
      value={@filters["session_id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :session_id)}
    />
    <.alternera_filter_text_input
      label="Message ID"
      id={FilterField.dom_id(@dom_prefix, "filters[id]")}
      name="filters[id]"
      value={@filters["id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :id)}
    />
    <.alternera_filter_select
      label="Direction"
      name="filters[direction]"
      value={@filters["direction"] || ""}
      options={[
        {"All", ""},
        {"Client → Server", "client_to_server"},
        {"Server → Client", "server_to_client"}
      ]}
      id={@dom_prefix <> "ws-direction-filter"}
    />
    <.alternera_filter_select
      label="Type"
      name="filters[message_type]"
      value={@filters["message_type"] || ""}
      options={[{"All", ""}, {"Text", "text"}, {"Binary", "binary"}]}
      id={@dom_prefix <> "ws-message-type-filter"}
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
    <.websocket_message_table
      dom_prefix={@dom_prefix}
      table_layout={@table_layout}
      column_widths_event={@column_widths_event}
      extra_columns={ExtraColumns.of(table_columns())}
      id={@dom_prefix <> "ws-messages-stream"}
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
      peek={assigns[:peek]}
    />
    """
  end

  # The keys are the `data-col-id`s `websocket_message_table/1` gives its columns
  # (their labels, slugified), in its order.
  @impl true
  def table_columns do
    [
      %{key: "timestamp", label: "Timestamp", display: "block"},
      %{key: "url", label: "URL", display: "block"},
      %{key: "direction", label: "Direction", display: "block"},
      %{key: "size", label: "Size", display: "block"},
      %{key: "session", label: "Session", display: "block"},
      %{key: "seq", label: "Seq", display: "block"},
      %{key: "payload-preview", label: "Payload Preview", display: "block", fill: true},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Message ID", :id, :mono, "w-80"),
      ExtraColumns.column("Session ID", :session_id, :mono, "w-80"),
      ExtraColumns.column("Type", :message_type, :text, "w-24"),
      ExtraColumns.column("Opcode", :opcode, :integer, "w-20"),
      ExtraColumns.column("Truncated", :is_truncated, :bool, "w-24"),
      ExtraColumns.column("Masked", :is_masked, :bool, "w-24"),
      ExtraColumns.column("Compressed", :is_compressed, :bool, "w-28"),
      ExtraColumns.column("Fragmented", :is_fragmented, :bool, "w-28")
    ]
  end

  attr :row, :map, required: true
  attr :timezone, :string, required: true

  @impl true
  def tree_leaf(assigns) do
    ~H"""
    <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
      {format_tree_timestamp(@row.timestamp, @timezone)}
    </span>
    <.websocket_direction_badge direction={@row.direction} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {display_url(session_url(@row))}
    </span>
    <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap flex-shrink-0">
      {FormatHelpers.format_bytes(@row.payload_size, "")}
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
    <.websocket_message_details
      dom_prefix={@dom_prefix}
      message={@row}
      timezone={@timezone}
      peek={assigns[:peek]}
    />
    """
  end

  # -- helpers --

  defp session_url(%{_cached_session_url: url}) when is_binary(url), do: url
  defp session_url(%{session: %{upstream_url: url}}) when is_binary(url), do: url
  defp session_url(_message), do: ""

  # URL with the query string stripped for compact leaf display
  defp display_url(url), do: url |> String.split("?", parts: 2) |> hd()

  defp format_tree_timestamp(nil, _timezone), do: "-"

  defp format_tree_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end
end
