defmodule AlterneraWeb.Search.Targets.SslErrors do
  @moduledoc """
  The SSL error search target: `/search?search_type=ssl_errors`.

  The monitor's SSL Errors tab filters the live window; this searches every
  failed TLS handshake the tenant still keeps. The simple form carries the
  tab's filters (Host, Error Message, Inbound Conn ID, Direction) plus an
  Error Type select and the row's own id, the advanced tree uses
  `Alternera.Search.Fields.CertificateError`, and rows render through
  the tab's `CertificateErrorComponents` with the remedies turned off: the
  Skip / Import / Extract actions and Show connection are the monitor tab's
  events, and this page does not handle them.

  A row carries everything but the captured certificate and chain; expanding
  it reads the full record. There is no body, so the display controls have
  nothing to act on.
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Ash.Query
  require Logger

  import AlterneraWeb.CertificateErrorComponents,
    only: [
      certificate_error_table: 1,
      certificate_error_details: 1,
      direction_badge: 1,
      error_type_badge: 1,
      error_type_label: 1
    ]

  alias Alternera.Proxy.CertificateError
  alias Alternera.Search.{Fields, QueryBuilder, Timeline, TimelineErrorDirections}
  alias Alternera.Search.Types
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.Search.ExtraColumns

  # Every filter the simple form knows about, with its empty value. The
  # selects use "" for "All" so the generic active-filter count works.
  @default_filters %{
    "id" => "",
    "host" => "",
    "message" => "",
    "inbound_connection_id" => "",
    "direction" => "",
    "error_type" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id host message inbound_connection_id direction error_type]

  # Everything a table row renders. The PEM and the chain can be kilobytes
  # each and only the expanded details show them.
  @row_fields [
    :id,
    :host,
    :port,
    :error_direction,
    :error_type,
    :error_message,
    :occurred_at,
    :inbound_connection_id,
    :http_exchange_id,
    :instance_id
  ]

  @timeline_graphs [
    {"errors", "Errors", "hero-chart-bar"},
    {"error_directions", "By Direction", "hero-arrows-up-down"}
  ]

  # -- identity --

  @impl true
  def id, do: "ssl_errors"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical TLS handshake failures"
  @impl true
  def empty_message, do: "No SSL errors found"
  @impl true
  def help_topic, do: :search_ssl_errors
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "error_id"
  @impl true
  def timestamp_field, do: :occurred_at

  @impl true
  def log_summary(e) do
    %{
      id: String.slice(e.id, 0, 8),
      occurred_at: e.occurred_at,
      host: e.host,
      type: e.error_type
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
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> QueryBuilder.apply_uuid_filter(:id, filters["id"])
    |> QueryBuilder.apply_uuid_filter(
      :inbound_connection_id,
      filters["inbound_connection_id"]
    )
    |> apply_text_filter(:host, filters["host"])
    |> apply_text_filter(:error_message, filters["message"])
    |> apply_atom_filter(:error_direction, filters["direction"], [:upstream, :client_handshake])
    |> apply_atom_filter(
      :error_type,
      filters["error_type"],
      Fields.CertificateError.error_types()
    )
  end

  defp apply_text_filter(query, field, value) when is_binary(value) and value != "",
    do: QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(value), field)

  defp apply_text_filter(query, _field, _value), do: query

  # The select only offers known values; a hand-edited URL naming anything
  # else is logged and ignored rather than turned into an atom.
  defp apply_atom_filter(query, field, value, known) when is_binary(value) and value != "" do
    case Enum.find(known, &(Atom.to_string(&1) == value)) do
      nil ->
        Logger.warning("[Search] Ignoring unknown SSL error #{field} #{inspect(value)}")
        query

      atom ->
        Ash.Query.filter(query, ^Ash.Expr.ref(field) == ^atom)
    end
  end

  defp apply_atom_filter(query, _field, _value, _known), do: query

  # -- rows --

  @impl true
  def select_fields(_filters), do: @row_fields
  @impl true
  def row_loads, do: []

  @impl true
  def load_row_details(id, actor, tenant_id) do
    with {:ok, error} <- read_one(id, nil, actor, tenant_id) do
      {:ok, Map.put(error, :expanded, true)}
    end
  end

  @impl true
  def load_row(id, actor, tenant_id), do: read_one(id, @row_fields, actor, tenant_id)

  # Filters on the primary key, a UUIDv7, which the resource's
  # RequireTimeRange preparation accepts as a partition bound.
  defp read_one(id, select, actor, tenant_id) do
    with {:ok, id} <- cast_id(id) do
      query =
        CertificateError
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.limit(1)

      query = if select, do: Ash.Query.select(query, select), else: query

      case Ash.read_one(query, actor: actor, tenant: tenant_id) do
        {:ok, %CertificateError{} = error} ->
          {:ok, error}

        {:ok, nil} ->
          Logger.warning("[Search] SSL error #{id} not found")
          {:error, :not_found}

        {:error, reason} ->
          Logger.error("[Search] Failed to load SSL error #{id}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("[Search] Ignoring non-UUID SSL error id #{inspect(id)}")
        {:error, :invalid_id}
    end
  end

  # An SSL error has no body for Prettify, Raw or Expand nested.
  @impl true
  def body_content(_assigns, _body_id, _record_id), do: :error

  # -- sort --

  @impl true
  def sort_fields,
    do:
      ~w(id occurred_at host port error_type error_direction)a ++
        ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :occurred_at]
  @impl true
  def default_sort, do: {:occurred_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host error_type direction port)
  @impl true
  def default_tree_group_keys, do: ~w(host error_type)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:error_type, "Error Type"},
      {:direction, "Direction"},
      {:port, "Port"}
    ]
  end

  @impl true
  def tree_group_value("host", %{host: host}) when is_binary(host) and host != "",
    do: String.downcase(host)

  def tree_group_value("host", _error), do: "(no host)"
  def tree_group_value("error_type", error), do: error_type_label(error.error_type)
  def tree_group_value("direction", %{error_direction: :upstream}), do: "↑ Upstream"
  def tree_group_value("direction", %{error_direction: :client_handshake}), do: "↓ Client"

  def tree_group_value("direction", %{error_direction: other}),
    do: to_string(other || "(unknown)")

  def tree_group_value("port", error), do: to_string(error.port)

  @impl true
  def tree_leaf_sort_key(:host, error), do: tree_group_value("host", error)
  def tree_leaf_sort_key(:error_type, error), do: to_string(error.error_type || "")
  def tree_leaf_sort_key(:direction, error), do: to_string(error.error_direction || "")
  def tree_leaf_sort_key(:port, error), do: error.port || 0

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "errors"

  @impl true
  def timeline_batch("errors", request, continuation),
    do: Timeline.load_timeline_batch(request, continuation)

  def timeline_batch("error_directions", request, continuation),
    do: TimelineErrorDirections.load_timeline_batch(request, continuation)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets("error_directions", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        upstream: b.upstream,
        client_handshake: b.client_handshake
      }
    end)
  end

  def format_timeline_buckets(_errors, buckets) do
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
    assigns =
      assign(
        assigns,
        :error_type_options,
        [{"All", ""}] ++
          Enum.map(Fields.CertificateError.error_types(), &{error_type_label(&1), to_string(&1)})
      )

    ~H"""
    <.alternera_filter_text_input
      label="Host"
      id={FilterField.dom_id(@dom_prefix, "filters[host]")}
      name="filters[host]"
      value={@filters["host"] || ""}
      placeholder="api.example.com|cdn"
    />
    <.alternera_filter_text_input
      label="Error Message"
      id={FilterField.dom_id(@dom_prefix, "filters[message]")}
      name="filters[message]"
      value={@filters["message"] || ""}
      placeholder="issuer|expired"
    />
    <.alternera_filter_select
      label="Error Type"
      name="filters[error_type]"
      value={@filters["error_type"] || ""}
      options={@error_type_options}
      id={@dom_prefix <> "ssl-error-type-filter"}
    />
    <.alternera_filter_select
      label="Direction"
      name="filters[direction]"
      value={@filters["direction"] || ""}
      options={[{"All", ""}, {"Upstream", "upstream"}, {"Client", "client_handshake"}]}
      id={@dom_prefix <> "ssl-direction-filter"}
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
      label="Error ID"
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
    <.certificate_error_table
      dom_prefix={@dom_prefix}
      table_layout={@table_layout}
      column_widths_event={@column_widths_event}
      extra_columns={ExtraColumns.of(table_columns())}
      id={@dom_prefix <> "ssl-errors-stream"}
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

  # The keys are the `data-col-id`s `certificate_error_table/1` gives its columns
  # (their labels, slugified), in its order.
  @impl true
  def table_columns do
    [
      %{key: "timestamp", label: "Timestamp", display: "block"},
      %{key: "direction", label: "Direction", display: "block"},
      %{key: "host", label: "Host", display: "block"},
      %{key: "port", label: "Port", display: "block"},
      %{key: "error-type", label: "Error Type", display: "block"},
      %{key: "error-message", label: "Error Message", display: "block", fill: true},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Error ID", :id, :mono, "w-80"),
      ExtraColumns.column("HTTP Exchange", :http_exchange_id, :mono, "w-80"),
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
      {format_tree_timestamp(@row.occurred_at, @timezone)}
    </span>
    <.direction_badge direction={@row.error_direction} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {@row.host}:{@row.port}
    </span>
    <.error_type_badge type={@row.error_type} />
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :row, :map, required: true
  attr :timezone, :string, required: true
  attr :rest, :global, include: ~w()

  @impl true
  def row_details(assigns) do
    ~H"""
    <.certificate_error_details
      dom_prefix={@dom_prefix}
      error={@row}
      timezone={@timezone}
      actions={false}
    />
    """
  end

  # -- helpers --

  defp format_tree_timestamp(nil, _timezone), do: "-"

  defp format_tree_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end
end
