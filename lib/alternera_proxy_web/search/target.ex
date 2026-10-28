defmodule AlterneraProxyWeb.Search.Target do
  @moduledoc """
  One traffic type the Search page can search.

  `AlterneraProxyWeb.SearchLive` owns the mechanics every type shares — the
  time range expressed as UUIDv7 id bounds, the `SearchRepo` pool, the async
  search task with its cancel and watchdog, the chunked scan every search
  runs as, the whole-set sort and the sort-threshold lock, the table and
  tree views, URL sharing, saved searches and the palette. Everything that differs between
  an HTTP exchange and a WebSocket message is a callback here: the Ash
  resource and raw table, the simple form and its filters, the advanced
  field catalogue, the columns a row carries, how a row's details load, the
  sortable columns, the table columns a layout can arrange, the tree
  dimensions and the timeline graphs.

  Adding a traffic type is one module implementing this behaviour, one
  entry in the `@targets` list of `AlterneraProxyWeb.Search.Targets` and one
  `<:tab>` in the page's type strip (a literal, because the user-guide
  coverage test reads the template). `id/0` is the value of the `search_type` URL parameter.

  The four rendering callbacks are function components. Their templates
  live next to the target module and are rendered through
  `AlterneraProxyWeb.Search.TargetComponents.target_component/1`, the one
  place a runtime-chosen module meets HEEx.

  `use AlterneraProxyWeb.Search.Target` supplies overridable defaults for the
  callbacks that most types leave alone.
  """

  @type filters :: %{String.t() => String.t() | [String.t()]}
  @type date_range :: {DateTime.t() | nil, DateTime.t() | nil}
  @type row :: map()
  @type actor :: map() | nil
  @type tenant_id :: String.t() | nil
  @type sort :: {atom(), :asc | :desc}
  @type timeline_graph :: {id :: String.t(), label :: String.t(), icon :: String.t()}

  @typedoc """
  A column of the results table a table layout can show, hide, move and
  size. `key` is the column's `data-col-id` (its label, slugified, in
  `alternera_expandable_table`); `display` is the CSS display the cell has
  where the table's own responsive classes show it, so a layout can show it
  at any window width. `fill` marks the column that takes the width the
  others leave unless a layout names another (one per type); `extra` marks
  an extra column (`AlterneraProxyWeb.Search.ExtraColumns`).
  """
  @type table_column :: %{
          required(:key) => String.t(),
          required(:label) => String.t(),
          required(:display) => String.t(),
          optional(:fill) => boolean(),
          optional(:extra) => boolean()
        }

  # -- identity --

  @doc "The `search_type` URL value and the `<:tab id>` of the type strip."
  @callback id() :: String.t()
  @doc "Tab label."
  @callback label() :: String.t()
  @doc "Page subtitle under the Search History heading."
  @callback subtitle() :: String.t()
  @doc "Empty-state text for the table and tree."
  @callback empty_message() :: String.t()
  @doc "User-guide topic (`AlterneraProxyWeb.UserDocs.Help`) for this type."
  @callback help_topic() :: atom()
  @doc "The Ash resource searched."
  @callback resource() :: module()
  @doc """
  The raw table name for the two schemaless Ecto queries (the chunk
  boundary and the timeline base). Must be in `ScanCap.allowed_tables/0`.
  """
  @callback table() :: String.t()
  @doc "The `AlterneraProxy.Search.FieldCatalogue` for advanced mode."
  @callback catalogue() :: module()
  @doc """
  URL alias for the id filter used by deep links (`?exchange_id=` for HTTP).
  A bare alias with no time range derives a ±1h custom range from the id.
  """
  @callback id_param_alias() :: String.t()
  @doc "The row field holding the row's timestamp (`:requested_at`, `:timestamp`)."
  @callback timestamp_field() :: atom()
  @doc "A small map of a row for debug logging."
  @callback log_summary(row) :: map()

  # -- simple mode --

  @doc "Every simple filter with its empty value; the source of truth for mount and Clear."
  @callback default_filters() :: filters
  @doc "Scalar filter keys read from the URL (also what makes a URL a deep link)."
  @callback filter_keys() :: [String.t()]
  @doc "List-valued filter keys (`methods` for HTTP), read as `key[]`."
  @callback list_filter_keys() :: [String.t()]
  @doc "Field-level validation (size and uuid syntax); the date range is validated generically."
  @callback validate_filters(filters) :: %{atom() => String.t()}
  @doc """
  The simple filters applied to `base_query` — no select, sort, limit or
  date bound. `base_query` is `resource/0` already passed through
  `AlterneraProxy.Search.QueryBuilder.gate_masked_search/2` by the page, so
  every text filter over a masked column matches the masked form; build on
  it rather than on the resource.
  """
  @callback build_simple_query(base_query :: Ash.Query.t(), filters, date_range) ::
              Ash.Query.t()
  @doc """
  Simple-mode timeline query. `{:ok, ecto}` applies the filters by hand on
  the schemaless base query, matching sensitive columns through `masked`
  (`AlterneraProxy.Search.MaskedSearch.config/1`, nil to match them as
  stored); `:from_ash` converts `build_simple_query/3` through
  `Ash.Query.data_layer_query/1` instead.
  """
  @callback simple_timeline_ecto(Ecto.Query.t(), filters, masked :: map() | nil) ::
              {:ok, Ecto.Query.t()} | :from_ash

  # -- rows --

  @doc "Attributes selected for table rows; `filters` lets HTTP widen the select for text filters."
  @callback select_fields(filters) :: [atom()]
  @doc "`Ash.Query.load/2` argument applied to every page and chunk."
  @callback row_loads() :: list()
  @doc """
  Post-read per-row preparation (derived fields, `expanded: false`, and any
  masking the tenant's settings ask for on what the row shows). Rows are
  always masked: a viewer who may look at a masked value asks for it one
  at a time (`AlterneraProxyWeb.Live.Shared.MaskingReveal`).
  """
  @callback prepare_rows([row], tenant_id) :: [row]
  @doc "The full record for an expanded row (bodies, headers, session)."
  @callback load_row_details(String.t(), actor, tenant_id) :: {:ok, row} | {:error, term()}
  @doc "The list-shaped record for re-inserting a collapsed row."
  @callback load_row(String.t(), actor, tenant_id) :: {:ok, row} | {:error, term()}
  @doc """
  The body the display controls (Prettify, Raw, Expand nested) act on.
  `assigns` are the LiveView assigns; `body_id` is the DOM id the control
  named; `record_id` is the row id. The body is masked, unless the viewer
  is peeking at it (`MaskingReveal.body_scope/4`).
  """
  @callback body_content(map(), String.t(), String.t()) ::
              {:ok, :text, String.t()}
              | {:ok, :binary, binary()}
              | {:ok, :empty, String.t()}
              | :error

  # -- sort --

  @callback sort_fields() :: [atom()]
  @doc "Sorts allowed even when the result set exceeds the sort-row threshold."
  @callback unrestricted_sort_fields() :: [atom()]
  @callback default_sort() :: sort

  # -- tree --

  @callback tree_dimensions() :: [String.t()]
  @callback default_tree_group_keys() :: [String.t()]
  @doc "`{sort_atom, label}` pairs for the tree's Sort page by select; `:time` must be first."
  @callback tree_sorts() :: [{atom(), String.t()}]
  @callback tree_group_value(String.t(), row) :: String.t()
  @callback tree_leaf_sort_key(atom(), row) :: term()
  @doc "Whether a leaf counts towards a group's red error badge."
  @callback tree_error?(row) :: boolean()

  # -- timeline --

  @doc "Graphs offered in the timeline header, as `TimelineChart` wants them."
  @callback timeline_graphs() :: [timeline_graph]
  @callback default_timeline_graph() :: String.t()
  @doc "Loads one batch of buckets for a graph; same contract as `Search.Timeline.load_timeline_batch/2`."
  @callback timeline_batch(String.t(), map(), term() | nil) ::
              {:ok, [map()], term() | nil} | {:error, term()}
  @doc "Shapes buckets for the JS chart hook."
  @callback format_timeline_buckets(String.t(), [map()]) :: [map()]

  # -- rendering --

  @doc "The simple form's field grid (inside SimpleSearchTab's form)."
  @callback simple_fields(map()) :: Phoenix.LiveView.Rendered.t()
  @doc "The results table (wraps `alternera_expandable_table`)."
  @callback results_table(map()) :: Phoenix.LiveView.Rendered.t()
  @doc "The inner content of a tree leaf button."
  @callback tree_leaf(map()) :: Phoenix.LiveView.Rendered.t()
  @doc "The expanded details under a tree leaf."
  @callback row_details(map()) :: Phoenix.LiveView.Rendered.t()

  @doc """
  The results table's columns, in their built-in order, for table layouts
  (`AlterneraProxyWeb.Search.TableLayouts`). `[]`, the default, offers no
  layouts for the type.
  """
  @callback table_columns() :: [table_column]

  defmacro __using__(_opts) do
    quote do
      @behaviour AlterneraProxyWeb.Search.Target

      @impl true
      def list_filter_keys, do: []

      @impl true
      def simple_timeline_ecto(_base_query, _filters, _masked), do: :from_ash

      @impl true
      def prepare_rows(rows, _tenant_id), do: Enum.map(rows, &Map.put(&1, :expanded, false))

      @impl true
      def tree_error?(_row), do: false

      @impl true
      def log_summary(row), do: %{id: String.slice(row.id, 0, 8)}

      @impl true
      def table_columns, do: []

      defoverridable list_filter_keys: 0,
                     table_columns: 0,
                     simple_timeline_ecto: 3,
                     prepare_rows: 2,
                     tree_error?: 1,
                     log_summary: 1
    end
  end
end
