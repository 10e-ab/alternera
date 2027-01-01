defmodule AlterneraWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use AlterneraWeb, :live_view

  import AlterneraWeb.Components.SideNav, only: [side_nav: 1]

  import AlterneraWeb.Search.RowOpen, only: [row_open: 1]
  import AlterneraWeb.Search.TabComponents, only: [search_frame: 1, tab_summary: 1]
  import AlterneraWeb.Search.TargetComponents, only: [target_component: 1]

  import AlterneraWeb.Search.TableLayoutComponents,
    only: [columns_button: 1, columns_modal: 1, save_columns_button: 1]

  use AlterneraWeb.PaletteAction
  require Logger
  require Ash.Query
  require Ash.Sort
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.DatabaseHealth

  alias Alternera.Search.{QueryBuilder, QueryEncoder, QueryHelper, SavedSearch, Timeline}

  alias Alternera.MaskedSearch

  alias Alternera.SearchRepo
  alias Alternera.Settings
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Components.ItemLink
  alias AlterneraWeb.Components.MaskedValue
  alias AlterneraWeb.Components.PipelineExecutionsLink
  alias AlterneraWeb.Components.SaveAsExample
  alias AlterneraWeb.Components.SavePipelineTest
  alias AlterneraWeb.HtmlFormatter
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.Live.Hooks.VisibilityHook
  alias AlterneraWeb.Live.Shared.BodyDownload
  alias AlterneraWeb.Live.Shared.ExchangePipelineChanges
  alias AlterneraWeb.Live.Shared.ExpansionIds
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.TreePaths
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.OfflineGuard
  alias AlterneraWeb.Periods
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.FilterHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.Search.ResultCache
  alias AlterneraWeb.Search.TableLayouts
  alias AlterneraWeb.Search.Targets
  alias AlterneraWeb.Search.TimeRangeFilters
  alias AlterneraWeb.SystemsLive.Components, as: SystemsComponents
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.SearchItem
  alias AlterneraWeb.Workbench.TestEditorItem
  alias AlterneraWeb.XmlFormatter
  import AlterneraWeb.NotificationHelpers

  import AlterneraWeb.Components.TimelineChart

  import AlterneraWeb.Components.AlterneraExpandableTree,
    only: [tree_card: 1, group_name: 1, indent: 1]

  import AlterneraWeb.Components.ListToolbar, only: [organize_by: 1]
  import AlterneraWeb.Components.ListView, only: [view_toggle: 1]
  import AlterneraWeb.AlterneraEmptyState, only: [alternera_empty_state: 1]

  on_mount {AlterneraWeb.LiveUserAuth, :live_user_required}
  on_mount {AlterneraWeb.Search.ResultCache, :drop_replaced_tab}

  # Page size for pagination and stream limits
  @page_size 20

  # Tree view loads a much larger page so grouping is meaningful (grouped in memory)
  @tree_page_size 1000

  # The grouping dimensions of the tree view come from the target
  # (`target.tree_dimensions/0`); this sentinel is shared by all of them.
  # Sentinel used in `?search_group_by=` to mean "user explicitly chose no grouping".
  # Distinguishes from the param being absent (→ default grouping applies).
  @no_group_sentinel "none"

  # Memory check interval (30 seconds)
  @memory_check_interval 30_000

  # Ash's own task timeout around a search read: the repo's query timeout
  # (SearchRepo.query_timeout_ms/0, 35s by default) plus headroom, so the
  # database's error surfaces rather than Ash killing its task. 40s by default.
  @ash_read_headroom_ms 5_000
  defp ash_read_timeout_ms, do: SearchRepo.query_timeout_ms() + @ash_read_headroom_ms

  # Search task watchdog — fires if the async DB query hasn't responded in time,
  # so the LiveView can surface an error instead of staying stuck in
  # search_loading: true forever. Re-armed per chunk; one chunk task runs the
  # boundary query and then the Ash read, each with its own budget, plus room for
  # their pool checkouts (queue_interval is 30s). 105s by default.
  @search_watchdog_headroom_ms 30_000
  defp search_timeout_ms,
    do: SearchRepo.query_timeout_ms() + ash_read_timeout_ms() + @search_watchdog_headroom_ms

  # Number of time buckets queried per timeline Task (amortises the send→handle_info
  # round-trip overhead: 5 buckets/task reduces 84 round-trips to ~17 for a 14-day range)
  @timeline_batch_size 5

  # Chunked search: initial rows per chunk window. Adapts based on query speed.
  # Kept small so the first page of matches reaches the table quickly; fast
  # chunks double in size from here (see adapt_chunk_size/2).
  @initial_chunk_size 25_000
  @min_chunk_size 10_000
  # Tests override the opening chunk so a scan of a few dozen rows spans more
  # than one chunk; the adaptive floor follows it down so the override holds.
  # Read through `ScopedEnv`, so the override can be one test's own.
  defp initial_chunk_size,
    do: Alternera.ScopedEnv.get(:search_initial_chunk_size, @initial_chunk_size)

  defp chunk_size_floor, do: min(@min_chunk_size, initial_chunk_size())
  @max_chunk_size 1_000_000
  # Target chunk duration in ms — chunks faster than this grow, slower shrink
  @chunk_target_fast_ms 2_000
  @chunk_target_slow_ms 8_000

  # Per-chunk result limit — prevents any single chunk query from returning too many rows.
  # A window holding more matches than this is not skipped past: the scan
  # continues from the oldest row the chunk kept (handle_successful_chunk/11).
  @chunk_result_limit 500
  # Tests override it so a handful of rows makes a chunk result-limited
  # (through `ScopedEnv`, so the override can be one test's own).
  defp chunk_result_limit,
    do: Alternera.ScopedEnv.get(:search_chunk_result_limit, @chunk_result_limit)

  # Maximum accumulated results across all chunks — prevents unbounded memory growth
  @max_accumulated_results 10_000

  # Timeline loading watchdog, re-armed for every batch task: the task runs
  # @timeline_batch_size bucket queries one after another, each allowed the repo's
  # query timeout, plus room for the pool checkouts. 205s by default.
  @timeline_watchdog_headroom_ms 30_000
  defp timeline_timeout_ms,
    do: @timeline_batch_size * SearchRepo.query_timeout_ms() + @timeline_watchdog_headroom_ms

  # The sortable fields, the simple filters and their defaults, the tree
  # dimensions and the timeline graphs all come from the target
  # (`AlterneraWeb.Search.Target`). What the page keeps for itself is the
  # time range, which every type shares and a type switch preserves.
  # `time_at`: the earlier window the range's ‹ › stepped to, see `Periods`.
  @time_range_keys ~w[time_range date_from date_to time_at]

  # Filter keys that are not search filters: the time range and the page size.
  @non_filter_keys ["row_limit" | @time_range_keys]

  # URL keys that belong to one type's results and must not survive a switch
  # to another: the sort, the tree grouping, the table layout and the
  # expansion state. The
  # monitor forwards its own keys when it links here (`ScanCap`), so those are
  # dropped too.
  @type_scoped_keys ~w[search_sort search_dir search_group_by search_tree_sort search_tree_dir
                       search_expanded search_tree_expanded search_tree_exchanges advanced_query
                       websocket_messages_expanded ws_messages_page msg_url msg_direction monitor_tab
                       table_layout]

  # What a type switch keeps from the URL: the tenant, the time range, the
  # mode and the panel/chart state. Everything else describes the outgoing type.
  @switch_kept_keys ~w[tenant_id time_range date_from date_to search_tab timeline_collapsed
                       search_filters_collapsed search_view details_collapsed]

  # The assigns a type's results are made of, kept in `type_cache` while another
  # type is on screen so a switch back restores them instead of an empty page
  # (`stash_type_results/1`, `restore_type_results/3`). The list is the state a
  # switch resets today plus the settled scan (its cursor lets a resume carry
  # on) and the timeline's metadata and buckets. `view_mode` is not here: the
  # table/tree choice is kept across a switch, and the page is re-cut from the
  # accumulated rows for whichever view is current. The in-flight fields
  # (`search_ref`, task pids, timers, `timeline_loading`, `range_lookup`) are
  # not here either: a switch kills the tasks first and a snapshot is only
  # taken of a settled search, so they are reset on restore.
  @type_snapshot_keys ~w[
    filters filter_errors active_filter_count deep_link_time_range
    query_structure search_mode current_saved_search query_modified
    timeline_graph timeline_has_data timeline_resolution timeline_bucket_duration
    timeline_elapsed_ms timeline_count_accumulator timeline_outside timeline_buckets timeline_init
    total_count sort_restricted sort_row_threshold sort_field sort_direction
    count_within_sort_threshold range_within_sort_threshold
    search_elapsed_ms searched_at
    chunked_search_active next_chunk_upper current_chunk_size chunked_date_range
    current_chunk_index accumulated_results accumulated_count rows_scanned
    scan_complete scan_exhausted
    current_page expanded_rows
    tree_group_keys tree_sort tree_sort_dir tree_expanded tree_expanded_exchanges
    tree_exchange_details
  ]a

  # Rows the snapshots of the types NOT on screen may hold between them: the
  # same bound one search's accumulation has (`@max_accumulated_results`), so
  # the cache at most doubles what the page held before it existed. Oldest
  # snapshot goes first. Rows are counted, not bytes: an HTTP search with a
  # body or header filter selects the text bodies too, and such a row is
  # heavier, but it is heavier on screen as well, and the count is what
  # bounds both. Read at call time (`:proxy_defaults`,
  # `:search_type_cache_max_rows`) so a test can shrink it.
  defp type_cache_max_rows do
    Alternera.ScopedEnv.get(:proxy_defaults, [])
    |> Keyword.get(:search_type_cache_max_rows, @max_accumulated_results)
  end

  # Repo used for search reads. SearchRepo (separate pool, own statement_timeout)
  # in dev/prod; tests override to the sandboxed Repo via config so search queries
  # can see rows inserted inside the test's sandbox transaction (same escape hatch
  # as Timeline.repo/0).
  defp search_repo do
    Application.get_env(:alternera, :search_repo, SearchRepo)
  end

  # Row count above which non-PK sorts are restricted: the tenant's
  # `search_sort_row_threshold`, else the global `sort_row_threshold`. Read at
  # call time so a settings change applies to the next search.
  defp sort_row_threshold(socket) do
    Settings.get_search_sort_row_threshold(socket.assigns.current_tenant_id)
  end

  # Collapsible field groups in expanded HTTP exchange details (details_collapsed URL param)
  @details_groups AlterneraWeb.Components.HttpExchangeDetailsGroups.all()

  # View state that must survive modals, navigation away and back, and remounts
  # is round-tripped through the URL (like details_collapsed): which rows are
  # expanded, and how the table is sorted. Assigns are the source of truth;
  # every mutation site re-emits these params via push_view_state_to_url/1, and
  # handle_params parses them back.
  #
  # The URL carries exactly what is expanded AND visible: prune_expansion_state/1
  # drops rows that scrolled off the page, leaves hidden under a collapsed
  # group, and the inactive view's state (so tree ids can't leak into a table
  # URL and be re-adopted on the next mount).
  @expanded_rows_param "search_expanded"
  @tree_expanded_param "search_tree_expanded"
  @tree_exchanges_param "search_tree_exchanges"
  @expansion_params [@expanded_rows_param, @tree_expanded_param, @tree_exchanges_param]

  # The sort fields that hold a URL (`sort_expression/1`).
  @url_sort_fields [:url, :forwarded_url]

  @sort_param "search_sort"
  @sort_dir_param "search_dir"
  @view_state_params [@sort_param, @sort_dir_param | @expansion_params]

  @table_layout_events TableLayouts.events()

  # The sort the table falls back to when the URL carries none is the
  # target's `default_sort/0`; it is kept out of the URL so default views get
  # clean links.

  # URL-length guard: ids beyond this many per param are kept in assigns but not
  # written to the URL (a remount restores at most this many expansions).
  @max_expansion_url_ids 50

  @doc """
  What the assistant sidebar is told is selected here (spec 057, FR-014):
  the search tab and, when exactly one result row is expanded, its id — an
  exchange or a WebSocket session, by the search type. Read by
  `AlterneraWeb.Live.Hooks.AssistantHook.page_context/1` at send time.
  """
  def assistant_page_context(assigns) do
    selected =
      case MapSet.to_list(assigns[:expanded_rows] || MapSet.new()) do
        [row_id] ->
          case assigns[:search_type] do
            "http" -> [exchange_id: row_id]
            "websocket_sessions" -> [session_id: row_id]
            _ -> []
          end

        _ ->
          []
      end

    [page: :search, tab: assigns[:search_type]] ++ selected
  end

  @impl true
  def mount(params, _session, socket) do
    params = flatten_filters_param(params)
    target = Targets.resolve(params["search_type"])
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil
    memberships = socket.assigns[:mount_memberships]
    # In a Workbench tab (`SearchTabLive`) these are set before this runs.
    in_tab? = socket.assigns[:in_tab?] == true

    browser_tab_id =
      cond do
        in_tab? -> socket.assigns.browser_tab_id
        connected?(socket) -> get_connect_params(socket)["tab_id"]
        true -> nil
      end

    # Load settings and filters
    timezone = (current_user && current_user.timezone) || "UTC"
    {mask_headers, mask_query_params, recording_mode} = get_tenant_settings(tenant_id)

    initial_filters =
      build_initial_filters(params, target)
      |> maybe_fill_custom_date_defaults(timezone)

    active_count = count_active_filters(initial_filters, target)
    query_structure = initialize_query_structure(params, target)
    # Shown only in the Load dialog, which an event opens, so the dead render
    # never draws them and the connected mount reads them alone.
    saved_searches =
      if connected?(socket), do: load_saved_searches(tenant_id, current_user), else: []

    current_uri = build_uri_with_all_params("/search", params, initial_filters)

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:alternera, :show_navbar_memory, false) do
            Process.send_after(self(), :update_memory, @memory_check_interval)
          end

          s
        end)
      else
        socket
        |> assign(:tab_hidden, false)
        |> assign(:woke_from_hibernation, false)
      end

    # Initialize socket with all assigns
    socket =
      socket
      |> assign(:page_title, "Search")
      |> assign(:in_tab?, in_tab?)
      |> assign_new(:dom_prefix, fn -> "" end)
      |> assign_new(:filters_open?, fn -> true end)
      |> assign(:target, target)
      |> assign(:search_type, target.id())
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:current_tenant, current_tenant)
      |> assign(:url_params, params)
      |> assign(:current_uri, current_uri)
      |> assign(:timezone, timezone)
      |> MaskingReveal.assign_masking(current_user, tenant_id, memberships)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> assign(:recording_mode, recording_mode)
      |> assign(:probes_enabled, Alternera.Features.probes_enabled?())
      |> assign_write_access(current_user, tenant_id, memberships)
      |> assign(:pipeline_test_owner_choice, nil)
      # A refused address's note shows the allowlist to the operator only.
      |> assign(:operator, BlockedAddressNote.operator?(current_user))
      |> assign(:query_structure, query_structure)
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, nil)
      |> TableLayouts.init()
      |> assign(:table_layout_form, empty_table_layout_form())
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:type_cache, %{})
      |> assign(:browser_tab_id, browser_tab_id)
      |> assign(:result_cache_key, ResultCache.key(current_user, tenant_id, browser_tab_id))
      |> assign_search_state(initial_filters, params, active_count)
      |> assign_tree_state(params)
      |> assign_pagination_state()
      |> assign_timeline_state(params)
      |> then(
        &stream_configure(&1, :search_results,
          dom_id: fn row -> "#{&1.assigns.dom_prefix}search_results-#{row.id}" end
        )
      )
      |> stream(:search_results, [], reset: true)

    # Don't auto-search on initial navigation — let the user review filters and press Search.
    {:ok, socket |> assign(:initial_mount, true) |> assign(:skip_search, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Deep links from exchange details use `?exchange_id=` (the target's id
    # alias); the filter itself is keyed "id". Normalize so those links
    # populate the field + auto-search. Every producer of that link means the
    # HTTP page, so a bare alias also selects the HTTP type.
    params =
      params
      |> flatten_filters_param()
      |> force_type_for_id_alias()

    # The first pass after a connected mount: what this browser tab had on
    # the page last time, if anything, comes back from `ResultCache` before
    # the URL is read, and may rewrite the URL it is read from.
    {socket, params} =
      if socket.assigns[:initial_mount] do
        restore_from_result_cache(socket, params)
      else
        {socket, params}
      end

    # Check for tenant change from URL param (per-tab tenant support), then
    # for a traffic-type change — before the filters are read, because the
    # filter keys themselves belong to the type.
    socket =
      socket
      |> maybe_handle_tenant_change(params)
      |> maybe_switch_target(params)

    target = socket.assigns.target
    derived_range? = deep_link_without_time_range?(params, target)
    params = normalize_id_alias_param(params, target, socket.assigns.timezone)

    # Remember a range derived from the deep link so Clear resets it along
    # with the id filter (a user-chosen range is still preserved by Clear).
    socket =
      socket
      |> remember_derived_range(derived_range?, params)
      |> forget_zoom_history_on_range_change(params)

    filters = load_filters_from_params(params, socket.assigns.filters, target)
    changes = detect_param_changes(params, filters, socket)
    search_filters_collapsed = params["search_filters_collapsed"] == "true"

    socket =
      socket
      |> maybe_update_timeline_collapsed(changes.timeline_collapsed_changed, params)
      |> assign(:details_collapsed_groups, parse_details_collapsed(params["details_collapsed"]))
      |> apply_view_state_params(params)

    # Skip search execution on:
    # 1. Initial navigation (mount) — user must press Search
    # 2. Filter updates (skip_search flag) — URL updates live but search waits for button
    #
    # Exception: when the URL carries deep-link filters (e.g. the "Filter HTTP
    # exchanges by this run" link from Observatory), auto-execute so the user
    # lands on results rather than a blank grid. We treat an `advanced_query`
    # param OR any of the scalar filter params as a deep link. Expansion params
    # also qualify: they can only exist if the user had results on screen, so
    # re-running the search is what restores the view they navigated away from.
    # A link that asks to run (`run=true`, the pipeline executions' Open in
    # Search with no filter set) lands on results too.
    deep_link? = runs_on_arrival?(socket, params, target)

    initial_mount? = socket.assigns[:initial_mount]
    skip = (initial_mount? && !deep_link?) || socket.assigns[:skip_search]

    if skip do
      socket =
        socket
        |> assign(:initial_mount, false)
        |> assign(:skip_search, false)
        |> assign(:url_params, params)
        |> assign(:filters, filters)
        |> assign(:active_filter_count, count_active_filters(filters, target))
        |> assign(:current_uri, build_uri_with_all_params("/search", params, filters))
        |> assign(:search_mode, changes.new_search_mode)
        |> assign(:query_structure, changes.new_query_structure)
        |> assign(:search_filters_collapsed, search_filters_collapsed)
        |> skipped_search_graph(changes)

      {:noreply, socket}
    else
      # `should_reload` is driven by filters differing from what is already in
      # assigns — and mount/3 seeded those assigns from these very params, so on
      # a deep-link mount it is false by construction and the search the
      # deep-link exception just allowed would never run. It only appeared to
      # work for bare `?exchange_id=` links, where normalization adds `id` and a
      # derived date range AFTER mount and so makes the maps differ; a
      # fully-specified URL (what `return_to` captures, since the page rewrites
      # its own URL with those same keys) left the user on an empty grid until
      # they pressed Search. Clearing the flag keeps this to the first params
      # after mount rather than forcing a reload on every later view change.
      socket = assign(socket, :initial_mount, false)

      if changes.should_reload || (initial_mount? && deep_link?) do
        handle_params_with_reload(socket, params, filters, changes, search_filters_collapsed)
      else
        handle_params_without_reload(socket, params, filters, changes, search_filters_collapsed)
      end
    end
  end

  # The key of what a result row opens as a tab; only these two types have one.
  defp row_item(target, row) do
    case {target.id(), row} do
      {"http", %{id: id}} -> "exchange:#{id}"
      {"pipeline_executions", %{exchange_id: id}} when id != nil -> "pipeline-executions:#{id}"
      _none -> nil
    end
  end

  # Another address of this search. In a Workbench tab there is no address to
  # patch: `SearchTabLive` reads the search from it once the callback is done.
  defp patch_url(%{assigns: %{in_tab?: true}} = socket, opts),
    do: assign(socket, :pending_patch, Keyword.fetch!(opts, :to))

  defp patch_url(socket, opts), do: push_patch(socket, opts)

  # Another page: from a Workbench tab it is the page behind that goes there,
  # and the Workbench minimises so it shows.
  defp leave_for(%{assigns: %{in_tab?: true}} = socket, path) do
    send(socket.parent_pid, :workbench_minimise)
    push_event(socket, "workbench:navigate", %{href: path})
  end

  defp leave_for(socket, path), do: push_navigate(socket, to: path)

  # Whether there is a search to show results of: one that ran, or runs now.
  defp searched?(%{searched_at: at, search_loading: loading?, error_message: error}),
    do: at != nil or loading? or error != nil

  # The chart these events are for: every timeline on the page hears them
  # (`assets/js/hooks/timeline_chart.js`), and a Workbench tab has its own.
  defp push_timeline(socket, event, payload),
    do:
      push_event(
        socket,
        event,
        Map.put(payload, :chart_id, socket.assigns.dom_prefix <> "timeline-chart")
      )

  defp remember_derived_range(socket, true, params),
    do: assign(socket, :deep_link_time_range, url_time_range(params))

  defp remember_derived_range(socket, _derived_range?, _params), do: socket

  # Whether the URL asks for results at once: deep-link filters, expansion
  # params, or `run=true` (see `handle_params/3`).
  # A Workbench tab runs nothing by itself: only `run=true`, a search that was
  # running when its tab was opened or left (`SearchTabLive`).
  defp runs_on_arrival?(%{assigns: %{in_tab?: true}}, params, _target),
    do: params["run"] == "true"

  defp runs_on_arrival?(_socket, params, target) do
    deep_link_params?(params, target) || expansion_params?(params) ||
      params["run"] == "true"
  end

  defp detect_param_changes(params, filters, socket) do
    target = socket.assigns.target
    new_search_mode = Map.get(params, "search_tab", "simple")
    new_timeline_collapsed = params["timeline_collapsed"] == "true"
    new_timeline_graph = timeline_graph_for(params["timeline_graph"], target)
    new_query_structure = parse_advanced_query(params, socket.assigns.query_structure, target)

    search_mode_changed = new_search_mode != socket.assigns.search_mode
    timeline_collapsed_changed = new_timeline_collapsed != socket.assigns.timeline_collapsed
    timeline_graph_changed = new_timeline_graph != socket.assigns.timeline_graph
    query_structure_changed = new_query_structure != socket.assigns.query_structure
    filters_changed = filters != socket.assigns.filters

    timestamp_changed =
      Map.get(socket.assigns, :search_timestamp) !=
        Map.get(socket.assigns, :last_search_timestamp)

    should_reload =
      filters_changed || search_mode_changed || query_structure_changed ||
        (new_search_mode == "advanced" && timestamp_changed)

    %{
      new_search_mode: new_search_mode,
      new_query_structure: new_query_structure,
      new_timeline_graph: new_timeline_graph,
      query_structure_changed: query_structure_changed,
      timeline_collapsed_changed: timeline_collapsed_changed,
      timeline_graph_changed: timeline_graph_changed,
      should_reload: should_reload
    }
  end

  # A tree the URL carries is adopted only when it fits the target's
  # catalogue; see initialize_query_structure/2 for why.
  defp parse_advanced_query(%{"advanced_query" => encoded}, fallback, target)
       when is_binary(encoded) do
    with {:ok, query} <- QueryEncoder.decode(encoded),
         {:ok, :valid} <- QueryBuilder.validate_query(query, target.catalogue()) do
      query
    else
      {:error, reason} ->
        Logger.warning(
          "[Search] Ignoring advanced_query that does not fit #{target.id()}: #{inspect(reason)}"
        )

        fallback
    end
  end

  defp parse_advanced_query(_params, fallback, _target), do: fallback

  # A `timeline_graph` the target does not offer (left over from another type,
  # or hand-edited) falls back to the target's default rather than an empty
  # chart with an error toast.
  defp timeline_graph_for(graph, target) do
    if is_binary(graph) and graph in timeline_graph_ids(target),
      do: graph,
      else: target.default_timeline_graph()
  end

  defp timeline_graph_ids(target), do: Enum.map(target.timeline_graphs(), &elem(&1, 0))

  defp maybe_update_timeline_collapsed(socket, true, params) do
    assign(socket, :timeline_collapsed, params["timeline_collapsed"] == "true")
  end

  defp maybe_update_timeline_collapsed(socket, false, _params), do: socket

  defp handle_params_with_reload(socket, params, filters, changes, search_filters_collapsed) do
    target = socket.assigns.target
    active_count = count_active_filters(filters, target)
    current_uri = build_uri_with_all_params("/search", params, filters)

    socket =
      socket
      |> assign(:url_params, params)
      |> assign(:filters, filters)
      |> assign(:filter_errors, validate_search_filters(filters, target))
      |> assign(:active_filter_count, active_count)
      |> assign(:current_uri, current_uri)
      |> assign(:search_mode, changes.new_search_mode)
      |> assign(:query_structure, changes.new_query_structure)
      |> assign(:timeline_graph, changes.new_timeline_graph)
      |> assign(:search_filters_collapsed, search_filters_collapsed)
      |> assign(:last_search_timestamp, Map.get(socket.assigns, :search_timestamp))
      # Sort and expansion are NOT reset here: reloads triggered by param
      # patches (deep links, filter round-trips) must preserve what the URL
      # says — resetting would silently reorder the results the user was
      # looking at. apply_view_state_params/2 has already applied both from the
      # params; explicit new-search actions reset them via reset_view_state/1.
      |> maybe_load_data()
      |> then(fn s ->
        if s.assigns[:focus_new_condition] do
          s |> assign(:focus_new_condition, false) |> push_event("focus_last_condition", %{})
        else
          s
        end
      end)

    {:noreply, socket}
  end

  defp handle_params_without_reload(socket, params, filters, changes, search_filters_collapsed) do
    # current_uri is what every "back here" link is built from, so it has to
    # track the params on EVERY pass. It used to be refreshed only on the two
    # branches below, which left it stale after a details-group toggle: links
    # rendered afterwards pointed at a URL without the group state (and, once
    # expansion moved into the URL, without the expanded rows either).
    socket =
      socket
      |> assign(:url_params, params)
      |> assign(:current_uri, build_uri_with_all_params("/search", params, filters))
      |> assign(:search_filters_collapsed, search_filters_collapsed)

    socket =
      cond do
        changes.timeline_graph_changed ->
          # Graph type changed - load data for the new graph if needed
          socket
          |> assign(:timeline_graph, changes.new_timeline_graph)
          |> maybe_load_timeline_for_graph(changes.new_timeline_graph)

        changes.query_structure_changed ->
          assign(socket, :query_structure, changes.new_query_structure)

        true ->
          socket
      end

    {:noreply, socket}
  end

  # A pass that runs no search still honours the URL's graph. A restore from
  # the result cache drew the graph the snapshot was on, so a link naming
  # another graph of the same search would otherwise show that graph's tab
  # over the snapshot's chart. A page with no search yet (no buckets held)
  # only records the graph: nothing is queried before Search is pressed.
  defp skipped_search_graph(socket, %{timeline_graph_changed: true} = changes)
       when map_size(socket.assigns.timeline_buckets) > 0 do
    socket
    |> assign(:timeline_graph, changes.new_timeline_graph)
    |> maybe_load_timeline_for_graph(changes.new_timeline_graph)
  end

  defp skipped_search_graph(socket, changes),
    do: assign(socket, :timeline_graph, changes.new_timeline_graph)

  # Load timeline data for a specific graph, unless its buckets are held for
  # the current search, in which case the chart is redrawn from them.
  defp maybe_load_timeline_for_graph(socket, graph_type) do
    if socket.assigns.timeline_collapsed do
      socket
    else
      case replay_timeline(socket, graph_type) do
        {:ok, socket} -> socket
        :miss -> load_timeline_for_graph(socket, graph_type)
      end
    end
  end

  defp load_timeline_for_graph(socket, graph_type) do
    if socket.assigns.timeline_collapsed do
      socket
    else
      tenant_id = socket.assigns.current_tenant_id
      date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

      if tenant_id && date_range do
        # Rotate the ref before starting so stale Tasks from a previous graph-type load
        # (same load_ref, different graph_type) are rejected when they complete.
        socket = assign(socket, :timeline_load_ref, make_ref())

        # Preserve sort_restricted: switching graph types doesn't change the result set
        # size, so an already-restricted table should stay restricted.
        #
        # Defers behind an in-flight search for the same reason the expand path
        # does — a graph switch mid-search would otherwise put the per-bucket
        # queries back in contention with the results query.
        load_timeline_data(socket, tenant_id, date_range, graph_type,
          preserve_sort_restricted: socket.assigns.sort_restricted,
          deferred: socket.assigns.search_loading
        )
      else
        socket
      end
    end
  end

  defp maybe_load_data(socket) do
    if connected?(socket), do: load_and_filter_data(socket), else: socket
  end

  @doc """
  Called by `AlterneraWeb.OfflineGuard`: a page without results says why there
  are none to come, not that none were found.
  """
  def database_health_changed(%{assigns: assigns} = socket) do
    said = OfflineGuard.nothing_read()

    cond do
      assigns.error_message == said and DatabaseHealth.readable?() ->
        socket = assign(socket, :error_message, nil)
        if socket.private[:search_lost], do: load_and_filter_data(socket), else: socket

      DatabaseHealth.offline?() and assigns.displayed_count == 0 and
          assigns.error_message != said ->
        # A search the outage cut short is made again when it is over.
        lost? = assigns.search_loading or assigns.error_message != nil
        socket |> put_private(:search_lost, lost?) |> assign(:error_message, said)

      true ->
        socket
    end
  end

  @impl true
  def handle_event("search", _params, socket) do
    Logger.info("[Search] Search triggered, mode: #{socket.assigns.search_mode}")

    # Clear expansion (assigns and URL params) before building the path so the
    # pushed URL doesn't resurrect it via handle_params. The chosen sort is
    # kept: re-running the same filters is not a reason to throw away the order
    # the user picked, and an expensive one is still cancelled by
    # maybe_activate_sort_restriction/2 once the count arrives.
    socket = clear_expansion_only(socket)

    filters = socket.assigns.filters
    # Use url_params to preserve non-search params like tab and search_tab
    url_params = Map.put(socket.assigns.url_params, "search_tab", socket.assigns.search_mode)
    path = build_uri_with_all_params("/search", url_params, filters)

    socket =
      socket
      # Reset to page 1 on new search.
      |> assign(:current_page, 1)
      # Keep url_params in step with the path being pushed, so a delivery that
      # lands inside this event builds the same URL and skips its own patch.
      |> assign(:url_params, url_params)
      |> assign(:current_uri, path)
      |> load_and_filter_data()
      |> patch_url(to: path, replace: true)

    Logger.info("[Search] Search completed, displayed: #{socket.assigns.displayed_count}")
    {:noreply, socket}
  rescue
    e ->
      Logger.error("[Search] Error during search: #{inspect(e)}")
      Logger.error("[Search] Stacktrace: #{inspect(__STACKTRACE__)}")

      socket =
        socket
        |> notify_error("An error occurred during search. Please try again.")

      {:noreply, socket}
  end

  # The time range's ‹ ›: the window before or after, searched at once — see
  # `Periods`. A period or rolling range keeps its range and moves its anchor
  # (`time_at`); a custom one moves its dates.
  def handle_event("step_range", %{"dir" => dir}, socket) do
    %{filters: filters, timezone: tz} = socket.assigns
    range = Periods.range_value(filters["time_range"])
    anchor = Periods.anchor(filters["time_range"], filters["time_at"], tz)

    stepped =
      case Periods.step_target(range, anchor, filters["date_from"], filters["date_to"], tz, dir) do
        {:anchor, anchor} ->
          Map.put(filters, "time_at", Periods.to_param(anchor) || "")

        {:dates, date_from, date_to} ->
          filters |> Map.put("date_from", date_from) |> Map.put("date_to", date_to)

        nil ->
          nil
      end

    if stepped do
      socket =
        socket
        |> assign(:filters, stepped)
        |> assign(:filter_errors, validate_search_filters(stepped, socket.assigns.target))

      if socket.assigns.search_mode == "advanced",
        do: handle_event("advanced_search", %{}, socket),
        else: handle_event("search", %{}, socket)
    else
      {:noreply, socket}
    end
  end

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    target = socket.assigns.target

    normalized_filters =
      filters |> SafeParams.drop_unused_markers() |> normalize_list_filters(target)

    # Update filter count
    active_count = count_active_filters(normalized_filters, target)

    current_uri =
      build_uri_with_all_params("/search", socket.assigns.url_params, normalized_filters)

    socket =
      socket
      |> assign(:filters, normalized_filters)
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_errors, validate_search_filters(normalized_filters, target))
      |> assign(:current_uri, current_uri)
      |> assign(:skip_search, true)

    # Update URL to reflect filters, but don't auto-search
    {:noreply, patch_url(socket, to: current_uri, replace: true)}
  end

  def handle_event("clear_filters", _params, socket) do
    # Preserve current time range settings when clearing filters — unless the
    # range is still the one derived from an `?exchange_id=` deep link, which
    # only makes sense together with the id filter being cleared.
    current_filters = socket.assigns.filters
    current_range = url_time_range(current_filters)
    derived_range = socket.assigns[:deep_link_time_range]
    default_filters = socket.assigns.target.default_filters()

    initial_filters =
      if derived_range && current_range == derived_range do
        default_filters
      else
        Map.merge(default_filters, %{
          "time_range" => current_filters["time_range"] || "10",
          "date_from" => current_filters["date_from"] || "",
          "date_to" => current_filters["date_to"] || "",
          "time_at" => current_filters["time_at"] || ""
        })
      end

    # Preserve non-search params like tab when clearing filters
    # Ensure search_tab uses current search_mode (not potentially stale url_params)
    url_params = Map.put(socket.assigns.url_params, "search_tab", socket.assigns.search_mode)
    path = build_uri_with_all_params("/search", url_params, initial_filters)

    # Update url_params to remove stale filter params — keep only non-filter params
    # plus the reset time_range. Without this, handle_params sees no filter change
    # (assigns already updated), skips url_params update, and subsequent URL-building
    # operations use the old params as base, resurrecting cleared filters.
    new_url_params =
      socket.assigns.url_params
      |> Map.drop(Map.keys(initial_filters))
      |> Map.put("time_range", initial_filters["time_range"])
      |> Map.put("search_tab", socket.assigns.search_mode)

    socket =
      socket
      |> assign(:deep_link_time_range, nil)
      |> assign(:url_params, new_url_params)
      |> assign(:filters, initial_filters)
      |> assign(:filter_errors, %{})
      |> assign(:active_filter_count, 0)
      |> assign(:current_uri, path)
      |> assign(:skip_search, true)
      |> patch_url(to: path, replace: true)

    {:noreply, socket}
  end

  def handle_event("toggle_details_group", %{"group" => group}, socket)
      when group in @details_groups do
    groups = socket.assigns.details_collapsed_groups

    groups =
      if group in groups, do: List.delete(groups, group), else: groups ++ [group]

    url_params =
      if groups == [] do
        Map.delete(socket.assigns.url_params, "details_collapsed")
      else
        Map.put(socket.assigns.url_params, "details_collapsed", Enum.join(groups, ","))
      end

    path = build_uri_with_all_params("/search", url_params, socket.assigns.filters)
    {:noreply, patch_url(socket, to: path)}
  end

  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    is_expanding = not MapSet.member?(expanded_rows, row_id)

    updated_rows =
      if is_expanding do
        MapSet.put(expanded_rows, row_id)
      else
        MapSet.delete(expanded_rows, row_id)
      end

    socket = assign(socket, :expanded_rows, updated_rows)

    socket =
      if is_expanding do
        maybe_fetch_row_details(socket, row_id)
      else
        # What was peeked at in the row goes with its panel.
        socket
        |> MaskingReveal.forget_row(row_id)
        |> reinsert_collapsed_row(row_id)
      end

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> maybe_fetch_row_details(row_id)

    {:noreply, push_view_state_to_url(socket)}
  end

  # The tabs handle their own range select (`TimeRangeFilters`); a change
  # sent to the page itself goes the same way, without searching.
  def handle_event("time_range_changed", %{"filters" => filters}, socket) do
    {updated_filters, _search?} =
      TimeRangeFilters.range_changed(socket.assigns.filters, filters, socket.assigns.timezone)

    handle_event("update_filters", %{"filters" => updated_filters}, socket)
  end

  # The type strip. The reset itself happens in handle_params
  # (maybe_switch_target/2), so a deep link and a click take the same path;
  # here the URL is rebuilt from what a switch keeps. No search runs: the new
  # type starts with empty filters and waits for Search, as a fresh mount does.
  def handle_event("switch_search_type", %{"tab" => type}, socket) do
    case Targets.fetch(type) do
      {:ok, target} when target != socket.assigns.target ->
        # A type with results in the cache comes back on its own URL (its
        # filters, mode, sort, grouping, expansion and graph) so the pass
        # through handle_params/3 that restores it reads the same state it
        # restores; only the kept keys are taken from the outgoing type.
        # Otherwise the new type starts from the kept keys alone.
        {params, filters} =
          case Map.fetch(socket.assigns.type_cache, target.id()) do
            {:ok, snapshot} -> restore_url_params(socket, snapshot)
            :error -> {Map.take(socket.assigns.url_params, @switch_kept_keys), %{}}
          end

        params = put_or_drop_param(params, "search_type", search_type_param(target))

        # A snapshot outdated by a masking change still gives its URL, so the
        # type comes back on its own filters, but handle_params/3 does not
        # restore it (current_snapshots/2), and this time it searches.
        stale? =
          Map.has_key?(socket.assigns.type_cache, target.id()) and
            not Map.has_key?(current_snapshots(socket.assigns.type_cache, socket), target.id())

        {:noreply,
         socket
         |> assign(:skip_search, not stale?)
         |> patch_url(to: build_uri_with_all_params("/search", params, filters))}

      {:ok, _same} ->
        {:noreply, socket}

      :error ->
        Logger.warning("[Search] switch_search_type to unknown type #{inspect(type)}")
        {:noreply, socket}
    end
  end

  def handle_event("next_page", _params, socket) do
    # Guard server-side: UI hides the button, but a forged event would otherwise
    # increment the page counter and hit the DB with a high OFFSET returning empty results.
    # Note: search_loading stays false here — page changes are synchronous DB queries that
    # complete within the same handle_event call, so Cancel is correctly disabled.
    socket =
      if socket.assigns.has_more_pages do
        new_page = socket.assigns.current_page + 1

        socket =
          socket
          |> assign(:current_page, new_page)
          |> load_and_filter_data(skip_timeline: true)

        # If chunked search is paused and we need more results, resume scanning
        maybe_resume_chunked_search(socket)
      else
        socket
      end

    {:noreply, socket}
  end

  def handle_event("prev_page", _params, socket) do
    # max/2 prevents page 0: offset = (0 - 1) * per_page = -20 → PostgreSQL error.
    socket =
      socket
      |> assign(:current_page, max(socket.assigns.current_page - 1, 1))
      |> load_and_filter_data(skip_timeline: true)

    {:noreply, socket}
  end

  # No-op: goto_page was replaced by prev_page/next_page. Handle gracefully so stale
  # browser sessions don't raise on unhandled events.
  def handle_event("goto_page", _params, socket), do: {:noreply, socket}

  # No-op: the "Search deeper" button is gone — the timeline's count says how
  # much is left and Next resumes the scan. Kept so a stale browser session
  # that still renders the button does not raise.
  def handle_event("search_deeper", _params, socket), do: {:noreply, socket}

  def handle_event("cancel_search", _, socket) do
    terminate_search_tasks(socket)
    cancel_search_timers(socket)

    {total_count, count_within_sort_threshold} = preserve_count_on_cancel(socket)
    was_restricted = socket.assigns.sort_restricted

    {:noreply,
     socket
     |> assign(:search_task_pid, nil)
     # A range lookup still in flight was killed above. What the scan and the
     # range established stays in the assigns but stops counting: the scan is
     # no longer the page's source (sort_restricted_by_evidence?/1).
     |> assign(:range_lookup, nil)
     |> assign(:timeline_task_pid, nil)
     |> assign(:timeline_load_ref, make_ref())
     |> assign(:timeline_loading, false)
     |> assign(:search_loading, false)
     |> assign(:search_ref, nil)
     |> assign(:search_timeout_ref, nil)
     |> assign(:timeline_timeout_ref, nil)
     |> assign(:timeline_pending_request, nil)
     # Stamp what each part actually cost up to the click, like every other
     # exit path. Reporting the last chunk's figure would understate a cancel,
     # and a parked timeline never started so it stays blank.
     |> finish_search_timing()
     |> finish_timeline_timing()
     |> assign(:timeline_count_accumulator, 0)
     |> assign(:timeline_outside, 0)
     |> assign(:sort_row_threshold, sort_row_threshold(socket))
     |> assign(:count_within_sort_threshold, count_within_sort_threshold)
     |> assign(:total_count, total_count)
     |> assign(:chunked_search_active, false)
     |> assign(:whole_set_sort_active, false)
     |> assign(:scan_complete, true)
     |> refresh_sort_restriction()
     |> reset_sort_refused_by_cancel(was_restricted)}
  end

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    Logger.debug("[Search] Sort event received: field=#{field}, direction=#{direction}")
    target = socket.assigns.target
    sort_field = parse_sort_field(field, target)
    sort_direction = parse_sort_direction(direction)
    Logger.debug("[Search] Parsed sort: field=#{sort_field}, direction=#{sort_direction}")

    if sort_field not in target.unrestricted_sort_fields() and sort_restricted?(socket) do
      Logger.debug("[Search] Sort blocked: result set too large or of unknown size")

      {:noreply,
       notify_info(
         socket,
         "Sorting by #{field} is off: the result set is too large, or its size is not known yet. " <>
           "Narrow the time range or filters."
       )}
    else
      socket =
        socket
        |> assign(:sort_field, sort_field)
        |> assign(:sort_direction, sort_direction)
        |> assign(:current_page, 1)

      socket =
        cond do
          # Back to Timestamp from a whole-set column sort: the scan's own
          # accumulation IS that order, so page from it again and let the
          # scan pick up where it paused.
          socket.assigns.whole_set_sort_active and
              sort_field in socket.assigns.target.unrestricted_sort_fields() ->
            socket
            |> abandon_whole_set_sort()
            |> paginate_accumulated_results()
            |> maybe_resume_chunked_search()

          whole_set_sort_wanted?(socket.assigns) ->
            run_whole_set_sort(socket)

          true ->
            load_and_filter_data(socket, skip_timeline: true)
        end

      {:noreply, socket}
    end
  end

  # -- Table layouts (AlterneraWeb.Search.TableLayouts) --

  def handle_event(event, params, socket) when event in @table_layout_events do
    layout_before = TableLayouts.selected_id(socket)
    url_before = TableLayouts.url_value(socket)
    socket = TableLayouts.handle_event(event, params, socket)

    # A new layout saved: the form starts empty again for the next one.
    socket =
      if event == "save_table_layout_as" and TableLayouts.selected_id(socket) != layout_before do
        assign(socket, :table_layout_form, empty_table_layout_form())
      else
        socket
      end

    # Only a new selection changes the URL. Patching on every event pruned
    # the expanded rows: the hook reports its widths as the table mounts,
    # before a reload's search has loaded the rows they name.
    if TableLayouts.url_value(socket) == url_before do
      {:noreply, socket}
    else
      {:noreply, push_view_state_to_url(socket)}
    end
  end

  # -- Tree view (search_view=tree) event handlers --

  def handle_event("set_view_mode", %{"mode" => mode}, socket) do
    new_mode = if mode == "tree", do: :tree, else: :table

    if new_mode == socket.assigns.view_mode do
      {:noreply, socket}
    else
      # Mode switch changes the page size (20 vs 1000), so reset to page 1 and
      # reload the current result set at the new size. The outgoing view's
      # expansion state is dropped by prune_expansion_state (nothing from it is
      # on screen any more), which also keeps its ids out of the new URL.
      #
      # The view params go into url_params BEFORE loading: delivering results
      # pushes the patch, and a second push_patch in the same event raises
      # "socket already prepared to redirect".
      socket =
        socket
        |> assign(:view_mode, new_mode)
        |> assign(:current_page, 1)
        |> put_tree_view_params()
        |> load_and_filter_data(skip_timeline: true)
        |> maybe_resume_chunked_search()
        |> push_tree_view_state_to_url()

      {:noreply, socket}
    end
  end

  def handle_event("add_group_key", %{"key" => ""}, socket), do: {:noreply, socket}

  def handle_event("add_group_key", %{"key" => key}, socket) do
    if key not in socket.assigns.target.tree_dimensions() or key in socket.assigns.tree_group_keys do
      {:noreply, socket}
    else
      socket =
        socket
        |> assign(:tree_group_keys, socket.assigns.tree_group_keys ++ [key])
        |> rebuild_tree()
        |> push_tree_view_state_to_url()

      {:noreply, socket}
    end
  end

  def handle_event("remove_group_key", %{"key" => key}, socket) do
    socket =
      socket
      |> assign(:tree_group_keys, List.delete(socket.assigns.tree_group_keys, key))
      |> rebuild_tree()
      |> push_tree_view_state_to_url()

    {:noreply, socket}
  end

  def handle_event("reorder_group_keys", %{"from" => from, "to" => to}, socket) do
    keys = socket.assigns.tree_group_keys
    from_idx = parse_reorder_index(from)
    to_idx = parse_reorder_index(to)

    case from_idx && to_idx && Enum.at(keys, from_idx) do
      nil ->
        {:noreply, socket}

      item ->
        keys = keys |> List.delete_at(from_idx) |> List.insert_at(to_idx, item)

        socket =
          socket
          |> assign(:tree_group_keys, keys)
          |> rebuild_tree()
          |> push_tree_view_state_to_url()

        {:noreply, socket}
    end
  end

  def handle_event("set_tree_sort", %{"sort" => sort}, socket) do
    sort = parse_tree_sort(sort, socket.assigns.target)

    socket =
      socket
      |> assign(:tree_sort, sort)
      |> assign(:tree_sort_dir, default_tree_sort_dir(sort))
      |> rebuild_tree()
      |> push_tree_view_state_to_url()

    {:noreply, socket}
  end

  def handle_event("toggle_tree_sort_dir", _params, socket) do
    dir = if socket.assigns.tree_sort_dir == :asc, do: :desc, else: :asc

    socket =
      socket
      |> assign(:tree_sort_dir, dir)
      |> rebuild_tree()
      |> push_tree_view_state_to_url()

    {:noreply, socket}
  end

  # Alt/Option-click: acts on everything BELOW the clicked node. Collapsing
  # tidies the branch in place (the node itself stays open) and the direction is
  # decided by the descendants, so the gesture stays a true toggle — see
  # `TestsListTab` for the full reasoning.
  #
  # Expanding opens the groups below the node but leaves the exchange rows
  # closed; each expanded leaf fetches its own body
  # (`maybe_fetch_tree_exchange_details/2`).
  def handle_event("toggle_tree_node", %{"path" => path, "recursive" => "1"} = params, socket) do
    case recursive_toggle(socket, path) do
      :unchanged -> handle_event("toggle_tree_node", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  def handle_event("toggle_tree_exchange", %{"path" => path, "recursive" => "1"} = params, socket) do
    case recursive_toggle(socket, path) do
      :unchanged -> handle_event("toggle_tree_exchange", Map.delete(params, "recursive"), socket)
      socket -> {:noreply, socket}
    end
  end

  # Toolbar button — clears the tree in one step. The prune then takes the leaf
  # ids and their cached bodies with it, and both tree params drop out of the URL.
  def handle_event("collapse_all_tree_nodes", _params, socket) do
    {:noreply,
     socket
     |> assign(:tree_expanded, MapSet.new())
     |> push_view_state_to_url()}
  end

  def handle_event("toggle_tree_node", %{"path" => path}, socket) do
    expanded = socket.assigns.tree_expanded

    socket =
      if MapSet.member?(expanded, path) do
        assign(socket, :tree_expanded, MapSet.delete(expanded, path))
      else
        expand_tree_node(socket, path)
      end

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("toggle_tree_exchange", %{"id" => id}, socket) do
    expanded = socket.assigns.tree_expanded_exchanges

    socket =
      if MapSet.member?(expanded, id) do
        # Drop the cached record on collapse so a later re-expand re-fetches —
        # matches the table view, and an exchange expanded while still pending
        # won't be stuck showing its "Pending" snapshot forever.
        socket
        |> MaskingReveal.forget_row(id)
        |> assign(:tree_expanded_exchanges, MapSet.delete(expanded, id))
        |> assign(
          :tree_exchange_details,
          Map.delete(socket.assigns.tree_exchange_details, id)
        )
      else
        socket
        |> assign(:tree_expanded_exchanges, MapSet.put(expanded, id))
        |> maybe_fetch_tree_exchange_details(id)
      end

    {:noreply, push_view_state_to_url(socket)}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> MaskingReveal.forget_row(row_id)
      |> reinsert_collapsed_row(row_id)

    {:noreply, push_view_state_to_url(socket)}
  end

  # The body-display controls name the row and the body; which record and
  # which column that means is the target's business (`body_content/3`).
  def handle_event("prettify_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]

    socket = maybe_prettify_body(socket, body_id, record_id)
    {:noreply, socket}
  end

  # Fetches the raw body instead of the page carrying a second copy of every
  # body (see the same handler in HttpTab for the measurements).
  def handle_event("show_raw_body", params, socket) do
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]

    payload =
      case body_content_for_display(socket, body_id, record_id) do
        {:ok, :text, content} ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => content}

        _ ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
  end

  def handle_event("expand_nested_json", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]

    case body_content_for_display(socket, body_id, record_id) do
      {:ok, :text, content} ->
        # Try to prettify with nested expansion
        case JsonFormatter.prettify_json_with_nested(content, true) do
          {:ok, expanded} ->
            # Push event to update the display client-side
            socket =
              push_event(socket, "update_body_display", %{
                "body_id" => body_id,
                "content" => expanded,
                "is_expanded" => true,
                "is_prettified" => true
              })

            {:noreply, socket}

          :error ->
            # If expansion fails, show error
            socket = notify_error(socket, "Failed to expand nested JSON")
            {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  def handle_event("collapse_nested_json", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]

    # Push event to collapse back to prettified state
    socket =
      push_event(socket, "update_body_display", %{
        "body_id" => body_id,
        "is_collapsed" => true
      })

    {:noreply, socket}
  end

  # "Show →" next to a connection id in an expanded exchange. Connection details
  # only exist on the monitor's Connections tab, so leave Search for it, carrying
  # the current time range so the connection falls inside the target window.
  def handle_event("show_connection", %{"connection-id" => conn_id, "type" => type}, socket) do
    filters = socket.assigns.filters
    time_range = filters["time_range"] || "60"

    params =
      %{
        "monitor_tab" => "connections",
        "connection_id" => conn_id,
        "connection_subtab" => if(type == "inbound", do: "inbound", else: "outbound"),
        "time_range" => time_range,
        # Tenant is per-tab and carried only by the URL, so pin the monitor to
        # the tenant this search is showing — otherwise it opens on the user's
        # default tenant and the connection is not there.
        "tenant_id" => socket.assigns.current_tenant_id
      }
      |> then(fn p ->
        if time_range == "custom" do
          p
          |> Map.put("date_from", filters["date_from"] || "")
          |> Map.put("date_to", filters["date_to"] || "")
        else
          p
        end
      end)

    {:noreply, leave_for(socket, "/monitor?" <> URI.encode_query(params))}
  end

  # The Pipelines badge: the innermost pipeline's flow, read on the click,
  # else the executions (`PipelineExecutionsLink.open_flow/4`).
  def handle_event("show_exchange_pipeline", %{"exchange-id" => exchange_id}, socket) do
    if socket.assigns[:current_user] && socket.assigns[:current_tenant_id] do
      {:noreply,
       PipelineExecutionsLink.open_flow(
         socket,
         exchange_id,
         socket.assigns.current_user,
         socket.assigns.current_tenant_id
       )}
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  # Handle create_mock - opens the editor for a test with type :mock
  def handle_event("create_mock", %{"request_id" => request_id}, socket) do
    {:noreply, open_test_editor(socket, "create_mock", request_id, :mock)}
  end

  # Handle create_spy - opens the editor for a test with type :spy
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    {:noreply, open_test_editor(socket, "create_assertion", request_id, :spy)}
  end

  # Handle create_probe - opens the editor for a test with type :probe
  # The button is hidden with probes off; refuse a crafted event too.
  def handle_event("create_probe", %{"request_id" => request_id}, socket) do
    if Alternera.Features.probes_enabled?() do
      {:noreply, open_test_editor(socket, "create_probe", request_id, :probe)}
    else
      Logger.warning("[SearchLive] Refused create_probe: probes feature is disabled")
      {:noreply, notify_error(socket, "Probes are not enabled")}
    end
  end

  # Handle create_pipeline - opens a new pipeline's flow, seeded
  # from this exchange
  def handle_event("create_pipeline", %{"request_id" => request_id}, socket) do
    {:noreply, open_pipeline_editor(socket, request_id)}
  end

  # Save as example: a new example of the operation the exchange is for,
  # as a Workbench tab (`SaveAsExample`).
  def handle_event("save_as_example", %{"request_id" => request_id}, socket) do
    %{current_user: user, current_tenant_id: tenant_id} = socket.assigns
    {:noreply, SaveAsExample.start(socket, request_id, user, tenant_id, "SearchLive")}
  end

  # Save as pipeline test (spec 067): saved at once when one pipeline ran
  # on the exchange, else the owner dialog opens.
  def handle_event("create_pipeline_test", %{"request_id" => request_id}, socket) do
    %{current_user: user, current_tenant_id: tenant_id} = socket.assigns
    {:noreply, SavePipelineTest.start(socket, request_id, user, tenant_id, "SearchLive")}
  end

  def handle_event("save_pipeline_test_owner", params, socket) do
    %{current_user: user, current_tenant_id: tenant_id} = socket.assigns
    {:noreply, SavePipelineTest.choose(socket, params, user, tenant_id, "SearchLive")}
  end

  def handle_event("cancel_pipeline_test_owner", _params, socket),
    do: {:noreply, SavePipelineTest.cancel(socket)}

  # A file-stored body, masked unless the viewer may see the recorded
  # values (BodyDownload). The permission decides, not the reveal toggle.
  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    case BodyDownload.prepare(
           record_id,
           type,
           socket.assigns[:current_user],
           socket.assigns[:current_tenant_id]
         ) do
      {:ok, payload} -> {:noreply, push_event(socket, "download", payload)}
      {:error, message} -> {:noreply, notify_error(socket, message)}
      :ignore -> {:noreply, socket}
    end
  end

  # The peek button beside a masked value: the stored value of that one
  # ref, for a viewer who may look at it (MaskingReveal.peek/3 reads the
  # permission again). Nothing held changes: the rows on screen, in the
  # accumulation and in the caches stay masked. Only that value and its
  # button change, in place: a table row is not inserted again, which would
  # morph it back to what the server renders and move the page under the
  # viewer. (A tree leaf is drawn from the assigns; its diff carries the
  # same change.)
  def handle_event("reveal_masked_value", %{"row" => ref}, socket) do
    had_peeked? = MaskingReveal.had_peeked?(socket)

    case MaskingReveal.peek(socket, ref, "SearchLive") do
      {:ok, socket, _ref} ->
        {:noreply, socket}

      {:error, refused, message} ->
        {:noreply,
         refused
         |> redraw_after_refusal(socket, had_peeked?)
         |> notify_error(message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.hide(socket, ref, "SearchLive") do
      {:redraw, socket, %{row_id: row_id}} -> {:noreply, redraw_peeked_row(socket, row_id)}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_host_to_ignore_list(current_tenant.id, url, current_user) do
        {:ok, _tenant} ->
          host = Settings.extract_host_from_input(url) || url
          {:noreply, notify_success(socket, "#{host} is now passed through")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Host is already passed through")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Unable to extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add host to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update the passthrough hosts")}
      end
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_domain_to_ignore_list(current_tenant.id, url, current_user) do
        {:ok, _tenant} ->
          # Extract domain for notification message
          domain = Settings.extract_domain_from_input(url) || url

          {:noreply,
           notify_success(socket, "#{domain} and every host below it are now passed through")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Domain is already passed through")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Unable to extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add domain to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update the passthrough hosts")}
      end
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("add_host_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_host_to_file_storage_domains(current_tenant.id, url, current_user) do
        {:ok, _tenant, host} ->
          {:noreply, notify_success(socket, "Added #{host} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Host is already in the file storage domains list")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Unable to extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add host to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error(
        "[Search] No tenant associated with current user when adding host to file storage domains"
      )

      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("add_domain_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_domain_to_file_storage_domains(current_tenant.id, url, current_user) do
        {:ok, _tenant, domain} ->
          {:noreply, notify_success(socket, "Added domain #{domain} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Domain is already in the file storage domains list")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Unable to extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add domain to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error(
        "[Search] No tenant associated with current user when adding domain to file storage domains"
      )

      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  # Advanced Search Event Handlers

  @palette_events ~w[switch_search_tab switch_search_type switch_timeline_graph advanced_search
                     clear_advanced_query add_condition add_group new_search show_save_dialog
                     show_load_dialog cancel_search search clear_filters palette_set_time_range]

  def handle_event("palette_set_time_range", %{"time_range" => value}, socket) do
    updated_filters =
      socket.assigns.filters
      |> Map.put("time_range", value)
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")
      |> Map.put("time_at", "")

    socket =
      socket
      |> assign(:filters, updated_filters)
      |> assign(:skip_search, true)

    {:noreply, patch_url(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("switch_search_tab", %{"mode" => mode}, socket) do
    # Don't pre-assign search_mode — handle_params compares the URL's search_tab
    # against socket.assigns.search_mode to detect a mode change and trigger a
    # data reload. Pre-assigning would hide the change and the stream would not
    # be reset, leaving already-expanded rows rendered with the previous mode's
    # show_filter_buttons value (e.g. magnifier +/- buttons stay hidden after
    # switching to Advanced search).
    {:noreply, patch_url(socket, to: build_search_url(socket, %{"search_tab" => mode}))}
  end

  def handle_event("toggle_search_mode", _, socket) do
    new_mode = if socket.assigns.search_mode == "simple", do: "advanced", else: "simple"
    {:noreply, patch_url(socket, to: build_search_url(socket, %{"search_tab" => new_mode}))}
  end

  def handle_event("add_condition", %{"path" => path}, socket) do
    query = socket.assigns.query_structure

    updated_query =
      QueryHelper.add_condition(query, path, socket.assigns.target.catalogue().default_field())

    socket = socket |> assign_query_structure(updated_query) |> assign(:focus_new_condition, true)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_condition", %{"path" => path, "index" => index_str}, socket) do
    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.remove_condition(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_field", params, socket) do
    path = params["path"]
    index_str = params["index"]
    field = params["field"] || ""

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)

    updated_query =
      QueryHelper.update_condition_field(
        query,
        path,
        index,
        field,
        socket.assigns.target.catalogue()
      )

    Logger.debug("[Search] Updated query structure after field change: #{inspect(updated_query)}")

    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_operator", params, socket) do
    path = params["path"]
    index_str = params["index"]
    operator = params["operator"] || ""

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.update_condition_operator(query, path, index, operator)

    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_value", params, socket) do
    path = params["path"]
    index_str = params["index"]

    # Determine the value based on whether we have key/value_field or single value
    value =
      cond do
        # Two-field input (key + value) for headers/query_params with eq/not_eq
        Map.has_key?(params, "key") or Map.has_key?(params, "value_field") ->
          key = params["key"] || ""
          val = params["value_field"] || ""

          # Only create map if at least one field has a value
          if key != "" or val != "" do
            %{"key" => key, "value" => val}
          else
            ""
          end

        # Multi-select (comes as list)
        is_list(params["value"]) ->
          Enum.join(params["value"], ",")

        # Single value
        is_binary(params["value"]) ->
          params["value"]

        true ->
          ""
      end

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.update_condition_value(query, path, index, value)

    Logger.debug("[Search] Updated query structure after value change: #{inspect(updated_query)}")

    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_combinator", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_combinator(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_not", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_not(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_condition_enabled", %{"path" => path, "index" => index_str}, socket) do
    index = SafeParams.to_index(index_str)
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_condition_enabled(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_enabled", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_enabled(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("add_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.remove_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event("clear_advanced_query", _, socket) do
    socket = assign_query_structure(socket, QueryHelper.default_query())
    path = build_search_url(socket)
    socket = assign(socket, :current_uri, path)
    {:noreply, patch_url(socket, to: path)}
  end

  def handle_event(
        "reorder_condition",
        %{"path" => path, "from_index" => from_idx, "to_index" => to_idx},
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.reorder_condition(query, path, from_idx, to_idx)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event(
        "move_condition",
        %{
          "from_path" => from_path,
          "to_path" => to_path,
          "from_index" => from_idx,
          "to_index" => to_idx
        },
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.move_condition(query, from_path, to_path, from_idx, to_idx)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_event(
        "add_filter",
        %{"field" => field, "filter-value" => filter_value, "operator" => operator} = params,
        socket
      ) do
    require Logger

    # Check if we have a key parameter for headers/query_params
    filter_key = Map.get(params, "filter-key", "")

    # Build the value - use map for headers/query_params with eq/not_eq when key is present
    value =
      if filter_key != "" and filter_value != "" and field in ["headers", "query_params"] and
           operator in ["eq", "not_eq"] do
        %{"key" => filter_key, "value" => filter_value}
      else
        filter_value
      end

    Logger.debug(
      "[Search] add_filter - field: #{field}, value: #{inspect(value)}, operator: #{operator}"
    )

    # Don't add filter if value is nil or empty (for non-map values)
    if (is_binary(value) and value == "") or is_nil(value) do
      Logger.debug("[Search] Skipping add_filter - value is empty")
      {:noreply, socket}
    else
      query = socket.assigns.query_structure

      # Add the condition to the root level (path = "")
      updated_query = QueryHelper.add_condition_with_value(query, "", field, operator, value)

      # Switch to advanced search mode and update the query
      socket =
        socket
        |> assign(:search_mode, "advanced")
        |> assign(:query_structure, updated_query)

      {:noreply, patch_url(socket, to: build_search_url(socket))}
    end
  end

  def handle_event("add_filter_for_url", %{"url" => url, "operator" => operator}, socket) do
    require Logger
    Logger.debug("[Search] add_filter_for_url - url: #{inspect(url)}, operator: #{operator}")

    query = socket.assigns.query_structure

    # Add the condition to the root level (path = "")
    updated_query = QueryHelper.add_condition_with_value(query, "", "url", operator, url)

    # Switch to advanced search mode and update the query
    socket =
      socket
      |> assign(:search_mode, "advanced")
      |> assign(:query_structure, updated_query)

    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  # Prevent form submission for select/dropdown forms (do nothing, just prevent default)
  def handle_event("prevent_submit", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle_simple_search", _params, socket) do
    new_collapsed = !socket.assigns.search_filters_collapsed
    socket = assign(socket, :search_filters_collapsed, new_collapsed)
    {:noreply, patch_url(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("toggle_advanced_search", _params, socket) do
    new_collapsed = !socket.assigns.search_filters_collapsed
    socket = assign(socket, :search_filters_collapsed, new_collapsed)
    {:noreply, patch_url(socket, to: build_search_url(socket), replace: true)}
  end

  # Timeline event handlers

  def handle_event("toggle_timeline", _params, socket) do
    new_collapsed = !socket.assigns.timeline_collapsed
    socket = assign(socket, :timeline_collapsed, new_collapsed)

    # Load timeline data when expanding (if we have valid filters)
    socket =
      if new_collapsed do
        collapse_timeline(socket)
      else
        tenant_id = socket.assigns.current_tenant_id
        date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)

        if tenant_id && date_range != {nil, nil} do
          expand_timeline(socket, tenant_id, date_range)
        else
          socket
        end
      end

    {:noreply, patch_url(socket, to: build_search_url(socket), replace: true)}
  end

  # Handle timeline visibility toggle from JS hook (receives boolean values)
  def handle_event("timeline_toggle_visibility", %{"visible" => visible}, socket) do
    # Convert boolean or string to boolean
    collapsed =
      case visible do
        true -> false
        false -> true
        "true" -> false
        "false" -> true
        _ -> socket.assigns.timeline_collapsed
      end

    socket = assign(socket, :timeline_collapsed, collapsed)

    # Load timeline data when expanding (if we have valid filters)
    socket =
      if collapsed do
        collapse_timeline(socket)
      else
        tenant_id = socket.assigns.current_tenant_id

        if tenant_id do
          date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
          expand_timeline(socket, tenant_id, date_range)
        else
          socket
        end
      end

    {:noreply, patch_url(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("timeline_zoom", %{"from" => from_str, "to" => to_str}, socket) do
    Logger.info("[Timeline] Zoom event: from=#{from_str}, to=#{to_str}")

    # Parse the ISO8601 timestamps from the client
    with {:ok, from, _} <- DateTime.from_iso8601(from_str),
         {:ok, to, _} <- DateTime.from_iso8601(to_str) do
      # Format dates for datetime-local inputs (YYYY-MM-DDTHH:MM:SS format)
      # Convert from UTC to user's timezone since parse_datetime expects local time
      timezone = socket.assigns.timezone
      from_formatted = FilterHelpers.format_datetime_local(from, timezone)
      to_formatted = FilterHelpers.format_datetime_local(to, timezone)

      # The zoom runs the search: the patched range reaches handle_params
      # without the skip flag, so the results and the chart reload for the
      # selected window, as the Metrics tab's zoom does.
      existing_params = socket.assigns[:url_params] || %{}

      new_params =
        existing_params
        |> Map.put("time_range", "custom")
        |> Map.put("date_from", from_formatted)
        |> Map.put("date_to", to_formatted)
        |> Map.delete("time_at")

      path = build_uri_with_all_params("/search", new_params, %{})
      Logger.info("[Timeline] Patching to: #{path}")

      {:noreply,
       socket
       |> assign(
         :zoom_history,
         FilterHelpers.push_zoom_history(
           socket.assigns.zoom_history,
           url_time_range(existing_params)
         )
       )
       |> assign(:zoom_target, url_time_range(new_params))
       |> patch_url(to: path)}
    else
      _ ->
        Logger.error("[Timeline] Invalid zoom timestamps: from=#{from_str}, to=#{to_str}")
        {:noreply, socket}
    end
  end

  # Back to the range the last zoom left, searched again like the zoom itself.
  def handle_event("unzoom_timeline", _params, socket) do
    case socket.assigns.zoom_history do
      [previous | rest] ->
        new_params =
          (socket.assigns[:url_params] || %{})
          |> Map.drop(@time_range_keys)
          |> Map.merge(previous)

        {:noreply,
         socket
         |> assign(:zoom_history, rest)
         |> assign(:zoom_target, previous)
         |> patch_url(to: build_uri_with_all_params("/search", new_params, %{}))}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event("timeline_reset_zoom", _params, socket) do
    # Reset to the shortest time range, the last 10 minutes
    filters =
      socket.assigns.filters
      |> Map.put("time_range", "10")
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")
      |> Map.put("time_at", "")

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:skip_search, true)

    # Build new URL and patch
    path = build_search_url(socket)
    {:noreply, patch_url(socket, to: path)}
  end

  def handle_event("switch_timeline_graph", %{"graph" => graph_type}, socket) do
    valid_types = timeline_graph_ids(socket.assigns.target)

    if graph_type in valid_types and graph_type != socket.assigns.timeline_graph do
      # Do NOT pre-assign timeline_graph here — handle_params compares
      # params["timeline_graph"] against socket.assigns.timeline_graph to detect
      # the change. Pre-assigning makes them equal and suppresses the reload.
      {:noreply,
       patch_url(socket, to: build_search_url(socket, %{"timeline_graph" => graph_type}))}
    else
      {:noreply, socket}
    end
  end

  def handle_event("advanced_search", _, socket) do
    Logger.info("[Search] Advanced search triggered")

    # Add a timestamp to force handle_params to trigger even if query unchanged
    # This ensures the search always executes when the button is clicked
    # Same as the simple Search button: clear expansion, keep the chosen sort.
    socket =
      socket
      |> assign(:search_timestamp, System.system_time(:millisecond))
      |> clear_expansion_only()

    # Build URL with current query (after clearing expansion params from url_params)
    path = build_search_url(socket)

    # Just navigate - let handle_params load the data
    # This ensures flash messages from load_and_filter_data persist
    {:noreply,
     socket
     |> assign(:current_page, 1)
     |> patch_url(to: path)}
  end

  # Saved Searches Event Handlers

  def handle_event("show_save_dialog", _, socket) do
    # Pre-fill name if updating an existing saved search
    form_data =
      if socket.assigns.current_saved_search do
        %{
          "name" => socket.assigns.current_saved_search.name,
          "description" => socket.assigns.current_saved_search.description || ""
        }
      else
        %{"name" => "", "description" => ""}
      end

    socket =
      socket
      |> assign(:show_save_dialog, true)
      |> assign(:save_form, to_form(form_data))

    {:noreply, socket}
  end

  def handle_event("hide_save_dialog", _, socket) do
    {:noreply, assign(socket, show_save_dialog: false)}
  end

  def handle_event("show_load_dialog", _, socket) do
    {:noreply, assign(socket, show_load_dialog: true)}
  end

  def handle_event("hide_load_dialog", _, socket) do
    {:noreply, assign(socket, show_load_dialog: false)}
  end

  # Saving and deleting saved searches are handled by AdvancedSearchTab (its
  # dialogs target the component); the parent reacts to the messages the
  # component sends. Loading is also reachable here, for the palette and for
  # callers that address the view directly, and takes the same path.
  def handle_event("load_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        handle_info({:load_saved_search, saved_search}, socket)

      {:error, error} ->
        Logger.error("[Search] Failed to load saved search #{id}: #{inspect(error)}")
        {:noreply, notify_error(socket, "Failed to load search")}
    end
  end

  def handle_event("new_search", _, socket) do
    socket =
      socket
      |> assign(:current_saved_search, nil)
      |> assign(:query_modified, false)
      |> assign(:query_structure, QueryHelper.default_query())
      |> patch_url(to: build_search_url(socket))

    {:noreply, socket}
  end

  def handle_event("run_gc", _params, socket) do
    :erlang.garbage_collect(self())
    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  defp maybe_prettify_body(socket, body_id, record_id) do
    case body_content_for_display(socket, body_id, record_id) do
      {:ok, :text, content} -> try_prettify_body(socket, body_id, content)
      _ -> socket
    end
  end

  # The body-display controls address a body by its DOM id
  # ("body-response-<exchange id>"), which also says WHICH body of the exchange
  # to read. DataMasker resolves that body type to the request_*/response_*
  # columns, so it needs the whole exchange. A flattened single-body map made
  # every lookup miss its keys and return {:ok, :empty, ""}, so Prettify
  # pushed no event and the button sat there doing nothing.
  defp body_content_for_display(socket, body_id, record_id) do
    socket.assigns.target.body_content(socket.assigns, body_id, record_id)
  end

  # The Prettify button is rendered for XML and HTML bodies too, so try those
  # formatters as well — a JSON-only attempt left the button doing nothing at
  # all for every non-JSON body.
  defp try_prettify_body(socket, body_id, content) do
    case prettify_any(content) do
      {:ok, prettified} ->
        has_nested = check_has_nested_json(content)

        push_event(socket, "update_body_display", %{
          "body_id" => body_id,
          "content" => prettified,
          "is_prettified" => true,
          "has_nested" => has_nested
        })

      :error ->
        socket
    end
  end

  defp prettify_any(content) do
    with :error <- JsonFormatter.prettify_json(content),
         :error <- XmlFormatter.prettify_xml(content) do
      HtmlFormatter.prettify_html(content)
    end
  end

  defp check_has_nested_json(content) do
    case Jason.decode(content) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end

  defp parse_sort_field(nil, _target), do: :id
  defp parse_sort_field("", _target), do: :id

  defp parse_sort_field(field, target) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in target.sort_fields() do
      field_atom
    else
      :id
    end
  rescue
    ArgumentError -> :id
  end

  defp parse_sort_direction("asc"), do: :asc
  defp parse_sort_direction("desc"), do: :desc
  defp parse_sort_direction(_), do: :desc

  # Read directly from the assign so the dimmed headers and the sort event's
  # enforcement are always consistent. The assign is written in one place,
  # refresh_sort_restriction/1.
  defp sort_restricted?(socket), do: socket.assigns.sort_restricted

  # -- Column-sort restriction --
  #
  # A sort on a column other than the target's unrestricted ones has no index
  # behind it, so it is offered only when something proves the matching set
  # holds at most `sort_row_threshold` rows. Three things can prove it, each
  # kept in an assign of its own:
  #
  #   * the timeline's count (`count_within_sort_threshold`): `true` from the
  #     moment a count is on its way, so the headers of a new search do not
  #     flicker locked, and `false` once the running count crosses the
  #     threshold. `nil` when no count belongs to this search: the chart is
  #     collapsed, there is no date range, or the search failed. A count
  #     given up before it finished takes its unproven `true` with it
  #     (settle_abandoned_count/1).
  #   * a scan that reached the bottom of the range (`scan_exhausted`): the
  #     whole matching set is then in `accumulated_results`, and a sort over it
  #     is exact and costs no query.
  #   * the range itself (`range_within_sort_threshold`): the matches cannot
  #     outnumber the tenant's rows in the search's date range, and that is
  #     one boundary lookup (maybe_start_range_lookup/1). `nil` until it has
  #     answered, when it failed, and when there is no date range.
  #
  # A count over the threshold wins over the other two; with nothing known the
  # restriction holds. The scan and the range count only while the scan is
  # the page's source (`chunked_search_active`): what they license is a sort
  # in memory over the rows held, or the whole-set query over a range known
  # to be small, and both paths are open only then. After Cancel, and on a
  # page a single query produced, a column sort would be one synchronous
  # query in this process, so only a count can allow it there.
  #
  # Every writer of those assigns ends in refresh_sort_restriction/1, which
  # is the only place `sort_restricted` is derived — mount alone sets it
  # directly, to unlocked, for a page nothing has been searched on. What a
  # change of the answer does to the page on screen is the caller's
  # business: a restriction that comes on under a column sort puts the sort
  # back to the default (maybe_activate_sort_restriction/2,
  # settle_abandoned_count/1), and one that lifts under a column sort kept
  # from an earlier search re-delivers the page in that sort
  # (finish_chunked_search/1 for a finished scan, maybe_run_whole_set_sort/1
  # for a paused one).
  defp refresh_sort_restriction(socket) do
    assign(socket, :sort_restricted, sort_restricted_by_evidence?(socket.assigns))
  end

  defp sort_restricted_by_evidence?(assigns) do
    cond do
      assigns.count_within_sort_threshold == false -> true
      assigns.count_within_sort_threshold == true -> false
      not assigns.chunked_search_active -> true
      scan_holds_whole_set?(assigns) -> false
      assigns.range_within_sort_threshold == true -> false
      true -> true
    end
  end

  # The accumulation is capped at @max_accumulated_results, so the threshold
  # only bites here when it is configured below that.
  defp scan_holds_whole_set?(assigns) do
    assigns.scan_exhausted and assigns.accumulated_count <= assigns.sort_row_threshold
  end

  # What is left of the count's verdict when the count is given up before it
  # finished: a running count that crossed the threshold stays over it
  # whatever the rest would have added, one that had not crossed it yet says
  # nothing about the total.
  defp proven_count_verdict(false), do: false
  defp proven_count_verdict(_unproven), do: nil

  # The timeline's count was given up before it finished (the chart was
  # collapsed, the watchdog fired, a batch failed). Its optimistic verdict
  # goes, and what the scan and the range establish takes over: the range
  # lookup is started if nothing has answered it, and a column sort they
  # allow on a paused scan gets the whole set. The caller has already put
  # `timeline_loading` down.
  #
  # When the restriction comes on instead, the page on screen may still be
  # ordered by a column sort that is now refused. With a range lookup
  # pending the sort is left alone, since an answer of "within" honours it
  # with the whole-set query; the lookup is told that a reset is owed if it
  # answers anything else (apply_range_lookup/2, and the :DOWN clause for
  # one that dies). With nothing pending the sort goes back to the default
  # now.
  defp settle_abandoned_count(socket) do
    was_restricted = socket.assigns.sort_restricted

    socket =
      socket
      |> update(:count_within_sort_threshold, &proven_count_verdict/1)
      |> refresh_sort_restriction()
      |> maybe_start_range_lookup()
      |> maybe_run_whole_set_sort()

    cond do
      was_restricted or not socket.assigns.sort_restricted ->
        socket

      lookup = socket.assigns.range_lookup ->
        assign(socket, :range_lookup, %{lookup | owes_sort_reset: true})

      true ->
        reset_refused_column_sort(socket)
    end
  end

  # Cancel takes the scan's and the range's say away
  # (sort_restricted_by_evidence?/1), which can bring the restriction on
  # under a column sort. The page is then re-cut, newest first, from the rows
  # the cancelled scan still holds. With no rows held there is nothing on
  # screen in that order, and a re-delivery would be a query the user has
  # just cancelled.
  defp reset_sort_refused_by_cancel(socket, was_restricted) do
    if socket.assigns.accumulated_results != [] do
      maybe_activate_sort_restriction(socket, was_restricted)
    else
      socket
    end
  end

  # Terminate in-flight search/timeline tasks so they release DB connections immediately.
  # The caller resets the assigns that name them.
  defp terminate_search_tasks(socket) do
    if pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    terminate_range_lookup(socket.assigns[:range_lookup])
  end

  # The monitor goes first, and with it a :DOWN already in the mailbox: a
  # lookup this process kills is not one that died on it.
  defp terminate_range_lookup(%{pid: pid, monitor: monitor}) do
    Process.demonitor(monitor, [:flush])
    Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
  end

  defp terminate_range_lookup(nil), do: :ok

  defp cancel_search_timers(socket) do
    if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)
  end

  # Preserve total_count, and what the timeline's count says about the sort
  # threshold (`count_within_sort_threshold`), where possible on cancel:
  # - Fully loaded: use the final count and the verdict that came with it.
  # - Still loading but partial data: use accumulated count (better than nil).
  #   A partial count over the threshold has proven its verdict; one under it
  #   has proven nothing, so that verdict goes (proven_count_verdict/1).
  # - No count from the timeline: the scan's partial count or nil, and no
  #   verdict.
  # Without a verdict the restriction holds: the scan is cancelled, so what
  # it and the range lookup established no longer counts
  # (sort_restricted_by_evidence?/1).
  defp preserve_count_on_cancel(socket) do
    cond do
      is_integer(socket.assigns.total_count) and not socket.assigns.timeline_loading ->
        {socket.assigns.total_count, socket.assigns.count_within_sort_threshold}

      socket.assigns.timeline_count_accumulator > 0 ->
        {socket.assigns.timeline_count_accumulator,
         proven_count_verdict(socket.assigns.count_within_sort_threshold)}

      socket.assigns.chunked_search_active and socket.assigns.accumulated_count > 0 ->
        {socket.assigns.accumulated_count, nil}

      true ->
        {nil, nil}
    end
  end

  @impl true
  # The pipeline-executions modal's URL parameter (spec 066,
  # `ViewerModalParam`): opening adds a history entry, closing one the URL
  # opened or a refused value replaces it. The patch changes no filter, so
  # handle_params/3 runs no search for it.
  def handle_info({:viewer_modal, "pipeline_executions" = param, outcome}, socket) do
    url_params = ViewerModalParam.next_params(socket.assigns.url_params, param, outcome)
    path = build_uri_with_all_params("/search", url_params, socket.assigns.filters)

    {:noreply,
     socket
     |> assign(:url_params, url_params)
     |> assign(:current_uri, path)
     |> patch_url(to: path, replace: ViewerModalParam.replace?(outcome))}
  end

  def handle_info(:load_data, socket) do
    {:noreply, load_and_filter_data(socket)}
  end

  # Handle async search result
  def handle_info({:search_result, ref, result, query_error, per_page, current_page}, socket) do
    if ref != socket.assigns.search_ref do
      # Stale result from a cancelled or superseded search — ignore
      {:noreply, socket}
    else
      # raw_exchanges may contain per_page + 1 rows (sentinel for has_more detection).
      # Pass the full raw_exchanges to apply_search_results so it can detect has_more;
      # log only the capped slice to avoid printing the sentinel row.
      {raw_exchanges, read_error} = result
      exchanges = Enum.take(raw_exchanges, per_page)
      log_search_results(exchanges, current_page, socket.assigns)

      if timeout_ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(timeout_ref)

      # When the main query returns 0 results, cancel the timeline (pending or in flight).
      # There's no point counting per-bucket totals when we know the full result set is empty.
      # This avoids N unnecessary full-scan COUNT queries on large time ranges.
      # Otherwise the results are in — now the deferred timeline may run.
      socket =
        cond do
          not is_nil(read_error) or not is_nil(query_error) ->
            socket

          raw_exchanges == [] and socket.assigns.timeline_loading ->
            cancel_timeline(socket)

          true ->
            start_pending_timeline(socket)
        end

      {:noreply,
       socket
       |> assign(:search_loading, false)
       |> assign(:search_ref, nil)
       |> assign(:search_task_pid, nil)
       |> assign(:search_timeout_ref, nil)
       |> finish_search_timing()
       |> apply_search_results(raw_exchanges, per_page, current_page)
       |> handle_search_errors(query_error, read_error)}
    end
  end

  # Watchdog for timeline loading — resets loading state if bucket tasks stall past timeout.
  # Fires after timeline_timeout_ms/0; ref check ensures stale watchdogs are ignored.
  def handle_info({:timeline_load_timeout, ref}, socket) do
    if ref == socket.assigns.timeline_load_ref and socket.assigns.timeline_loading do
      Logger.warning("[Timeline] Loading timed out after #{timeline_timeout_ms()}ms")

      # Terminate the in-flight task so it releases its DB connection immediately.
      if pid = socket.assigns.timeline_task_pid do
        Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
      end

      {:noreply,
       socket
       # Rotate ref so any late-arriving results from the terminated task are rejected.
       |> assign(:timeline_load_ref, make_ref())
       |> assign(:timeline_loading, false)
       |> assign(:timeline_task_pid, nil)
       |> assign(:timeline_timeout_ref, nil)
       |> assign(:timeline_started_at, nil)
       # Use nil rather than the partial accumulator: if timeout fires before any
       # data-bearing buckets were counted, the accumulator is 0 which would show
       # "Showing N of 0 results" — a misleading falsehood.
       |> assign(:total_count, nil)
       # No count is coming: the sort restriction is the scan's and the range
       # lookup's to settle.
       |> settle_abandoned_count()}
    else
      {:noreply, socket}
    end
  end

  # Watchdog for async search task — resets loading state if the DB query stalls past timeout
  def handle_info({:search_timeout, ref}, socket) do
    if ref == socket.assigns.search_ref do
      Logger.error("[Search] Search timed out after #{search_timeout_ms()}ms")

      # Terminate the stale task so it releases its DB connection immediately.
      if pid = socket.assigns.search_task_pid do
        Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
      end

      # The timeline was waiting for these results; without them it must not
      # sit in "loading" forever (nor run its own full-range scans now).
      {:noreply,
       socket
       |> assign(:search_loading, false)
       |> assign(:search_task_pid, nil)
       |> assign(:search_ref, nil)
       # Stamp how long it ran before giving up, like every other exit path —
       # clearing the start without it would take the whole badge off screen.
       |> finish_search_timing()
       |> clear_timeline_data()
       |> notify_error("Search timed out. Try narrowing your filters or time range.")}
    else
      # Stale watchdog from a completed or cancelled search
      {:noreply, socket}
    end
  end

  # Chunked search: process next chunk
  def handle_info({:search_next_chunk, ref, query, tenant_id, current_user}, socket) do
    if ref != socket.assigns.search_ref do
      # Stale ref — search was cancelled or superseded
      {:noreply, socket}
    else
      lv_pid = self()
      chunk_index = socket.assigns.current_chunk_index
      chunk_upper = socket.assigns.next_chunk_upper
      chunk_size = socket.assigns.current_chunk_size
      {from_date, _to_date} = socket.assigns.chunked_date_range

      # Terminate any previous chunk task
      if old_pid = socket.assigns.search_task_pid do
        Task.Supervisor.terminate_child(Alternera.TaskSupervisor, old_pid)
      end

      # A chunk is read in id order, newest first, whatever the target's default
      # sort is: a chunk that comes back result-limited hands the scan on from
      # the oldest row it kept (handle_successful_chunk/11), and that is a
      # clean cut only when the rows kept are the highest ids in the window.
      # The target's own timestamp column is not guaranteed to follow id order
      # within a millisecond. The order on screen is not decided here: every
      # page is cut through accumulated_page/2, which sorts in memory.
      assigns_snapshot = %{
        sort_restricted: true,
        sort_field: :id,
        sort_direction: :desc,
        target: socket.assigns.target,
        filters: socket.assigns.filters
      }

      result_limit = chunk_result_limit()

      start_result =
        Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
          start_time = System.monotonic_time(:millisecond)

          # Compute just the lower boundary for THIS chunk (one query, fast)
          boundary =
            find_chunk_lower_boundary(
              assigns_snapshot.target.table(),
              tenant_id,
              from_date,
              chunk_upper,
              chunk_size
            )

          # A boundary query that failed is treated as the last chunk: scan
          # everything remaining.
          chunk_lower =
            case boundary do
              {:ok, lower} -> lower
              :error -> nil
            end

          # For the last chunk, use from_date as the lower bound
          effective_lower = chunk_lower || from_date

          chunk_query = constrain_query_to_chunk(query, effective_lower, chunk_upper)

          result =
            try do
              load_exchanges(
                chunk_query,
                assigns_snapshot,
                current_user,
                tenant_id,
                result_limit,
                0
              )
            rescue
              e ->
                Logger.error("[Search] Chunk task exception: #{Exception.message(e)}")
                {[], Exception.message(e)}
            end

          elapsed_ms = System.monotonic_time(:millisecond) - start_time

          # The boundary goes back as the lookup answered it, `:error`
          # included: "fewer than chunk_size rows remain" proves something
          # about the range (note_first_chunk_range/4), a failed lookup
          # does not.
          send(
            lv_pid,
            {:chunk_result, ref, result, chunk_index, chunk_size, elapsed_ms, boundary,
             result_limit, query, tenant_id, current_user}
          )
        end)

      case start_result do
        {:ok, task_pid} ->
          {:noreply, assign(socket, :search_task_pid, task_pid)}

        {:error, reason} ->
          Logger.error("[Search] Failed to start chunk task: #{inspect(reason)}")
          {:noreply, finish_chunked_search(socket)}
      end
    end
  end

  # Handle chunk result — each chunk sends back its lower boundary as the
  # lookup answered it (`{:ok, nil}` when the window reached the bottom of the
  # range), its timing and the result limit it was read under
  def handle_info(
        {:chunk_result, ref, result, chunk_index, chunk_size, elapsed_ms, boundary, result_limit,
         query, tenant_id, current_user},
        socket
      ) do
    if ref != socket.assigns.search_ref do
      {:noreply, socket}
    else
      {raw_exchanges, read_error} = result

      # Abort on error — notify user and stop scanning
      if read_error do
        Logger.error("[Search] Chunk #{chunk_index + 1} failed: #{inspect(read_error)}")

        {:noreply,
         socket
         |> assign(:search_loading, false)
         |> assign(:scan_complete, true)
         |> assign(:chunked_search_active, false)
         |> assign(:search_task_pid, nil)
         # Same as the timeout path: a scan that dies partway still cost the
         # user that time, so stamp it rather than blanking the badge.
         |> finish_search_timing()
         |> clear_timeline_data()
         |> notify_error("Search failed. Please try a narrower time range or simpler filters.")}
      else
        handle_successful_chunk(
          socket,
          ref,
          raw_exchanges,
          chunk_index,
          chunk_size,
          elapsed_ms,
          boundary,
          result_limit,
          query,
          tenant_id,
          current_user
        )
      end
    end
  end

  # The range lookup's answer (maybe_start_range_lookup/1): `true` when the
  # tenant's rows in the search's date range number at most the sort
  # threshold, `false` when they do not, `nil` when the lookup failed. The
  # ref is the lookup's own, minted when it started and dropped by every
  # path that ends the search it belongs to (new search, cancel, type or
  # tenant switch), so an answer for a superseded search matches nothing and
  # cannot unlock the one that replaced it.
  def handle_info({:range_within_sort_threshold, ref, within?}, socket) do
    case socket.assigns.range_lookup do
      %{ref: ^ref} ->
        if is_nil(within?) do
          # find_chunk_lower_boundary/5 logged the cause.
          Logger.warning("[Search] Range lookup failed, column sorting stays off")
        end

        {:noreply, apply_range_lookup(socket, within?)}

      _ ->
        {:noreply, socket}
    end
  end

  # The range lookup's task went down while it is still the one on record: it
  # died without answering. (An answer is sent before the task exits, so it
  # is handled before its :DOWN, and handling it drops the monitor; a lookup
  # this process kills has its monitor dropped first. Neither gets here.)
  # The answer stays nil, so the next pause asks again. Any other :DOWN is
  # not this page's and falls through to the catch-all below.
  def handle_info(
        {:DOWN, monitor, :process, _pid, reason},
        %{assigns: %{range_lookup: %{monitor: monitor}}} = socket
      ) do
    Logger.warning(
      "[Search] Range lookup exited without answering (#{inspect(reason)}), column sorting stays off"
    )

    {:noreply, apply_range_lookup(socket, nil)}
  end

  # Async re-query after sort restriction kicks in (avoids blocking timeline batch handler).
  # search_loading is reset here because the original async task was invalidated (search_ref
  # rotated) when restriction activated, so its {:search_result, ...} will be rejected and
  # would never clear the flag on its own.
  def handle_info(:force_pk_sort_requery, socket) do
    # Guard: match only the tagged ref set by maybe_activate_sort_restriction.
    # A user-initiated search (plain make_ref()) arriving in between would not
    # match {:pk_sort_reset, _}, preventing it from being clobbered.
    if match?({:pk_sort_reset, _}, socket.assigns.search_ref) do
      # Runs synchronously in the LiveView process (skip_timeline: true, no new task).
      # This is intentional: the re-query is always fast (LIMIT 20 with PK sort on an
      # indexed column) and the 10 s timeout in load_exchanges bounds the worst case.
      # Running it synchronously avoids the ref-rotation complexity of a second async task
      # landing while the timeline is still loading.
      #
      # search_ref is not updated by load_and_filter_data in the sync path — clear it here
      # to restore the invariant that search_ref != nil implies a live task is in flight.
      # search_loading is already false (cleared in maybe_activate_sort_restriction);
      # the assign below is a no-op kept for clarity.
      #
      # A cancelled scan is the exception to the query: the scan is no longer the
      # page's source, so load_and_filter_data/2 would run the filters as one
      # statement, which is not bounded by anything but that timeout. Its rows are
      # still held, and the page is cut from them (reset_sort_refused_by_cancel/2).
      socket =
        if not socket.assigns.chunked_search_active and socket.assigns.accumulated_results != [] do
          paginate_accumulated_results(socket)
        else
          load_and_filter_data(socket, skip_timeline: true)
        end

      {:noreply,
       socket
       |> assign(:search_loading, false)
       |> assign(:search_ref, nil)}
    else
      {:noreply, socket}
    end
  end

  # Handle progressive timeline loading
  def handle_info({:load_timeline_batch, request, continuation, is_first}, socket) do
    graph_type = Map.get(request, :graph_type, "requests")
    load_ref = Map.get(request, :load_ref)

    cond do
      # Ignore stale loads — a new search was started or cancel was clicked
      load_ref != nil and load_ref != socket.assigns.timeline_load_ref ->
        Logger.debug("[Timeline] Ignoring stale batch (ref mismatch) for #{graph_type}")
        {:noreply, socket}

      # Ignore stale async loads if user has switched to a different graph type
      graph_type != socket.assigns.timeline_graph ->
        Logger.debug(
          "[Timeline] Ignoring stale batch for #{graph_type}, current graph is #{socket.assigns.timeline_graph}"
        )

        {:noreply, socket}

      true ->
        handle_timeline_batch(socket, request, continuation, is_first, graph_type)
    end
  end

  # Handle timeline batch result from background Task — runs in the LiveView process
  # (fast: just formats data and pushes events), never blocks on DB
  def handle_info({:timeline_batch_result, result, request, is_first, graph_type}, socket) do
    load_ref = Map.get(request, :load_ref)

    cond do
      load_ref != nil and load_ref != socket.assigns.timeline_load_ref ->
        Logger.debug("[Timeline] Ignoring stale batch result (ref mismatch) for #{graph_type}")
        {:noreply, socket}

      graph_type != socket.assigns.timeline_graph ->
        Logger.debug("[Timeline] Ignoring stale batch result for #{graph_type}")
        {:noreply, socket}

      true ->
        apply_timeline_batch_result(socket, result, request, is_first, graph_type)
    end
  end

  # Messages from SimpleSearchTab component
  def handle_info(:simple_search, socket) do
    handle_event("search", %{}, socket)
  end

  def handle_info({:update_simple_filters, filters}, socket) do
    handle_event("update_filters", %{"filters" => filters}, socket)
  end

  def handle_info(:clear_simple_filters, socket) do
    handle_event("clear_filters", %{}, socket)
  end

  def handle_info(:toggle_simple_search, socket) do
    handle_event("toggle_simple_search", %{}, socket)
  end

  # Messages from AdvancedSearchTab component
  def handle_info(:toggle_advanced_search, socket) do
    handle_event("toggle_advanced_search", %{}, socket)
  end

  def handle_info(:toggle_search_mode, socket) do
    handle_event("toggle_search_mode", %{}, socket)
  end

  def handle_info({:update_query_structure, query}, socket) do
    socket = assign_query_structure(socket, query)
    {:noreply, patch_url(socket, to: build_search_url(socket))}
  end

  def handle_info({:update_advanced_filters, filters}, socket) do
    handle_event("update_filters", %{"filters" => filters}, socket)
  end

  def handle_info(:advanced_search, socket) do
    handle_event("advanced_search", %{}, socket)
  end

  def handle_info({:saved_search_updated, saved_search}, socket) do
    saved_searches =
      load_saved_searches(
        socket.assigns.current_tenant_id,
        socket.assigns.current_user
      )

    socket =
      socket
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, saved_search)
      |> assign(:query_modified, false)
      |> notify_info("Search saved successfully!")

    {:noreply, socket}
  end

  # A saved search belongs to one traffic type; the Load dialog only lists
  # the current type's, so a mismatch can only come from a stale dialog. Its
  # condition tree must never run through another type's catalogue.
  def handle_info({:load_saved_search, %{search_type: type} = saved_search}, socket)
      when type != socket.assigns.search_type do
    Logger.warning(
      "[Search] Refusing saved search #{saved_search.id} (#{type}) on the #{socket.assigns.search_type} page"
    )

    label =
      case Targets.fetch(type) do
        {:ok, target} -> target.label()
        :error -> type
      end

    {:noreply, notify_error(socket, "That saved search is for #{label}; switch type to load it")}
  end

  def handle_info({:load_saved_search, saved_search}, socket) do
    # New search — clear expansion state before building the URL (see load_search).
    # The search opens with the layout it links, when the viewer may read it.
    socket =
      socket
      |> reset_view_state()
      |> TableLayouts.select_linked(saved_search.table_layout_id)

    socket =
      assign(
        socket,
        :url_params,
        put_or_drop_param(
          socket.assigns.url_params,
          TableLayouts.param(),
          TableLayouts.url_value(socket)
        )
      )

    url =
      build_search_url(%{
        socket
        | assigns:
            Map.merge(socket.assigns, %{
              query_structure: saved_search.query_structure,
              search_mode: saved_search.search_mode
            })
      })

    socket =
      socket
      |> assign(:query_structure, saved_search.query_structure)
      |> assign(:query_modified, false)
      |> assign(:search_mode, saved_search.search_mode)
      |> assign(:current_saved_search, saved_search)
      |> assign(:show_load_dialog, false)
      |> assign(:current_page, 1)
      |> notify_info("Loaded search: #{saved_search.name}")
      |> load_and_filter_data()
      |> patch_url(to: url)

    {:noreply, socket}
  end

  def handle_info({:saved_search_deleted, id}, socket) do
    saved_searches =
      load_saved_searches(
        socket.assigns.current_tenant_id,
        socket.assigns.current_user
      )

    current_saved_search =
      if socket.assigns.current_saved_search &&
           socket.assigns.current_saved_search.id == id do
        nil
      else
        socket.assigns.current_saved_search
      end

    socket =
      socket
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, current_saved_search)
      |> notify_info("Search deleted")

    {:noreply, socket}
  end

  def handle_info({:new_saved_search, query}, socket) do
    socket =
      socket
      |> assign(:current_saved_search, nil)
      |> assign(:query_modified, false)
      |> assign(:query_structure, query)
      |> patch_url(to: build_search_url(socket))

    {:noreply, socket}
  end

  def handle_info({:notify_error, message}, socket) do
    {:noreply, notify_error(socket, message)}
  end

  # Memory monitoring - don't reschedule if tab is hidden (allows hibernation)
  def handle_info(:update_memory, socket) do
    unless socket.assigns.tab_hidden do
      Process.send_after(self(), :update_memory, @memory_check_interval)
    end

    {:noreply, assign(socket, :memory_usage, format_memory(get_memory()))}
  end

  # Catch-all for unexpected messages - helps diagnose wake-up issues
  def handle_info(unexpected_msg, socket) do
    Logger.error(
      "[SearchLive] Received unexpected message: #{inspect(unexpected_msg, limit: 200)}"
    )

    {:noreply, socket}
  end

  @impl true
  def terminate(_reason, socket) do
    if pid = socket.assigns[:search_task_pid] do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    if pid = socket.assigns[:timeline_task_pid] do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    terminate_range_lookup(socket.assigns[:range_lookup])

    if ref = socket.assigns[:search_timeout_ref], do: Process.cancel_timer(ref)
    if ref = socket.assigns[:timeline_timeout_ref], do: Process.cancel_timer(ref)

    :ok
  end

  defp boundary_lower({:ok, lower}), do: lower
  defp boundary_lower(:error), do: nil

  defp next_chunk_size(chunk_size, elapsed_ms, true = _result_limited),
    do: min(adapt_chunk_size(chunk_size, elapsed_ms), chunk_size)

  defp next_chunk_size(chunk_size, elapsed_ms, false),
    do: adapt_chunk_size(chunk_size, elapsed_ms)

  defp chunk_log_suffix(chunk_size, next_chunk_size, result_limited, is_last_chunk) do
    if(next_chunk_size != chunk_size, do: ", next chunk: #{next_chunk_size}", else: "") <>
      if(result_limited, do: " (result-limited, continuing below the last row kept)", else: "") <>
      if is_last_chunk, do: " (last chunk)", else: ""
  end

  defp handle_successful_chunk(
         socket,
         ref,
         raw_exchanges,
         chunk_index,
         chunk_size,
         elapsed_ms,
         boundary,
         result_limit,
         query,
         tenant_id,
         current_user
       ) do
    # Reset watchdog timer for next chunk
    if old_ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(old_ref)

    socket =
      assign(
        socket,
        :search_timeout_ref,
        Process.send_after(self(), {:search_timeout, ref}, search_timeout_ms())
      )

    # A failed boundary lookup reads as "last chunk" (the chunk query then ran
    # down to the bottom of the range), same as one that found fewer than
    # chunk_size rows remaining.
    chunk_lower = boundary_lower(boundary)

    # Take up to the result limit from this chunk. load_exchanges/7 fetches one
    # row past it, and that row's presence says the window holds more matches
    # than the chunk may return.
    result_limited = length(raw_exchanges) > result_limit
    chunk_results = Enum.take(raw_exchanges, result_limit)

    # Where the scan goes on from, whether this was the last chunk, and how
    # many rows it walked (an approximation either way: chunk_size is the
    # window, not an exact row count).
    #
    # A chunk that covered its window hands on the window's lower boundary. A
    # result-limited one stopped short of that boundary, and the rows between
    # the oldest one it kept and the boundary are still unread, so it hands on
    # that row instead and is not the last chunk even when its window reached
    # the bottom of the range. The cursor is the row's id, exclusive: the
    # chunk was read in id order, so everything it has not returned lies
    # strictly below. A millisecond bound with the overlap described below
    # would do for most data, and would loop forever on a single millisecond
    # holding more matches than the result limit. Of the window only the rows
    # kept are known to have been walked, so that is what such a chunk adds to
    # the count.
    {next_chunk_upper, is_last_chunk, rows_walked} =
      if result_limited do
        oldest_kept = Enum.min_by(chunk_results, & &1.id)
        {{:before_id, oldest_kept.id}, false, result_limit}
      else
        {chunk_lower, chunk_lower == nil, chunk_size}
      end

    # Accumulate results (capped to prevent unbounded memory growth)
    # Append: chunks scan newest→oldest, so each chunk has older results than the last.
    # O(length(accumulated)) per chunk, bounded by @max_accumulated_results (10K).
    # At 10K cap, each ++ is ~microseconds in BEAM; acceptable for infrequent chunk callbacks.
    # Consecutive chunks OVERLAP by one millisecond and both bounds are
    # inclusive: the next chunk's upper is this chunk's lower boundary, which
    # has millisecond precision, so every row in that millisecond is inside
    # both ranges. A chunk that is not result-limited therefore returns the
    # boundary rows its predecessor already returned. Deduplicate here rather
    # than making a bound exclusive — exclusive would drop the rows of that
    # millisecond the previous chunk stopped short of. (The chunk after a
    # result-limited one starts from an id, not a millisecond, and overlaps
    # nothing.)
    accumulated =
      (socket.assigns.accumulated_results ++ chunk_results) |> Enum.uniq_by(& &1.id)

    accumulated_capped = length(accumulated) > @max_accumulated_results
    accumulated = Enum.take(accumulated, @max_accumulated_results)

    rows_scanned = socket.assigns.rows_scanned + rows_walked

    # Adapt chunk size based on how long this chunk took. A result-limited
    # chunk may shrink it but never grows it: it answers fast because it
    # stopped at the limit, not because the window was cheap, and it moves
    # the scan on by the limit only. Growing on it took a search with dense
    # matches from 25,000 to the maximum in six chunks, after which every
    # step of a few hundred rows began with a boundary lookup a million rows
    # deep.
    next_chunk_size = next_chunk_size(chunk_size, elapsed_ms, result_limited)

    Logger.info(
      "[Search] Chunk #{chunk_index + 1} (#{chunk_size} rows, #{elapsed_ms}ms): " <>
        "found #{length(chunk_results)} matches, #{length(accumulated)} total, ~#{rows_scanned} rows scanned" <>
        chunk_log_suffix(chunk_size, next_chunk_size, result_limited, is_last_chunk)
    )

    per_page = page_size(socket)
    current_page = socket.assigns.current_page

    socket =
      socket
      |> assign(:accumulated_results, accumulated)
      |> assign(:accumulated_count, length(accumulated))
      |> assign(:rows_scanned, rows_scanned)
      |> assign(:search_task_pid, nil)
      |> assign(:current_chunk_index, chunk_index + 1)
      |> assign(:next_chunk_upper, next_chunk_upper)
      |> assign(:current_chunk_size, next_chunk_size)
      |> note_first_chunk_range(chunk_index, boundary, chunk_size)

    # Stream page results to UI
    {page_results, has_more} = accumulated_page(socket, accumulated)

    socket =
      socket
      |> deliver_results(page_results)
      # Running total so the status line ticks per chunk while the scan is in flight.
      |> update_search_elapsed()

    # Decide whether to continue scanning
    enough_for_page = length(accumulated) >= current_page * per_page + 1

    if is_last_chunk or accumulated_capped do
      # A scan that reached the bottom of the range holds the whole matching
      # set, so any column sort over it is exact; a capped one does not, and
      # neither does one whose last chunk was result-limited (is_last_chunk
      # is false for it, above).
      {:noreply,
       socket
       |> assign(:scan_exhausted, is_last_chunk and not accumulated_capped)
       |> finish_chunked_search()}
    else
      if enough_for_page do
        # Pause scanning — we have enough results for current page.
        # Paging forward resumes it.
        # Cancel the watchdog timer to prevent a false "Search timed out" error.
        if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

        # The page is on screen — the stats can have the database now, and so
        # can the range lookup when no count is coming to settle the sort
        # restriction. A column sort the range already allows (the first
        # chunk can answer that) needs the whole set, which the paused scan
        # does not hold.
        # Nothing is in flight while paused: a resume mints its own ref, so
        # the ref is cleared here like every other settled state.
        {:noreply,
         socket
         |> assign(:search_loading, false)
         |> assign(:search_ref, nil)
         |> assign(:search_timeout_ref, nil)
         |> finish_search_timing()
         |> start_pending_timeline()
         |> assign(:has_more_pages, true)
         |> persist_settled_results()
         |> maybe_start_range_lookup()
         |> maybe_run_whole_set_sort()}
      else
        # Continue to next chunk
        send(self(), {:search_next_chunk, ref, query, tenant_id, current_user})
        {:noreply, assign(socket, :has_more_pages, has_more)}
      end
    end
  end

  defp finish_chunked_search(socket) do
    # A scan that reached the bottom of the range lifts the sort restriction
    # (see refresh_sort_restriction/1). Settled before the page is cut, so a
    # column sort kept from an earlier search orders this delivery, in
    # memory, over the whole set.
    socket = refresh_sort_restriction(socket)
    accumulated = socket.assigns.accumulated_results
    {page_results, has_more} = accumulated_page(socket, accumulated)

    if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

    socket =
      socket
      |> assign(:search_loading, false)
      |> assign(:scan_complete, true)
      |> assign(:search_ref, nil)
      |> assign(:search_task_pid, nil)
      |> assign(:search_timeout_ref, nil)
      |> finish_search_timing()
      |> deliver_results(page_results)
      |> assign(:has_more_pages, has_more)

    # The whole range was scanned, so the count is exact. An empty scan makes
    # the timeline pointless (same as the single-query path) — cancel rather
    # than start it; otherwise let the deferred stats run now.
    socket =
      if accumulated == [] and socket.assigns.timeline_loading do
        cancel_timeline(socket)
      else
        start_pending_timeline(socket)
      end

    # A scan that stopped at the accumulation cap does not hold the whole set,
    # so its sort restriction is the range lookup's to settle, and a column
    # sort the range allows is the whole-set query's to deliver.
    socket
    |> assign(:total_count, length(accumulated))
    |> persist_settled_results()
    |> maybe_start_range_lookup()
    |> maybe_run_whole_set_sort()
  end

  # `chunk_to` is what the scan handed on (`next_chunk_upper`): a DateTime,
  # inclusive at millisecond precision, or `{:before_id, id}`, an exact
  # exclusive cursor left by a result-limited chunk.
  defp constrain_query_to_chunk(query, chunk_from, chunk_to) do
    import Ash.Query

    query
    |> then(fn q ->
      if chunk_from do
        from_id = UUIDv7.from_datetime(chunk_from)
        filter(q, id >= ^from_id)
      else
        q
      end
    end)
    |> then(fn q ->
      case chunk_to do
        nil ->
          q

        {:before_id, cursor_id} ->
          filter(q, id < ^cursor_id)

        %DateTime{} ->
          to_id = UUIDv7.upper_bound(chunk_to)
          filter(q, id <= ^to_id)
      end
    end)
  end

  # -- Range lookup: do the rows in the date range fit the sort threshold? --
  #
  # While a scan is paused the number of matches is unknown, but it cannot
  # exceed the tenant's rows in the search's date range, and whether those
  # number at most `sort_row_threshold` is one boundary lookup: the id
  # `threshold` rows below the top of the range, with no filters. No such row
  # means the range fits.
  #
  # The first chunk's own boundary lookup often answers it for nothing: it
  # counted `chunk_size` rows down from the top of the same range.
  defp note_first_chunk_range(socket, 0, boundary, chunk_size) do
    threshold = socket.assigns.sort_row_threshold

    within? =
      case boundary do
        {:ok, nil} when chunk_size <= threshold -> true
        {:ok, %DateTime{}} when chunk_size >= threshold -> false
        _ -> nil
      end

    # Without a date range the restriction stays on, as it always has.
    if is_nil(within?) or socket.assigns.chunked_date_range == {nil, nil} or
         not is_nil(socket.assigns.range_within_sort_threshold) do
      socket
    else
      socket
      |> assign(:range_within_sort_threshold, within?)
      |> refresh_sort_restriction()
    end
  end

  defp note_first_chunk_range(socket, _chunk_index, _boundary, _chunk_size), do: socket

  # Otherwise it takes a query of its own, in a task, once the page is on
  # screen (the scan paused, or stopped at the accumulation cap): results
  # first, like the stats. It is not run when something else settles the
  # restriction: a scan that reached the bottom of the range, or a count from
  # the timeline. Without a date range there is no range to bound.
  defp maybe_start_range_lookup(socket) do
    assigns = socket.assigns

    wanted? =
      connected?(socket) and DatabaseHealth.readable?() and assigns.chunked_search_active and
        is_nil(assigns.range_within_sort_threshold) and is_nil(assigns.range_lookup) and
        is_nil(assigns.count_within_sort_threshold) and not assigns.scan_exhausted and
        assigns.chunked_date_range != {nil, nil} and get_tenant_id(assigns) != nil

    if wanted?, do: start_range_lookup(socket), else: socket
  end

  defp start_range_lookup(socket) do
    assigns = socket.assigns
    lv_pid = self()
    ref = make_ref()
    table = assigns.target.table()
    tenant_id = get_tenant_id(assigns)
    threshold = assigns.sort_row_threshold
    {from_date, to_date} = assigns.chunked_date_range

    start_result =
      Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
        # The top of the range is where the scan started from.
        range_top = to_date || UUIDv7.now()

        within? =
          case find_chunk_lower_boundary(table, tenant_id, from_date, range_top, threshold) do
            {:ok, nil} -> true
            {:ok, _row_past_threshold} -> false
            :error -> nil
          end

        send(lv_pid, {:range_within_sort_threshold, ref, within?})
      end)

    case start_result do
      {:ok, pid} ->
        # Monitored, because a task that dies without sending its answer would
        # otherwise stay on record as in flight for the rest of the search.
        # `owes_sort_reset` is set by settle_abandoned_count/1.
        assign(socket, :range_lookup, %{
          ref: ref,
          pid: pid,
          monitor: Process.monitor(pid),
          owes_sort_reset: false
        })

      {:error, reason} ->
        Logger.error(
          "[Search] Failed to start the range lookup, column sorting stays off: #{inspect(reason)}"
        )

        socket
    end
  end

  # `within?` is nil for a lookup that failed, or died (the :DOWN clause).
  defp apply_range_lookup(socket, within?) do
    %{monitor: monitor, owes_sort_reset: owes_sort_reset?} = socket.assigns.range_lookup
    Process.demonitor(monitor, [:flush])

    socket =
      socket
      |> assign(:range_lookup, nil)
      |> assign(:range_within_sort_threshold, within?)
      |> refresh_sort_restriction()
      # The snapshot of the settled scan carries the answer, so a restore
      # does not ask again.
      |> persist_settled_results()

    cond do
      # The page is still ordered by a column sort that was waiting on this
      # answer (settle_abandoned_count/1), and the answer refuses it.
      socket.assigns.sort_restricted and owes_sort_reset? ->
        reset_refused_column_sort(socket)

      # A column sort kept from an earlier search can be honoured now. With a
      # chunk in flight (the user paged on) it waits for the scan to settle
      # again, which checks for itself.
      socket.assigns.search_loading ->
        socket

      true ->
        maybe_run_whole_set_sort(socket)
    end
  end

  # Kill a lookup in flight and forget its ref, so an answer already in the
  # mailbox matches nothing; terminate_range_lookup/1 drops the monitor, so
  # the kill is not reported back as a lookup that died.
  defp cancel_range_lookup(socket) do
    terminate_range_lookup(socket.assigns[:range_lookup])
    assign(socket, :range_lookup, nil)
  end

  defp handle_timeline_batch(socket, request, continuation, is_first, graph_type) do
    # Spawn a background Task for DB queries — keeps the LiveView free while batches load.
    # Each task runs @timeline_batch_size sequential bucket queries to amortise the
    # send→handle_info round-trip overhead without losing progressive chart updates.
    lv_pid = self()

    case Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
           result =
             try do
               load_n_timeline_batches(graph_type, request, continuation, @timeline_batch_size)
             rescue
               e ->
                 Logger.error("[Timeline] Task crashed: #{Exception.message(e)}")
                 {:error, "Task crashed: #{Exception.message(e)}"}
             end

           send(lv_pid, {:timeline_batch_result, result, request, is_first, graph_type})
         end) do
      {:ok, task_pid} ->
        {:noreply,
         socket
         |> assign(:timeline_task_pid, task_pid)
         |> arm_timeline_watchdog(Map.get(request, :load_ref))}

      {:error, reason} ->
        Logger.error("[Timeline] Failed to start batch task: #{inspect(reason)}")
        {:noreply, assign(socket, :timeline_loading, false)}
    end
  end

  # Query @timeline_batch_size consecutive time buckets in a single Task, accumulating
  # results into one list. Halts early when the end of the date range is reached (nil
  # continuation) or on error.
  defp load_n_timeline_batches(graph_type, request, continuation, n) do
    # Each batch returns exactly one bucket — prepend it for O(1) cons, then
    # reverse once at the end to restore chronological order.
    result =
      Enum.reduce_while(1..n, {:ok, [], continuation}, fn _i, {:ok, acc_buckets, cont} ->
        case load_timeline_batch_for_graph(request.target, graph_type, request, cont) do
          {:ok, [], nil} ->
            {:halt, {:ok, acc_buckets, nil}}

          # Empty bucket with a continuation — shouldn't happen with the current
          # load_one_bucket implementation, but guard it to avoid a CaseClauseError.
          {:ok, [], cont} ->
            Logger.warning(
              "[Timeline] Unexpected empty bucket with continuation #{inspect(cont)}; halting batch"
            )

            {:halt, {:ok, acc_buckets, nil}}

          {:ok, [bucket], nil} ->
            {:halt, {:ok, [bucket | acc_buckets], nil}}

          {:ok, [bucket], next_cont} ->
            {:cont, {:ok, [bucket | acc_buckets], next_cont}}

          {:error, reason} ->
            # Error in one bucket terminates this task's window. Buckets already
            # pushed to the client (from prior tasks) are unaffected; only the
            # in-progress batch (acc_buckets) is discarded to keep the chart consistent.
            {:halt, {:error, reason}}
        end
      end)

    case result do
      {:ok, buckets, cont} -> {:ok, Enum.reverse(buckets), cont}
      error -> error
    end
  end

  defp apply_timeline_batch_result(socket, result, request, is_first, graph_type) do
    case result do
      {:ok, buckets, next_continuation} ->
        socket = apply_timeline_ok(socket, buckets, next_continuation, is_first, graph_type)

        if next_continuation do
          # Nil the PID before sending so cancel_search between here and the new task
          # spawning in handle_timeline_batch doesn't try to terminate a dead process.
          send(self(), {:load_timeline_batch, request, next_continuation, false})
          {:noreply, assign(socket, :timeline_task_pid, nil)}
        else
          # Last batch: unconditionally finalize total_count (even if 0 — empty result set).
          # The :loading guard above prevents "Showing N of 0" flash when recent buckets are
          # empty; here we must write the real value so the display doesn't stay at :loading.
          if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

          {:noreply,
           socket
           |> assign(:timeline_loading, false)
           |> assign(:timeline_task_pid, nil)
           |> assign(:timeline_timeout_ref, nil)
           |> finish_timeline_timing()
           |> assign(:total_count, socket.assigns.timeline_count_accumulator)
           |> persist_settled_results()
           |> maybe_run_whole_set_sort()}
        end

      {:error, error} ->
        Logger.error("[Timeline] Failed to load timeline batch: #{inspect(error)}")

        # Tasks are sequential; no other tasks are in flight when an error is received.
        # Finalize total_count from whatever was accumulated so far — without this,
        # total_count stays as :loading (showing "…") indefinitely since timeline_loading
        # is set to false here, which prevents the watchdog from cleaning it up.
        {:noreply,
         socket
         |> assign(:timeline_loading, false)
         |> assign(:timeline_task_pid, nil)
         |> assign(:timeline_has_data, false)
         |> finish_timeline_timing()
         |> assign(:total_count, socket.assigns.timeline_count_accumulator)
         # A partial count says the set is small only by not having counted
         # the rest: the sort restriction is the scan's and the range
         # lookup's to settle.
         |> settle_abandoned_count()
         |> notify_warning("Timeline query failed.")
         |> push_timeline("timeline:error", %{
           graph_type: graph_type,
           message: "Failed to load timeline",
           code: "query_error"
         })}
    end
  end

  defp apply_timeline_ok(socket, buckets, next_continuation, is_first, graph_type) do
    was_restricted = socket.assigns.sort_restricted
    bucket_count = Enum.sum(Enum.map(buckets, & &1.count))
    running_count = socket.assigns.timeline_count_accumulator + bucket_count
    mode = if is_first, do: "replace", else: "append"
    formatted = format_timeline_buckets(socket.assigns.target, graph_type, buckets)

    Logger.debug(
      "[Timeline] batch finished: #{length(buckets)} buckets, has_more=#{next_continuation != nil}"
    )

    # Describes this load only: the first batch starts it afresh, later ones
    # add to it. OR'd across loads, a load that found nothing inherited the
    # previous one's `true`, and the "no data" overlay and the chart hook, which
    # both read it, then showed an empty chart instead of the overlay.
    has_data = buckets != [] or (not is_first and socket.assigns.timeline_has_data)

    # Executions whose steps ran work outside the BEAM, on the Reductions
    # graph (`TimelinePipelineExecutions`): its header marks the count as
    # incomplete while any are in range.
    outside =
      if(is_first, do: 0, else: Map.get(socket.assigns, :timeline_outside, 0)) +
        Enum.sum(Enum.map(buckets, &(Map.get(&1, :outside) || 0)))

    socket
    |> assign(:timeline_has_data, has_data)
    |> assign(:timeline_count_accumulator, running_count)
    |> assign(:timeline_outside, outside)
    |> hold_timeline_buckets(graph_type, formatted, is_first, next_continuation == nil)
    |> persist_chart(next_continuation == nil)
    # Keep :loading until at least one non-empty bucket arrives — avoids flashing
    # "Showing 5 of 0 results" when the most recent buckets are empty and older
    # buckets (with the actual data) haven't loaded yet. For a truly empty result
    # set (0 exchanges), total_count stays :loading (showing "…") throughout all
    # intermediate batches and is finalized to 0 only when the last batch arrives.
    |> assign(:total_count, if(running_count > 0, do: running_count, else: :loading))
    |> assign(:count_within_sort_threshold, running_count <= socket.assigns.sort_row_threshold)
    |> refresh_sort_restriction()
    |> push_timeline("timeline:data", %{
      graph_type: graph_type,
      buckets: formatted,
      mode: mode,
      has_more: next_continuation != nil
    })
    # If sort just became restricted and we're on a non-PK field, reset to id.
    # Also rotate search_ref so any in-flight async search task (which was built with
    # sort_restricted: false in its assigns_snapshot) is rejected when it completes —
    # otherwise it could overwrite the correctly-sorted re-query results.
    |> maybe_activate_sort_restriction(was_restricted)
  end

  # Terminate stale tasks and force re-query when the restriction has just come on:
  # the result set crossed the sort threshold, or (after Cancel) nothing vouches
  # for its size any more.
  defp maybe_activate_sort_restriction(socket, was_restricted) do
    if socket.assigns.sort_restricted and not was_restricted do
      reset_refused_column_sort(socket)
    else
      socket
    end
  end

  # Put a column sort the restriction refuses back to the default and
  # re-deliver the page. A no-op when the sort is one the restriction allows.
  defp reset_refused_column_sort(socket) do
    target = socket.assigns.target

    if socket.assigns.sort_restricted and
         socket.assigns.sort_field not in target.unrestricted_sort_fields() do
      # A count over the threshold is the one case where the set is known to
      # be too large; in every other the restriction is on because nothing
      # says how large it is.
      too_large? = socket.assigns.count_within_sort_threshold == false

      if too_large? do
        running_count = socket.assigns.timeline_count_accumulator

        Logger.info(
          "[Search] Sort restriction activated (#{running_count} > #{socket.assigns.sort_row_threshold}), resetting to id"
        )
      else
        Logger.info(
          "[Search] Sort restriction activated (result set size unknown), resetting to id"
        )
      end

      if pid = socket.assigns.search_task_pid do
        Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
      end

      # Cancel the stale search watchdog — its ref is about to be rotated, so it
      # would fire and be ignored anyway, but cancelling avoids mailbox noise.
      if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

      # Note: timeline_load_ref is intentionally NOT rotated here — the timeline must
      # continue loading so sort_restricted is eventually finalized. Rotating the ref
      # would orphan in-flight tasks and leave timeline_loading: true for up to 90s.

      send(self(), :force_pk_sort_requery)

      {default_sort_field, default_sort_dir} = target.default_sort()

      socket
      |> assign(:search_task_pid, nil)
      |> assign(:search_timeout_ref, nil)
      # timeline_task_pid is nilled by apply_timeline_batch_result immediately after
      # this function returns (before the next {:load_timeline_batch} send), so a
      # cancel_search arriving in that window will see nil and skip terminate_child.
      |> assign(:sort_field, default_sort_field)
      |> assign(:sort_direction, default_sort_dir)
      # The re-delivery writes the URL without the sort; an event that patches
      # before it lands (collapsing the chart does) builds its URL from
      # url_params, and handle_params would read the refused sort back in.
      |> update(:url_params, &Map.drop(&1, [@sort_param, @sort_dir_param]))
      |> assign(:current_page, 1)
      |> assign(:search_ref, {:pk_sort_reset, make_ref()})
      |> assign(:search_loading, false)
      |> notify_info(
        if(too_large?,
          do: "Sort reset to Timestamp — result set too large for column sorting.",
          else:
            "Sort reset to Timestamp — the size of the result set is not known, so column sorting is off."
        )
      )
    else
      socket
    end
  end

  # The graph set, its loaders and its bucket shapes belong to the target.
  defp load_timeline_batch_for_graph(target, graph_type, request, continuation) do
    target.timeline_batch(graph_type, request, continuation)
  end

  defp format_timeline_buckets(target, graph_type, buckets) do
    target.format_timeline_buckets(graph_type, buckets)
  end

  # The row menu opens the test editor on a test seeded from this exchange, and
  # creates nothing — the same route the monitor's HTTP tab takes, so a click
  # here and a click there land on the same screen with the same seed.
  #
  # Creating a test needs the tenant admin or developer role. The role is read
  # again here rather than taken from the assigns: the menu leaves the items
  # out for everyone else, and that stops nobody from pushing the event.
  defp open_test_editor(socket, event, request_id, test_type) do
    %{current_user: user, current_tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        open_test_in_workbench(socket, test_type, request_id)

      access ->
        TestWriteAccess.log_refusal("SearchLive #{event}", user, tenant_id, access)

        socket
        |> assign(:can_create_test, false)
        |> notify_error(TestWriteAccess.refusal_message(access, "create tests"))
    end
  end

  # The editor opens as a Workbench tab, on a test seeded
  # from the exchange (`Workbench.TestEditorItem`), and the page stays.
  defp open_test_in_workbench(socket, test_type, request_id) do
    case TestEditorItem.new_key(%{"type" => to_string(test_type), "from_exchange" => request_id}) do
      {:ok, key} ->
        Workbench.open_or_queue(socket, key)

      {:error, message} ->
        Logger.warning("[SearchLive] Refused a new test from exchange #{request_id}: #{message}")
        notify_error(socket, message)
    end
  end

  # The row menu opens a new pipeline's flow, seeded from this
  # exchange, and creates nothing — the same route the monitor's HTTP tab
  # takes. Writing a pipeline needs the tenant admin role, read again here:
  # the menu leaves the item out for everyone else, and that stops nobody
  # from pushing the event. The flow opens as a
  # Workbench tab (`Workbench.PipelineFlowItem`), and the page stays.
  defp open_pipeline_editor(socket, request_id) do
    %{current_user: user, current_tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        Workbench.open_or_queue(
          socket,
          FlowComponents.new_workbench_key(%{"from_exchange" => request_id})
        )

      access ->
        PipelineWriteAccess.log_refusal("SearchLive create_pipeline", user, tenant_id, access)

        socket
        |> assign(:can_create_pipeline, false)
        |> notify_error(PipelineWriteAccess.refusal_message(access, "create pipelines"))
    end
  end

  # Computed at mount and on a tenant change, never per render. The mount
  # passes its `:mount_memberships`; a tenant change passes nothing and reads.
  defp assign_write_access(socket, user, tenant_id, memberships \\ nil) do
    socket
    |> assign(
      :can_create_test,
      TestWriteAccess.granted?(TestWriteAccess.check(user, tenant_id, memberships))
    )
    |> assign(
      :can_create_pipeline,
      PipelineWriteAccess.granted?(PipelineWriteAccess.check(user, tenant_id, memberships))
    )
    # The replay modal's link to the auth profiles, on the tenant page.
    |> assign(:is_tenant_admin, SystemsComponents.can_admin?(user, tenant_id, memberships))
  end

  defp load_and_filter_data(socket, opts \\ []) do
    OfflineGuard.needs_database!()
    do_load_and_filter_data(socket, opts)
  end

  defp do_load_and_filter_data(socket, opts) do
    # The viewer's permission is read again as a search starts. When it
    # changed, the rows held were matched under the other permission, so a
    # sort or page change that would re-cut them becomes a search of its
    # own. The rows a search loads replace the ones a value was peeked at in.
    {socket, permission_changed?} = refresh_masking_permission(socket)
    socket = MaskingReveal.forget_all(socket)
    skip_timeline = Keyword.get(opts, :skip_timeline, false) and not permission_changed?
    per_page = page_size(socket)
    date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
    current_page = socket.assigns.current_page
    offset = (current_page - 1) * per_page

    {query, query_error} = build_search_query(socket.assigns, date_range)
    current_user = socket.assigns[:current_user]
    tenant_id = get_tenant_id(socket.assigns)

    # Fresh timeline ref invalidates any in-flight batches from a prior search.
    # Only rotate when actually loading the timeline — rotating on skip_timeline: true
    # would silently discard in-flight batch messages and leave the chart stuck loading.
    socket =
      if skip_timeline do
        socket
      else
        # A new search: the buckets held are the previous search's, and so are
        # the rows cached until this one settles.
        ResultCache.supersede(socket.assigns.result_cache_key, socket.assigns.search_type)

        socket
        |> assign(:timeline_load_ref, make_ref())
        |> assign(:timeline_buckets, %{})
      end

    # Start timeline loading — internally sends {:load_timeline_batch} to self.
    socket = maybe_load_timeline_data(socket, skip_timeline, tenant_id, date_range)

    if skip_timeline do
      # Sort/page changes: if chunked search is active, paginate from accumulated results.
      # Otherwise, use the existing synchronous query path.
      if socket.assigns.chunked_search_active and socket.assigns.accumulated_results != [] and
           not socket.assigns.whole_set_sort_active do
        paginate_accumulated_results(socket)
      else
        # Sort/page changes — fast with PK sort (LIMIT 20 in table mode, 1000 in
        # tree mode), run synchronously.
        # Use a short timeout so pool exhaustion blocks the LiveView for at most 10 s.
        # Deliberately not derived from SEARCH_STATEMENT_TIMEOUT_MS: this runs in the
        # LiveView process. When Ash kills its task the connection is dropped, and
        # Postgrex sends PostgreSQL a cancel request as it disconnects, so the
        # statement does not run on after the 10 s.
        {exchanges, read_error} =
          load_exchanges(query, socket.assigns, current_user, tenant_id, per_page, offset,
            timeout: 10_000
          )

        log_search_results(Enum.take(exchanges, per_page), current_page, socket.assigns)

        socket
        |> apply_search_results(exchanges, per_page, current_page)
        |> handle_search_errors(query_error, read_error)
      end
    else
      if query_error do
        # Query failed to build — no point running a task; just show the error.
        # Also clear any in-flight timeline so it doesn't keep updating total_count
        # while the search itself shows an error toast.
        socket
        |> assign(:search_loading, false)
        |> reset_search_timing()
        |> clear_timeline_data()
        |> handle_search_errors(query_error, nil)
      else
        # Every search is a chunked scan: newest-first, progress on the status
        # line, paused as soon as the page is full. It used to be reserved for
        # text conditions on the theory that everything else hit an index;
        # most exchange columns the picker offers have none, so a plain
        # "retry count > 0" over a week ran as one statement under the
        # watchdog with nothing on screen until it finished. The one-query
        # path survives for a column sort the count has shown to be small
        # (`run_whole_set_sort/1`) and for the no-tenant case the boundary
        # query cannot serve.
        if tenant_id != nil do
          # Build query WITHOUT date range — chunks provide their own time windows
          # via constrain_query_to_chunk to avoid duplicate date conditions in SQL.
          {chunk_query, chunk_query_error} = build_search_query(socket.assigns, {nil, nil})

          if chunk_query_error do
            socket
            |> assign(:search_loading, false)
            |> reset_search_timing()
            |> clear_timeline_data()
            |> handle_search_errors(chunk_query_error, nil)
          else
            start_chunked_search(socket, chunk_query, date_range, tenant_id, current_user)
          end
        else
          start_standard_async_search(
            socket,
            query,
            query_error,
            current_user,
            tenant_id,
            per_page,
            offset
          )
        end
      end
    end
  end

  # Standard single-query async search (extracted from load_and_filter_data)
  defp start_standard_async_search(
         socket,
         query,
         query_error,
         current_user,
         tenant_id,
         per_page,
         offset
       ) do
    search_ref = make_ref()
    lv_pid = self()
    current_page = socket.assigns.current_page

    assigns_snapshot = %{
      sort_restricted: socket.assigns.sort_restricted,
      sort_field: socket.assigns.sort_field,
      sort_direction: socket.assigns.sort_direction,
      target: socket.assigns.target,
      filters: socket.assigns.filters
    }

    if old_pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, old_pid)
    end

    start_result =
      Task.Supervisor.start_child(Alternera.TaskSupervisor, fn ->
        result =
          try do
            load_exchanges(query, assigns_snapshot, current_user, tenant_id, per_page, offset)
          rescue
            e ->
              Logger.error(
                "[Search] Task exception: #{Exception.message(e)}\n#{Exception.format_stacktrace(__STACKTRACE__)}"
              )

              {[], Exception.message(e)}
          end

        send(
          lv_pid,
          {:search_result, search_ref, result, query_error, per_page, current_page}
        )
      end)

    case start_result do
      {:ok, task_pid} ->
        if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

        search_timeout_ref =
          Process.send_after(lv_pid, {:search_timeout, search_ref}, search_timeout_ms())

        socket
        |> assign(:search_task_pid, task_pid)
        |> assign(:search_loading, true)
        |> assign(:search_ref, search_ref)
        |> assign(:search_timeout_ref, search_timeout_ref)
        |> start_search_timing()
        |> assign(:has_more_pages, false)
        |> assign(:chunked_search_active, false)

      {:error, reason} ->
        Logger.error("[Search] Failed to start search task: #{inspect(reason)}")

        socket
        |> assign(:search_loading, false)
        |> reset_search_timing()
        |> clear_timeline_data()
        |> notify_error("Search failed to start. Please try again.")
    end
  end

  # Find the lower boundary for a chunk: the timestamp `chunk_size` rows before chunk_upper.
  # `{:ok, nil}` if fewer than chunk_size rows remain (this is the last chunk),
  # `:error` when the lookup itself failed. The two are kept apart because
  # they are not the same fact: the scan treats a failure as the last chunk
  # too and reads everything remaining, but only a lookup that answered says
  # how many rows the range holds (note_first_chunk_range/4,
  # start_range_lookup/1).
  #
  # `chunk_upper` is a DateTime, inclusive at millisecond precision, or the
  # `{:before_id, id}` cursor a result-limited chunk leaves, exclusive.
  #
  # `table` is interpolated into the SQL as a source name, so it is checked
  # against the same allow-list `ScanCap` uses; it comes from the target, never
  # from a parameter.
  defp bound_chunk_upper(query, {:before_id, cursor_id}) do
    import Ecto.Query
    from(e in query, where: e.id < type(^cursor_id, :binary_id))
  end

  defp bound_chunk_upper(query, %DateTime{} = chunk_upper) do
    import Ecto.Query
    upper_id = UUIDv7.upper_bound(chunk_upper)
    from(e in query, where: e.id <= type(^upper_id, :binary_id))
  end

  defp bound_from_date(query, nil), do: query

  defp bound_from_date(query, from_date) do
    import Ecto.Query
    from_id = UUIDv7.from_datetime(from_date)
    from(e in query, where: e.id >= type(^from_id, :binary_id))
  end

  defp find_chunk_lower_boundary(table, tenant_id, from_date, chunk_upper, chunk_size) do
    import Ecto.Query

    if table not in ScanCap.allowed_tables() do
      raise ArgumentError, "[Search] chunk boundary on disallowed table #{inspect(table)}"
    end

    case Ecto.UUID.dump(tenant_id) do
      {:ok, tenant_uuid} ->
        query =
          from(e in table,
            where: e.tenant_id == ^tenant_uuid,
            order_by: [desc: e.id],
            offset: ^chunk_size,
            limit: 1,
            # `type/2`, because this query is SCHEMALESS: over a string source
            # Ecto has no type information, so a bare `e.id` comes back as the
            # raw 16 bytes and `UUIDv7.to_datetime/1` — which dumps a string —
            # rejected every one of them. The nil that produced reads as "last
            # chunk" to the caller, so the chunked scan never chunked: it ran
            # one unbounded pass, which is the thing chunking exists to avoid.
            select: type(e.id, :binary_id)
          )

        query =
          query
          |> bound_chunk_upper(chunk_upper)
          |> bound_from_date(from_date)

        case search_repo().one(query) do
          nil ->
            {:ok, nil}

          id when is_binary(id) ->
            case UUIDv7.to_datetime(id) do
              {:ok, dt} ->
                {:ok, dt}

              # As in `ScanCap`: this fired on every call until the projection
              # above carried `type/2`, and should now never fire. A stray one
              # silently downgrades the scan to a single unbounded chunk, so
              # it is worth a line.
              {:error, reason} ->
                Logger.warning(
                  "[Search] Chunk boundary id #{inspect(id)} did not decode " <>
                    "(#{inspect(reason)}); the scan treats this as the last chunk"
                )

                :error
            end
        end

      :error ->
        Logger.warning(
          "[Search] Invalid tenant_id in find_chunk_lower_boundary; the scan treats this as the last chunk"
        )

        :error
    end
  rescue
    e ->
      # For the scan: last chunk — scan everything remaining.
      Logger.warning("[Search] Boundary query failed: #{Exception.message(e)}")
      :error
  end

  # Adapt chunk size based on how long the previous chunk took.
  # Fast chunks → grow (scan more per round), slow chunks → shrink (avoid timeouts).
  defp adapt_chunk_size(current_size, elapsed_ms) do
    next =
      cond do
        elapsed_ms < @chunk_target_fast_ms -> current_size * 2
        elapsed_ms > @chunk_target_slow_ms -> div(current_size, 2)
        true -> current_size
      end

    next |> max(chunk_size_floor()) |> min(@max_chunk_size)
  end

  # Start a chunked search: set state and send message to begin scanning.
  # Boundary computation is deferred to the async task to avoid blocking the LiveView.
  defp start_chunked_search(socket, query, date_range, tenant_id, current_user) do
    Logger.info("[Search] Starting chunked search")

    search_ref = make_ref()

    # Terminate any existing search task
    if old_pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, old_pid)
    end

    if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

    {_from_date, to_date} = date_range

    socket =
      socket
      |> assign(:chunked_search_active, true)
      |> assign(:chunked_date_range, date_range)
      |> assign(:next_chunk_upper, to_date || UUIDv7.now())
      |> assign(:current_chunk_index, 0)
      |> assign(:current_chunk_size, initial_chunk_size())
      |> assign(:accumulated_results, [])
      |> assign(:accumulated_count, 0)
      |> assign(:rows_scanned, 0)
      |> assign(:scan_complete, false)
      |> assign(:scan_exhausted, false)
      |> assign(:whole_set_sort_active, false)
      # What the previous search's scan and range lookup established about
      # the sort threshold is not this search's. The timeline's side was
      # already set for this search (maybe_load_timeline_data/4 runs first):
      # with a count on its way the headers start unlocked, without one they
      # stay locked until this scan or its range lookup says otherwise.
      |> cancel_range_lookup()
      |> assign(:range_within_sort_threshold, nil)
      |> assign(:sort_row_threshold, sort_row_threshold(socket))
      |> refresh_sort_restriction()
      |> assign(:search_loading, true)
      |> assign(:search_ref, search_ref)
      |> assign(:search_task_pid, nil)
      |> assign(
        :search_timeout_ref,
        Process.send_after(self(), {:search_timeout, search_ref}, search_timeout_ms())
      )
      |> start_search_timing()
      |> assign(:has_more_pages, false)

    # Start scanning — boundaries will be computed in the first async task
    send(self(), {:search_next_chunk, search_ref, query, tenant_id, current_user})

    socket
  end

  # Paginate from accumulated results (used during chunked search for page changes)
  defp paginate_accumulated_results(socket) do
    {page_results, has_more} = accumulated_page(socket, socket.assigns.accumulated_results)

    socket
    |> deliver_results(page_results)
    # A paused scan can still yield more rows, so keep paging available.
    |> assign(:has_more_pages, has_more or not socket.assigns.scan_complete)
  end

  # The single place a page is cut out of the chunked accumulation. Every caller
  # must go through here: slicing the raw list yields scan order (time desc) and
  # silently ignores the chosen sort, which is what made sorting appear dead
  # whenever a text filter was active.
  defp accumulated_page(socket, accumulated) do
    per_page = page_size(socket)
    offset = (socket.assigns.current_page - 1) * per_page
    sorted = sort_accumulated_results(accumulated, socket.assigns)

    {Enum.slice(sorted, offset, per_page), length(sorted) > offset + per_page}
  end

  # Chunked search (text filters: url/headers/body) paginates from the
  # accumulated list in memory, so the sort has to be applied here as well —
  # the database ORDER BY only ordered rows *within* each scanned chunk, so
  # slicing the accumulation raw ignored the chosen sort entirely and changing
  # the sort while a text filter was active appeared to do nothing.
  #
  # The scan is incremental, so a non-time sort orders what has been scanned so
  # far rather than the whole matching set; scanning deeper refines it. That is
  # inherent to chunked search; a small set gets a whole-set sort
  # (run_whole_set_sort/1).
  defp sort_accumulated_results([], _assigns), do: []

  defp sort_accumulated_results(results, assigns) do
    {field, direction} = effective_sort(assigns)

    # Two stable passes give the same {field direction, id desc} ordering the
    # SQL query uses, without needing a mixed-direction comparator.
    results
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.sort_by(&accumulated_sort_key(field, &1), direction)
  end

  # Mirrors the database ordering: rows with a NULL value sort as the largest
  # (Postgres puts them first on DESC and last on ASC), and timestamps compare
  # chronologically rather than by struct term order.
  defp accumulated_sort_key(field, row) do
    case Map.get(row, field) do
      nil -> {1, nil}
      %DateTime{} = dt -> {0, DateTime.to_unix(dt, :microsecond)}
      url when field in @url_sort_fields -> {0, QueryBuilder.url_path(url)}
      value -> {0, value}
    end
  end

  # Enforce PK sort when restricted, regardless of what sort_field says. Shared
  # by the SQL query and the in-memory chunked sort so the two cannot drift.
  defp effective_sort(assigns) do
    if assigns.sort_restricted and
         assigns.sort_field not in assigns.target.unrestricted_sort_fields() do
      {:id, :desc}
    else
      {assigns.sort_field, assigns.sort_direction}
    end
  end

  # Resume chunked search if paginating beyond accumulated results
  defp maybe_resume_chunked_search(socket) do
    if socket.assigns.chunked_search_active and not socket.assigns.scan_complete and
         not socket.assigns.search_loading and not socket.assigns.whole_set_sort_active do
      per_page = page_size(socket)
      current_page = socket.assigns.current_page
      needed = current_page * per_page + 1
      available = length(socket.assigns.accumulated_results)

      if available < needed do
        resume_chunked_search(socket)
      else
        socket
      end
    else
      socket
    end
  end

  # Resume scanning from where we left off
  defp resume_chunked_search(socket) do
    # A fresh ref: a whole-set sort query may have run (and cleared the ref)
    # while the scan was paused, and the chunk messages must match what the
    # socket holds when they land.
    ref = make_ref()
    # Build query WITHOUT date range — chunks provide their own time windows
    # (same as start_chunked_search to avoid duplicate date conditions)
    {query, _query_error} = build_search_query(socket.assigns, {nil, nil})
    tenant_id = get_tenant_id(socket.assigns)
    current_user = socket.assigns[:current_user]

    # Scan time keeps accumulating across resumes (paused time
    # excluded), so the figure stays "time spent scanning", not time since click.
    resumed_start = System.monotonic_time(:millisecond) - (socket.assigns.search_elapsed_ms || 0)

    socket =
      socket
      |> assign(:search_loading, true)
      |> assign(:search_ref, ref)
      |> assign(:search_started_at, resumed_start)

    send(self(), {:search_next_chunk, ref, query, tenant_id, current_user})
    socket
  end

  # -- Whole-set column sort --
  #
  # The chunked scan sorts what it has scanned, which is exact only once the
  # scan reached the bottom of the range. For a column sort on a paused scan
  # the page needs the whole matching set, and it fetches it with one sorted
  # query — but only when the set has been shown to be within the sort
  # threshold, the same gate that locks the column headers: by the timeline's
  # count once it is final, or, with no count (the chart collapsed), by the
  # range lookup. A sort chosen before the count lands is applied to the
  # accumulation meanwhile and re-run over the whole set when the count
  # arrives; a count over the threshold resets the sort to Timestamp instead
  # (maybe_activate_sort_restriction).
  defp whole_set_sort_wanted?(assigns) do
    assigns.chunked_search_active and not assigns.whole_set_sort_active and
      assigns.sort_field not in assigns.target.unrestricted_sort_fields() and
      not assigns.scan_exhausted and not assigns.sort_restricted and
      (is_integer(assigns.total_count) or assigns.range_within_sort_threshold == true) and
      not assigns.timeline_loading
  end

  defp maybe_run_whole_set_sort(socket) do
    if whole_set_sort_wanted?(socket.assigns), do: run_whole_set_sort(socket), else: socket
  end

  # Leaving a whole-set sort while its query is still in flight: the task is
  # killed and the ref rotated so its result is rejected if it lands anyway
  # — otherwise it would overwrite the Timestamp page the user just went back
  # to, since `{:search_result, ref, ...}` only checks the ref. Same guard as
  # maybe_activate_sort_restriction/2. With nothing loading, the resume that
  # follows can pick the scan up again.
  defp abandon_whole_set_sort(socket) do
    if pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

    socket
    |> assign(:whole_set_sort_active, false)
    |> assign(:search_task_pid, nil)
    |> assign(:search_timeout_ref, nil)
    |> assign(:search_ref, nil)
    |> assign(:search_loading, false)
    |> finish_search_timing()
  end

  defp run_whole_set_sort(socket) do
    per_page = page_size(socket)
    offset = (socket.assigns.current_page - 1) * per_page
    date_range = calculate_date_range(socket.assigns.filters, socket.assigns.timezone)
    {query, query_error} = build_search_query(socket.assigns, date_range)

    Logger.info(
      "[Search] Whole-set sort by #{socket.assigns.sort_field} over " <>
        if(is_integer(socket.assigns.total_count),
          do: "#{socket.assigns.total_count} rows",
          else: "a range within the sort threshold"
        )
    )

    # The paused scan's state is kept: returning to Timestamp pages from the
    # accumulation again and can resume the scan. start_standard_async_search/7
    # puts `chunked_search_active` down and it is put back up right after;
    # nothing in between may derive the sort restriction, which reads it
    # (sort_restricted_by_evidence?/1) and would lock the sort being run.
    socket
    |> start_standard_async_search(
      query,
      query_error,
      socket.assigns[:current_user],
      get_tenant_id(socket.assigns),
      per_page,
      offset
    )
    |> assign(:chunked_search_active, true)
    |> assign(:whole_set_sort_active, true)
  end

  # The "~N rows" figure of the status line: the rows of the chunks that have
  # landed, plus an estimate for the one in flight. A chunk adds its window
  # when it lands, unless it comes back result-limited and adds the limit
  # (handle_successful_chunk/11). The chunk that follows a result-limited one
  # is most likely limited again, so it is estimated at the limit; estimating
  # it at the window made the figure drop by a whole chunk size at every step
  # of a scan with dense matches. Public for its test.
  @doc false
  def rows_scanned_estimate(%{search_loading: false, rows_scanned: rows_scanned}),
    do: rows_scanned

  def rows_scanned_estimate(%{next_chunk_upper: {:before_id, _id}, rows_scanned: rows_scanned}),
    do: rows_scanned + chunk_result_limit()

  def rows_scanned_estimate(%{rows_scanned: rows_scanned, current_chunk_size: chunk_size}),
    do: rows_scanned + chunk_size

  # -- Search timing (wall clock, shown next to the result count) --

  # No search ran (e.g. the query failed to build), so the previous search's
  # duration must not stay on the badge next to the new error.
  defp reset_search_timing(socket) do
    socket
    |> assign(:search_started_at, nil)
    |> assign(:search_elapsed_ms, nil)
    |> assign(:searched_at, nil)
  end

  defp start_search_timing(socket) do
    socket
    |> assign(:search_started_at, System.monotonic_time(:millisecond))
    |> assign(:searched_at, DateTime.utc_now())
    |> assign(:search_elapsed_ms, nil)
  end

  defp update_search_elapsed(socket) do
    case socket.assigns.search_started_at do
      nil ->
        socket

      started_at ->
        assign(socket, :search_elapsed_ms, System.monotonic_time(:millisecond) - started_at)
    end
  end

  defp finish_search_timing(socket) do
    socket
    |> update_search_elapsed()
    |> assign(:search_started_at, nil)
  end

  # The filtered query for the current mode, without select, sort, limit or
  # load — build_paginated_query/4 adds those, so a chunk and a page get the
  # same columns. The select is deliberately not applied here: a text filter
  # in simple mode needs the header and body columns loaded to match on, and
  # the target decides that from the filters (`select_fields/1`).
  defp build_search_query(assigns, date_range) do
    target = assigns.target

    # Every search honours the tenant's masking from here on (see
    # QueryBuilder.gate_masked_search/2); the timeline gates its copies of the
    # same filters in apply_timeline_search_mode/5.
    # A viewer who may look at the recorded values matches them as stored
    # (`search_scope`, MaskingReveal).
    base_query = QueryBuilder.gate_masked_search(target.resource(), search_scope(assigns))

    case assigns.search_mode do
      "advanced" ->
        build_advanced_query(base_query, target, assigns.query_structure, date_range)

      "simple" ->
        query =
          base_query
          |> target.build_simple_query(assigns.filters, date_range)
          |> apply_date_filter(date_range)

        {query, nil}
    end
  end

  # `base_query` is the target's resource through QueryBuilder.gate_masked_search/2.
  defp build_advanced_query(base_query, target, query_structure, date_range) do
    Logger.debug("[Search] Building advanced query from structure: #{inspect(query_structure)}")

    case QueryBuilder.build_query(base_query, query_structure, target.catalogue()) do
      {:ok, query} ->
        Logger.debug("[Search] Advanced query built successfully")
        {apply_date_range_to_query(query, date_range), nil}

      {:error, error} ->
        Logger.error("[Search] Advanced query build failed: #{inspect(error)}")
        {Ash.Query.new(target.resource()), error}
    end
  end

  defp apply_date_range_to_query(query, {from, to}) when not is_nil(from) and not is_nil(to) do
    to_rounded = round_up_to_end_of_minute(to)
    Logger.info("[Search] Date range: from=#{inspect(from)} to_rounded=#{inspect(to_rounded)}")

    import Ash.Query
    from_id = UUIDv7.from_datetime(from)
    to_id = UUIDv7.upper_bound(to_rounded)
    filter(query, id >= ^from_id and id <= ^to_id)
  end

  defp apply_date_range_to_query(query, _), do: query

  defp get_tenant_id(%{current_tenant: tenant}) when not is_nil(tenant), do: tenant.id
  defp get_tenant_id(_), do: nil

  # What the text filters match under: `:unmasked` for a viewer who may see
  # the recorded values, the tenant's masking for everyone else.
  defp search_scope(%{search_scope: :unmasked, current_tenant: tenant}) when not is_nil(tenant),
    do: :unmasked

  defp search_scope(assigns), do: get_tenant_id(assigns)

  defp load_exchanges(query, assigns, current_user, tenant_id, per_page, offset, opts \\ []) do
    # Fetch one extra row to detect whether more pages exist (sentinel row pattern)
    paginated_query =
      query
      |> build_paginated_query(assigns, per_page + 1, offset)
      # Route through SearchRepo (separate pool, own statement_timeout)
      |> Ash.Query.set_context(%{data_layer: %{repo: search_repo()}})

    # Ash's task timeout should exceed SearchRepo's query timeout, which itself
    # exceeds its statement_timeout, so PostgreSQL cancels the query gracefully
    # before either client gives up. The Ecto query takes the repo's default
    # :timeout (SearchRepo.init/2); AshPostgres passes none of its own.
    timeout = Keyword.get_lazy(opts, :timeout, &ash_read_timeout_ms/0)

    case Ash.read(paginated_query, actor: current_user, tenant: tenant_id, timeout: timeout) do
      {:ok, results} ->
        {assigns.target.prepare_rows(results, tenant_id), nil}

      {:error, error} ->
        Logger.error("[Search] Failed to load requests: #{inspect(error)}")
        {[], error}
    end
  end

  # `assigns` is the socket's assigns or the chunk task's snapshot of them;
  # both carry the target and the filters.
  defp build_paginated_query(query, assigns, per_page, offset) do
    {sort_field, sort_direction} = effective_sort(assigns)
    target = assigns.target

    Logger.debug("[Search] Applying sort: field=#{sort_field}, direction=#{sort_direction}")

    query
    |> Ash.Query.select(target.select_fields(assigns[:filters] || %{}))
    |> Ash.Query.sort([{sort_expression(sort_field), sort_direction}, {:id, :desc}])
    |> Ash.Query.limit(per_page)
    |> Ash.Query.offset(offset)
    |> Ash.Query.load(target.row_loads())
  end

  # A URL sorts by what its column shows, the URL without its query string:
  # ordered on the whole, a row's place among the reader's own calls to the
  # same path would tell its masked query values.
  defp sort_expression(field) when field in @url_sort_fields,
    do: Ash.Sort.expr_sort(fragment("split_part(?, ?, 1)", ^Ash.Expr.ref(field), "?"), :string)

  defp sort_expression(field), do: field

  defp log_search_results(rows, current_page, assigns) do
    target = assigns.target

    first_results =
      rows
      |> Enum.take(3)
      |> Enum.map(fn row -> target.log_summary(row) end)

    Logger.debug(
      "[Search] Loaded #{length(rows)} rows for page #{current_page}, sort: #{assigns.sort_field}/#{assigns.sort_direction}, first 3: #{inspect(first_results)}"
    )
  end

  defp apply_search_results(socket, exchanges, per_page, current_page) do
    has_more = length(exchanges) > per_page
    display_exchanges = Enum.take(exchanges, per_page)

    # When no date range is set, total_count stays nil (the timeline never loads).
    # We leave it nil rather than inferring from the page sample: the sample is capped
    # at per_page (20) which is always below the sort threshold, so inferring would
    # unlock non-PK sorts even when the full table has millions of rows. Leaving nil also
    # avoids showing "Showing 5 of 5 results" with all sort columns locked, which is
    # confusing — "Showing 5 results" (no total) is less misleading.
    socket
    |> deliver_results(display_exchanges)
    |> assign(:has_more_pages, has_more)
    |> assign(:current_page, current_page)
    |> assign(:per_page, per_page)
  end

  defp handle_search_errors(socket, query_error, read_error) do
    cond do
      query_error ->
        Logger.error("[Search] Query build failed, notifying user: #{inspect(query_error)}")

        socket
        |> assign(:error_message, "Search query is invalid")
        |> clear_timeline_data()
        |> notify_error("Search query is invalid")

      read_error && timeout_error?(read_error) ->
        Logger.error("[Search] Query timed out: #{inspect(read_error)}")

        msg = "Query timed out. Try a shorter time range or more specific filters."

        socket
        |> assign(:error_message, msg)
        |> clear_timeline_data()
        |> notify_error(msg)

      read_error ->
        Logger.error("[Search] Read query failed: #{inspect(read_error)}")

        socket
        |> assign(:error_message, "Failed to load results. Please try again.")
        |> clear_timeline_data()
        |> notify_error("Failed to load results. Please try again.")

      true ->
        socket
        |> assign(:error_message, nil)
    end
  end

  defp timeout_error?(%Ash.Error.Invalid{errors: errors}) do
    Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1))
  end

  defp timeout_error?(%Ash.Error.Unknown{errors: errors}) do
    Enum.any?(errors, fn
      # Match Postgrex.Error with SQLSTATE 57014 (query_canceled) — locale-independent
      %Ash.Error.Unknown.UnknownError{
        error: %Postgrex.Error{postgres: %{code: :query_canceled}}
      } ->
        true

      # Fallback: match wrapped string errors for DBConnection timeouts
      %Ash.Error.Unknown.UnknownError{error: msg} when is_binary(msg) ->
        String.contains?(msg, "due to a timeout")

      _ ->
        false
    end)
  end

  defp timeout_error?(_), do: false

  defp maybe_load_timeline_data(socket, true, _tenant_id, _date_range), do: socket

  defp maybe_load_timeline_data(socket, false, tenant_id, date_range)
       when not is_nil(tenant_id) and date_range != {nil, nil} do
    if socket.assigns.timeline_collapsed do
      clear_timeline_data(socket)
    else
      # Results first, stats second: the chart initialises now but its queries
      # wait until the search has delivered a page (start_pending_timeline/1).
      load_timeline_data(socket, tenant_id, date_range, socket.assigns.timeline_graph,
        deferred: true
      )
    end
  end

  defp maybe_load_timeline_data(socket, false, _tenant_id, _date_range) do
    clear_timeline_data(socket)
  end

  # Cancel in-flight timeline when we already know the answer (e.g. main query returned 0 rows).
  # Unlike clear_timeline_data, this sets total_count to 0 (known) rather than nil (unknown).
  defp cancel_timeline(socket) do
    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

    socket
    |> assign(:timeline_load_ref, make_ref())
    |> assign(:timeline_loading, false)
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_task_pid, nil)
    |> assign(:timeline_timeout_ref, nil)
    |> assign(:timeline_pending_request, nil)
    |> assign(:timeline_started_at, nil)
    |> assign(:timeline_elapsed_ms, nil)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:timeline_outside, 0)
    |> assign(:total_count, 0)
  end

  defp clear_timeline_data(socket) do
    # Terminate the in-flight task (if any) so it releases its DB connection immediately.
    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    # Cancel the watchdog timer so it doesn't deliver a stale message.
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

    # No count belongs to the page any more, so the timeline has nothing to
    # say about the sort threshold. The restriction then rests on what the
    # scan and the range lookup established: on unless one of them proved the
    # set small. This runs on error and timeout paths long after a search
    # settled, and must not re-lock a result the scan holds in full. At the
    # start of a new search the scan state read here is still the previous
    # search's; start_chunked_search/5 resets it and derives again.
    socket
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_loading, false)
    |> assign(:timeline_task_pid, nil)
    |> assign(:timeline_timeout_ref, nil)
    |> assign(:timeline_pending_request, nil)
    |> assign(:timeline_started_at, nil)
    |> assign(:timeline_elapsed_ms, nil)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:timeline_outside, 0)
    |> assign(:timeline_buckets, %{})
    |> assign(:timeline_init, nil)
    |> assign(:count_within_sort_threshold, nil)
    |> refresh_sort_restriction()
    |> assign(:total_count, nil)
  end

  # Keep what the chart was sent, per graph, so a graph switch or a type
  # switch can redraw it without the per-bucket queries. `first?` is the
  # search's first batch for the graph and starts the entry over.
  defp hold_timeline_buckets(socket, graph, formatted, first?, complete?) do
    update(socket, :timeline_buckets, fn held ->
      entry =
        if first?,
          do: %{buckets: [], complete: false, init: socket.assigns.timeline_init},
          else: Map.get(held, graph, %{buckets: [], complete: false, init: nil})

      Map.put(held, graph, %{entry | buckets: entry.buckets ++ formatted, complete: complete?})
    end)
  end

  # Calculate date range from filters
  defp calculate_date_range(filters, timezone) do
    case filters["time_range"] do
      "custom" ->
        from_date = parse_datetime(filters["date_from"], timezone)
        to_date = parse_datetime(filters["date_to"], timezone)
        {from_date, to_date}

      "" ->
        # No date filter
        {nil, nil}

      nil ->
        # No date filter
        {nil, nil}

      time_range ->
        case Periods.anchor(time_range, filters["time_at"], timezone) do
          nil -> relative_date_range(time_range, timezone)
          anchor -> anchored_date_range(time_range, anchor, timezone)
        end
    end
  end

  # An earlier window the range's ‹ › stepped to. Its end is the next one's
  # start, so it stops a microsecond short: `apply_date_filter/2` rounds an
  # end on the minute up to the minute's end, which would take in the first
  # minute of the next day.
  defp anchored_date_range(time_range, anchor, timezone) do
    {from, to} = Periods.bounds(Periods.range_value(time_range), anchor, timezone, nil)
    {from, DateTime.add(to, -1, :microsecond)}
  end

  # Falls back to no date filter for an unrecognised value (e.g. a stale
  # bookmark from a removed "All Time" option). `UUIDv7.now/0`, not
  # `DateTime.utc_now/0`: the range becomes id bounds, and the ids are minted
  # from Erlang system time.
  defp relative_date_range(time_range, timezone) do
    now = UUIDv7.now()

    case calculate_relative_time(now, time_range, timezone) do
      nil ->
        Logger.warning(
          "[Search] Unrecognised time_range #{inspect(time_range)}, falling back to no date filter"
        )

        {nil, nil}

      from_date ->
        {from_date, now}
    end
  end

  # Parse datetime string from HTML datetime-local input
  # Supports both formats: "YYYY-MM-DDTHH:MM" and "YYYY-MM-DDTHH:MM:SS"
  defp parse_datetime("", _timezone), do: nil
  defp parse_datetime(nil, _timezone), do: nil

  defp parse_datetime(datetime_str, timezone) do
    # Try parsing with seconds first, then without
    naive_result =
      case NaiveDateTime.from_iso8601(datetime_str) do
        {:ok, _} = result -> result
        _ -> NaiveDateTime.from_iso8601(datetime_str <> ":00")
      end

    case naive_result do
      {:ok, naive_dt} ->
        # Convert from local timezone to UTC
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Calculate relative time from now
  # time_range is in minutes as an integer string
  # Today, This week and This month start at the viewer's midnight, Monday
  # and the first.
  defp calculate_relative_time(now, period, timezone) when period in ["today", "week", "month"],
    do: Periods.range_from(String.to_existing_atom(period), timezone, now)

  defp calculate_relative_time(now, time_range, _timezone) when is_binary(time_range) do
    case Integer.parse(time_range) do
      {minutes, ""} when minutes > 0 ->
        DateTime.add(now, -min(minutes, Periods.max_minutes()) * 60, :second)

      _ ->
        nil
    end
  end

  defp calculate_relative_time(_now, _time_range, _timezone), do: nil

  # Apply date filter to query
  defp apply_date_filter(query, {nil, nil}), do: query

  defp apply_date_filter(query, {from_date, to_date}) do
    import Ash.Query

    query
    |> then(fn q ->
      if from_date do
        from_id = UUIDv7.from_datetime(from_date)
        filter(q, id >= ^from_id)
      else
        q
      end
    end)
    |> then(fn q ->
      if to_date do
        to_date = round_up_to_end_of_minute(to_date)
        to_id = UUIDv7.upper_bound(to_date)
        filter(q, id <= ^to_id)
      else
        q
      end
    end)
  end

  # A filter is active when it differs from the target's empty value for it;
  # the time range and page size are controls, not filters.
  defp count_active_filters(filters, target) do
    defaults = target.default_filters()

    Enum.count(filters, fn
      {key, _value} when key in @non_filter_keys -> false
      {_key, nil} -> false
      {key, value} -> value != Map.get(defaults, key, "")
    end)
  end

  # List-valued filters arrive as "" from the hidden input when nothing is
  # ticked; normalise every list key the target declares to a list.
  defp normalize_list_filters(filters, target) do
    Enum.reduce(target.list_filter_keys(), filters, fn key, acc ->
      case acc[key] do
        list when is_list(list) -> acc
        _ -> Map.put(acc, key, [])
      end
    end)
  end

  # `{socket, changed?}`. A changed permission changes what a search
  # matches, which is what the caches' snapshots were taken under, so they
  # are dropped; the rows themselves are masked for every viewer.
  defp refresh_masking_permission(socket) do
    case MaskingReveal.refresh(socket, "SearchLive") do
      {:unchanged, socket} ->
        {socket, false}

      {:changed, refreshed} ->
        ResultCache.drop(refreshed.assigns.result_cache_key)
        {assign(refreshed, :type_cache, %{}), true}
    end
  end

  # Inserts an expanded table row again, for a value that could not be
  # masked again in place or a viewer who lost the permission. A tree leaf
  # is drawn from the assigns and follows `:peeked` by itself.
  defp redraw_peeked_row(socket, row_id) do
    if MapSet.member?(socket.assigns.expanded_rows, row_id) do
      maybe_fetch_row_details(socket, row_id)
    else
      socket
    end
  end

  # The viewer lost the permission between two peeks. `refused` has nothing
  # peeked any more; the table rows that were showing a value (`before`
  # knows which) are inserted again.
  defp redraw_after_refusal(refused, _before, false), do: refused

  defp redraw_after_refusal(refused, before, true) do
    before.assigns.peeked
    |> Map.keys()
    |> Enum.flat_map(fn ref ->
      case MaskedValue.parse_peek_ref(ref) do
        {:ok, %{row_id: row_id}} -> [row_id]
        :error -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.reduce(refused, &redraw_peeked_row(&2, &1))
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, row_id) do
    case fetch_detailed_row(socket, row_id) do
      {:ok, detailed_row} ->
        # Update the stream item with the detailed data
        stream_insert(socket, :search_results, detailed_row, limit: page_size(socket))

      {:error, error} ->
        Logger.warning("[Search] Failed to fetch row details for #{row_id}: #{inspect(error)}")

        socket
    end
  end

  # Fetches the full record (bodies/headers/session loaded) for expanded
  # display. Shared by the table row expansion and the tree leaf expansion.
  defp fetch_detailed_row(socket, row_id) do
    socket.assigns.target.load_row_details(
      row_id,
      socket.assigns[:current_user],
      socket.assigns[:current_tenant_id]
    )
  end

  # The list-shaped record, for re-inserting a collapsed row.
  defp fetch_row(socket, row_id) do
    socket.assigns.target.load_row(
      row_id,
      socket.assigns[:current_user],
      socket.assigns[:current_tenant_id]
    )
  end

  # Tree leaf expansion: fetch the full record on first expand (list rows lack
  # bodies/headers) and cache it in the tree_exchange_details assign.
  # A record whose Changes panel was built before its pipeline executions
  # were written (`ExchangePipelineChanges.provisional?/1`) is fetched again.
  defp maybe_fetch_tree_exchange_details(socket, exchange_id) do
    cached = Map.get(socket.assigns.tree_exchange_details, exchange_id)

    if cached != nil and not ExchangePipelineChanges.provisional?(cached) do
      socket
    else
      case fetch_detailed_row(socket, exchange_id) do
        {:ok, detailed_exchange} ->
          assign(
            socket,
            :tree_exchange_details,
            Map.put(socket.assigns.tree_exchange_details, exchange_id, detailed_exchange)
          )

        {:error, error} ->
          Logger.error(
            "[Search] Failed to fetch tree exchange details for #{exchange_id}: #{inspect(error)}"
          )

          notify_error(socket, "Failed to load exchange details")
      end
    end
  end

  # The URL params that map to user-facing filter inputs come from the target
  # (`filter_keys/0` and `list_filter_keys/0`). They seed the filter form AND
  # decide whether a URL is a deep link that auto-runs the search, so the two
  # cannot drift.
  defp deep_link_keys(target),
    do: ["advanced_query" | target.list_filter_keys() ++ target.filter_keys()]

  defp deep_link_without_time_range?(params, target) do
    case params[target.id_param_alias()] do
      alias_value when is_binary(alias_value) and alias_value != "" ->
        params["time_range"] in [nil, ""]

      _ ->
        false
    end
  end

  # Every producer of an `?exchange_id=` link (pipeline executions, test
  # executions, the Observatory, the monitor's scan-cap notice) means the HTTP
  # page, so the bare alias selects that type even on a URL that still carries
  # another `search_type` from a previous visit.
  defp force_type_for_id_alias(params) do
    http = Targets.default()

    case params[http.id_param_alias()] do
      alias_value when is_binary(alias_value) and alias_value != "" ->
        put_or_drop_param(params, "search_type", search_type_param(http))

      _ ->
        params
    end
  end

  defp normalize_id_alias_param(params, target, timezone) do
    alias_key = target.id_param_alias()

    case params[alias_key] do
      alias_value when is_binary(alias_value) and alias_value != "" ->
        # Consume the alias: once folded into `id` it must not survive in
        # url_params, or every later URL rewrite (Clear, emptying the field)
        # would carry it along and this clause would silently re-apply the filter.
        params =
          params
          |> Map.delete(alias_key)
          |> Map.update("id", alias_value, fn
            "" -> alias_value
            id -> id
          end)

        # Deep links carry no time filter, and the session's relative time
        # range (e.g. "Last 1 hour") would hide older rows. Traffic ids are
        # UUIDv7, so derive a Custom Range (±1 hour) around the row's own
        # timestamp; if the id doesn't carry a v7 timestamp, drop the date
        # filter entirely so the row is still found.
        if params["time_range"] in [nil, ""] do
          case uuid_v7_timestamp(alias_value) do
            {:ok, ts} ->
              params
              |> Map.put("time_range", "custom")
              |> Map.put(
                "date_from",
                FilterHelpers.format_datetime_local(DateTime.add(ts, -3600), timezone)
              )
              |> Map.put(
                "date_to",
                FilterHelpers.format_datetime_local(DateTime.add(ts, 3600), timezone)
              )

            :error ->
              Map.put(params, "time_range", "")
          end
        else
          params
        end

      _ ->
        params
    end
  end

  # `search_type` is written only when it is not the default, so default
  # views keep the short URL they always had.
  defp search_type_param(target) do
    if target == Targets.default(), do: nil, else: target.id()
  end

  # Runs on every handle_params pass, before the filters are read. When the
  # URL names a different type than the one on screen, everything that
  # described the outgoing type's results goes: its filters, condition tree,
  # sort, expansion, tree grouping, accumulated chunk results, stream and
  # timeline. The time range, tenant, mode and panel state stay. No search
  # runs — the new type waits for Search, as a fresh mount does — unless the
  # URL itself carries that type's filters (a deep link), which the normal
  # deep-link path picks up afterwards.
  defp maybe_switch_target(socket, params) do
    target = Targets.resolve(params["search_type"])

    if target == socket.assigns.target do
      socket
    else
      Logger.info("[Search] Switching type #{socket.assigns.search_type} -> #{target.id()}")

      terminate_search_tasks(socket)
      cancel_search_timers(socket)

      socket = stash_type_results(socket)

      old_target = socket.assigns.target
      kept_range = Map.take(socket.assigns.filters, @time_range_keys)

      url_params =
        socket.assigns.url_params
        |> Map.drop(old_target.filter_keys())
        |> Map.drop(old_target.list_filter_keys())
        |> Map.drop(@type_scoped_keys)
        |> put_or_drop_param("search_type", search_type_param(target))

      socket =
        socket
        |> assign(:target, target)
        |> assign(:search_type, target.id())
        |> assign(:url_params, url_params)
        # Layouts are per type: the new type's list, and its default.
        |> TableLayouts.load()

      case Map.pop(current_snapshots(socket.assigns.type_cache, socket), target.id()) do
        {nil, cache} ->
          socket
          |> assign(:type_cache, cache)
          |> reset_for_new_type(target, params, kept_range)

        {snapshot, cache} ->
          socket
          |> assign(:type_cache, cache)
          |> restore_type_results(snapshot, kept_range)
      end
    end
  end

  # The empty page a type starts from when nothing is cached for it.
  defp reset_for_new_type(socket, target, params, kept_range) do
    filters = Map.merge(target.default_filters(), kept_range)

    socket
    |> assign(:filters, filters)
    |> assign(:filter_errors, %{})
    |> assign(:active_filter_count, 0)
    |> assign(:deep_link_time_range, nil)
    |> assign(:query_structure, initialize_query_structure(params, target))
    |> assign(:current_saved_search, nil)
    |> assign(:query_modified, false)
    |> assign(:timeline_graph, target.default_timeline_graph())
    |> assign(:error_message, nil)
    |> assign(:search_loading, false)
    |> assign(:search_ref, nil)
    |> assign(:search_task_pid, nil)
    |> assign(:search_timeout_ref, nil)
    |> reset_search_timing()
    |> reset_chunked_search_state()
    |> assign(:current_page, 1)
    |> assign(:displayed_count, 0)
    |> assign(:has_more_pages, false)
    |> assign(:page_row_ids, MapSet.new())
    |> reset_view_state()
    |> assign_tree_state(params)
    |> stream(:search_results, [], reset: true)
    |> clear_timeline_data()
    |> reinit_timeline_chart(filters)
  end

  # -- Per-type results cache --
  #
  # What a type switch throws away is a search the user may well come back to,
  # and the scan that produced it can have taken a while. So the outgoing
  # type's settled results are kept in `type_cache`, keyed by type id, and a
  # switch back restores them: the rows, the scan cursor (paging resumes it),
  # the count, the sort and grouping, and the chart, replayed from the buckets
  # it was drawn from. Nothing is queried on the way back. The cache lives in
  # this process only; leaving the page drops it.

  # Take a snapshot of the type on screen, if its search has settled. An
  # in-flight scan is killed by the switch, as before, and a page without a
  # scan has nothing worth keeping. A whole-set sort replaced the accumulation
  # with one sorted query, so its page cannot be re-cut from the rows held.
  defp stash_type_results(socket) do
    case type_snapshot(socket.assigns) do
      nil ->
        socket

      snapshot ->
        ResultCache.put(socket.assigns.result_cache_key, socket.assigns.search_type, snapshot)

        socket
        |> update(:type_cache, &Map.put(&1, socket.assigns.search_type, snapshot))
        |> evict_type_cache()
    end
  end

  # The snapshot of the type on screen, or nil while its search is not
  # settled. The same shape goes into `type_cache` and into `ResultCache`.
  defp type_snapshot(assigns) do
    settled? =
      assigns.current_tenant_id != nil and assigns.chunked_search_active and
        not assigns.search_loading and not assigns.whole_set_sort_active

    if settled? do
      %{
        assigns: Map.take(assigns, @type_snapshot_keys),
        url_params: assigns.url_params,
        rows: length(assigns.accumulated_results),
        cached_at: System.monotonic_time(),
        masking: masking_fingerprint(assigns)
      }
    end
  end

  # The rows in a snapshot were masked for display when they were loaded
  # (WebSocketMessageLoader.prepare_row/2, DataMasker), and which rows a
  # search matched depends on allow_filter_on_masked_data. So a snapshot is
  # only restored while the tenant's masking is what it was when the
  # snapshot was taken; after a change the type searches afresh. Settings
  # reads are served from SettingsCache.
  #
  # The viewer is part of it: whether they may look at the recorded values
  # decides what a search matched, so a snapshot taken by an admin is not
  # restored after they lost the role. What they peeked at is not: the rows
  # of a snapshot are masked, whatever was shown beside them.
  defp masking_fingerprint(%{current_tenant_id: tenant_id} = assigns) do
    :erlang.phash2({
      Settings.get_mask_headers(tenant_id),
      Settings.get_mask_query_params(tenant_id),
      Settings.get_mask_body_patterns(tenant_id),
      Settings.get_effective_allow_filter_on_masked_data(tenant_id),
      MaskingReveal.fingerprint(assigns)
    })
  end

  # The snapshots still valid under the tenant's current masking.
  defp current_snapshots(snapshots, _socket) when map_size(snapshots) == 0, do: snapshots

  # The others are dropped from `ResultCache` as well as skipped: their rows
  # were matched under settings, or a permission, this page no longer has.
  defp current_snapshots(snapshots, socket) do
    fingerprint = masking_fingerprint(socket.assigns)

    {current, stale} =
      Map.split_with(snapshots, fn {_type, snapshot} -> snapshot[:masking] == fingerprint end)

    Enum.each(stale, fn {type, _snapshot} ->
      ResultCache.delete(socket.assigns.result_cache_key, type)
    end)

    current
  end

  # -- Cross-process results cache (`ResultCache`) --
  #
  # The in-process cache above dies with this LiveView, and every navigation
  # link mounts a new one. So a settled search is also written to the ETS
  # table `ResultCache` keeps per user, tenant and browser tab, when the scan
  # pauses or finishes and again when the stats land with the count; a graph
  # loaded later writes only its buckets. The first `handle_params/3` pass of
  # the next mount reads them back: the types not on screen go into
  # `type_cache`, and the one the page opens on is restored in place.

  defp persist_settled_results(socket) do
    case type_snapshot(socket.assigns) do
      nil ->
        socket

      snapshot ->
        ResultCache.put(socket.assigns.result_cache_key, socket.assigns.search_type, snapshot)
        socket
    end
  end

  defp persist_chart(socket, false), do: socket

  defp persist_chart(socket, true) do
    ResultCache.put_chart(
      socket.assigns.result_cache_key,
      socket.assigns.search_type,
      socket.assigns.timeline_buckets
    )

    socket
  end

  # Which type the page opens on, and with what. A bare URL (no type, no
  # deep-link filters, no expansion) reopens the type that was on screen
  # last, on that type's own URL. A URL that names a type or carries filters
  # is honoured: its type is restored only when the snapshot was searched
  # with what the URL says, otherwise the deep link runs as it always did and
  # the stale snapshot is left to be overwritten. Either way the other types'
  # snapshots go into `type_cache` for the strip.
  defp restore_from_result_cache(socket, params) do
    fetched = ResultCache.fetch(socket.assigns.result_cache_key)

    case %{fetched | snapshots: current_snapshots(fetched.snapshots, socket)} do
      %{snapshots: snapshots} when map_size(snapshots) == 0 ->
        {socket, params}

      %{snapshots: snapshots, last_type: last_type} ->
        url_target = Targets.resolve(params["search_type"])

        bare? =
          is_nil(params["search_type"]) and not deep_link_params?(params, url_target) and
            not expansion_params?(params)

        chosen =
          if bare? and is_binary(last_type) and Map.has_key?(snapshots, last_type),
            do: last_type,
            else: url_target.id()

        {snapshot, others} = Map.pop(snapshots, chosen)
        socket = assign(socket, :type_cache, others)
        restore_chosen_type(socket, params, chosen, snapshot, bare?)
    end
  end

  defp restore_chosen_type(socket, params, _chosen, nil, _bare?), do: {socket, params}

  defp restore_chosen_type(socket, params, chosen, snapshot, bare?) do
    {:ok, target} = Targets.fetch(chosen)

    cond do
      bare? ->
        restore_on_own_url(socket, target, snapshot)

      snapshot_matches_url?(snapshot, params, target) or
          rows_under_edits?(socket, snapshot, params) ->
        filters = load_filters_from_params(params, target.default_filters(), target)

        # The filters the rows were found with stay until a sort over the whole
        # set has made its query of them; the URL's, which may have been edited
        # since, are put over them after.
        socket =
          socket
          |> switch_target_in_place(target)
          |> then(&restore_type_results(&1, put_url_view(snapshot, params, &1), %{}))
          |> maybe_run_whole_set_sort()
          |> assign(:filters, filters)
          |> assign(:filter_errors, validate_search_filters(filters, target))
          |> assign(:skip_search, true)

        {socket, params}

      true ->
        Logger.info("[Search] Cached #{chosen} does not match the URL, running it")
        {socket, params}
    end
  end

  # A Workbench tab keeps its rows while its filters are edited and not yet
  # searched, as they stay on screen meanwhile. Not when another search began
  # after them: they are not what that one was showing.
  defp rows_under_edits?(%{assigns: %{in_tab?: in_tab?}}, snapshot, params),
    do: in_tab? and params["run"] != "true" and not Map.get(snapshot, :superseded?, false)

  # The snapshot as the URL shows it. It was taken as the search settled, and
  # what was opened, sorted or grouped since is in the URL alone. All of it has
  # to be there when the rows are delivered: a row opened later in this pass
  # (`sync_table_expansion/2`) would be inserted after the reset, at the bottom
  # of the table, and a sort set later orders nothing.
  defp put_url_view(snapshot, params, socket) do
    target = socket.assigns.target
    {sort_field, sort_direction} = parse_sort_params(params, target)
    tree_sort = parse_tree_sort(params["search_tree_sort"], target)
    default_keys = default_tree_group_keys(target, tenant_search_organize_by(socket))
    held = snapshot.assigns

    same_page? =
      {sort_field, sort_direction} == {held.sort_field, held.sort_direction} and
        parse_view_mode(params["search_view"]) ==
          parse_view_mode(snapshot.url_params["search_view"])

    view = %{
      expanded_rows: parse_id_set(params[@expanded_rows_param]),
      sort_field: sort_field,
      sort_direction: sort_direction,
      current_page: if(same_page?, do: held.current_page, else: 1),
      tree_group_keys: parse_tree_group_keys(params["search_group_by"], target, default_keys),
      tree_sort: tree_sort,
      tree_sort_dir: parse_tree_sort_dir(params["search_tree_dir"], tree_sort)
    }

    %{snapshot | assigns: Map.merge(held, view)}
  end

  # Restore `snapshot` and rewrite the URL to the one it was searched on. The
  # rest of this pass reads the rewritten params, and the replace patch that
  # follows finds nothing to do.
  defp restore_on_own_url(socket, target, snapshot) do
    params =
      snapshot.url_params
      |> Map.merge(Map.take(socket.assigns.url_params, ["tenant_id"]))
      |> put_or_drop_param("search_type", search_type_param(target))
      |> Map.reject(fn {_key, value} -> value in [nil, ""] end)

    uri = build_uri_with_all_params("/search", params, snapshot.assigns.filters)
    kept_range = Map.take(snapshot.assigns.filters, @time_range_keys)

    socket =
      socket
      |> switch_target_in_place(target)
      |> restore_type_results(snapshot, kept_range)
      |> assign(:skip_search, true)
      |> assign(:current_uri, uri)
      |> patch_url(to: uri, replace: true)

    {socket, Map.merge(params, snapshot.assigns.filters)}
  end

  # Point the page at `target` without the reset a switch does; the restore
  # that follows fills everything the reset would have emptied.
  defp switch_target_in_place(socket, target) do
    if target == socket.assigns.target do
      socket
    else
      Logger.info("[Search] Reopening on #{target.id()} from the result cache")

      socket
      |> assign(:target, target)
      |> assign(:search_type, target.id())
    end
  end

  # The snapshot was searched with what the URL says: the same filters (time
  # range included), the same mode and, in advanced mode, the same tree.
  defp snapshot_matches_url?(snapshot, params, target) do
    filters = load_filters_from_params(params, target.default_filters(), target)
    mode = Map.get(params, "search_tab", "simple")

    filters == snapshot.assigns.filters and mode == snapshot.assigns.search_mode and
      (mode != "advanced" or
         parse_advanced_query(params, snapshot.assigns.query_structure, target) ==
           snapshot.assigns.query_structure)
  end

  # Oldest snapshots go until the rows held fit the cap.
  defp evict_type_cache(socket) do
    cache = socket.assigns.type_cache
    total = cache |> Map.values() |> Enum.map(& &1.rows) |> Enum.sum()
    max_rows = type_cache_max_rows()

    if total > max_rows and map_size(cache) > 1 do
      {oldest, _} = Enum.min_by(cache, fn {_id, snapshot} -> snapshot.cached_at end)
      Logger.info("[Search] Type cache over #{max_rows} rows, dropping #{oldest}")

      socket
      |> update(:type_cache, &Map.delete(&1, oldest))
      |> evict_type_cache()
    else
      socket
    end
  end

  # The URL a cached type comes back on: its own params and filters, with the
  # kept keys taken from the outgoing type — except the mode, which the
  # snapshot's results were searched in.
  defp restore_url_params(socket, snapshot) do
    current = socket.assigns.url_params
    kept = Map.take(current, @switch_kept_keys -- ["search_tab"])
    kept_range = Map.take(socket.assigns.filters, @time_range_keys)

    params =
      current
      |> Map.take(@switch_kept_keys)
      |> Map.merge(snapshot.url_params)
      |> Map.merge(kept)

    {params, Map.merge(snapshot.assigns.filters, kept_range)}
  end

  # Put a snapshot back on screen. The kept time range wins over the
  # snapshot's, the same way an edited range sits above results it did not
  # produce until Search is pressed. The page is cut from the accumulated rows
  # for the current view, and the chart is replayed if its stats had finished;
  # otherwise it is re-initialised empty, as a fresh type's is.
  defp restore_type_results(socket, snapshot, kept_range) do
    filters = Map.merge(snapshot.assigns.filters, kept_range)

    socket =
      socket
      # A range lookup in flight is the outgoing type's, and so is what the
      # count and the range said about the sort threshold; the snapshot
      # brings its own.
      |> cancel_range_lookup()
      |> assign(:count_within_sort_threshold, nil)
      |> assign(:range_within_sort_threshold, nil)
      |> assign(snapshot.assigns)
      |> assign(:filters, filters)
      |> assign(:error_message, nil)
      |> assign(:search_loading, false)
      |> assign(:search_ref, nil)
      |> assign(:search_task_pid, nil)
      |> assign(:search_timeout_ref, nil)
      |> assign(:whole_set_sort_active, false)
      |> assign(:timeline_loading, false)
      |> assign(:timeline_task_pid, nil)
      |> assign(:timeline_timeout_ref, nil)
      |> assign(:timeline_pending_request, nil)
      |> assign(:timeline_started_at, nil)
      |> assign(:timeline_load_ref, make_ref())
      # A count still running when the type was left never finished.
      |> update(:total_count, &if(&1 == :loading, do: nil, else: &1))

    {page, has_more} = accumulated_page(socket, socket.assigns.accumulated_results)

    socket =
      socket
      |> deliver_results(page, push_url: false)
      |> assign(:has_more_pages, has_more or not socket.assigns.scan_complete)
      # A snapshot taken while the range lookup was still in flight holds no
      # answer; ask again.
      |> maybe_start_range_lookup()

    Logger.info(
      "[Search] Restored #{socket.assigns.search_type} from cache: " <>
        "#{length(socket.assigns.accumulated_results)} rows"
    )

    ResultCache.put_last_type(socket.assigns.result_cache_key, socket.assigns.search_type)

    case replay_timeline(socket, socket.assigns.timeline_graph) do
      {:ok, socket} ->
        socket

      :miss ->
        socket
        |> assign(:timeline_has_data, false)
        |> reinit_timeline_chart(filters)
    end
  end

  # Redraw the chart from the buckets held for a graph, when that graph's
  # stats ran to the end for the current search. The hook is sent the same
  # init and one `replace` batch carrying every bucket, the shape a search
  # with a single batch produces. A graph never loaded, or one whose load was
  # cut short, is a miss and the caller queries as before.
  defp replay_timeline(socket, graph) do
    case socket.assigns.timeline_buckets do
      %{^graph => %{complete: true, buckets: buckets, init: init}}
      when not socket.assigns.timeline_collapsed and is_map(init) ->
        Logger.debug("[Timeline] Replaying #{graph} from #{length(buckets)} cached buckets")

        {:ok,
         socket
         |> assign(:timeline_has_data, buckets != [])
         |> assign(:timeline_loading, false)
         |> assign(:timeline_graph, graph)
         |> push_timeline("timeline:init", %{init | graph_type: graph})
         |> push_timeline("timeline:data", %{
           graph_type: graph,
           buckets: buckets,
           mode: "replace",
           has_more: false
         })}

      _ ->
        :miss
    end
  end

  # Expanding redraws the held buckets when the current graph's stats had run
  # to the end; otherwise it queries, as it always did.
  defp expand_timeline(socket, tenant_id, date_range) do
    case replay_timeline(socket, socket.assigns.timeline_graph) do
      {:ok, socket} -> socket
      :miss -> load_timeline_data(socket, tenant_id, date_range)
    end
  end

  # The chart hook keeps the last series it drew until the next init (its
  # container is `phx-update="ignore"`), so after a type switch it would
  # still show the other type's bars under the new type's graph labels.
  # Re-initialise it empty for the new default graph over the kept range,
  # which is what the start of a search looks like.
  defp reinit_timeline_chart(socket, filters) do
    case calculate_date_range(filters, socket.assigns.timezone) do
      {from, to} when not is_nil(from) and not is_nil(to) ->
        resolution = Timeline.calculate_resolution(from, to)

        push_timeline(socket, "timeline:init", %{
          graph_type: socket.assigns.timeline_graph,
          resolution: to_string(resolution),
          bucket_duration_seconds: Timeline.bucket_duration_seconds(resolution),
          from: DateTime.to_iso8601(from),
          to: DateTime.to_iso8601(to),
          timezone: socket.assigns.timezone,
          theme: "dark"
        })

      _ ->
        socket
    end
  end

  defp reset_chunked_search_state(socket) do
    socket
    |> assign(:chunked_search_active, false)
    |> assign(:next_chunk_upper, nil)
    |> assign(:current_chunk_size, initial_chunk_size())
    |> assign(:chunked_date_range, {nil, nil})
    |> assign(:current_chunk_index, 0)
    |> assign(:accumulated_results, [])
    |> assign(:accumulated_count, 0)
    |> assign(:rows_scanned, 0)
    |> assign(:scan_complete, false)
    |> assign(:scan_exhausted, false)
    |> assign(:whole_set_sort_active, false)
    # The range lookup belongs to the scan: gone with it, and with it what
    # the two established about the sort threshold.
    |> cancel_range_lookup()
    |> assign(:range_within_sort_threshold, nil)
    |> refresh_sort_restriction()
  end

  # The filter form's inputs are named `filters[url]`, `filters[methods][]` and
  # so on. Submitted through the LiveView they arrive unwrapped, but a native
  # browser submit — the fallback whenever the socket is down, e.g. just after
  # a server restart — issues `GET /search?filters[url]=…`, which Plug parses
  # into a nested map under "filters". Lift those to the top level so the
  # filters still apply, and so no map value reaches URI.encode_query/1 (which
  # raises Protocol.UndefinedError on one).
  defp flatten_filters_param(%{"filters" => filters} = params) when is_map(filters) do
    params
    |> Map.delete("filters")
    |> Map.merge(filters)
  end

  defp flatten_filters_param(params), do: params

  # Extract the millisecond timestamp embedded in a UUIDv7 (first 48 bits).
  defp uuid_v7_timestamp(uuid) do
    with <<t1::binary-size(8), "-", t2::binary-size(4), "-", "7", _rest::binary>> <- uuid,
         {ms, ""} <- Integer.parse(t1 <> t2, 16),
         {:ok, dt} <- DateTime.from_unix(ms, :millisecond) do
      {:ok, dt}
    else
      _ -> :error
    end
  end

  defp deep_link_params?(params, target) do
    Enum.any?(deep_link_keys(target), fn key ->
      case Map.get(params, key) do
        v when is_binary(v) and v != "" -> true
        list when is_list(list) and list != [] -> true
        _ -> false
      end
    end)
  end

  defp parse_details_collapsed(str) when is_binary(str) do
    str |> String.split(",", trim: true) |> Enum.filter(&(&1 in @details_groups))
  end

  defp parse_details_collapsed(_), do: []

  # Load filters from URL params. The scalar filter keys come from the
  # target; its list-valued keys and the non-filter view-state keys
  # (row_limit / time_range / date_from / date_to) need different handling.
  defp load_filters_from_params(params, default_filters, target) do
    base =
      Map.new(target.filter_keys(), fn key ->
        {key, get_filter(params, default_filters, key)}
      end)

    lists =
      Map.new(target.list_filter_keys(), fn key ->
        {key, parse_list_filter(params, default_filters, key)}
      end)

    base
    |> Map.merge(lists)
    |> Map.merge(%{
      "row_limit" => get_filter(params, default_filters, "row_limit", "100"),
      "time_range" => get_filter(params, default_filters, "time_range"),
      "date_from" => get_filter(params, default_filters, "date_from"),
      "date_to" => get_filter(params, default_filters, "date_to"),
      "time_at" => get_filter(params, default_filters, "time_at")
    })
  end

  defp get_filter(params, defaults, key, fallback \\ "") do
    params[key] || defaults[key] || fallback
  end

  # A list filter arrives as `key[]=a&key[]=b`, as a list, or as a comma
  # string (older links).
  defp parse_list_filter(params, default_filters, key) do
    cond do
      params[key <> "[]"] && is_list(params[key <> "[]"]) ->
        params[key <> "[]"]

      params[key] && is_list(params[key]) ->
        params[key]

      is_binary(params[key]) && params[key] != "" ->
        String.split(params[key], ",")

      true ->
        default_filters[key] || []
    end
  end

  # Build URI preserving all params from URL (including non-search params like tab)
  defp build_uri_with_all_params(path, all_params, page_filters) do
    # Start with all params from URL
    # Then override with page-specific filter values
    combined_params = Map.merge(all_params, page_filters)

    # Filter out empty values and convert to query string
    query_parts =
      combined_params
      |> Enum.filter(fn
        {_key, list} when is_list(list) -> list != []
        {_key, nested} when is_map(nested) -> map_size(nested) > 0
        {"row_limit", "100"} -> false
        {_key, ""} -> false
        {_key, nil} -> false
        {_key, _value} -> true
      end)
      |> Enum.flat_map(fn
        # Convert list values to multiple key-value pairs (e.g., methods[]=POST&methods[]=GET)
        {key, list} when is_list(list) ->
          Enum.map(list, fn value -> {key <> "[]", value} end)

        # A nested map, e.g. an un-flattened `filters[...]` submit. Re-encode it
        # in bracket form: URI.encode_query/1 raises on a map value.
        {key, nested} when is_map(nested) ->
          Enum.flat_map(nested, fn
            {sub_key, list} when is_list(list) ->
              Enum.map(list, fn value -> {"#{key}[#{sub_key}][]", value} end)

            {sub_key, value} ->
              [{"#{key}[#{sub_key}]", value}]
          end)

        # Keep regular key-value pairs as-is
        {key, value} ->
          [{key, value}]
      end)

    if query_parts != [] do
      path <> "?" <> URI.encode_query(query_parts)
    else
      path
    end
  end

  # Build search URL with mode and query structure. `overrides` win over the
  # assigns for the keys written here and are otherwise merged in as given.
  defp build_search_url(socket, overrides \\ %{}) do
    # Start with existing URL params to preserve them
    existing_params = socket.assigns[:url_params] || %{}
    search_mode = Map.get(overrides, "search_tab", socket.assigns.search_mode)

    params =
      %{
        "search_tab" => search_mode,
        "timeline_collapsed" => to_string(socket.assigns.timeline_collapsed),
        "timeline_graph" => Map.get(overrides, "timeline_graph", socket.assigns.timeline_graph),
        "search_filters_collapsed" => to_string(socket.assigns.search_filters_collapsed)
      }
      |> put_or_drop_param("search_type", search_type_param(socket.assigns.target))
      |> Map.merge(Map.drop(overrides, ["search_tab", "timeline_graph"]))

    # Add advanced query structure if in advanced mode
    params =
      if search_mode == "advanced" do
        encoded = QueryEncoder.encode(socket.assigns.query_structure)
        Map.put(params, "advanced_query", encoded)
      else
        params
      end

    # Add time_range from filters if present
    params =
      case socket.assigns.filters["time_range"] do
        nil ->
          params

        "" ->
          params

        "custom" ->
          params
          |> Map.put("time_range", "custom")
          |> maybe_put("date_from", socket.assigns.filters["date_from"])
          |> maybe_put("date_to", socket.assigns.filters["date_to"])

        time_range ->
          Map.put(params, "time_range", time_range)
      end

    # Remove advanced_query from existing params before merging
    # (it will be re-added from params if we're in advanced mode)
    existing_params = Map.delete(existing_params, "advanced_query")

    # Merge with existing params (new params take precedence)
    combined_params = Map.merge(existing_params, params)

    build_uri_with_all_params("/search", combined_params, %{})
  end

  @doc """
  After an assistant turn that wrote (`AssistantHook`): the saved searches
  are read again, so one the assistant saved shows in Load, and the search
  the turn created or changed is loaded, its conditions replacing the
  builder's: the one loaded when the turn changed it, else the latest the
  turn wrote of this page's traffic type. The results stay until Search
  runs: the assistant changes no recorded traffic.
  """
  @spec assistant_refresh(Phoenix.LiveView.Socket.t()) :: Phoenix.LiveView.Socket.t()
  def assistant_refresh(socket) do
    before = Map.new(socket.assigns.saved_searches, &{&1.id, &1.updated_at})

    saved_searches =
      load_saved_searches(socket.assigns.current_tenant_id, socket.assigns.current_user)

    socket = assign(socket, :saved_searches, saved_searches)

    # Written since the page last read them: new, or saved again.
    written =
      Enum.filter(saved_searches, fn saved ->
        saved.search_type == socket.assigns.search_type and
          Map.get(before, saved.id) != saved.updated_at
      end)

    current = socket.assigns.current_saved_search

    pick =
      Enum.find(written, &(current && &1.id == current.id)) ||
        Enum.max_by(written, & &1.updated_at, DateTime, fn -> nil end)

    cond do
      pick ->
        {:noreply, socket} = handle_info({:load_saved_search, pick}, socket)
        socket

      current && not Enum.any?(saved_searches, &(&1.id == current.id)) ->
        assign(socket, :current_saved_search, nil)

      true ->
        socket
    end
  end

  # Load saved searches for a tenant and user
  # Returns both personal searches (user's own) and shared searches (tenant-wide)
  defp load_saved_searches(nil, _current_user), do: []
  defp load_saved_searches(_tenant_id, nil), do: []

  defp load_saved_searches(tenant_id, %{id: user_id} = current_user) when is_binary(tenant_id) do
    import Ash.Query, only: [filter: 2, sort: 2]
    import Ash.Expr

    SavedSearch
    |> Ash.Query.for_read(:read, %{}, actor: current_user)
    # Get searches that are either:
    # 1. Created by this user in this tenant, OR
    # 2. Shared searches in this tenant
    |> filter(expr(tenant_id == ^tenant_id and (user_id == ^user_id or shared == true)))
    |> sort(updated_at: :desc)
    |> Ash.read!(actor: current_user, tenant: tenant_id)
  rescue
    error ->
      Logger.error("Failed to load saved searches: #{inspect(error)}")
      []
  end

  # Check if the current query structure has been modified from the saved search
  defp query_modified?(socket) do
    current_saved_search = socket.assigns[:current_saved_search]
    current_query = socket.assigns[:query_structure]

    case current_saved_search do
      nil ->
        false

      saved_search ->
        # Compare the current query structure with the saved one
        saved_search.query_structure != current_query
    end
  end

  # Helper to assign query structure and update modified status
  defp assign_query_structure(socket, query_structure) do
    socket =
      socket
      |> assign(:query_structure, query_structure)

    assign(socket, :query_modified, query_modified?(socket))
  end

  # Timeline functions

  # The range half of the URL, as a zoom-out stack entry. Blank values are
  # dropped so a range written as "" and one left out compare equal.
  defp url_time_range(params) do
    params
    |> Map.take(@time_range_keys)
    |> Map.reject(fn {_key, value} -> value in [nil, ""] end)
  end

  # A zoom and a zoom out both land here through push_patch carrying exactly
  # the range they wrote. Any other range — the Time Range select, typed dates,
  # Clear, the back button, a pasted link — means the ranges on the stack no
  # longer lead back to where the user is, so the stack goes.
  defp forget_zoom_history_on_range_change(socket, params) do
    if socket.assigns.zoom_history != [] and
         url_time_range(params) != socket.assigns.zoom_target do
      socket
      |> assign(:zoom_history, [])
      |> assign(:zoom_target, nil)
    else
      socket
    end
  end

  # Load timeline data for the current graph type (from socket assigns) —
  # the expand path. While a search is still in flight its results have not
  # landed yet, so the stats defer exactly as they do for a new search rather
  # than reintroducing the pool contention from the other side; once the page is
  # on screen (or the scan pauses) there is nothing to wait for and they run now.
  defp load_timeline_data(socket, tenant_id, {from, to}) do
    graph_type = socket.assigns.timeline_graph

    load_timeline_data(socket, tenant_id, {from, to}, graph_type,
      deferred: socket.assigns.search_loading
    )
  end

  # Load timeline data for a specific graph type.
  # opts:
  #   preserve_sort_restricted: boolean — when true, keeps what the previous count said about
  #   the sort threshold (`count_within_sort_threshold`) instead of starting unlocked. Use for
  #   graph-type switches where the result set hasn't changed and a restriction that is
  #   already active should remain active.
  #   deferred: boolean — when true, the chart is initialised and the request is parked in
  #   `timeline_pending_request` instead of being started. A new search uses this so the
  #   per-bucket COUNT queries (which carry the same ILIKE filters as the search) don't
  #   compete with the results query for the SearchRepo pool and disk; the results table
  #   fills first, then start_pending_timeline/1 runs the stats.
  defp load_timeline_data(socket, tenant_id, {from, to}, graph_type, opts) do
    OfflineGuard.needs_database!()

    # Build an Ecto query with all current filters applied
    # This ensures timeline matches the search results exactly
    base_query = build_timeline_query(socket, tenant_id, from, to)

    # Calculate resolution upfront so we can immediately initialize the chart
    resolution = Timeline.calculate_resolution(from, to)
    bucket_duration = Timeline.bucket_duration_seconds(resolution)

    # Kept with the buckets it introduces, so a replay can send it again.
    timeline_init = %{
      graph_type: graph_type,
      resolution: to_string(resolution),
      bucket_duration_seconds: bucket_duration,
      from: DateTime.to_iso8601(from),
      to: DateTime.to_iso8601(to),
      timezone: socket.assigns.timezone,
      theme: "dark"
    }

    # Start async progressive loading - don't block the search results
    # Store the request params for the async handler
    timeline_request = %{
      tenant_id: tenant_id,
      from: from,
      to: to,
      resolution: resolution,
      base_query: base_query,
      graph_type: graph_type,
      # The batch task runs outside the LiveView; it needs the target to pick
      # the loader for the graph.
      target: socket.assigns.target,
      # Not needed when base_query is provided
      filters: nil,
      # Used to detect stale loads when a new search starts or cancel is clicked
      load_ref: socket.assigns.timeline_load_ref
    }

    # Cancel the previous watchdog first — its load_ref no longer matches, but cancelling
    # avoids unnecessary process mailbox noise.
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

    # Terminate any in-flight task from a previous search before starting fresh.
    # Its result is already rejected by the load_ref rotation in maybe_load_timeline_data,
    # but terminating immediately releases the DB connection rather than waiting for the
    # per-query timeout (up to SearchRepo.query_timeout_ms/0).
    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
    end

    socket =
      socket
      |> assign(:timeline_loading, true)
      |> assign(:timeline_task_pid, nil)
      |> assign(:timeline_timeout_ref, nil)
      |> assign(:timeline_elapsed_ms, nil)

    socket =
      if Keyword.get(opts, :deferred, false) do
        # Drop any start stamp from the run just terminated above, so the parked
        # request is timed from when it actually starts rather than from a
        # previous run (start_timeline_request/2 stamps it when it fires).
        socket
        |> assign(:timeline_pending_request, timeline_request)
        |> assign(:timeline_started_at, nil)
      else
        socket
        |> assign(:timeline_pending_request, nil)
        |> start_timeline_request(timeline_request)
      end

    socket
    |> assign(:timeline_resolution, resolution)
    |> assign(:timeline_bucket_duration, bucket_duration)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:timeline_outside, 0)
    # Cache the threshold once per search so it's consistent across all batches and
    # visible in tests without config manipulation.
    |> assign(:sort_row_threshold, sort_row_threshold(socket))
    |> assign(:total_count, :loading)
    # Start unlocked for new searches — a count is on its way, and the restriction activates
    # via maybe_activate_sort_restriction only if the running count crosses the threshold.
    # Pre-locking causes unnecessary UX flicker.
    # When preserve_sort_restricted is true (graph-type switch), keep what the previous count
    # said so an already-restricted table stays restricted without a brief unlock flash.
    |> then(fn socket ->
      if Keyword.get(opts, :preserve_sort_restricted, false) do
        socket
      else
        assign(socket, :count_within_sort_threshold, true)
      end
    end)
    |> refresh_sort_restriction()
    |> assign(:timeline_init, timeline_init)
    |> push_timeline("timeline:init", timeline_init)
  end

  # Kick off the batch loop for a prepared timeline request and arm its watchdog.
  defp start_timeline_request(socket, %{load_ref: load_ref} = timeline_request) do
    send(self(), {:load_timeline_batch, timeline_request, nil, true})

    socket
    |> arm_timeline_watchdog(load_ref)
    |> assign(:timeline_started_at, System.monotonic_time(:millisecond))
  end

  # Watchdog: if a timeline task stalls (pool exhaustion, a slow query past the
  # repo's timeout), reset loading state so total_count and sort restriction don't
  # stay stuck forever. Armed when the load starts and again for each batch task,
  # so it bounds one batch rather than the whole load.
  defp arm_timeline_watchdog(socket, nil), do: socket

  defp arm_timeline_watchdog(socket, load_ref) do
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

    assign(
      socket,
      :timeline_timeout_ref,
      Process.send_after(self(), {:timeline_load_timeout, load_ref}, timeline_timeout_ms())
    )
  end

  # Start the timeline parked by a `deferred: true` load once the results table has
  # been populated. A no-op when nothing is pending or the pending request belongs to
  # a superseded search (its load_ref no longer matches).
  defp start_pending_timeline(socket) do
    case socket.assigns.timeline_pending_request do
      %{load_ref: load_ref} = request when load_ref == socket.assigns.timeline_load_ref ->
        socket
        |> assign(:timeline_pending_request, nil)
        |> start_timeline_request(request)

      _ ->
        assign(socket, :timeline_pending_request, nil)
    end
  end

  # Collapsing hides the chart, so a timeline parked by the deferred flow must be
  # dropped: without this, start_pending_timeline/1 would still fire its per-bucket
  # COUNT queries when the results land — the pool contention this flow avoids — and
  # flip the badge back to "stats running…" for a chart that is not on screen.
  # One already running is stopped for the same reason: its task is killed and
  # the load ref rotated, so the batch in flight is rejected and no further one
  # is started.
  #
  # Either way the count this search was waiting for will not arrive, so the
  # status line has no total and the sort restriction is settled without it
  # (settle_abandoned_count/1). A count that had finished is not touched.
  #
  # `timeline_elapsed_ms` is deliberately kept: a finished run's duration
  # describes the search the user is looking at, and `total_count` — which that
  # same run produced — stays on screen too, so dropping only the duration would
  # be the inconsistent choice. The stale case is a NEW search while collapsed,
  # and that goes through clear_timeline_data/1, which does reset it.
  defp collapse_timeline(socket) do
    unfinished? =
      socket.assigns.timeline_loading or socket.assigns.timeline_pending_request != nil

    socket =
      socket
      |> assign(:timeline_has_data, false)
      |> assign(:timeline_loading, false)
      |> assign(:timeline_pending_request, nil)
      |> assign(:timeline_started_at, nil)

    if unfinished? do
      if pid = socket.assigns.timeline_task_pid do
        Task.Supervisor.terminate_child(Alternera.TaskSupervisor, pid)
      end

      if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

      socket
      |> assign(:timeline_load_ref, make_ref())
      |> assign(:timeline_task_pid, nil)
      |> assign(:timeline_timeout_ref, nil)
      |> assign(:timeline_count_accumulator, 0)
      |> assign(:timeline_outside, 0)
      # A scan that reached the bottom of the range counted the matches
      # itself; otherwise the total is unknown.
      |> assign(
        :total_count,
        if(socket.assigns.chunked_search_active and socket.assigns.scan_exhausted,
          do: socket.assigns.accumulated_count
        )
      )
      |> settle_abandoned_count()
    else
      socket
    end
  end

  # Record how long the timeline took once its last batch (or an error) lands.
  defp finish_timeline_timing(socket) do
    case socket.assigns.timeline_started_at do
      nil ->
        socket

      started_at ->
        socket
        |> assign(:timeline_elapsed_ms, System.monotonic_time(:millisecond) - started_at)
        |> assign(:timeline_started_at, nil)
    end
  end

  # The timeline counts the same rows the table shows: the filtered query,
  # minus select/sort/limit, converted to Ecto for the per-bucket aggregates.
  # Advanced mode always converts the Ash tree; simple mode converts the
  # target's Ash query too unless the target keeps a hand-written Ecto
  # version (HTTP does, so its counts are byte-for-byte what they were).
  defp build_timeline_query(socket, tenant_id, from, to) do
    tenant_id_binary = convert_tenant_id_to_binary(tenant_id)

    base_query =
      build_timeline_base_query(socket.assigns.target.table(), tenant_id_binary, from, to)

    apply_timeline_search_mode(socket, base_query, tenant_id_binary, from, to)
  end

  defp convert_tenant_id_to_binary(tenant_id) do
    case Ecto.UUID.dump(tenant_id) do
      {:ok, binary} -> binary
      :error -> tenant_id
    end
  end

  # `table` is interpolated into the SQL as a source name; it comes from the
  # target and is checked against the same allow-list as the chunk boundary.
  defp build_timeline_base_query(table, tenant_id_binary, from, to) do
    import Ecto.Query

    if table not in ScanCap.allowed_tables() do
      raise ArgumentError, "[Timeline] base query on disallowed table #{inspect(table)}"
    end

    # No select clause here — timeline modules always call exclude(:select) before
    # adding their own lightweight aggregate select (COUNT, AVG, etc.).
    base =
      from(e in table,
        where: e.tenant_id == ^tenant_id_binary
      )

    if from && to do
      from_id = UUIDv7.from_datetime(from)
      to_id = UUIDv7.upper_bound(to)

      from(e in base,
        where: e.id >= type(^from_id, :binary_id),
        where: e.id <= type(^to_id, :binary_id)
      )
    else
      base
    end
  end

  defp apply_timeline_search_mode(
         %{assigns: %{search_mode: "advanced"}} = socket,
         base_query,
         tenant_id_binary,
         from,
         to
       ) do
    build_advanced_timeline_query(socket, base_query, tenant_id_binary, from, to)
  end

  defp apply_timeline_search_mode(
         %{assigns: %{search_mode: "simple"}} = socket,
         base_query,
         tenant_id_binary,
         from,
         to
       ) do
    target = socket.assigns.target
    filters = socket.assigns.filters
    scope = search_scope(socket.assigns)

    case target.simple_timeline_ecto(base_query, filters, MaskedSearch.config(scope)) do
      {:ok, ecto_query} ->
        ecto_query

      :from_ash ->
        target.resource()
        |> QueryBuilder.gate_masked_search(scope)
        |> target.build_simple_query(filters, {from, to})
        |> apply_date_range_to_ash_query(from, to)
        |> convert_ash_to_ecto_with_tenant(tenant_id_binary, base_query)
    end
  end

  defp build_advanced_timeline_query(socket, base_query, tenant_id_binary, from, to) do
    target = socket.assigns.target

    case QueryBuilder.build_query(
           QueryBuilder.gate_masked_search(target.resource(), search_scope(socket.assigns)),
           socket.assigns.query_structure,
           target.catalogue()
         ) do
      {:ok, ash_query} ->
        ash_query_with_dates = apply_date_range_to_ash_query(ash_query, from, to)
        convert_ash_to_ecto_with_tenant(ash_query_with_dates, tenant_id_binary, base_query)

      {:error, error} ->
        Logger.warning("[Timeline] Failed to build Ash query: #{inspect(error)}")
        base_query
    end
  end

  defp apply_date_range_to_ash_query(ash_query, nil, _to), do: ash_query
  defp apply_date_range_to_ash_query(ash_query, _from, nil), do: ash_query

  defp apply_date_range_to_ash_query(ash_query, from, to) do
    import Ash.Query
    from_id = UUIDv7.from_datetime(from)
    to_id = UUIDv7.upper_bound(to)
    filter(ash_query, id >= ^from_id and id <= ^to_id)
  end

  # `Ash.Query.data_layer_query/1` builds from the query's filter alone — no
  # preparations, no policies — so the tenant is added by hand. A query with a
  # join (a WebSocket URL filter reaches the session) keeps the searched table
  # as binding 0, which is what the timeline modules aggregate on.
  defp convert_ash_to_ecto_with_tenant(ash_query, tenant_id_binary, base_query) do
    import Ecto.Query

    case Ash.Query.data_layer_query(ash_query) do
      {:ok, ecto_query} ->
        from(e in ecto_query, where: e.tenant_id == ^tenant_id_binary)

      {:error, error} ->
        # Falling back to base_query (tenant + date range, no filters) means the timeline
        # count covers ALL rows in the window, not the filtered subset. This can cause
        # sort restriction to activate even when the actual filtered result set is small.
        Logger.error("[Timeline] Failed to convert Ash query to Ecto: #{inspect(error)}")
        base_query
    end
  end

  defp validate_search_filters(filters, target) do
    base_errors = target.validate_filters(filters)

    if filters["time_range"] == "custom" do
      FilterHelpers.validate_date_range_fields(
        base_errors,
        filters["date_from"],
        filters["date_to"]
      )
    else
      base_errors
    end
  end

  defp maybe_fill_custom_date_defaults(filters, timezone) do
    if filters["time_range"] == "custom" do
      date_from = filters["date_from"]
      date_to = filters["date_to"]

      # Only fill defaults when BOTH dates are empty (e.g. user just switched to custom).
      # If one date is already provided, leave both as-is so validation can show errors.
      if date_from in ["", nil] and date_to in ["", nil] do
        {filled_from, filled_to} = FilterHelpers.default_custom_date_range("", "", timezone)
        filters |> Map.put("date_from", filled_from) |> Map.put("date_to", filled_to)
      else
        filters
      end
    else
      filters
    end
  end

  # Format DateTime for datetime-local HTML input (YYYY-MM-DDTHH:MM:SS)
  # Note: HTML datetime-local input only supports minutes, but we store seconds
  # for precision when zooming on the timeline
  # Converts UTC to local timezone before formatting
  # Add key to map only if value is not nil or empty
  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # Round up datetime to end of minute (59 seconds, 999999 microseconds)
  # Only if the input had no seconds (second == 0)
  defp round_up_to_end_of_minute(%DateTime{second: 0, microsecond: {0, _}} = dt) do
    # User entered time without seconds (e.g., 13:45) - round to end of minute
    %{dt | second: 59, microsecond: {999_999, 6}}
  end

  defp round_up_to_end_of_minute(%DateTime{microsecond: {0, _}} = dt) do
    # User entered time with seconds but no microseconds (e.g., 13:45:38) - round to end of second
    %{dt | microsecond: {999_999, 6}}
  end

  defp round_up_to_end_of_minute(dt), do: dt

  # Mount helper functions

  defp build_initial_filters(params, target) do
    defaults = target.default_filters()

    Map.merge(defaults, Map.take(params, Map.keys(defaults)))
    |> Enum.map(fn {k, v} -> {k, v || defaults[k]} end)
    |> Enum.into(%{})
  end

  # Handle tenant change from URL parameter (per-tab tenant support)
  defp maybe_handle_tenant_change(socket, params) do
    new_tenant_id = Map.get(params, "tenant_id")
    current_tenant_id = socket.assigns[:current_tenant_id]

    cond do
      is_nil(new_tenant_id) or new_tenant_id == "" ->
        socket

      new_tenant_id == current_tenant_id ->
        socket

      true ->
        user = socket.assigns.current_user

        case AlterneraWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
          {:ok, tenant} ->
            Logger.info("[SearchLive] Switching tenant from #{current_tenant_id} to #{tenant.id}")

            {mask_headers, mask_query_params, recording_mode} = get_tenant_settings(tenant.id)
            saved_searches = load_saved_searches(tenant.id, user)

            socket
            |> assign(:current_tenant_id, tenant.id)
            |> assign(:current_tenant, tenant)
            |> assign(
              :current_user,
              %{user | current_tenant: tenant, current_tenant_id: tenant.id}
            )
            |> assign(:mask_headers, mask_headers)
            |> assign(:mask_query_params, mask_query_params)
            # The permission is the viewer's in this tenant, and nothing
            # peeked at carries over to another tenant's data.
            |> MaskingReveal.assign_masking(user, tenant.id)
            |> assign_write_access(user, tenant.id)
            |> assign(:recording_mode, recording_mode)
            |> assign(
              :result_cache_key,
              ResultCache.key(user, tenant.id, socket.assigns[:browser_tab_id])
            )
            |> assign(:saved_searches, saved_searches)
            |> TableLayouts.load()
            # The tenant switcher navigates to the same route, so this process
            # lives on: the other types' snapshots belong to the old tenant.
            |> assign(:type_cache, %{})
            |> stream(:search_results, [], reset: true)
            |> assign(:tree_exchanges, [])
            |> assign(:tree_nodes, [])
            |> assign(:expanded_rows, MapSet.new())
            |> assign(:page_row_ids, MapSet.new())
            |> reset_tree_expansion()
            |> reset_chunked_search_state()
            |> clear_timeline_data()

          {:error, reason} ->
            Logger.warning(
              "[SearchLive] Failed to switch tenant: #{inspect(reason)}, keeping current tenant"
            )

            socket
        end
    end
  end

  defp get_tenant_settings(tenant_id) do
    mask_headers = Settings.get_mask_headers(tenant_id)
    mask_query_params = Settings.get_mask_query_params(tenant_id)

    recording_mode =
      if tenant_id do
        Settings.get_recording_mode(tenant_id)
      else
        :record_all
      end

    {mask_headers, mask_query_params, recording_mode}
  end

  # A condition tree from the URL is only adopted when it validates against
  # the target's catalogue: an HTTP tree on a WebSocket URL (a link edited by
  # hand, or a type switch that kept it) would otherwise fail deep inside the
  # search with a toast that names no field.
  defp initialize_query_structure(params, target) do
    with encoded when is_binary(encoded) <- params["advanced_query"],
         {:ok, query} <- QueryEncoder.decode(encoded),
         {:ok, :valid} <- QueryBuilder.validate_query(query, target.catalogue()) do
      query
    else
      nil ->
        QueryHelper.default_query()

      {:error, reason} ->
        Logger.warning(
          "[Search] Ignoring advanced_query that does not fit #{target.id()}: #{inspect(reason)}"
        )

        QueryHelper.default_query()

      _ ->
        QueryHelper.default_query()
    end
  end

  defp assign_search_state(socket, filters, params, active_count) do
    socket
    |> assign(:filters, filters)
    |> assign(:filter_errors, validate_search_filters(filters, socket.assigns.target))
    |> assign(:active_filter_count, active_count)
    |> assign(:search_mode, Map.get(params, "search_tab", "simple"))
    |> assign(:search_filters_collapsed, params["search_filters_collapsed"] == "true")
    |> assign(:query_modified, false)
    |> assign(:show_save_dialog, false)
    |> assign(:show_load_dialog, false)
    |> assign(:save_form, to_form(%{"name" => "", "description" => "", "shared" => "false"}))
    |> assign(:search_shared, false)
    |> assign(:show_test_details, false)
  end

  defp assign_timeline_state(socket, params) do
    socket
    # Ranges earlier zooms left, newest first, for the Zoom out button, and
    # the range the last zoom or zoom out wrote to the URL (see
    # forget_zoom_history_on_range_change/2).
    |> assign(:zoom_history, [])
    |> assign(:zoom_target, nil)
    |> assign(:timeline_collapsed, params["timeline_collapsed"] == "true")
    |> assign(
      :timeline_graph,
      timeline_graph_for(params["timeline_graph"], socket.assigns.target)
    )
    |> assign(:timeline_loading, false)
    |> assign(:timeline_load_ref, make_ref())
    |> assign(:timeline_task_pid, nil)
    |> assign(:timeline_timeout_ref, nil)
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_resolution, nil)
    |> assign(:timeline_bucket_duration, 60)
    # A timeline prepared for a new search but not yet started — it waits for
    # the results table to be populated first (see start_pending_timeline/1).
    |> assign(:timeline_pending_request, nil)
    |> assign(:timeline_started_at, nil)
    |> assign(:timeline_elapsed_ms, nil)
    # The buckets the chart has been sent for the current search, per graph,
    # and the `timeline:init` they were drawn under — see `replay_timeline/2`.
    |> assign(:timeline_buckets, %{})
    |> assign(:timeline_init, nil)
  end

  defp assign_pagination_state(socket) do
    {sort_field, sort_direction} = socket.assigns.target.default_sort()

    socket
    |> assign(:total_count, nil)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:timeline_outside, 0)
    |> assign(:displayed_count, 0)
    |> assign(:current_page, 1)
    |> assign(:per_page, @page_size)
    |> assign(:has_more_pages, false)
    |> assign(:expanded_rows, MapSet.new())
    |> assign(:page_row_ids, MapSet.new())
    |> assign(:sort_field, sort_field)
    |> assign(:sort_direction, sort_direction)
    # Start unlocked — consistent with the "start unlocked" invariant in load_timeline_data.
    # Nothing has been searched, so nothing is known about the sort threshold
    # either way; from the first search on, refresh_sort_restriction/1 derives
    # the restriction from what the timeline's count, the scan and the range
    # lookup establish.
    |> assign(:sort_restricted, false)
    |> assign(:count_within_sort_threshold, nil)
    |> assign(:range_within_sort_threshold, nil)
    # The range lookup in flight, if any: its ref, pid and monitor, and whether
    # a sort reset is owed should it not answer "within" (start_range_lookup/1).
    |> assign(:range_lookup, nil)
    |> assign(:sort_row_threshold, sort_row_threshold(socket))
    |> assign(:search_loading, false)
    |> assign(:search_ref, nil)
    |> assign(:search_task_pid, nil)
    |> assign(:search_timeout_ref, nil)
    |> assign(:error_message, nil)
    # Wall-clock timing shown next to the result count
    |> assign(:search_started_at, nil)
    |> assign(:search_elapsed_ms, nil)
    |> assign(:searched_at, nil)
    # Chunked search state
    |> assign(:chunked_search_active, false)
    |> assign(:next_chunk_upper, nil)
    |> assign(:current_chunk_size, @initial_chunk_size)
    |> assign(:chunked_date_range, {nil, nil})
    |> assign(:current_chunk_index, 0)
    |> assign(:accumulated_results, [])
    |> assign(:accumulated_count, 0)
    |> assign(:rows_scanned, 0)
    |> assign(:scan_complete, false)
    |> assign(:scan_exhausted, false)
    |> assign(:whole_set_sort_active, false)
  end

  # -- Tree view (search_view=tree) state, data plumbing, and rendering --

  defp assign_tree_state(socket, params) do
    target = socket.assigns.target
    sort = parse_tree_sort(params["search_tree_sort"], target)
    default_keys = default_tree_group_keys(target, tenant_search_organize_by(socket))

    socket
    |> assign(:view_mode, parse_view_mode(params["search_view"]))
    |> assign(:tree_default_group_keys, default_keys)
    |> assign(
      :tree_group_keys,
      parse_tree_group_keys(params["search_group_by"], target, default_keys)
    )
    |> assign(:tree_sort, sort)
    |> assign(:tree_sort_dir, parse_tree_sort_dir(params["search_tree_dir"], sort))
    |> assign(:tree_exchanges, [])
    |> assign(:tree_nodes, [])
    |> reset_tree_expansion()
  end

  defp reset_tree_expansion(socket) do
    socket
    |> assign(:tree_expanded, MapSet.new())
    |> assign(:tree_expanded_exchanges, MapSet.new())
    |> assign(:tree_exchange_details, %{})
  end

  defp parse_view_mode("tree"), do: :tree
  defp parse_view_mode(_), do: :table

  # Reorder indices come from the SortableGroupBy hook and are client-
  # controlled; unparsable or negative values are a no-op, never a crash.
  defp parse_reorder_index(value) when is_integer(value) and value >= 0, do: value

  defp parse_reorder_index(value) when is_binary(value) do
    case Integer.parse(value) do
      {idx, ""} when idx >= 0 -> idx
      _ -> nil
    end
  end

  defp parse_reorder_index(_value), do: nil

  # The tree sorts are the target's; an unknown value (or one from another
  # type) reads as :time, the first entry every target offers.
  defp parse_tree_sort(value, target) when is_binary(value) do
    Enum.find_value(target.tree_sorts(), :time, fn {sort, _label} ->
      if Atom.to_string(sort) == value, do: sort
    end)
  end

  defp parse_tree_sort(_value, _target), do: :time

  defp parse_tree_sort_dir("asc", _sort), do: :asc
  defp parse_tree_sort_dir("desc", _sort), do: :desc
  defp parse_tree_sort_dir(_, sort), do: default_tree_sort_dir(sort)

  # Time reads naturally newest-first; field sorts read naturally ascending.
  defp default_tree_sort_dir(:time), do: :desc
  defp default_tree_sort_dir(_sort), do: :asc

  # The grouping a bare URL opens with: the tenant's Search default from the
  # Tree views settings, keeping the keys this target can group by, else the
  # target's own. `tree_group_by_param/1` leaves exactly this out of the URL,
  # so the two must agree.
  defp default_tree_group_keys(target, tenant_keys) do
    case known_tree_keys(tenant_keys, target) do
      [] -> target.default_tree_group_keys()
      keys -> keys
    end
  end

  # The tenant record mount loaded, so a settings change applies on the next
  # visit; the settings cache covers a socket whose tenant struct is another.
  defp tenant_search_organize_by(%{assigns: %{current_tenant_id: tenant_id} = assigns}) do
    case assigns[:current_tenant] do
      %{id: ^tenant_id, default_search_organize_by: keys} -> keys || []
      _ -> Settings.get_default_search_organize_by(tenant_id)
    end
  end

  defp parse_tree_group_keys(nil, _target, default_keys), do: default_keys
  defp parse_tree_group_keys("", _target, default_keys), do: default_keys
  defp parse_tree_group_keys(@no_group_sentinel, _target, _default_keys), do: []

  # Keys the target does not know (another type's, or hand-edited) are
  # dropped; if none survive, the default grouping applies rather than a
  # flat list the user never asked for.
  defp parse_tree_group_keys(str, target, default_keys) when is_binary(str) do
    case known_tree_keys(String.split(str, ",", trim: true), target) do
      [] -> default_keys
      keys -> keys
    end
  end

  defp known_tree_keys(keys, target) do
    dimensions = target.tree_dimensions()
    keys |> Enum.filter(&(&1 in dimensions)) |> Enum.uniq()
  end

  # Page size depends on the view mode: the table paginates at 20, the tree
  # loads a large page (1000) and groups it in memory.
  defp page_size(%{assigns: %{view_mode: :tree}}), do: @tree_page_size
  defp page_size(_socket), do: @page_size

  # Single delivery point for every path that produces a page of results
  # (standard async search, sync page/sort changes, chunked-search accumulation).
  # Table mode feeds the stream; tree mode keeps the full page in an assign and
  # rebuilds the in-memory tree.
  defp deliver_results(socket, page_results, opts \\ []) do
    socket = assign(socket, :page_row_ids, MapSet.new(page_results, & &1.id))

    socket =
      if socket.assigns.view_mode == :tree do
        socket
        |> stream(:search_results, [], reset: true)
        |> assign(:tree_exchanges, page_results)
        # Builds the nodes and prunes expand state against them.
        |> rebuild_tree()
        |> restore_tree_expanded_details(page_results)
      else
        socket = prune_expansion_state(socket)

        socket
        |> stream(:search_results, expand_rows_for_stream(socket, page_results), reset: true)
        |> assign(:tree_exchanges, [])
        |> assign(:tree_nodes, [])
      end

    socket = assign(socket, :displayed_count, length(page_results))

    # A restore runs inside handle_params/3 on the URL the switch already
    # patched to, so it has nothing to push.
    if Keyword.get(opts, :push_url, true) do
      push_view_state_to_url(socket)
    else
      socket
    end
  end

  # Swaps fully loaded records in for expanded rows BEFORE the stream reset.
  # A stream_insert issued after a reset appends, which would drop every
  # expanded row to the bottom of the page and appear as broken sorting, so the
  # detailed record has to be part of the reset list itself.
  defp expand_rows_for_stream(socket, page_results) do
    expanded = socket.assigns.expanded_rows

    if MapSet.size(expanded) == 0 do
      page_results
    else
      Enum.map(page_results, fn exchange ->
        if MapSet.member?(expanded, exchange.id) do
          case fetch_detailed_row(socket, exchange.id) do
            {:ok, detailed} ->
              detailed

            {:error, error} ->
              Logger.warning(
                "[Search] Failed to load expanded row #{exchange.id}: #{inspect(error)}"
              )

              exchange
          end
        else
          exchange
        end
      end)
    end
  end

  # Tree leaf details live in an assign map rather than the stream, so there is
  # no ordering hazard here — fetch them for whatever survived pruning.
  defp restore_tree_expanded_details(socket, page_results) do
    expanded = socket.assigns.tree_expanded_exchanges

    page_results
    |> Enum.filter(&MapSet.member?(expanded, &1.id))
    |> Enum.reduce(socket, fn exchange, acc ->
      maybe_fetch_tree_exchange_details(acc, exchange.id)
    end)
  end

  # Rebuilds the tree from the loaded page (in memory, no DB reload), then
  # prunes expand state to what the new tree actually shows. Paths are
  # content-keyed (phash2 of {key, value}), so a group that survives a resort or
  # regroup keeps its expanded state.
  defp rebuild_tree(socket) do
    nodes =
      build_exchange_tree_level(
        socket.assigns.target,
        socket.assigns.tree_exchanges,
        socket.assigns.tree_group_keys,
        "",
        {socket.assigns.tree_sort, socket.assigns.tree_sort_dir}
      )

    socket
    |> assign(:tree_nodes, nodes)
    |> prune_expansion_state()
  end

  # No (remaining) grouping keys: flat leaf list
  defp build_exchange_tree_level(target, exchanges, [], parent_path, sort) do
    exchanges
    |> sort_tree_leaves(target, sort)
    |> Enum.map(fn exchange ->
      {:exchange, exchange, join_tree_path(parent_path, exchange.id)}
    end)
  end

  defp build_exchange_tree_level(target, exchanges, [key | rest], parent_path, sort) do
    exchanges
    |> Enum.group_by(&target.tree_group_value(key, &1))
    |> sort_tree_groups(target, sort)
    |> Enum.map(fn {value, group_exchanges} ->
      case {rest, group_exchanges} do
        {[], [only_exchange]} ->
          # Single-exchange collapse: at the last grouping level, a group with
          # exactly one exchange renders the leaf directly (no group header).
          {:exchange, only_exchange, join_tree_path(parent_path, only_exchange.id)}

        _ ->
          path = join_tree_path(parent_path, tree_path_segment(key, value))

          {:group,
           %{
             key: key,
             value: value,
             missing?: missing_group_value?(value),
             path: path,
             count: length(group_exchanges),
             error_count: Enum.count(group_exchanges, &target.tree_error?/1),
             children: build_exchange_tree_level(target, group_exchanges, rest, path, sort)
           }}
      end
    end)
  end

  # The labels the targets' `tree_group_value/2` give a row with no value for
  # the key: such a level is walked through when its parent opens
  # (`TreePaths.missing_chain/1`). Exact labels, not a "(no " prefix, so a
  # real value that happens to read like one is not taken for missing; a
  # target that adds a new label adds it here.
  @missing_group_values ["(no host)", "(no url)", "(unknown)", "(none)"]

  defp missing_group_value?(value), do: value in @missing_group_values

  # Content-keyed stable path segment: keeps expand state attached to the same
  # logical group across rebuilds (resort, add/remove keys, page changes).
  defp tree_path_segment(key, value) do
    "g" <> Integer.to_string(:erlang.phash2({key, value}, 1_000_000_000), 36)
  end

  defp join_tree_path("", segment), do: to_string(segment)
  defp join_tree_path(parent, segment), do: parent <> "." <> to_string(segment)

  # Groups sort by their extreme leaf value in the chosen direction: desc uses
  # the group's max (for :time that is its newest exchange — UUIDv7 ids encode
  # time lexicographically), asc uses its min.
  defp sort_tree_groups(grouped, _target, {:time, dir}) do
    Enum.sort_by(
      grouped,
      fn {_value, exchanges} -> exchanges |> Enum.map(& &1.id) |> extreme_for(dir) end,
      dir
    )
  end

  defp sort_tree_groups(grouped, target, {sort, dir}) do
    Enum.sort_by(
      grouped,
      fn {_value, exchanges} ->
        exchanges |> Enum.map(&target.tree_leaf_sort_key(sort, &1)) |> extreme_for(dir)
      end,
      dir
    )
  end

  defp extreme_for(values, :asc), do: Enum.min(values)
  defp extreme_for(values, :desc), do: Enum.max(values)

  # Leaves under :time sort by id (= time); field sorts order leaves by the
  # field with newest-first within ties (stable sort over the time-ordered
  # list).
  defp sort_tree_leaves(exchanges, _target, {:time, dir}),
    do: Enum.sort_by(exchanges, & &1.id, dir)

  defp sort_tree_leaves(exchanges, target, {sort, dir}) do
    exchanges
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.sort_by(&target.tree_leaf_sort_key(sort, &1), dir)
  end

  # Persists tree view state (search_view / search_group_by / search_tree_sort)
  # in the URL following SearchLive's existing conventions: update url_params +
  # current_uri, then push_patch(replace: true). Pushing is skipped when the
  # params already match, so a handler that also delivered results (which
  # pushes) cannot raise "socket already prepared to redirect".
  defp push_tree_view_state_to_url(socket) do
    socket = put_tree_view_params(socket)
    path = build_uri_with_all_params("/search", socket.assigns.url_params, socket.assigns.filters)

    if path == socket.assigns.current_uri do
      socket
    else
      socket
      |> assign(:current_uri, path)
      |> patch_url(to: path, replace: true)
    end
  end

  # Folds the tree view params (and current view state) into url_params without
  # pushing, so a caller that loads data can emit a single patch afterwards.
  defp put_tree_view_params(socket) do
    # Prune first so a regroup/resort that hides rows also drops their ids here
    # rather than leaving them in the URL until the next toggle.
    socket = prune_expansion_state(socket)

    url_params =
      socket
      |> view_state_params()
      |> put_or_drop_param("search_view", if(socket.assigns.view_mode == :tree, do: "tree"))
      |> put_or_drop_param("search_group_by", tree_group_by_param(socket.assigns))
      |> put_or_drop_param(
        "search_tree_sort",
        if(socket.assigns.tree_sort != :time, do: Atom.to_string(socket.assigns.tree_sort))
      )
      |> put_or_drop_param(
        "search_tree_dir",
        if(socket.assigns.tree_sort_dir != default_tree_sort_dir(socket.assigns.tree_sort),
          do: Atom.to_string(socket.assigns.tree_sort_dir)
        )
      )

    assign(socket, :url_params, url_params)
  end

  defp empty_table_layout_form, do: to_form(%{"name" => "", "shared" => "false"})

  defp put_or_drop_param(params, key, nil), do: Map.delete(params, key)
  defp put_or_drop_param(params, key, value), do: Map.put(params, key, value)

  # -- View-state URL persistence (expanded rows + table sort) --
  #
  # Assigns are the source of truth; the URL mirrors them so state survives
  # remounts (navigation away and back, refresh, deep links). Every mutation
  # site pushes via push_view_state_to_url/1, and handle_params parses it back
  # via apply_view_state_params/2.

  # Prunes expansion state to what is actually on screen, so the URL and the
  # detail caches mirror the visible table/tree exactly.
  #
  # Table mode keeps only rows on the current page. Tree mode keeps only groups
  # and leaves reachable through expanded ancestors, so collapsing a group also
  # drops its descendants' state and frees their cached bodies. Either way the
  # inactive view's state is dropped entirely — otherwise a tree leaf id
  # survives in a table URL and gets re-adopted on every later mount.
  defp prune_expansion_state(socket) do
    if socket.assigns.view_mode == :tree do
      {visible_paths, visible_leaves} =
        collect_visible_tree_state(socket.assigns.tree_nodes, socket.assigns.tree_expanded)

      expanded_leaves =
        ExpansionIds.resolve(socket.assigns.tree_expanded_exchanges, visible_leaves)

      socket
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:tree_expanded, visible_paths)
      |> assign(:tree_expanded_exchanges, expanded_leaves)
      |> assign(
        :tree_exchange_details,
        Map.take(socket.assigns.tree_exchange_details, MapSet.to_list(expanded_leaves))
      )
    else
      socket
      |> assign(
        :expanded_rows,
        ExpansionIds.resolve(socket.assigns.expanded_rows, socket.assigns.page_row_ids)
      )
      |> assign(:tree_expanded, MapSet.new())
      |> assign(:tree_expanded_exchanges, MapSet.new())
      |> assign(:tree_exchange_details, %{})
    end
  end

  # `:unchanged` sends the caller back to the node's plain click — see
  # `TestsListTab` for the case that needs it (a closed exchange row with no
  # open siblings, where the recursive rule has nothing to do).
  defp recursive_toggle(socket, path) do
    case recursive_scope(socket.assigns.tree_nodes, path) do
      :none ->
        :unchanged

      {scope, children} ->
        expanded = socket.assigns.tree_expanded

        # The collapse branch runs only when its predicate found something open
        # below, so it always changes state; only the expand branch can come
        # out empty.
        if TreePaths.any_descendant?(expanded, scope) or open_exchange?(socket, children) do
          socket
          |> assign(:tree_expanded, TreePaths.collapse_children(expanded, scope))
          |> close_subtree_exchanges(children)
          |> push_view_state_to_url()
        else
          case MapSet.union(expanded, MapSet.new([scope | child_group_paths(children)])) do
            ^expanded ->
              :unchanged

            next ->
              socket |> assign(:tree_expanded, next) |> push_view_state_to_url()
          end
        end
    end
  end

  # The expanded exchange ROWS live in their own id-keyed set, so the path-based
  # `any_descendant?/2` cannot see them. Without this, alt-clicking a group
  # whose rows are open — the whole point of the gesture — reads as "nothing
  # below is open" and takes the expand branch instead.
  defp open_exchange?(socket, children) do
    Enum.any?(
      collect_subtree_exchange_ids(children),
      &MapSet.member?(socket.assigns.tree_expanded_exchanges, &1)
    )
  end

  # `prune_expansion_state/1` cannot do this one. It drops leaf state that is no
  # longer REACHABLE, but a children-only collapse leaves the scope itself
  # expanded, so the exchange rows sitting directly under it still count as
  # visible and would keep their expanded state and their cached bodies.
  defp close_subtree_exchanges(socket, children) do
    ids = collect_subtree_exchange_ids(children)

    socket
    |> assign(
      :tree_expanded_exchanges,
      Enum.reduce(ids, socket.assigns.tree_expanded_exchanges, &MapSet.delete(&2, &1))
    )
    |> assign(:tree_exchange_details, Map.drop(socket.assigns.tree_exchange_details, ids))
  end

  defp collect_subtree_exchange_ids(nodes) do
    Enum.flat_map(nodes, fn
      {:group, group} -> collect_subtree_exchange_ids(group.children)
      {:exchange, exchange, _path} -> [exchange.id]
    end)
  end

  # A group acts on its own subtree; an exchange row acts on its parent's, so
  # clicking one of the rows you want closed closes it and its siblings.
  defp recursive_scope(tree, path) do
    case subtree_children(tree, path) do
      nil ->
        case TreePaths.parent(path) do
          nil -> :none
          parent -> {parent, subtree_children(tree, parent) || []}
        end

      children ->
        {path, children}
    end
  end

  # Opening a group also opens the "(no …)" levels under it and, at the end
  # of such a chain, the one exchange there (see `TreePaths.missing_chain/1`),
  # fetched like a clicked row.
  defp expand_tree_node(socket, path) do
    {paths, leaf} =
      case TreePaths.find_group(socket.assigns.tree_nodes || [], path) do
        nil -> {[], nil}
        group -> TreePaths.missing_chain(group)
      end

    socket =
      assign(
        socket,
        :tree_expanded,
        MapSet.union(socket.assigns.tree_expanded, MapSet.new([path | paths]))
      )

    case leaf do
      # Keyed as a click keys it: `phx-value-id` arrives as a string.
      {:exchange, exchange, _leaf_path} ->
        id = to_string(exchange.id)

        socket
        |> assign(
          :tree_expanded_exchanges,
          MapSet.put(socket.assigns.tree_expanded_exchanges, id)
        )
        |> maybe_fetch_tree_exchange_details(id)

      _ ->
        socket
    end
  end

  # The child node list of the group at `path`, or nil when the path names a
  # leaf or no longer exists (the tree is rebuilt on every search).
  defp subtree_children(nodes, path) do
    Enum.find_value(nodes, fn
      {:group, group} ->
        cond do
          group.path == path -> group.children
          TreePaths.subtree?(path, group.path) -> subtree_children(group.children, path)
          true -> nil
        end

      _ ->
        nil
    end)
  end

  # ONE level: the node's direct child groups, not its whole subtree. Expanding
  # a deep branch in a single click opens more than anyone asked for and the
  # amount varies per branch, so the gesture stops being predictable — you
  # cannot tell why it opened three levels here and one there. Collapse still
  # takes everything below, because "shut this up" has no such ambiguity.
  defp child_group_paths(children) do
    Enum.flat_map(children, fn
      {:group, group} -> [group.path]
      _ -> []
    end)
  end

  # Walks the tree collecting what is on screen: a node is visible only when
  # every ancestor group is expanded. Returns {visible expanded group paths,
  # visible leaf ids}.
  defp collect_visible_tree_state(nodes, expanded) do
    Enum.reduce(nodes, {MapSet.new(), MapSet.new()}, fn
      {:group, group}, {paths, leaves} ->
        if MapSet.member?(expanded, group.path) do
          {child_paths, child_leaves} = collect_visible_tree_state(group.children, expanded)

          {paths |> MapSet.put(group.path) |> MapSet.union(child_paths),
           MapSet.union(leaves, child_leaves)}
        else
          {paths, leaves}
        end

      {:exchange, exchange, _path}, {paths, leaves} ->
        {paths, MapSet.put(leaves, exchange.id)}
    end)
  end

  # Persists view state in the URL following the same conventions as
  # push_tree_view_state_to_url: update url_params + current_uri, then
  # push_patch(replace: true) so browser history isn't spammed per click.
  # Prunes first, and only pushes when the params actually change, so result
  # deliveries that don't affect view state stay silent.
  defp push_view_state_to_url(socket) do
    socket = prune_expansion_state(socket)
    url_params = view_state_params(socket)
    path = build_uri_with_all_params("/search", url_params, socket.assigns.filters)
    socket = assign(socket, :url_params, url_params)

    # Comparing the built path (not the params map) also makes this a no-op when
    # a caller has already assigned the URL it is about to push, so a single
    # event can never issue two patches — LiveView raises on the second.
    if path == socket.assigns.current_uri do
      socket
    else
      socket
      |> assign(:current_uri, path)
      |> patch_url(to: path, replace: true)
    end
  end

  defp view_state_params(socket) do
    {sort, dir} = sort_params(socket)

    socket.assigns.url_params
    |> put_or_drop_param(@expanded_rows_param, join_id_set(socket.assigns.expanded_rows))
    |> put_or_drop_param(@tree_expanded_param, join_id_set(socket.assigns.tree_expanded))
    |> put_or_drop_param(
      @tree_exchanges_param,
      join_id_set(socket.assigns.tree_expanded_exchanges)
    )
    |> put_or_drop_param(@sort_param, sort)
    |> put_or_drop_param(@sort_dir_param, dir)
    |> put_or_drop_param(TableLayouts.param(), TableLayouts.url_value(socket))
  end

  # nil/nil for the default sort keeps it out of the URL entirely.
  defp sort_params(socket) do
    pair = {socket.assigns.sort_field, socket.assigns.sort_direction}

    if pair == socket.assigns.target.default_sort() do
      {nil, nil}
    else
      {field, dir} = pair
      {Atom.to_string(field), Atom.to_string(dir)}
    end
  end

  # Drops expansion (assigns + url_params) but leaves the sort alone. Used when
  # re-running the filters already on screen: the result rows change, so their
  # expansion is meaningless, but the chosen order still applies.
  #
  # Callers build their next URL from url_params, so the params must be dropped
  # here or the pushed URL would resurrect the state via handle_params.
  defp clear_expansion_only(socket) do
    socket
    |> assign(:expanded_rows, MapSet.new())
    |> reset_tree_expansion()
    |> update(:url_params, &Map.drop(&1, @expansion_params))
  end

  # Resets all view state, for actions that swap in a different query (loading a
  # saved search) — there the previous sort belongs to the query being replaced.
  defp reset_view_state(socket) do
    {sort_field, sort_direction} = socket.assigns.target.default_sort()

    socket
    |> clear_expansion_only()
    |> assign(:sort_field, sort_field)
    |> assign(:sort_direction, sort_direction)
    |> update(:url_params, &Map.drop(&1, @view_state_params))
  end

  # Syncs view-state assigns from URL params on every handle_params pass. On
  # patches pushed by our own handlers the parsed values equal the assigns and
  # this is a no-op; it only does work when the URL is the newer source
  # (back/forward, manual edits, restored links).
  defp apply_view_state_params(socket, params) do
    {sort_field, sort_direction} = parse_sort_params(params, socket.assigns.target)

    socket
    |> sync_table_expansion(parse_id_set(params[@expanded_rows_param]))
    |> sync_tree_leaf_expansion(parse_id_set(params[@tree_exchanges_param]))
    |> assign(:tree_expanded, parse_id_set(params[@tree_expanded_param]))
    |> assign(:sort_field, sort_field)
    |> assign(:sort_direction, sort_direction)
    |> TableLayouts.sync_param(params[TableLayouts.param()])
  end

  # Restores the table sort from the URL. Without this a reload would re-run the
  # search under the default sort and silently reorder the results the user was
  # looking at.
  defp parse_sort_params(params, target) do
    case params[@sort_param] do
      field when is_binary(field) and field != "" ->
        {parse_sort_field(field, target), parse_sort_direction(params[@sort_dir_param])}

      _ ->
        target.default_sort()
    end
  end

  defp expansion_params?(params) do
    Enum.any?(@expansion_params, fn key ->
      is_binary(params[key]) and params[key] != ""
    end)
  end

  defp sync_table_expansion(socket, new_set) do
    # The URL carries short ids; the assigns hold full ones. Upgrade what the
    # loaded page can account for so the diff below compares like with like.
    # Ids whose page has not arrived yet stay short and are resolved by
    # prune_expansion_state when it does.
    new_set = ExpansionIds.upgrade(new_set, socket.assigns.page_row_ids)
    old_set = socket.assigns.expanded_rows
    socket = assign(socket, :expanded_rows, new_set)

    if MapSet.equal?(new_set, old_set) do
      socket
    else
      # Stream rows already on the page were rendered with the old state —
      # re-insert the changed ones (detailed for newly expanded, collapsed
      # otherwise). Rows not on the current page are handled by
      # expand_rows_for_stream when their page is delivered.
      page_ids = socket.assigns.page_row_ids

      added = new_set |> MapSet.difference(old_set) |> MapSet.intersection(page_ids)
      removed = old_set |> MapSet.difference(new_set) |> MapSet.intersection(page_ids)

      socket = Enum.reduce(added, socket, &maybe_fetch_row_details(&2, &1))
      Enum.reduce(removed, socket, &reinsert_collapsed_row(&2, &1))
    end
  end

  defp sync_tree_leaf_expansion(socket, new_set) do
    live_ids = MapSet.new(socket.assigns.tree_exchanges, & &1.id)
    new_set = ExpansionIds.upgrade(new_set, live_ids)
    old_set = socket.assigns.tree_expanded_exchanges
    socket = assign(socket, :tree_expanded_exchanges, new_set)

    if MapSet.equal?(new_set, old_set) do
      socket
    else
      added = new_set |> MapSet.difference(old_set) |> MapSet.intersection(live_ids)
      removed = MapSet.difference(old_set, new_set)

      socket =
        update(
          socket,
          :tree_exchange_details,
          &Map.drop(&1, MapSet.to_list(removed))
        )

      Enum.reduce(added, socket, &maybe_fetch_tree_exchange_details(&2, &1))
    end
  end

  # Re-inserts a row into the stream in its collapsed form so the client DOM
  # reflects the server state (used on collapse and on URL-driven sync).
  defp reinsert_collapsed_row(socket, row_id) do
    case fetch_row(socket, row_id) do
      {:ok, row} ->
        stream_insert(
          socket,
          :search_results,
          Map.merge(row, %{id: row_id, expanded: false}),
          limit: page_size(socket)
        )

      {:error, error} ->
        Logger.warning("[Search] Collapsed row #{row_id} not re-read: #{inspect(error)}")
        socket
    end
  end

  defp parse_id_set(value), do: ExpansionIds.parse(value)

  # nil when empty so put_or_drop_param removes the key. Row ids go in short
  # (the tree-group param carries paths, which ExpansionIds leaves alone);
  # sorted for URL stability; capped so a pathological number of expansions
  # can't blow up the URL (overflow stays in assigns, it just isn't restored
  # after a remount).
  defp join_id_set(set) do
    case ExpansionIds.to_param(set, @max_expansion_url_ids) do
      "" -> nil
      value -> value
    end
  end

  defp tree_group_by_param(%{tree_group_keys: keys, tree_default_group_keys: default_keys}) do
    cond do
      keys == default_keys -> nil
      keys == [] -> @no_group_sentinel
      true -> Enum.join(keys, ",")
    end
  end

  defp tree_dom_path(path), do: String.replace(path, ".", "-")

  # Recursive tree renderer (the Search counterpart of AlterneraExpandableTree). The
  # group rendering is generic; a leaf's content and its expanded details
  # come from the target.
  #
  # It renders entries from `tree_entries/5`, not the nodes and the expansion
  # sets. Each node used to read `@expanded`, `@expanded_exchanges` and
  # `@exchange_details` itself, as `<% x = ... %>` locals inside the loop, so
  # every toggle changed an assign every node depended on and every node was
  # re-sent: opening one group re-sent its 30 collapsed siblings, 8.8 KB of a
  # 17.8 KB diff. An entry carries its own expanded state, its details and
  # its children's entries, so a node whose entry is unchanged sends nothing.
  attr :target, :atom, required: true
  attr :dom_prefix, :string, default: ""
  attr :open_rows?, :boolean, default: false
  attr :entries, :list, required: true
  attr :depth, :integer, default: 0

  attr :trail, :list,
    default: [],
    doc: "`key: value` of each group above, so a group's toggle is named by its path"

  attr :timezone, :string, default: "UTC"
  attr :masking_enabled, :boolean, default: true

  attr :peek, :map,
    default: nil,
    doc: "`t:AlterneraWeb.Components.MaskedValue.peek/0`, nil for no peek buttons"

  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil
  attr :recording_mode, :atom, default: :record_all
  attr :probes_enabled, :boolean, default: false
  attr :can_create_test, :boolean, default: false
  attr :can_create_pipeline, :boolean, default: false
  attr :operator, :boolean, default: false
  attr :search_mode, :string, default: "simple"

  def search_tree_nodes(assigns) do
    ~H"""
    <%= for entry <- @entries do %>
      <%= case entry do %>
        <% {:group, group, is_expanded, children} -> %>
          <div>
            <%!-- The whole row is the button: it holds nothing else to press. --%>
            <button
              type="button"
              id={"#{@dom_prefix}search-tree-group-toggle-#{tree_dom_path(group.path)}"}
              phx-click="toggle_tree_node"
              phx-value-path={group.path}
              data-tree-node="group"
              aria-label={"#{if is_expanded, do: "Collapse", else: "Expand"} group: #{Enum.join(@trail ++ ["#{group.key}: #{group.value}"], " › ")}"}
              aria-expanded={to_string(is_expanded)}
              class={["alternera-tree-row w-full text-left", @depth == 0 && "alternera-tree-root"]}
            >
              <span class="flex min-w-0 items-center gap-2" style={indent(@depth)}>
                <.disclosure_chevron open={is_expanded} class="text-gray-400" />
                <.group_name key={group.key} value={to_string(group.value)} mono />
              </span>
              <span class="alternera-tree-number">
                <span
                  :if={group.error_count > 0}
                  class="alternera-pill alternera-pill-orange gap-1 px-1.5"
                  title={"#{group.error_count} error response(s) (status >= 400)"}
                >
                  <.icon name="hero-x-circle" class="h-3 w-3" /><span class="search-tree-error-count">{group.error_count}</span>
                </span>
              </span>
              <span
                class="alternera-tree-number search-tree-count"
                title={"#{group.count} exchange(s) in this group"}
              >
                {group.count}
              </span>
            </button>
            <%!-- A component per expanded group, not a recursive call: see
                 `AlterneraWeb.Search.TreeLevel`. --%>
            <.live_component
              :if={is_expanded}
              module={AlterneraWeb.Search.TreeLevel}
              id={"#{@dom_prefix}search-tree-level-#{tree_dom_path(group.path)}"}
              target={@target}
              dom_prefix={@dom_prefix}
              open_rows?={@open_rows?}
              entries={children}
              depth={@depth + 1}
              trail={@trail ++ ["#{group.key}: #{group.value}"]}
              timezone={@timezone}
              masking_enabled={@masking_enabled}
              peek={@peek}
              mask_headers={@mask_headers}
              mask_query_params={@mask_query_params}
              tenant_id={@tenant_id}
              recording_mode={@recording_mode}
              probes_enabled={@probes_enabled}
              can_create_test={@can_create_test}
              can_create_pipeline={@can_create_pipeline}
              operator={@operator}
              search_mode={@search_mode}
            />
          </div>
        <% {:exchange, exchange, exchange_path, is_exchange_expanded, details, return_to} -> %>
          <div>
            <div class="flex items-center">
              <button
                type="button"
                id={"#{@dom_prefix}search-tree-exchange-#{exchange.id}"}
                phx-click="toggle_tree_exchange"
                phx-value-id={exchange.id}
                phx-value-path={exchange_path}
                data-tree-node="leaf"
                aria-label={"#{if is_exchange_expanded, do: "Collapse", else: "Expand"}: #{AlterneraWeb.Components.AlterneraExpandableTable.datetime_cell_text(Map.get(exchange, @target.timestamp_field()), @timezone)}"}
                aria-expanded={to_string(is_exchange_expanded)}
                class="min-w-0 flex-1 flex items-center gap-2 pr-3 py-1.5 text-left text-sm hover:bg-gray-50 dark:hover:bg-gray-700/50 transition-colors"
                style={indent(@depth)}
              >
                <.disclosure_chevron open={is_exchange_expanded} class="text-gray-400" />
                <.target_component
                  target={@target}
                  fun={:tree_leaf}
                  row={exchange}
                  timezone={@timezone}
                />
              </button>
              <span :if={@open_rows? and row_item(@target, exchange) != nil} class="mr-3 shrink-0">
                <.row_open item={row_item(@target, exchange)} what="this row" />
              </span>
            </div>
            <div
              :if={is_exchange_expanded && details}
              id={"#{@dom_prefix}search-tree-exchange-details-#{exchange.id}"}
              class="mb-2 mr-3"
              style={"margin-left: #{@depth * 16 + 20}px"}
            >
              <.target_component
                target={@target}
                fun={:row_details}
                dom_prefix={@dom_prefix}
                row={details}
                timezone={@timezone}
                search_mode={@search_mode}
                masking_enabled={@masking_enabled}
                peek={@peek}
                mask_headers={@mask_headers}
                mask_query_params={@mask_query_params}
                tenant_id={@tenant_id}
                recording_mode={@recording_mode}
                probes_enabled={@probes_enabled}
                can_create_test={@can_create_test}
                can_create_pipeline={@can_create_pipeline}
                operator={@operator}
                return_to={return_to}
              />
            </div>
          </div>
      <% end %>
    <% end %>
    """
  end

  # One entry per node, carrying what the node renders from: its expanded
  # state, its loaded details, and (for an expanded group) its children's
  # entries. See `search_tree_nodes/1`. A collapsed group's children are not
  # walked; they are not rendered.
  #
  # `return_to` rides on a leaf showing its details, the only place it is
  # read. It is the current URL, which records the expanded paths, so it
  # changes on every toggle; passed down as an attribute it made every node
  # at every level depend on it, and every toggle re-sent the whole tree.
  defp tree_entries(nodes, expanded, expanded_exchanges, exchange_details, return_to) do
    Enum.map(nodes, fn
      {:group, group} ->
        is_expanded = MapSet.member?(expanded, group.path)

        children =
          if is_expanded,
            do:
              tree_entries(
                group.children,
                expanded,
                expanded_exchanges,
                exchange_details,
                return_to
              ),
            else: []

        {:group, group, is_expanded, children}

      {:exchange, exchange, path} ->
        is_expanded = MapSet.member?(expanded_exchanges, exchange.id)
        details = if is_expanded, do: Map.get(exchange_details, exchange.id)
        {:exchange, exchange, path, is_expanded, details, details && return_to}
    end)
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"

  # The Reductions graph's `!`: how many executions in range ran work outside
  # the BEAM, which their reductions leave out; nil on any other graph.
  defp timeline_outside_note("step_reductions", n) when is_integer(n) and n > 0 do
    executions = if n == 1, do: "1 execution", else: "#{n} executions"

    "Incomplete: #{executions} in this range ran work outside the BEAM " <>
      "(WebAssembly steps, plugin hosts), which reductions do not count. " <>
      "Compare such steps on time, not reductions."
  end

  defp timeline_outside_note(_graph, _n), do: nil
end
