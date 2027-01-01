defmodule AlterneraWeb.ProxyMonitor.HttpTab do
  @moduledoc """
  LiveComponent for the HTTP Traffic tab in the Proxy Monitor.

  Displays HTTP exchange data with filtering, pagination, statistics, and alerts.
  This is the main monitoring view for captured HTTP traffic.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use AlterneraWeb, :live_component

  import AlterneraWeb.Filters.AlterneraFilterCheckboxGroup
  require Logger
  require Ash.Query

  alias Alternera.Accounts.Client
  alias Alternera.DataMasker
  alias Alternera.MaskedSearch
  alias Alternera.Partition.UUIDv7
  alias Alternera.Proxy.ExchangeCalls
  alias Alternera.Proxy.ExchangeTrace
  alias Alternera.Proxy.HttpExchange
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.TraceContext
  alias Alternera.Proxy.WebSocketMessage
  alias Alternera.RecordCache
  alias Alternera.Search.QueryBuilder
  alias Alternera.Settings
  alias Alternera.Settings.Defaults
  alias Alternera.SettingsCache
  alias Alternera.TenantFeatures
  alias Alternera.Testing.SimulationRun
  alias AlterneraWeb.Components.BlockedAddressNote
  alias AlterneraWeb.Components.EnvironmentTag
  alias AlterneraWeb.Components.PipelineExecutionsLink
  alias AlterneraWeb.Components.SaveAsExample
  alias AlterneraWeb.Components.SavePipelineTest
  alias AlterneraWeb.JsonFormatter
  alias AlterneraWeb.Live.Shared.BodyDownload
  alias AlterneraWeb.Live.Shared.ExchangeDetail
  alias AlterneraWeb.Live.Shared.ExchangePipelineChanges
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.Live.Shared.MaskingReveal
  alias AlterneraWeb.Live.Shared.ViewerModalParam
  alias AlterneraWeb.PipelinesLive.FlowComponents
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.HttpTabStatistics
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.FormatHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RowExpansion
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.ProxyMonitor.Shared.StatsRefresh
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit
  alias AlterneraWeb.TestWriteAccess
  alias AlterneraWeb.Workbench
  alias AlterneraWeb.Workbench.TestEditorItem

  # URL param carrying this tab's expanded rows (see RowExpansion).
  @expanded_param "http_expanded"

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  # The parent also lists it among this tab's filter keys, so a filter set
  # from elsewhere ("Show Traffic" on a connection) starts on page 1 too.
  @page_param "http_page"

  import AlterneraWeb.Components.HttpExchangeComponents,
    only: [http_exchange_table: 1, simulation_run_path: 2]

  import AlterneraWeb.NotificationHelpers

  @page_size 20

  # Calculations of `HttpExchange` (derived from `applied_pipeline_ids` and
  # `executed_test_id`), not columns: a query loads them rather than selecting
  # them, and a live exchange map carries them under the same names.
  @derived_exchange_fields [:pipelines_applied, :test_executed]

  # How long a request's pending row is held back before being inserted.
  #
  # An exchange is broadcast twice — once when the request arrives, once when it
  # completes — and streams keep no fingerprints, so the second insert re-renders
  # the whole row. Diffing the two renders leaf by leaf, 92.5% of the second one
  # is byte-identical to the first.
  #
  # Skipping the pending row when both messages land in the same batch was
  # already done below, but the batch window is 100ms and only ~7% of exchanges
  # finish that fast, so it almost never fired. Holding the pending row for this
  # long instead makes it deterministic: a row is inserted twice only when the
  # exchange is still unfinished by then, and that is exactly when a pending row
  # is worth showing.
  #
  # This is NOT a response-time budget. The two broadcasts reach us through
  # different pipelines: `:new_request` goes straight to StreamBuffer (one ~100ms
  # batch), while `:new_exchange` is written to ExchangeBuffer and waits for its
  # ~100ms drain before being broadcast and batched. So a completion lands
  # roughly 200ms after the exchange actually finished, and the window has to
  # cover response time PLUS that lag. At 300ms it raced the pipeline and only
  # caught 44% of exchanges that had all completed in ~250ms; 500ms clears it.
  #
  # On measured traffic (90k exchanges, p50 430ms) this covers the 42% that
  # complete within ~300ms, which now cost one insert instead of two.
  #
  # The elapsed time in the pending row is computed client-side from
  # data-requested-at, so holding the row back does not skew what it reads.
  @pending_defer_ms 500

  # How many live messages the tab holds while its first page is read
  # (hold_live_update/2). Past it they are dropped and the page is read again
  # once the first one lands, so a slow query on a busy tenant cannot grow the
  # held list with the live rate.
  @max_held_live_messages 1_000

  @doc """
  How long a pending row is held back before it is inserted, in milliseconds.

  Exposed so tests can wait out the window without duplicating the constant.
  """
  def pending_defer_ms, do: @pending_defer_ms

  # Maximum rows the monitor will scan when column filters (URL, headers, body, etc.)
  # are active. Without this cap, an ILIKE filter over a 7-day range could scan millions
  # of rows since those columns aren't indexed. The cap works by finding the timestamp
  # at the Nth most recent row and using it to tighten the date range — the PK index
  # (tenant_id, id) makes this lookup fast.
  # The statistics panel's aggregate reads every row in its window, so it is
  # held to the same budget whether or not a filter is active (stats_window/2).
  # Configurable per tenant via Settings.get_monitor_max_scan_rows/1 (default: 1,000,000).

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     # Gating layer 1 (feature 026): with the reverse-proxy ingress switched
     # off for this installation there can be no inbound traffic, so the
     # direction filter is hidden rather than offering a choice that matches
     # nothing.
     |> assign(
       :reverse_proxy_enabled,
       SiteCache.installation_enabled?()
     )
     |> put_filters(default_filters())
     |> assign(:filter_errors, %{})
     |> assign(:active_filter_count, 0)
     |> assign(:filter_timer, nil)
     |> assign(:filter_ref, nil)
     |> assign(:http_time_range, 60)
     |> assign(:time_anchor, nil)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:http_page, 1)
     |> assign(:http_per_page, @page_size)
     |> assign(:has_next_page, false)
     |> assign(:displayed_count, 0)
     |> assign(:new_messages_count, 0)
     |> assign(:paused, false)
     |> assign(:paused_at, nil)
     |> assign(:auto_paused, false)
     |> assign(:pending_updates, 0)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:last_expanded_exchange_id, nil)
     |> assign(:expanded_exchange_cache, %{})
     # Track currently-pending exchange ids so we can purge them on pause
     # (completion broadcasts aren't forwarded while paused).
     |> assign(:pending_ids, MapSet.new())
     # Requests whose pending row is being held back — see @pending_defer_ms.
     |> assign(:deferred_pending, %{})
     |> assign(:deferred_pending_timer, nil)
     # The requests still unanswered @pending_defer_ms after they came, by id
     # (`{row, seq}`): what the In progress quick filter lists. Unlike
     # pending_ids they outlive a reload of the list.
     |> assign(:in_flight, %{})
     # The quick filters' figures from the last read, and what the page was
     # last told (publish_counts/1).
     |> assign(:row_counts, nil)
     |> assign(:published_counts, nil)
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_capped_to, nil)
     |> assign(:scan_cap_limit, nil)
     # Statistics panel: traffic figures over the listed rows. Read from the
     # database with each list load but a page turn (load_http_stats/4) and
     # re-read on the parent's stats tick (refresh_http_stats/2); live rows
     # never change them. Every read runs in a task (start_http_stats_read/2)
     # and lands in handle_async/3. nil means there are no figures: none read
     # yet, or the last read failed.
     |> assign(:http_stats, nil)
     |> assign(:http_stats_cap_limit, nil)
     # A read is in flight, and since when (monotonic ms).
     |> assign(:http_stats_loading, false)
     |> assign(:http_stats_started_at, nil)
     # When the last read finished and how long it took, in monotonic ms:
     # what StatsRefresh.due?/3 decides the tick's re-read on.
     |> assign(:http_stats_read_at, nil)
     |> assign(:http_stats_read_ms, nil)
     # The panel's alerts - received from parent since they're computed centrally
     |> assign(:dropped_messages, 0)
     |> assign(:message_queue_len, 0)
     |> assign(:rate_limit_stats, default_rate_limit_stats())
     |> assign(:recording_shed, nil)
     |> assign(:loading, false)
     # The first page of rows is read once, on the connected mount, in a task
     # (start_initial_load/1). While it is in flight live rows are held here
     # and replayed onto the page when it lands, so the stream reset that
     # puts the page on screen does not drop them.
     |> assign(:initial_load_pending, false)
     |> assign(:held_live_updates, [])
     |> assign(:held_live_count, 0)
     |> assign(:held_overflow, false)
     |> assign(:error_message, nil)
     # The pipeline-executions modal's URL value, as the page passes it down
     # in `viewer_params`; the modal itself (`PipelineExecutionsLink`) keeps
     # what it shows.
     |> assign(:viewer_params, %{})
     # Save as pipeline test's owner dialog (`SavePipelineTest`): nil, or
     # the pipelines an exchange executed to choose from.
     |> assign(:pipeline_test_owner_choice, nil)
     # The trace link's URL parameter (spec 066), `trace`, which the page
     # passes down in `viewer_params` (`ViewerModalParam`).
     |> ViewerModalParam.init()
     |> stream_configure(:http_exchanges,
       dom_id: &"http_exchanges-#{&1.id}"
     )
     |> stream(:http_exchanges, [])}
  end

  @impl true
  def update(%{http_exchange: _} = update, %{assigns: %{initial_load_pending: true}} = socket),
    do: {:ok, hold_live_update(socket, update)}

  def update(%{http_batch: _} = update, %{assigns: %{initial_load_pending: true}} = socket),
    do: {:ok, hold_live_update(socket, update)}

  def update(%{http_exchange: exchange}, socket) do
    # Handle real-time HTTP exchange updates from parent
    socket = handle_exchange_update(socket, exchange, :pending, id_window(socket))
    {:ok, socket}
  end

  def update(%{http_batch: batch}, socket) do
    # Handle batched HTTP exchange updates from parent
    socket = process_http_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{flush_deferred_pending: true}, socket) do
    {:ok, flush_deferred_pending(socket)}
  end

  def update(%{stats_update: stats}, socket) do
    {:ok, assign(socket, stats)}
  end

  def update(%{stats_tick: now_ms}, socket) do
    {:ok, refresh_http_stats(socket, now_ms)}
  end

  def update(%{set_time_range: :custom} = update, socket) do
    timezone = socket.assigns.timezone

    # Dates the parent moved — a step of the range's ‹ › moves them there —
    # are taken as they come. Otherwise defaults only fill in when both dates
    # are absent (fresh switch to custom mode): when one is already set, the
    # current values are kept so that user-cleared dates (which trigger a
    # parent re-send of set_time_range) aren't overwritten.
    {date_from, date_to} =
      cond do
        update[:set_date_from] not in [nil, ""] and update[:set_date_to] not in [nil, ""] ->
          {update[:set_date_from], update[:set_date_to]}

        socket.assigns.date_from == "" and socket.assigns.date_to == "" ->
          FilterHelpers.default_custom_date_range("", "", timezone)

        true ->
          {socket.assigns.date_from, socket.assigns.date_to}
      end

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    # The time range changed under the table, so nothing stays expanded — drop
    # the ids from the URL too.
    RowExpansion.notify(@expanded_param, MapSet.new())

    socket =
      socket
      |> assign(:http_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:http_page, 1)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:last_expanded_exchange_id, nil)
      |> assign(:expanded_exchange_cache, %{})

    socket = if map_size(filter_errors) == 0, do: load_http_data(socket), else: socket
    {:ok, socket}
  end

  # With the window the range's ‹ › stepped to, `nil` for the current one.
  def update(%{set_time_range: time_range} = update, socket) do
    RowExpansion.notify(@expanded_param, MapSet.new())

    socket =
      socket
      |> assign(:http_time_range, time_range)
      |> assign(:time_anchor, update[:set_time_anchor])
      |> assign(:date_from, "")
      |> assign(:date_to, "")
      |> assign(:http_page, 1)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:last_expanded_exchange_id, nil)
      |> assign(:expanded_exchange_cache, %{})
      |> load_http_data()

    {:ok, socket}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_filters(socket)}
  end

  # The sidebar's quick filters. A text still in its debounce goes with it.
  def update(%{show_status: status}, socket) do
    {:ok,
     socket
     |> assign(:filter_ref, nil)
     |> apply_filters_immediately(Map.put(socket.assigns.filters, "status", status))}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    # Refresh data when tab becomes visible again (after being paused/hidden)
    # Only refresh if on page 1 - if user is browsing history (page > 1), don't disrupt them
    if socket.assigns.http_page == 1 do
      socket =
        socket
        |> assign(:dropped_messages, 0)
        |> load_http_data()

      {:ok, socket}
    else
      {:ok, socket}
    end
  end

  def update(%{apply_filters: filters, filter_ref: ref}, socket) do
    # Handle debounced filter application from parent — ignore stale refs
    if ref == socket.assigns.filter_ref do
      socket = apply_filters_immediately(socket, filters)
      {:ok, socket}
    else
      {:ok, assign(socket, :loading, false)}
    end
  end

  def update(%{expand_row: row_id}, socket) do
    if Offline.away?() do
      {:ok, Offline.refuse_details(socket, row_id)}
    else
      expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
      RowExpansion.notify(@expanded_param, expanded_rows)

      {:ok, socket |> assign(:expanded_rows, expanded_rows) |> render_expanded_row(row_id)}
    end
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      # What was peeked at in the row goes with its panel.
      |> MaskingReveal.forget_row(row_id)
      |> force_restream_exchange(row_id)

    {:ok, socket}
  end

  def update(%{download_body: params}, socket) do
    # The Download buttons carry no phx-target, so the event lands on the
    # parent LiveView, which forwards it here.
    {:ok, download_body(socket, params)}
  end

  def update(assigns, socket) do
    {socket, reload?} = MaskingReveal.sync_component(socket, assigns)

    socket =
      socket
      |> sync_parent_assigns(assigns)
      |> sync_optional_assigns(assigns)
      |> maybe_initialize(assigns)
      |> drop_simulation_filter()
      |> sync_viewer_params(assigns)
      |> reload_for_masking(reload?)

    {:ok, socket}
  end

  # The viewer lost the permission to look at masked values while rows on
  # screen were showing some. Stream rows do not re-render, so the page is
  # read again; `finish_load/5` reloads the expanded rows' details with it.
  # A page with a filter error has nothing loaded to redo.
  defp reload_for_masking(socket, false), do: socket

  defp reload_for_masking(socket, true) do
    if map_size(socket.assigns.filter_errors) == 0 do
      load_http_data(socket)
    else
      socket
    end
  end

  # The re-read on the parent's stats tick, which arrives every 5s while this
  # tab is the active one and the browser tab is visible: the figures are read
  # again once StatsRefresh.due?/3 finds them old enough. Nothing else is
  # reloaded: the list, its scan-cap notice and its loading state stay as
  # they are.
  #
  # Not while paused (the window is frozen, so the figures cannot change) and
  # not while a read is already in flight. A collapsed panel shows the figures
  # on its one line, so it is read like an open one.
  defp refresh_http_stats(
         %{
           assigns: %{
             initialized: true,
             paused: false,
             http_stats_loading: false
           }
         } = socket,
         now_ms
       ) do
    assigns = socket.assigns

    if assigns.tenant_id && map_size(assigns.filter_errors) == 0 &&
         StatsRefresh.due?(now_ms, assigns.http_stats_read_at, assigns.http_stats_read_ms) do
      reload_http_stats(socket)
    else
      socket
    end
  end

  defp refresh_http_stats(socket, _now_ms), do: socket

  # A file-stored body, masked unless the viewer may see the recorded
  # values (BodyDownload).
  defp download_body(socket, %{"record-id" => record_id, "type" => type}) do
    case BodyDownload.prepare(
           record_id,
           type,
           socket.assigns[:current_user],
           socket.assigns[:tenant_id]
         ) do
      {:ok, payload} -> push_event(socket, "download", payload)
      {:error, message} -> notify_error(socket, message)
      :ignore -> socket
    end
  end

  defp download_body(socket, params) do
    Logger.warning("[HttpTab] Ignoring download_body without a record: #{inspect(params)}")
    socket
  end

  defp sync_parent_assigns(socket, assigns) do
    socket
    |> assign(:tenant_id, assigns.tenant_id)
    |> assign(:current_user, assigns[:current_user])
    |> assign_environments(assigns.tenant_id, assigns[:current_user])
    # The Simulation filter is there while the tenant has the simulator on.
    |> assign(
      :simulator,
      is_binary(assigns.tenant_id) and TenantFeatures.on?(assigns.tenant_id, :simulator)
    )
    # A refused address's note shows the allowlist to the operator only.
    |> assign(:operator, BlockedAddressNote.operator?(assigns[:current_user]))
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
    |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
    |> assign(:filters_collapsed, Map.get(assigns, :filters_collapsed, true))
    |> assign(:return_to, assigns[:return_to])
    |> assign(:recording_mode, assigns[:recording_mode] || :record_all)
    |> assign_new(:probes_enabled, fn -> Alternera.Features.probes_enabled?() end)
    # Read by the page at mount and on a tenant change (TestWriteAccess).
    |> assign(:can_create_test, assigns[:can_create_test] == true)
    # Read by the page at mount and on a tenant change (PipelineWriteAccess).
    |> assign(:can_create_pipeline, assigns[:can_create_pipeline] == true)
    |> assign(:is_tenant_admin, assigns[:is_tenant_admin] == true)
    |> sync_parent_masking_assigns(assigns)
  end

  # The environments for the Environment filter (`EnvironmentTag.stages/2`:
  # Saved, and with the licence every one), read once per tenant: the parent
  # updates this component on every render.
  defp assign_environments(socket, tenant_id, current_user) do
    if socket.assigns[:environments_tenant_id] == tenant_id and
         Map.has_key?(socket.assigns, :environments) do
      socket
    else
      environments =
        if Offline.away?(), do: [], else: EnvironmentTag.stages(tenant_id, current_user)

      assign(socket, environments_tenant_id: tenant_id, environments: environments)
    end
  end

  # The simulator was turned off while the page is open: its filter goes
  # with its control, so that it does not narrow the rows unseen.
  defp drop_simulation_filter(%{assigns: %{simulator: false, filters: filters}} = socket) do
    if filters["simulation"] in [nil, ""],
      do: socket,
      else: apply_filters_immediately(socket, filters)
  end

  defp drop_simulation_filter(socket), do: socket

  defp sync_parent_masking_assigns(socket, assigns) do
    socket
    |> assign(:masking_enabled, assigns[:masking_enabled] || false)
    |> assign(:mask_headers, assigns[:mask_headers] || [])
    |> assign(:mask_query_params, assigns[:mask_query_params] || [])
    |> assign(:pending_updates, assigns[:pending_updates] || 0)
    |> assign(:auto_pause_enabled, assigns[:auto_pause_enabled] || false)
    |> assign(:current_uri, assigns[:current_uri])
    |> assign(:details_collapsed_groups, assigns[:details_collapsed_groups] || [])
  end

  defp sync_optional_assigns(socket, assigns) do
    socket
    |> maybe_assign(assigns, :paused_at)
    |> maybe_sync_paused(assigns)
    |> maybe_assign(assigns, :auto_paused)
  end

  # Mirror paused from parent. If pause was turned on externally (e.g. auto-
  # pause) also purge pending rows so the UI doesn't show frozen spinners.
  defp maybe_sync_paused(socket, %{paused: new_paused} = _assigns) do
    was_paused = socket.assigns[:paused]

    socket = assign(socket, :paused, new_paused)

    if new_paused and not was_paused do
      purge_pending_rows(socket)
    else
      socket
    end
  end

  defp maybe_sync_paused(socket, _assigns), do: socket

  # Drop pending rows from the stream. Used when pause is activated — pending
  # rows won't complete while paused (broadcasts are suppressed) so their
  # frozen "Pending" badge would be misleading.
  defp purge_pending_rows(socket) do
    pending_ids = socket.assigns[:pending_ids] || MapSet.new()

    # Rows still held back by @pending_defer_ms go too: the flush timer keeps
    # running, and inserting them once paused would show exactly the frozen
    # "Pending" badge this is here to avoid.
    socket = socket |> assign(deferred_pending: %{}, in_flight: %{}) |> publish_counts()

    if MapSet.size(pending_ids) == 0 do
      socket
    else
      Enum.reduce(pending_ids, socket, fn id, acc ->
        stream_delete(acc, :http_exchanges, %{id: id})
      end)
      |> assign(:pending_ids, MapSet.new())
    end
  end

  defp maybe_assign(socket, assigns, key) do
    if Map.has_key?(assigns, key) do
      assign(socket, key, assigns[key])
    else
      socket
    end
  end

  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized do
      socket
    else
      # Use initial values from URL params (passed from parent)
      initial_filters = sanitize_filters(assigns[:initial_filters] || default_filters(), socket)
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""
      initial_paused = assigns[:initial_paused] || false

      initial_filter_errors =
        validate_filters(initial_filters)
        |> then(fn errors ->
          if initial_time_range == :custom do
            FilterHelpers.validate_date_range_fields(errors, initial_date_from, initial_date_to)
          else
            errors
          end
        end)

      socket
      |> assign(:initialized, true)
      # Restore expansion from the URL on first init only; from then on the
      # local set is authoritative and pushes changes back to the URL.
      |> assign(:expanded_rows, RowExpansion.parse(assigns[:initial_expanded]))
      |> put_filters(initial_filters)
      |> assign(:active_filter_count, count_active_filters(initial_filters))
      |> assign(:http_time_range, initial_time_range)
      |> assign(:time_anchor, assigns[:initial_time_anchor])
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:filter_errors, initial_filter_errors)
      |> assign(:paused, initial_paused)
      |> assign(:http_page, SafeParams.to_page(assigns[:initial_page]))
      |> then(fn socket ->
        if map_size(initial_filter_errors) == 0, do: start_initial_load(socket), else: socket
      end)
    end
  end

  # The first page, read once. The dead render draws the loading state and
  # reads nothing: the connected mount that follows would read the same page
  # again. The connected mount reads it in a task, so the tab is on screen
  # while the query runs; handle_async(:initial_list, ...) puts it there.
  # Every later load (a filter, a page, a range) reads in the process as
  # before.
  defp start_initial_load(socket) do
    cond do
      is_nil(socket.assigns.tenant_id) or Offline.away?() ->
        load_http_data(socket)

      not connected?(socket) ->
        assign(socket, :loading, true)

      true ->
        socket =
          socket
          |> MaskingReveal.refresh_component("HttpTab")
          |> MaskingReveal.forget_all()

        %{filters: filters, tenant_id: tenant_id, current_user: user} = socket.assigns
        {from_date, to_date} = calculate_date_range(socket, socket.assigns.timezone)
        page_opts = page_opts(socket)
        pdict = SettingsCache.instance_pdict_entries()

        socket
        |> Offline.reads(filters, socket.assigns.http_page)
        |> assign(:loading, true)
        |> assign(:initial_load_pending, true)
        |> start_async(:initial_list, fn ->
          Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
          window = tighten_window(from_date, to_date, filters, tenant_id)
          {window, read_page(window, filters, user, page_opts)}
        end)
    end
  end

  defp hold_live_update(%{assigns: %{held_overflow: true}} = socket, _update), do: socket

  defp hold_live_update(socket, update) do
    count = socket.assigns.held_live_count + live_message_count(update)

    if count > @max_held_live_messages do
      socket
      |> assign(:held_overflow, true)
      |> assign(:held_live_updates, [])
      |> assign(:held_live_count, 0)
    else
      socket
      |> assign(:held_live_updates, [update | socket.assigns.held_live_updates])
      |> assign(:held_live_count, count)
    end
  end

  defp live_message_count(%{http_batch: %{messages: messages}}), do: length(messages)
  defp live_message_count(_update), do: 1

  # The rows that arrived while the first page was being read, in arrival
  # order, onto the page that now answers the load. `reread` says what to do
  # when more arrived than were held: read the page again (the first page
  # landing, which predates them), or nothing (a load that has just read it).
  defp end_initial_load(socket, reread \\ :reread)

  defp end_initial_load(%{assigns: %{initial_load_pending: false}} = socket, _reread),
    do: socket

  defp end_initial_load(socket, reread) do
    %{held_live_updates: held, held_overflow: overflow?} = socket.assigns

    socket =
      socket
      |> assign(:initial_load_pending, false)
      |> assign(:held_live_updates, [])
      |> assign(:held_live_count, 0)
      |> assign(:held_overflow, false)

    cond do
      overflow? and reread == :reread ->
        do_load_http_data(socket, socket.assigns.current_user, :keep)

      overflow? ->
        socket

      true ->
        held
        |> Enum.reverse()
        |> Enum.reduce(socket, fn update, socket ->
          {:ok, socket} = update(update, socket)
          socket
        end)
    end
  end

  # The first page landing (start_initial_load/1). A load that started since
  # (a filter, a range) answered the tab already and ended the wait; this
  # result is for what it showed before and is dropped.
  @impl true
  def handle_async(:initial_list, _result, %{assigns: %{initial_load_pending: false}} = socket),
    do: {:noreply, socket}

  def handle_async(:initial_list, {:ok, {window, query_result}}, socket) do
    socket = apply_page(socket, window, query_result, socket.assigns.current_user, :read)
    {:noreply, end_initial_load(socket)}
  end

  def handle_async(:initial_list, {:exit, reason}, socket) do
    Logger.error(
      "[HTTP Tab] First page read crashed for tenant #{socket.assigns.tenant_id}: " <>
        inspect(reason)
    )

    socket =
      apply_page(
        socket,
        list_window(socket),
        {:error, reason},
        socket.assigns.current_user,
        :read
      )

    {:noreply, end_initial_load(socket)}
  end

  # A statistics read landing (start_http_stats_read/2). LiveView hands over
  # only the newest task's result when several were started under the same
  # name, and a read that was dropped without a successor has `loading`
  # cleared, so whatever arrives for it is ignored.
  #
  # A failed read and a crashed one end the same way: logged, no figures
  # (the cards read "-"), and timed like any other, so the tick's back-off
  # still applies.
  def handle_async(:http_stats, _result, %{assigns: %{http_stats_loading: false}} = socket) do
    {:noreply, socket}
  end

  def handle_async(
        :http_stats,
        {:ok, {{:ok, stats, cap_limit, counts, ended}, finished_at, duration_ms}},
        socket
      ) do
    {:noreply,
     socket
     |> put_http_stats(stats, cap_limit, finished_at, duration_ms)
     |> assign(:row_counts, counts)
     |> forget_ended(ended)
     |> publish_counts()}
  end

  def handle_async(:http_stats, {:ok, {{:error, error}, finished_at, duration_ms}}, socket) do
    Logger.error(
      "[HTTP Tab] Failed to load statistics for tenant #{socket.assigns.tenant_id}: " <>
        inspect(error)
    )

    {:noreply, put_http_stats(socket, nil, nil, finished_at, duration_ms)}
  end

  def handle_async(:http_stats, {:exit, reason}, socket) do
    Logger.error(
      "[HTTP Tab] Statistics read crashed for tenant #{socket.assigns.tenant_id}: " <>
        inspect(reason)
    )

    finished_at = System.monotonic_time(:millisecond)
    duration_ms = finished_at - socket.assigns.http_stats_started_at

    {:noreply, put_http_stats(socket, nil, nil, finished_at, duration_ms)}
  end

  # Event handlers - component owns all event handling

  @impl true
  def handle_event("toggle_filters", _params, socket) do
    notify_parent({:toggle_filters, nil})
    {:noreply, socket}
  end

  def handle_event("toggle_stats", _params, socket) do
    notify_parent({:toggle_stats, nil})
    {:noreply, socket}
  end

  def handle_event("update_filters", params, socket) do
    # Sanitised up front so both branches below agree. The debounced branch
    # feeds `put_filters/2` directly, and without this a hidden `direction`
    # arriving in a crafted payload would drive live matching for the length
    # of the debounce window; `apply_filters_immediately/2` sanitises again,
    # which is idempotent.
    filters =
      params
      |> Map.get("filters", socket.assigns.filters)
      |> sanitize_filters(socket)

    # Cancel previous timer if it exists
    if socket.assigns[:filter_timer] do
      Process.cancel_timer(socket.assigns.filter_timer)
    end

    # Check if clearing a field (should apply immediately)
    is_clearing = clearing_filter?(socket.assigns.filters, filters)

    # For text inputs, use debounce (unless clearing)
    should_debounce = has_text_input_changes?(socket.assigns.filters, filters) and not is_clearing

    if should_debounce do
      # Debounce text inputs by 300ms
      ref = make_ref()
      timer = Process.send_after(self(), {:apply_http_filters, __MODULE__, filters, ref}, 300)

      socket =
        socket
        # Live matching must use the filter the user just typed, not the one
        # from before the debounce window.
        |> put_filters(filters)
        # Derived purely from `filters`, so it has to move with them rather
        # than wait for the query: it drives the active-filter badge and
        # whether Clear is enabled, and an amber "active" label above a
        # disabled Clear button is simply wrong.
        |> assign(:active_filter_count, count_active_filters(filters))
        |> assign(:filter_timer, timer)
        |> assign(:filter_ref, ref)
        |> assign(:loading, true)
        |> assign(:filter_errors, validate_filters(filters))

      {:noreply, socket}
    else
      # Apply filters immediately for checkboxes, dropdowns, or when clearing
      # Invalidate any pending debounce so a stale timer can't overwrite
      socket =
        socket
        |> assign(:filter_ref, nil)
        |> apply_filters_immediately(filters)

      {:noreply, socket}
    end
  end

  def handle_event("clear_filters", _params, socket) do
    {:noreply, do_clear_filters(socket)}
  end

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_http_time_range", %{"time_range" => ""}, socket),
    do: {:noreply, socket}

  def handle_event("change_http_time_range", %{"time_range" => "custom"}, socket) do
    socket = assign(socket, http_time_range: :custom, time_anchor: nil)
    notify_parent({:url_params_changed, time_range_url_params(socket, "custom")})
    {:noreply, socket}
  end

  def handle_event("change_http_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)
    RowExpansion.notify(@expanded_param, MapSet.new())

    socket =
      socket
      |> assign(:http_time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:http_page, 1)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:last_expanded_exchange_id, nil)
      |> assign(:expanded_exchange_cache, %{})
      |> load_http_data()

    notify_parent({:url_params_changed, time_range_url_params(socket, time_range_str)})
    {:noreply, socket}
  end

  def handle_event("change_date_range", %{"date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_date_range", %{"date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("http_page_change", %{"page" => page_str}, socket) do
    page = SafeParams.to_page(page_str)
    RowExpansion.notify(@expanded_param, MapSet.new())

    socket =
      socket
      |> assign(:http_page, page)
      |> assign(:expanded_rows, MapSet.new())
      # The statistics do not depend on the page, so a page turn keeps them.
      |> load_http_data(stats: :keep)
      # Reset counter when navigating to page 1
      |> then(fn socket ->
        if page == 1 do
          assign(socket, :new_messages_count, 0)
        else
          socket
        end
      end)

    {:noreply, socket}
  end

  def handle_event("toggle_pause", _params, socket) do
    new_paused = !socket.assigns.paused

    socket =
      if new_paused do
        socket
        |> assign(:paused, true)
        # Pending rows won't complete while paused (broadcasts are suppressed),
        # so drop them from the stream to avoid a frozen "Pending" badge.
        |> purge_pending_rows()
      else
        socket
        |> assign(:paused, false)
        # Parent resets pending_updates
        |> load_http_data()
      end

    # Notify parent to update pause state and pending_updates
    send(self(), {:http_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:http_page, 1)
      |> assign(:loading, true)

    # Defer the actual query so the loading spinner renders first.
    # LiveComponent can't receive handle_info, so route through parent.
    notify_parent({:refresh_data})

    {:noreply, socket}
  end

  # The Pipelines badge: the innermost pipeline's flow, read on the click,
  # else the executions (`PipelineExecutionsLink.open_flow/4`).
  def handle_event("show_exchange_pipeline", %{"exchange-id" => exchange_id}, socket) do
    if socket.assigns[:current_user] && socket.assigns[:tenant_id] do
      {:noreply,
       PipelineExecutionsLink.open_flow(
         socket,
         exchange_id,
         socket.assigns.current_user,
         socket.assigns.tenant_id
       )}
    else
      {:noreply, notify_error(socket, "No tenant assigned")}
    end
  end

  # HTTP exchange table events - forward to parent for now since they involve
  # complex interactions (modals, downloads, etc.)
  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    if Offline.away?() and not MapSet.member?(socket.assigns.expanded_rows, row_id) do
      {:noreply, Offline.refuse_details(socket, row_id)}
    else
      toggle_expand(row_id, socket)
    end
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_host_to_ignore_list(current_user.current_tenant_id, url, current_user) do
        {:ok, _tenant} ->
          host = Settings.extract_host_from_input(url) || url

          {:noreply,
           notify_success(
             socket,
             "#{host} is now passed through: its requests are tunnelled without interception or recording."
           )}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Host is already passed through")}

        {:error, :invalid_host} ->
          Logger.warning("Could not extract host to ignore from URL #{inspect(url)}")
          {:noreply, notify_error(socket, "Could not extract host from URL")}

        {:error, reason} ->
          Logger.error("Failed to add host to ignore list for #{url}: #{inspect(reason)}")

          {:noreply,
           notify_error(socket, "Failed to update the passthrough hosts. Please try again.")}
      end
    else
      Logger.error("No tenant assigned for user when adding host to ignore list")
      {:noreply, notify_no_tenant(socket)}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_domain_to_ignore_list(current_user.current_tenant_id, url, current_user) do
        {:ok, _tenant} ->
          domain = Settings.extract_domain_from_input(url) || url

          {:noreply,
           notify_success(
             socket,
             "#{domain} and every host below it are now passed through: their requests are tunnelled without interception or recording."
           )}

        {:error, :already_ignored} ->
          {:noreply, notify_info(socket, "Domain is already passed through")}

        {:error, :invalid_domain} ->
          Logger.warning("Could not extract domain to ignore from URL #{inspect(url)}")
          {:noreply, notify_error(socket, "Could not extract domain from URL")}

        {:error, reason} ->
          Logger.error("Failed to add domain to ignore list for #{url}: #{inspect(reason)}")

          {:noreply,
           notify_error(socket, "Failed to update the passthrough hosts. Please try again.")}
      end
    else
      Logger.error("No tenant assigned for user when adding domain to ignore list")
      {:noreply, notify_no_tenant(socket)}
    end
  end

  def handle_event("add_host_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_host_to_file_storage_domains(
             current_user.current_tenant_id,
             url,
             current_user
           ) do
        {:ok, _tenant, host} ->
          {:noreply, notify_success(socket, "Added #{host} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Host is already in the file storage domains list")}

        {:error, :invalid_host} ->
          {:noreply, notify_error(socket, "Could not extract host from URL")}

        {:error, reason} ->
          Logger.error(
            "Failed to add host to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error("No tenant assigned for user when adding host to file storage domains")
      {:noreply, notify_error(socket, "No tenant assigned")}
    end
  end

  def handle_event("add_domain_to_file_storage", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_domain_to_file_storage_domains(
             current_user.current_tenant_id,
             url,
             current_user
           ) do
        {:ok, _tenant, domain} ->
          {:noreply, notify_success(socket, "Added domain #{domain} to file storage domains")}

        {:error, :already_in_list} ->
          {:noreply, notify_info(socket, "Domain is already in the file storage domains list")}

        {:error, :invalid_domain} ->
          {:noreply, notify_error(socket, "Could not extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "Failed to add domain to file storage domains for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update file storage domains")}
      end
    else
      Logger.error("No tenant assigned for user when adding domain to file storage domains")
      {:noreply, notify_error(socket, "No tenant assigned")}
    end
  end

  def handle_event("stop_recording_host", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.remove_host_from_recorded_list(
             current_user.current_tenant_id,
             url,
             current_user
           ) do
        {:ok, _tenant, removed_entry} ->
          {:noreply,
           notify_success(
             socket,
             "Stopped recording #{removed_entry}. Future requests will be passed through without recording."
           )}

        {:error, :not_recorded} ->
          {:noreply, notify_info(socket, "Host is not in the recorded list")}

        {:error, :invalid_host} ->
          Logger.warning("Could not extract host to stop recording from URL #{inspect(url)}")
          {:noreply, notify_error(socket, "Could not extract host from URL")}

        {:error, reason} ->
          Logger.error("Failed to remove host from recorded list for #{url}: #{inspect(reason)}")

          {:noreply, notify_error(socket, "Failed to update recorded list. Please try again.")}
      end
    else
      Logger.error("No tenant assigned for user when removing host from recorded list")
      {:noreply, notify_no_tenant(socket)}
    end
  end

  def handle_event("stop_recording_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.remove_domain_from_recorded_list(
             current_user.current_tenant_id,
             url,
             current_user
           ) do
        {:ok, _tenant, removed_entry} ->
          {:noreply,
           notify_success(
             socket,
             "Stopped recording #{removed_entry}. The domain and every host below it will be passed through without recording."
           )}

        {:error, :not_recorded} ->
          {:noreply, notify_info(socket, "Domain is not in the recorded list")}

        {:error, :invalid_domain} ->
          Logger.warning("Could not extract domain to stop recording from URL #{inspect(url)}")
          {:noreply, notify_error(socket, "Could not extract domain from URL")}

        {:error, reason} ->
          Logger.error(
            "Failed to remove domain from recorded list for #{url}: #{inspect(reason)}"
          )

          {:noreply, notify_error(socket, "Failed to update recorded list. Please try again.")}
      end
    else
      Logger.error("No tenant assigned for user when removing domain from recorded list")
      {:noreply, notify_no_tenant(socket)}
    end
  end

  def handle_event("extract_cert_from_exchange", %{"exchange_id" => exchange_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    # Validate UUID format before querying
    case Ecto.UUID.cast(exchange_id) do
      :error ->
        Logger.warning(
          "Certificate extraction refused: invalid exchange id #{inspect(exchange_id)}"
        )

        {:noreply, notify_error(socket, "Invalid exchange ID")}

      {:ok, _uuid} ->
        case Ash.get(HttpExchange, exchange_id, actor: current_user, tenant: tenant_id) do
          {:ok, exchange} ->
            case URI.parse(exchange.url) do
              %URI{host: host, port: port, scheme: scheme} when not is_nil(host) ->
                port = port || if scheme == "https", do: 443, else: 80

                redirect_url =
                  "/tenants/#{tenant_id}?tenants_tab=ssl_verification&extract_host=#{host}&extract_port=#{port}"

                {:noreply,
                 socket
                 |> put_flash(:info, "Redirecting to extract certificate from #{host}:#{port}")
                 |> redirect(to: redirect_url)}

              _ ->
                Logger.warning(
                  "Certificate extraction refused: no host in #{inspect(exchange.url)}"
                )

                {:noreply, notify_error(socket, "Could not extract host from URL")}
            end

          {:error, error} ->
            Logger.error("Failed to find exchange #{exchange_id}: #{inspect(error)}")
            {:noreply, notify_error(socket, "Could not find exchange")}
        end
    end
  end

  def handle_event("download_body", params, socket) do
    {:noreply, download_body(socket, params)}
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
      Logger.warning("[HttpTab] Refused create_probe: probes feature is disabled")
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
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, SaveAsExample.start(socket, request_id, user, tenant_id, "ProxyMonitor.HttpTab")}
  end

  # Save as pipeline test (spec 067): saved at once when one pipeline ran
  # on the exchange, else the owner dialog opens. The trace modal's menu
  # targets this component too.
  def handle_event("create_pipeline_test", %{"request_id" => request_id}, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    {:noreply,
     SavePipelineTest.start(socket, request_id, user, tenant_id, "ProxyMonitor.HttpTab")}
  end

  def handle_event("save_pipeline_test_owner", params, socket) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns
    {:noreply, SavePipelineTest.choose(socket, params, user, tenant_id, "ProxyMonitor.HttpTab")}
  end

  def handle_event("cancel_pipeline_test_owner", _params, socket),
    do: {:noreply, SavePipelineTest.cancel(socket)}

  # "Called by" in an expanded call: the exchange whose pipeline made it, as
  # the only row of the table (the ID filter), opened. The rest of the filters
  # go, as with "Show Traffic" on a connection: a filter the parent does not
  # pass would hide it.
  def handle_event("show_parent_exchange", %{"id" => parent_id}, socket) do
    case Ecto.UUID.cast(parent_id) do
      {:ok, parent_id} ->
        expanded_rows = MapSet.new([parent_id])
        RowExpansion.notify(@expanded_param, expanded_rows)

        socket =
          socket
          |> assign(:expanded_rows, expanded_rows)
          |> assign(:last_expanded_exchange_id, parent_id)
          |> assign(:filter_ref, nil)
          |> apply_filters_immediately(Map.put(default_filters(), "id", parent_id))

        {:noreply, socket}

      :error ->
        Logger.warning(
          "[HTTP Tab] show_parent_exchange with a malformed id: #{inspect(parent_id)}"
        )

        {:noreply, socket}
    end
  end

  # The "Correlation" chip's remove button, likewise.
  def handle_event("remove_correlation_filter", _params, socket) do
    filters = Map.put(socket.assigns.filters, "correlation_id", "")

    socket =
      socket
      |> assign(:filter_ref, nil)
      |> apply_filters_immediately(filters)

    {:noreply, socket}
  end

  # The "Trace" chip's remove button: that filter goes, the others stay.
  def handle_event("remove_trace_filter", _params, socket) do
    filters = Map.put(socket.assigns.filters, "trace_id", "")

    socket =
      socket
      |> assign(:filter_ref, nil)
      |> apply_filters_immediately(filters)

    {:noreply, socket}
  end

  # The "Calls of" chip's remove button: that filter goes, the others stay.
  def handle_event("remove_parent_exchange_filter", _params, socket) do
    filters = Map.put(socket.assigns.filters, "parent_exchange_id", "")

    socket =
      socket
      |> assign(:filter_ref, nil)
      |> apply_filters_immediately(filters)

    {:noreply, socket}
  end

  # Navigate to Connections tab filtered by a specific connection ID
  def handle_event("show_connection", %{"connection-id" => conn_id, "type" => type}, socket) do
    subtab = if type == "inbound", do: "inbound", else: "outbound"

    filter_params =
      %{
        "monitor_tab" => "connections",
        "connection_id" => conn_id,
        "connection_subtab" => subtab
      }
      |> put_time_range_params(socket)

    notify_parent({:url_params_changed, filter_params})
    {:noreply, socket}
  end

  # The raw body is fetched here rather than shipped with every expanded row.
  # Rendering both copies up front doubled the diff for an expanded exchange
  # (a 75 KB body cost 150 KB on the wire and ~600ms of client render time),
  # and almost no expansion is ever followed by a click on Raw.
  def handle_event("show_raw_body", params, socket) do
    %{body_id: body_id, record_id: record_id, record_type: record_type} =
      extract_body_display_params(params)

    body_type = extract_body_type_from_id(body_id)
    tenant_id = body_scope(socket, record_id, record_type, body_type)

    # DataMasker reads the prefixed columns (response_text_body and friends),
    # so it needs the whole exchange: the "probe"/"response" lookup clauses
    # hand back a flattened map whose keys it cannot find, and every body would
    # come back empty.
    record =
      find_record_by_id_and_type_from_db(
        record_id,
        record_lookup_type(record_type),
        socket.assigns[:current_user]
      )

    payload =
      case get_record_displayable_content(record, tenant_id, body_type, record_type) do
        {:ok, :text, content} ->
          %{"body_id" => body_id, "is_prettified" => false, "content" => content}

        _ ->
          %{"body_id" => body_id, "is_prettified" => false}
      end

    {:noreply, push_event(socket, "update_body_display", payload)}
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

  def handle_event("expand_nested_json", params, socket) do
    %{body_id: body_id, record_id: record_id, record_type: record_type} =
      extract_body_display_params(params)

    body_type = extract_body_type_from_id(body_id)
    tenant_id = body_scope(socket, record_id, record_type, body_type)

    record =
      find_record_by_id_and_type_from_db(
        record_id,
        record_lookup_type(record_type),
        socket.assigns[:current_user]
      )

    content = get_record_displayable_content(record, tenant_id, body_type, record_type)

    {:noreply, expand_nested_json_content(socket, body_id, content)}
  end

  def handle_event("prettify_body", params, socket) do
    %{body_id: body_id, record_id: record_id, record_type: record_type} =
      extract_body_display_params(params)

    body_type = extract_body_type_from_id(body_id)
    tenant_id = body_scope(socket, record_id, record_type, body_type)

    has_nested =
      detect_nested_json_for_prettify(record_id, record_type, body_type, tenant_id, socket)

    event_payload = build_prettify_event_payload(body_id, has_nested)

    {:noreply, push_event(socket, "update_body_display", event_payload)}
  end

  # The peek button beside a masked value: the stored value of that one
  # ref, for a viewer who may look at it (MaskingReveal.peek/3 reads the
  # permission again). Only that value and its button change, in place: the
  # row is not inserted again, which would morph it back to what the server
  # renders and move the page under the viewer.
  def handle_event("reveal_masked_value", %{"row" => ref}, socket) do
    had_peeked? = MaskingReveal.had_peeked?(socket)

    case MaskingReveal.peek(socket, ref, "HttpTab") do
      {:ok, socket, _ref} ->
        {:noreply, socket}

      {:error, socket, message} ->
        {:noreply, socket |> reload_for_masking(had_peeked?) |> notify_error(message)}
    end
  end

  def handle_event("hide_masked_value", %{"row" => ref}, socket) do
    case MaskingReveal.hide(socket, ref, "HttpTab") do
      {:redraw, socket, %{row_id: row_id}} -> {:noreply, redraw_peeked_row(socket, row_id)}
      {socket, _ref} -> {:noreply, socket}
    end
  end

  def handle_event("show_response_modal", params, socket) do
    # Forward to parent for modal display
    notify_parent({:show_response_modal, params})
    {:noreply, socket}
  end

  # Private functions

  defp notify_no_tenant(socket) do
    notify_error(
      socket,
      "You must be assigned to a tenant to use this feature. Please contact your administrator."
    )
  end

  defp do_clear_filters(socket) do
    initial_filters = default_filters()

    notify_parent({:url_params_changed, %{}})
    notify_parent({:clear_filters_storage, nil})

    socket
    |> put_filters(initial_filters)
    |> assign(:filter_errors, %{})
    |> assign(:active_filter_count, 0)
    |> assign(:http_page, 1)
    |> load_http_data()
  end

  # send(self(), ...) here targets the *parent* LiveView (ProxyMonitorLive), not this
  # LiveComponent. LiveComponents share the parent's process, so self() is the parent PID.
  # ProxyMonitorLive.handle_info/2 receives these messages to track selected_exchange_id.
  defp track_expanded_exchange(true, row_id, _updated_rows, _last_expanded) do
    send(self(), {:palette_exchange_selected, row_id})
  end

  defp track_expanded_exchange(false, _row_id, updated_rows, last_expanded) do
    if MapSet.size(updated_rows) == 0 do
      send(self(), :palette_exchange_deselected)
    else
      # Prefer the most-recently expanded row rather than an arbitrary MapSet member.
      # MapSet.to_list/1 returns elements in hash order, so hd() would be non-deterministic.
      selected =
        if last_expanded && MapSet.member?(updated_rows, last_expanded),
          do: last_expanded,
          else: updated_rows |> MapSet.to_list() |> hd()

      send(self(), {:palette_exchange_selected, selected})
    end
  end

  defp maybe_auto_pause(%{auto_pause_enabled: false}, _is_expanding, _updated_rows), do: :ok

  defp maybe_auto_pause(assigns, is_expanding, updated_rows) do
    cond do
      is_expanding and not assigns.paused ->
        send(self(), {:http_tab, {:auto_pause_on_expand, true}})

      not is_expanding and assigns.auto_paused and MapSet.size(updated_rows) == 0 ->
        send(self(), {:http_tab, {:auto_pause_on_expand, false}})

      true ->
        :ok
    end
  end

  defp default_filters do
    %{
      "id" => "",
      "methods" => [],
      "status" => "",
      "protocol" => "",
      "client_protocol" => "",
      "direction" => "",
      "termination" => "",
      "upstream" => "",
      "on_error" => "",
      # The environment the request ran in (`EnvironmentTag`): "" any,
      # "none", or an environment's id. Licensed; see `sanitize_filters/2`.
      "environment" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      # The calls one exchange's pipeline made (T162): set by the "N calls"
      # link and the URL, shown as a removable chip rather than a field.
      "parent_exchange_id" => "",
      # One trace's exchanges (feature 054): set by an expanded exchange's
      # trace panel and the URL, shown as a removable chip like the above.
      "trace_id" => "",
      # The exchanges with one value of the tenant's correlation header: set
      # by the URL and by the trace modal's footer, a chip likewise.
      "correlation_id" => "",
      # The simulation runs' exchanges: "" any, "only", "without", or a run's
      # id, which its page's link sets and a chip shows. Hidden while the
      # tenant's simulator is off; see `sanitize_filters/2`.
      "simulation" => "",
      "row_limit" => "500"
    }
  end

  defp default_rate_limit_stats do
    %{
      http_mode: :normal,
      websocket_mode: :normal,
      http: %{},
      websocket: %{}
    }
  end

  defp handle_date_range_change(socket, date_from, date_to) do
    # The URL is sent the dates as they were picked, so the page can say that
    # it shortened them; the tab shows and reads the shortened ones.
    {picked_from, picked_to} = {date_from, date_to}

    {date_from, date_to} =
      RangeLimit.dates(
        date_from,
        date_to,
        socket.assigns.range_limit,
        socket.assigns.timezone,
        socket.assigns[:paused_at]
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:http_page, 1)
        |> load_http_data()
      else
        socket
      end

    url_params =
      socket.assigns.filters
      |> filters_to_url_params()
      |> Map.merge(%{"date_from" => picked_from, "date_to" => picked_to})

    notify_parent({:url_params_changed, url_params})

    {:noreply, socket}
  end

  defp process_http_batch(socket, batch) do
    # Build sets to detect when both :new_request and :new_exchange for the same ID
    # are in the same batch. In that case, we skip inserting the pending row
    # and insert the completed exchange directly (optimization to avoid flicker).
    # Single pass to build both sets efficiently.
    #
    # The sets are still needed even with @pending_defer_ms holding pending rows
    # back: a batch is a queue, so a completion CAN be read before the request it
    # belongs to, and then there is nothing deferred to cancel yet.
    {request_ids_in_batch, exchange_ids_in_batch} =
      Enum.reduce(batch.messages, {MapSet.new(), MapSet.new()}, fn
        {:new_request, req}, {req_set, ex_set} ->
          {MapSet.put(req_set, req.id), ex_set}

        {:new_exchange, exchange}, {req_set, ex_set} ->
          {req_set, MapSet.put(ex_set, exchange.id)}

        _, acc ->
          acc
      end)

    # One window for the whole batch: `id_window/1` reads the clock, and every
    # message in a batch is judged against the same reload query anyway.
    window = id_window(socket)

    # Process each message in the batch
    socket =
      Enum.reduce(batch.messages, socket, fn message, acc_socket ->
        case message do
          {:new_request, request} ->
            # Skip pending row if the completed exchange is in the same batch
            if MapSet.member?(exchange_ids_in_batch, request.id) do
              acc_socket
            else
              defer_pending_row(acc_socket, request)
            end

          {:new_exchange, exchange} ->
            id = to_string(exchange.id)
            deferred? = Map.has_key?(acc_socket.assigns.deferred_pending, id)

            # Drop what was deferred whichever branch runs below. Leaving the
            # entry behind on the request_ids_in_batch path would flush a
            # pending row on top of this completed one a window later, and the
            # completion that would have cleared it is already consumed.
            acc_socket =
              if deferred?,
                do: update(acc_socket, :deferred_pending, &Map.delete(&1, id)),
                else: acc_socket

            if deferred? or MapSet.member?(request_ids_in_batch, exchange.id) do
              # The request was in this batch, or is still being held back: no
              # pending row ever reached the client, so insert the completed
              # exchange directly.
              process_completed_exchange_direct(acc_socket, exchange, window)
            else
              # Ran longer than @pending_defer_ms: its pending row is on the
              # client, so update it in place.
              process_new_exchange(acc_socket, exchange, window)
            end

          {:drop_pending_exchange, id} ->
            drop_pending_exchange(acc_socket, to_string(id))

          _ ->
            acc_socket
        end
      end)

    schedule_deferred_pending_flush(socket)
  end

  # A pipeline's Configuration step turned recording off for this exchange
  # after its pending row was broadcast (`Streaming.Recording`). No
  # completion follows, so the row would show "Pending" forever: remove it,
  # or forget it while it is still held back by @pending_defer_ms. An id this
  # tab never showed is a no-op.
  defp drop_pending_exchange(socket, id) do
    socket = socket |> update(:deferred_pending, &Map.delete(&1, id)) |> landed([id])

    if MapSet.member?(socket.assigns.pending_ids, id) do
      socket
      |> stream_delete(:http_exchanges, %{id: id})
      |> update(:pending_ids, &MapSet.delete(&1, id))
    else
      socket
    end
  end

  # Holds a request's pending row rather than inserting it, with its own
  # deadline. The request is resolved here, not at flush time, so a deferred row
  # carries exactly what it would have carried before.
  #
  # The deadline is per entry, not per timer. One shared timer armed by the
  # first deferral would flush everything that joined later with only the
  # remainder of that window — on a steady stream almost every row would be
  # inserted early and still cost two renders, which is exactly what this is
  # here to avoid.
  defp defer_pending_row(socket, request_or_id) do
    request = resolve_request(request_or_id, socket)

    if request do
      pending = build_pending_exchange(request)
      deadline = System.monotonic_time(:millisecond) + @pending_defer_ms
      # Arrival order, which the map cannot preserve and the millisecond
      # deadline cannot separate under load. Flush order is display order.
      seq = System.unique_integer([:monotonic])

      update(
        socket,
        :deferred_pending,
        &Map.put(&1, to_string(pending.id), {pending, deadline, seq})
      )
    else
      socket
    end
  end

  # Batches only arrive when there is traffic, so a lone slow request would
  # never get its pending row without a timer. `self()` in a LiveComponent is
  # the parent LiveView, which routes the message back to us; the parent
  # supplies the component id, since ours is not in assigns (the update/2
  # clauses above never merge the incoming assigns).
  defp schedule_deferred_pending_flush(socket) do
    deferred = socket.assigns.deferred_pending

    if map_size(deferred) > 0 and is_nil(socket.assigns.deferred_pending_timer) do
      earliest = deferred |> Map.values() |> Enum.map(&elem(&1, 1)) |> Enum.min()
      delay = max(earliest - System.monotonic_time(:millisecond), 1)
      ref = Process.send_after(self(), :flush_deferred_pending, delay)
      assign(socket, :deferred_pending_timer, ref)
    else
      socket
    end
  end

  # Insert the rows whose deadline has passed: those exchanges are still running
  # and really are pending. Anything deferred more recently keeps waiting, and
  # the timer is re-armed for whichever of those comes due first.
  #
  # The due rows are sorted back into arrival order first. Every insert lands at
  # position 0, so the order they are written in is the order the tail shows
  # them in, reversed — and a map hands them over in hash order, not the order
  # they were deferred in.
  defp flush_deferred_pending(socket) do
    now = System.monotonic_time(:millisecond)

    {due, waiting} =
      Enum.split_with(socket.assigns.deferred_pending, fn {_id, {_pending, deadline, _seq}} ->
        deadline <= now
      end)

    window = id_window(socket)

    socket =
      due
      |> Enum.sort_by(fn {_id, {_pending, _deadline, seq}} -> seq end)
      |> Enum.reduce(socket, fn {_id, {pending, _deadline, _seq}}, acc ->
        acc
        |> update(:pending_ids, &MapSet.put(&1, to_string(pending.id)))
        |> handle_exchange_update(pending, :pending, window)
      end)
      |> took_off(due)

    socket
    |> assign(:deferred_pending, Map.new(waiting))
    |> assign(:deferred_pending_timer, nil)
    |> schedule_deferred_pending_flush()
  end

  # Past this many the oldest are forgotten: a node that dies takes its
  # requests' endings with it.
  @max_in_flight 1_000

  defp took_off(socket, []), do: socket

  defp took_off(socket, due) do
    in_flight =
      Enum.into(due, socket.assigns.in_flight, fn {id, {pending, _deadline, seq}} ->
        {id, {pending, seq}}
      end)

    excess = map_size(in_flight) - @max_in_flight

    in_flight =
      if excess > 0,
        do: in_flight |> by_arrival() |> Enum.drop(excess) |> Map.new(),
        else: in_flight

    socket |> assign(:in_flight, in_flight) |> publish_counts()
  end

  defp landed(socket, ids) do
    left = Map.drop(socket.assigns.in_flight, ids)

    if map_size(left) == map_size(socket.assigns.in_flight),
      do: socket,
      else: socket |> assign(:in_flight, left) |> publish_counts()
  end

  defp by_arrival(in_flight), do: Enum.sort_by(in_flight, fn {_id, {_row, seq}} -> seq end)

  # What the sidebar's quick filters say, told to the page when it changed:
  # the last read's figures and the requests in flight that the other
  # filters let through. Nothing is known to be in flight while paused.
  defp publish_counts(socket) do
    in_progress = if socket.assigns.paused, do: nil, else: length(in_flight_rows(socket))
    counts = Map.put(socket.assigns.row_counts || %{}, :in_progress, in_progress)

    if counts != socket.assigns.published_counts, do: notify_parent({:quick_counts, counts})

    socket = assign(socket, :published_counts, counts)

    if in_progress && in_progress_only?(socket.assigns.filters),
      do: assign(socket, :displayed_count, in_progress),
      else: socket
  end

  defp in_flight_rows(%{assigns: %{in_flight: in_flight}}) when in_flight == %{}, do: []

  defp in_flight_rows(socket) do
    window = id_window(socket)
    filters = Map.put(socket.assigns.filters, "status", "")

    for {_id, {row, _seq}} <- by_arrival(socket.assigns.in_flight),
        live_row_passes_filters?(socket, row, window, filters),
        do: row
  end

  # In progress lists what the database does not hold yet, so its rows are
  # put back after a load: oldest first, as each goes in at the top.
  defp show_in_flight(socket) do
    if in_progress_only?(socket.assigns.filters) and not socket.assigns.paused and
         socket.assigns.http_page == 1 do
      Enum.reduce(in_flight_rows(socket), socket, fn row, acc ->
        acc
        |> update(:pending_ids, &MapSet.put(&1, to_string(row.id)))
        |> stream_insert(:http_exchanges, row, at: 0, limit: @page_size)
      end)
    else
      socket
    end
  end

  defp in_progress_only?(filters), do: String.trim(filters["status"] || "") == "pending"

  defp resolve_request(%{id: _id, method: _} = request, _socket), do: request

  defp resolve_request(%{id: id}, socket) do
    current_user = socket.assigns[:current_user]
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system
    # `build_pending_exchange/1` reads `pipelines_applied`, a calculation:
    # unloaded it would be an `Ash.NotLoaded`, which is truthy.
    opts = [actor: actor, authorize?: current_user != nil, load: @derived_exchange_fields]
    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, id, opts) do
      {:ok, req} -> req
      _ -> nil
    end
  end

  defp resolve_request(_, _socket), do: nil

  defp build_pending_exchange(request) do
    # Include fields needed for table display and expanded view
    # Headers and query_params are included from the broadcast for pending requests
    %{
      id: request.id,
      method: request.method,
      url: request.url,
      requested_at: request.requested_at,
      status_code: nil,
      pipelines_applied: Map.get(request, :pipelines_applied, false),
      applied_pipeline_ids: Map.get(request, :applied_pipeline_ids, []),
      applied_pipeline_revisions: Map.get(request, :applied_pipeline_revisions, %{}),
      client_protocol: Map.get(request, :client_protocol, "HTTP/1.1"),
      # Include headers and query_params from broadcast for pending row expansion
      request_headers: Map.get(request, :request_headers, %{}),
      query_params: Map.get(request, :query_params, %{}),
      client_ip: Map.get(request, :client_ip),
      # Include request body preview for filtering pending requests
      request_body_preview: Map.get(request, :request_body_preview),
      # Streaming codecs stamp the direction on the pending broadcast; the
      # legacy CONNECT-failure broadcast doesn't (it is forward-only).
      direction: Map.get(request, :direction, :forward),
      # The Trace, Correlation and Simulation filters match on them.
      trace_id: Map.get(request, :trace_id),
      correlation_id: Map.get(request, :correlation_id),
      simulation_run_id: Map.get(request, :simulation_run_id),
      expanded: false
    }
  end

  # Handle completed exchange arriving in the same batch as its request.
  # Since we skipped inserting the pending row, we just insert directly (no delete needed).
  defp process_completed_exchange_direct(socket, exchange, window) do
    # When paused, parent tracks pending_updates and doesn't forward to us
    if socket.assigns.paused do
      socket
    else
      # Check if exchange passes filters
      passes_filters =
        live_row_passes_filters?(socket, exchange, window)

      if socket.assigns.http_page == 1 and passes_filters do
        # Convert to minimal map and insert directly
        updated_exchange =
          exchange
          |> Map.take(exchange_base_fields())
          |> Map.put(:expanded, false)

        socket
        |> maybe_trim_expanded_state()
        |> stream_insert(:http_exchanges, updated_exchange, at: 0, limit: @page_size)
      else
        if socket.assigns.http_page != 1 do
          update(socket, :new_messages_count, &(&1 + 1))
        else
          socket
        end
      end
    end
  end

  defp process_new_exchange(socket, exchange, window) do
    # Check if exchange passes filters BEFORE stripping fields
    # This allows filtering on body/headers which aren't kept in the minimal map
    passes_filters =
      live_row_passes_filters?(socket, exchange, window)

    # Convert to minimal map to reduce memory usage
    # Note: expanded_rows contains string IDs (from phx-value-id)
    was_expanded = MapSet.member?(socket.assigns.expanded_rows, to_string(exchange.id))

    socket =
      socket
      |> update(:pending_ids, &MapSet.delete(&1, to_string(exchange.id)))
      |> landed([to_string(exchange.id)])

    updated_exchange =
      exchange
      |> Map.take(exchange_base_fields())
      |> Map.put(:expanded, was_expanded)

    # Handle the exchange update, passing whether it passes filters
    socket = handle_exchange_update(socket, updated_exchange, passes_filters)

    if was_expanded do
      render_expanded_row(socket, exchange.id)
    else
      socket
    end
  end

  # Handle completed exchange update.
  # passes_filters is computed on the full exchange before stripping fields.
  defp handle_exchange_update(socket, exchange, passes_filters) do
    if socket.assigns.paused do
      socket
    else
      if socket.assigns.http_page == 1 do
        if passes_filters do
          # Update in place - same ID as pending row, so LiveView updates the DOM element
          socket
          |> maybe_trim_expanded_state()
          |> stream_insert(:http_exchanges, exchange, at: 0, limit: @page_size)
        else
          # Exchange doesn't pass filters - remove by ID
          stream_delete(socket, :http_exchanges, exchange)
        end
      else
        update(socket, :new_messages_count, &(&1 + 1))
      end
    end
  end

  # Handle new pending request
  defp handle_exchange_update(socket, exchange, :pending, window) do
    # When paused, parent tracks pending_updates and doesn't forward to us
    if socket.assigns.paused do
      socket
    else
      # Only stream updates when on page 1 - otherwise just count new messages
      if socket.assigns.http_page == 1 do
        # Check if exchange passes current filters before inserting
        if live_row_passes_filters?(socket, exchange, window) do
          # New pending request - insert at top
          socket
          |> maybe_trim_expanded_state()
          |> stream_insert(:http_exchanges, exchange, at: 0, limit: @page_size)
        else
          socket
        end
      else
        # Not on page 1 - just increment the new messages counter
        update(socket, :new_messages_count, &(&1 + 1))
      end
    end
  end

  # A live row is matched in memory, not in SQL, so it must first be masked
  # the way the SQL predicates mask a stored row (MaskedSearch) — otherwise a
  # header, query-param or body filter would admit a live row on the strength
  # of a value the screen hides. Only the copy used for matching is masked;
  # the row that is streamed is the one received. Rows are masked only while
  # a content filter, or the Correlation filter, is set.
  defp live_row_passes_filters?(socket, exchange, window),
    do: live_row_passes_filters?(socket, exchange, window, socket.assigns.filters)

  defp live_row_passes_filters?(socket, exchange, window, filters) do
    filters_lc = socket.assigns.filters_lowercase

    exchange =
      if content_filtered?(filters_lc) or
           filters["correlation_id"] not in [nil, ""] do
        MaskedSearch.mask_for_matching(exchange, MaskedSearch.config(socket.assigns.search_scope))
      else
        exchange
      end

    exchange_passes_filters?(exchange, filters, filters_lc, window)
  end

  defp content_filtered?(filters_lc) do
    Enum.any?([:body_terms, :headers_terms, :query_params_terms], &Map.get(filters_lc, &1))
  end

  @doc """
  Whether a live exchange belongs in the stream under the current filters.

  `window` is the `{from_id, to_id}` pair from `id_window/1`, or `nil` for an
  unbounded window. It is a required argument rather than an optional one on
  purpose: the whole failure mode this guards against is a caller that forgets
  a rule the database query applies, and a default would hide exactly that.

  Must stay in step with `apply_exchange_filters/2` and
  `apply_date_range_filter/3`, which is what the reload applies. When the two
  disagree, a row appears live and then vanishes on the next refresh (or the
  reverse). `HttpTabFilterOracleTest` is a property test over that agreement.
  """
  def exchange_passes_filters?(exchange, filters, filters_lc, window) do
    # Use short-circuit evaluation for efficiency - stop at first non-match
    # Uses precomputed lowercase filter values (filters_lc) for text matching
    exchange_within_window?(exchange, window) and
      exchange_passes_basic_filters?(exchange, filters, filters_lc) and
      exchange_passes_content_filters?(exchange, filters, filters_lc)
  end

  defp exchange_passes_basic_filters?(exchange, filters, filters_lc) do
    exchange_method_matches?(exchange, filters["methods"]) and
      exchange_passes_id_filters?(exchange, filters) and
      exchange_url_matches?(exchange, filters_lc.url_terms) and
      exchange_status_matches?(exchange, filters["status"]) and
      exchange_protocol_matches?(exchange, filters["protocol"]) and
      exchange_client_protocol_matches?(exchange, filters["client_protocol"]) and
      exchange_passes_outcome_filters?(exchange, filters) and
      exchange_response_time_matches?(exchange, filters)
  end

  defp exchange_passes_outcome_filters?(exchange, filters) do
    exchange_direction_matches?(exchange, filters["direction"]) and
      exchange_termination_matches?(exchange, filters["termination"]) and
      exchange_outcome_matches?(exchange, filters) and
      EnvironmentTag.matches?(Map.get(exchange, :environment_id), filters["environment"])
  end

  defp exchange_passes_id_filters?(exchange, filters) do
    exchange_id_matches?(exchange, filters["id"]) and
      exchange_connection_id_matches?(exchange, filters["connection_id"]) and
      exchange_parent_matches?(exchange, filters["parent_exchange_id"]) and
      exchange_trace_matches?(exchange, filters["trace_id"]) and
      exchange_correlation_matches?(exchange, filters["correlation_id"]) and
      exchange_simulation_matches?(exchange, filters["simulation"])
  end

  defp exchange_passes_content_filters?(exchange, filters, filters_lc) do
    exchange_body_matches?(exchange, filters_lc.body_terms) and
      exchange_headers_matches?(exchange, filters_lc.headers_terms) and
      exchange_query_params_matches?(exchange, filters_lc.query_params_terms) and
      exchange_request_body_size_matches?(exchange, filters["request_body_size"]) and
      exchange_response_body_size_matches?(exchange, filters["response_body_size"])
  end

  # `QueryBuilder.apply_id_filter/2` and `apply_connection_id_filter/2` take
  # one full UUID as given; a value that is not one matches no row (the panel
  # shows its error and does not load, so that arm is the query's mirror
  # rather than a path the tab reaches). The connection id matches EITHER
  # connection column.
  defp exchange_id_matches?(exchange, id_filter) do
    uuid_filter_matches?(id_filter, &(normalize_uuid(Map.get(exchange, :id)) == &1))
  end

  defp exchange_connection_id_matches?(exchange, conn_id) do
    uuid_filter_matches?(conn_id, fn wanted ->
      normalize_uuid(Map.get(exchange, :inbound_connection_id)) == wanted or
        normalize_uuid(Map.get(exchange, :outbound_connection_id)) == wanted
    end)
  end

  defp exchange_parent_matches?(exchange, parent_id) do
    uuid_filter_matches?(
      parent_id,
      &(normalize_uuid(Map.get(exchange, :parent_exchange_id)) == &1)
    )
  end

  # The live twin of `QueryBuilder.apply_trace_filter/2`: the row's trace
  # (`TraceContext.effective/1`: its stored `trace_id`, else its own id, so
  # the root of a minted trace is a member). A value that is not a trace
  # matches no row, as the query does.
  defp exchange_trace_matches?(_exchange, trace) when trace in [nil, ""], do: true

  defp exchange_trace_matches?(exchange, trace) do
    case TraceContext.from_input(trace) do
      {:ok, wanted} -> exchange_trace(exchange) == wanted
      :error -> false
    end
  end

  # The live twin of `QueryBuilder.apply_correlation_filter/2`. A row whose
  # correlation header is masked holds "" here (`MaskedSearch.mask_for_matching/2`).
  defp exchange_correlation_matches?(_exchange, value) when value in [nil, ""], do: true

  defp exchange_correlation_matches?(exchange, value),
    do: Map.get(exchange, :correlation_id) == value

  # The live twin of `QueryBuilder.apply_simulation_filter/2`, which ignores
  # a value it does not know.
  defp exchange_simulation_matches?(exchange, value) do
    run_id = Map.get(exchange, :simulation_run_id)

    case QueryBuilder.parse_simulation_filter(value) do
      :only -> not is_nil(run_id)
      :without -> is_nil(run_id)
      {:run, wanted} -> normalize_uuid(run_id) == wanted
      ignored when ignored in [:all, :error] -> true
    end
  end

  defp exchange_trace(exchange) do
    normalize_uuid(Map.get(exchange, :trace_id)) || normalize_uuid(Map.get(exchange, :id))
  end

  defp uuid_filter_matches?(value, _match?) when value in [nil, ""], do: true

  defp uuid_filter_matches?(value, match?) do
    case Ecto.UUID.cast(value) do
      {:ok, wanted} -> match?.(wanted)
      :error -> false
    end
  end

  defp normalize_uuid(nil), do: nil

  defp normalize_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, uuid} -> uuid
      :error -> nil
    end
  end

  # The reload always bounds the scan by the tab's time range, and it does so
  # on the UUIDv7 primary key rather than on `requested_at`
  # (`apply_date_range_filter/3`). Both bounds are lowercase hex UUIDs, so a
  # binary comparison here orders them the same way Postgres orders the uuid
  # column.
  defp exchange_within_window?(_exchange, nil), do: true

  defp exchange_within_window?(exchange, {from_id, to_id}) do
    id = exchange |> Map.get(:id) |> to_string() |> String.downcase()

    (is_nil(from_id) or id >= from_id) and (is_nil(to_id) or id <= to_id)
  end

  defp exchange_method_matches?(_exchange, methods) when methods in [nil, [], ""], do: true

  defp exchange_method_matches?(exchange, methods) when is_list(methods) do
    exchange.method in methods
  end

  defp exchange_method_matches?(_exchange, _methods), do: true

  # url_terms is a pre-parsed list of OR terms (or nil if no filter).
  # Path only, mirroring the query's `apply_url_path_filter/3` — a live row
  # admitted on a query-string hit would vanish on the next reload.
  defp exchange_url_matches?(_exchange, nil), do: true

  defp exchange_url_matches?(exchange, url_terms) do
    exchange_url = exchange.url |> QueryBuilder.url_path() |> String.downcase()
    Enum.any?(url_terms, &String.contains?(exchange_url, &1))
  end

  defp exchange_status_matches?(_exchange, status) when status in [nil, ""], do: true

  defp exchange_status_matches?(exchange, status_filter) do
    if in_progress_only?(%{"status" => status_filter}),
      do: is_nil(exchange.status_code) and is_nil(Map.get(exchange, :termination)),
      else: status_term_matches?(exchange, status_filter)
  end

  defp status_term_matches?(exchange, status_filter) do
    status_filter
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.any?(&status_code_matches?(exchange.status_code, &1))
  end

  # No answer yet. nil sorts after every number, so `nil >= 500` is true.
  defp status_code_matches?(nil, _term), do: false
  defp status_code_matches?(code, "2xx"), do: code >= 200 and code < 300
  defp status_code_matches?(code, "3xx"), do: code >= 300 and code < 400
  defp status_code_matches?(code, "4xx"), do: code >= 400 and code < 500
  defp status_code_matches?(code, "5xx"), do: code >= 500

  defp status_code_matches?(code, term) do
    case Integer.parse(term) do
      {int, ""} -> code == int
      _ -> false
    end
  end

  # Both protocol selects send a GROUP — "http1", "http2" or "none" — not the
  # wire version stored on the row ("HTTP/1.1"), and the query resolves the
  # group in `QueryBuilder.apply_protocol_filter/2` and
  # `apply_client_protocol_filter/2`. This predicate used to compare the group
  # against the downcased wire version, so "http1" was tested against
  # "http/1.1" and never matched: every live row was hidden for as long as
  # either protocol filter was set, then reappeared on the next reload. The
  # clauses below mirror the two query functions value for value, including
  # the places where those two differ from each other.
  defp exchange_protocol_matches?(_exchange, filter) when filter in [nil, ""], do: true

  defp exchange_protocol_matches?(exchange, "http1"),
    do: Map.get(exchange, :upstream_protocol) in ["HTTP/1.0", "HTTP/1.1"]

  defp exchange_protocol_matches?(exchange, "http2"),
    do: Map.get(exchange, :upstream_protocol) == "HTTP/2"

  defp exchange_protocol_matches?(exchange, "none"),
    do: Map.get(exchange, :upstream_protocol) in [nil, ""]

  # An unrecognised value: `apply_protocol_filter/2` falls through without
  # filtering, so admit the row rather than inventing a stricter rule here.
  defp exchange_protocol_matches?(_exchange, _filter), do: true

  defp exchange_client_protocol_matches?(_exchange, filter) when filter in [nil, ""], do: true

  defp exchange_client_protocol_matches?(exchange, "http1"),
    do: Map.get(exchange, :client_protocol) in ["HTTP/1.0", "HTTP/1.1"]

  # "HTTP/2.0" too, matching `apply_client_protocol_filter/2` — which is
  # wider than the upstream clause above. Kept as-is so the two sides agree.
  defp exchange_client_protocol_matches?(exchange, "http2"),
    do: Map.get(exchange, :client_protocol) in ["HTTP/2", "HTTP/2.0"]

  defp exchange_client_protocol_matches?(exchange, "none"),
    do: Map.get(exchange, :client_protocol) in [nil, ""]

  # Here the query DOES filter on an unrecognised value, by exact equality.
  defp exchange_client_protocol_matches?(exchange, filter),
    do: Map.get(exchange, :client_protocol) == filter

  # With the reverse-proxy installation flag off, the direction filter UI is
  # hidden — drop any direction value arriving via URL params or restored
  # filter state too, so a crafted/stale query string can't drive the hidden
  # feature through the backend query anyway.
  defp sanitize_filters(filters, socket) do
    filters =
      filters
      |> SafeParams.drop_unused_markers()
      # The Environment filter is hidden while licensing does not cover
      # environments; a URL cannot drive it either.
      |> Map.update("environment", "", &EnvironmentTag.sanitize_filter/1)
      |> Map.update("simulation", "", &sanitize_simulation(&1, socket.assigns[:simulator]))

    if socket.assigns[:reverse_proxy_enabled] do
      filters
    else
      Map.put(filters, "direction", "")
    end
  end

  # Like the direction, nothing while its control is hidden. A value the
  # select cannot show is dropped, so that it says All while all rows show.
  defp sanitize_simulation(value, true) do
    case QueryBuilder.parse_simulation_filter(value) do
      :all ->
        ""

      {:run, id} ->
        id

      :error ->
        Logger.warning("[HTTP Tab] Ignoring unknown simulation filter: #{inspect(value)}")
        ""

      _only_or_without ->
        value
    end
  end

  defp sanitize_simulation(_value, _off), do: ""

  # Traffic direction filter (feature 026): "" / nil = all, "forward" =
  # outbound (explicit proxy), "reverse" = inbound (reverse-proxy ingress).
  # Rows predating the field (or pending rows from the legacy broadcast,
  # which is forward-path only) default to :forward — same default as the
  # NOT NULL DB column. Direction arrives as an atom from Ash reads and
  # broadcasts, but tolerate strings defensively.
  defp exchange_direction_matches?(_exchange, direction) when direction in [nil, ""], do: true

  defp exchange_direction_matches?(exchange, direction_filter) do
    exchange_direction =
      case Map.get(exchange, :direction) || :forward do
        atom when is_atom(atom) -> Atom.to_string(atom)
        binary when is_binary(binary) -> binary
      end

    exchange_direction == direction_filter
  end

  # Exchange termination filter (feature 038) — the live-stream twin of
  # `QueryBuilder.apply_termination_filter/2`. A broadcast map without a
  # `termination` key (or with nil — a row recorded before the feature) reads
  # as delivered, the same rule the DB predicate applies to a NULL column.
  # Unknown filter values match everything, mirroring the query side, which
  # logs and ignores them.
  defp exchange_termination_matches?(_exchange, filter) when filter in [nil, ""], do: true

  defp exchange_termination_matches?(exchange, filter) do
    termination = normalize_termination(Map.get(exchange, :termination))

    case filter do
      "completed" -> Termination.completed?(termination)
      "terminated" -> not Termination.completed?(termination)
      "client_aborted" -> termination == :client_aborted
      "upstream_aborted" -> termination == :upstream_aborted
      "proxy_refused" -> termination == :proxy_refused
      "proxy_error" -> termination == :proxy_error
      _ -> true
    end
  end

  # Upstream and On error filters — the live-stream twins of
  # `QueryBuilder.apply_upstream_filter/2` and `apply_on_error_filter/2`. A
  # broadcast map without the key (a pending row) reads as NULL, the same
  # rule the DB predicate applies to the column. Unknown filter values match
  # everything, mirroring the query side, which logs and ignores them.
  defp exchange_outcome_matches?(exchange, filters) do
    exchange_upstream_matches?(exchange, filters["upstream"]) and
      exchange_on_error_matches?(exchange, filters["on_error"])
  end

  defp exchange_upstream_matches?(_exchange, filter) when filter in [nil, ""], do: true

  defp exchange_upstream_matches?(exchange, filter)
       when filter in ~w(called not_called failed replaced),
       do: Map.get(exchange, :upstream) == filter

  defp exchange_upstream_matches?(_exchange, _filter), do: true

  defp exchange_on_error_matches?(_exchange, filter) when filter in [nil, ""], do: true
  defp exchange_on_error_matches?(exchange, "any"), do: not is_nil(Map.get(exchange, :on_error))

  defp exchange_on_error_matches?(exchange, filter) when filter in ["answered", "ran"],
    do: Map.get(exchange, :on_error) == filter

  defp exchange_on_error_matches?(_exchange, _filter), do: true

  # Ash reads and broadcasts carry the atom; tolerate the string form the
  # way `exchange_direction_matches?/2` does. An unknown string falls through
  # as-is so it can never be mistaken for `delivered`.
  defp normalize_termination(nil), do: nil
  defp normalize_termination(atom) when is_atom(atom), do: atom

  defp normalize_termination(binary) when is_binary(binary) do
    Enum.find(Termination.terminations(), binary, &(Atom.to_string(&1) == binary))
  end

  defp exchange_response_time_matches?(exchange, filters) do
    min_us = parse_ms_to_us(filters["response_time_min"])
    max_us = parse_ms_to_us(filters["response_time_max"])
    response_time = Map.get(exchange, :response_time_us)

    (is_nil(min_us) or is_nil(response_time) or response_time >= min_us) and
      (is_nil(max_us) or is_nil(response_time) or response_time <= max_us)
  end

  defp parse_ms_to_us(nil), do: nil
  defp parse_ms_to_us(val), do: if(ms = parse_integer(val), do: ms * 1000)

  # body_terms is a pre-parsed list of OR terms (or nil if no filter)
  defp exchange_body_matches?(_exchange, nil), do: true

  defp exchange_body_matches?(exchange, body_terms) do
    # Use full body if available (from DB), otherwise fall back to preview (from broadcast).
    # Preview is first 1KB - sufficient for most filter use cases.
    request_body =
      Map.get(exchange, :request_text_body) || Map.get(exchange, :request_body_preview)

    response_body =
      Map.get(exchange, :response_text_body) || Map.get(exchange, :response_body_preview)

    # If both bodies are nil, this exchange has no body content to match against.
    # For pending requests (no response yet), we can't know if the response will match,
    # so we exclude them — they'll be re-evaluated when the full exchange arrives.
    if is_nil(request_body) and is_nil(response_body) do
      false
    else
      Enum.any?(body_terms, fn term ->
        request_match = request_body && String.contains?(String.downcase(request_body), term)
        response_match = response_body && String.contains?(String.downcase(response_body), term)
        request_match || response_match
      end)
    end
  end

  # headers_terms is a pre-parsed list of OR terms (or nil if no filter)
  defp exchange_headers_matches?(_exchange, nil), do: true

  defp exchange_headers_matches?(exchange, headers_terms) do
    # The headers a reverse site dropped from the request are the client's
    # too, and match as the stored rows do (`HttpExchange`'s
    # `headers_contain`). A pending row does not carry them yet.
    headers =
      [:request_headers, :response_headers, :dropped_request_headers]
      |> Enum.map(&(exchange |> Map.get(&1) |> map_to_search_string() |> String.downcase()))

    Enum.any?(headers_terms, fn term ->
      Enum.any?(headers, &String.contains?(&1, term))
    end)
  end

  # query_params_terms is a pre-parsed list of OR terms (or nil if no filter)
  defp exchange_query_params_matches?(_exchange, nil), do: true

  defp exchange_query_params_matches?(exchange, query_params_terms) do
    query_params = map_to_search_string(Map.get(exchange, :query_params))
    Enum.any?(query_params_terms, &String.contains?(String.downcase(query_params), &1))
  end

  defp exchange_request_body_size_matches?(_exchange, size) when size in [nil, ""], do: true

  defp exchange_request_body_size_matches?(exchange, size_filter) do
    conditions = QueryBuilder.parse_size_conditions(size_filter)

    Enum.all?(conditions, fn
      {:ok, operator, size_bytes} ->
        compare_size(Map.get(exchange, :request_body_size, 0), operator, size_bytes)

      :error ->
        true
    end)
  end

  defp exchange_response_body_size_matches?(_exchange, size) when size in [nil, ""], do: true

  defp exchange_response_body_size_matches?(exchange, size_filter) do
    conditions = QueryBuilder.parse_size_conditions(size_filter)

    Enum.all?(conditions, fn
      {:ok, operator, size_bytes} ->
        compare_size(Map.get(exchange, :response_body_size, 0), operator, size_bytes)

      :error ->
        true
    end)
  end

  defp compare_size(actual, :gte, expected), do: actual >= expected
  defp compare_size(actual, :lte, expected), do: actual <= expected
  defp compare_size(actual, :gt, expected), do: actual > expected
  defp compare_size(actual, :lt, expected), do: actual < expected
  defp compare_size(actual, :eq, expected), do: actual == expected

  # Convert map to string for text searching (similar to how Postgres casts to text)
  defp map_to_search_string(nil), do: ""

  # A value that is not UTF-8 has no JSON: the filter then reads the map as
  # `inspect/1` writes it, and the row does not take the view down.
  defp map_to_search_string(map) when is_map(map) do
    case Jason.encode(map) do
      {:ok, json} -> json
      {:error, _not_text} -> inspect(map, limit: :infinity, printable_limit: :infinity)
    end
  end

  defp map_to_search_string(_other), do: ""

  defp parse_integer(""), do: nil

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(_), do: nil

  defp validate_filters(filters) do
    %{}
    |> FilterHelpers.validate_size_field(filters, "request_body_size", :request_body_size)
    |> FilterHelpers.validate_size_field(filters, "response_body_size", :response_body_size)
    |> FilterHelpers.validate_uuid_field(filters, "id", :id)
    |> FilterHelpers.validate_uuid_field(filters, "connection_id", :connection_id)
    |> FilterHelpers.validate_uuid_field(filters, "parent_exchange_id", :parent_exchange_id)
    |> FilterHelpers.validate_trace_field(filters, "trace_id", :trace_id)
  end

  defp apply_filters_immediately(socket, filters) do
    filters = sanitize_filters(filters, socket)
    # Calculate active filter count
    active_count = count_active_filters(filters)

    filter_errors =
      validate_filters(filters)
      |> then(fn errors ->
        if socket.assigns.http_time_range == :custom do
          FilterHelpers.validate_date_range_fields(
            errors,
            socket.assigns.date_from,
            socket.assigns.date_to
          )
        else
          errors
        end
      end)

    socket =
      socket
      |> put_filters(filters)
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_errors, filter_errors)
      |> assign(:http_page, 1)
      |> assign(:filter_timer, nil)

    socket =
      if map_size(filter_errors) == 0 do
        load_http_data(socket)
      else
        socket
      end

    # Notify parent to update URL
    notify_parent({:url_params_changed, filters_to_url_params(filters)})

    socket
  end

  # The ONLY way to set :filters. Real-time matching of broadcast exchanges
  # uses :filters_lowercase (precomputed OR-terms), so the two assigns must
  # never drift apart — a stale :filters_lowercase silently lets every live
  # exchange through (or filters out ones that should show, after a clear).
  # Assigning :filters directly anywhere else reintroduces that bug.
  defp put_filters(socket, filters) do
    socket
    |> assign(:filters, filters)
    |> assign(:filters_lowercase, precompute_lowercase_filters(filters))
  end

  # Precompute lowercase versions of text filter values to avoid repeated String.downcase calls
  # during real-time exchange matching. Original filter values remain unchanged for display.
  @doc false
  def precompute_lowercase_filters(filters) do
    url_lc = downcase_if_present(filters["url"])
    body_lc = downcase_if_present(filters["body"])
    headers_lc = downcase_if_present(filters["headers"])
    params_lc = downcase_if_present(filters["query_params"])

    %{
      url: url_lc,
      url_terms: if(url_lc, do: QueryBuilder.parse_or_terms(url_lc)),
      body: body_lc,
      body_terms: if(body_lc, do: QueryBuilder.parse_or_terms(body_lc)),
      headers: headers_lc,
      headers_terms: if(headers_lc, do: QueryBuilder.parse_or_terms(headers_lc)),
      query_params: params_lc,
      query_params_terms: if(params_lc, do: QueryBuilder.parse_or_terms(params_lc)),
      protocol: downcase_if_present(filters["protocol"]),
      client_protocol: downcase_if_present(filters["client_protocol"])
    }
  end

  defp downcase_if_present(nil), do: nil
  defp downcase_if_present(""), do: nil
  defp downcase_if_present(value) when is_binary(value), do: String.downcase(value)

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} when is_list(methods) -> methods != []
      {"row_limit", _} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  # The parent strips every filter key this tab owns from the URL unless the
  # message repeats it, so a time range change has to carry the filters along
  # or a reload afterwards would come back unfiltered.
  # A range picked leaves any earlier window the range's ‹ › stepped to.
  defp time_range_url_params(socket, time_range_str) do
    socket.assigns.filters
    |> filters_to_url_params()
    |> Map.merge(%{"time_range" => time_range_str, "time_at" => ""})
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      {_key, ""} -> false
      {_key, nil} -> false
      {"methods", []} -> false
      {"row_limit", _} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  # Clearing a field applies at once rather than waiting out the debounce, so
  # the rows come back the moment the text is deleted.
  #
  # Only fields the form actually submitted can count. A `phx-change` payload
  # carries every input in the form — a field the user emptied arrives as ""
  # — so a key that is absent was never on the form and cannot have been
  # cleared. `filters` carries "row_limit", which has no input in
  # `#filter-form`; reading its absence as an empty value reported a clear on
  # every single change, which made `should_debounce` permanently false and
  # ran a full query on every keystroke.
  #
  # The WebSocket sessions and messages tabs have their own copies of this
  # function. Neither shares the defect: every key in their filter maps is a
  # field on their forms.
  defp clearing_filter?(old_filters, new_filters) do
    Enum.any?(old_filters, fn {key, old_value} ->
      case Map.fetch(new_filters, key) do
        {:ok, new_value} -> non_empty?(old_value) and empty?(new_value)
        :error -> false
      end
    end)
  end

  defp non_empty?(value) when is_list(value), do: value != []
  defp non_empty?(value) when is_binary(value), do: value != ""
  defp non_empty?(nil), do: false
  defp non_empty?(_), do: true

  defp empty?(value) when is_list(value), do: value == []
  defp empty?(value) when is_binary(value), do: value == ""
  defp empty?(nil), do: true
  defp empty?(_), do: false

  @text_input_filter_fields ~w(id url query_params headers body status
                               response_time_min response_time_max
                               request_body_size response_body_size)

  defp has_text_input_changes?(old_filters, new_filters) do
    Enum.any?(@text_input_filter_fields, fn field ->
      old_filters[field] != new_filters[field]
    end)
  end

  defp notify_parent(msg) do
    send(self(), {:http_tab, msg})
  end

  defp toggle_expand(row_id, socket) do
    expanded_rows = socket.assigns.expanded_rows
    is_expanding = not MapSet.member?(expanded_rows, row_id)

    updated_rows =
      if is_expanding do
        MapSet.put(expanded_rows, row_id)
      else
        MapSet.delete(expanded_rows, row_id)
      end

    RowExpansion.notify(@expanded_param, updated_rows)

    # Track the most-recently expanded row so the palette "Copy URL" button always
    # surfaces the exchange the user just looked at, not an arbitrary set member.
    last_expanded =
      if is_expanding, do: row_id, else: socket.assigns[:last_expanded_exchange_id]

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> assign(:last_expanded_exchange_id, last_expanded)
      |> then(fn s ->
        if is_expanding do
          render_expanded_row(s, row_id)
        else
          # What was peeked at in the row goes with its panel.
          s |> MaskingReveal.forget_row(row_id) |> force_restream_exchange(row_id)
        end
      end)

    track_expanded_exchange(is_expanding, row_id, updated_rows, last_expanded)
    maybe_auto_pause(socket.assigns, is_expanding, updated_rows)

    {:noreply, socket}
  end

  # Data loading functions

  @empty_list [
    displayed_count: 0,
    expanded_rows: MapSet.new(),
    expanded_exchange_cache: %{},
    pending_ids: MapSet.new()
  ]

  # `opts[:stats]` says what the load does with the statistics panel: `:read`
  # (the default) reads the figures again, `:keep` leaves them as they are.
  # See load_http_stats/4.
  defp load_http_data(socket, opts \\ []) do
    %{filters: filters, http_page: page} = socket.assigns
    list = %{stream: :http_exchanges, page: :http_page, empty: @empty_list}

    case Offline.load(socket, list, filters, page, &read_http_data(&1, opts)) do
      %{assigns: %{left_out: true}} = socket -> without_reading(socket)
      socket -> socket
    end
  end

  # While the database is away. A page turn has closed the rows that are still
  # open on the screen.
  defp without_reading(socket) do
    open = MapSet.new(Map.keys(socket.assigns.expanded_exchange_cache))

    socket
    |> update(:expanded_rows, &MapSet.union(&1, open))
    |> show_in_flight()
    |> publish_counts()
    |> end_initial_load(:just_read)
  end

  defp read_http_data(socket, opts) do
    # The viewer asked for a page of rows: their permission is read again
    # before the query is built, and the rows are drawn masked, whatever was
    # peeked at in the rows they replace.
    socket =
      socket
      |> MaskingReveal.refresh_component("HttpTab")
      |> MaskingReveal.forget_all()

    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if tenant_id do
      socket
      |> do_load_http_data(current_user, Keyword.get(opts, :stats, :read))
      |> end_initial_load(:just_read)
    else
      Logger.warning("No tenant_id available for loading HTTP data")
      socket
    end
  end

  defp do_load_http_data(socket, current_user, stats) do
    window = list_window(socket)
    query_result = read_page(window, socket.assigns.filters, current_user, page_opts(socket))
    apply_page(socket, window, query_result, current_user, stats)
  end

  # What a page read needs of the socket, taken out so the first page can be
  # read in a task (start_initial_load/1).
  defp page_opts(socket) do
    [
      page: socket.assigns.http_page,
      per_page: socket.assigns.http_per_page,
      paused_at: socket.assigns[:paused_at],
      search_scope: socket.assigns.search_scope
    ]
  end

  # One row past the page is read as the sentinel that says a next page
  # exists (no COUNT query needed); `load_http_exchanges/5` adds it.
  defp read_page(window, filters, current_user, page_opts),
    do: load_http_exchanges(window.from_date, window.to_date, filters, current_user, page_opts)

  defp apply_page(socket, window, query_result, current_user, stats) do
    filters = socket.assigns.filters
    page = socket.assigns.http_page
    per_page = socket.assigns.http_per_page

    %{
      from_date: from_date,
      to_date: to_date,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    } = window

    {all_results, error_message, socket} =
      case query_result do
        {:ok, results} ->
          {results, nil, socket}

        {:error, :timeout} ->
          msg = "Query timed out. Try a shorter time range or fewer filters."

          {[], msg,
           push_event(socket, "notification", %{
             type: "error",
             message: msg
           })}

        {:error, _reason} ->
          msg = "Failed to load exchanges. Please try again."

          {[], msg,
           push_event(socket, "notification", %{
             type: "error",
             message: msg
           })}
      end

    {exchanges, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)

    # The page can come from the URL, so it may point past the end once rows
    # have aged out of the window or a link was shared. The list has no total
    # count, so only an empty page past the first pays for one, to find the
    # last page and show it rather than an empty table.
    last_page =
      if exchanges == [] and page > 1 and is_nil(error_message) do
        last_page(from_date, to_date, filters, current_user,
          per_page: per_page,
          paused_at: socket.assigns[:paused_at],
          search_scope: socket.assigns.search_scope
        )
      end

    if last_page && last_page < page do
      # Still the same load: a page turn that was clamped is a page turn.
      socket |> assign(:http_page, last_page) |> do_load_http_data(current_user, stats)
    else
      socket
      |> load_http_stats(error_message, window, stats)
      |> finish_load(exchanges, has_next_page, error_message, %{
        page: page,
        current_user: current_user,
        scan_capped_from: scan_capped_from,
        scan_capped_to: ScanCap.searched_to(to_date),
        scan_cap_limit: scan_cap_limit
      })
    end
  end

  # The window the list reads: the tab's time range, its lower bound pulled
  # forward by the scan cap when column filters are active (URL, headers,
  # body, etc.). The cap prevents slow full-partition scans, since those
  # columns aren't indexed, only (tenant_id, id) is.
  defp list_window(socket) do
    {from_date, to_date} = calculate_date_range(socket, socket.assigns.timezone)

    tighten_window(from_date, to_date, socket.assigns.filters, socket.assigns.tenant_id)
  end

  # The scan cap's part of list_window/1, which is the part that queries. It
  # takes no socket, so a statistics read can run it inside its task.
  defp tighten_window(from_date, to_date, filters, tenant_id) do
    {from_date, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "http_exchanges",
          active_filter_count: count_active_filters(filters)
        ],
        tenant_id
      )

    %{
      from_date: from_date,
      to_date: to_date,
      scan_capped_from: scan_capped_from,
      scan_cap_limit: scan_cap_limit
    }
  end

  # The statistics panel's figures, read over the rows the list is showing:
  # the same query, before sort and paging. A read is started with every list
  # load that can change them (`:read`) and on the parent's stats tick once
  # they are old enough (refresh_http_stats/2). Live rows never change them.
  #
  # The list load does not wait for the read: it runs in a task
  # (start_http_stats_read/2) and the cards keep what they show until it
  # lands.
  #
  # A page turn loads the list with `:keep`: the figures cover every page,
  # so they are left exactly as they are, the read times included, and
  # neither the aggregate nor its scan-cap lookup runs. The one exception is
  # a panel with nothing to keep and no read on its way, because the figures
  # were never read or the last read failed; that reads them like any other
  # load.
  #
  # A `:read` starts nothing when the list itself failed: the figures would
  # run the same filters into the same timeout. It also drops a read still in
  # flight, which was started for what the list showed before.
  defp load_http_stats(socket, error_message, window, :keep) do
    assigns = socket.assigns

    if not assigns.http_stats_loading and
         (is_nil(assigns.http_stats_read_at) or is_nil(assigns.http_stats)) do
      load_http_stats(socket, error_message, window, :read)
    else
      socket
    end
  end

  defp load_http_stats(socket, error_message, _window, :read) when is_binary(error_message) do
    socket
    |> assign(:http_stats, nil)
    |> assign(:http_stats_cap_limit, nil)
    |> drop_http_stats_read()
  end

  defp load_http_stats(socket, nil, window, :read),
    do: start_http_stats_read(socket, fn -> window end)

  # The figures on their own, without a list load: over the window the list
  # would use now, since a relative range slides. The range is worked out
  # here; tightening it queries when filters are active, so that is left to
  # the task and is part of the read being timed.
  defp reload_http_stats(socket) do
    %{filters: filters, tenant_id: tenant_id, timezone: timezone} = socket.assigns
    {from_date, to_date} = calculate_date_range(socket, timezone)

    start_http_stats_read(socket, fn ->
      tighten_window(from_date, to_date, filters, tenant_id)
    end)
  end

  # Starts a read off the component process, so a slow aggregate delays
  # neither the list nor anything else the tab does. Everything that queries
  # runs in the task: `window_fun` (the list's window, or the scan-cap lookup
  # that produces it), the figures' own scan-cap lookup and the aggregate.
  # The task is handed what it needs rather than the socket.
  #
  # Starting a read while one is in flight replaces it: LiveView delivers
  # only the newest task of a name, the older one's result is discarded when
  # it arrives. The older task is not cancelled, it runs to its end.
  #
  # A task inherits no process dictionary, and the settings cache is found
  # through one in tests that run their own instance (SettingsCache), so
  # those entries are handed over. The scan-cap budget and the masked-search
  # gating read that cache, and so does Ash when it runs the query.
  defp start_http_stats_read(socket, window_fun) do
    if connected?(socket) and not Offline.away?() do
      context = %{
        tenant_id: socket.assigns.tenant_id,
        filters: socket.assigns.filters,
        current_user: socket.assigns.current_user,
        paused_at: socket.assigns[:paused_at],
        search_scope: socket.assigns.search_scope,
        in_flight: Map.keys(socket.assigns.in_flight)
      }

      pdict = SettingsCache.instance_pdict_entries()

      socket
      |> assign(:http_stats_loading, true)
      |> assign(:http_stats_started_at, System.monotonic_time(:millisecond))
      |> start_async(:http_stats, fn ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)

        StatsRefresh.timed(fn -> fetch_http_stats(context, window_fun.()) end)
      end)
    else
      socket
    end
  end

  # A read in flight no longer answers what the tab shows. Its task is left
  # to finish; handle_async/3 ignores the result.
  defp drop_http_stats_read(socket) do
    socket
    |> assign(:http_stats_loading, false)
    |> assign(:http_stats_started_at, nil)
  end

  # Runs in the task. `{:ok, figures, cap_limit, counts, ended}`, the quick
  # filters' counts and the requests in flight that are recorded by now, or
  # `{:error, error}`.
  defp fetch_http_stats(context, window) do
    {from_date, cap_limit} = stats_window(context, window)
    opts = [actor: context.current_user || :system, authorize?: context.current_user != nil]

    case context |> stats_query(from_date, window.to_date) |> HttpTabStatistics.load(opts) do
      {:ok, stats} ->
        {:ok, stats, cap_limit, fetch_counts(context, window, opts), fetch_ended(context, opts)}

      {:error, error} ->
        {:error, error}
    end
  end

  # The counts leave the Status filter out, or a pick would empty the others.
  defp fetch_counts(context, window, opts) do
    context = put_in(context.filters["status"], "")
    {from_date, cap_limit} = stats_window(context, window)

    case context
         |> stats_query(from_date, window.to_date)
         |> HttpTabStatistics.load_counts(opts) do
      {:ok, counts} ->
        Map.put(counts, :cap_limit, cap_limit)

      {:error, error} ->
        Logger.error(
          "[HTTP Tab] Failed to count the quick filters for tenant #{context.tenant_id}: " <>
            inspect(error)
        )

        nil
    end
  end

  # A request whose ending never came (the live stream drops messages under
  # load) is in the database once it has ended.
  defp fetch_ended(%{in_flight: []}, _opts), do: []

  defp fetch_ended(%{in_flight: ids, tenant_id: tenant_id}, opts) do
    HttpExchange
    |> Ash.Query.filter(tenant_id == ^tenant_id and id in ^ids)
    |> Ash.Query.select([:id])
    |> Ash.read(opts)
    |> case do
      {:ok, rows} ->
        Enum.map(rows, &to_string(&1.id))

      {:error, error} ->
        Logger.error(
          "[HTTP Tab] Failed to look up requests in flight for tenant #{tenant_id}: " <>
            inspect(error)
        )

        []
    end
  end

  defp forget_ended(socket, []), do: socket

  defp forget_ended(socket, ended) do
    socket = landed(socket, ended)

    if in_progress_only?(socket.assigns.filters),
      do: Enum.reduce(ended, socket, &stream_delete(&2, :http_exchanges, %{id: &1})),
      else: socket
  end

  defp stats_query(context, from_date, to_date) do
    exchange_list_query(from_date, to_date, context.filters, context.current_user,
      paused_at: context.paused_at,
      search_scope: context.search_scope
    )
  end

  # Every read is timed, the failed ones too: the tick's re-read is spaced by
  # how long the last read took, and a query that timed out is the one that
  # most needs spacing.
  defp put_http_stats(socket, stats, cap_limit, finished_at, duration_ms) do
    socket
    |> assign(:http_stats, stats)
    |> assign(:http_stats_cap_limit, cap_limit)
    |> assign(:http_stats_loading, false)
    |> assign(:http_stats_started_at, nil)
    |> assign(:http_stats_read_at, finished_at)
    |> assign(:http_stats_read_ms, duration_ms)
  end

  # Lower bound and row budget of the figures. With column filters active the
  # list has already capped its window and the figures share it. Without any,
  # the list reads one page off the index and needs no cap, but an aggregate
  # reads every row in the window, so it gets the same budget on its own. That
  # cap is the figures' alone: the list's "limited to" notice stays off.
  #
  # A range that failed to parse is left alone, so exchange_list_query/5 falls
  # back to the last hour exactly as it does for the list.
  defp stats_window(_context, %{from_date: nil, to_date: nil}), do: {nil, nil}

  defp stats_window(context, window) do
    if count_active_filters(context.filters) > 0 do
      {window.from_date, window.scan_cap_limit}
    else
      tenant_id = context.tenant_id

      {from_date, _capped_from, cap_limit} =
        ScanCap.scan_cap_cutoff(
          window.from_date,
          window.to_date,
          tenant_id,
          Settings.get_monitor_max_scan_rows(tenant_id),
          table: "http_exchanges"
        )

      {from_date, cap_limit}
    end
  end

  defp finish_load(socket, exchanges, has_next_page, error_message, load) do
    %{page: page, current_user: current_user} = load
    displayed_count = length(exchanges)

    Logger.info("[HTTP Tab] Loaded #{displayed_count} exchanges (page #{page})")

    # Clean up expanded_rows to only keep IDs that exist in the loaded exchanges,
    # and mirror that back into the URL so ids that scrolled off the page drop out.
    # Note: expanded_rows contains string IDs (from phx-value-id), so prune/2 compares as strings.
    cleaned_expanded_rows =
      RowExpansion.prune(socket.assigns.expanded_rows, Enum.map(exchanges, & &1.id))

    publish_url_state(cleaned_expanded_rows, page)

    # Load details for expanded rows BEFORE stream reset to preserve order.
    # The enriched rows also repopulate expanded_exchange_cache — collapse
    # re-renders rows from that cache, so resetting it while expanded_rows
    # survives would leave the panels impossible to close (stale-cache no-op
    # in force_restream_exchange).
    {exchanges_with_details, expanded_cache} =
      enrich_expanded_exchanges(exchanges, cleaned_expanded_rows, current_user, socket)

    socket
    |> assign(:loading, false)
    |> assign(:error_message, error_message)
    |> assign(:scan_capped_from, load.scan_capped_from)
    |> assign(:scan_capped_to, load.scan_capped_to)
    |> assign(:scan_cap_limit, load.scan_cap_limit)
    |> assign(:has_next_page, has_next_page)
    |> assign(:displayed_count, displayed_count)
    |> assign(:expanded_rows, cleaned_expanded_rows)
    |> assign(:expanded_exchange_cache, expanded_cache)
    # Reset pending_ids — any ids tracked from a previous stream state refer
    # to rows that no longer exist in the freshly streamed list.
    |> assign(:pending_ids, MapSet.new())
    |> stream(:http_exchanges, exchanges_with_details, reset: true)
    |> show_in_flight()
    |> publish_counts()
  end

  # The expanded rows and the page travel in one message, through the parent's
  # plain-merge handler: `{:url_params_changed, ...}` strips every filter key
  # this tab owns unless the message repeats it, so the page cannot use it.
  defp publish_url_state(expanded_rows, page) do
    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{
          @expanded_param => RowExpansion.to_param(expanded_rows),
          @page_param => if(page > 1, do: to_string(page), else: "")
        }}}
    )
  end

  # Enrich expanded exchanges with full details BEFORE stream reset to preserve order
  # This replaces base exchanges with detailed versions in-place
  defp enrich_expanded_exchanges(exchanges, expanded_rows, current_user, socket) do
    if MapSet.size(expanded_rows) == 0 do
      {exchanges, %{}}
    else
      tenant_id = socket.assigns[:tenant_id]

      Enum.map_reduce(exchanges, %{}, fn exchange, cache ->
        exchange_id_str = to_string(exchange.id)

        if MapSet.member?(expanded_rows, exchange_id_str) do
          case load_expanded_exchange(exchange, current_user, tenant_id) do
            {:ok, enriched} -> {enriched, cache_expanded(cache, exchange_id_str, enriched)}
            # Failed loads fall back to the base row and stay out of the
            # cache — the collapse path re-fetches from the DB instead.
            :error -> {exchange, cache}
          end
        else
          {exchange, cache}
        end
      end)
    end
  end

  defp load_expanded_exchange(exchange, current_user, tenant_id) do
    case load_exchange_detail(exchange.id, current_user, tenant_id) do
      {:ok, loaded_exchange} ->
        {:ok,
         loaded_exchange
         |> Map.put(:expanded, true)
         |> put_call_count(tenant_id)
         |> put_parent_call(tenant_id)
         |> put_trace(tenant_id)}

      {:error, error} ->
        Logger.warning(
          "[HTTP Tab] Failed to load expanded exchange #{exchange.id}: #{inspect(error)}"
        )

        :error
    end
  end

  # An exchange as its details show it (`ExchangeDetail.load/3`). The table's
  # expand adds the call count and the trace on top; the trace modal's
  # members are shown without either.
  defp load_exchange_detail(exchange_id, current_user, tenant_id),
    do: ExchangeDetail.load(exchange_id, current_user, tenant_id)

  # How many calls the exchange's pipeline made, for the "N calls" link of the
  # expanded row. Read here, when a row is expanded, and so once per expanded
  # row rather than for every row a page or a live insert brings. Without a
  # tenant there is nothing to count under.
  defp put_call_count(exchange, tenant_id) when is_binary(tenant_id),
    do: Map.put(exchange, :call_count, ExchangeCalls.count_calls_of(tenant_id, exchange.id))

  defp put_call_count(exchange, _tenant_id), do: Map.put(exchange, :call_count, 0)

  # The exchange whose pipeline made this call, for the "Called by pipeline"
  # group: its method and path, read with the call count when the row is
  # expanded, never per table row. Nil when the exchange is not a call, or
  # the parent cannot be read (`ExchangeCalls.parent_call/3` logs why); the
  # link then names the parent by its id alone.
  defp put_parent_call(%{parent_exchange_id: parent_id} = exchange, tenant_id)
       when is_binary(parent_id) and is_binary(tenant_id),
       do:
         Map.put(
           exchange,
           :parent_call,
           ExchangeCalls.parent_call(tenant_id, exchange.id, parent_id)
         )

  defp put_parent_call(exchange, _tenant_id), do: Map.put(exchange, :parent_call, nil)

  # The "Trace" chip's label: the trace's first 8 hex digits, whichever of
  # the three accepted forms the filter holds; an invalid value as typed.
  defp trace_chip_label(value) do
    case TraceContext.from_input(value) do
      {:ok, trace_id} -> trace_id |> TraceContext.to_hex() |> String.slice(0, 8)
      :error -> String.slice(value, 0, 8)
    end
  end

  # The "Correlation" chip's label: the value, cut to what a chip holds; its
  # title has the whole of it.
  defp correlation_chip_label(value) do
    if String.length(value) > 40, do: String.slice(value, 0, 40) <> "…", else: value
  end

  # The run whose exchanges the Simulation filter names, or nil.
  defp simulation_run(value) do
    case QueryBuilder.parse_simulation_filter(value) do
      {:run, id} -> id
      _no_run -> nil
    end
  end

  attr :run_id, :string, required: true
  attr :tenant_id, :string, required: true
  attr :current_user, :any, required: true
  attr :timezone, :string, required: true

  # The run's name is read here, not with the rows: only while the filter
  # holds a run, and again only when that changes.
  defp simulation_run_link(assigns) do
    assigns = assign(assigns, :label, simulation_run_label(assigns))

    ~H"""
    <.link
      id="simulation-run-link"
      navigate={simulation_run_path(@run_id, @tenant_id)}
      class="self-center text-sm text-blue-600 hover:underline dark:text-blue-400"
    >
      {@label}
    </.link>
    """
  end

  defp simulation_run_label(assigns) do
    if Offline.away?(), do: "Open the simulation run", else: read_simulation_run_label(assigns)
  end

  defp read_simulation_run_label(%{run_id: id, tenant_id: tenant_id} = assigns) do
    opts = [actor: assigns.current_user, tenant: tenant_id, load: [:simulation], error?: false]

    case Ash.get(SimulationRun, id, opts) do
      {:ok, %{simulation: %{name: name}, started_at: at}} ->
        "Run of #{name}, #{FormatHelpers.format_timestamp(at, assigns.timezone)}"

      other ->
        Logger.warning("[HTTP Tab] simulation run #{id} was not named: #{inspect(other)}")
        "Open the simulation run"
    end
  end

  # The Simulation select's options. A run is no choice of its own, but while
  # the filter holds one the select shows it, and the form sends it along.
  defp simulation_options(value) do
    run = simulation_run(value)

    [{"All", ""}, {"Simulated only", "only"}, {"Without simulated", "without"}] ++
      if(run, do: [{"Run #{String.slice(run, 0, 8)}", run}], else: [])
  end

  # The trace panel of the expanded row (feature 054): `:trace_count`. Read
  # here, when a row is expanded, like the call count, never per table row,
  # and as little as the answer needs:
  #
  #   * an exchange that stores no trace, no correlation id and made no calls
  #     is a trace of one (its own id, which nothing else records under):
  #     nothing is read;
  #   * otherwise one indexed count, within 60 minutes either side of the
  #     exchange (`ExchangeTrace.count/3`).
  #
  # The members are read only when the panel's "Show trace" opens the trace's
  # Workbench tab (`Workbench.TraceItem`).
  defp put_trace(exchange, tenant_id) when is_binary(tenant_id) do
    correlation_id = Map.get(exchange, :correlation_id)

    case {Map.get(exchange, :trace_id), correlation_id, Map.get(exchange, :call_count, 0)} do
      {nil, nil, 0} ->
        Map.put(exchange, :trace_count, 1)

      _traced ->
        trace_id = TraceContext.effective(exchange)

        count =
          ExchangeTrace.count(tenant_id, trace_id,
            around: exchange.id,
            correlation_id: correlation_id
          )

        Map.put(exchange, :trace_count, count)
    end
  end

  defp put_trace(exchange, _tenant_id), do: exchange

  # The viewer modals' URL parameters (spec 066), as the page passes them
  # down: `trace`, the exchange whose trace the modal shows, and
  # `pipeline_executions`, the exchange whose pipeline executions it lists,
  # which goes on to `PipelineExecutionsLink` from the template.
  # `ViewerModalParam.sync/4` acts only on a change.
  defp sync_viewer_params(socket, %{viewer_params: params}) do
    socket
    |> assign(:viewer_params, params)
    |> ViewerModalParam.sync("trace", params["trace"], &apply_trace_param/2)
  end

  defp sync_viewer_params(socket, _assigns), do: socket

  defp apply_trace_param(socket, nil), do: socket

  # The trace opens as a Workbench tab, which is not in the URL, so `trace`
  # leaves it.
  defp apply_trace_param(socket, id) do
    socket
    |> Workbench.open_or_queue("trace:" <> id)
    |> ViewerModalParam.dismissed("trace")
  end

  # A value that could not be masked again in place is drawn again from the
  # server: in the table when its row is expanded there, else it is a member
  # open in the trace modal, which draws it from `:peeked` as it re-renders.
  defp redraw_peeked_row(socket, row_id) do
    if MapSet.member?(socket.assigns.expanded_rows, row_id),
      do: redraw_expanded_row(socket, row_id),
      else: socket
  end

  defp put_time_range_params(params, socket) do
    time_range = socket.assigns.http_time_range

    params
    |> Map.put("time_range", to_string(time_range))
    |> then(fn p ->
      if time_range == :custom do
        p
        |> Map.put("date_from", socket.assigns.date_from)
        |> Map.put("date_to", socket.assigns.date_to)
      else
        p
      end
    end)
  end

  # While paused, `now` is the pause anchor, which pins both ends of a relative
  # window. Without that the window keeps sliding and a reload — tab switch,
  # reconnect, navigate-back — shows traffic recorded after the pause.
  defp calculate_date_range(socket, timezone) do
    paused_at = socket.assigns[:paused_at]
    limit = socket.assigns.range_limit

    case RangeLimit.range(socket.assigns.http_time_range, limit) do
      :custom ->
        socket.assigns.date_from
        |> parse_custom_dates(socket.assigns.date_to, timezone)
        |> RangeLimit.window(:custom, limit, timezone, paused_at)
        |> FrozenWindow.cap_range(paused_at)

      # Minutes, Today and the other periods, and a window the range's ‹ ›
      # stepped back to — see `DatetimeHelpers.window/7`.
      range ->
        DatetimeHelpers.window(
          range,
          nil,
          nil,
          timezone,
          paused_at,
          60,
          socket.assigns[:time_anchor]
        )
    end
  end

  # The tab's time range as UUIDv7 id bounds, the same pair
  # `apply_date_range_filter/3` puts on the reload query.
  #
  # Derived on each use rather than cached in an assign: for a relative range
  # `calculate_date_range/2` re-reads the clock, and that is the point — the
  # window slides, so a stored copy would go stale and start hiding rows. It
  # is computed once per batch, not once per row.
  #
  # The scan cap (`ScanCap.maybe_tighten_date_range/4`) is deliberately not
  # mirrored. It only ever pulls the lower bound forward to keep a historical
  # scan cheap, and a live row is newer than any cap, so applying it here
  # could only hide rows the reload would show.
  defp id_window(socket) do
    {from_date, to_date} =
      case calculate_date_range(socket, socket.assigns.timezone) do
        # Mirrors `load_http_exchanges(nil, nil, ...)`: a custom range that
        # failed to parse falls back to the last hour.
        {nil, nil} ->
          paused_at = socket.assigns[:paused_at]

          {DateTime.add(FrozenWindow.now(paused_at), -60, :minute),
           FrozenWindow.cap(nil, paused_at)}

        range ->
          range
      end

    {lower_id_bound(from_date), upper_id_bound(to_date)}
  end

  defp lower_id_bound(nil), do: nil
  defp lower_id_bound(%DateTime{} = dt), do: UUIDv7.from_datetime(dt)

  defp upper_id_bound(nil), do: nil
  defp upper_id_bound(%DateTime{} = dt), do: UUIDv7.upper_bound(dt)

  defp parse_custom_dates(date_from, date_to, timezone) do
    from_dt = parse_datetime(date_from, timezone)
    to_dt = parse_datetime(date_to, timezone)
    {from_dt, to_dt}
  end

  defp parse_datetime("", _timezone), do: nil
  defp parse_datetime(nil, _timezone), do: nil

  defp parse_datetime(datetime_str, timezone) do
    naive_result =
      case NaiveDateTime.from_iso8601(datetime_str) do
        {:ok, _} = result -> result
        _ -> NaiveDateTime.from_iso8601(datetime_str <> ":00")
      end

    case naive_result do
      {:ok, naive_dt} ->
        case DateTime.from_naive(naive_dt, timezone) do
          {:ok, dt} -> DateTime.shift_zone!(dt, "Etc/UTC")
          _ -> nil
        end

      _ ->
        nil
    end
  end

  # Delegate scan cap helpers to shared module
  defp search_url_from_current_uri(uri), do: ScanCap.search_url_from_current_uri(uri)

  defp load_http_exchanges(from_date, to_date, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    # One row past the page is read as the sentinel that says a next page
    # exists. The offset is still counted in whole pages: counting it with the
    # sentinel included started every page after the first (page - 1) rows
    # late, so each page boundary skipped a row.
    offset = (page - 1) * per_page

    # NOTE: Always select only base fields for display - body fields are fetched on-demand
    # when rows are expanded. Filters can still query body fields without selecting them.
    from_date
    |> exchange_list_query(to_date, filters, current_user, opts)
    |> Ash.Query.sort(id: :desc)
    |> Ash.Query.offset(offset)
    |> Ash.Query.limit(per_page + 1)
    |> Ash.Query.select(exchange_select_fields())
    |> Ash.Query.load(@derived_exchange_fields)
    |> execute_exchange_query(current_user)
  end

  # The last page holding a row under the current filters and window, or 1
  # when there are none. Counts over the same bounds `load_http_exchanges/5`
  # reads.
  defp last_page(from_date, to_date, filters, current_user, opts) do
    per_page = Keyword.fetch!(opts, :per_page)

    query =
      exchange_list_query(from_date, to_date, filters, current_user, opts)

    actor = current_user || :system

    case Ash.count(query, actor: actor, authorize?: current_user != nil, timeout: 5_000) do
      {:ok, count} ->
        max(ceil(count / per_page), 1)

      {:error, error} ->
        Logger.error("Failed to count HTTP exchanges for the last page: #{inspect(error)}")
        1
    end
  end

  # No usable window (a custom range that failed to parse) - fall back to the
  # last hour, anchored at the pause when frozen.
  defp exchange_list_query(nil, nil, filters, current_user, opts) do
    paused_at = opts[:paused_at]
    from_date = DateTime.add(FrozenWindow.now(paused_at), -60, :minute)

    exchange_list_query(
      from_date,
      FrozenWindow.cap(nil, paused_at),
      filters,
      current_user,
      opts
    )
  end

  # `opts[:search_scope]` is what the text filters match under: the tenant
  # (its masked forms, unless it allows filtering on masked data) or
  # `:unmasked` for a viewer who may see the recorded values. Without one the
  # tenant's masking applies.
  defp exchange_list_query(from_date, to_date, filters, current_user, opts) do
    scope =
      Keyword.get_lazy(opts, :search_scope, fn ->
        current_user && current_user.current_tenant_id
      end)

    HttpExchange
    |> QueryBuilder.gate_masked_search(scope)
    |> apply_date_range_filter(from_date, to_date)
    |> apply_exchange_filters(filters)
    |> apply_tenant_context(current_user)
  end

  defp exchange_select_fields, do: exchange_base_fields() -- @derived_exchange_fields

  defp exchange_base_fields do
    [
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
      :client_id,
      :pipelines_applied,
      :applied_pipeline_ids,
      :applied_pipeline_revisions,
      :pipeline_evaluation_mode,
      :pipeline_evaluation_time_us,
      :compiled_pipelines_version,
      # Feature 044: the request's test decision window and its mode.
      :test_matching_time_us,
      :test_matching_mode,
      # Feature 043: a pipeline's own answer.
      :answered_by,
      # What happened to the upstream and whether On error ran: the Upstream
      # badge and the two filters.
      :upstream,
      :on_error,
      # The environment the request ran in: the Environment filter.
      :environment_id,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      :upstream_protocol,
      :client_protocol,
      :protocol_negotiated,
      :alpn_protocol,
      :http2_stream_id,
      :http2_multiplexed,
      :inbound_connection_id,
      :outbound_connection_id,
      :direction,
      # Feature 038
      :termination,
      :termination_phase,
      :termination_reason,
      :response_delivered_bytes,
      :response_advertised_bytes,
      # Feature 043: the exchange whose pipeline's Request step made this
      # call — the live "Calls of" filter matches on it.
      :parent_exchange_id,
      # Feature 054: the trace, when it is not the exchange's own id — the
      # live Trace filter matches on it (`Proxy.TraceContext`).
      :trace_id,
      # The live Correlation filter matches on it (`Proxy.CorrelationHeader`).
      :correlation_id,
      # The simulation run: the live Simulation filter and the Simulated pill.
      :simulation_run_id,
      # The exchange's recorded facts (ExchangeMetadata): the detail's
      # Metadata field and the test badge's kind.
      :metadata
    ]
  end

  # `pending`, the In progress quick filter: no status and no ending, which
  # a recorded row always has one of. The rows are the live ones
  # (show_in_flight/1).
  defp apply_status_filter(query, filters) do
    if in_progress_only?(filters),
      do: Ash.Query.filter(query, is_nil(status_code) and is_nil(termination)),
      else: QueryBuilder.apply_status_filter(query, filters["status"])
  end

  defp apply_date_range_filter(query, from_date, to_date) do
    query
    |> then(fn q ->
      if from_date do
        from_id = UUIDv7.from_datetime(from_date)
        Ash.Query.filter(q, id >= ^from_id)
      else
        q
      end
    end)
    |> then(fn q ->
      if to_date do
        to_id = UUIDv7.upper_bound(to_date)
        Ash.Query.filter(q, id <= ^to_id)
      else
        q
      end
    end)
  end

  defp apply_exchange_filters(query, filters) do
    query
    |> QueryBuilder.apply_method_filter(filters["methods"])
    |> QueryBuilder.apply_url_filter(filters["url"])
    |> QueryBuilder.apply_id_filter(filters["id"])
    |> apply_status_filter(filters)
    |> QueryBuilder.apply_protocol_filter(filters["protocol"])
    |> QueryBuilder.apply_client_protocol_filter(filters["client_protocol"])
    |> QueryBuilder.apply_direction_filter(filters["direction"])
    |> QueryBuilder.apply_termination_filter(filters["termination"])
    |> QueryBuilder.apply_upstream_filter(filters["upstream"])
    |> QueryBuilder.apply_on_error_filter(filters["on_error"])
    |> QueryBuilder.apply_environment_filter(filters["environment"])
    |> QueryBuilder.apply_response_time_filter(
      filters["response_time_min"],
      filters["response_time_max"]
    )
    |> QueryBuilder.apply_body_size_filter(:request_body_size, filters["request_body_size"])
    |> QueryBuilder.apply_body_size_filter(:response_body_size, filters["response_body_size"])
    |> QueryBuilder.apply_body_filter(filters["body"])
    |> QueryBuilder.apply_headers_filter(filters["headers"])
    |> QueryBuilder.apply_query_params_filter(filters["query_params"])
    |> QueryBuilder.apply_connection_id_filter(filters["connection_id"])
    |> QueryBuilder.apply_parent_exchange_filter(filters["parent_exchange_id"])
    |> QueryBuilder.apply_trace_filter(filters["trace_id"])
    |> QueryBuilder.apply_correlation_filter(filters["correlation_id"])
    |> QueryBuilder.apply_simulation_filter(filters["simulation"])
  end

  defp apply_tenant_context(query, nil), do: query
  defp apply_tenant_context(query, %{current_tenant_id: nil}), do: query

  defp apply_tenant_context(query, %{current_tenant_id: tenant_id}) do
    Ash.Query.set_tenant(query, tenant_id)
  end

  defp execute_exchange_query(query, current_user) do
    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil, timeout: 5_000) do
      {:ok, exchanges} ->
        # Convert Ash structs to minimal maps immediately to reduce memory usage.
        # Don't load client here - it's only needed for expanded rows and
        # will be loaded on-demand in maybe_fetch_row_details.
        results =
          Enum.map(exchanges, fn exchange ->
            exchange
            |> Map.take(exchange_base_fields())
            |> Map.put(:expanded, false)
          end)

        {:ok, results}

      {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
        if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)) do
          Logger.error("HTTP exchange query timed out after 5s: #{inspect(reason)}")
          {:error, :timeout}
        else
          Logger.error("Failed to load HTTP exchanges: #{inspect(reason)}")
          {:error, :query_failed}
        end

      {:error, reason} ->
        Logger.error("Failed to load HTTP exchanges: #{inspect(reason)}")
        {:error, :query_failed}
    end
  end

  # Helper functions for download functionality

  # The body controls name the body they act on ("probe", "response"), and
  # DataMasker reads the exchange's prefixed columns (response_text_body and
  # friends) for it, so every HTTP body is looked up as the whole exchange.
  # A flattened single-body map made each lookup miss its keys and come back
  # empty: Expand nested JSON pushed nothing, and Prettify never learned
  # that a body had nested JSON.
  defp record_lookup_type("websocket_message"), do: "websocket_message"
  defp record_lookup_type(_record_type), do: "unknown"

  defp find_record_by_id_and_type_from_db(record_id, "unknown", current_user) do
    # When type is unknown, get the full exchange record
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return the full exchange so we can determine the body type
        exchange

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "websocket_message", current_user) do
    # Get WebSocket message
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(WebSocketMessage, record_id, opts) do
      {:ok, message} ->
        # Return message in a format compatible with body display
        %{
          id: message.id,
          payload_text: message.payload_text,
          payload_binary: message.payload_binary,
          payload_preview: message.payload_preview,
          payload_storage_type: message.payload_storage_type
        }

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(_record_id, _type, _current_user), do: nil

  # Extract and normalize body display params from various formats
  defp extract_body_display_params(params) do
    %{
      body_id: params["body_id"] || params["body-id"],
      record_id: params["record_id"] || params["record-id"],
      record_type: params["record_type"] || params["record-type"]
    }
  end

  # Extract body_type from body_id string
  defp extract_body_type_from_id(nil), do: nil

  defp extract_body_type_from_id(body_id) do
    cond do
      String.contains?(body_id, "probe") -> "probe"
      String.contains?(body_id, "response") -> "response"
      true -> nil
    end
  end

  # Get displayable content from a record (handles both HTTP exchanges and WebSocket messages)
  defp get_record_displayable_content(nil, _tenant_id, _body_type, _record_type), do: nil

  defp get_record_displayable_content(record, scope, _body_type, "websocket_message") do
    {:ok, :text, get_websocket_payload(record, scope)}
  end

  defp get_record_displayable_content(record, tenant_id, body_type, _record_type) do
    DataMasker.get_displayable_body_content(record, tenant_id, body_type)
  end

  # Masked as the WebSocket tabs mask them.
  defp get_websocket_payload(record, scope) do
    cond do
      record.payload_text -> DataMasker.mask_body(record.payload_text, scope)
      record.payload_binary -> DataMasker.mask_body(record.payload_binary, scope)
      true -> DataMasker.mask_body(record.payload_preview || "", scope)
    end
  end

  # Check if text content has nested JSON
  defp check_nested_json({:ok, :text, text_content}) do
    case Jason.decode(text_content) do
      {:ok, json} -> JsonFormatter.has_nested_json?(json)
      _ -> false
    end
  end

  defp check_nested_json(_), do: nil

  # Detect nested JSON for prettify body event
  defp detect_nested_json_for_prettify(record_id, record_type, body_type, tenant_id, socket) do
    case find_record_by_id_and_type_from_db(
           record_id,
           record_lookup_type(record_type),
           socket.assigns[:current_user]
         ) do
      nil ->
        nil

      record ->
        content = get_record_displayable_content(record, tenant_id, body_type, record_type)
        check_nested_json(content)
    end
  end

  # Build event payload for prettify body - includes has_nested only if determined
  defp build_prettify_event_payload(body_id, nil) do
    %{"body_id" => body_id, "is_prettified" => true}
  end

  defp build_prettify_event_payload(body_id, has_nested) do
    %{"body_id" => body_id, "is_prettified" => true, "has_nested" => has_nested}
  end

  # Expand nested JSON content and push event to client
  defp expand_nested_json_content(socket, _body_id, nil), do: socket

  defp expand_nested_json_content(socket, body_id, {:ok, :text, text_content}) do
    case JsonFormatter.prettify_json_with_nested(text_content, true) do
      {:ok, expanded} ->
        push_event(socket, "update_body_display", %{
          "body_id" => body_id,
          "content" => expanded,
          "is_expanded" => true,
          "is_prettified" => true
        })

      :error ->
        notify_error(socket, "Failed to expand nested JSON")
    end
  end

  defp expand_nested_json_content(socket, _body_id, _content), do: socket

  # Test creation helper functions

  # The row menu opens the test editor on a test seeded from this exchange, and
  # creates nothing. `TestsLive` builds the seed with the same
  # `TestFromExchange.params/4` the JSON:API action and the MCP tool use, so the
  # editor opens on exactly the test they would have written — the operator sees
  # every field, changes what they like, and nothing exists until they save.
  #
  # Creating a test needs the tenant admin or developer role. The role is read
  # again here rather than taken from the assigns: the menu leaves the items
  # out for everyone else, and that stops nobody from pushing the event.
  defp open_test_editor(socket, event, request_id, test_type) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case TestWriteAccess.check(user, tenant_id) do
      :granted ->
        open_test_in_workbench(socket, test_type, request_id)

      access ->
        TestWriteAccess.log_refusal("ProxyMonitor.HttpTab #{event}", user, tenant_id, access)
        notify_error(socket, TestWriteAccess.refusal_message(access, "create tests"))
    end
  end

  # The editor opens as a Workbench tab, on a test seeded
  # from the exchange (`Workbench.TestEditorItem`), and the page stays.
  defp open_test_in_workbench(socket, test_type, request_id) do
    case TestEditorItem.new_key(%{"type" => to_string(test_type), "from_exchange" => request_id}) do
      {:ok, key} ->
        Workbench.open_or_queue(socket, key)

      {:error, message} ->
        Logger.warning(
          "[ProxyMonitor.HttpTab] Refused a new test from exchange #{request_id}: #{message}"
        )

        notify_error(socket, message)
    end
  end

  # The row menu opens a new pipeline's flow, seeded from this
  # exchange (`PipelineFromExchange.seed/2`), and creates nothing. Writing a
  # pipeline needs the tenant admin role, read again here: the menu leaves the
  # item out for everyone else, and that stops nobody from pushing the event.
  # The flow opens as a Workbench tab
  # (`Workbench.PipelineFlowItem`), and the page stays.
  defp open_pipeline_editor(socket, request_id) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    case PipelineWriteAccess.check(user, tenant_id) do
      :granted ->
        Workbench.open_or_queue(
          socket,
          FlowComponents.new_workbench_key(%{"from_exchange" => request_id})
        )

      access ->
        PipelineWriteAccess.log_refusal(
          "ProxyMonitor.HttpTab create_pipeline",
          user,
          tenant_id,
          access
        )

        notify_error(socket, PipelineWriteAccess.refusal_message(access, "create pipelines"))
    end
  end

  # Render the expanded state for a row. For completed exchanges: load the
  # full exchange (with bodies/headers) from the DB and stream_insert, which
  # re-renders the row with is_expanded=true and the response data. For
  # pending rows (not in DB yet): push a client event to spin the chevron;
  # when the response arrives, process_new_exchange renders the row expanded
  # in one shot.
  defp render_expanded_row(socket, exchange_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    # Validate UUID format before querying
    with false <- Offline.away?(), {:ok, _uuid} <- Ecto.UUID.cast(exchange_id) do
      fetch_exchange_by_id(socket, exchange_id, current_user, tenant_id)
    else
      _not_to_be_read -> socket
    end
  end

  defp fetch_exchange_by_id(socket, exchange_id, current_user, tenant_id) do
    # With UUIDv7 partitioning on (tenant_id, id), filtering by id automatically
    # prunes to the correct partition — no separate date range filter needed.
    result =
      HttpExchange
      |> Ash.Query.filter(id == ^exchange_id)
      |> Ash.Query.load([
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
      ])
      |> Ash.Query.limit(1)
      |> apply_tenant_context(current_user)
      |> Ash.read_one(actor: current_user, authorize?: current_user != nil)

    case result do
      {:ok, %HttpExchange{} = loaded_exchange} ->
        # Load client with caching to avoid repeated DB queries
        loaded_exchange_with_user =
          load_client_cached(loaded_exchange, current_user, tenant_id)

        cached =
          loaded_exchange_with_user
          |> Map.put(:client_name, get_client_name(loaded_exchange_with_user))
          |> RecordedClient.put_plan_name(tenant_id)
          |> EnvironmentTag.put_environment(tenant_id)
          |> put_call_count(tenant_id)
          |> put_parent_call(tenant_id)
          |> put_trace(tenant_id)
          |> ExchangePipelineChanges.put(current_user, tenant_id)
          |> BlockedAddressNote.put_reverse_site_upstream(current_user, tenant_id)

        socket
        |> update(:expanded_exchange_cache, &cache_expanded(&1, exchange_id, cached))
        |> stream_insert(:http_exchanges, Map.put(cached, :expanded, true))
        # Clear the client-added queued-spinner class now that data is loaded.
        |> push_event("mark_row_expand_queued", %{id: exchange_id, queued: false})

      _not_found_or_error ->
        # Pending row — no DB record yet. The id stays in expanded_rows, so
        # when the response arrives process_new_exchange fetches the full
        # exchange and the row is rendered expanded in one shot. For visual
        # feedback we spin the chevron until then. The class is cleared when
        # stream_insert re-renders the row on completion, or when the user
        # collapses the row before it completes (force_restream_exchange).
        push_event(socket, "mark_row_expand_queued", %{id: exchange_id, queued: true})
    end
  end

  # A row whose Changes panel was built before its pipeline executions were
  # written (`ExchangePipelineChanges.provisional?/1`) stays out of the cache,
  # so the next draw of the row (a redraw, a re-expand, a reload) builds the
  # panel again; a collapse of it re-reads the base row instead.
  defp cache_expanded(cache, exchange_id, exchange) do
    if ExchangePipelineChanges.provisional?(exchange),
      do: Map.delete(cache, exchange_id),
      else: Map.put(cache, exchange_id, exchange)
  end

  # Re-insert exchange into stream from cache to trigger DOM update (used for
  # collapse). Panel visibility is server-rendered inline style, so a collapse
  # MUST re-render the row — a cache miss cannot be treated as a no-op.
  # Draws an expanded row again when a value could not be masked again in
  # place: from the collapse cache when the row is there, from the database
  # otherwise. What is peeked at is drawn from the `:peeked` assign.
  defp redraw_expanded_row(socket, exchange_id) do
    case Map.fetch(socket.assigns.expanded_exchange_cache, exchange_id) do
      {:ok, exchange} ->
        stream_insert(socket, :http_exchanges, Map.put(exchange, :expanded, true))

      :error ->
        render_expanded_row(socket, exchange_id)
    end
  end

  # What a body is read under by Raw, Prettify and Expand nested: as stored
  # while the viewer is peeking at it, masked otherwise.
  defp body_scope(socket, _record_id, "websocket_message", _body_type),
    do: socket.assigns.tenant_id

  defp body_scope(socket, record_id, _record_type, body_type) do
    field = if body_type == "response", do: "response_body", else: "request_body"
    MaskingReveal.body_scope(socket.assigns, "http", record_id, field)
  end

  defp force_restream_exchange(socket, exchange_id) do
    case Map.pop(socket.assigns.expanded_exchange_cache, exchange_id) do
      {nil, _cache} ->
        restream_collapsed_from_db(socket, exchange_id)

      {exchange, updated_cache} ->
        socket
        |> assign(:expanded_exchange_cache, updated_cache)
        |> stream_insert(:http_exchanges, Map.put(exchange, :expanded, false))
        |> push_event("mark_row_expand_queued", %{id: exchange_id, queued: false})
    end
  end

  # Cache-miss collapse: re-fetch the base row so the panel actually closes.
  # A row missing from the DB is genuinely pending (expanded before it ever
  # completed) — there the panel was never open and only the queued-spinner
  # class needs clearing.
  defp restream_collapsed_from_db(socket, exchange_id) do
    current_user = socket.assigns[:current_user]

    result =
      with {:ok, _uuid} <- Ecto.UUID.cast(exchange_id) do
        HttpExchange
        |> Ash.Query.filter(id == ^exchange_id)
        |> Ash.Query.select(exchange_select_fields())
        |> Ash.Query.load(@derived_exchange_fields)
        |> Ash.Query.limit(1)
        |> apply_tenant_context(current_user)
        |> Ash.read_one(actor: current_user, authorize?: current_user != nil)
      end

    case result do
      {:ok, %HttpExchange{} = exchange} ->
        Logger.debug(
          "[HTTP Tab] Collapse of #{exchange_id} missed the cache — re-streamed from DB"
        )

        socket
        |> stream_insert(:http_exchanges, Map.put(exchange, :expanded, false))
        |> push_event("mark_row_expand_queued", %{id: exchange_id, queued: false})

      {:error, reason} ->
        Logger.error(
          "[HTTP Tab] Failed to re-fetch exchange #{exchange_id} for collapse: #{inspect(reason)}"
        )

        push_event(socket, "mark_row_expand_queued", %{id: exchange_id, queued: false})

      _pending_or_invalid ->
        push_event(socket, "mark_row_expand_queued", %{id: exchange_id, queued: false})
    end
  end

  # Clear stale expanded state when it grows beyond the visible stream.
  defp maybe_trim_expanded_state(socket) do
    if MapSet.size(socket.assigns.expanded_rows) > @page_size do
      # Re-render cached expanded rows collapsed BEFORE dropping the state —
      # panel visibility is server-rendered, so clearing the assigns alone
      # would orphan open panels the server no longer knows about.
      socket =
        Enum.reduce(socket.assigns.expanded_exchange_cache, socket, fn {id, exchange}, acc ->
          acc
          |> stream_insert(:http_exchanges, Map.put(exchange, :expanded, false))
          |> push_event("mark_row_expand_queued", %{id: id, queued: false})
        end)

      RowExpansion.notify(@expanded_param, MapSet.new())

      socket
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:expanded_exchange_cache, %{})
    else
      socket
    end
  end

  # Extract client name from loaded association (only used for expanded rows)
  # Load client with shared TTL caching to avoid repeated DB queries
  defp load_client_cached(exchange, _current_user, _tenant_id)
       when is_nil(exchange.client_id) do
    exchange
  end

  defp load_client_cached(exchange, current_user, tenant_id) do
    # Actor-scoped key: RecordCache is a single shared ETS table, and the
    # Client read policy is stricter than HttpExchange's (tenant_admin /
    # developer only) — a key without the actor would serve one admin's
    # authorized read to any same-tenant member for the TTL window,
    # bypassing the Ash policy the cache fronts.
    cache_key = {:client, exchange.client_id, current_user.id}

    case RecordCache.get(cache_key) do
      {:ok, client} ->
        Map.put(exchange, :client, client)

      :miss ->
        case Ash.get(Client, exchange.client_id, actor: current_user, tenant: tenant_id) do
          {:ok, client} ->
            RecordCache.put(cache_key, client, Defaults.monitor_record_cache_ttl_ms())
            Map.put(exchange, :client, client)

          {:error, error} ->
            Logger.warning(
              "[HttpTab] Failed to load client #{exchange.client_id}: #{inspect(error)}"
            )

            exchange
        end
    end
  end

  defp get_client_name(%{client: %{name: name}}) when not is_nil(name), do: name
  defp get_client_name(_), do: nil
end
