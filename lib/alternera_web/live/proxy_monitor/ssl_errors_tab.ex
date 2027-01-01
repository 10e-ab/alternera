defmodule AlterneraWeb.ProxyMonitor.SSLErrorsTab do
  @moduledoc """
  LiveComponent for the SSL Errors tab in the Proxy Monitor.

  Displays certificate errors with filtering, pagination, and actions like
  adding hosts to skip list or importing certificates.
  """

  use AlterneraWeb, :live_component
  require Logger
  require Ash.Query

  alias Alternera.Accounts.Tenant
  alias Alternera.Accounts.TenantRole
  alias Alternera.HostPattern
  alias Alternera.Partition.UUIDv7
  alias Alternera.Policies.SuperAdminCheck
  alias Alternera.Proxy.CertificateError
  alias Alternera.Search.QueryBuilder
  alias Alternera.Settings
  alias Alternera.SSL.CertificateExtractor
  alias Alternera.SSL.UpstreamCaCertificate
  alias AlterneraWeb.Live.Shared.FrozenWindow
  alias AlterneraWeb.PipelineWriteAccess
  alias AlterneraWeb.ProxyMonitor.PaginationHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.DatetimeHelpers
  alias AlterneraWeb.ProxyMonitor.Shared.InitialLoad
  alias AlterneraWeb.ProxyMonitor.Shared.Offline
  alias AlterneraWeb.ProxyMonitor.Shared.RangeLimit
  alias AlterneraWeb.ProxyMonitor.Shared.RowExpansion
  alias AlterneraWeb.ProxyMonitor.Shared.ScanCap
  alias AlterneraWeb.ProxyMonitor.Shared.TabVisit

  # URL param carrying this tab's expanded rows (see RowExpansion).
  @expanded_param "ssl_errors_expanded"

  # URL param carrying the page, so a reload or a shared link lands on it.
  # Published with the expanded rows after every load, which is also where a
  # page past the end has been clamped; page 1 publishes "" (param dropped).
  # The parent also lists it among this tab's filter keys, so a filter set
  # from elsewhere ("Show Traffic" on a connection) starts on page 1 too.
  @page_param "errors_page"

  import AlterneraWeb.NotificationHelpers
  import AlterneraWeb.CertificateErrorComponents

  @page_size 20

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:errors_page, 1)
     |> assign(:errors_per_page, @page_size)
     |> assign(:errors_paused, false)
     |> assign(:paused_at, nil)
     |> assign(:errors_pending_updates, 0)
     |> assign(:errors_time_range, 60)
     |> assign(:errors_custom_range, false)
     |> assign(:error_filters, default_filters())
     |> assign(:errors_active_filter_count, 0)
     |> assign(:filter_errors, %{})
     |> assign(:errors_displayed_count, 0)
     |> assign(:has_next_page, false)
     |> assign(:new_errors_count, 0)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:loading, false)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_capped_to, nil)
     |> assign(:scan_cap_limit, nil)
     |> assign(:can_extract_certificate, false)
     |> stream(:error_exchanges, [])}
  end

  @impl true
  # The first page, after the connected mount's first render
  # (`Shared.InitialLoad`).
  def update(%{initial_load: true}, socket) do
    case InitialLoad.take(socket) do
      {:load, _arg, socket} -> {:ok, load_errors(socket)}
      {:skip, socket} -> {:ok, socket}
    end
  end

  def update(%{new_error: error}, socket) when not is_nil(error) do
    # Handle real-time error from parent
    socket = handle_new_error(socket, error)
    {:ok, socket}
  end

  def update(%{error_batch: batch}, socket) do
    # Handle batched certificate errors from parent
    socket = process_error_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{expand_row: row_id}, socket) do
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)
    RowExpansion.notify(@expanded_param, expanded_rows)
    {:ok, assign(socket, :expanded_rows, expanded_rows)}
  end

  # The parent sends the shared range, with its dates when they moved — a
  # step of the range's ‹ › moves them there — and the window stepped to.
  def update(%{set_time_range: :custom} = update, socket) do
    {date_from, date_to} =
      RangeLimit.default_dates(
        DatetimeHelpers.sent_or_kept(update[:set_date_from], socket.assigns.date_from),
        DatetimeHelpers.sent_or_kept(update[:set_date_to], socket.assigns.date_to),
        socket.assigns.range_limit,
        socket.assigns.timezone,
        socket.assigns[:paused_at]
      )

    filter_errors =
      FilterHelpers.validate_date_range_fields(socket.assigns.filter_errors, date_from, date_to)

    socket =
      socket
      |> assign(:errors_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:errors_custom_range, true)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, filter_errors)
      |> assign(:errors_page, 1)

    socket = if map_size(filter_errors) == 0, do: load_errors(socket), else: socket
    {:ok, socket}
  end

  def update(%{set_time_range: time_range} = update, socket) do
    {:ok,
     socket
     |> assign(:errors_time_range, time_range)
     |> assign(:time_anchor, update[:set_time_anchor])
     |> assign(:errors_custom_range, false)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:filter_errors, %{})
     |> assign(:errors_page, 1)
     |> load_errors()}
  end

  def update(%{clear_filters: true}, socket) do
    {:ok, do_clear_error_filters(socket)}
  end

  def update(%{refresh: true} = assigns, socket) do
    # The parent sends the current anchor with the refresh; on resume it is
    # already nil there while this component's own copy still says paused.
    socket = assign(socket, :paused_at, assigns[:paused_at])

    # Refresh data when tab becomes visible again (after being paused/hidden)
    # Only refresh if on page 1 - if user is browsing history (page > 1), don't disrupt them
    # Also don't refresh if user has expanded rows (they're looking at details)
    has_expanded = MapSet.size(socket.assigns.expanded_rows) > 0

    if socket.assigns.errors_page == 1 and not has_expanded do
      {:ok, load_errors(socket)}
    else
      {:ok, socket}
    end
  end

  def update(assigns, socket) do
    socket =
      socket
      |> assign_extract_access(assigns)
      |> assign(:tenant_id, assigns.tenant_id)
      |> assign(:current_user, assigns.current_user)
      |> assign(:timezone, assigns[:timezone] || "UTC")
      |> assign(:range_limit, assigns[:range_limit] || RangeLimit.default_minutes())
      # Parent tracks paused and pending_updates globally
      |> assign(:errors_paused, assigns[:initial_paused] || false)
      |> assign(:paused_at, assigns[:paused_at])
      |> assign(:errors_pending_updates, assigns[:pending_updates] || 0)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  # Whether an expanded row offers Extract Cert from Host: the tenant admin
  # role, the one saving the extracted certificate needs. This clause of
  # update/2 runs on every parent render, so the role is read only when the
  # tenant or the user changed, and before the first rows are streamed: a
  # stream row keeps the markup it was inserted with. The event asks again.
  defp assign_extract_access(socket, assigns) do
    key = {assigns.tenant_id, assigns.current_user && assigns.current_user.id}

    if socket.assigns[:extract_access_key] == key do
      socket
    else
      access = extract_access(assigns.current_user, assigns.tenant_id)

      socket
      |> assign(:extract_access_key, key)
      |> assign(:can_extract_certificate, access == :granted)
    end
  end

  defp maybe_initialize(socket, assigns) do
    socket = TabVisit.reset_on_revisit(socket, assigns)

    if socket.assigns.initialized do
      socket
    else
      # Load initial values from parent (URL params)
      initial_filters = assigns[:initial_error_filters] || default_filters()
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""

      {date_from, date_to} =
        if initial_time_range == :custom do
          RangeLimit.default_dates(
            initial_date_from,
            initial_date_to,
            assigns[:range_limit],
            assigns[:timezone] || "UTC",
            assigns[:paused_at]
          )
        else
          {initial_date_from, initial_date_to}
        end

      initial_filter_errors =
        validate_error_filters(initial_filters)
        |> then(fn errors ->
          if initial_time_range == :custom do
            FilterHelpers.validate_date_range_fields(errors, date_from, date_to)
          else
            errors
          end
        end)

      socket =
        socket
        |> assign(:initialized, true)
        # Restore expansion from the URL on first init only; from then on the
        # local set is authoritative and pushes changes back to the URL.
        |> assign(:expanded_rows, RowExpansion.parse(assigns[:initial_expanded]))
        |> assign(:error_filters, initial_filters)
        |> assign(:errors_active_filter_count, count_active_filters(initial_filters))
        |> assign(:filter_errors, initial_filter_errors)
        |> assign(:errors_time_range, initial_time_range)
        |> assign(:time_anchor, assigns[:initial_time_anchor])
        |> assign(:errors_custom_range, initial_time_range == :custom)
        |> assign(:date_from, date_from)
        |> assign(:date_to, date_to)
        |> assign(:errors_page, SafeParams.to_page(assigns[:initial_page]))

      if map_size(initial_filter_errors) == 0, do: InitialLoad.start(socket), else: socket
    end
  end

  # Event handlers

  @impl true
  # Server-driven row expansion. Stream rows do not re-render when an assign
  # changes, so the row has to be re-inserted on both expand and collapse for
  # the details panel to appear or disappear.
  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    if Offline.away?() do
      {:noreply, Offline.refuse_details(socket, row_id)}
    else
      toggle_expand(row_id, socket)
    end
  end

  def handle_event("toggle_errors_pause", _params, socket) do
    new_paused = !socket.assigns.errors_paused

    socket =
      if new_paused do
        assign(socket, :errors_paused, true)
      else
        socket
        |> assign(:errors_paused, false)
        |> assign(:errors_pending_updates, 0)
        |> load_errors()
      end

    # Notify parent to update StreamBuffer pause state
    send(self(), {:ssl_errors_pause_changed, new_paused})

    {:noreply, socket}
  end

  def handle_event("errors_page_change", %{"page" => page_str}, socket) do
    page = SafeParams.to_page(page_str)

    socket =
      socket
      |> assign(:errors_page, page)
      |> load_errors()
      |> then(fn s ->
        if page == 1, do: assign(s, :new_errors_count, 0), else: s
      end)

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    socket =
      socket
      |> assign(:errors_page, 1)
      |> load_errors()

    {:noreply, socket}
  end

  def handle_event("show_connection", %{"connection-id" => conn_id}, socket) do
    filter_params =
      %{
        "monitor_tab" => "connections",
        "connection_id" => conn_id,
        "connection_subtab" => "inbound"
      }
      |> put_time_range_params(socket)

    notify_parent({:url_params_changed, filter_params})
    {:noreply, socket}
  end

  # "" is the option naming an earlier window the range's ‹ › stepped back
  # to: nothing to change.
  def handle_event("change_errors_time_range", %{"time_range" => ""}, socket),
    do: {:noreply, socket}

  def handle_event("change_errors_time_range", %{"time_range" => "custom"}, socket) do
    {date_from, date_to} =
      FilterHelpers.default_custom_date_range(
        socket.assigns.date_from,
        socket.assigns.date_to,
        socket.assigns.timezone
      )

    socket =
      socket
      |> assign(:errors_time_range, :custom)
      |> assign(:time_anchor, nil)
      |> assign(:errors_custom_range, true)
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)
      |> assign(:filter_errors, %{})
      |> assign(:errors_page, 1)
      |> load_errors()

    notify_parent(
      {:url_params_changed,
       socket.assigns.error_filters
       |> filters_to_url_params()
       |> Map.merge(%{
         "time_range" => "custom",
         "time_at" => "",
         "date_from" => date_from,
         "date_to" => date_to
       })}
    )

    {:noreply, socket}
  end

  def handle_event("change_errors_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = DatetimeHelpers.parse_time_range(time_range_str, 60)

    socket =
      socket
      |> assign(:errors_time_range, time_range)
      |> assign(:time_anchor, nil)
      |> assign(:errors_custom_range, false)
      |> assign(:filter_errors, %{})
      |> assign(:errors_page, 1)
      |> load_errors()

    # The parent strips every filter key this tab owns from the URL unless the
    # message repeats it, so the filters ride along or a reload afterwards
    # would come back unfiltered.
    notify_parent(
      {:url_params_changed,
       socket.assigns.error_filters
       |> filters_to_url_params()
       |> Map.merge(%{"time_range" => time_range_str, "time_at" => ""})}
    )

    {:noreply, socket}
  end

  def handle_event("change_errors_date_range", %{"errors_date_from" => date_from}, socket) do
    handle_date_range_change(socket, date_from, socket.assigns.date_to)
  end

  def handle_event("change_errors_date_range", %{"errors_date_to" => date_to}, socket) do
    handle_date_range_change(socket, socket.assigns.date_from, date_to)
  end

  def handle_event("update_error_filters", %{"error_filters" => filters}, socket) do
    filter_errors = validate_error_filters(filters)
    active_count = count_active_filters(filters)

    socket =
      socket
      |> assign(:error_filters, filters)
      |> assign(:errors_active_filter_count, active_count)
      |> assign(:filter_errors, filter_errors)

    socket =
      if map_size(filter_errors) == 0 do
        socket
        |> assign(:errors_page, 1)
        |> load_errors()
      else
        socket
      end

    notify_parent({:url_params_changed, filters_to_url_params(filters)})

    {:noreply, socket}
  end

  def handle_event("clear_error_filters", _params, socket) do
    {:noreply, do_clear_error_filters(socket)}
  end

  def handle_event("add_host_to_skip_list", %{"host" => host, "error-id" => error_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    # Stored as the skip list matches it: lowercased, no trailing dot or port.
    host = HostPattern.normalize(host) || host

    with {:ok, _} <- validate_tenant_id(tenant_id),
         {:ok, tenant} <- Tenant.get_by_id(tenant_id, actor: current_user),
         :ok <- validate_host_not_in_skip_list(host, tenant),
         {:ok, updated_tenant} <- add_host_to_tenant_skip_list(tenant, host, current_user) do
      Settings.update_tenant_settings(tenant_id, updated_tenant)
      cleanup_certificate_error(error_id, tenant_id, current_user)
      socket = reload_errors(socket, "added to verification skip list", host)
      {:noreply, socket}
    else
      {:error, reason} ->
        {:noreply, notify_skip_list_error(socket, reason, host)}
    end
  end

  def handle_event("import_certificate", %{"host" => host, "error-id" => error_id}, socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    result =
      with {:ok, _} <- validate_tenant_id(tenant_id),
           {:ok, error_record} <- get_certificate_error(error_id, tenant_id, current_user),
           {:ok, _} <- validate_certificate_pem(error_record),
           {:ok, cert_info} <- extract_certificate_info(error_record.server_certificate_pem),
           attrs = build_certificate_attrs(host, error_record, cert_info, tenant_id),
           {:ok, _ca_cert} <-
             UpstreamCaCertificate.create(attrs, actor: current_user, tenant: tenant_id) do
        delete_certificate_error(error_record, current_user, error_id)
        socket = reload_errors(socket, "imported successfully", host)
        {:noreply, socket}
      end

    case result do
      {:noreply, socket} ->
        {:noreply, socket}

      {:error, reason} ->
        {:noreply, notify_import_cert_error(socket, reason)}
    end
  end

  def handle_event(
        "extract_certificate",
        %{"host" => host, "port" => port, "error-id" => error_id},
        socket
      ) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user
    port_int = String.to_integer(port)

    with {:ok, _} <- validate_tenant_id(tenant_id),
         :ok <- authorize_extract(current_user, tenant_id),
         {:ok, cert_info} <- extract_certificate_from_host(host, port_int),
         {:ok, _ca_cert} <-
           create_upstream_ca_certificate(cert_info, tenant_id, host, port, current_user) do
      cleanup_certificate_error(error_id, tenant_id, current_user)
      socket = reload_errors(socket, "extracted and imported", host)
      {:noreply, socket}
    else
      {:error, reason} ->
        {:noreply, notify_extract_cert_error(socket, reason, host, port)}
    end
  end

  # Private functions

  defp do_clear_error_filters(socket) do
    filters = default_filters()

    notify_parent({:url_params_changed, filters_to_url_params(filters)})

    socket
    |> assign(:error_filters, filters)
    |> assign(:errors_active_filter_count, 0)
    |> assign(:filter_errors, %{})
    |> assign(:errors_page, 1)
    |> load_errors()
  end

  defp default_filters do
    %{
      "host" => "",
      "message" => "",
      "direction" => "",
      "inbound_connection_id" => ""
    }
  end

  defp toggle_expand(row_id, socket) do
    expanded_rows = socket.assigns.expanded_rows

    expanded_rows =
      if MapSet.member?(expanded_rows, row_id) do
        MapSet.delete(expanded_rows, row_id)
      else
        MapSet.put(expanded_rows, row_id)
      end

    RowExpansion.notify(@expanded_param, expanded_rows)

    socket =
      case fetch_error_for_row(row_id, socket) do
        {:ok, error} ->
          stream_insert(socket, :error_exchanges, error)

        {:error, reason} ->
          Logger.error(
            "[SSL Errors] Failed to reload error #{row_id} for row expansion: #{inspect(reason)}"
          )

          socket
      end

    {:noreply, assign(socket, :expanded_rows, expanded_rows)}
  end

  @list %{
    stream: :error_exchanges,
    page: :errors_page,
    empty: [errors_displayed_count: 0, expanded_rows: MapSet.new()]
  }

  defp load_errors(socket) do
    # This read answers the tab, so a first read still due is not needed.
    socket = InitialLoad.forget(socket)
    %{error_filters: filters, errors_page: page} = socket.assigns
    Offline.load(socket, @list, filters, page, &read_errors/1)
  end

  defp read_errors(socket) do
    socket = assign(socket, :loading, true)
    filters = socket.assigns.error_filters
    page = socket.assigns.errors_page
    per_page = socket.assigns.errors_per_page
    tenant_id = socket.assigns.tenant_id

    # A single reference instant, so the two ends cannot drift apart. While
    # paused that instant is the pause anchor and the window stops sliding.
    paused_at = socket.assigns[:paused_at]
    {from_date, to_date} = effective_date_range(socket)

    # When column filters are active, cap the scan window to prevent slow scans
    {capped_from_date, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "certificate_errors",
          active_filter_count: count_active_filters(filters)
        ],
        tenant_id
      )

    {result, socket} =
      case load_error_exchanges({capped_from_date, to_date}, filters, socket.assigns.current_user,
             page: page,
             per_page: per_page,
             paused_at: paused_at
           ) do
        {:ok, results} ->
          {{:ok, results}, socket}

        {:error, :timeout} ->
          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message: "SSL errors query timed out. Try a shorter time range or fewer filters."
           })}

        {:error, _reason} ->
          {:error,
           push_event(socket, "notification", %{
             type: "error",
             message: "Failed to load SSL errors. Please try again."
           })}
      end

    {all_results, loaded?} = loaded_rows(result)
    {errors, has_next_page} = PaginationHelpers.sentinel_pagination(all_results, per_page)

    count_last_page = fn ->
      last_page({capped_from_date, to_date}, filters, socket.assigns.current_user,
        per_page: per_page,
        paused_at: paused_at
      )
    end

    if last_page = last_page_if_past_end(errors, page, loaded?, count_last_page) do
      socket |> assign(:errors_page, last_page) |> load_errors()
    else
      socket
      |> assign(:scan_capped_to, ScanCap.searched_to(to_date))
      |> finish_load(errors, has_next_page, scan_capped_from, scan_cap_limit)
    end
  end

  # A failed read shows an empty table; it must not be mistaken for a page
  # past the end.
  defp loaded_rows({:ok, rows}), do: {rows, true}
  defp loaded_rows(:error), do: {[], false}

  # The page can come from the URL, so it may point past the end once rows
  # have aged out of the window or a link was shared. The list has no total
  # count, so only an empty page past the first pays for one, to find the
  # last page and show it rather than an empty table. nil means "stay".
  defp last_page_if_past_end([], page, true, count_last_page) when page > 1 do
    last_page = count_last_page.()
    if last_page && last_page < page, do: last_page
  end

  defp last_page_if_past_end(_rows, _page, _loaded?, _count_last_page), do: nil

  defp finish_load(socket, errors, has_next_page, scan_capped_from, scan_cap_limit) do
    socket
    |> assign(:loading, false)
    |> assign(:has_next_page, has_next_page)
    |> assign(:scan_capped_from, scan_capped_from)
    |> assign(:scan_cap_limit, scan_cap_limit)
    |> stream(:error_exchanges, errors, reset: true)
    |> assign(:errors_displayed_count, length(errors))
    |> sync_expanded_rows(errors)
  end

  defp fetch_error_for_row(row_id, socket) do
    Ash.get(CertificateError, row_id,
      actor: socket.assigns.current_user,
      tenant: socket.assigns.tenant_id
    )
  end

  # Keeps the expanded set (and the URL) to rows actually on this page, so a
  # filter change or page turn cannot leave stale ids behind. The page travels
  # in the same message, through the parent's plain-merge handler:
  # `{:url_params_changed, ...}` strips every filter key this tab owns unless
  # the message repeats it, so the page cannot use it.
  defp sync_expanded_rows(socket, rows) do
    expanded = RowExpansion.prune(socket.assigns.expanded_rows, Enum.map(rows, & &1.id))
    page = socket.assigns.errors_page

    send(
      self(),
      {:row_expansion,
       {:expansion_changed,
        %{
          @expanded_param => RowExpansion.to_param(expanded),
          @page_param => if(page > 1, do: to_string(page), else: "")
        }}}
    )

    assign(socket, :expanded_rows, expanded)
  end

  # The window the list covers, as absolute instants. `DatetimeHelpers.window/6`
  # is shared with the other tabs precisely because working this out per tab is
  # what let a custom range go unparsed here for so long.
  defp effective_date_range(socket) do
    limit = socket.assigns.range_limit
    range = RangeLimit.range(socket.assigns.errors_time_range, limit)

    range
    |> DatetimeHelpers.window(
      socket.assigns.date_from,
      socket.assigns.date_to,
      socket.assigns.timezone,
      socket.assigns[:paused_at],
      60,
      socket.assigns[:time_anchor]
    )
    |> RangeLimit.window(range, limit, socket.assigns.timezone, socket.assigns[:paused_at])
  end

  # Both bounds ride the UUIDv7 primary key, which is what the
  # (tenant_id, id) index supports — the other monitor tabs bound the same way.
  defp apply_id_floor(query, nil), do: query

  defp apply_id_floor(query, %DateTime{} = from_date) do
    Ash.Query.filter(query, id >= ^UUIDv7.from_datetime(from_date))
  end

  defp apply_id_ceiling(query, nil), do: query

  defp apply_id_ceiling(query, %DateTime{} = to_date) do
    Ash.Query.filter(query, id <= ^UUIDv7.upper_bound(to_date))
  end

  defp id_window(socket), do: socket |> effective_date_range() |> DatetimeHelpers.id_bounds()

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

    if map_size(filter_errors) == 0 do
      socket = load_errors(socket)
      notify_parent({:url_params_changed, %{"date_from" => picked_from, "date_to" => picked_to}})
      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  defp process_error_batch(socket, batch) do
    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:certificate_error_created, error} ->
          handle_new_error(acc_socket, error)

        _ ->
          acc_socket
      end
    end)
  end

  defp handle_new_error(socket, error) do
    if socket.assigns.errors_paused do
      assign(socket, :errors_pending_updates, socket.assigns.errors_pending_updates + 1)
    else
      if socket.assigns.errors_page == 1 and passes_filters?(error, socket) do
        socket
        |> stream_insert(:error_exchanges, error, at: 0, limit: @page_size)
        |> update(:errors_displayed_count, &min(&1 + 1, @page_size))
      else
        update(socket, :new_errors_count, &(&1 + 1))
      end
    end
  end

  defp passes_filters?(error, socket) do
    filters = socket.assigns.error_filters
    host_terms = QueryBuilder.parse_or_terms(filters["host"])
    message_terms = QueryBuilder.parse_or_terms(filters["message"])

    within_window?(error, id_window(socket)) and
      matches_host_filter?(error, host_terms) and
      matches_message_filter?(error, message_terms) and
      matches_direction_filter?(error, filters["direction"]) and
      matches_connection_filter?(error, filters["inbound_connection_id"])
  end

  # Bounds on the id, not on `occurred_at`, because that is what the list
  # query bounds on — a row's id encodes when it was inserted, while
  # `occurred_at` is supplied by the caller, and a live row judged on one and
  # reloaded under the other is exactly the drift this has to avoid.
  defp within_window?(error, bounds) do
    DatetimeHelpers.within_id_bounds?(Map.get(error, :id), bounds)
  end

  defp matches_host_filter?(_error, []), do: true

  defp matches_host_filter?(error, terms) do
    value = String.downcase(error.host || "")
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp matches_message_filter?(_error, []), do: true

  defp matches_message_filter?(error, terms) do
    value = String.downcase(error.error_message || "")
    Enum.any?(terms, fn term -> String.contains?(value, String.downcase(term)) end)
  end

  defp matches_direction_filter?(_error, ""), do: true
  defp matches_direction_filter?(error, dir), do: to_string(error.error_direction) == dir

  defp matches_connection_filter?(_error, nil), do: true
  defp matches_connection_filter?(_error, ""), do: true

  defp matches_connection_filter?(error, conn_id) do
    to_string(Map.get(error, :inbound_connection_id) || "") == conn_id
  end

  defp reload_errors(socket, action_description, host) do
    socket
    |> assign(:errors_page, 1)
    |> notify_success("Certificate #{action_description} for #{host}")
    |> load_errors()
  end

  # The time range is deliberately not counted, and Clear leaves it alone:
  # it is a control of its own beside the filter panel, the other monitor
  # tabs treat it the same way, and this count also decides whether
  # `ScanCap.maybe_tighten_date_range/4` narrows the scan — so counting a
  # custom range would quietly change how far back the query reaches.
  defp count_active_filters(filters) do
    Enum.count(filters, fn {_key, value} ->
      value != "" and value != nil
    end)
  end

  # Database query functions

  defp load_error_exchanges(window, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, @page_size)
    # One row past the page is read as the sentinel that says a next page
    # exists. The offset is still counted in whole pages: counting it with the
    # sentinel included started every page after the first (page - 1) rows
    # late, so each page boundary skipped a row.
    offset = (page - 1) * per_page
    paused_at = Keyword.get(opts, :paused_at)

    query =
      build_error_query(window, filters, current_user, paused_at)
      |> Ash.Query.sort(id: :desc)
      |> Ash.Query.offset(offset)
      |> Ash.Query.limit(per_page + 1)

    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil, timeout: 5_000) do
      {:ok, errors} ->
        Logger.info(
          "Loaded #{length(errors)} certificate errors (page #{page}, offset #{offset})"
        )

        {:ok, errors}

      {:error, %Ash.Error.Invalid{errors: errors} = reason} ->
        if Enum.any?(errors, &match?(%Ash.Error.Invalid.Timeout{}, &1)) do
          Logger.error("SSL errors query timed out after 5s: #{inspect(reason)}")
          {:error, :timeout}
        else
          Logger.error("Failed to load certificate errors: #{inspect(reason)}")
          {:error, :query_failed}
        end

      {:error, reason} ->
        Logger.error("Failed to load certificate errors: #{inspect(reason)}")
        {:error, :query_failed}
    end
  end

  # The last page holding an error under the current filters and window, or 1
  # when there are none. Counts over the same bounds `load_error_exchanges/4`
  # reads.
  defp last_page(window, filters, current_user, opts) do
    per_page = Keyword.fetch!(opts, :per_page)
    query = build_error_query(window, filters, current_user, opts[:paused_at])
    actor = current_user || :system

    case Ash.count(query, actor: actor, authorize?: current_user != nil, timeout: 5_000) do
      {:ok, count} ->
        max(ceil(count / per_page), 1)

      {:error, error} ->
        Logger.error("Failed to count certificate errors for the last page: #{inspect(error)}")
        1
    end
  end

  defp build_error_query({from_date, to_date}, filters, current_user, paused_at) do
    CertificateError
    |> apply_id_floor(from_date)
    |> apply_id_ceiling(to_date)
    # Redundant while `to_date` is capped at the anchor, and kept so the pause
    # ceiling does not depend on that capping staying in place.
    |> FrozenWindow.apply_ceiling(paused_at)
    |> Ash.Query.select(certificate_error_display_fields())
    |> apply_error_host_filter(filters)
    |> apply_error_message_filter(filters)
    |> apply_error_direction_filter(filters)
    |> apply_inbound_connection_id_filter(filters)
    |> apply_error_tenant_context(current_user)
  end

  # Field selection - only load fields needed for display
  defp certificate_error_display_fields do
    [
      :id,
      :tenant_id,
      :host,
      :port,
      :error_direction,
      :error_type,
      :error_message,
      :server_certificate_pem,
      :server_certificate_chain,
      :occurred_at,
      :inbound_connection_id,
      :http_exchange_id,
      :instance_id
    ]
  end

  defp apply_error_host_filter(query, filters) do
    case Map.get(filters, "host", "") do
      "" ->
        query

      pattern ->
        QueryBuilder.apply_or_ilike_filter(query, QueryBuilder.parse_or_terms(pattern), :host)
    end
  end

  defp apply_error_message_filter(query, filters) do
    case Map.get(filters, "message", "") do
      "" ->
        query

      pattern ->
        QueryBuilder.apply_or_ilike_filter(
          query,
          QueryBuilder.parse_or_terms(pattern),
          :error_message
        )
    end
  end

  defp apply_error_direction_filter(query, filters) do
    case Map.get(filters, "direction", "") do
      "" -> query
      "upstream" -> Ash.Query.filter(query, error_direction == :upstream)
      "client_handshake" -> Ash.Query.filter(query, error_direction == :client_handshake)
      _ -> query
    end
  end

  defp apply_inbound_connection_id_filter(query, filters) do
    case Map.get(filters, "inbound_connection_id", "") do
      "" ->
        query

      conn_id ->
        case Ecto.UUID.cast(conn_id) do
          {:ok, _uuid} -> Ash.Query.filter(query, inbound_connection_id == ^conn_id)
          # Not a valid UUID — no rows can match; use a literal impossible filter.
          :error -> Ash.Query.filter(query, id == ^"00000000-0000-0000-0000-000000000000")
        end
    end
  end

  defp apply_error_tenant_context(query, current_user) do
    if current_user && current_user.current_tenant_id do
      Ash.Query.set_tenant(query, current_user.current_tenant_id)
    else
      query
    end
  end

  # Certificate action helpers

  defp validate_tenant_id(nil), do: {:error, :no_tenant}
  defp validate_tenant_id(_tenant_id), do: {:ok, :valid}

  defp validate_host_not_in_skip_list(host, tenant) do
    current_skip_list = tenant.ssl_skip_verification_hostnames || []
    if host in current_skip_list, do: {:error, :already_in_skip_list}, else: :ok
  end

  defp add_host_to_tenant_skip_list(tenant, host, current_user) do
    current_skip_list = tenant.ssl_skip_verification_hostnames || []
    updated_skip_list = [host | current_skip_list]

    Tenant.update(tenant, %{ssl_skip_verification_hostnames: updated_skip_list},
      actor: current_user
    )
  end

  defp cleanup_certificate_error(error_id, tenant_id, current_user) do
    actor = current_user || :system
    authorize? = current_user != nil

    with {:ok, error_record} <-
           Ash.get(CertificateError, error_id,
             tenant: tenant_id,
             authorize?: authorize?,
             actor: actor
           ),
         :ok <- CertificateError.destroy(error_record, authorize?: authorize?, actor: actor) do
      Logger.info("Deleted certificate error #{error_id}")
    else
      {:error, reason} ->
        Logger.warning("Failed to delete certificate error #{error_id}: #{inspect(reason)}")
    end
  end

  defp get_certificate_error(error_id, tenant_id, current_user) do
    case Ash.get(CertificateError, error_id,
           tenant: tenant_id,
           authorize?: current_user != nil,
           actor: current_user || :system
         ) do
      {:ok, record} -> {:ok, record}
      {:error, _} -> {:error, :not_found}
    end
  end

  defp validate_certificate_pem(%{server_certificate_pem: nil}), do: {:error, :no_certificate_pem}
  defp validate_certificate_pem(%{server_certificate_pem: ""}), do: {:error, :no_certificate_pem}
  defp validate_certificate_pem(_record), do: {:ok, :valid}

  # Per-handler error normalisers: each `with` collapses to a single
  # `{:error, reason}` else that delegates here, instead of enumerating
  # step-specific error atoms inline.
  defp notify_skip_list_error(socket, :no_tenant, _host),
    do: notify_error(socket, "No tenant selected")

  defp notify_skip_list_error(socket, :already_in_skip_list, host),
    do: notify_info(socket, "#{host} is already in the skip list")

  defp notify_skip_list_error(socket, error, _host) do
    Logger.error("Failed to update tenant skip list: #{inspect(error)}")
    notify_error(socket, "Failed to add host to skip list")
  end

  defp notify_import_cert_error(socket, :no_tenant),
    do: notify_error(socket, "No tenant selected")

  defp notify_import_cert_error(socket, :no_certificate_pem),
    do: notify_error(socket, "No certificate data available for this error")

  defp notify_import_cert_error(socket, :not_found),
    do: notify_error(socket, "Failed to load error details")

  defp notify_import_cert_error(socket, {:extract_failed, reason}) do
    Logger.error("Failed to extract certificate info: #{inspect(reason)}")
    notify_error(socket, "Failed to parse certificate")
  end

  defp notify_import_cert_error(socket, error) do
    Logger.error("Failed to import certificate: #{inspect(error)}")
    notify_error(socket, "Failed to import certificate")
  end

  defp notify_extract_cert_error(socket, :no_tenant, _host, _port),
    do: notify_error(socket, "No tenant selected")

  defp notify_extract_cert_error(socket, {:refused, access}, _host, _port) do
    %{current_user: user, tenant_id: tenant_id} = socket.assigns

    reason =
      if access == :denied,
        do: "user is not a tenant admin",
        else: "the user's role could not be determined"

    Logger.warning(
      "SSLErrorsTab extract_certificate refused for user #{inspect(user && user.id)} in tenant " <>
        "#{inspect(tenant_id)}: #{reason}"
    )

    notify_error(
      socket,
      PipelineWriteAccess.refusal_message(access, "extract a certificate from a host")
    )
  end

  defp notify_extract_cert_error(socket, {:extraction_failed, reason}, host, port) do
    Logger.error("Failed to extract certificate from #{host}:#{port}: #{inspect(reason)}")
    notify_error(socket, "Failed to extract certificate from host: #{reason}")
  end

  defp notify_extract_cert_error(socket, error, _host, _port) do
    Logger.error("Failed to import extracted certificate: #{inspect(error)}")
    notify_error(socket, "Failed to import certificate")
  end

  defp extract_certificate_info(pem) do
    case CertificateExtractor.extract_from_pem(pem) do
      {:ok, info} -> {:ok, info}
      {:error, reason} -> {:error, {:extract_failed, reason}}
    end
  end

  defp build_certificate_attrs(host, error_record, cert_info, tenant_id) do
    %{
      tenant_id: tenant_id,
      name: "#{host} CA Certificate",
      description: "Imported from SSL error",
      # The certificate the host presented: trusted as that host's only.
      pinned_host: host,
      cert_pem: error_record.server_certificate_pem,
      subject: cert_info.subject,
      issuer: cert_info.issuer,
      valid_from: cert_info.valid_from,
      valid_until: cert_info.valid_until,
      serial_number: cert_info.serial_number,
      fingerprint_sha256: cert_info.fingerprint_sha256,
      key_type: cert_info.key_type,
      key_size: cert_info.key_size
    }
  end

  defp delete_certificate_error(error_record, current_user, error_id) do
    case CertificateError.destroy(error_record,
           authorize?: current_user != nil,
           actor: current_user || :system
         ) do
      :ok ->
        Logger.info("Deleted certificate error #{error_id}")

      {:error, reason} ->
        Logger.warning("Failed to delete certificate error #{error_id}: #{inspect(reason)}")
    end
  end

  # Extracting opens a connection from the proxy host to the row's host and
  # port, and what it finds is saved as an upstream CA certificate, so it
  # needs the role that save needs, the tenant admin's, settled before
  # anything is dialled. The role is read again rather than taken from the
  # assigns: leaving the menu item out stops nobody from pushing its event,
  # and a role can change while the page is open.
  defp authorize_extract(user, tenant_id) do
    case extract_access(user, tenant_id) do
      :granted -> :ok
      access -> {:error, {:refused, access}}
    end
  end

  # `:unknown` when the membership could not be read (logged by TenantRole).
  defp extract_access(nil, _tenant_id), do: :denied
  defp extract_access(_user, nil), do: :denied

  defp extract_access(user, tenant_id) do
    if SuperAdminCheck.user?(user) do
      :granted
    else
      case TenantRole.tenant_admin(user, tenant_id) do
        {:ok, true} -> :granted
        {:ok, false} -> :denied
        {:error, _error} -> :unknown
      end
    end
  end

  defp extract_certificate_from_host(host, port) do
    case CertificateExtractor.extract_from_host(host, port) do
      {:ok, cert_info} -> {:ok, cert_info}
      {:error, reason} -> {:error, {:extraction_failed, reason}}
    end
  end

  defp create_upstream_ca_certificate(cert_info, tenant_id, host, port, current_user) do
    attrs = %{
      tenant_id: tenant_id,
      name: "#{host} CA Certificate",
      description: "Extracted from #{host}:#{port}",
      pinned_host: host,
      cert_pem: cert_info.pem,
      subject: cert_info.subject,
      issuer: cert_info.issuer,
      valid_from: cert_info.valid_from,
      valid_until: cert_info.valid_until,
      serial_number: cert_info.serial_number,
      fingerprint_sha256: cert_info.fingerprint_sha256,
      key_type: cert_info.key_type,
      key_size: cert_info.key_size
    }

    UpstreamCaCertificate.create(attrs, actor: current_user, tenant: tenant_id)
  end

  defp validate_error_filters(filters) do
    %{}
    |> FilterHelpers.validate_uuid_field(filters, "inbound_connection_id", :inbound_connection_id)
  end

  defp filters_to_url_params(filters) do
    %{
      "error_host" => Map.get(filters, "host", ""),
      "error_message" => Map.get(filters, "message", ""),
      "error_direction" => Map.get(filters, "direction", ""),
      "inbound_connection_id" => Map.get(filters, "inbound_connection_id", "")
    }
  end

  defp notify_parent(msg) do
    send(self(), {:ssl_errors_tab, msg})
  end

  defp put_time_range_params(params, socket) do
    time_range = socket.assigns.errors_time_range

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
end
