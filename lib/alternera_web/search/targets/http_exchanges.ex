defmodule AlterneraWeb.Search.Targets.HttpExchanges do
  @moduledoc """
  The HTTP exchange search target: `/search` and `/search?search_type=http`.

  Everything here used to be inline in `SearchLive`; the mechanics stayed
  there and the HTTP-specific decisions moved here (see
  `AlterneraWeb.Search.Target`).
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Logger

  import AlterneraWeb.Components.Badge, only: [badge: 1]
  import AlterneraWeb.Components.HttpExchangeComponents
  import AlterneraWeb.Filters.AlterneraFilterCheckboxGroup

  alias Alternera.MaskedSearch
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.SiteCache
  alias Alternera.Search.{QueryBuilder, Timeline}
  alias Alternera.Search.{TimelineBodySize, TimelineResponseTime, TimelineStatusCodes}
  alias Alternera.Search.Types
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Components.Duration
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.Live.Shared.ExchangePipelineChanges
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.Search.ExtraColumns

  # The extra columns' fields (`table_columns/0`) that the built-in ones
  # do not select already.
  @extra_column_fields [
    :auth_method,
    :auth_ip,
    :forwarded_host,
    :forwarded_url,
    :first_byte_response_time_us,
    :inbound_connection_id,
    :outbound_connection_id
  ]

  # Base fields needed for table display (excludes large body/header fields)
  @table_display_fields [
    :id,
    :method,
    :url,
    :requested_at,
    :request_body_size,
    :request_storage_type,
    :request_is_truncated,
    :request_body_decompressed,
    :status_code,
    :response_time_us,
    :responded_at,
    :response_body_size,
    :response_storage_type,
    :response_is_truncated,
    :response_body_decompressed,
    :retry_count,
    :applied_pipeline_ids,
    :applied_pipeline_revisions,
    :pipeline_evaluation_mode,
    :pipeline_evaluation_time_us,
    :compiled_pipelines_version,
    # Feature 044: the Timing section's Test matching field and its mode
    :test_matching_time_us,
    :test_matching_mode,
    :upstream_protocol,
    :client_protocol,
    :protocol_negotiated,
    :alpn_protocol,
    :http2_stream_id,
    :http2_multiplexed,
    :client_ip,
    :client_id,
    # Who the client was (`Proxy.RecordedClient`): the Client column and the
    # tree's client and plan levels.
    :client_ref,
    :client_name,
    :usage_plan_id,
    :direction,
    # Feature 038
    :termination,
    :termination_phase,
    :termination_reason,
    :response_delivered_bytes,
    :response_advertised_bytes,
    # Feature 043: a pipeline's own answer and the exchange whose Request
    # step made this call; what happened to the upstream and whether On
    # error ran. The outcome pills read them.
    :answered_by,
    :upstream,
    :on_error,
    :parent_exchange_id,
    # Feature 054: the trace, when it is not the exchange's own id.
    :trace_id,
    # The exchange's recorded facts (ExchangeMetadata): the detail's
    # Metadata field and the test badge's kind.
    :metadata
  ]

  # Fields a headers / query-params / body filter needs loaded to match on.
  @text_filter_fields [
    :request_headers,
    :response_headers,
    :query_params,
    :request_text_body,
    :response_text_body
  ]

  # Every filter the simple form knows about, with its empty/default value.
  # This is the single source of truth for both initial mount and "Clear" —
  # adding a new filter field here is what makes the Clear button reset it.
  @default_filters %{
    "id" => "",
    "methods" => [],
    "status" => "",
    "protocol" => "",
    "client_protocol" => "",
    "url" => "",
    "query_params" => "",
    "headers" => "",
    "body" => "",
    "response_time_min" => "",
    "response_time_max" => "",
    "request_body_size" => "",
    "response_body_size" => "",
    "connection_id" => "",
    "client" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  # Canonical list of URL params that map to user-facing filter inputs.
  # Seeds the filter form from the URL AND decides whether a URL is a deep
  # link that auto-runs the search; deriving both from one list keeps them
  # from drifting.
  @filter_keys ~w[id status protocol client_protocol url query_params headers
                  body response_time_min response_time_max request_body_size
                  response_body_size connection_id client]

  @timeline_graphs [
    {"requests", "Requests", "hero-chart-bar"},
    {"status_codes", "Status Codes", "hero-signal"},
    {"response_time", "Response Time", "hero-clock"},
    {"body_size", "Body Size", "hero-scale"}
  ]

  # -- identity --

  @impl true
  def id, do: "http"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and filter through historical proxy requests and responses"
  @impl true
  def empty_message, do: "No HTTP exchanges found"
  @impl true
  def help_topic, do: :search_http
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "exchange_id"
  @impl true
  def timestamp_field, do: :requested_at

  @impl true
  def log_summary(e) do
    %{
      id: String.slice(e.id, 0, 8),
      requested_at: e.requested_at,
      method: e.method,
      status: e.status_code
    }
  end

  # -- simple mode --

  @impl true
  def default_filters, do: @default_filters
  @impl true
  def filter_keys, do: @filter_keys
  @impl true
  def list_filter_keys, do: ["methods"]

  @impl true
  def validate_filters(filters) do
    %{}
    |> FilterHelpers.validate_size_field(filters, "request_body_size", :request_body_size)
    |> FilterHelpers.validate_size_field(filters, "response_body_size", :response_body_size)
    |> FilterHelpers.validate_uuid_field(filters, "id", :id)
    |> FilterHelpers.validate_uuid_field(filters, "connection_id", :connection_id)
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> QueryBuilder.apply_id_filter(filters["id"])
    |> QueryBuilder.apply_method_filter(filters["methods"])
    |> QueryBuilder.apply_url_filter(filters["url"])
    |> QueryBuilder.apply_status_filter(filters["status"])
    |> QueryBuilder.apply_protocol_filter(filters["protocol"])
    |> QueryBuilder.apply_client_protocol_filter(filters["client_protocol"])
    |> QueryBuilder.apply_response_time_filter(
      filters["response_time_min"],
      filters["response_time_max"]
    )
    |> QueryBuilder.apply_body_size_filter(:request_body_size, filters["request_body_size"])
    |> QueryBuilder.apply_body_size_filter(:response_body_size, filters["response_body_size"])
    |> QueryBuilder.apply_headers_filter(filters["headers"])
    |> QueryBuilder.apply_query_params_filter(filters["query_params"])
    |> QueryBuilder.apply_body_filter(filters["body"])
    |> QueryBuilder.apply_connection_id_filter(filters["connection_id"])
    |> QueryBuilder.apply_client_filter(filters["client"])
  end

  # The timeline's simple-mode counts are hand-written Ecto on the
  # schemaless table rather than a conversion of the Ash query above; the two
  # were written side by side and kept that way so the HTTP counts do not
  # change with the target extraction. `masked` is the tenant's strip
  # configuration (MaskedSearch.config/1) or nil; the header, query-param and
  # body filters search the same stripped forms the results query does, so
  # the per-bucket counts agree with the table.
  @impl true
  def simple_timeline_ecto(base_query, filters, masked) do
    {:ok, apply_simple_filters_to_ecto(base_query, filters, masked)}
  end

  # -- rows --

  @impl true
  def select_fields(filters) do
    if needs_extra_fields_for_filters?(filters) do
      @table_display_fields ++ @extra_column_fields ++ @text_filter_fields
    else
      @table_display_fields ++ @extra_column_fields
    end
  end

  defp needs_extra_fields_for_filters?(filters) do
    filters["headers"] not in [nil, ""] or
      filters["query_params"] not in [nil, ""] or
      filters["body"] not in [nil, ""]
  end

  @impl true
  def row_loads do
    [
      # Calculations over `applied_pipeline_ids` and `executed_test_id`,
      # not columns: loaded, never selected.
      :pipelines_applied,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      # The pipelines' time, whole, in two halves, the execution half's
      # two phases and the part of them spent on outbound calls, and their
      # steps' reductions (calculations over `metadata`): the in-memory sort
      # of a scan reads them off the row like a column.
      :pipeline_time_us,
      :pipeline_match_us,
      :pipeline_execution_us,
      :pipeline_request_us,
      :pipeline_response_us,
      :pipeline_outbound_us,
      :pipeline_reductions,
      # Mock or spy (the `test_kind` fact of `metadata`), for its column.
      :test_kind,
      # Which draft ran (the `draft` fact), for its column.
      :draft_ran,
      client: Ash.Query.select(Alternera.Accounts.Client, [:id, :username, :display_name])
    ]
  end

  @impl true
  def prepare_rows(exchanges, tenant_id) do
    plan_names =
      RecordedClient.plan_names(tenant_id, Enum.map(exchanges, &Map.get(&1, :usage_plan_id)))

    Enum.map(exchanges, fn exchange ->
      exchange
      |> Map.put(:usage_plan_name, Map.get(plan_names, Map.get(exchange, :usage_plan_id)))
      |> Map.put(:expanded, false)
    end)
  end

  # Fetches the full exchange record (bodies/headers loaded) for expanded
  # display. Shared by the table row expansion and the tree leaf expansion.
  @impl true
  def load_row_details(exchange_id, actor, tenant_id) do
    case Ash.get(HttpExchange, exchange_id,
           actor: actor,
           tenant: tenant_id,
           load: [
             :client,
             :request_text_body,
             :request_binary_body,
             :response_text_body,
             :response_binary_body,
             :request_headers,
             :response_headers,
             :query_params,
             # Calculations the detail reads (derived from stored columns)
             :user_agent,
             :pipelines_applied,
             :test_executed
           ]
         ) do
      {:ok, loaded_exchange} ->
        {:ok,
         loaded_exchange
         |> Map.put(:expanded, true)
         |> RecordedClient.put_plan_name(tenant_id)
         |> EnvironmentTag.put_environment(tenant_id)
         |> ExchangePipelineChanges.put(actor, tenant_id)
         |> BlockedAddressNote.put_reverse_site_upstream(actor, tenant_id)}

      {:error, error} ->
        {:error, error}
    end
  end

  @impl true
  def load_row(exchange_id, actor, tenant_id) do
    case Ash.get(HttpExchange, exchange_id,
           actor: actor,
           tenant: tenant_id,
           load: [:client, :pipelines_applied, :test_executed]
         ) do
      {:ok, exchange} ->
        {:ok, exchange}

      {:error, error} ->
        Logger.warning("[Search] Exchange #{exchange_id} not readable: #{inspect(error)}")
        {:error, :not_found}
    end
  end

  # The body-display controls address a body by its DOM id
  # ("body-response-<exchange id>"), which also says WHICH body of the exchange
  # to read. DataMasker resolves that body type to the request_*/response_*
  # columns, so it needs the whole exchange.
  @impl true
  def body_content(assigns, body_id, record_id) do
    with body_type when is_binary(body_type) <- body_type_from_id(body_id),
         field = if(body_type == "response", do: "response_body", else: "request_body"),
         scope = MaskingReveal.body_scope(assigns, "http", record_id, field),
         {:ok, exchange} <-
           load_row(record_id, assigns[:current_user], assigns[:current_tenant_id]) do
      Alternera.DataMasker.get_displayable_body_content(exchange, scope, body_type)
    else
      _ -> :error
    end
  end

  defp body_type_from_id(body_id) when is_binary(body_id) do
    cond do
      String.contains?(body_id, "probe") -> "probe"
      String.contains?(body_id, "response") -> "response"
      true -> nil
    end
  end

  defp body_type_from_id(_), do: nil

  # -- sort --

  @impl true
  def sort_fields,
    do:
      ~w(id requested_at method url status_code response_time_us pipeline_time_us pipeline_match_us
           pipeline_execution_us)a ++
        ExtraColumns.sort_fields(table_columns())

  # Always allowed (indexed / cheap) even when the result set is too large
  # for general column sorting. Must be a subset of sort_fields/0.
  @impl true
  def unrestricted_sort_fields, do: [:id, :requested_at]
  @impl true
  def default_sort, do: {:requested_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(host path url method status client plan)
  @impl true
  def default_tree_group_keys, do: ~w(host path)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:host, "Host"},
      {:path, "Path"},
      {:url, "URL"},
      {:method, "Method"},
      {:status, "Status"},
      {:pipeline_match, "Pipeline match"},
      {:pipeline_execution, "Pipeline execution"}
    ]
  end

  @impl true
  def tree_group_value("host", exchange) do
    # Hostnames are case-insensitive — normalize so grouping identity and
    # sort order agree.
    case URI.parse(exchange.url || "") do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> "(no host)"
    end
  end

  def tree_group_value("path", exchange) do
    case URI.parse(exchange.url || "") do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  def tree_group_value("url", exchange) do
    case tree_display_url(exchange.url) do
      "" -> "(no url)"
      url -> url
    end
  end

  def tree_group_value("method", exchange) do
    String.upcase(to_string(exchange.method || ""))
  end

  def tree_group_value("status", exchange) do
    case exchange.status_code do
      nil -> "Pending"
      code -> Integer.to_string(code)
    end
  end

  # The client by the name it had then (`Proxy.RecordedClient`), else its
  # key; a request that did not sign in has neither.
  def tree_group_value("client", exchange) do
    case {Map.get(exchange, :client_name), Map.get(exchange, :client_ref)} do
      {name, _key} when is_binary(name) and name != "" -> name
      {_name, key} when is_binary(key) -> key
      _ -> "(not signed in)"
    end
  end

  # The usage plan the request was counted against, by its current name.
  def tree_group_value("plan", exchange) do
    case {Map.get(exchange, :usage_plan_name), Map.get(exchange, :usage_plan_id)} do
      {name, _id} when is_binary(name) -> name
      {nil, id} when is_binary(id) -> "(deleted plan)"
      _ -> "(no plan)"
    end
  end

  @impl true
  def tree_leaf_sort_key(:url, exchange),
    do: exchange.url |> QueryBuilder.url_path() |> String.downcase()

  def tree_leaf_sort_key(:host, exchange), do: tree_group_value("host", exchange)
  def tree_leaf_sort_key(:path, exchange), do: String.downcase(tree_group_value("path", exchange))
  def tree_leaf_sort_key(:method, exchange), do: String.upcase(to_string(exchange.method || ""))
  # Pending exchanges (nil status) sort as the maximum status value: last in
  # the default ascending direction, first when the direction is flipped.
  def tree_leaf_sort_key(:status, exchange), do: exchange.status_code || 1_000_000
  # A row whose time is unknown (nil) sorts as the largest, as the table's
  # sort does.
  def tree_leaf_sort_key(:pipeline_match, exchange), do: unknown_last(exchange.pipeline_match_us)

  def tree_leaf_sort_key(:pipeline_execution, exchange),
    do: unknown_last(exchange.pipeline_execution_us)

  @impl true
  def tree_error?(%{status_code: code}) when is_integer(code), do: code >= 400
  def tree_error?(_), do: false

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "requests"

  @impl true
  def timeline_batch("requests", request, continuation),
    do: Timeline.load_timeline_batch(request, continuation)

  def timeline_batch("status_codes", request, continuation),
    do: TimelineStatusCodes.load_timeline_batch(request, continuation)

  def timeline_batch("response_time", request, continuation),
    do: TimelineResponseTime.load_timeline_batch(request, continuation)

  def timeline_batch("body_size", request, continuation),
    do: TimelineBodySize.load_timeline_batch(request, continuation)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets("requests", buckets) do
    Enum.map(buckets, fn b ->
      %{t: DateTime.to_iso8601(b.bucket_start), count: b.count}
    end)
  end

  def format_timeline_buckets("status_codes", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        status_2xx: Map.get(b, :status_2xx, 0),
        status_3xx: Map.get(b, :status_3xx, 0),
        status_4xx: Map.get(b, :status_4xx, 0),
        status_5xx: Map.get(b, :status_5xx, 0)
      }
    end)
  end

  def format_timeline_buckets("response_time", buckets) do
    # Microseconds, as stored and as the chart's formatMicroseconds reads
    # them; nil (no completed exchange) is a gap in the chart.
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        avg: b.avg_response_time,
        p95: b.p95_response_time,
        max: b.max_response_time
      }
    end)
  end

  def format_timeline_buckets("body_size", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        # Use || 0 rather than Map.get default — Map.get only falls back when the key is
        # absent, not when the value is nil. MAX() returns nil for empty buckets.
        request_size: b.avg_request_size || 0,
        response_size: b.avg_response_size || 0,
        max_request_size: b.max_request_size || 0,
        max_response_size: b.max_response_size || 0
      }
    end)
  end

  def format_timeline_buckets(_unknown, buckets), do: format_timeline_buckets("requests", buckets)

  # -- rendering --

  attr :dom_prefix, :string, default: ""
  attr :filters, :map, required: true
  attr :filter_errors, :map, default: %{}

  @impl true
  def simple_fields(assigns) do
    ~H"""
    <.alternera_filter_checkbox_group
      label="Methods"
      id={FilterField.dom_id(@dom_prefix, "filters[methods][]")}
      name="filters[methods][]"
      options={["GET", "POST", "PUT", "DELETE", "PATCH", "OPTIONS", "HEAD", "CONNECT"]}
      selected={@filters["methods"] || []}
    />
    <.alternera_filter_text_input
      label="URL"
      id={FilterField.dom_id(@dom_prefix, "filters[url]")}
      name="filters[url]"
      value={@filters["url"] || ""}
      placeholder="orders|payments"
    />
    <.alternera_filter_text_input
      label="Body"
      id={FilterField.dom_id(@dom_prefix, "filters[body]")}
      name="filters[body]"
      value={@filters["body"] || ""}
      placeholder="error|success"
    />
    <.alternera_filter_text_input
      label="Headers"
      id={FilterField.dom_id(@dom_prefix, "filters[headers]")}
      name="filters[headers]"
      value={@filters["headers"] || ""}
      placeholder="json|xml"
    />
    <.alternera_filter_text_input
      label="Query Params"
      id={FilterField.dom_id(@dom_prefix, "filters[query_params]")}
      name="filters[query_params]"
      value={@filters["query_params"] || ""}
      placeholder="user_id|api_key"
    />
    <.alternera_filter_text_input
      label="Status"
      id={FilterField.dom_id(@dom_prefix, "filters[status]")}
      name="filters[status]"
      value={@filters["status"] || ""}
      placeholder="200|404|5xx"
    />
    <.alternera_filter_select
      label="Protocol (Server)"
      name="filters[protocol]"
      value={@filters["protocol"] || ""}
      options={[{"All", ""}, {"HTTP/1.x", "http1"}, {"HTTP/2", "http2"}, {"Unknown", "none"}]}
      id={@dom_prefix <> "protocol-filter"}
    />
    <.alternera_filter_select
      label="Client Protocol"
      name="filters[client_protocol]"
      value={@filters["client_protocol"] || ""}
      options={[{"All", ""}, {"HTTP/1.x", "http1"}, {"HTTP/2", "http2"}, {"Unknown", "none"}]}
      id={@dom_prefix <> "client-protocol-filter"}
    />
    <.alternera_filter_text_input
      label="Min Time (ms)"
      id={FilterField.dom_id(@dom_prefix, "filters[response_time_min]")}
      name="filters[response_time_min]"
      value={@filters["response_time_min"] || ""}
      placeholder="0"
      type="number"
    />
    <.alternera_filter_text_input
      label="Max Time (ms)"
      id={FilterField.dom_id(@dom_prefix, "filters[response_time_max]")}
      name="filters[response_time_max]"
      value={@filters["response_time_max"] || ""}
      placeholder="10000"
      type="number"
    />
    <.alternera_filter_text_input
      label="Req Size"
      id={FilterField.dom_id(@dom_prefix, "filters[request_body_size]")}
      name="filters[request_body_size]"
      value={@filters["request_body_size"] || ""}
      placeholder=">100&<1MB"
      error={Map.get(@filter_errors, :request_body_size)}
    />
    <.alternera_filter_text_input
      label="Resp Size"
      id={FilterField.dom_id(@dom_prefix, "filters[response_body_size]")}
      name="filters[response_body_size]"
      value={@filters["response_body_size"] || ""}
      placeholder=">100&<1MB"
      error={Map.get(@filter_errors, :response_body_size)}
    />
    <.alternera_filter_text_input
      label="Exchange ID"
      id={FilterField.dom_id(@dom_prefix, "filters[id]")}
      name="filters[id]"
      value={@filters["id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :id)}
    />
    <.alternera_filter_text_input
      label="Client"
      id={FilterField.dom_id(@dom_prefix, "filters[client]")}
      name="filters[client]"
      value={@filters["client"] || ""}
      placeholder="name|key"
    />
    <.alternera_filter_text_input
      label="Connection ID"
      id={FilterField.dom_id(@dom_prefix, "filters[connection_id]")}
      name="filters[connection_id]"
      value={@filters["connection_id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :connection_id)}
    />
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :open_rows?, :boolean, default: false
  attr :stream, :any, required: true
  attr :timezone, :string, required: true
  attr :displayed_count, :integer, required: true
  attr :empty_message, :string, required: true
  attr :search_mode, :string, required: true
  attr :recording_mode, :atom, required: true
  attr :masking_enabled, :boolean, required: true
  attr :mask_headers, :list, required: true
  attr :mask_query_params, :list, required: true
  attr :peek, :map, default: nil
  attr :tenant_id, :string, default: nil
  attr :probes_enabled, :boolean, required: true
  attr :can_create_test, :boolean, default: false
  attr :can_create_pipeline, :boolean, default: false
  attr :operator, :boolean, default: false
  attr :sort_field, :atom, required: true
  attr :sort_direction, :atom, required: true
  attr :sort_restricted, :boolean, required: true
  attr :expanded_rows, :any, required: true
  attr :return_to, :string, default: nil
  attr :table_layout, :string, default: nil
  attr :column_widths_event, :string, default: nil

  @impl true
  def results_table(assigns) do
    ~H"""
    <.http_exchange_table
      open_rows?={@open_rows?}
      dom_prefix={@dom_prefix}
      stream={@stream}
      timezone={@timezone}
      displayed_count={@displayed_count}
      empty_message={@empty_message}
      show_ignore_buttons={@recording_mode == :record_all}
      show_file_storage_buttons={true}
      show_filter_buttons={@search_mode == "advanced"}
      recording_mode={@recording_mode}
      masking_enabled={@masking_enabled}
      mask_headers={@mask_headers}
      mask_query_params={@mask_query_params}
      peek={assigns[:peek]}
      tenant_id={@tenant_id}
      probes_enabled={@probes_enabled}
      can_create_test={@can_create_test}
      can_create_pipeline={@can_create_pipeline}
      operator={@operator}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event="sort"
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={unrestricted_sort_fields()}
      expanded_rows={@expanded_rows}
      return_to={@return_to}
      group_toggle_event="toggle_details_group"
      table_layout={@table_layout}
      column_widths_event={@column_widths_event}
      extra_columns={ExtraColumns.of(table_columns())}
    />
    """
  end

  # The keys are the `data-col-id`s `http_exchange_table/1` gives its
  # columns (their labels, slugified), in its order; the display is each
  # cell's own where its responsive classes show it. Dir is a column only
  # where the reverse-proxy ingress can run, as in the table.
  @impl true
  def table_columns do
    [
      %{key: "timestamp", label: "Timestamp", display: "block"},
      %{key: "url", label: "URL", display: "block", fill: true},
      %{key: "method", label: "Method", display: "block"},
      %{key: "status", label: "Status", display: "block"},
      %{key: "dir", label: "Dir", display: "flex"},
      %{key: "protocol", label: "Protocol", display: "flex"},
      %{key: "time", label: "Time", display: "block"},
      %{key: "size", label: "Size", display: "block"},
      %{key: "pipelines", label: "Pipelines", display: "flex"},
      %{key: "test", label: "Test", display: "flex"},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Exchange ID", :id, :mono, "w-80"),
      ExtraColumns.column("Responded", :responded_at, :datetime, "w-48"),
      ExtraColumns.column("Client IP", :client_ip, :mono, "w-36"),
      ExtraColumns.column("Client", &client_column/1, :text, "w-40"),
      ExtraColumns.column("Usage Plan", &usage_plan_column/1, :text, "w-40"),
      ExtraColumns.column("Auth Method", :auth_method, :text, "w-32"),
      ExtraColumns.column("Auth IP", :auth_ip, :mono, "w-36"),
      ExtraColumns.column("Forwarded Host", :forwarded_host, :text, "w-48"),
      ExtraColumns.column("Forwarded URL", :forwarded_url, :url, "w-80"),
      ExtraColumns.column("ALPN", :alpn_protocol, :text, "w-24"),
      ExtraColumns.column("HTTP/2 Stream", :http2_stream_id, :integer, "w-28"),
      ExtraColumns.column("Multiplexed", :http2_multiplexed, :bool, "w-28"),
      ExtraColumns.column("TTFB", :first_byte_response_time_us, :duration_us, "w-24"),
      ExtraColumns.column("Request Size", :request_body_size, :bytes, "w-28"),
      ExtraColumns.column("Response Size", :response_body_size, :bytes, "w-28"),
      ExtraColumns.column("Delivered Bytes", :response_delivered_bytes, :bytes, "w-32"),
      ExtraColumns.column("Advertised Bytes", :response_advertised_bytes, :bytes, "w-32"),
      ExtraColumns.column("Retries", :retry_count, :integer, "w-20"),
      ExtraColumns.column("Outcome", :termination, :text, "w-32"),
      ExtraColumns.column("Outcome Phase", :termination_phase, :text, "w-32"),
      ExtraColumns.column("Outcome Reason", :termination_reason, :text, "w-40"),
      ExtraColumns.column("Answered By", :answered_by, :text, "w-32"),
      ExtraColumns.column("Upstream", :upstream, :text, "w-40"),
      ExtraColumns.column("On Error", :on_error, :text, "w-28"),
      ExtraColumns.column("Pipeline Time", :pipeline_time_us, :duration_us, "w-32"),
      ExtraColumns.column("Pipeline Match", :pipeline_match_us, :duration_us, "w-32"),
      ExtraColumns.column("Pipeline Execution", :pipeline_execution_us, :duration_us, "w-36"),
      ExtraColumns.column("Pipeline Request", :pipeline_request_us, :duration_us, "w-36"),
      ExtraColumns.column("Pipeline Response", :pipeline_response_us, :duration_us, "w-36"),
      ExtraColumns.column("Pipeline Outbound", :pipeline_outbound_us, :duration_us, "w-32"),
      ExtraColumns.column("Pipeline Engine", :pipeline_evaluation_time_us, :duration_us, "w-32"),
      ExtraColumns.column("Pipeline Reductions", :pipeline_reductions, :reductions, "w-32",
        outside: &outside_title/1
      ),
      ExtraColumns.column("Evaluation Mode", :pipeline_evaluation_mode, :text, "w-32"),
      ExtraColumns.column("Test Matching", :test_matching_time_us, :duration_us, "w-32"),
      ExtraColumns.column("Test Matching Mode", :test_matching_mode, :text, "w-36"),
      ExtraColumns.column("Test Kind", :test_kind, :text, "w-24"),
      ExtraColumns.column("Draft", :draft_ran, :text, "w-28"),
      ExtraColumns.column("Assertion Failed", :test_assertion_failed, :bool, "w-32"),
      ExtraColumns.column("Test ID", :executed_test_id, :mono, "w-80"),
      ExtraColumns.column("Test Execution", :test_execution_id, :mono, "w-80"),
      ExtraColumns.column("Trace ID", :trace_id, :mono, "w-80"),
      ExtraColumns.column("Called By", :parent_exchange_id, :mono, "w-80"),
      ExtraColumns.column("Inbound Connection", :inbound_connection_id, :mono, "w-80"),
      ExtraColumns.column("Outbound Connection", :outbound_connection_id, :mono, "w-80")
    ]
    |> Enum.filter(&(&1.key != "dir" or SiteCache.installation_enabled?()))
  end

  # The Client and Usage Plan columns read as the tree's levels do; an empty
  # cell for a request that did not sign in or was counted against no plan.
  defp client_column(row) do
    if Map.get(row, :client_ref), do: tree_group_value("client", row)
  end

  defp usage_plan_column(row) do
    if Map.get(row, :usage_plan_id), do: tree_group_value("plan", row)
  end

  attr :row, :map, required: true
  attr :timezone, :string, required: true

  @impl true
  def tree_leaf(assigns) do
    ~H"""
    <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
      {format_tree_timestamp(@row.requested_at, @timezone)}
    </span>
    <.method_badge method={@row.method} />
    <%= if @row.status_code do %>
      <.status_badge status_code={@row.status_code} />
    <% else %>
      <.badge variant="solid" class="text-xs">Pending</.badge>
    <% end %>
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {tree_display_url(@row.url)}
    </span>
    <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap flex-shrink-0">
      {Duration.format_us(@row.response_time_us, "")}
    </span>
    """
  end

  attr :dom_prefix, :string, default: ""
  attr :row, :map, required: true
  attr :timezone, :string, required: true
  attr :search_mode, :string, required: true
  attr :recording_mode, :atom, required: true
  attr :masking_enabled, :boolean, required: true
  attr :mask_headers, :list, required: true
  attr :mask_query_params, :list, required: true
  attr :peek, :map, default: nil
  attr :tenant_id, :string, default: nil
  attr :probes_enabled, :boolean, required: true
  attr :can_create_test, :boolean, default: false
  attr :can_create_pipeline, :boolean, default: false
  attr :operator, :boolean, default: false
  attr :return_to, :string, default: nil

  @impl true
  def row_details(assigns) do
    ~H"""
    <.http_exchange_details
      dom_id_prefix={@dom_prefix}
      exchange={@row}
      group_toggle_event="toggle_details_group"
      timezone={@timezone}
      masking_enabled={@masking_enabled}
      mask_headers={@mask_headers}
      mask_query_params={@mask_query_params}
      peek={assigns[:peek]}
      tenant_id={@tenant_id}
      recording_mode={@recording_mode}
      probes_enabled={@probes_enabled}
      can_create_test={@can_create_test}
      can_create_pipeline={@can_create_pipeline}
      operator={@operator}
      show_ignore_buttons={@recording_mode == :record_all}
      show_file_storage_buttons={true}
      show_filter_buttons={@search_mode == "advanced"}
      return_to={@return_to}
    />
    """
  end

  # Leaf row display helpers

  defp format_tree_timestamp(nil, _timezone), do: "-"

  defp format_tree_timestamp(timestamp, timezone) do
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} -> Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S")
      {:error, _} -> Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S")
    end
  end

  # URL with the query string stripped for compact leaf display
  defp tree_display_url(nil), do: ""

  defp tree_display_url(url) do
    url |> String.split("?", parts: 2) |> hd()
  end

  # -- simple-mode timeline: hand-written Ecto on the schemaless table --

  defp apply_simple_filters_to_ecto(query, filters, masked) do
    import Ecto.Query

    query
    |> apply_if(filters["id"], fn q, id ->
      # Support OR filter with | separator; validate UUIDs to prevent Postgrex errors.
      # This is a SCHEMALESS query ("http_exchanges"), so string uuids must be
      # dumped to their 16-byte binary form or Postgrex raises EncodeError.
      ids =
        id
        |> String.split("|")
        |> Enum.map(&String.trim/1)
        |> Enum.filter(&valid_uuid?/1)
        |> Enum.map(&Ecto.UUID.dump!/1)

      if ids == [], do: q, else: where(q, [e], e.id in ^ids)
    end)
    |> apply_if(filters["url"], fn q, url ->
      terms = QueryBuilder.parse_or_terms(url)

      case terms do
        [] ->
          q

        terms ->
          dyn =
            Enum.reduce(terms, dynamic([e], false), fn term, acc ->
              escaped = QueryBuilder.escape_like_pattern(term)

              # Path only, as QueryBuilder.apply_url_path_filter/3 matches it
              # for the results: the query string is not shown and may carry
              # masked params. The delimiter rides as a parameter because a
              # literal `?` in a fragment is a placeholder.
              dynamic(
                [e],
                ^acc or fragment("split_part(?, ?, 1) ILIKE ?", e.url, "?", ^"%#{escaped}%")
              )
            end)

          where(q, ^dyn)
      end
    end)
    |> apply_if(filters["methods"], fn q, methods when is_list(methods) and methods != [] ->
      where(q, [e], e.method in ^methods)
    end)
    |> apply_if(filters["status"], &apply_status_filter/2)
    |> apply_if(filters["protocol"], &apply_protocol_filter/2)
    |> apply_if(filters["client_protocol"], &apply_client_protocol_filter/2)
    |> apply_if(filters["query_params"], fn q, params ->
      terms = QueryBuilder.parse_or_terms(params)

      case terms do
        [] ->
          q

        terms ->
          dyn =
            Enum.reduce(terms, dynamic([e], false), fn term, acc ->
              escaped = QueryBuilder.escape_like_pattern(term)
              p = "%#{escaped}%"

              dynamic(
                [e],
                ^acc or ^MaskedSearch.ecto_json_ilike(masked, :query_params, :query_params, p)
              )
            end)

          where(q, ^dyn)
      end
    end)
    |> apply_if(filters["headers"], &apply_headers_filter(&1, &2, masked))
    |> apply_if(filters["body"], &apply_body_text_filter(&1, &2, masked))
    |> apply_if(filters["response_time_min"], &apply_response_time_min_filter/2)
    |> apply_if(filters["response_time_max"], &apply_response_time_max_filter/2)
    |> apply_if(filters["request_body_size"], &apply_request_body_size_filter/2)
    |> apply_if(filters["response_body_size"], &apply_response_body_size_filter/2)
    |> apply_if(filters["client"], &apply_client_filter/2)
  end

  # As `QueryBuilder.apply_client_filter/2` matches it for the results.
  defp apply_client_filter(query, value) do
    import Ecto.Query

    case QueryBuilder.parse_or_terms(value) do
      [] ->
        query

      terms ->
        dyn =
          Enum.reduce(terms, dynamic([e], false), fn term, acc ->
            pattern = "%#{QueryBuilder.escape_like_pattern(term)}%"
            dynamic([e], ^acc or ilike(e.client_name, ^pattern) or ilike(e.client_ref, ^pattern))
          end)

        where(query, ^dyn)
    end
  end

  defp apply_headers_filter(query, headers, masked) do
    import Ecto.Query

    case QueryBuilder.parse_or_terms(headers) do
      [] ->
        query

      terms ->
        dyn =
          Enum.reduce(terms, dynamic([e], false), fn term, acc ->
            p = "%#{QueryBuilder.escape_like_pattern(term)}%"

            dynamic(
              [e],
              ^acc or ^MaskedSearch.ecto_json_ilike(masked, :request_headers, :headers, p) or
                ^MaskedSearch.ecto_json_ilike(masked, :response_headers, :headers, p) or
                ^MaskedSearch.ecto_json_ilike(masked, :dropped_request_headers, :headers, p)
            )
          end)

        where(query, ^dyn)
    end
  end

  defp apply_body_text_filter(query, body, masked) do
    import Ecto.Query

    case QueryBuilder.parse_or_terms(body) do
      [] ->
        query

      terms ->
        dyn =
          Enum.reduce(terms, dynamic([e], false), fn term, acc ->
            p = "%#{QueryBuilder.escape_like_pattern(term)}%"

            dynamic(
              [e],
              ^acc or ^MaskedSearch.ecto_body_ilike(masked, :request_text_body, p) or
                ^MaskedSearch.ecto_body_ilike(masked, :response_text_body, p)
            )
          end)

        where(query, ^dyn)
    end
  end

  defp apply_response_time_min_filter(query, min) do
    import Ecto.Query

    case Integer.parse(min) do
      # User enters ms, convert to µs for comparison
      {min_val, _} -> where(query, [e], e.response_time_us >= ^(min_val * 1000))
      :error -> query
    end
  end

  defp apply_response_time_max_filter(query, max) do
    import Ecto.Query

    case Integer.parse(max) do
      # User enters ms, convert to µs for comparison
      {max_val, _} -> where(query, [e], e.response_time_us <= ^(max_val * 1000))
      :error -> query
    end
  end

  defp apply_request_body_size_filter(query, size_filter) do
    import Ecto.Query

    conditions = QueryBuilder.parse_size_conditions(size_filter)

    Enum.reduce(conditions, query, fn
      {:ok, :gt, size}, q -> where(q, [e], e.request_body_size > ^size)
      {:ok, :gte, size}, q -> where(q, [e], e.request_body_size >= ^size)
      {:ok, :lt, size}, q -> where(q, [e], e.request_body_size < ^size)
      {:ok, :lte, size}, q -> where(q, [e], e.request_body_size <= ^size)
      {:ok, :eq, size}, q -> where(q, [e], e.request_body_size == ^size)
      :error, q -> q
    end)
  end

  defp apply_response_body_size_filter(query, size_filter) do
    import Ecto.Query

    conditions = QueryBuilder.parse_size_conditions(size_filter)

    Enum.reduce(conditions, query, fn
      {:ok, :gt, size}, q -> where(q, [e], e.response_body_size > ^size)
      {:ok, :gte, size}, q -> where(q, [e], e.response_body_size >= ^size)
      {:ok, :lt, size}, q -> where(q, [e], e.response_body_size < ^size)
      {:ok, :lte, size}, q -> where(q, [e], e.response_body_size <= ^size)
      {:ok, :eq, size}, q -> where(q, [e], e.response_body_size == ^size)
      :error, q -> q
    end)
  end

  defp apply_if(query, nil, _fun), do: query
  defp apply_if(query, "", _fun), do: query
  defp apply_if(query, [], _fun), do: query
  defp apply_if(query, value, fun), do: fun.(query, value)

  defp valid_uuid?(str) do
    match?({:ok, _}, Ecto.UUID.cast(str))
  end

  defp apply_status_filter(query, status_str) do
    import Ecto.Query

    terms =
      status_str
      |> String.split("|")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    case terms do
      [] ->
        query

      terms ->
        dynamic_filter =
          Enum.reduce(terms, dynamic([e], false), fn term, acc ->
            term_filter = build_status_term_filter(term)
            dynamic([e], ^acc or ^term_filter)
          end)

        where(query, ^dynamic_filter)
    end
  end

  defp build_status_term_filter(term) do
    import Ecto.Query

    case term do
      "2xx" -> dynamic([e], e.status_code >= 200 and e.status_code < 300)
      "3xx" -> dynamic([e], e.status_code >= 300 and e.status_code < 400)
      "4xx" -> dynamic([e], e.status_code >= 400 and e.status_code < 500)
      "5xx" -> dynamic([e], e.status_code >= 500)
      code -> build_exact_status_filter(code)
    end
  end

  defp build_exact_status_filter(code) do
    import Ecto.Query

    case Integer.parse(code) do
      {code_int, ""} -> dynamic([e], e.status_code == ^code_int)
      _ -> dynamic([e], false)
    end
  end

  defp apply_protocol_filter(query, protocol) do
    import Ecto.Query

    case protocol do
      "http1" -> where(query, [e], ilike(e.upstream_protocol, ^"%1%"))
      "http2" -> where(query, [e], ilike(e.upstream_protocol, ^"%2%"))
      "none" -> where(query, [e], is_nil(e.upstream_protocol))
      _ -> query
    end
  end

  defp apply_client_protocol_filter(query, protocol) do
    import Ecto.Query

    case protocol do
      "http1" -> where(query, [e], ilike(e.client_protocol, ^"%1%"))
      "http2" -> where(query, [e], ilike(e.client_protocol, ^"%2%"))
      "none" -> where(query, [e], is_nil(e.client_protocol))
      _ -> query
    end
  end

  defp unknown_last(nil), do: {1, nil}
  defp unknown_last(us), do: {0, us}

  # The `!` on the Pipeline Reductions column: the steps ran work outside
  # the BEAM that the count leaves out (`pipeline_time.outside`).
  defp outside_title(row) do
    with metadata when is_map(metadata) and not is_struct(metadata) <- Map.get(row, :metadata),
         %{outside: [_ | _] = kinds} = time <-
           ExchangeMetadata.get(metadata, :pipeline_time) do
      OutsideMark.title(:steps, time.outside_us, kinds)
    else
      _none -> nil
    end
  end
end
