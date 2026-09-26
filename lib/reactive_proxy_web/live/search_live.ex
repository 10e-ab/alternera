defmodule ReactiveProxyWeb.SearchLive do
  @moduledoc """
  LiveView for searching historical proxy requests and responses.
  """

  use ReactiveProxyWeb, :live_view

  import ReactiveProxyWeb.Components.Badge, only: [badge: 1]

  import ReactiveProxyWeb.Components.HttpExchangeComponents
  use ReactiveProxyWeb.PaletteAction
  require Logger
  require Ash.Query
  alias ReactiveProxy.Partition.UUIDv7
  alias ReactiveProxy.Proxy.TrafficQuery

  alias ReactiveProxy.Search.{
    MaskedSearch,
    QueryBuilder,
    QueryEncoder,
    QueryHelper,
    SavedSearch,
    Timeline
  }

  alias ReactiveProxy.Settings
  alias ReactiveProxyWeb.HtmlFormatter
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.Live.Hooks.VisibilityHook
  alias ReactiveProxyWeb.Live.Shared.ExpansionIds
  alias ReactiveProxyWeb.Live.Shared.TreePaths
  alias ReactiveProxyWeb.ProxyMonitor.FilterHelpers
  alias ReactiveProxyWeb.XmlFormatter
  import ReactiveProxyWeb.NotificationHelpers
  import ReactiveProxyWeb.Components.RuleExecutionComponents, only: [rule_execution_details: 1]
  import ReactiveProxyWeb.Components.TimelineChart

  on_mount {ReactiveProxyWeb.LiveUserAuth, :live_user_required}

  # Page size for pagination and stream limits
  @page_size 20

  # Tree view loads a much larger page so grouping is meaningful (grouped in memory)
  @tree_page_size 1000

  # Fixed grouping dimensions for the search tree view
  @tree_dimensions ~w(host path url method status)
  @default_tree_group_keys ~w(host path)

  # Sentinel used in `?search_group_by=` to mean "user explicitly chose no grouping".
  # Distinguishes from the param being absent (→ default grouping applies).
  @no_group_sentinel "none"

  @doc "Fixed grouping dimensions available in the search tree view."
  def tree_dimensions, do: @tree_dimensions

  # Memory check interval (30 seconds)
  @memory_check_interval 30_000

  # Search task watchdog — fires if the async DB query hasn't responded in time.
  # Set slightly above the Ecto query timeout (60s) so the LiveView can surface an
  # error instead of staying stuck in search_loading: true forever.
  @search_timeout_ms 65_000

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
  defp initial_chunk_size,
    do: Application.get_env(:reactive_proxy, :search_initial_chunk_size, @initial_chunk_size)

  defp chunk_size_floor, do: min(@min_chunk_size, initial_chunk_size())
  @max_chunk_size 1_000_000
  # Target chunk duration in ms — chunks faster than this grow, slower shrink
  @chunk_target_fast_ms 2_000
  @chunk_target_slow_ms 8_000

  # Per-chunk result limit — prevents any single chunk query from returning too many rows
  @chunk_result_limit 500

  # Maximum accumulated results across all chunks — prevents unbounded memory growth
  @max_accumulated_results 10_000

  # Timeline loading watchdog: @query_timeout (15s) × @timeline_batch_size (5) = 75s max
  # per task. Add headroom for DB pool wait time.
  @timeline_timeout_ms 90_000

  # Allowed sort fields for search results
  @sort_fields ~w(id requested_at method url status_code response_time_us)a

  # Sort fields that are always allowed (indexed / cheap) even when the result
  # set is too large for general column sorting. Must be a subset of @sort_fields.
  @unrestricted_sort_fields [:id, :requested_at]

  @doc "Fields that remain sortable even when the result set is too large for general sorting."
  def unrestricted_sort_fields, do: @unrestricted_sort_fields

  # Every filter the search form knows about, with its empty/default value. This is the
  # single source of truth for both initial mount and "Clear" — adding a new filter field
  # here is what makes the Clear button reset it.
  @time_range_keys ~w[time_range date_from date_to]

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
    "row_limit" => "100",
    "time_range" => "60",
    "date_from" => "",
    "date_to" => ""
  }

  # Repo used for search reads. SearchRepo (separate pool, 30s statement_timeout)
  # in dev/prod; tests override to the sandboxed Repo via config so search queries
  # can see rows inserted inside the test's sandbox transaction (same escape hatch
  # as Timeline.repo/0).
  defp search_repo do
    Application.get_env(:reactive_proxy, :search_repo, ReactiveProxy.SearchRepo)
  end

  # Row count above which non-PK sorts are restricted. Read at call time so the value
  # can be changed in config without a recompile.
  defp sort_row_threshold do
    Application.get_env(:reactive_proxy, :proxy_defaults, [])
    |> Keyword.get(:sort_row_threshold, 100_000)
  end

  # Collapsible field groups in expanded HTTP exchange details (details_collapsed URL param)
  @details_groups ReactiveProxyWeb.Components.HttpExchangeComponents.details_groups()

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

  @sort_param "search_sort"
  @sort_dir_param "search_dir"
  @view_state_params [@sort_param, @sort_dir_param | @expansion_params]

  # Sort the table falls back to when the URL carries none. Kept out of the URL
  # so default views get clean links.
  @default_sort {:requested_at, :desc}

  # URL-length guard: ids beyond this many per param are kept in assigns but not
  # written to the URL (a remount restores at most this many expansions).
  @max_expansion_url_ids 50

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
    :rules_applied,
    :applied_rule_ids,
    :rule_evaluation_mode,
    :rule_evaluation_time_us,
    :compiled_rules_version,
    :upstream_protocol,
    :client_protocol,
    :protocol_negotiated,
    :alpn_protocol,
    :http2_stream_id,
    :http2_multiplexed,
    :client_ip,
    :proxy_user_id,
    :direction,
    # Feature 038
    :termination,
    :termination_phase,
    :termination_reason,
    :response_delivered_bytes,
    :response_advertised_bytes
  ]

  @impl true
  def mount(params, _session, socket) do
    params = flatten_filters_param(params)
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load settings and filters
    timezone = (current_user && current_user.timezone) || "UTC"
    {mask_headers, mask_query_params, recording_mode} = get_tenant_settings(tenant_id)

    initial_filters =
      build_initial_filters(params)
      |> maybe_fill_custom_date_defaults(timezone)

    active_count = count_active_filters(initial_filters)
    query_structure = initialize_query_structure(params)
    saved_searches = load_saved_searches(tenant_id, current_user)
    current_uri = build_uri_with_all_params("/search", params, initial_filters)

    # Attach visibility hook for hibernation support
    socket =
      if connected?(socket) do
        socket
        |> VisibilityHook.attach(restart_timer: {:update_memory, @memory_check_interval})
        |> then(fn s ->
          if Application.get_env(:reactive_proxy, :show_navbar_memory, false) do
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
      |> assign(:page_title, "Search History")
      |> assign(:current_scope, current_user)
      |> assign(:current_user, current_user)
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:current_tenant, current_tenant)
      |> assign(:url_params, params)
      |> assign(:current_uri, current_uri)
      |> assign(:timezone, timezone)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> assign(:recording_mode, recording_mode)
      |> assign(:probes_enabled, ReactiveProxy.Features.probes_enabled?())
      |> assign(:query_structure, query_structure)
      |> assign(:saved_searches, saved_searches)
      |> assign(:current_saved_search, nil)
      |> assign(:memory_usage, format_memory(get_memory()))
      |> assign(:rule_executions_modal, nil)
      |> assign_search_state(initial_filters, params, active_count)
      |> assign_tree_state(params)
      |> assign_pagination_state()
      |> assign_timeline_state(params)
      |> stream(:http_exchanges, [], reset: true)

    # Don't auto-search on initial navigation — let the user review filters and press Search.
    {:ok, socket |> assign(:initial_mount, true) |> assign(:skip_search, false)}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Deep links from exchange details use `?exchange_id=`; the filter itself
    # is keyed "id". Normalize so those links populate the field + auto-search.
    params = flatten_filters_param(params)
    derived_range? = deep_link_without_time_range?(params)
    params = normalize_exchange_id_param(params, socket.assigns.timezone)

    # Remember a range derived from the deep link so Clear resets it along
    # with the id filter (a user-chosen range is still preserved by Clear).
    socket =
      if derived_range? do
        assign(socket, :deep_link_time_range, Map.take(params, @time_range_keys))
      else
        socket
      end

    # Check for tenant change from URL param (per-tab tenant support)
    socket = maybe_handle_tenant_change(socket, params)

    socket = forget_zoom_history_on_range_change(socket, params)

    filters = load_filters_from_params(params, socket.assigns.filters)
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
    deep_link? = deep_link_params?(params) || expansion_params?(params)
    initial_mount? = socket.assigns[:initial_mount]
    skip = (initial_mount? && !deep_link?) || socket.assigns[:skip_search]

    if skip do
      socket =
        socket
        |> assign(:initial_mount, false)
        |> assign(:skip_search, false)
        |> assign(:url_params, params)
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:active_filter_count, count_active_filters(filters))
        |> assign(:current_uri, build_uri_with_all_params("/search", params, filters))
        |> assign(:search_mode, changes.new_search_mode)
        |> assign(:query_structure, changes.new_query_structure)
        |> assign(:timeline_graph, changes.new_timeline_graph)
        |> assign(:search_filters_collapsed, search_filters_collapsed)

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

  defp detect_param_changes(params, filters, socket) do
    new_search_mode = Map.get(params, "search_tab", "simple")
    new_timeline_collapsed = params["timeline_collapsed"] == "true"
    new_timeline_graph = params["timeline_graph"] || "requests"
    new_query_structure = parse_advanced_query(params, socket.assigns.query_structure)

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

  defp parse_advanced_query(%{"advanced_query" => encoded}, fallback) when is_binary(encoded) do
    case QueryEncoder.decode(encoded) do
      {:ok, query} -> query
      _ -> fallback
    end
  end

  defp parse_advanced_query(_params, fallback), do: fallback

  defp maybe_update_timeline_collapsed(socket, true, params) do
    assign(socket, :timeline_collapsed, params["timeline_collapsed"] == "true")
  end

  defp maybe_update_timeline_collapsed(socket, false, _params), do: socket

  defp handle_params_with_reload(socket, params, filters, changes, search_filters_collapsed) do
    active_count = count_active_filters(filters)
    current_uri = build_uri_with_all_params("/search", params, filters)

    socket =
      socket
      |> assign(:url_params, params)
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:filter_errors, validate_search_filters(filters))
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

  # Load timeline data for a specific graph if not cached
  defp maybe_load_timeline_for_graph(socket, graph_type) do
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
      |> assign(:filter_form, to_form(filters))
      |> load_and_filter_data()
      |> push_patch(to: path, replace: true)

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

  def handle_event("update_filters", %{"filters" => filters}, socket) do
    # Normalize methods: if it's an empty string from hidden input, convert to empty list
    normalized_filters =
      case filters["methods"] do
        "" -> Map.put(filters, "methods", [])
        methods when is_binary(methods) -> Map.put(filters, "methods", [])
        _ -> filters
      end

    # Update filter count
    active_count = count_active_filters(normalized_filters)

    current_uri =
      build_uri_with_all_params("/search", socket.assigns.url_params, normalized_filters)

    socket =
      socket
      |> assign(:filters, normalized_filters)
      |> assign(:filter_form, to_form(normalized_filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_errors, validate_search_filters(normalized_filters))
      |> assign(:current_uri, current_uri)
      |> assign(:skip_search, true)

    # Update URL to reflect filters, but don't auto-search
    {:noreply, push_patch(socket, to: current_uri, replace: true)}
  end

  def handle_event("clear_filters", _params, socket) do
    # Preserve current time range settings when clearing filters — unless the
    # range is still the one derived from an `?exchange_id=` deep link, which
    # only makes sense together with the id filter being cleared.
    current_filters = socket.assigns.filters
    current_range = Map.take(current_filters, @time_range_keys)
    derived_range = socket.assigns[:deep_link_time_range]

    initial_filters =
      if derived_range && current_range == derived_range do
        @default_filters
      else
        Map.merge(@default_filters, %{
          "time_range" => current_filters["time_range"] || "5",
          "date_from" => current_filters["date_from"] || "",
          "date_to" => current_filters["date_to"] || ""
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
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:filter_errors, %{})
      |> assign(:active_filter_count, 0)
      |> assign(:current_uri, path)
      |> assign(:skip_search, true)
      |> push_patch(to: path, replace: true)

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
    {:noreply, push_patch(socket, to: path)}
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
        reinsert_collapsed_row(socket, row_id)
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

  def handle_event("time_range_changed", %{"filters" => filters}, socket) do
    # When time range changes, clear custom date fields if not custom
    updated_filters =
      if filters["time_range"] != "custom" do
        filters
        |> Map.put("date_from", "")
        |> Map.put("date_to", "")
      else
        {date_from, date_to} =
          FilterHelpers.default_custom_date_range(
            filters["date_from"],
            filters["date_to"],
            socket.assigns.timezone
          )

        filters
        |> Map.put("date_from", date_from)
        |> Map.put("date_to", date_to)
      end

    current_uri =
      build_uri_with_all_params("/search", socket.assigns.url_params, updated_filters)

    socket =
      socket
      |> assign(:filters, updated_filters)
      |> assign(:filter_form, Phoenix.Component.to_form(%{"filters" => updated_filters}))
      |> assign(:active_filter_count, count_active_filters(updated_filters))
      |> assign(:filter_errors, validate_search_filters(updated_filters))
      |> assign(:current_uri, current_uri)
      |> assign(:skip_search, true)

    {:noreply, push_patch(socket, to: current_uri, replace: true)}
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

    {total_count, sort_restricted} = preserve_count_on_cancel(socket)

    {:noreply,
     socket
     |> assign(:search_task_pid, nil)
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
     |> assign(:sort_row_threshold, sort_row_threshold())
     |> assign(:sort_restricted, sort_restricted)
     |> assign(:total_count, total_count)
     |> assign(:chunked_search_active, false)
     |> assign(:whole_set_sort_active, false)
     |> assign(:scan_complete, true)}
  end

  def handle_event("sort", %{"field" => field, "direction" => direction}, socket) do
    Logger.debug("[Search] Sort event received: field=#{field}, direction=#{direction}")
    sort_field = parse_sort_field(field)
    sort_direction = parse_sort_direction(direction)
    Logger.debug("[Search] Parsed sort: field=#{sort_field}, direction=#{sort_direction}")

    if sort_field not in @unrestricted_sort_fields and sort_restricted?(socket) do
      Logger.debug("[Search] Sort blocked: result set too large for non-PK sort")

      {:noreply,
       notify_info(
         socket,
         "Sort by #{field} is disabled for large result sets. Narrow your filters or time range."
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
          socket.assigns.whole_set_sort_active and sort_field in @unrestricted_sort_fields ->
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
    if key not in @tree_dimensions or key in socket.assigns.tree_group_keys do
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
    sort = parse_tree_sort(sort)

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

    expanded =
      if MapSet.member?(expanded, path) do
        MapSet.delete(expanded, path)
      else
        MapSet.put(expanded, path)
      end

    {:noreply,
     socket
     |> assign(:tree_expanded, expanded)
     |> push_view_state_to_url()}
  end

  def handle_event("toggle_tree_exchange", %{"id" => id}, socket) do
    expanded = socket.assigns.tree_expanded_exchanges

    socket =
      if MapSet.member?(expanded, id) do
        # Drop the cached record on collapse so a later re-expand re-fetches —
        # matches the table view, and an exchange expanded while still pending
        # won't be stuck showing its "Pending" snapshot forever.
        socket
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
      |> reinsert_collapsed_row(row_id)

    {:noreply, push_view_state_to_url(socket)}
  end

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

  # Handle replay - opens the Postman-style Replay modal for an exchange
  def handle_event("replay_exchange", %{"request_id" => request_id}, socket) do
    send_update(ReactiveProxyWeb.Components.ReplayModal,
      id: "search-replay-modal",
      open_exchange: request_id,
      current_user: socket.assigns[:current_user],
      tenant_id: socket.assigns[:current_tenant_id],
      # Pass masking config explicitly so the modal never falls back to
      # "unmasked" defaults if the component hasn't retained these assigns.
      masking_enabled: socket.assigns[:masking_enabled],
      mask_headers: socket.assigns[:mask_headers],
      mask_query_params: socket.assigns[:mask_query_params]
    )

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

    {:noreply, push_navigate(socket, to: "/monitor?" <> URI.encode_query(params))}
  end

  # Opens the rule-executions modal for an exchange (Applied Routing Rules "Show")
  def handle_event("show_rule_executions", %{"exchange-id" => exchange_id}, socket) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:current_tenant_id]

    if current_user && tenant_id do
      case load_rule_executions_for_exchange(exchange_id, tenant_id, current_user) do
        {:ok, executions} ->
          {:noreply,
           assign(socket, :rule_executions_modal, %{
             exchange_id: exchange_id,
             executions: executions
           })}

        {:error, error} ->
          Logger.error(
            "Failed to load rule executions for exchange #{exchange_id}: #{inspect(error)}"
          )

          {:noreply, notify_error(socket, "Failed to load rule executions")}
      end
    else
      {:noreply, notify_error(socket, "No tenant associated with current user")}
    end
  end

  def handle_event("close_rule_executions_modal", _params, socket) do
    {:noreply, assign(socket, :rule_executions_modal, nil)}
  end

  # Handle create_mock - opens the editor for a test with type :mock
  def handle_event("create_mock", %{"request_id" => request_id}, socket) do
    {:noreply, open_test_editor(socket, request_id, :mock)}
  end

  # Handle create_spy - opens the editor for a test with type :spy
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    {:noreply, open_test_editor(socket, request_id, :spy)}
  end

  # Handle create_probe - opens the editor for a test with type :probe
  # The button is hidden with probes off; refuse a crafted event too.
  def handle_event("create_probe", %{"request_id" => request_id}, socket) do
    if ReactiveProxy.Features.probes_enabled?() do
      {:noreply, open_test_editor(socket, request_id, :probe)}
    else
      Logger.warning("[SearchLive] Refused create_probe: probes feature is disabled")
      {:noreply, notify_error(socket, "Probes are not enabled")}
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database
    record = find_record_by_id_and_type(record_id, type, socket)

    case record do
      nil ->
        {:noreply, socket}

      %{storage_type: :file, body_file_path: file_path, content_type: content_type}
      when is_binary(file_path) ->
        # File-stored body - read from disk
        case File.read(file_path) do
          {:ok, content} ->
            # Use the actual filename from disk
            filename = Path.basename(file_path)

            socket =
              socket
              |> push_event("download", %{
                "content" => Base.encode64(content),
                "filename" => filename,
                "content_type" => content_type || "application/octet-stream"
              })

            {:noreply, socket}

          {:error, reason} ->
            Logger.error("[Search] Failed to read body file #{file_path}: #{inspect(reason)}")
            socket = notify_error(socket, "Failed to read body file from disk")
            {:noreply, socket}
        end

      %{storage_type: storage_type}
      when storage_type in [:inline_text, :inline_binary] ->
        # Inline content doesn't have download support in the UI
        socket = notify_error(socket, "Download not available for inline content")
        {:noreply, socket}

      _ ->
        socket = notify_error(socket, "Cannot download body content")
        {:noreply, socket}
    end
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]

    if current_tenant do
      case Settings.add_host_to_ignore_list(current_tenant.id, url, current_user) do
        {:ok, _tenant} ->
          # Extract host for notification message
          host =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> host
              _ -> url
            end

          {:noreply, notify_success(socket, "Added #{host} to ignore list")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Host is already in the ignore list")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Unable to extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add host to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update ignore list")}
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
          domain =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> Settings.extract_top_domain(host)
              _ -> url
            end

          {:noreply, notify_success(socket, "Added domain #{domain} to ignore list")}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Domain is already in the ignore list")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Unable to extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "[Search] Failed to add domain to ignore list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update ignore list")}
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

  @palette_events ~w[switch_search_tab switch_timeline_graph advanced_search clear_advanced_query
                     add_condition add_group new_search show_save_dialog show_load_dialog
                     cancel_search search clear_filters palette_set_time_range]

  def handle_event("palette_set_time_range", %{"time_range" => value}, socket) do
    updated_filters =
      socket.assigns.filters
      |> Map.put("time_range", value)
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")

    socket =
      socket
      |> assign(:filters, updated_filters)
      |> assign(:filter_form, Phoenix.Component.to_form(%{"filters" => updated_filters}))
      |> assign(:skip_search, true)

    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("switch_search_tab", %{"mode" => mode}, socket) do
    # Don't pre-assign search_mode — handle_params compares the URL's search_tab
    # against socket.assigns.search_mode to detect a mode change and trigger a
    # data reload. Pre-assigning would hide the change and the stream would not
    # be reset, leaving already-expanded rows rendered with the previous mode's
    # show_filter_buttons value (e.g. magnifier +/- buttons stay hidden after
    # switching to Advanced search).
    {:noreply, push_patch(socket, to: build_search_url(socket, %{"search_tab" => mode}))}
  end

  def handle_event("toggle_search_mode", _, socket) do
    new_mode = if socket.assigns.search_mode == "simple", do: "advanced", else: "simple"
    {:noreply, push_patch(socket, to: build_search_url(socket, %{"search_tab" => new_mode}))}
  end

  def handle_event("add_condition", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_condition(query, path)
    socket = socket |> assign_query_structure(updated_query) |> assign(:focus_new_condition, true)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_condition", %{"path" => path, "index" => index_str}, socket) do
    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.remove_condition(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_field", params, socket) do
    path = params["path"]
    index_str = params["index"]
    field = params["field"] || ""

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.update_condition_field(query, path, index, field)

    Logger.debug("[Search] Updated query structure after field change: #{inspect(updated_query)}")

    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("update_condition_operator", params, socket) do
    path = params["path"]
    index_str = params["index"]
    operator = params["operator"] || ""

    query = socket.assigns.query_structure
    index = SafeParams.to_index(index_str)
    updated_query = QueryHelper.update_condition_operator(query, path, index, operator)

    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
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
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_combinator", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_combinator(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_not", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_not(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_condition_enabled", %{"path" => path, "index" => index_str}, socket) do
    index = SafeParams.to_index(index_str)
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_condition_enabled(query, path, index)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("toggle_group_enabled", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.toggle_group_enabled(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("add_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.add_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("remove_group", %{"path" => path}, socket) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.remove_group(query, path)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  def handle_event("clear_advanced_query", _, socket) do
    socket = assign_query_structure(socket, QueryHelper.default_query())
    path = build_search_url(socket)
    socket = assign(socket, :current_uri, path)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event(
        "reorder_condition",
        %{"path" => path, "from_index" => from_idx, "to_index" => to_idx},
        socket
      ) do
    query = socket.assigns.query_structure
    updated_query = QueryHelper.reorder_condition(query, path, from_idx, to_idx)
    socket = assign_query_structure(socket, updated_query)
    {:noreply, push_patch(socket, to: build_search_url(socket))}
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
    {:noreply, push_patch(socket, to: build_search_url(socket))}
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

      {:noreply, push_patch(socket, to: build_search_url(socket))}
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

    {:noreply, push_patch(socket, to: build_search_url(socket))}
  end

  # Prevent form submission for select/dropdown forms (do nothing, just prevent default)
  def handle_event("prevent_submit", _params, socket) do
    {:noreply, socket}
  end

  def handle_event("toggle_simple_search", _params, socket) do
    new_collapsed = !socket.assigns.search_filters_collapsed
    socket = assign(socket, :search_filters_collapsed, new_collapsed)
    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
  end

  def handle_event("toggle_advanced_search", _params, socket) do
    new_collapsed = !socket.assigns.search_filters_collapsed
    socket = assign(socket, :search_filters_collapsed, new_collapsed)
    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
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
          load_timeline_data(socket, tenant_id, date_range)
        else
          socket
        end
      end

    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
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
          load_timeline_data(socket, tenant_id, date_range)
        else
          socket
        end
      end

    {:noreply, push_patch(socket, to: build_search_url(socket), replace: true)}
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
       |> push_patch(to: path)}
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
         |> push_patch(to: build_uri_with_all_params("/search", new_params, %{}))}

      [] ->
        {:noreply, socket}
    end
  end

  def handle_event("timeline_reset_zoom", _params, socket) do
    # Reset to default time range (e.g., last 5 minutes)
    filters =
      socket.assigns.filters
      |> Map.put("time_range", "5")
      |> Map.put("date_from", "")
      |> Map.put("date_to", "")

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:skip_search, true)

    # Build new URL and patch
    path = build_search_url(socket)
    {:noreply, push_patch(socket, to: path)}
  end

  def handle_event("switch_timeline_graph", %{"graph" => graph_type}, socket) do
    # Validate graph type
    valid_types = ["requests", "status_codes", "response_time", "body_size"]

    if graph_type in valid_types and graph_type != socket.assigns.timeline_graph do
      # Do NOT pre-assign timeline_graph here — handle_params compares
      # params["timeline_graph"] against socket.assigns.timeline_graph to detect
      # the change. Pre-assigning makes them equal and suppresses the reload.
      {:noreply,
       push_patch(socket, to: build_search_url(socket, %{"timeline_graph" => graph_type}))}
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
     |> push_patch(to: path)}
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

  def handle_event("save_search", params, socket) do
    %{"name" => name, "description" => description} = params
    shared = params["shared"] == "true"
    tenant_id = socket.assigns.current_tenant_id
    user_id = socket.assigns.current_user.id

    result =
      if socket.assigns.current_saved_search do
        # Update existing search - don't include tenant_id or user_id
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: socket.assigns.search_mode,
          simple_query: nil,
          shared: shared
        }

        SavedSearch.update(socket.assigns.current_saved_search, attrs,
          actor: socket.assigns.current_user,
          tenant: tenant_id
        )
      else
        # Create new search - include tenant_id and user_id
        attrs = %{
          name: name,
          description: description,
          query_structure: socket.assigns.query_structure,
          search_mode: socket.assigns.search_mode,
          simple_query: nil,
          tenant_id: tenant_id,
          user_id: user_id,
          shared: shared
        }

        SavedSearch.create(attrs, actor: socket.assigns.current_user, tenant: tenant_id)
      end

    case result do
      {:ok, saved_search} ->
        # Reload saved searches list
        saved_searches = load_saved_searches(tenant_id, socket.assigns.current_user)

        socket =
          socket
          |> assign(:saved_searches, saved_searches)
          |> assign(:current_saved_search, saved_search)
          |> assign(:query_modified, false)
          |> assign(:show_save_dialog, false)
          |> notify_info("Search saved successfully!")

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to save search: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to save search")

        {:noreply, socket}
    end
  end

  def handle_event("load_search", %{"id" => id}, socket) do
    case Ash.get(SavedSearch, id,
           actor: socket.assigns.current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        # Loading a saved search is a new search — clear expansion state before
        # building the URL so the pushed params don't carry it over.
        socket = reset_view_state(socket)

        # Build URL with the loaded search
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
          |> push_patch(to: url)

        {:noreply, socket}

      {:error, error} ->
        Logger.error("Failed to load search: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to load search")

        {:noreply, socket}
    end
  end

  def handle_event("delete_search", %{"id" => id}, socket) do
    current_user = socket.assigns.current_user

    case Ash.get(SavedSearch, id,
           actor: current_user,
           tenant: socket.assigns.current_tenant_id
         ) do
      {:ok, saved_search} ->
        case SavedSearch.destroy(saved_search,
               actor: current_user,
               tenant: socket.assigns.current_tenant_id
             ) do
          :ok ->
            # Reload saved searches list
            saved_searches =
              load_saved_searches(
                socket.assigns.current_tenant_id,
                socket.assigns.current_user
              )

            # Clear current_saved_search if it was the one deleted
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

          {:error, error} ->
            Logger.error("Failed to delete search: #{inspect(error)}")

            socket =
              socket
              |> notify_error("Failed to delete search")

            {:noreply, socket}
        end

      {:error, error} ->
        Logger.error("Failed to find search to delete: #{inspect(error)}")

        socket =
          socket
          |> notify_error("Failed to find search")

        {:noreply, socket}
    end
  end

  def handle_event("new_search", _, socket) do
    socket =
      socket
      |> assign(:current_saved_search, nil)
      |> assign(:query_modified, false)
      |> assign(:query_structure, QueryHelper.default_query())
      |> push_patch(to: build_search_url(socket))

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
  # columns, so it needs the whole exchange — not the flattened single-body map
  # `find_record_by_id_and_type/3` builds for downloads. Handing it that map
  # made every lookup miss its keys and return {:ok, :empty, ""}, so Prettify
  # pushed no event and the button sat there doing nothing.
  defp body_content_for_display(socket, body_id, record_id) do
    tenant_id = socket.assigns.current_user.current_tenant_id

    with body_type when is_binary(body_type) <- body_type_from_id(body_id),
         {:ok, exchange} <- get_exchange_from_db(record_id, socket) do
      ReactiveProxy.DataMasker.get_displayable_body_content(exchange, tenant_id, body_type)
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

  defp parse_sort_field(nil), do: :id
  defp parse_sort_field(""), do: :id

  defp parse_sort_field(field) when is_binary(field) do
    field_atom = String.to_existing_atom(field)

    if field_atom in @sort_fields do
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

  # Read directly from the assign so UI lock icons and sort event enforcement are always
  # consistent. Deriving from total_count could diverge: when there's no date range,
  # total_count is inferred from the page sample (≤ 20) which is always below the
  # threshold, but sort_restricted stays true because the full table size is unknown.
  defp sort_restricted?(socket), do: socket.assigns.sort_restricted

  # Terminate in-flight search/timeline tasks so they release DB connections immediately.
  defp terminate_search_tasks(socket) do
    if pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
    end

    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
    end
  end

  defp cancel_search_timers(socket) do
    if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)
  end

  # Preserve total_count and sort_restricted where possible on cancel:
  # - Fully loaded: use the final count and real sort state.
  # - Still loading but partial data: use accumulated count (better than nil).
  # - No data loaded yet: reset to nil / conservatively restricted.
  defp preserve_count_on_cancel(socket) do
    cond do
      is_integer(socket.assigns.total_count) and not socket.assigns.timeline_loading ->
        {socket.assigns.total_count, sort_restricted?(socket)}

      socket.assigns.timeline_count_accumulator > 0 ->
        {socket.assigns.timeline_count_accumulator, sort_restricted?(socket)}

      socket.assigns.chunked_search_active and socket.assigns.accumulated_count > 0 ->
        {socket.assigns.accumulated_count, true}

      true ->
        {nil, true}
    end
  end

  @impl true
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
  # Fires after @timeline_timeout_ms; ref check ensures stale watchdogs are ignored.
  def handle_info({:timeline_load_timeout, ref}, socket) do
    if ref == socket.assigns.timeline_load_ref and socket.assigns.timeline_loading do
      Logger.warning("[Timeline] Loading timed out after #{@timeline_timeout_ms}ms")

      # Terminate the in-flight task so it releases its DB connection immediately.
      if pid = socket.assigns.timeline_task_pid do
        Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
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
       |> assign(:total_count, nil)}
    else
      {:noreply, socket}
    end
  end

  # Watchdog for async search task — resets loading state if the DB query stalls past timeout
  def handle_info({:search_timeout, ref}, socket) do
    if ref == socket.assigns.search_ref do
      Logger.error("[Search] Search timed out after #{@search_timeout_ms}ms")

      # Terminate the stale task so it releases its DB connection immediately.
      if pid = socket.assigns.search_task_pid do
        Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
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
        Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, old_pid)
      end

      assigns_snapshot = %{
        sort_restricted: true,
        sort_field: :requested_at,
        sort_direction: :desc
      }

      start_result =
        Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fn ->
          start_time = System.monotonic_time(:millisecond)

          # Compute just the lower boundary for THIS chunk (one query, fast)
          chunk_lower = find_chunk_lower_boundary(tenant_id, from_date, chunk_upper, chunk_size)
          is_last_chunk = chunk_lower == nil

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
                @chunk_result_limit,
                0
              )
            rescue
              e ->
                Logger.error("[Search] Chunk task exception: #{Exception.message(e)}")
                {[], Exception.message(e)}
            end

          elapsed_ms = System.monotonic_time(:millisecond) - start_time

          send(
            lv_pid,
            {:chunk_result, ref, result, chunk_index, chunk_size, elapsed_ms, chunk_lower,
             is_last_chunk, query, tenant_id, current_user}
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

  # Handle chunk result — each chunk sends back its lower boundary, timing, and whether it's the last
  def handle_info(
        {:chunk_result, ref, result, chunk_index, chunk_size, elapsed_ms, chunk_lower,
         is_last_chunk, query, tenant_id, current_user},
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
          chunk_lower,
          is_last_chunk,
          query,
          tenant_id,
          current_user
        )
      end
    end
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
      {:noreply,
       socket
       |> load_and_filter_data(skip_timeline: true)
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
    {:noreply, push_patch(socket, to: build_search_url(socket))}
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

  def handle_info({:load_saved_search, saved_search}, socket) do
    # New search — clear expansion state before building the URL (see load_search).
    socket = reset_view_state(socket)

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
      |> push_patch(to: url)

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
      |> push_patch(to: build_search_url(socket))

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
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
    end

    if pid = socket.assigns[:timeline_task_pid] do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
    end

    if ref = socket.assigns[:search_timeout_ref], do: Process.cancel_timer(ref)
    if ref = socket.assigns[:timeline_timeout_ref], do: Process.cancel_timer(ref)

    :ok
  end

  defp handle_successful_chunk(
         socket,
         ref,
         raw_exchanges,
         chunk_index,
         chunk_size,
         elapsed_ms,
         chunk_lower,
         is_last_chunk,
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
        Process.send_after(self(), {:search_timeout, ref}, @search_timeout_ms)
      )

    # Take up to @chunk_result_limit results from this chunk
    chunk_results = Enum.take(raw_exchanges, @chunk_result_limit)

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
    # millisecond the previous chunk stopped short of.
    accumulated =
      (socket.assigns.accumulated_results ++ chunk_results) |> Enum.uniq_by(& &1.id)

    accumulated_capped = length(accumulated) > @max_accumulated_results
    accumulated = Enum.take(accumulated, @max_accumulated_results)

    # Track approximate rows scanned (chunk_size is the time window, not exact row count)
    rows_scanned = socket.assigns.rows_scanned + chunk_size

    # Adapt chunk size based on how long this chunk took
    next_chunk_size = adapt_chunk_size(chunk_size, elapsed_ms)

    Logger.info(
      "[Search] Chunk #{chunk_index + 1} (#{chunk_size} rows, #{elapsed_ms}ms): " <>
        "found #{length(chunk_results)} matches, #{length(accumulated)} total, ~#{rows_scanned} rows scanned" <>
        if(next_chunk_size != chunk_size,
          do: ", next chunk: #{next_chunk_size}",
          else: ""
        ) <>
        if(is_last_chunk, do: " (last chunk)", else: "")
    )

    per_page = page_size(socket)
    current_page = socket.assigns.current_page

    # Set next_chunk_upper to this chunk's lower boundary (for the next chunk)
    socket =
      socket
      |> assign(:accumulated_results, accumulated)
      |> assign(:accumulated_count, length(accumulated))
      |> assign(:rows_scanned, rows_scanned)
      |> assign(:search_task_pid, nil)
      |> assign(:current_chunk_index, chunk_index + 1)
      |> assign(:next_chunk_upper, chunk_lower)
      |> assign(:current_chunk_size, next_chunk_size)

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
      # set, so any column sort over it is exact; a capped one does not.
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

        # The page is on screen — the stats can have the database now.
        # Nothing is in flight while paused: a resume mints its own ref, so
        # the ref is cleared here like every other settled state.
        {:noreply,
         socket
         |> assign(:search_loading, false)
         |> assign(:search_ref, nil)
         |> assign(:search_timeout_ref, nil)
         |> finish_search_timing()
         |> start_pending_timeline()
         |> assign(:has_more_pages, true)}
      else
        # Continue to next chunk
        send(self(), {:search_next_chunk, ref, query, tenant_id, current_user})
        {:noreply, assign(socket, :has_more_pages, has_more)}
      end
    end
  end

  defp finish_chunked_search(socket) do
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

    assign(socket, :total_count, length(accumulated))
  end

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
      if chunk_to do
        to_id = UUIDv7.upper_bound(chunk_to)
        filter(q, id <= ^to_id)
      else
        q
      end
    end)
  end

  defp handle_timeline_batch(socket, request, continuation, is_first, graph_type) do
    # Spawn a background Task for DB queries — keeps the LiveView free while batches load.
    # Each task runs @timeline_batch_size sequential bucket queries to amortise the
    # send→handle_info round-trip overhead without losing progressive chart updates.
    lv_pid = self()

    case Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fn ->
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
        {:noreply, assign(socket, :timeline_task_pid, task_pid)}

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
        case load_timeline_batch_for_graph(graph_type, request, cont) do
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
         |> notify_warning("Timeline query failed.")
         |> push_event("timeline:error", %{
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
    now_restricted = running_count > socket.assigns.sort_row_threshold
    mode = if is_first, do: "replace", else: "append"
    formatted = format_timeline_buckets(graph_type, buckets)

    Logger.debug(
      "[Timeline] batch finished: #{length(buckets)} buckets, has_more=#{next_continuation != nil}"
    )

    # Describes this load only: the first batch starts it afresh, later ones
    # add to it. OR'd across loads, a load that found nothing inherited the
    # previous one's `true`, and the "no data" overlay and the chart hook, which
    # both read it, then showed an empty chart instead of the overlay.
    has_data = buckets != [] or (not is_first and socket.assigns.timeline_has_data)

    socket
    |> assign(:timeline_has_data, has_data)
    |> assign(:timeline_count_accumulator, running_count)
    # Keep :loading until at least one non-empty bucket arrives — avoids flashing
    # "Showing 5 of 0 results" when the most recent buckets are empty and older
    # buckets (with the actual data) haven't loaded yet. For a truly empty result
    # set (0 exchanges), total_count stays :loading (showing "…") throughout all
    # intermediate batches and is finalized to 0 only when the last batch arrives.
    |> assign(:total_count, if(running_count > 0, do: running_count, else: :loading))
    |> assign(:sort_restricted, now_restricted)
    |> push_event("timeline:data", %{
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

  # Terminate stale tasks and force re-query when the result set crosses the sort threshold.
  defp maybe_activate_sort_restriction(socket, was_restricted) do
    now_restricted = socket.assigns.sort_restricted

    if now_restricted and not was_restricted and
         socket.assigns.sort_field not in @unrestricted_sort_fields do
      running_count = socket.assigns.timeline_count_accumulator

      Logger.info(
        "[Search] Sort restriction activated (#{running_count} > #{socket.assigns.sort_row_threshold}), resetting to id"
      )

      if pid = socket.assigns.search_task_pid do
        Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
      end

      # Cancel the stale search watchdog — its ref is about to be rotated, so it
      # would fire and be ignored anyway, but cancelling avoids mailbox noise.
      if ref = socket.assigns.search_timeout_ref, do: Process.cancel_timer(ref)

      # Note: timeline_load_ref is intentionally NOT rotated here — the timeline must
      # continue loading so sort_restricted is eventually finalized. Rotating the ref
      # would orphan in-flight tasks and leave timeline_loading: true for up to 90s.

      send(self(), :force_pk_sort_requery)

      socket
      |> assign(:search_task_pid, nil)
      |> assign(:search_timeout_ref, nil)
      # timeline_task_pid is nilled by apply_timeline_batch_result immediately after
      # this function returns (before the next {:load_timeline_batch} send), so a
      # cancel_search arriving in that window will see nil and skip terminate_child.
      |> assign(:sort_field, :requested_at)
      |> assign(:sort_direction, :desc)
      |> assign(:current_page, 1)
      |> assign(:search_ref, {:pk_sort_reset, make_ref()})
      |> assign(:search_loading, false)
      |> notify_info("Sort reset to Timestamp — result set too large for column sorting.")
    else
      socket
    end
  end

  # Load batch for specific graph type
  defp load_timeline_batch_for_graph("requests", request, continuation) do
    Timeline.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("status_codes", request, continuation) do
    alias ReactiveProxy.Search.TimelineStatusCodes
    TimelineStatusCodes.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("response_time", request, continuation) do
    alias ReactiveProxy.Search.TimelineResponseTime
    TimelineResponseTime.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph("body_size", request, continuation) do
    alias ReactiveProxy.Search.TimelineBodySize
    TimelineBodySize.load_timeline_batch(request, continuation)
  end

  defp load_timeline_batch_for_graph(unknown, _request, _continuation) do
    {:error, "unsupported graph type: #{inspect(unknown)}"}
  end

  # Format buckets for JS based on graph type
  defp format_timeline_buckets("requests", buckets) do
    Enum.map(buckets, fn b ->
      %{t: DateTime.to_iso8601(b.bucket_start), count: b.count}
    end)
  end

  defp format_timeline_buckets("status_codes", buckets) do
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

  defp format_timeline_buckets("response_time", buckets) do
    # Convert from milliseconds (DB) to microseconds (JS formatMicroseconds expects μs)
    Enum.map(buckets, fn b ->
      %{
        t: DateTime.to_iso8601(b.bucket_start),
        avg: Map.get(b, :avg_response_time, 0) * 1000,
        p95: Map.get(b, :p95_response_time, 0) * 1000,
        max: Map.get(b, :max_response_time, 0) * 1000
      }
    end)
  end

  defp format_timeline_buckets("body_size", buckets) do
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

  defp format_timeline_buckets(_unknown, buckets) do
    format_timeline_buckets("requests", buckets)
  end

  # The row menu opens the test editor on a test seeded from this exchange, and
  # creates nothing — the same route the monitor's HTTP tab takes, so a click
  # here and a click there land on the same screen with the same seed.
  defp open_test_editor(socket, request_id, test_type) do
    return_to = socket.assigns[:current_uri] || ~p"/search"

    push_navigate(socket,
      to: ~p"/tests/new?type=#{test_type}&from_exchange=#{request_id}&return_to=#{return_to}"
    )
  end

  defp load_and_filter_data(socket, opts \\ []) do
    skip_timeline = Keyword.get(opts, :skip_timeline, false)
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
        assign(socket, :timeline_load_ref, make_ref())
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
      sort_direction: socket.assigns.sort_direction
    }

    if old_pid = socket.assigns.search_task_pid do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, old_pid)
    end

    start_result =
      Task.Supervisor.start_child(ReactiveProxy.TaskSupervisor, fn ->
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
          Process.send_after(lv_pid, {:search_timeout, search_ref}, @search_timeout_ms)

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
  # Returns nil if fewer than chunk_size rows remain (this is the last chunk).
  defp find_chunk_lower_boundary(tenant_id, from_date, chunk_upper, chunk_size) do
    import Ecto.Query

    case Ecto.UUID.dump(tenant_id) do
      {:ok, tenant_uuid} ->
        upper_id = UUIDv7.upper_bound(chunk_upper)

        query =
          from(e in "http_exchanges",
            where: e.tenant_id == ^tenant_uuid,
            where: e.id <= type(^upper_id, :binary_id),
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
          if from_date do
            from_id = UUIDv7.from_datetime(from_date)
            from(e in query, where: e.id >= type(^from_id, :binary_id))
          else
            query
          end

        case search_repo().one(query, timeout: 30_000) do
          nil ->
            nil

          id when is_binary(id) ->
            case UUIDv7.to_datetime(id) do
              {:ok, dt} ->
                dt

              # As in `ScanCap`: this fired on every call until the projection
              # above carried `type/2`, and should now never fire. A stray one
              # silently downgrades the scan to a single unbounded chunk, so
              # it is worth a line.
              {:error, reason} ->
                Logger.warning(
                  "[Search] Chunk boundary id #{inspect(id)} did not decode " <>
                    "(#{inspect(reason)}); treating this as the last chunk"
                )

                nil
            end
        end

      :error ->
        Logger.warning(
          "[Search] Invalid tenant_id in find_chunk_lower_boundary, treating as last chunk"
        )

        nil
    end
  rescue
    e ->
      Logger.warning("[Search] Boundary query failed: #{Exception.message(e)}")
      # Treat as last chunk — scan everything remaining
      nil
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
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, old_pid)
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
      |> assign(:search_loading, true)
      |> assign(:search_ref, search_ref)
      |> assign(:search_task_pid, nil)
      |> assign(
        :search_timeout_ref,
        Process.send_after(self(), {:search_timeout, search_ref}, @search_timeout_ms)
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
  # inherent to chunked search; the status line's "rows scanned so far"
  # surfaces it, and a small set gets a whole-set sort (run_whole_set_sort/1).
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
  defp accumulated_sort_key(:requested_at, exchange) do
    case exchange.requested_at do
      nil -> {1, nil}
      dt -> {0, DateTime.to_unix(dt, :microsecond)}
    end
  end

  defp accumulated_sort_key(field, exchange) do
    case Map.get(exchange, field) do
      nil -> {1, nil}
      value -> {0, value}
    end
  end

  # Enforce PK sort when restricted, regardless of what sort_field says. Shared
  # by the SQL query and the in-memory chunked sort so the two cannot drift.
  defp effective_sort(assigns) do
    if assigns.sort_restricted and assigns.sort_field not in @unrestricted_sort_fields do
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
  # query — but only when the timeline's count has shown the set to be under
  # the sort threshold, the same gate that locks the column headers. A sort
  # chosen before the count lands is applied to the accumulation meanwhile and
  # re-run over the whole set when the count arrives; a count over the
  # threshold resets the sort to Timestamp instead (maybe_activate_sort_restriction).
  defp whole_set_sort_wanted?(assigns) do
    assigns.chunked_search_active and not assigns.whole_set_sort_active and
      assigns.sort_field not in @unrestricted_sort_fields and
      not assigns.scan_exhausted and not assigns.sort_restricted and
      is_integer(assigns.total_count) and not assigns.timeline_loading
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
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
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
      "[Search] Whole-set sort by #{socket.assigns.sort_field} over #{socket.assigns.total_count} rows"
    )

    # The paused scan's state is kept: returning to Timestamp pages from the
    # accumulation again and can resume the scan.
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

  # -- Search timing (wall clock, shown next to the result count) --

  # No search ran (e.g. the query failed to build), so the previous search's
  # duration must not stay on the badge next to the new error.
  defp reset_search_timing(socket) do
    socket
    |> assign(:search_started_at, nil)
    |> assign(:search_elapsed_ms, nil)
  end

  defp start_search_timing(socket) do
    socket
    |> assign(:search_started_at, System.monotonic_time(:millisecond))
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

  defp build_search_query(assigns, date_range) do
    # Every search honours the tenant's masking from here on (see
    # QueryBuilder.gate_masked_search/2); the timeline gates its Ecto copies
    # of the same filters in apply_simple_filters_to_ecto/3.
    base_query =
      QueryBuilder.gate_masked_search(ReactiveProxy.Proxy.HttpExchange, get_tenant_id(assigns))

    case assigns.search_mode do
      "advanced" -> build_advanced_query(base_query, assigns.query_structure, date_range)
      "simple" -> {build_filtered_query(base_query, assigns.filters, date_range), nil}
    end
  end

  defp build_advanced_query(base_query, query_structure, date_range) do
    Logger.debug("[Search] Building advanced query from structure: #{inspect(query_structure)}")

    case QueryBuilder.build_query(base_query, query_structure) do
      {:ok, query} ->
        Logger.debug("[Search] Advanced query built successfully")
        # Apply select to avoid loading large body/header fields
        query =
          query
          |> Ash.Query.select(@table_display_fields)
          |> apply_date_range_to_query(date_range)

        {query, nil}

      {:error, error} ->
        Logger.error("[Search] Advanced query build failed: #{inspect(error)}")
        {Ash.Query.new(base_query), error}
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

  defp load_exchanges(query, assigns, current_user, tenant_id, per_page, offset, opts \\ []) do
    # Fetch one extra row to detect whether more pages exist (sentinel row pattern)
    paginated_query =
      query
      |> build_paginated_query(assigns, per_page + 1, offset)
      # Route through SearchRepo (separate pool, 30s statement_timeout)
      |> Ash.Query.set_context(%{data_layer: %{repo: search_repo()}})

    # Ash timeout should exceed SearchRepo's 30s statement_timeout so PostgreSQL
    # cancels the query gracefully before Ash kills the Task.
    timeout = Keyword.get(opts, :timeout, 35_000)

    case Ash.read(paginated_query, actor: current_user, tenant: tenant_id, timeout: timeout) do
      {:ok, results} ->
        {prepare_exchanges(results), nil}

      {:error, error} ->
        Logger.error("[Search] Failed to load requests: #{inspect(error)}")
        {[], error}
    end
  end

  defp build_paginated_query(query, assigns, per_page, offset) do
    {sort_field, sort_direction} = effective_sort(assigns)

    Logger.debug("[Search] Applying sort: field=#{sort_field}, direction=#{sort_direction}")

    query
    |> Ash.Query.sort([{sort_field, sort_direction}, {:id, :desc}])
    |> Ash.Query.limit(per_page)
    |> Ash.Query.offset(offset)
    |> Ash.Query.load([
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      proxy_user:
        Ash.Query.select(ReactiveProxy.Accounts.ProxyUser, [:id, :username, :display_name])
    ])
  end

  defp prepare_exchanges(results) do
    Enum.map(results, fn exchange ->
      exchange
      |> Map.put(:proxy_user_name, get_proxy_user_name(exchange))
      |> Map.put(:expanded, false)
    end)
  end

  defp log_search_results(exchanges, current_page, assigns) do
    first_results =
      exchanges
      |> Enum.take(3)
      |> Enum.map(fn e ->
        %{
          id: String.slice(e.id, 0, 8),
          requested_at: e.requested_at,
          method: e.method,
          status: e.status_code
        }
      end)

    Logger.debug(
      "[Search] Loaded #{length(exchanges)} exchanges for page #{current_page}, sort: #{assigns.sort_field}/#{assigns.sort_direction}, first 3: #{inspect(first_results)}"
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
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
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
    |> assign(:total_count, 0)
  end

  defp clear_timeline_data(socket) do
    # Terminate the in-flight task (if any) so it releases its DB connection immediately.
    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
    end

    # Cancel the watchdog timer so it doesn't deliver a stale message.
    if ref = socket.assigns.timeline_timeout_ref, do: Process.cancel_timer(ref)

    # sort_restricted stays true: without a date range we cannot count rows, so we
    # keep the restriction on conservatively rather than allow a costly full-table sort.
    socket
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_loading, false)
    |> assign(:timeline_task_pid, nil)
    |> assign(:timeline_timeout_ref, nil)
    |> assign(:timeline_pending_request, nil)
    |> assign(:timeline_started_at, nil)
    |> assign(:timeline_elapsed_ms, nil)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:sort_restricted, true)
    |> assign(:total_count, nil)
  end

  # Build a filtered query with all search filters applied at the database level
  defp build_filtered_query(base_query, filters, date_range) do
    import Ash.Query
    alias ReactiveProxy.Search.QueryBuilder

    # Add fields needed for filtering (only when filter requires scanning body/headers)
    fields =
      if needs_extra_fields_for_filters?(filters) do
        @table_display_fields ++
          [
            :request_headers,
            :response_headers,
            :query_params,
            :request_text_body,
            :response_text_body
          ]
      else
        @table_display_fields
      end

    base_query
    |> apply_date_filter(date_range)
    |> select(fields)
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
  end

  # Check if any filter needs extra fields to be loaded
  defp needs_extra_fields_for_filters?(filters) do
    filters["headers"] not in [nil, ""] or
      filters["query_params"] not in [nil, ""] or
      filters["body"] not in [nil, ""]
  end

  defp get_proxy_user_name(exchange) do
    case exchange.proxy_user do
      %{display_name: display_name} when is_binary(display_name) -> display_name
      %{username: username} when is_binary(username) -> username
      _ -> "Unknown"
    end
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
        # Calculate relative time range; fall back to no-filter for unrecognised values
        # (e.g. stale bookmarks from a removed "All Time" option).
        # `UUIDv7.now/0`, not `DateTime.utc_now/0`: the range becomes id
        # bounds, and the ids are minted from Erlang system time.
        now = UUIDv7.now()

        case calculate_relative_time(now, time_range) do
          nil ->
            Logger.warning(
              "[Search] Unrecognised time_range #{inspect(time_range)}, falling back to no date filter"
            )

            {nil, nil}

          from_date ->
            {from_date, now}
        end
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
  defp calculate_relative_time(now, time_range) when is_binary(time_range) do
    case Integer.parse(time_range) do
      {minutes, ""} when minutes > 0 ->
        DateTime.add(now, -minutes * 60, :second)

      _ ->
        nil
    end
  end

  defp calculate_relative_time(_now, _time_range), do: nil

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

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} -> methods != nil and methods != []
      {"row_limit", _} -> false
      # Time range controls are not search filters
      {"time_range", _} -> false
      {"date_from", _} -> false
      {"date_to", _} -> false
      {_, value} -> value != nil and value != ""
    end)
  end

  # Helper function to find record by ID and type
  defp find_record_by_id_and_type(record_id, type, socket) do
    # Get tenant from socket if provided, otherwise skip tenant filtering
    # This is used for body display which may not always have socket context
    current_tenant = if socket, do: socket.assigns[:current_tenant], else: nil
    tenant_id = if current_tenant, do: current_tenant.id, else: nil
    current_user = if socket, do: socket.assigns[:current_user], else: nil

    opts =
      if tenant_id do
        [actor: current_user, tenant: tenant_id]
      else
        # Fall back to SystemActor when there's no user context (e.g., system-level operations)
        [actor: ReactiveProxy.SystemActor.new()]
      end

    case ReactiveProxy.Proxy.HttpExchange |> Ash.get(record_id, opts) do
      {:ok, exchange} ->
        # Return the appropriate part based on type
        case type do
          "probe" ->
            %{
              id: exchange.id,
              text_body: exchange.request_text_body,
              binary_body: exchange.request_binary_body,
              body_file_path: exchange.request_body_file_path,
              content_type: exchange.request_content_type,
              body_size: exchange.request_body_size,
              storage_type: exchange.request_storage_type,
              is_truncated: exchange.request_is_truncated
            }

          "response" ->
            %{
              id: exchange.id,
              text_body: exchange.response_text_body,
              binary_body: exchange.response_binary_body,
              body_file_path: exchange.response_body_file_path,
              content_type: exchange.response_content_type,
              body_size: exchange.response_body_size,
              storage_type: exchange.response_storage_type,
              is_truncated: exchange.response_is_truncated
            }

          _ ->
            nil
        end

      _ ->
        nil
    end
  end

  # Helper to get an exchange from the database
  defp get_exchange_from_db(exchange_id, socket) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Single query with preload instead of two separate queries
    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id,
           load: [:proxy_user]
         ) do
      {:ok, exchange} ->
        # Return the flat exchange structure directly
        {:ok, exchange}

      _ ->
        {:error, :not_found}
    end
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, exchange_id) do
    case fetch_detailed_exchange(socket, exchange_id) do
      {:ok, detailed_exchange} ->
        # Update the stream item with the detailed data
        socket
        |> stream_insert(:http_exchanges, detailed_exchange, limit: @page_size)

      {:error, error} ->
        Logger.warning(
          "[Search] Failed to fetch row details for #{exchange_id}: #{inspect(error)}"
        )

        socket
    end
  end

  # Fetches the full exchange record (bodies/headers loaded) for expanded display.
  # Shared by the table row expansion and the tree leaf expansion.
  defp fetch_detailed_exchange(socket, exchange_id) do
    current_user = socket.assigns[:current_user]
    current_tenant = socket.assigns[:current_tenant]
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Single query with all needed preloads (instead of two separate queries)
    case Ash.get(ReactiveProxy.Proxy.HttpExchange, exchange_id,
           actor: current_user,
           tenant: tenant_id,
           load: [
             :proxy_user,
             :request_text_body,
             :request_binary_body,
             :response_text_body,
             :response_binary_body,
             :request_headers,
             :response_headers,
             :query_params
           ]
         ) do
      {:ok, loaded_exchange} ->
        # Pass the exchange directly, just add expanded state and proxy_user_name
        {:ok,
         loaded_exchange
         |> Map.put(:expanded, true)
         |> Map.put(:proxy_user_name, get_proxy_user_name(loaded_exchange))}

      {:error, error} ->
        {:error, error}
    end
  end

  # Tree leaf expansion: fetch the full record on first expand (list rows lack
  # bodies/headers) and cache it in the tree_exchange_details assign.
  defp maybe_fetch_tree_exchange_details(socket, exchange_id) do
    if Map.has_key?(socket.assigns.tree_exchange_details, exchange_id) do
      socket
    else
      case fetch_detailed_exchange(socket, exchange_id) do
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

  # Canonical list of URL params that map to user-facing filter inputs.
  # This is the single source of truth used both by `load_filters_from_params/2`
  # to seed the filter form AND by `deep_link_params?/1` to decide whether
  # to auto-execute the search on initial mount. Keeping them derived from
  # the same list prevents the two from drifting.
  @filter_keys ~w[id status protocol client_protocol url query_params headers
                  body response_time_min response_time_max request_body_size
                  response_body_size connection_id]

  # `methods` is a separate key because it parses into a list rather than
  # a string. Treated as a filter for both purposes below.
  @deep_link_keys ["advanced_query", "methods" | @filter_keys]

  defp deep_link_without_time_range?(%{"exchange_id" => exchange_id} = params)
       when is_binary(exchange_id) and exchange_id != "" do
    params["time_range"] in [nil, ""]
  end

  defp deep_link_without_time_range?(_params), do: false

  defp normalize_exchange_id_param(%{"exchange_id" => exchange_id} = params, timezone)
       when is_binary(exchange_id) and exchange_id != "" do
    # Consume the alias: once folded into `id` it must not survive in
    # url_params, or every later URL rewrite (Clear, emptying the field) would
    # carry it along and this clause would silently re-apply the filter.
    params =
      params
      |> Map.delete("exchange_id")
      |> Map.update("id", exchange_id, fn
        "" -> exchange_id
        id -> id
      end)

    # Deep links carry no time filter, and the session's relative time range
    # (e.g. "Last 1 hour") would hide older exchanges. Exchange ids are UUIDv7,
    # so derive a Custom Range (±1 hour) around the exchange's own timestamp;
    # if the id doesn't carry a v7 timestamp, drop the date filter entirely so
    # the exchange is still found.
    if params["time_range"] in [nil, ""] do
      case uuid_v7_timestamp(exchange_id) do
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
  end

  defp normalize_exchange_id_param(params, _timezone), do: params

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

  defp deep_link_params?(params) do
    Enum.any?(@deep_link_keys, fn key ->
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

  # Load filters from URL params. The scalar filter keys are derived from
  # @filter_keys; `methods` (list-valued) and the non-filter view-state
  # keys (row_limit / time_range / date_from / date_to) are spelled out
  # individually because they need different handling.
  defp load_filters_from_params(params, default_filters) do
    base =
      Map.new(@filter_keys, fn key ->
        {key, get_filter(params, default_filters, key)}
      end)

    Map.merge(base, %{
      "methods" => parse_methods_filter(params, default_filters),
      "row_limit" => get_filter(params, default_filters, "row_limit", "100"),
      "time_range" => get_filter(params, default_filters, "time_range"),
      "date_from" => get_filter(params, default_filters, "date_from"),
      "date_to" => get_filter(params, default_filters, "date_to")
    })
  end

  defp get_filter(params, defaults, key, fallback \\ "") do
    params[key] || defaults[key] || fallback
  end

  defp parse_methods_filter(params, default_filters) do
    cond do
      params["methods[]"] && is_list(params["methods[]"]) ->
        params["methods[]"]

      params["methods"] && is_list(params["methods"]) ->
        params["methods"]

      is_binary(params["methods"]) && params["methods"] != "" ->
        String.split(params["methods"], ",")

      true ->
        default_filters["methods"] || []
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

  # Build search URL with mode and query structure
  defp build_search_url(socket, overrides \\ %{}) do
    # Start with existing URL params to preserve them
    existing_params = socket.assigns[:url_params] || %{}
    search_mode = Map.get(overrides, "search_tab", socket.assigns.search_mode)

    params = %{
      "search_tab" => search_mode,
      "timeline_collapsed" => to_string(socket.assigns.timeline_collapsed),
      "timeline_graph" => Map.get(overrides, "timeline_graph", socket.assigns.timeline_graph),
      "search_filters_collapsed" => to_string(socket.assigns.search_filters_collapsed)
    }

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
  #   preserve_sort_restricted: boolean — when true, keeps the current sort_restricted value
  #   instead of resetting to false. Use for graph-type switches where the result set hasn't
  #   changed and a restriction that is already active should remain active.
  #   deferred: boolean — when true, the chart is initialised and the request is parked in
  #   `timeline_pending_request` instead of being started. A new search uses this so the
  #   per-bucket COUNT queries (which carry the same ILIKE filters as the search) don't
  #   compete with the results query for the SearchRepo pool and disk; the results table
  #   fills first, then start_pending_timeline/1 runs the stats.
  defp load_timeline_data(socket, tenant_id, {from, to}, graph_type, opts) do
    # Build an Ecto query with all current filters applied
    # This ensures timeline matches the search results exactly
    base_query = build_timeline_query(socket, tenant_id, from, to)

    # Calculate resolution upfront so we can immediately initialize the chart
    resolution = Timeline.calculate_resolution(from, to)
    bucket_duration = Timeline.bucket_duration_seconds(resolution)

    # Start async progressive loading - don't block the search results
    # Store the request params for the async handler
    timeline_request = %{
      tenant_id: tenant_id,
      from: from,
      to: to,
      resolution: resolution,
      base_query: base_query,
      graph_type: graph_type,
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
    # per-query timeout (up to @query_timeout ms).
    if pid = socket.assigns.timeline_task_pid do
      Task.Supervisor.terminate_child(ReactiveProxy.TaskSupervisor, pid)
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
    # Cache the threshold once per search so it's consistent across all batches and
    # visible in tests without config manipulation.
    |> assign(:sort_row_threshold, sort_row_threshold())
    |> assign(:total_count, :loading)
    # Start unlocked for new searches — restriction activates via maybe_activate_sort_restriction
    # only if the running count crosses the threshold. Pre-locking causes unnecessary UX flicker.
    # When preserve_sort_restricted is true (graph-type switch), keep the current value so an
    # already-restricted table stays restricted without a brief unlock flash.
    |> assign(
      :sort_restricted,
      Keyword.get(opts, :preserve_sort_restricted, false)
    )
    |> push_event("timeline:init", %{
      graph_type: graph_type,
      resolution: to_string(resolution),
      bucket_duration_seconds: bucket_duration,
      from: DateTime.to_iso8601(from),
      to: DateTime.to_iso8601(to),
      timezone: socket.assigns.timezone,
      theme: "dark"
    })
  end

  # Kick off the batch loop for a prepared timeline request and arm its watchdog.
  defp start_timeline_request(socket, %{load_ref: load_ref} = timeline_request) do
    send(self(), {:load_timeline_batch, timeline_request, nil, true})

    # Watchdog: if all timeline tasks stall (pool exhaustion, slow query beyond @query_timeout),
    # reset loading state so total_count and sort restriction don't stay stuck forever.
    timeline_timeout_ref =
      Process.send_after(self(), {:timeline_load_timeout, load_ref}, @timeline_timeout_ms)

    socket
    |> assign(:timeline_timeout_ref, timeline_timeout_ref)
    |> assign(:timeline_started_at, System.monotonic_time(:millisecond))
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
  #
  # `timeline_elapsed_ms` is deliberately kept: a finished run's duration
  # describes the search the user is looking at, and `total_count` — which that
  # same run produced — stays on screen too, so dropping only the duration would
  # be the inconsistent choice. The stale case is a NEW search while collapsed,
  # and that goes through clear_timeline_data/1, which does reset it.
  defp collapse_timeline(socket) do
    socket
    |> assign(:timeline_has_data, false)
    |> assign(:timeline_loading, false)
    |> assign(:timeline_pending_request, nil)
    |> assign(:timeline_started_at, nil)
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

  defp build_timeline_query(socket, tenant_id, from, to) do
    import Ecto.Query

    tenant_id_binary = convert_tenant_id_to_binary(tenant_id)
    base_query = build_timeline_base_query(tenant_id_binary, from, to)
    apply_timeline_search_mode(socket, base_query, tenant_id_binary, from, to)
  end

  defp convert_tenant_id_to_binary(tenant_id) do
    case Ecto.UUID.dump(tenant_id) do
      {:ok, binary} -> binary
      :error -> tenant_id
    end
  end

  defp build_timeline_base_query(tenant_id_binary, from, to) do
    import Ecto.Query

    # No select clause here — timeline modules always call exclude(:select) before
    # adding their own lightweight aggregate select (COUNT, AVG, etc.).
    base =
      from(e in "http_exchanges",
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
         _tenant_id_binary,
         _from,
         _to
       ) do
    apply_simple_filters_to_ecto(
      base_query,
      socket.assigns.filters,
      MaskedSearch.config(get_tenant_id(socket.assigns))
    )
  end

  defp build_advanced_timeline_query(socket, base_query, tenant_id_binary, from, to) do
    import Ecto.Query

    case QueryBuilder.build_query(
           QueryBuilder.gate_masked_search(
             ReactiveProxy.Proxy.HttpExchange,
             get_tenant_id(socket.assigns)
           ),
           socket.assigns.query_structure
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

  defp convert_ash_to_ecto_with_tenant(ash_query, tenant_id_binary, base_query) do
    import Ecto.Query

    case Ash.Query.data_layer_query(ash_query) do
      {:ok, ecto_query} ->
        from(e in ecto_query, where: e.tenant_id == ^tenant_id_binary)

      {:error, error} ->
        # Falling back to base_query (tenant + date range, no filters) means the timeline
        # count covers ALL exchanges in the window, not the filtered subset. This can cause
        # sort restriction to activate even when the actual filtered result set is small.
        Logger.error("[Timeline] Failed to convert Ash query to Ecto: #{inspect(error)}")
        base_query
    end
  end

  # `masked` is the tenant's strip configuration (MaskedSearch.config/1) or
  # nil; the header, query-param and body filters below search the same
  # stripped forms the results query does, so the per-bucket counts agree
  # with the table.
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
      import Ecto.Query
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
      import Ecto.Query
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
                ^MaskedSearch.ecto_json_ilike(masked, :response_headers, :headers, p)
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

  defp validate_search_filters(filters) do
    base_errors =
      %{}
      |> FilterHelpers.validate_size_field(filters, "request_body_size", :request_body_size)
      |> FilterHelpers.validate_size_field(filters, "response_body_size", :response_body_size)
      |> FilterHelpers.validate_uuid_field(filters, "id", :id)
      |> FilterHelpers.validate_uuid_field(filters, "connection_id", :connection_id)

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

  defp build_initial_filters(params) do
    Map.merge(@default_filters, Map.take(params, Map.keys(@default_filters)))
    |> Enum.map(fn {k, v} -> {k, v || @default_filters[k]} end)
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

        case ReactiveProxyWeb.LiveUserAuth.resolve_tenant_from_params(params, user) do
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
            |> assign(:recording_mode, recording_mode)
            |> assign(:saved_searches, saved_searches)
            |> stream(:http_exchanges, [], reset: true)
            |> assign(:tree_exchanges, [])
            |> assign(:tree_nodes, [])
            |> reset_tree_expansion()

          {:error, _reason} ->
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

  defp initialize_query_structure(params) do
    case params["advanced_query"] do
      nil ->
        QueryHelper.default_query()

      encoded ->
        case QueryEncoder.decode(encoded) do
          {:ok, query} -> query
          _ -> QueryHelper.default_query()
        end
    end
  end

  defp assign_search_state(socket, filters, params, active_count) do
    socket
    |> assign(:filters, filters)
    |> assign(:filter_form, to_form(filters))
    |> assign(:filter_errors, validate_search_filters(filters))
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
    |> assign(:timeline_graph, params["timeline_graph"] || "requests")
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
  end

  defp assign_pagination_state(socket) do
    socket
    |> assign(:total_count, nil)
    |> assign(:timeline_count_accumulator, 0)
    |> assign(:displayed_count, 0)
    |> assign(:current_page, 1)
    |> assign(:per_page, @page_size)
    |> assign(:has_more_pages, false)
    |> assign(:expanded_rows, MapSet.new())
    |> assign(:page_row_ids, MapSet.new())
    |> assign(:sort_field, :requested_at)
    |> assign(:sort_direction, :desc)
    # Start unlocked — consistent with the "start unlocked" invariant in load_timeline_data.
    # The first search activates restriction if the count exceeds sort_row_threshold.
    |> assign(:sort_restricted, false)
    |> assign(:sort_row_threshold, sort_row_threshold())
    |> assign(:search_loading, false)
    |> assign(:search_ref, nil)
    |> assign(:search_task_pid, nil)
    |> assign(:search_timeout_ref, nil)
    |> assign(:error_message, nil)
    # Wall-clock timing shown next to the result count
    |> assign(:search_started_at, nil)
    |> assign(:search_elapsed_ms, nil)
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
    sort = parse_tree_sort(params["search_tree_sort"])

    socket
    |> assign(:view_mode, parse_view_mode(params["search_view"]))
    |> assign(:tree_group_keys, parse_tree_group_keys(params["search_group_by"]))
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

  defp parse_tree_sort("url"), do: :url
  defp parse_tree_sort("host"), do: :host
  defp parse_tree_sort("path"), do: :path
  defp parse_tree_sort("method"), do: :method
  defp parse_tree_sort("status"), do: :status
  defp parse_tree_sort(_), do: :time

  defp parse_tree_sort_dir("asc", _sort), do: :asc
  defp parse_tree_sort_dir("desc", _sort), do: :desc
  defp parse_tree_sort_dir(_, sort), do: default_tree_sort_dir(sort)

  # Time reads naturally newest-first; field sorts read naturally ascending.
  defp default_tree_sort_dir(:time), do: :desc
  defp default_tree_sort_dir(_sort), do: :asc

  defp parse_tree_group_keys(nil), do: @default_tree_group_keys
  defp parse_tree_group_keys(""), do: @default_tree_group_keys
  defp parse_tree_group_keys(@no_group_sentinel), do: []

  defp parse_tree_group_keys(str) when is_binary(str) do
    str
    |> String.split(",", trim: true)
    |> Enum.filter(&(&1 in @tree_dimensions))
    |> Enum.uniq()
  end

  # Page size depends on the view mode: the table paginates at 20, the tree
  # loads a large page (1000) and groups it in memory.
  defp page_size(%{assigns: %{view_mode: :tree}}), do: @tree_page_size
  defp page_size(_socket), do: @page_size

  # Single delivery point for every path that produces a page of results
  # (standard async search, sync page/sort changes, chunked-search accumulation).
  # Table mode feeds the stream; tree mode keeps the full page in an assign and
  # rebuilds the in-memory tree.
  defp deliver_results(socket, page_results) do
    socket = assign(socket, :page_row_ids, MapSet.new(page_results, & &1.id))

    socket =
      if socket.assigns.view_mode == :tree do
        socket
        |> stream(:http_exchanges, [], reset: true)
        |> assign(:tree_exchanges, page_results)
        # Builds the nodes and prunes expand state against them.
        |> rebuild_tree()
        |> restore_tree_expanded_details(page_results)
      else
        socket = prune_expansion_state(socket)

        socket
        |> stream(:http_exchanges, expand_rows_for_stream(socket, page_results), reset: true)
        |> assign(:tree_exchanges, [])
        |> assign(:tree_nodes, [])
      end

    socket
    |> assign(:displayed_count, length(page_results))
    |> push_view_state_to_url()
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
          case fetch_detailed_exchange(socket, exchange.id) do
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
  defp build_exchange_tree_level(exchanges, [], parent_path, sort) do
    exchanges
    |> sort_tree_leaves(sort)
    |> Enum.map(fn exchange ->
      {:exchange, exchange, join_tree_path(parent_path, exchange.id)}
    end)
  end

  defp build_exchange_tree_level(exchanges, [key | rest], parent_path, sort) do
    exchanges
    |> Enum.group_by(&tree_group_value(key, &1))
    |> sort_tree_groups(sort)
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
             path: path,
             count: length(group_exchanges),
             error_count: Enum.count(group_exchanges, &tree_error?/1),
             children: build_exchange_tree_level(group_exchanges, rest, path, sort)
           }}
      end
    end)
  end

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
  defp sort_tree_groups(grouped, {:time, dir}) do
    Enum.sort_by(
      grouped,
      fn {_value, exchanges} -> exchanges |> Enum.map(& &1.id) |> extreme_for(dir) end,
      dir
    )
  end

  defp sort_tree_groups(grouped, {sort, dir}) do
    Enum.sort_by(
      grouped,
      fn {_value, exchanges} ->
        exchanges |> Enum.map(&tree_leaf_sort_key(sort, &1)) |> extreme_for(dir)
      end,
      dir
    )
  end

  defp extreme_for(values, :asc), do: Enum.min(values)
  defp extreme_for(values, :desc), do: Enum.max(values)

  # Leaves under :time sort by id (= time); field sorts order leaves by the
  # field with newest-first within ties (stable sort over the time-ordered
  # list).
  defp sort_tree_leaves(exchanges, {:time, dir}), do: Enum.sort_by(exchanges, & &1.id, dir)

  defp sort_tree_leaves(exchanges, {sort, dir}) do
    exchanges
    |> Enum.sort_by(& &1.id, :desc)
    |> Enum.sort_by(&tree_leaf_sort_key(sort, &1), dir)
  end

  defp tree_leaf_sort_key(:url, exchange), do: String.downcase(exchange.url || "")

  defp tree_leaf_sort_key(:host, exchange), do: tree_group_value("host", exchange)

  defp tree_leaf_sort_key(:path, exchange),
    do: String.downcase(tree_group_value("path", exchange))

  defp tree_leaf_sort_key(:method, exchange),
    do: String.upcase(to_string(exchange.method || ""))

  # Pending exchanges (nil status) sort as the maximum status value: last in
  # the default ascending direction, first when the direction is flipped.
  defp tree_leaf_sort_key(:status, exchange), do: exchange.status_code || 1_000_000

  defp tree_error?(%{status_code: code}) when is_integer(code), do: code >= 400
  defp tree_error?(_), do: false

  # Group value extraction per grouping dimension
  defp tree_group_value("host", exchange) do
    # Hostnames are case-insensitive — normalize so grouping identity and
    # sort order agree.
    case URI.parse(exchange.url || "") do
      %URI{host: host} when is_binary(host) and host != "" -> String.downcase(host)
      _ -> "(no host)"
    end
  end

  defp tree_group_value("path", exchange) do
    case URI.parse(exchange.url || "") do
      %URI{path: path} when is_binary(path) and path != "" -> path
      _ -> "/"
    end
  end

  defp tree_group_value("url", exchange) do
    case tree_display_url(exchange.url) do
      "" -> "(no url)"
      url -> url
    end
  end

  defp tree_group_value("method", exchange) do
    String.upcase(to_string(exchange.method || ""))
  end

  defp tree_group_value("status", exchange) do
    case exchange.status_code do
      nil -> "Pending"
      code -> Integer.to_string(code)
    end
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
      |> push_patch(to: path, replace: true)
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
      |> push_patch(to: path, replace: true)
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
  end

  # nil/nil for the default sort keeps it out of the URL entirely.
  defp sort_params(socket) do
    pair = {socket.assigns.sort_field, socket.assigns.sort_direction}

    if pair == @default_sort do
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
    {sort_field, sort_direction} = @default_sort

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
    {sort_field, sort_direction} = parse_sort_params(params)

    socket
    |> sync_table_expansion(parse_id_set(params[@expanded_rows_param]))
    |> sync_tree_leaf_expansion(parse_id_set(params[@tree_exchanges_param]))
    |> assign(:tree_expanded, parse_id_set(params[@tree_expanded_param]))
    |> assign(:sort_field, sort_field)
    |> assign(:sort_direction, sort_direction)
  end

  # Restores the table sort from the URL. Without this a reload would re-run the
  # search under the default sort and silently reorder the results the user was
  # looking at.
  defp parse_sort_params(params) do
    case params[@sort_param] do
      field when is_binary(field) and field != "" ->
        {parse_sort_field(field), parse_sort_direction(params[@sort_dir_param])}

      _ ->
        @default_sort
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
    case get_exchange_from_db(row_id, socket) do
      {:ok, exchange} ->
        stream_insert(
          socket,
          :http_exchanges,
          Map.merge(exchange, %{id: row_id, expanded: false}),
          limit: @page_size
        )

      _ ->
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

  defp tree_group_by_param(%{tree_group_keys: keys}) do
    cond do
      keys == @default_tree_group_keys -> nil
      keys == [] -> @no_group_sentinel
      true -> Enum.join(keys, ",")
    end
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

  defp tree_response_time(nil), do: ""
  defp tree_response_time(us) when us < 1000, do: "#{us}µs"
  defp tree_response_time(us) when us < 1_000_000, do: "#{Float.round(us / 1000, 1)}ms"
  defp tree_response_time(us), do: "#{Float.round(us / 1_000_000, 2)}s"

  defp tree_dom_path(path), do: String.replace(path, ".", "-")

  # Recursive tree renderer (mirrors labels_tree_nodes in TestsListTab, adapted
  # to HTTP exchange dimensions and leaf rows).
  attr :nodes, :list, required: true
  attr :expanded, :any, required: true
  attr :expanded_exchanges, :any, required: true
  attr :exchange_details, :map, required: true
  attr :depth, :integer, default: 0

  attr :trail, :list,
    default: [],
    doc: "`key: value` of each group above, so a group's toggle is named by its path"

  attr :timezone, :string, default: "UTC"
  attr :masking_enabled, :boolean, default: true
  attr :mask_headers, :list, default: []
  attr :mask_query_params, :list, default: []
  attr :tenant_id, :string, default: nil
  attr :recording_mode, :atom, default: :record_all
  attr :probes_enabled, :boolean, default: false
  attr :return_to, :string, default: nil
  attr :search_mode, :string, default: "simple"

  def search_tree_nodes(assigns) do
    ~H"""
    <%= for node <- @nodes do %>
      <%= case node do %>
        <% {:group, group} -> %>
          <% is_expanded = MapSet.member?(@expanded, group.path) %>
          <div class={[
            "rounded-lg",
            @depth == 0 &&
              "bg-white dark:bg-gray-800 border border-gray-300 dark:border-gray-700 shadow-sm"
          ]}>
            <button
              type="button"
              id={"search-tree-group-toggle-#{tree_dom_path(group.path)}"}
              phx-click="toggle_tree_node"
              phx-value-path={group.path}
              data-tree-node="group"
              aria-label={"#{if is_expanded, do: "Collapse", else: "Expand"} group: #{Enum.join(@trail ++ ["#{group.key}: #{group.value}"], " › ")}"}
              aria-expanded={to_string(is_expanded)}
              class={[
                "w-full flex items-center gap-2 px-3 py-2 text-left hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded-lg transition-colors",
                @depth == 0 && "text-sm font-semibold",
                @depth > 0 && "text-sm"
              ]}
              style={"padding-left: #{@depth * 20 + 12}px"}
            >
              <.icon
                name="hero-chevron-right"
                class={
                  "delayed-spin w-4 h-4 text-gray-400 flex-shrink-0 transition-transform duration-150 " <>
                    if(is_expanded, do: "rotate-90", else: "")
                }
              />
              <span class="text-gray-900 dark:text-white truncate font-mono min-w-0">{group.value}</span>
              <span class="ml-auto inline-flex items-center gap-2 flex-shrink-0">
                <span
                  :if={group.error_count > 0}
                  class="search-tree-error-count inline-flex items-center px-2 py-0.5 text-xs font-medium rounded-full bg-red-100 text-red-700 dark:bg-red-900 dark:text-red-300"
                  title={"#{group.error_count} error response(s) (status >= 400)"}
                >
                  {group.error_count}
                </span>
                <span
                  class="search-tree-count inline-flex items-center px-2 py-0.5 text-xs font-medium rounded-full bg-gray-100 text-gray-600 dark:bg-gray-700 dark:text-gray-300"
                  title={"#{group.count} exchange(s) in this group"}
                >
                  {group.count}
                </span>
              </span>
            </button>
            <div :if={is_expanded} class="pb-1 space-y-0.5">
              <.search_tree_nodes
                nodes={group.children}
                expanded={@expanded}
                expanded_exchanges={@expanded_exchanges}
                exchange_details={@exchange_details}
                depth={@depth + 1}
                trail={@trail ++ ["#{group.key}: #{group.value}"]}
                timezone={@timezone}
                masking_enabled={@masking_enabled}
                mask_headers={@mask_headers}
                mask_query_params={@mask_query_params}
                tenant_id={@tenant_id}
                recording_mode={@recording_mode}
                probes_enabled={@probes_enabled}
                return_to={@return_to}
                search_mode={@search_mode}
              />
            </div>
          </div>
        <% {:exchange, exchange, exchange_path} -> %>
          <% is_exchange_expanded = MapSet.member?(@expanded_exchanges, exchange.id) %>
          <div>
            <button
              type="button"
              id={"search-tree-exchange-#{exchange.id}"}
              phx-click="toggle_tree_exchange"
              phx-value-id={exchange.id}
              phx-value-path={exchange_path}
              data-tree-node="leaf"
              aria-label={"#{if is_exchange_expanded, do: "Collapse", else: "Expand"}: #{ReactiveProxyWeb.Components.ReactiveExpandableTable.datetime_cell_text(exchange.requested_at, @timezone)}"}
              aria-expanded={to_string(is_exchange_expanded)}
              class="w-full flex items-center gap-2 px-3 py-1.5 text-left text-sm hover:bg-gray-50 dark:hover:bg-gray-700/50 rounded-md transition-colors"
              style={"padding-left: #{@depth * 20 + 12}px"}
            >
              <.icon
                name="hero-chevron-right"
                class={
                  "delayed-spin w-4 h-4 text-gray-400 flex-shrink-0 transition-transform duration-150 " <>
                    if(is_exchange_expanded, do: "rotate-90", else: "")
                }
              />
              <span class="text-xs text-gray-500 dark:text-gray-300 font-mono whitespace-nowrap flex-shrink-0">
                {format_tree_timestamp(exchange.requested_at, @timezone)}
              </span>
              <.method_badge method={exchange.method} />
              <%= if exchange.status_code do %>
                <.status_badge status_code={exchange.status_code} />
              <% else %>
                <.badge color="gray" variant="solid" class="text-xs">Pending</.badge>
              <% end %>
              <span class="font-mono text-xs text-gray-700 dark:text-gray-300 truncate flex-1 min-w-0">
                {tree_display_url(exchange.url)}
              </span>
              <span class="text-xs text-gray-500 dark:text-gray-300 whitespace-nowrap flex-shrink-0">
                {tree_response_time(exchange.response_time_us)}
              </span>
            </button>
            <div
              :if={is_exchange_expanded && Map.has_key?(@exchange_details, exchange.id)}
              id={"search-tree-exchange-details-#{exchange.id}"}
              class="mb-2"
              style={"margin-left: #{@depth * 20 + 20}px"}
            >
              <.http_exchange_details
                exchange={Map.fetch!(@exchange_details, exchange.id)}
                group_toggle_event="toggle_details_group"
                timezone={@timezone}
                masking_enabled={@masking_enabled}
                mask_headers={@mask_headers}
                mask_query_params={@mask_query_params}
                tenant_id={@tenant_id}
                recording_mode={@recording_mode}
                probes_enabled={@probes_enabled}
                show_ignore_buttons={@recording_mode == :record_all}
                show_file_storage_buttons={true}
                show_filter_buttons={@search_mode == "advanced"}
                return_to={@return_to}
              />
            </div>
          </div>
      <% end %>
    <% end %>
    """
  end

  defp get_memory do
    {:memory, memory} = Process.info(self(), :memory)
    memory
  end

  defp format_memory(bytes) when bytes < 1024, do: "#{bytes} B"
  defp format_memory(bytes) when bytes < 1_048_576, do: "#{Float.round(bytes / 1024, 1)} KB"
  defp format_memory(bytes), do: "#{Float.round(bytes / 1_048_576, 2)} MB"

  # Loads all rule executions recorded for a given HTTP exchange (typically 1-3),
  # with the routing rule loaded for display in the rule-executions modal.
  defp load_rule_executions_for_exchange(exchange_id, tenant_id, current_user) do
    # `rule_executions` is partitioned: `exchange_id` alone cannot prune and is
    # refused by `RequireTimeRange`. An execution is written at or after its
    # exchange, so the exchange's own id is the floor.
    ReactiveProxy.RoutingRules.RuleExecution
    |> Ash.Query.filter(id >= ^TrafficQuery.id_floor_for(exchange_id))
    |> Ash.Query.filter(exchange_id == ^exchange_id)
    |> Ash.Query.load(:routing_rule)
    |> Ash.Query.sort(inserted_at: :asc)
    |> Ash.read(actor: current_user, tenant: tenant_id)
  end
end
