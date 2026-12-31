defmodule AlterneraWeb.Search.Targets.PipelineExecutions do
  @moduledoc """
  The pipeline execution search target: `/search?search_type=pipeline_executions`.

  One row per pipeline that ran on an exchange (`Pipelines.PipelineExecution`):
  each one the request matched, and each one a step of those called, which
  the Called by a step condition picks out.
  The Pipelines page's Executions tab shows the latest of them; this searches
  every one the tenant still keeps and charts them: how many succeeded and
  failed, the time spent in each pipeline's own steps (`step_time_us`) and
  the response time of the exchanges they ran on (`response_time_us`, copied
  from the exchange when the row is written). The tree groups by pipeline,
  revision, outcome and the exchange's host, method and status, and by the
  exchange's client and usage plan (copied onto the row like its outcome,
  `Proxy.RecordedClient`), labelled as the HTTP type labels them.

  A row carries everything but the `summary` (every step's outcome, which can
  be large); expanding it reads the full record and renders it through the
  Executions tab's `pipeline_execution_row_details/1`. Rows load their
  pipeline for its name; a pipeline deleted since gets its last name from its
  versions (`Pipelines.DeletedNames`).

  The simple form's Pipeline box matches pipeline names (an `exists` on the
  relationship), Pipeline ID the id, which the Executions tab's Open in
  Search link fills in. URL reads the path alone, as the HTTP type's does, so
  a masked query-param value is never matched. Client matches the client's
  recorded name or key, as the HTTP type's does
  (`QueryBuilder.apply_client_filter/2`); the timeline reads the same Ash
  query, so it needs no copy of its own.
  """
  use AlterneraWeb, :html
  use AlterneraWeb.Search.Target

  require Ash.Expr
  require Ash.Query
  require Logger

  import AlterneraWeb.Search.RowOpen, only: [row_open: 1]
  import AlterneraWeb.Components.AlterneraExpandableTable
  import AlterneraWeb.Components.HttpExchangeComponents, only: [method_badge: 1]

  import AlterneraWeb.Components.PipelineExecutionComponents,
    only: [pipeline_execution_row_details: 1, shown_url: 2]

  alias Alternera.Pipelines.DeletedNames
  alias Alternera.Pipelines.PipelineExecution
  alias Alternera.Proxy.QueryFilters
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Search.Fields
  alias Alternera.Search.QueryBuilder
  alias Alternera.Search.TimelinePipelineExecutions
  alias Alternera.Search.Types
  alias AlterneraWeb.Components.OutsideMark
  alias AlterneraWeb.Filters.FilterField
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.Search.ExtraColumns
  alias AlterneraWeb.Search.Targets.HttpExchanges

  # Every filter the simple form knows about, with its empty value. The
  # selects use "" for "All" so the generic active-filter count works. The
  # exchange's id is `exchange`, not `exchange_id`: that parameter selects
  # the HTTP type on any URL (`SearchLive.force_type_for_id_alias/1`).
  @default_filters %{
    "id" => "",
    "pipeline" => "",
    "pipeline_id" => "",
    "revision" => "",
    "outcome" => "",
    "method" => "",
    "host" => "",
    "url" => "",
    "status" => "",
    "min_time" => "",
    "error" => "",
    "client" => "",
    "exchange" => "",
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  @filter_keys ~w[id pipeline pipeline_id revision outcome method host url status min_time error
                  client exchange]

  @methods ~w(GET POST PUT PATCH DELETE HEAD OPTIONS)

  # Everything a table row renders; `summary` only comes with the details.
  @row_fields [
    :id,
    :tenant_id,
    :pipeline_id,
    :pipeline_revision,
    :exchange_id,
    :method,
    :original_url,
    :transformed_url,
    :conditions_matched,
    :success,
    :error_message,
    :step_time_us,
    :execution_time_us,
    :response_time_us,
    :status_code,
    :reductions,
    :outside_us,
    :outside_kinds,
    :client_ref,
    :client_name,
    :usage_plan_id,
    :inserted_at
  ]

  @timeline_graphs [
    {"executions", "Executions", "hero-chart-bar"},
    {"processing_time", "Processing Time", "hero-cpu-chip"},
    {"response_time", "Response Time", "hero-clock"},
    {"step_reductions", "Reductions", "hero-calculator"}
  ]

  # -- identity --

  @impl true
  def id, do: "pipeline_executions"
  @impl true
  def label, do: Types.fetch!(id()).label
  @impl true
  def subtitle, do: "Search and chart the pipelines that ran on recorded exchanges"
  @impl true
  def empty_message, do: "No pipeline executions found"
  @impl true
  def help_topic, do: :search_pipeline_executions
  @impl true
  def resource, do: Types.fetch!(id()).resource
  @impl true
  def table, do: Types.fetch!(id()).table
  @impl true
  def catalogue, do: Types.fetch!(id()).catalogue
  @impl true
  def id_param_alias, do: "execution_id"
  @impl true
  def timestamp_field, do: :inserted_at

  @impl true
  def log_summary(e) do
    %{
      id: String.slice(e.id, 0, 8),
      inserted_at: e.inserted_at,
      pipeline_id: e.pipeline_id,
      success: e.success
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
    |> FilterHelpers.validate_uuid_field(filters, "pipeline_id", :pipeline_id)
    |> FilterHelpers.validate_uuid_field(filters, "exchange", :exchange)
    |> validate_integer(filters, "revision", :revision)
    |> validate_number(filters, "min_time", :min_time)
  end

  defp validate_integer(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case Integer.parse(String.trim(value)) do
          {n, ""} when n > 0 -> errors
          _ -> Map.put(errors, atom_key, "Enter a whole number")
        end

      _ ->
        errors
    end
  end

  defp validate_number(errors, filters, key, atom_key) do
    case filters[key] do
      value when is_binary(value) and value != "" ->
        case Float.parse(String.trim(value)) do
          {n, ""} when n >= 0 -> errors
          _ -> Map.put(errors, atom_key, "Enter a number of milliseconds")
        end

      _ ->
        errors
    end
  end

  @impl true
  def build_simple_query(base_query, filters, _date_range) do
    base_query
    |> QueryBuilder.apply_uuid_filter(:id, filters["id"])
    |> QueryBuilder.apply_uuid_filter(:pipeline_id, filters["pipeline_id"])
    |> QueryBuilder.apply_uuid_filter(:exchange_id, filters["exchange"])
    |> apply_pipeline_name_filter(filters["pipeline"])
    |> apply_revision_filter(filters["revision"])
    |> apply_outcome_filter(filters["outcome"])
    |> apply_method_filter(filters["method"])
    |> apply_url_filter(filters["host"])
    |> apply_url_filter(filters["url"])
    |> QueryBuilder.apply_status_filter(filters["status"])
    |> apply_min_time_filter(filters["min_time"])
    |> apply_error_filter(filters["error"])
    |> QueryBuilder.apply_client_filter(filters["client"])
  end

  # A name, or `|` alternatives, matched against the pipeline's current
  # name. A deleted pipeline's executions have no pipeline to match.
  defp apply_pipeline_name_filter(query, value) when is_binary(value) and value != "" do
    case QueryBuilder.parse_or_terms(value) do
      [] ->
        query

      terms ->
        matches =
          terms
          |> Enum.map(fn term ->
            pattern = "%#{QueryFilters.escape_like_pattern(term)}%"
            Ash.Expr.expr(exists(pipeline, ilike(name, ^pattern)))
          end)
          |> Enum.reduce(fn term, acc -> Ash.Expr.expr(^acc or ^term) end)

        Ash.Query.filter(query, ^matches)
    end
  end

  defp apply_pipeline_name_filter(query, _value), do: query

  defp apply_revision_filter(query, value) when is_binary(value) and value != "" do
    case Integer.parse(String.trim(value)) do
      {revision, ""} ->
        Ash.Query.filter(query, pipeline_revision == ^revision)

      _ ->
        Logger.warning("[Search] Ignoring non-integer revision filter #{inspect(value)}")
        query
    end
  end

  defp apply_revision_filter(query, _value), do: query

  defp apply_outcome_filter(query, "succeeded"), do: Ash.Query.filter(query, success == true)
  defp apply_outcome_filter(query, "failed"), do: Ash.Query.filter(query, success == false)
  defp apply_outcome_filter(query, _any), do: query

  # The select only offers the known verbs; a hand-edited URL naming
  # anything else is logged and ignored.
  defp apply_method_filter(query, method) when method in @methods,
    do: Ash.Query.filter(query, method == ^method)

  defp apply_method_filter(query, ""), do: query
  defp apply_method_filter(query, nil), do: query

  defp apply_method_filter(query, other) do
    Logger.warning("[Search] Ignoring unknown pipeline execution method #{inspect(other)}")
    query
  end

  defp apply_url_filter(query, value) when is_binary(value) and value != "",
    do:
      QueryBuilder.apply_url_path_filter(
        query,
        QueryBuilder.parse_or_terms(value),
        Ash.Expr.ref(:original_url)
      )

  defp apply_url_filter(query, _value), do: query

  defp apply_min_time_filter(query, value) when is_binary(value) and value != "" do
    case Float.parse(String.trim(value)) do
      {ms, ""} ->
        us = Fields.PipelineExecution.milliseconds_to_us(ms)
        Ash.Query.filter(query, step_time_us >= ^us)

      _ ->
        Logger.warning("[Search] Ignoring non-numeric processing time filter #{inspect(value)}")
        query
    end
  end

  defp apply_min_time_filter(query, _value), do: query

  defp apply_error_filter(query, value) when is_binary(value) and value != "",
    do:
      QueryBuilder.apply_or_ilike_filter(
        query,
        QueryBuilder.parse_or_terms(value),
        :error_message
      )

  defp apply_error_filter(query, _value), do: query

  # -- rows --

  @impl true
  def select_fields(_filters), do: @row_fields
  @impl true
  def row_loads, do: [pipeline: [:name]]

  @impl true
  def prepare_rows(rows, tenant_id) do
    rows
    |> DeletedNames.put_on_executions(tenant_id)
    |> RecordedClient.put_plan_names(tenant_id)
    |> Enum.map(&Map.put(&1, :expanded, false))
  end

  @impl true
  def load_row_details(id, actor, tenant_id) do
    with {:ok, execution} <- read_one(id, nil, actor, tenant_id) do
      {:ok, Map.put(execution, :expanded, true)}
    end
  end

  @impl true
  def load_row(id, actor, tenant_id) do
    with {:ok, execution} <- read_one(id, @row_fields, actor, tenant_id) do
      {:ok, Map.put(execution, :expanded, false)}
    end
  end

  # Filters on the primary key, a UUIDv7, which the resource's
  # RequireTimeRange preparation accepts as a partition bound.
  defp read_one(id, select, actor, tenant_id) do
    with {:ok, id} <- cast_id(id) do
      query =
        PipelineExecution
        |> Ash.Query.filter(id == ^id)
        |> Ash.Query.load(row_loads())
        |> Ash.Query.limit(1)

      query = if select, do: Ash.Query.select(query, select), else: query

      case Ash.read_one(query, actor: actor, tenant: tenant_id) do
        {:ok, %PipelineExecution{} = execution} ->
          [execution] =
            [execution]
            |> DeletedNames.put_on_executions(tenant_id)
            |> RecordedClient.put_plan_names(tenant_id)

          {:ok, execution}

        {:ok, nil} ->
          Logger.warning("[Search] Pipeline execution #{id} not found")
          {:error, :not_found}

        {:error, reason} ->
          Logger.error("[Search] Failed to load pipeline execution #{id}: #{inspect(reason)}")
          {:error, reason}
      end
    end
  end

  defp cast_id(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        {:ok, uuid}

      :error ->
        Logger.warning("[Search] Ignoring non-UUID pipeline execution id #{inspect(id)}")
        {:error, :invalid_id}
    end
  end

  # An execution has no body for Prettify, Raw or Expand nested.
  @impl true
  def body_content(_assigns, _body_id, _record_id), do: :error

  # -- sort --

  @impl true
  def sort_fields,
    do:
      ~w(id inserted_at pipeline_revision step_time_us response_time_us status_code method)a ++
        ExtraColumns.sort_fields(table_columns())

  @impl true
  def unrestricted_sort_fields, do: [:id, :inserted_at]
  @impl true
  def default_sort, do: {:inserted_at, :desc}

  # -- tree --

  @impl true
  def tree_dimensions, do: ~w(pipeline revision outcome host method status client plan)
  @impl true
  def default_tree_group_keys, do: ~w(pipeline outcome)

  @impl true
  def tree_sorts do
    [
      {:time, "Time"},
      {:pipeline, "Pipeline"},
      {:processing_time, "Processing Time"},
      {:response_time, "Response Time"}
    ]
  end

  @impl true
  def tree_group_value("pipeline", row), do: pipeline_name(row)

  def tree_group_value("revision", row) do
    case row.pipeline_revision do
      revision when is_integer(revision) and revision > 0 -> "rev #{revision}"
      _ -> "(no revision)"
    end
  end

  def tree_group_value("outcome", %{success: true}), do: "Succeeded"
  def tree_group_value("outcome", %{success: false}), do: "Failed"
  def tree_group_value("outcome", _row), do: "(unknown)"
  def tree_group_value("host", row), do: host(row.original_url) || "(no host)"
  def tree_group_value("method", row), do: row.method || "(none)"
  def tree_group_value("status", %{status_code: code}) when is_integer(code), do: to_string(code)
  def tree_group_value("status", _row), do: "(no status)"

  # The exchange's client and plan, under the HTTP type's labels, so a
  # client's group reads the same on both.
  def tree_group_value(key, row) when key in ["client", "plan"],
    do: HttpExchanges.tree_group_value(key, row)

  @impl true
  def tree_leaf_sort_key(:pipeline, row), do: String.downcase(pipeline_name(row))
  def tree_leaf_sort_key(:processing_time, row), do: row.step_time_us || -1
  def tree_leaf_sort_key(:response_time, row), do: row.response_time_us || -1

  @impl true
  def tree_error?(row), do: row.success == false

  # -- timeline --

  @impl true
  def timeline_graphs, do: @timeline_graphs
  @impl true
  def default_timeline_graph, do: "executions"

  @impl true
  def timeline_batch("executions", request, continuation),
    do: TimelinePipelineExecutions.load_outcomes_batch(request, continuation)

  def timeline_batch("processing_time", request, continuation),
    do: TimelinePipelineExecutions.load_duration_batch(request, continuation, :step_time_us)

  def timeline_batch("response_time", request, continuation),
    do: TimelinePipelineExecutions.load_duration_batch(request, continuation, :response_time_us)

  def timeline_batch("step_reductions", request, continuation),
    do: TimelinePipelineExecutions.load_duration_batch(request, continuation, :reductions)

  def timeline_batch(unknown, _request, _continuation),
    do: {:error, "unsupported graph type: #{inspect(unknown)}"}

  @impl true
  def format_timeline_buckets("executions", buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        count: b.count,
        succeeded: b.succeeded,
        failed: b.failed
      }
    end)
  end

  # Microseconds, as the chart's formatMicroseconds wants, or a count of
  # reductions; nil for a bucket nothing was measured in, which the chart
  # draws as a gap.
  def format_timeline_buckets(_duration, buckets) do
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        count: b.count,
        avg: b.avg,
        p95: b.p95,
        max: b.max
      }
    end)
  end

  # -- rendering --

  attr :dom_prefix, :string, default: ""
  attr :filters, :map, required: true
  attr :filter_errors, :map, default: %{}

  @impl true
  def simple_fields(assigns) do
    assigns = assign(assigns, :method_options, [{"All", ""}] ++ Enum.map(@methods, &{&1, &1}))

    ~H"""
    <.alternera_filter_text_input
      label="Pipeline"
      id={FilterField.dom_id(@dom_prefix, "filters[pipeline]")}
      name="filters[pipeline]"
      value={@filters["pipeline"] || ""}
      placeholder="checkout|auth"
    />
    <.alternera_filter_select
      label="Outcome"
      name="filters[outcome]"
      value={@filters["outcome"] || ""}
      options={[{"All", ""}, {"Succeeded", "succeeded"}, {"Failed", "failed"}]}
      id={@dom_prefix <> "pipeline-execution-outcome-filter"}
    />
    <.alternera_filter_text_input
      label="Host"
      id={FilterField.dom_id(@dom_prefix, "filters[host]")}
      name="filters[host]"
      value={@filters["host"] || ""}
      placeholder="api.example.com"
    />
    <.alternera_filter_text_input
      label="URL"
      id={FilterField.dom_id(@dom_prefix, "filters[url]")}
      name="filters[url]"
      value={@filters["url"] || ""}
      placeholder="/api/orders"
    />
    <.alternera_filter_select
      label="Method"
      name="filters[method]"
      value={@filters["method"] || ""}
      options={@method_options}
      id={@dom_prefix <> "pipeline-execution-method-filter"}
    />
    <.alternera_filter_text_input
      label="Status"
      id={FilterField.dom_id(@dom_prefix, "filters[status]")}
      name="filters[status]"
      value={@filters["status"] || ""}
      placeholder="200|5xx"
    />
    <.alternera_filter_text_input
      label="Processing ≥ (ms)"
      id={FilterField.dom_id(@dom_prefix, "filters[min_time]")}
      name="filters[min_time]"
      value={@filters["min_time"] || ""}
      placeholder="0.5"
      error={Map.get(@filter_errors, :min_time)}
    />
    <.alternera_filter_text_input
      label="Revision"
      id={FilterField.dom_id(@dom_prefix, "filters[revision]")}
      name="filters[revision]"
      value={@filters["revision"] || ""}
      placeholder="3"
      error={Map.get(@filter_errors, :revision)}
    />
    <.alternera_filter_text_input
      label="Error"
      id={FilterField.dom_id(@dom_prefix, "filters[error]")}
      name="filters[error]"
      value={@filters["error"] || ""}
      placeholder="timeout|refused"
    />
    <.alternera_filter_text_input
      label="Client"
      id={FilterField.dom_id(@dom_prefix, "filters[client]")}
      name="filters[client]"
      value={@filters["client"] || ""}
      placeholder="name|key"
    />
    <.alternera_filter_text_input
      label="Pipeline ID"
      id={FilterField.dom_id(@dom_prefix, "filters[pipeline_id]")}
      name="filters[pipeline_id]"
      value={@filters["pipeline_id"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :pipeline_id)}
    />
    <.alternera_filter_text_input
      label="Exchange ID"
      id={FilterField.dom_id(@dom_prefix, "filters[exchange]")}
      name="filters[exchange]"
      value={@filters["exchange"] || ""}
      placeholder="UUID..."
      error={Map.get(@filter_errors, :exchange)}
    />
    <.alternera_filter_text_input
      label="Execution ID"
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

  # Rendered inside a stream: the icons are literal spans and the pills
  # literal `alternera-pill` classes rather than <.icon> / <.alternera_badge>
  # (CLAUDE.md's stream carve-out).
  @impl true
  def results_table(assigns) do
    assigns = assign(assigns, :extra_columns, ExtraColumns.of(table_columns()))

    ~H"""
    <.alternera_expandable_table
      layout={@table_layout}
      widths_event={@column_widths_event}
      id={@dom_prefix <> "pipeline-executions-search-stream"}
      expanded_ids={@expanded_rows}
      expand_event="toggle_expand"
      rows={@stream}
      row_id={fn execution -> execution.id end}
      empty_message={@empty_message}
      timezone={@timezone}
      sort_field={@sort_field}
      sort_direction={@sort_direction}
      sort_event="sort"
      sort_restricted={@sort_restricted}
      unrestricted_sort_fields={unrestricted_sort_fields()}
    >
      <:col
        label="Timestamp"
        class="hidden sm:block w-60"
        type="datetime"
        field={:inserted_at}
        sortable
      >
      </:col>
      <:col :let={execution} label="Pipeline" class="w-80" field={:pipeline_revision} sortable>
        <div class="flex items-center gap-2 min-w-0">
          <span class="font-medium truncate" title={pipeline_name(execution)}>
            {pipeline_name(execution)}
          </span>
          <span
            :if={execution.pipeline_revision}
            title="The revision of the pipeline that ran"
            class="alternera-pill alternera-pill-gray font-mono flex-shrink-0"
          >
            rev {execution.pipeline_revision}
          </span>
        </div>
      </:col>
      <:col :let={execution} label="Outcome" class="w-32">
        <span
          :if={execution.success}
          class="alternera-pill alternera-pill-round alternera-pill-green"
        >
          <span class="hero-check-circle w-3 h-3 mr-1" /> Success
        </span>
        <span
          :if={execution.success == false}
          class="alternera-pill alternera-pill-round alternera-pill-red"
          title={execution.error_message}
        >
          <span class="hero-x-circle w-3 h-3 mr-1" /> Failed
        </span>
      </:col>
      <:col
        :let={execution}
        label="Processing"
        class="hidden md:block w-32"
        field={:step_time_us}
        sortable
      >
        <span
          :if={execution.step_time_us}
          title="Time in this pipeline's own steps, every phase"
        >
          {format_us(execution.step_time_us)}
        </span>
        <span :if={!execution.step_time_us} class="text-gray-400">-</span>
      </:col>
      <:col
        :let={execution}
        label="Response"
        class="hidden md:block w-28"
        field={:response_time_us}
        sortable
      >
        <span :if={execution.response_time_us} title="The exchange's response time">
          {format_us(execution.response_time_us)}
        </span>
        <span :if={!execution.response_time_us} class="text-gray-400">-</span>
      </:col>
      <:col :let={execution} label="Status" class="hidden sm:block w-24" field={:status_code} sortable>
        <span :if={execution.status_code} class="font-mono">{execution.status_code}</span>
        <span :if={!execution.status_code} class="text-gray-400">-</span>
      </:col>
      <:col
        :let={execution}
        label="Method"
        class="hidden sm:block w-24"
        field={:method}
        sortable
      >
        <.method_badge method={execution.method || "GET"} />
      </:col>
      <:col :let={execution} label="URL">
        <div class="truncate font-mono" data-title-from-text>
          {shown_url(execution, :original_url)}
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
        <ExtraColumns.cell column={extra} row={row} timezone={@timezone} />
      </:col>
      <:row_action :let={execution} :if={@open_rows?} wide>
        <.row_open
          :if={execution.exchange_id}
          item={"pipeline-executions:#{execution.exchange_id}"}
          what="the exchange's pipeline executions"
        />
      </:row_action>
      <:expanded :let={execution}>
        <.pipeline_execution_row_details
          dom_prefix={@dom_prefix}
          execution={execution}
          timezone={@timezone}
        />
      </:expanded>
    </.alternera_expandable_table>
    """
  end

  # The keys are the `data-col-id`s `alternera_expandable_table/1` gives the
  # columns above (their labels, slugified), in their order.
  @impl true
  def table_columns do
    [
      %{key: "timestamp", label: "Timestamp", display: "block"},
      %{key: "pipeline", label: "Pipeline", display: "block"},
      %{key: "outcome", label: "Outcome", display: "block"},
      %{key: "processing", label: "Processing", display: "block"},
      %{key: "response", label: "Response", display: "block"},
      %{key: "status", label: "Status", display: "block"},
      %{key: "method", label: "Method", display: "block"},
      %{key: "url", label: "URL", display: "block", fill: true},
      # Hidden until a layout shows them (ExtraColumns).
      ExtraColumns.column("Engine Time", :execution_time_us, :duration_us, "w-28"),
      ExtraColumns.column("Reductions", :reductions, :integer, "w-28", outside: &outside_title/1),
      ExtraColumns.column("Error Message", :error_message, :text, "w-80"),
      ExtraColumns.column("Client", &client_column/1, :text, "w-40"),
      ExtraColumns.column("Usage Plan", &usage_plan_column/1, :text, "w-40"),
      ExtraColumns.column("Execution ID", :id, :mono, "w-80"),
      ExtraColumns.column("Pipeline ID", :pipeline_id, :mono, "w-80"),
      ExtraColumns.column("HTTP Exchange", :exchange_id, :mono, "w-80")
    ]
  end

  attr :row, :map, required: true
  attr :timezone, :string, required: true

  @impl true
  def tree_leaf(assigns) do
    ~H"""
    <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
      {FormatHelpers.format_timestamp(@row.inserted_at, @timezone)}
    </span>
    <.method_badge method={@row.method || "GET"} />
    <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
      {shown_url(@row, :original_url)}
    </span>
    <span :if={@row.step_time_us} class="text-xs text-gray-500 dark:text-gray-300 flex-shrink-0">
      {format_us(@row.step_time_us)}
    </span>
    <span :if={@row.success == false} class="alternera-pill alternera-pill-round alternera-pill-red">
      Failed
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
    <.pipeline_execution_row_details dom_prefix={@dom_prefix} execution={@row} timezone={@timezone} />
    """
  end

  # -- helpers --

  # The Client and Usage Plan columns read as the tree's levels do; an empty
  # cell for an exchange that did not sign in or was counted against no plan.
  defp client_column(row) do
    if Map.get(row, :client_ref), do: tree_group_value("client", row)
  end

  defp usage_plan_column(row) do
    if Map.get(row, :usage_plan_id), do: tree_group_value("plan", row)
  end

  # The pipeline's name: its current one, the last one it had when it has
  # been deleted since, or its short id when neither is known.
  defp pipeline_name(execution) do
    case Map.get(execution, :pipeline) do
      %{name: name} when is_binary(name) and name != "" ->
        name

      _ ->
        case DeletedNames.deleted_name(execution) do
          name when is_binary(name) -> "#{name} (deleted)"
          nil -> short_pipeline_id(execution.pipeline_id)
        end
    end
  end

  defp short_pipeline_id(id) when is_binary(id), do: "Pipeline #{String.slice(id, 0, 8)}…"
  defp short_pipeline_id(_id), do: "Unknown pipeline"

  defp host(url) when is_binary(url) do
    case URI.parse(url) do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> nil
    end
  end

  defp host(_url), do: nil

  # The `!` on the Reductions column: the execution's steps ran work outside
  # the BEAM that the count leaves out (`PipelineExecution.outside_kinds`).
  defp outside_title(row) do
    case Map.get(row, :outside_kinds) do
      [_ | _] = kinds ->
        OutsideMark.title(:steps, Map.get(row, :outside_us), kinds)

      _none ->
        nil
    end
  end
end
