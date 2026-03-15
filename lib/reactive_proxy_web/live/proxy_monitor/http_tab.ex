defmodule ReactiveProxyWeb.ProxyMonitor.HttpTab do
  @moduledoc """
  LiveComponent for the HTTP Traffic tab in the Proxy Monitor.

  Displays HTTP exchange data with filtering, pagination, statistics, and alerts.
  This is the main monitoring view for captured HTTP traffic.

  This component owns its data, filters, sorting, and pagination - the parent only
  handles routing real-time updates and URL synchronization.
  """

  use ReactiveProxyWeb, :live_component
  require Logger
  require Ash.Query

  alias ReactiveProxy.Accounts.ProxyUser
  alias ReactiveProxy.Accounts.Tenant
  alias ReactiveProxy.DataMasker
  alias ReactiveProxy.Proxy.HttpExchange
  alias ReactiveProxy.Proxy.WebSocketMessage
  alias ReactiveProxy.Search.QueryBuilder
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Testing.Test
  alias ReactiveProxyWeb.JsonFormatter
  alias ReactiveProxyWeb.ProxyMonitor.PaginationHelpers
  alias ReactiveProxyWeb.ProxyMonitor.Shared.ScanCap

  import ReactiveProxyWeb.Components.HttpExchangeComponents, only: [http_exchange_table: 1]
  import ReactiveProxyWeb.NotificationHelpers

  @page_size 20

  # Maximum rows the monitor will scan when column filters (URL, headers, body, etc.)
  # are active. Without this cap, an ILIKE filter over a 7-day range could scan millions
  # of rows since those columns aren't indexed. The cap works by finding the timestamp
  # at the Nth most recent row and using it to tighten the date range — the PK index
  # (tenant_id, requested_at, id) makes this lookup fast.
  # Configurable per tenant via Settings.get_monitor_max_scan_rows/1 (default: 1,000,000).

  @impl true
  def mount(socket) do
    {:ok,
     socket
     |> assign(:initialized, false)
     |> assign(:filters, default_filters())
     |> assign(:filters_lowercase, precompute_lowercase_filters(default_filters()))
     |> assign(:filter_form, to_form(default_filters()))
     |> assign(:filter_errors, %{})
     |> assign(:active_filter_count, 0)
     |> assign(:filter_timer, nil)
     |> assign(:filter_ref, nil)
     |> assign(:http_time_range, 60)
     |> assign(:date_from, "")
     |> assign(:date_to, "")
     |> assign(:http_page, 1)
     |> assign(:http_per_page, @page_size)
     |> assign(:has_next_page, false)
     |> assign(:displayed_count, 0)
     |> assign(:new_messages_count, 0)
     |> assign(:paused, false)
     |> assign(:auto_paused, false)
     |> assign(:pending_updates, 0)
     |> assign(:expanded_rows, MapSet.new())
     |> assign(:last_expanded_exchange_id, nil)
     |> assign(:expanded_exchange_cache, %{})
     |> assign(:scan_capped_from, nil)
     |> assign(:scan_cap_limit, nil)
     # Statistics - received from parent since they're computed centrally
     |> assign(:dropped_messages, 0)
     |> assign(:buffer_queue_len, 0)
     |> assign(:message_queue_len, 0)
     |> assign(:message_rate, 0.0)
     |> assign(:memory_usage, "0 KB")
     |> assign(:active_connections, 0)
     |> assign(:circuit_breaker_open, false)
     |> assign(:rate_limit_stats, default_rate_limit_stats())
     |> assign(:loading, false)
     |> assign(:error_message, nil)
     |> stream_configure(:http_exchanges,
       dom_id: &"http_exchanges-#{&1.id}"
     )
     |> stream(:http_exchanges, [])}
  end

  @impl true
  def update(%{http_exchange: exchange}, socket) do
    # Handle real-time HTTP exchange updates from parent
    socket = handle_exchange_update(socket, exchange)
    {:ok, socket}
  end

  def update(%{http_batch: batch}, socket) do
    # Handle batched HTTP exchange updates from parent
    socket = process_http_batch(socket, batch)
    {:ok, socket}
  end

  def update(%{stats_update: stats}, socket) do
    {:ok, assign(socket, stats)}
  end

  def update(%{set_time_range: :custom}, socket) do
    {:ok, assign(socket, :http_time_range, :custom)}
  end

  def update(%{set_time_range: time_range}, socket) do
    socket =
      socket
      |> assign(:http_time_range, time_range)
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

  def update(%{refresh: true}, socket) do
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
    expanded_rows = MapSet.put(socket.assigns.expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> fetch_or_mark_expanded(row_id)

    {:ok, socket}
  end

  def update(%{collapse_row: row_id}, socket) do
    expanded_rows = MapSet.delete(socket.assigns.expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, expanded_rows)
      |> force_restream_exchange(row_id)

    {:ok, socket}
  end

  def update(%{download_body: params}, socket) do
    # Handle download_body event forwarded from parent
    %{"record-id" => record_id, "type" => type} = params
    record = find_record_by_id_and_type_from_db(record_id, type, socket.assigns[:current_user])

    socket =
      case record do
        nil ->
          socket

        %{storage_type: :file, body_file_path: file_path, content_type: content_type}
        when is_binary(file_path) ->
          case File.read(file_path) do
            {:ok, content} ->
              filename = Path.basename(file_path)

              push_event(socket, "download", %{
                "content" => Base.encode64(content),
                "filename" => filename,
                "content_type" => content_type || "application/octet-stream"
              })

            {:error, reason} ->
              Logger.error("Failed to read body file #{file_path}: #{inspect(reason)}")
              socket
          end

        _ ->
          socket
      end

    {:ok, socket}
  end

  def update(assigns, socket) do
    socket =
      socket
      |> sync_parent_assigns(assigns)
      |> sync_optional_assigns(assigns)
      |> maybe_initialize(assigns)

    {:ok, socket}
  end

  defp sync_parent_assigns(socket, assigns) do
    socket
    |> assign(:tenant_id, assigns.tenant_id)
    |> assign(:current_user, assigns[:current_user])
    |> assign(:timezone, assigns[:timezone] || "UTC")
    |> assign(:stats_collapsed, assigns[:stats_collapsed] || false)
    |> assign(:filters_collapsed, assigns[:filters_collapsed] || false)
    |> assign(:return_to, assigns[:return_to])
    |> assign(:recording_mode, assigns[:recording_mode] || :record_all)
    |> assign_new(:probes_enabled, fn -> ReactiveProxy.Features.probes_enabled?() end)
    |> assign(:masking_enabled, assigns[:masking_enabled] || false)
    |> assign(:mask_headers, assigns[:mask_headers] || [])
    |> assign(:mask_query_params, assigns[:mask_query_params] || [])
    |> assign(:pending_updates, assigns[:pending_updates] || 0)
    |> assign(:auto_pause_enabled, assigns[:auto_pause_enabled] || false)
    |> assign(:current_uri, assigns[:current_uri])
  end

  defp sync_optional_assigns(socket, assigns) do
    socket
    |> maybe_assign(assigns, :paused)
    |> maybe_assign(assigns, :auto_paused)
  end

  defp maybe_assign(socket, assigns, key) do
    if Map.has_key?(assigns, key) do
      assign(socket, key, assigns[key])
    else
      socket
    end
  end

  defp maybe_initialize(socket, assigns) do
    if socket.assigns.initialized do
      socket
    else
      # Use initial values from URL params (passed from parent)
      initial_filters = assigns[:initial_filters] || default_filters()
      initial_time_range = assigns[:initial_time_range] || 60
      initial_date_from = assigns[:initial_date_from] || ""
      initial_date_to = assigns[:initial_date_to] || ""
      initial_paused = assigns[:initial_paused] || false

      socket
      |> assign(:initialized, true)
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> assign(:active_filter_count, count_active_filters(initial_filters))
      |> assign(:http_time_range, initial_time_range)
      |> assign(:date_from, initial_date_from)
      |> assign(:date_to, initial_date_to)
      |> assign(:paused, initial_paused)
      |> load_http_data()
    end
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
    filters = Map.get(params, "filters", socket.assigns.filters)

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
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:filter_timer, timer)
        |> assign(:filter_ref, ref)
        |> assign(:loading, true)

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

  def handle_event("change_http_time_range", %{"time_range" => "custom"}, socket) do
    socket = assign(socket, :http_time_range, :custom)
    notify_parent({:url_params_changed, %{"time_range" => "custom"}})
    {:noreply, socket}
  end

  def handle_event("change_http_time_range", %{"time_range" => time_range_str}, socket) do
    time_range = SafeParams.to_time_range(time_range_str)

    socket =
      socket
      |> assign(:http_time_range, time_range)
      |> assign(:http_page, 1)
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:last_expanded_exchange_id, nil)
      |> assign(:expanded_exchange_cache, %{})
      |> load_http_data()

    notify_parent({:url_params_changed, %{"time_range" => time_range_str}})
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

    socket =
      socket
      |> assign(:http_page, page)
      |> assign(:expanded_rows, MapSet.new())
      |> load_http_data()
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
        assign(socket, :paused, true)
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

  # HTTP exchange table events - forward to parent for now since they involve
  # complex interactions (modals, downloads, etc.)
  def handle_event("toggle_expand", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    is_expanding = not MapSet.member?(expanded_rows, row_id)

    updated_rows =
      if is_expanding do
        MapSet.put(expanded_rows, row_id)
      else
        MapSet.delete(expanded_rows, row_id)
      end

    # Track the most-recently expanded row so the palette "Copy URL" button always
    # surfaces the exchange the user just looked at, not an arbitrary set member.
    last_expanded =
      if is_expanding, do: row_id, else: socket.assigns[:last_expanded_exchange_id]

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> assign(:last_expanded_exchange_id, last_expanded)
      |> then(fn s ->
        if is_expanding,
          do: fetch_or_mark_expanded(s, row_id),
          else: force_restream_exchange(s, row_id)
      end)

    track_expanded_exchange(is_expanding, row_id, updated_rows, last_expanded)
    maybe_auto_pause(socket.assigns, is_expanding, updated_rows)

    {:noreply, socket}
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_host_to_ignore_list(current_user.current_tenant_id, url, current_user) do
        {:ok, _tenant} ->
          host =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> host
              _ -> url
            end

          socket =
            socket
            |> notify_success("Added #{host} to ignore list")
            |> push_event("notification", %{
              type: "success",
              message:
                "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
            })

          {:noreply, socket}

        {:error, :already_ignored} ->
          socket =
            socket
            |> notify_info("Host is already in the ignore list")
            |> push_event("notification", %{
              type: "info",
              message: "Host is already in the ignore list"
            })

          {:noreply, socket}

        {:error, :invalid_host} ->
          socket =
            socket
            |> notify_error("Could not extract host from URL")
            |> push_event("notification", %{
              type: "error",
              message: "Could not extract host from URL"
            })

          {:noreply, socket}

        {:error, _reason} ->
          socket =
            socket
            |> notify_error("Failed to update ignore list")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to update ignore list. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("No tenant assigned")
        |> push_event("notification", %{
          type: "error",
          message:
            "You must be assigned to a tenant to use this feature. Please contact your administrator."
        })

      {:noreply, socket}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    if current_user && current_user.current_tenant_id do
      case Settings.add_domain_to_ignore_list(current_user.current_tenant_id, url, current_user) do
        {:ok, _tenant} ->
          domain =
            case URI.parse(url) do
              %URI{host: host} when is_binary(host) -> Settings.extract_top_domain(host)
              _ -> url
            end

          socket =
            socket
            |> notify_success("Added domain #{domain} to ignore list")
            |> push_event("notification", %{
              type: "success",
              message:
                "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
            })

          {:noreply, socket}

        {:error, :already_ignored} ->
          socket =
            socket
            |> notify_info("Domain is already in the ignore list")
            |> push_event("notification", %{
              type: "info",
              message: "Domain is already in the ignore list"
            })

          {:noreply, socket}

        {:error, :invalid_domain} ->
          socket =
            socket
            |> notify_error("Could not extract domain from URL")
            |> push_event("notification", %{
              type: "error",
              message: "Could not extract domain from URL"
            })

          {:noreply, socket}

        {:error, _reason} ->
          socket =
            socket
            |> notify_error("Failed to update ignore list")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to update ignore list. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("No tenant assigned")
        |> push_event("notification", %{
          type: "error",
          message:
            "You must be assigned to a tenant to use this feature. Please contact your administrator."
        })

      {:noreply, socket}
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
          socket =
            socket
            |> notify_success("Stopped recording #{removed_entry}")
            |> push_event("notification", %{
              type: "success",
              message:
                "Successfully stopped recording #{removed_entry}. Future requests will be passed through without recording."
            })

          {:noreply, socket}

        {:error, :not_recorded} ->
          socket =
            socket
            |> notify_info("Host is not in the recorded list")
            |> push_event("notification", %{
              type: "info",
              message: "Host is not in the recorded list"
            })

          {:noreply, socket}

        {:error, :invalid_host} ->
          socket =
            socket
            |> notify_error("Could not extract host from URL")
            |> push_event("notification", %{
              type: "error",
              message: "Could not extract host from URL"
            })

          {:noreply, socket}

        {:error, _reason} ->
          socket =
            socket
            |> notify_error("Failed to update recorded list")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to update recorded list. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("No tenant assigned")
        |> push_event("notification", %{
          type: "error",
          message:
            "You must be assigned to a tenant to use this feature. Please contact your administrator."
        })

      {:noreply, socket}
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
          socket =
            socket
            |> notify_success("Stopped recording domain #{removed_entry}")
            |> push_event("notification", %{
              type: "success",
              message:
                "Successfully stopped recording #{removed_entry}. All subdomains will be passed through without recording."
            })

          {:noreply, socket}

        {:error, :not_recorded} ->
          socket =
            socket
            |> notify_info("Domain is not in the recorded list")
            |> push_event("notification", %{
              type: "info",
              message: "Domain is not in the recorded list"
            })

          {:noreply, socket}

        {:error, :invalid_domain} ->
          socket =
            socket
            |> notify_error("Could not extract domain from URL")
            |> push_event("notification", %{
              type: "error",
              message: "Could not extract domain from URL"
            })

          {:noreply, socket}

        {:error, _reason} ->
          socket =
            socket
            |> notify_error("Failed to update recorded list")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to update recorded list. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> notify_error("No tenant assigned")
        |> push_event("notification", %{
          type: "error",
          message:
            "You must be assigned to a tenant to use this feature. Please contact your administrator."
        })

      {:noreply, socket}
    end
  end

  def handle_event("skip_ssl_verification_host", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, host} <- extract_host_from_url(url),
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- get_tenant_cached(tenant_id, current_user),
         :ok <- check_host_not_in_skip_list(host, tenant),
         {:ok, updated_tenant} <- add_host_to_ssl_skip_list(tenant, host, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_ssl_skip_added(socket, host)}
    else
      {:error, :no_host} ->
        {:noreply, notify_with_push(socket, :error, "Could not extract host from URL")}

      {:error, :no_tenant} ->
        {:noreply, notify_with_push(socket, :error, "SSL configuration requires tenant context")}

      {:error, {:already_in_list, host}} ->
        {:noreply, notify_with_push(socket, :info, "Host #{host} already skips SSL verification")}

      {:error, reason} ->
        Logger.error("Failed to update SSL skip verification list: #{inspect(reason)}")

        {:noreply,
         notify_with_push(socket, :error, "Failed to update SSL skip verification list")}
    end
  end

  def handle_event("skip_ssl_verification_domain", %{"url" => url}, socket) do
    current_user = socket.assigns[:current_user]

    with {:ok, domain} <- extract_domain_from_url(url),
         pattern = "*.#{domain}",
         {:ok, tenant_id} <- get_current_tenant_id(current_user),
         {:ok, tenant} <- get_tenant_cached(tenant_id, current_user),
         :ok <- check_pattern_not_in_skip_list(pattern, tenant, domain),
         {:ok, updated_tenant} <- add_pattern_to_ssl_skip_list(tenant, pattern, current_user) do
      Settings.update_tenant_settings(tenant.id, updated_tenant)
      {:noreply, notify_ssl_domain_skip_added(socket, domain)}
    else
      {:error, :no_domain} ->
        {:noreply, notify_with_push(socket, :error, "Could not extract domain from URL")}

      {:error, :no_tenant} ->
        {:noreply, notify_with_push(socket, :error, "SSL configuration requires tenant context")}

      {:error, {:already_in_list, domain}} ->
        {:noreply,
         notify_with_push(socket, :info, "Domain #{domain} already skips SSL verification")}

      {:error, reason} ->
        Logger.error("Failed to update SSL skip verification list: #{inspect(reason)}")

        {:noreply,
         notify_with_push(socket, :error, "Failed to update SSL skip verification list")}
    end
  end

  def handle_event("extract_cert_from_exchange", %{"exchange_id" => exchange_id}, socket) do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    # Validate UUID format before querying
    case Ecto.UUID.cast(exchange_id) do
      :error ->
        {:noreply, notify_with_push(socket, :error, "Invalid exchange ID")}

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
                {:noreply, notify_with_push(socket, :error, "Could not extract host from URL")}
            end

          {:error, error} ->
            Logger.error("Failed to find exchange #{exchange_id}: #{inspect(error)}")
            {:noreply, notify_with_push(socket, :error, "Could not find exchange")}
        end
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database since streams don't maintain full data
    record = find_record_by_id_and_type_from_db(record_id, type, socket.assigns[:current_user])

    case record do
      nil ->
        # Record not found, just return noreply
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
            Logger.error("Failed to read body file from disk #{file_path}: #{inspect(reason)}")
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

  # Handle create_mock - creates a test with type :mock
  def handle_event("create_mock", %{"request_id" => request_id}, socket) do
    handle_create_test(request_id, :mock, socket)
  end

  # Handle create_spy - creates a test with type :spy
  def handle_event("create_assertion", %{"request_id" => request_id}, socket) do
    handle_create_test(request_id, :spy, socket)
  end

  # Handle create_probe - creates a test with type :probe
  def handle_event("create_probe", %{"request_id" => request_id}, socket) do
    handle_create_test(request_id, :probe, socket)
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

  def handle_event("show_raw_body", params, socket) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]

    # Simply push event to restore raw content
    event_payload = %{
      "body_id" => body_id,
      "is_prettified" => false
    }

    socket = push_event(socket, "update_body_display", event_payload)

    {:noreply, socket}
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
    tenant_id = socket.assigns.current_user.current_tenant_id

    record =
      find_record_by_id_and_type_from_db(record_id, record_type, socket.assigns[:current_user])

    content = get_record_displayable_content(record, tenant_id, body_type, record_type)

    {:noreply, expand_nested_json_content(socket, body_id, content)}
  end

  def handle_event("prettify_body", params, socket) do
    %{body_id: body_id, record_id: record_id, record_type: record_type} =
      extract_body_display_params(params)

    body_type = extract_body_type_from_id(body_id)
    tenant_id = socket.assigns.current_user.current_tenant_id

    has_nested =
      detect_nested_json_for_prettify(record_id, record_type, body_type, tenant_id, socket)

    event_payload = build_prettify_event_payload(body_id, has_nested)

    {:noreply, push_event(socket, "update_body_display", event_payload)}
  end

  def handle_event("show_response_modal", params, socket) do
    # Forward to parent for modal display
    notify_parent({:show_response_modal, params})
    {:noreply, socket}
  end

  # Private functions

  defp do_clear_filters(socket) do
    initial_filters = default_filters()

    notify_parent({:url_params_changed, %{}})
    notify_parent({:clear_filters_storage, nil})

    socket
    |> assign(:filters, initial_filters)
    |> assign(:filter_form, to_form(initial_filters))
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
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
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
    socket =
      socket
      |> assign(:date_from, date_from)
      |> assign(:date_to, date_to)

    # Reload if we have both dates
    socket =
      if date_from != "" and date_to != "" do
        socket
        |> assign(:http_page, 1)
        |> load_http_data()
      else
        socket
      end

    notify_parent(
      {:url_params_changed,
       %{
         "date_from" => date_from,
         "date_to" => date_to
       }}
    )

    {:noreply, socket}
  end

  defp process_http_batch(socket, batch) do
    # Build sets to detect when both :new_request and :new_exchange for the same ID
    # are in the same batch. In that case, we skip inserting the pending row
    # and insert the completed exchange directly (optimization to avoid flicker).
    # Single pass to build both sets efficiently.
    {request_ids_in_batch, exchange_ids_in_batch} =
      Enum.reduce(batch.messages, {MapSet.new(), MapSet.new()}, fn
        {:new_request, req}, {req_set, ex_set} ->
          {MapSet.put(req_set, req.id), ex_set}

        {:new_exchange, exchange}, {req_set, ex_set} ->
          {req_set, MapSet.put(ex_set, exchange.id)}

        _, acc ->
          acc
      end)

    # Process each message in the batch
    Enum.reduce(batch.messages, socket, fn message, acc_socket ->
      case message do
        {:new_request, request} ->
          # Skip pending row if the completed exchange is in the same batch
          if MapSet.member?(exchange_ids_in_batch, request.id) do
            acc_socket
          else
            process_new_request(acc_socket, request)
          end

        {:new_exchange, exchange} ->
          # If the request was also in this batch, we skipped inserting the pending row,
          # so just insert the completed exchange directly (no delete needed)
          if MapSet.member?(request_ids_in_batch, exchange.id) do
            process_completed_exchange_direct(acc_socket, exchange)
          else
            # Request was in a previous batch - pending row exists, update it in place
            process_new_exchange(acc_socket, exchange)
          end

        _ ->
          acc_socket
      end
    end)
  end

  defp process_new_request(socket, request_or_id) do
    request = resolve_request(request_or_id, socket)

    if request do
      new_exchange = build_pending_exchange(request)
      handle_exchange_update(socket, new_exchange)
    else
      socket
    end
  end

  defp resolve_request(%{id: _id, method: _} = request, _socket), do: request

  defp resolve_request(%{id: id}, socket) do
    current_user = socket.assigns[:current_user]
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system
    opts = [actor: actor, authorize?: current_user != nil]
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
      rules_applied: Map.get(request, :rules_applied, false),
      applied_rule_ids: Map.get(request, :applied_rule_ids, []),
      client_protocol: Map.get(request, :client_protocol, "HTTP/1.1"),
      # Include headers and query_params from broadcast for pending row expansion
      request_headers: Map.get(request, :request_headers, %{}),
      query_params: Map.get(request, :query_params, %{}),
      client_ip: Map.get(request, :client_ip),
      # Include request body preview for filtering pending requests
      request_body_preview: Map.get(request, :request_body_preview),
      expanded: false
    }
  end

  # Handle completed exchange arriving in the same batch as its request.
  # Since we skipped inserting the pending row, we just insert directly (no delete needed).
  defp process_completed_exchange_direct(socket, exchange) do
    # When paused, parent tracks pending_updates and doesn't forward to us
    if socket.assigns.paused do
      socket
    else
      # Check if exchange passes filters
      passes_filters =
        exchange_passes_filters?(
          exchange,
          socket.assigns.filters,
          socket.assigns.filters_lowercase
        )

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

  defp process_new_exchange(socket, exchange) do
    # Check if exchange passes filters BEFORE stripping fields
    # This allows filtering on body/headers which aren't kept in the minimal map
    passes_filters =
      exchange_passes_filters?(exchange, socket.assigns.filters, socket.assigns.filters_lowercase)

    # Convert to minimal map to reduce memory usage
    # Note: expanded_rows contains string IDs (from phx-value-id)
    was_expanded = MapSet.member?(socket.assigns.expanded_rows, to_string(exchange.id))

    updated_exchange =
      exchange
      |> Map.take(exchange_base_fields())
      |> Map.put(:expanded, was_expanded)

    # Handle the exchange update, passing whether it passes filters
    socket = handle_exchange_update(socket, updated_exchange, passes_filters)

    if was_expanded do
      fetch_or_mark_expanded(socket, exchange.id)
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
  defp handle_exchange_update(socket, exchange) do
    # When paused, parent tracks pending_updates and doesn't forward to us
    if socket.assigns.paused do
      socket
    else
      # Only stream updates when on page 1 - otherwise just count new messages
      if socket.assigns.http_page == 1 do
        # Check if exchange passes current filters before inserting
        if exchange_passes_filters?(
             exchange,
             socket.assigns.filters,
             socket.assigns.filters_lowercase
           ) do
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

  @doc false
  def exchange_passes_filters?(exchange, filters, filters_lc) do
    # Use short-circuit evaluation for efficiency - stop at first non-match
    # Uses precomputed lowercase filter values (filters_lc) for text matching
    exchange_passes_basic_filters?(exchange, filters, filters_lc) and
      exchange_passes_content_filters?(exchange, filters, filters_lc)
  end

  defp exchange_passes_basic_filters?(exchange, filters, filters_lc) do
    exchange_method_matches?(exchange, filters["methods"]) and
      exchange_url_matches?(exchange, filters_lc.url) and
      exchange_status_matches?(exchange, filters["status"]) and
      exchange_protocol_matches?(exchange, filters_lc.protocol) and
      exchange_client_protocol_matches?(exchange, filters_lc.client_protocol) and
      exchange_response_time_matches?(exchange, filters)
  end

  defp exchange_passes_content_filters?(exchange, filters, filters_lc) do
    exchange_body_matches?(exchange, filters_lc.body) and
      exchange_headers_matches?(exchange, filters_lc.headers) and
      exchange_query_params_matches?(exchange, filters_lc.query_params) and
      exchange_request_body_size_matches?(exchange, filters["request_body_size"]) and
      exchange_response_body_size_matches?(exchange, filters["response_body_size"])
  end

  defp exchange_method_matches?(_exchange, methods) when methods in [nil, [], ""], do: true

  defp exchange_method_matches?(exchange, methods) when is_list(methods) do
    exchange.method in methods
  end

  defp exchange_method_matches?(_exchange, _methods), do: true

  # url_filter_lc is already lowercased (or nil if empty)
  defp exchange_url_matches?(_exchange, nil), do: true

  defp exchange_url_matches?(exchange, url_filter_lc) do
    exchange_url = exchange.url || ""
    String.contains?(String.downcase(exchange_url), url_filter_lc)
  end

  defp exchange_status_matches?(_exchange, status) when status in [nil, ""], do: true

  defp exchange_status_matches?(exchange, status_filter) do
    status_codes = parse_status_codes(status_filter)
    if status_codes == [], do: true, else: exchange.status_code in status_codes
  end

  defp parse_status_codes(status_string) do
    status_string
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.flat_map(fn code ->
      case Integer.parse(code) do
        {int, ""} -> [int]
        _ -> []
      end
    end)
  end

  # protocol_filter_lc is already lowercased (or nil if empty)
  defp exchange_protocol_matches?(_exchange, nil), do: true

  defp exchange_protocol_matches?(exchange, protocol_filter_lc) do
    exchange_protocol = Map.get(exchange, :protocol_version) || ""
    String.downcase(exchange_protocol) == protocol_filter_lc
  end

  # protocol_filter_lc is already lowercased (or nil if empty)
  defp exchange_client_protocol_matches?(_exchange, nil), do: true

  defp exchange_client_protocol_matches?(exchange, protocol_filter_lc) do
    exchange_protocol = Map.get(exchange, :client_protocol) || ""
    String.downcase(exchange_protocol) == protocol_filter_lc
  end

  defp exchange_response_time_matches?(exchange, filters) do
    min_time = parse_integer(filters["response_time_min"])
    max_time = parse_integer(filters["response_time_max"])
    response_time = Map.get(exchange, :response_time_ms)

    cond do
      is_nil(min_time) and is_nil(max_time) -> true
      is_nil(response_time) -> true
      not is_nil(min_time) and response_time < min_time -> false
      not is_nil(max_time) and response_time > max_time -> false
      true -> true
    end
  end

  # body_filter_lc is already lowercased (or nil if empty)
  defp exchange_body_matches?(_exchange, nil), do: true

  defp exchange_body_matches?(exchange, body_filter_lc) do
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
      request_match =
        request_body && String.contains?(String.downcase(request_body), body_filter_lc)

      response_match =
        response_body && String.contains?(String.downcase(response_body), body_filter_lc)

      request_match || response_match
    end
  end

  # headers_filter_lc is already lowercased (or nil if empty)
  defp exchange_headers_matches?(_exchange, nil), do: true

  defp exchange_headers_matches?(exchange, headers_filter_lc) do
    request_headers = map_to_search_string(Map.get(exchange, :request_headers))
    response_headers = map_to_search_string(Map.get(exchange, :response_headers))

    String.contains?(String.downcase(request_headers), headers_filter_lc) or
      String.contains?(String.downcase(response_headers), headers_filter_lc)
  end

  # params_filter_lc is already lowercased (or nil if empty)
  defp exchange_query_params_matches?(_exchange, nil), do: true

  defp exchange_query_params_matches?(exchange, params_filter_lc) do
    query_params = map_to_search_string(Map.get(exchange, :query_params))
    String.contains?(String.downcase(query_params), params_filter_lc)
  end

  defp exchange_request_body_size_matches?(_exchange, size) when size in [nil, ""], do: true

  defp exchange_request_body_size_matches?(exchange, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes} ->
        compare_size(Map.get(exchange, :request_body_size, 0), operator, size_bytes)

      :error ->
        true
    end
  end

  defp exchange_response_body_size_matches?(_exchange, size) when size in [nil, ""], do: true

  defp exchange_response_body_size_matches?(exchange, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes} ->
        compare_size(Map.get(exchange, :response_body_size, 0), operator, size_bytes)

      :error ->
        true
    end
  end

  defp compare_size(actual, :>=, expected), do: actual >= expected
  defp compare_size(actual, :<=, expected), do: actual <= expected
  defp compare_size(actual, :>, expected), do: actual > expected
  defp compare_size(actual, :<, expected), do: actual < expected
  defp compare_size(actual, :==, expected), do: actual == expected

  # Convert map to string for text searching (similar to how Postgres casts to text)
  defp map_to_search_string(nil), do: ""
  defp map_to_search_string(map) when is_map(map), do: Jason.encode!(map)
  defp map_to_search_string(_other), do: ""

  defp parse_integer(nil), do: nil
  defp parse_integer(""), do: nil

  defp parse_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int
      :error -> nil
    end
  end

  defp parse_integer(value) when is_integer(value), do: value
  defp parse_integer(_), do: nil

  defp apply_filters_immediately(socket, filters) do
    # Calculate active filter count
    active_count = count_active_filters(filters)
    # Precompute lowercase filter values for efficient real-time matching
    filters_lowercase = precompute_lowercase_filters(filters)

    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filters_lowercase, filters_lowercase)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:http_page, 1)
      |> assign(:filter_timer, nil)
      |> load_http_data()

    # Notify parent to update URL
    notify_parent({:url_params_changed, filters_to_url_params(filters)})

    socket
  end

  # Precompute lowercase versions of text filter values to avoid repeated String.downcase calls
  # during real-time exchange matching. Original filter values remain unchanged for display.
  @doc false
  def precompute_lowercase_filters(filters) do
    %{
      url: downcase_if_present(filters["url"]),
      body: downcase_if_present(filters["body"]),
      headers: downcase_if_present(filters["headers"]),
      query_params: downcase_if_present(filters["query_params"]),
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

  defp clearing_filter?(old_filters, new_filters) do
    Enum.any?(old_filters, fn {key, old_value} ->
      new_value = Map.get(new_filters, key, "")
      non_empty?(old_value) and empty?(new_value)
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

  # Data loading functions

  defp load_http_data(socket) do
    tenant_id = socket.assigns.tenant_id
    current_user = socket.assigns.current_user

    if tenant_id do
      do_load_http_data(socket, current_user)
    else
      Logger.warning("No tenant_id available for loading HTTP data")
      socket
    end
  end

  defp do_load_http_data(socket, current_user) do
    filters = socket.assigns.filters
    page = socket.assigns.http_page
    per_page = socket.assigns.http_per_page
    timezone = socket.assigns.timezone

    # Calculate date range
    {from_date, to_date} = calculate_date_range(socket, timezone)

    # When column filters are active (URL, headers, body, etc.), cap the scan window
    # to the configured max scan rows. This prevents slow full-partition scans
    # since those columns aren't indexed — only (tenant_id, requested_at) is.
    {from_date, scan_capped_from, scan_cap_limit} =
      ScanCap.maybe_tighten_date_range(
        from_date,
        to_date,
        [
          table: "http_exchanges",
          timestamp_column: :requested_at,
          active_filter_count: count_active_filters(filters)
        ],
        socket.assigns.tenant_id
      )

    # Load per_page + 1 exchanges (sentinel pattern - no COUNT query needed)
    query_result =
      load_http_exchanges(from_date, to_date, filters, current_user,
        page: page,
        per_page: per_page + 1
      )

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
    displayed_count = length(exchanges)

    Logger.info("[HTTP Tab] Loaded #{displayed_count} exchanges (page #{page})")

    # Clean up expanded_rows to only keep IDs that exist in the loaded exchanges
    # Note: expanded_rows contains string IDs (from phx-value-id), so convert exchange.id to string
    loaded_ids = MapSet.new(exchanges, &to_string(&1.id))
    cleaned_expanded_rows = MapSet.intersection(socket.assigns.expanded_rows, loaded_ids)

    # Load details for expanded rows BEFORE stream reset to preserve order
    exchanges_with_details =
      enrich_expanded_exchanges(exchanges, cleaned_expanded_rows, current_user, socket)

    socket
    |> assign(:loading, false)
    |> assign(:error_message, error_message)
    |> assign(:scan_capped_from, scan_capped_from)
    |> assign(:scan_cap_limit, scan_cap_limit)
    |> assign(:has_next_page, has_next_page)
    |> assign(:displayed_count, displayed_count)
    |> assign(:expanded_rows, cleaned_expanded_rows)
    |> assign(:expanded_exchange_cache, %{})
    |> stream(:http_exchanges, exchanges_with_details, reset: true)
  end

  # Enrich expanded exchanges with full details BEFORE stream reset to preserve order
  # This replaces base exchanges with detailed versions in-place
  defp enrich_expanded_exchanges(exchanges, expanded_rows, current_user, socket) do
    if MapSet.size(expanded_rows) == 0 do
      exchanges
    else
      tenant_id = socket.assigns[:tenant_id]

      Enum.map(exchanges, fn exchange ->
        exchange_id_str = to_string(exchange.id)

        if MapSet.member?(expanded_rows, exchange_id_str) do
          load_expanded_exchange(exchange, current_user, tenant_id)
        else
          exchange
        end
      end)
    end
  end

  defp load_expanded_exchange(exchange, current_user, tenant_id) do
    with {:ok, db_exchange} <-
           Ash.get(HttpExchange, exchange.id, actor: current_user, tenant: tenant_id),
         {:ok, loaded_exchange} <-
           Ash.load(
             db_exchange,
             [
               :proxy_user,
               :request_text_body,
               :request_binary_body,
               :response_text_body,
               :response_binary_body,
               :request_headers,
               :response_headers,
               :query_params
             ],
             actor: current_user,
             tenant: tenant_id
           ) do
      loaded_exchange
      |> Map.put(:expanded, true)
      |> Map.put(:proxy_user_name, get_proxy_user_name(loaded_exchange))
    else
      {:error, _} -> exchange
    end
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

  defp calculate_date_range(socket, timezone) do
    case socket.assigns.http_time_range do
      :custom ->
        parse_custom_dates(socket.assigns.date_from, socket.assigns.date_to, timezone)

      minutes when is_integer(minutes) ->
        now = DateTime.utc_now()
        from_date = DateTime.add(now, -minutes, :minute)
        {from_date, now}

      _ ->
        now = DateTime.utc_now()
        from_date = DateTime.add(now, -60, :minute)
        {from_date, now}
    end
  end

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
  defp format_scan_cap_time(dt, timezone), do: ScanCap.format_scan_cap_time(dt, timezone)
  defp search_url_from_current_uri(uri), do: ScanCap.search_url_from_current_uri(uri)

  defp load_http_exchanges(nil, nil, filters, current_user, opts) do
    load_http_exchanges_with_time(60, filters, current_user, opts)
  end

  defp load_http_exchanges(from_date, to_date, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    offset = (page - 1) * per_page

    # NOTE: Always select only base fields for display - body fields are fetched on-demand
    # when rows are expanded. Filters can still query body fields without selecting them.
    HttpExchange
    |> apply_date_range_filter(from_date, to_date)
    |> Ash.Query.sort(requested_at: :desc, id: :desc)
    |> Ash.Query.offset(offset)
    |> Ash.Query.limit(per_page)
    |> Ash.Query.select(exchange_base_fields())
    |> apply_exchange_filters(filters)
    |> apply_tenant_context(current_user)
    |> execute_exchange_query(current_user)
  end

  defp load_http_exchanges_with_time(time_range_minutes, filters, current_user, opts) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 20)
    offset = (page - 1) * per_page
    cutoff_time = DateTime.add(DateTime.utc_now(), -time_range_minutes, :minute)

    # NOTE: Always select only base fields for display - body fields are fetched on-demand
    # when rows are expanded. Filters can still query body fields without selecting them.
    HttpExchange
    |> Ash.Query.filter(requested_at >= ^cutoff_time)
    |> Ash.Query.sort(requested_at: :desc, id: :desc)
    |> Ash.Query.offset(offset)
    |> Ash.Query.limit(per_page)
    |> Ash.Query.select(exchange_base_fields())
    |> apply_exchange_filters(filters)
    |> apply_tenant_context(current_user)
    |> execute_exchange_query(current_user)
  end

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
      :response_time_ms,
      :responded_at,
      :response_body_size,
      :response_storage_type,
      :response_is_truncated,
      :response_body_decompressed,
      :proxy_user_id,
      :rules_applied,
      :applied_rule_ids,
      :rule_evaluation_mode,
      :rule_evaluation_time_us,
      :compiled_rules_version,
      :test_executed,
      :executed_test_id,
      :test_execution_id,
      :test_assertion_failed,
      :protocol_version,
      :client_protocol,
      :protocol_negotiated,
      :alpn_protocol,
      :http2_stream_id,
      :http2_multiplexed,
      :inbound_connection_id,
      :outbound_connection_id
    ]
  end

  defp apply_date_range_filter(query, from_date, to_date) do
    query
    |> then(fn q ->
      if from_date, do: Ash.Query.filter(q, requested_at >= ^from_date), else: q
    end)
    |> then(fn q ->
      if to_date, do: Ash.Query.filter(q, requested_at <= ^to_date), else: q
    end)
  end

  defp apply_exchange_filters(query, filters) do
    query
    |> apply_exchange_method_filter(filters)
    |> apply_exchange_url_filter(filters)
    |> apply_exchange_id_filter(filters)
    |> apply_exchange_status_filter(filters)
    |> apply_exchange_protocol_filter(filters)
    |> apply_exchange_client_protocol_filter(filters)
    |> apply_exchange_response_time_filters(filters)
    |> apply_exchange_request_body_size_filter(filters)
    |> apply_exchange_response_body_size_filter(filters)
    |> apply_exchange_body_content_filter(filters)
    |> apply_exchange_headers_filter(filters)
    |> apply_exchange_query_params_filter(filters)
    |> apply_exchange_connection_id_filter(filters)
  end

  defp apply_exchange_method_filter(query, filters) do
    case filters["methods"] do
      methods when is_list(methods) and methods != [] ->
        Ash.Query.filter(query, method in ^methods)

      _ ->
        query
    end
  end

  defp apply_exchange_url_filter(query, filters) do
    case filters["url"] do
      url when is_binary(url) and url != "" ->
        Ash.Query.filter(query, contains(url, ^url))

      _ ->
        query
    end
  end

  defp apply_exchange_id_filter(query, filters) do
    case filters["id"] do
      id_filter when is_binary(id_filter) and id_filter != "" ->
        id_terms =
          id_filter
          |> String.split("|")
          |> Enum.map(&String.trim/1)
          |> Enum.reject(&(&1 == ""))

        if Enum.empty?(id_terms) do
          query
        else
          Enum.reduce(id_terms, query, fn term, acc_query ->
            escaped_term = QueryBuilder.escape_like_pattern(term)

            Ash.Query.filter(
              acc_query,
              fragment("CAST(? AS TEXT) ILIKE ?", id, ^"%#{escaped_term}%")
            )
          end)
        end

      _ ->
        query
    end
  end

  defp apply_exchange_status_filter(query, filters) do
    case filters["status"] do
      status when is_binary(status) and status != "" ->
        status_codes = parse_status_codes(status)

        if status_codes == [],
          do: query,
          else: Ash.Query.filter(query, status_code in ^status_codes)

      _ ->
        query
    end
  end

  defp apply_exchange_protocol_filter(query, filters) do
    case filters["protocol"] do
      "http1" -> Ash.Query.filter(query, protocol_version in ["HTTP/1.0", "HTTP/1.1"])
      "http2" -> Ash.Query.filter(query, protocol_version == "HTTP/2")
      "none" -> Ash.Query.filter(query, is_nil(protocol_version) or protocol_version == "")
      _ -> query
    end
  end

  defp apply_exchange_client_protocol_filter(query, filters) do
    case filters["client_protocol"] do
      "http1" -> Ash.Query.filter(query, client_protocol in ["HTTP/1.0", "HTTP/1.1"])
      "http2" -> Ash.Query.filter(query, client_protocol in ["HTTP/2", "HTTP/2.0"])
      "none" -> Ash.Query.filter(query, is_nil(client_protocol) or client_protocol == "")
      _ -> query
    end
  end

  defp apply_exchange_response_time_filters(query, filters) do
    query
    |> apply_exchange_response_time_min(filters)
    |> apply_exchange_response_time_max(filters)
  end

  defp apply_exchange_response_time_min(query, filters) do
    case filters["response_time_min"] do
      min when is_binary(min) and min != "" ->
        case Integer.parse(min) do
          {min_ms, ""} -> Ash.Query.filter(query, response_time_ms >= ^min_ms)
          _ -> query
        end

      _ ->
        query
    end
  end

  defp apply_exchange_response_time_max(query, filters) do
    case filters["response_time_max"] do
      max when is_binary(max) and max != "" ->
        case Integer.parse(max) do
          {max_ms, ""} -> Ash.Query.filter(query, response_time_ms <= ^max_ms)
          _ -> query
        end

      _ ->
        query
    end
  end

  defp apply_exchange_request_body_size_filter(query, filters) do
    apply_size_filter(query, filters["request_body_size"], :request_body_size)
  end

  defp apply_exchange_response_body_size_filter(query, filters) do
    apply_size_filter(query, filters["response_body_size"], :response_body_size)
  end

  defp apply_size_filter(query, size, field) when is_binary(size) and size != "" do
    case parse_size_filter(size) do
      {:ok, operator, size_bytes} ->
        apply_size_comparison(query, field, operator, size_bytes)

      :error ->
        query
    end
  end

  defp apply_size_filter(query, _, _), do: query

  defp apply_exchange_body_content_filter(query, filters) do
    case filters["body"] do
      body when is_binary(body) and body != "" ->
        # Search in both request and response text body using ILIKE
        Ash.Query.filter(
          query,
          fragment(
            "? ILIKE ? OR ? ILIKE ?",
            request_text_body,
            ^"%#{body}%",
            response_text_body,
            ^"%#{body}%"
          )
        )

      _ ->
        query
    end
  end

  defp apply_exchange_headers_filter(query, filters) do
    case filters["headers"] do
      headers when is_binary(headers) and headers != "" ->
        # Search in both request and response headers (JSONB cast to text)
        Ash.Query.filter(
          query,
          fragment(
            "?::text ILIKE ? OR ?::text ILIKE ?",
            request_headers,
            ^"%#{headers}%",
            response_headers,
            ^"%#{headers}%"
          )
        )

      _ ->
        query
    end
  end

  defp apply_exchange_query_params_filter(query, filters) do
    case filters["query_params"] do
      params when is_binary(params) and params != "" ->
        # Search in JSONB query_params (cast to text, escape LIKE wildcards)
        escaped_params = QueryBuilder.escape_like_pattern(params)

        Ash.Query.filter(
          query,
          fragment("?::text ILIKE ?", query_params, ^"%#{escaped_params}%")
        )

      _ ->
        query
    end
  end

  defp apply_exchange_connection_id_filter(query, filters) do
    query
    |> maybe_filter_inbound_connection_id(filters)
    |> maybe_filter_outbound_connection_id(filters)
  end

  defp maybe_filter_inbound_connection_id(query, %{"inbound_connection_id" => id})
       when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> Ash.Query.filter(query, inbound_connection_id == ^id)
      :error -> query
    end
  end

  defp maybe_filter_inbound_connection_id(query, _), do: query

  defp maybe_filter_outbound_connection_id(query, %{"outbound_connection_id" => id})
       when is_binary(id) and id != "" do
    case Ecto.UUID.cast(id) do
      {:ok, _} -> Ash.Query.filter(query, outbound_connection_id == ^id)
      :error -> query
    end
  end

  defp maybe_filter_outbound_connection_id(query, _), do: query

  defp parse_size_filter(size_str) do
    # Match patterns like ">100KB", "<=1MB", "50KB", etc.
    regex = ~r/^([<>]=?|=?)?\s*(\d+(?:\.\d+)?)\s*(B|KB|MB|GB)?$/i

    case Regex.run(regex, String.trim(size_str)) do
      [_, operator, number, unit] ->
        {num, _} = Float.parse(number)
        multiplier = unit_to_bytes(String.upcase(unit || "B"))
        size_bytes = round(num * multiplier)
        op = parse_operator(operator)
        {:ok, op, size_bytes}

      [_, "", number, ""] ->
        case Integer.parse(number) do
          {bytes, ""} -> {:ok, :>=, bytes}
          _ -> :error
        end

      _ ->
        :error
    end
  end

  defp unit_to_bytes("B"), do: 1
  defp unit_to_bytes("KB"), do: 1024
  defp unit_to_bytes("MB"), do: 1024 * 1024
  defp unit_to_bytes("GB"), do: 1024 * 1024 * 1024
  defp unit_to_bytes(_), do: 1

  defp parse_operator(">="), do: :>=
  defp parse_operator(">"), do: :>
  defp parse_operator("<="), do: :<=
  defp parse_operator("<"), do: :<
  defp parse_operator("="), do: :==
  defp parse_operator(""), do: :>=
  defp parse_operator(nil), do: :>=

  defp apply_size_comparison(query, :request_body_size, operator, size_bytes) do
    case operator do
      :>= -> Ash.Query.filter(query, request_body_size >= ^size_bytes)
      :<= -> Ash.Query.filter(query, request_body_size <= ^size_bytes)
      :> -> Ash.Query.filter(query, request_body_size > ^size_bytes)
      :< -> Ash.Query.filter(query, request_body_size < ^size_bytes)
      :== -> Ash.Query.filter(query, request_body_size == ^size_bytes)
    end
  end

  defp apply_size_comparison(query, :response_body_size, operator, size_bytes) do
    case operator do
      :>= -> Ash.Query.filter(query, response_body_size >= ^size_bytes)
      :<= -> Ash.Query.filter(query, response_body_size <= ^size_bytes)
      :> -> Ash.Query.filter(query, response_body_size > ^size_bytes)
      :< -> Ash.Query.filter(query, response_body_size < ^size_bytes)
      :== -> Ash.Query.filter(query, response_body_size == ^size_bytes)
    end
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
        # Don't load proxy_user here - it's only needed for expanded rows and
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

  defp find_record_by_id_and_type_from_db(record_id, "probe", current_user) do
    # Try to get from HttpExchange table
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return request portion
        %{
          id: exchange.id,
          text_body: exchange.request_text_body,
          binary_body: exchange.request_binary_body,
          storage_type: exchange.request_storage_type,
          body_file_path: exchange.request_body_file_path,
          content_type: exchange.request_content_type
        }

      _ ->
        nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "response", current_user) do
    # Try to get from HttpExchange table
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, record_id, opts) do
      {:ok, exchange} ->
        # Return response portion
        %{
          id: exchange.id,
          text_body: exchange.response_text_body,
          binary_body: exchange.response_binary_body,
          storage_type: exchange.response_storage_type,
          body_file_path: exchange.response_body_file_path,
          content_type: exchange.response_content_type
        }

      _ ->
        nil
    end
  end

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

  defp get_record_displayable_content(record, _tenant_id, _body_type, "websocket_message") do
    payload = get_websocket_payload(record)
    {:ok, :text, payload}
  end

  defp get_record_displayable_content(record, tenant_id, body_type, _record_type) do
    DataMasker.get_displayable_body_content(record, tenant_id, body_type)
  end

  defp get_websocket_payload(record) do
    cond do
      record.payload_text -> record.payload_text
      record.payload_binary -> record.payload_binary
      true -> record.payload_preview || ""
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
    case find_record_by_id_and_type_from_db(record_id, record_type, socket.assigns[:current_user]) do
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

  defp handle_create_test(request_id, test_type, socket)
       when test_type in [:mock, :spy, :probe] do
    current_user = socket.assigns.current_user
    tenant_id = socket.assigns.tenant_id

    with {:ok, exchange} <-
           Ash.get(HttpExchange, request_id, actor: current_user, tenant: tenant_id),
         :ok <- validate_exchange_has_response(exchange, test_type),
         test_params <- build_test_params_from_exchange(exchange, test_type, tenant_id),
         {:ok, created_test} <- create_test_record(test_params, current_user, tenant_id) do
      finalize_test_creation(created_test, exchange, test_type, current_user, tenant_id, socket)
    else
      {:error, :no_response} ->
        test_type_name = test_type_display_name(test_type, :lowercase)

        socket =
          notify_error(socket, "Request must have a response to create a #{test_type_name}")

        {:noreply, socket}

      {:error, :not_found} ->
        socket = notify_error(socket, "Request not found")
        {:noreply, socket}

      {:error, error} ->
        test_type_name = test_type_display_name(test_type, :lowercase)
        Logger.error("[HttpTab] Failed to create #{test_type_name}: #{inspect(error)}")
        socket = notify_error(socket, "Failed to create #{test_type_name}")
        {:noreply, socket}
    end
  end

  defp validate_exchange_has_response(exchange, _test_type) do
    if exchange.status_code, do: :ok, else: {:error, :no_response}
  end

  defp build_test_params_from_exchange(exchange, test_type, tenant_id) do
    url_string = exchange.url || "/"
    uri = URI.parse(url_string)

    url_without_query =
      if uri.query, do: String.replace(url_string, "?#{uri.query}", ""), else: url_string

    test_name = build_test_name(test_type, exchange.method, url_without_query)

    base_params = %{
      tenant_id: tenant_id,
      name: test_name,
      description: "Created from request #{exchange.id}",
      enabled: true,
      type: test_type,
      priority: 100,
      conditions: %{},
      request_headers: exchange.request_headers,
      query_params: exchange.query_params,
      request_text_body: exchange.request_text_body,
      request_binary_body: exchange.request_binary_body,
      request_body_file_path: exchange.request_body_file_path,
      request_content_type: exchange.request_content_type,
      request_body_size: exchange.request_body_size,
      request_storage_type: exchange.request_storage_type,
      request_is_truncated: exchange.request_is_truncated,
      status_code: exchange.status_code,
      response_headers: convert_headers_to_structured_list(exchange.response_headers),
      response_text_body: exchange.response_text_body,
      response_binary_body: exchange.response_binary_body,
      response_body_file_path: exchange.response_body_file_path,
      response_content_type: exchange.response_content_type,
      response_body_size: exchange.response_body_size,
      response_storage_type: exchange.response_storage_type,
      response_is_truncated: exchange.response_is_truncated,
      response_time_ms: exchange.response_time_ms,
      response_delay_ms: 0,
      assertions: %{},
      client_ip: exchange.client_ip,
      user_agent: exchange.user_agent,
      created_from_request_id: exchange.id
    }

    if test_type == :probe do
      Map.merge(base_params, %{target_url: url_string, target_method: exchange.method || "GET"})
    else
      base_params
    end
  end

  defp build_test_name(:mock, method, url), do: "Mock #{method} #{url}"
  defp build_test_name(:spy, method, url), do: "Spy #{method} #{url}"
  defp build_test_name(:probe, method, url), do: "Probe #{method} #{url}"

  defp create_test_record(test_params, current_user, tenant_id) do
    Ash.create(Test, test_params, actor: current_user, tenant: tenant_id, authorize?: true)
  end

  defp finalize_test_creation(created_test, exchange, test_type, current_user, tenant_id, socket) do
    conditions = build_test_conditions(exchange, test_type)

    case Ash.update(created_test, %{"conditions" => conditions},
           actor: current_user,
           tenant: tenant_id,
           authorize?: true
         ) do
      {:ok, updated_test} ->
        notify_test_created_success(socket, updated_test, test_type, conditions)

      {:error, update_error} ->
        Logger.error("[HttpTab] Failed to update test conditions: #{inspect(update_error)}")

        test_type_name = test_type_display_name(test_type)
        socket = notify_success(socket, "#{test_type_name} created (without conditions)")
        {:noreply, socket}
    end
  end

  defp build_test_conditions(exchange, test_type) do
    base_conditions = %{
      "0" => %{"type" => "method", "operator" => "equals", "value" => exchange.method || "GET"},
      "1" => %{
        "type" => "url",
        "operator" => "equals_without_query",
        "pattern" => exchange.url || "/"
      }
    }

    base_conditions = maybe_add_mock_header_condition(base_conditions, test_type)

    reactive_headers =
      build_reactive_header_conditions(exchange.request_headers || %{}, test_type)

    Map.merge(base_conditions, reactive_headers)
  end

  defp maybe_add_mock_header_condition(conditions, :mock) do
    mock_id = Ash.UUID.generate()

    Map.put(conditions, "2", %{
      "type" => "header",
      "field" => "REACTIVE-PROXY-TEST-ID",
      "operator" => "equals",
      "value" => mock_id
    })
  end

  defp maybe_add_mock_header_condition(conditions, _), do: conditions

  defp build_reactive_header_conditions(request_headers, test_type) do
    starting_index = if test_type == :mock, do: 3, else: 2

    request_headers
    |> Enum.filter(fn {key, _value} ->
      String.downcase(key) |> String.starts_with?("reactive-proxy-")
    end)
    |> Enum.with_index(starting_index)
    |> Enum.map(fn {{key, value}, index} ->
      {Integer.to_string(index),
       %{"type" => "header", "field" => key, "operator" => "equals", "value" => value}}
    end)
    |> Map.new()
  end

  defp notify_test_created_success(socket, updated_test, test_type, conditions) do
    # Count reactive headers (total conditions - base conditions)
    base_count = if test_type == :mock, do: 3, else: 2
    header_count = max(0, map_size(conditions) - base_count)

    condition_desc =
      if header_count > 0, do: "URL + #{header_count} header condition(s)", else: "URL condition"

    test_type_name = test_type_display_name(test_type)
    message = "#{test_type_name} created with #{condition_desc}"
    return_to = socket.assigns[:return_to] || "/monitor"
    edit_url = "/tests/#{updated_test.id}/edit?return_to=#{URI.encode_www_form(return_to)}"

    socket =
      socket
      |> put_flash(:info, message)
      |> push_event("notification", %{
        type: "success",
        message: message,
        link: edit_url,
        link_text: "Edit #{String.downcase(test_type_name)}",
        duration: 10_000
      })

    {:noreply, socket}
  end

  defp test_type_display_name(test_type, case_type \\ :titlecase)

  defp test_type_display_name(:mock, :titlecase), do: "Mock"
  defp test_type_display_name(:spy, :titlecase), do: "Spy"
  defp test_type_display_name(:probe, :titlecase), do: "Probe"
  defp test_type_display_name(:mock, :lowercase), do: "mock"
  defp test_type_display_name(:spy, :lowercase), do: "spy"
  defp test_type_display_name(:probe, :lowercase), do: "probe"

  # Convert headers map to structured list with auto_managed flags
  # Auto-managed/illegal headers are included but disabled and cannot be enabled
  defp convert_headers_to_structured_list(headers) when is_map(headers) do
    # List of headers that should not be manually managed
    illegal_headers = [
      "content-length",
      "transfer-encoding",
      "date",
      "connection",
      "keep-alive",
      "host",
      "upgrade",
      "te",
      "trailer",
      "proxy-connection",
      "proxy-authenticate",
      "proxy-authorization"
    ]

    headers
    |> Enum.with_index()
    |> Enum.map(fn {{name, value}, idx} ->
      is_illegal = String.downcase(name) in illegal_headers

      {Integer.to_string(idx),
       %{
         "name" => name,
         "value" => value,
         # Illegal headers are disabled by default
         "enabled" => !is_illegal,
         "auto_managed" => is_illegal
       }}
    end)
    |> Map.new()
  end

  defp convert_headers_to_structured_list(_headers), do: %{}

  # SSL verification helper functions

  defp extract_host_from_url(url) do
    case URI.parse(url) do
      %URI{host: nil} -> {:error, :no_host}
      %URI{host: host} -> {:ok, host}
    end
  end

  defp extract_domain_from_url(url) do
    case URI.parse(url) do
      %URI{host: nil} -> {:error, :no_domain}
      %URI{host: host} -> {:ok, Settings.extract_top_domain(host)}
    end
  end

  defp get_current_tenant_id(nil), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: nil}), do: {:error, :no_tenant}
  defp get_current_tenant_id(%{current_tenant_id: tenant_id}), do: {:ok, tenant_id}

  defp check_host_not_in_skip_list(host, tenant) do
    current_hostnames = tenant.ssl_skip_verification_hostnames || []
    if host in current_hostnames, do: {:error, {:already_in_list, host}}, else: :ok
  end

  defp check_pattern_not_in_skip_list(pattern, tenant, domain) do
    current_hostnames = tenant.ssl_skip_verification_hostnames || []
    if pattern in current_hostnames, do: {:error, {:already_in_list, domain}}, else: :ok
  end

  defp add_host_to_ssl_skip_list(tenant, host, current_user) do
    current_hostnames = tenant.ssl_skip_verification_hostnames || []
    updated_hostnames = [host | current_hostnames]

    Tenant.update(tenant, %{ssl_skip_verification_hostnames: updated_hostnames},
      actor: current_user
    )
  end

  defp add_pattern_to_ssl_skip_list(tenant, pattern, current_user) do
    current_hostnames = tenant.ssl_skip_verification_hostnames || []
    updated_hostnames = [pattern | current_hostnames]

    Tenant.update(tenant, %{ssl_skip_verification_hostnames: updated_hostnames},
      actor: current_user
    )
  end

  defp notify_ssl_skip_added(socket, target) do
    socket
    |> notify_success("Added #{target} to SSL skip verification list")
    |> push_event("notification", %{
      type: "success",
      message: "Successfully added #{target} to SSL skip verification list."
    })
  end

  defp notify_ssl_domain_skip_added(socket, domain) do
    socket
    |> notify_success("Added domain #{domain} to SSL skip verification list")
    |> push_event("notification", %{
      type: "success",
      message: "Successfully added domain #{domain} to SSL skip verification list."
    })
  end

  defp notify_with_push(socket, :error, message) do
    socket
    |> notify_error(message)
    |> push_event("notification", %{type: "error", message: message})
  end

  defp notify_with_push(socket, :info, message) do
    socket
    |> notify_info(message)
    |> push_event("notification", %{type: "info", message: message})
  end

  # Try to fetch from DB for completed exchanges, skip for pending rows
  # For pending rows, the JS hook already shows the details and data is in the stream
  defp fetch_or_mark_expanded(socket, exchange_id) do
    current_user = socket.assigns[:current_user]
    tenant_id = socket.assigns[:tenant_id]

    # Validate UUID format before querying
    case Ecto.UUID.cast(exchange_id) do
      {:ok, _uuid} -> fetch_exchange_by_id(socket, exchange_id, current_user, tenant_id)
      :error -> socket
    end
  end

  defp fetch_exchange_by_id(socket, exchange_id, current_user, tenant_id) do
    # Use a filtered query instead of Ash.get to include requested_at range.
    # The http_exchanges table is partitioned by (tenant_id, requested_at),
    # so without a requested_at filter, Postgres scans ALL partitions (~165ms).
    # With partition pruning this drops to ~1ms.
    {from_date, to_date} = calculate_date_range(socket, socket.assigns[:timezone])

    result =
      HttpExchange
      |> Ash.Query.filter(id == ^exchange_id)
      |> Ash.Query.filter(requested_at >= ^from_date and requested_at <= ^to_date)
      |> Ash.Query.load([
        :request_text_body,
        :request_binary_body,
        :response_text_body,
        :response_binary_body,
        :request_headers,
        :response_headers,
        :query_params
      ])
      |> Ash.Query.limit(1)
      |> apply_tenant_context(current_user)
      |> Ash.read_one(actor: current_user, authorize?: current_user != nil)

    case result do
      {:ok, %HttpExchange{} = loaded_exchange} ->
        # Load proxy_user with caching to avoid repeated DB queries
        loaded_exchange_with_user =
          load_proxy_user_cached(loaded_exchange, current_user, tenant_id)

        cached =
          Map.put(
            loaded_exchange_with_user,
            :proxy_user_name,
            get_proxy_user_name(loaded_exchange_with_user)
          )

        socket
        |> update(:expanded_exchange_cache, &Map.put(&1, exchange_id, cached))
        |> stream_insert(:http_exchanges, Map.put(cached, :expanded, true))

      _not_found_or_error ->
        # Not in DB (pending row) or error - just return socket
        # The JS hook already shows the details div
        # The headers are already in the data from build_pending_exchange
        socket
    end
  end

  # Re-insert exchange into stream from cache to trigger DOM update (used for collapse)
  defp force_restream_exchange(socket, exchange_id) do
    case Map.pop(socket.assigns.expanded_exchange_cache, exchange_id) do
      {nil, _cache} ->
        socket

      {exchange, updated_cache} ->
        socket
        |> assign(:expanded_exchange_cache, updated_cache)
        |> stream_insert(:http_exchanges, exchange)
    end
  end

  # Clear stale expanded state when it grows beyond the visible stream.
  defp maybe_trim_expanded_state(socket) do
    if MapSet.size(socket.assigns.expanded_rows) > @page_size do
      socket
      |> assign(:expanded_rows, MapSet.new())
      |> assign(:expanded_exchange_cache, %{})
    else
      socket
    end
  end

  # Extract proxy user name from loaded association (only used for expanded rows)
  # Load proxy_user with process dictionary caching to avoid repeated DB queries
  defp load_proxy_user_cached(exchange, _current_user, _tenant_id)
       when is_nil(exchange.proxy_user_id) do
    exchange
  end

  defp load_proxy_user_cached(exchange, current_user, tenant_id) do
    cache_key = {:proxy_user_cache, exchange.proxy_user_id}

    case Process.get(cache_key) do
      nil ->
        # Not cached, load from DB
        case Ash.get(ProxyUser, exchange.proxy_user_id, actor: current_user, tenant: tenant_id) do
          {:ok, proxy_user} ->
            Process.put(cache_key, proxy_user)
            Map.put(exchange, :proxy_user, proxy_user)

          {:error, _} ->
            exchange
        end

      cached_proxy_user ->
        # Use cached proxy_user
        Map.put(exchange, :proxy_user, cached_proxy_user)
    end
  end

  defp get_proxy_user_name(%{proxy_user: %{name: name}}) when not is_nil(name), do: name
  defp get_proxy_user_name(_), do: nil

  # Get tenant with process dictionary caching to avoid repeated DB queries
  defp get_tenant_cached(tenant_id, current_user) do
    cache_key = {:tenant_full_cache, tenant_id}

    case Process.get(cache_key) do
      nil ->
        # Not cached, load from DB
        case Tenant.get_by_id(%{id: tenant_id}, actor: current_user) do
          {:ok, _tenant} = result ->
            Process.put(cache_key, result)
            result

          error ->
            error
        end

      cached_result ->
        # Use cached tenant
        cached_result
    end
  end
end
