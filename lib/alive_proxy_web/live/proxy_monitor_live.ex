defmodule AliveProxyWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use AliveProxyWeb, :live_view
  require Logger

  alias AliveProxy.Proxy.HttpExchange
  alias AliveProxy.DataMasker
  alias AliveProxyWeb.Components.JsonFormatter
  import AliveProxyWeb.NotificationHelpers

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  # Telemetry event prefixes
  @telemetry_prefix [:alive_proxy, :live_view, :proxy_monitor]
  @health_check_interval 5_000
  # Removed unused @default_stream_size - now uses row_limit filter dynamically
  # Messages per second to trigger protection (removed unused @high_load_threshold)
  # Removed unused @batch_size module attribute

  @impl true
  def mount(params, _session, socket) do
    # Log mount event with connection status
    _mount_type = if connected?(socket), do: "connected", else: "static"

    # Emit telemetry event for mount
    :telemetry.execute(
      @telemetry_prefix ++ [:mount],
      %{count: 1},
      %{connected: connected?(socket), pid: self()}
    )

    # Load user settings for auto-pause configuration and timezone
    current_user = socket.assigns[:current_user]
    auto_pause_enabled = (current_user && current_user.auto_pause_on_expand) || false
    timezone = (current_user && current_user.timezone) || "UTC"

    # Load tenant settings for masking/redaction
    tenant_id = current_user && current_user.current_tenant_id

    tenant_settings =
      if tenant_id do
        AliveProxy.SettingsCache.get_settings(tenant_id)
      else
        AliveProxy.SettingsCache.get_settings()
      end

    mask_headers = Map.get(tenant_settings, :mask_headers, [])
    mask_query_params = Map.get(tenant_settings, :mask_query_params, [])

    # Initialize filters from URL parameters if present
    initial_filters = %{
      "all" => "",
      "methods" => [],
      "status" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      "row_limit" => "10"
    }

    # Load filters from URL params
    filters = load_filters_from_params(params, initial_filters)

    # Load initial data with filter-based limit
    limit = get_row_limit(filters)
    all_exchanges = load_http_exchanges(limit, filters, socket.assigns[:current_user])

    # Apply filters to initial data
    filtered_exchanges = apply_filters(all_exchanges, filters)
    active_count = count_active_filters(filters)

    # Limit initial load to prevent memory issues
    stream_limit = get_stream_limit(filters)
    limited_exchanges = Enum.take(filtered_exchanges, stream_limit)

    socket =
      socket
      |> assign(:page_title, "Proxy Monitor")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:current_tenant_id, tenant_id)
      |> assign(:last_request_id, get_last_request_id(all_exchanges))
      |> assign(:expanded_rows, MapSet.new())
      |> stream(:http_exchanges, limited_exchanges, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_exchanges))
      |> assign(:total_count, length(all_exchanges))
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_timer, nil)
      |> assign(:paused, false)
      |> assign(:manually_paused, false)
      |> assign(:pending_updates, 0)
      |> assign(:auto_pause_enabled, auto_pause_enabled)
      |> assign(:filter_errors, %{})
      |> assign(:timezone, timezone)
      |> assign(:masking_enabled, true)
      |> assign(:mask_headers, mask_headers)
      |> assign(:mask_query_params, mask_query_params)
      |> assign(:message_buffer, {[], []})
      |> assign(:circuit_breaker_open, false)
      |> assign(:message_count, 0)
      |> assign(:mount_time, System.system_time(:millisecond))
      |> assign(:last_health_check_time, System.system_time(:millisecond))
      |> assign(:message_rate, 0.0)
      |> assign(:dropped_messages, 0)
      |> assign(:message_queue_len, 0)
      |> assign(:memory_usage, "0 KB")
      |> assign(:expanded_rows, MapSet.new())

    socket =
      if connected?(socket) do
        # Subscribe to tenant-specific PubSub channels for real-time updates
        # Require tenant_id for proper isolation
        if tenant_id do
          Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:#{tenant_id}:requests")
          Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:#{tenant_id}:responses")
        else
          # Log warning if no tenant_id - this shouldn't happen in production
          Logger.warning(
            "[ProxyMonitor] No tenant_id found for user #{inspect(current_user && current_user.id)} - real-time updates disabled"
          )
        end

        # Check if this is a reconnect by looking for a mount_count in session
        reconnect =
          if socket.assigns[:mount_count] && socket.assigns.mount_count > 0 do
            Logger.warning(
              "[ProxyMonitor] WebSocket RECONNECTED - Session restored, PID: #{inspect(self())}"
            )

            # Emit telemetry for reconnect
            :telemetry.execute(
              @telemetry_prefix ++ [:reconnect],
              %{count: 1},
              %{pid: self(), mount_count: socket.assigns.mount_count + 1}
            )

            true
          else
            Logger.info(
              "[ProxyMonitor] LiveView connected (first mount), subscribing to PubSub channels"
            )

            false
          end

        # Subscribe directly to PubSub for simpler debugging (tenant-specific)
        # Only subscribe if we have a tenant_id
        if tenant_id do
          Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:#{tenant_id}:requests")
          Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:#{tenant_id}:responses")
        end

        # Start health monitoring
        Process.send_after(self(), :monitor_health, @health_check_interval)

        # Track mount count for reconnect detection
        socket
        |> assign(:mount_count, (socket.assigns[:mount_count] || 0) + 1)
        |> assign(:is_reconnect, reconnect)
      else
        socket
      end

    {:ok, socket}
  end

  @impl true
  def handle_params(params, _uri, socket) do
    # Handle URL parameter changes from push_patch
    # This is called when filters change and URL is updated
    filters =
      load_filters_from_params(params, %{
        "all" => "",
        "methods" => [],
        "status" => "",
        "url" => "",
        "query_params" => "",
        "headers" => "",
        "body" => "",
        "response_time_min" => "",
        "response_time_max" => "",
        "request_body_size" => "",
        "response_body_size" => "",
        "row_limit" => "10"
      })

    # Check if filters actually changed to avoid infinite loops
    if filters != socket.assigns.filters do
      # Validate size filters
      filter_errors = validate_size_filters(filters)

      # Apply the new filters - reload and restream
      limit = get_row_limit(filters)
      all_exchanges = load_http_exchanges(limit, filters, socket.assigns[:current_user])
      filtered_exchanges = apply_filters(all_exchanges, filters)
      active_count = count_active_filters(filters)

      socket =
        socket
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:expanded_rows, MapSet.new())
        |> stream(:http_exchanges, filtered_exchanges,
          reset: true,
          limit: get_stream_limit(socket.assigns.filters)
        )
        |> assign(:displayed_count, length(filtered_exchanges))
        |> assign(:total_count, length(all_exchanges))
        |> assign(:active_filter_count, active_count)
        |> assign(:filter_errors, filter_errors)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:new_request, request_or_id}, socket) do
    # Update message counter for rate calculation
    socket =
      socket
      |> update(:message_count, &(&1 + 1))

    # Emit telemetry for request received
    :telemetry.execute(
      @telemetry_prefix ++ [:request_received],
      %{count: 1},
      %{paused: socket.assigns.paused, displayed_count: socket.assigns.displayed_count}
    )

    # Handle individual request - much simpler than batch processing
    if socket.assigns.paused do
      # When paused, completely ignore messages to prevent process overload
      socket = update(socket, :dropped_messages, &(&1 + 1))

      # Emit telemetry for dropped message
      :telemetry.execute(
        @telemetry_prefix ++ [:message_dropped],
        %{count: 1},
        %{reason: :paused}
      )

      {:noreply, socket}
    else
      # Process if not paused - let Phoenix streams handle size limits
      # Check if we received just an ID or a full request
      request =
        case request_or_id do
          %{id: _id, method: _} ->
            # Full request object, use as-is
            request_or_id

          %{id: id} ->
            # Just ID, fetch minimal fields for table display
            # Old format - try to get from HttpExchange
            tenant_id =
              socket.assigns[:current_user] && socket.assigns.current_user.current_tenant_id

            actor = socket.assigns[:current_user] || :system

            opts = [
              actor: actor,
              authorize?: socket.assigns[:current_user] != nil
            ]

            opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

            case Ash.get(HttpExchange, id, opts) do
              {:ok, req} -> req
              _ -> nil
            end

          _ ->
            nil
        end

      if request do
        new_exchange = %{
          id: request.id,
          request: request,
          response: nil,
          # Default to collapsed
          expanded: false
        }

        if passes_all_filters(new_exchange, socket.assigns.filters) do
          socket =
            socket
            |> stream_insert(:http_exchanges, new_exchange,
              at: 0,
              limit: get_stream_limit(socket.assigns.filters)
            )
            |> update(:displayed_count, &min(&1 + 1, get_stream_limit(socket.assigns.filters)))
            |> update(:total_count, &(&1 + 1))
            |> assign(:last_request_id, request.id)

          {:noreply, socket}
        else
          socket =
            socket
            |> update(:total_count, &(&1 + 1))
            |> assign(:last_request_id, request.id)

          {:noreply, socket}
        end
      else
        # Request couldn't be fetched or was nil
        {:noreply, socket}
      end
    end
  end

  # Handle new format with request data included in broadcast
  def handle_info({:new_response, request_id, request_data, response, _user_id}, socket)
      when is_binary(request_id) do
    # Update message counter for rate calculation
    socket = update(socket, :message_count, &(&1 + 1))

    # Handle individual response
    if socket.assigns.paused do
      # When paused, completely ignore messages to prevent process overload
      {:noreply, socket}
    else
      try do
        # Use the request data from the broadcast - no database query needed!
        request = request_data

        if request do
          # Preserve expanded state if the row was expanded
          is_expanded = MapSet.member?(socket.assigns.expanded_rows, request.id)

          # Ensure response has the minimal fields we need for display
          # The response comes from broadcast as a full struct, extract what we need
          display_response =
            if response do
              try do
                %{
                  id: response.id,
                  status_code: response.status_code,
                  response_time_ms: response.response_time_ms,
                  responded_at: response.responded_at,
                  body_size: response.body_size,
                  storage_type: response.storage_type,
                  is_truncated: response.is_truncated,
                  retry_count: Map.get(response, :retry_count, 0)
                }
              rescue
                e ->
                  Logger.error("[ProxyMonitor] Error extracting response fields: #{inspect(e)}")
                  # Just use the whole response if field extraction fails
                  response
              end
            else
              nil
            end

          updated_exchange = %{
            id: request.id,
            request: request,
            response: display_response,
            timestamp: request.requested_at,
            # Preserve the expanded state
            expanded: is_expanded
          }

          if passes_all_filters(updated_exchange, socket.assigns.filters) do
            Logger.debug(
              "[ProxyMonitor] Response passed filters, updating stream for request #{request.id}"
            )

            # Use stream_insert with the same ID to update the existing item
            socket =
              socket
              |> stream_insert(:http_exchanges, updated_exchange)

            {:noreply, socket}
          else
            Logger.debug(
              "[ProxyMonitor] Response did not pass filters, removing from stream for request #{request.id}"
            )

            socket =
              socket
              |> stream_delete(:http_exchanges, %{id: request.id})
              |> update(:displayed_count, &max(0, &1 - 1))

            {:noreply, socket}
          end
        else
          # Request not found in database - just ignore this response
          # This can happen if the request was filtered out or if there's a race condition
          Logger.debug(
            "[ProxyMonitor] Request #{request_id} not found in database, ignoring response"
          )

          {:noreply, socket}
        end
      rescue
        error ->
          # If stream operation fails, log it and drop the message
          Logger.error("[ProxyMonitor] Error handling new_response: #{inspect(error)}")
          {:noreply, socket}
      end
    end
  end

  # Handle old format (for backward compatibility - if any old messages are still in flight)
  def handle_info({:new_response, request_id, response, user_id}, socket)
      when is_binary(request_id) do
    # Old format without request data - need to fetch from DB

    # Old format - try to get from HttpExchange
    tenant_id = socket.assigns[:current_user] && socket.assigns.current_user.current_tenant_id
    actor = socket.assigns[:current_user] || :system

    opts = [
      actor: actor,
      authorize?: socket.assigns[:current_user] != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    request =
      case Ash.get(HttpExchange, request_id, opts) do
        {:ok, exchange} ->
          # Convert to request format
          %{
            id: exchange.id,
            method: exchange.method,
            url: exchange.url,
            requested_at: exchange.requested_at,
            client_ip: exchange.client_ip,
            user_agent: exchange.user_agent
          }

        _ ->
          nil
      end

    if request do
      # Convert to new format with request data
      request_data = %{
        id: request.id,
        method: request.method,
        url: request.url,
        requested_at: request.requested_at,
        body_size: Map.get(request, :body_size, 0),
        headers: Map.get(request, :headers, %{}),
        query_params: Map.get(request, :query_params, %{})
      }

      handle_info({:new_response, request_id, request_data, response, user_id}, socket)
    else
      {:noreply, socket}
    end
  end

  @impl true
  # Handler for the new combined exchange message from HttpExchangeRecorder
  def handle_info({:new_exchange, temp_request_id, exchange}, socket) do
    # Update message counter
    socket = update(socket, :message_count, &(&1 + 1))

    if socket.assigns.paused do
      {:noreply, socket}
    else
      # Convert the exchange to the format expected by the UI
      request_data = %{
        id: exchange.id,
        method: exchange.method,
        url: exchange.url,
        requested_at: exchange.requested_at,
        body_size: exchange.request_body_size || 0,
        storage_type: exchange.request_storage_type,
        is_truncated: exchange.request_is_truncated || false,
        headers: exchange.request_headers || %{},
        query_params: exchange.query_params || %{},
        client_ip: exchange.client_ip,
        user_agent: exchange.user_agent
      }

      response_data =
        if exchange.status_code do
          %{
            # Use same ID as exchange
            id: exchange.id,
            status_code: exchange.status_code,
            response_time_ms: exchange.response_time_ms,
            responded_at: exchange.responded_at,
            body_size: exchange.response_body_size || 0,
            storage_type: exchange.response_storage_type,
            is_truncated: exchange.response_is_truncated || false,
            retry_count: exchange.retry_count || 0
          }
        else
          nil
        end

      # Find and update the existing exchange or create new one
      updated_exchange = %{
        # Use the real exchange ID
        id: exchange.id,
        request: request_data,
        response: response_data,
        timestamp: exchange.requested_at,
        expanded: MapSet.member?(socket.assigns.expanded_rows, temp_request_id)
      }

      if passes_all_filters(updated_exchange, socket.assigns.filters) do
        # First, remove the temporary request if it exists
        socket =
          socket
          |> stream_delete(:http_exchanges, %{id: temp_request_id})
          |> stream_insert(:http_exchanges, updated_exchange, at: 0)

        {:noreply, socket}
      else
        # Remove the temporary request since the complete exchange doesn't pass filters
        socket =
          socket
          |> stream_delete(:http_exchanges, %{id: temp_request_id})
          |> update(:displayed_count, &max(0, &1 - 1))

        {:noreply, socket}
      end
    end
  end

  def handle_info(:monitor_health, socket) do
    # Schedule next health check
    Process.send_after(self(), :monitor_health, @health_check_interval)

    # Get process info
    {:message_queue_len, queue_len} = Process.info(self(), :message_queue_len)
    {:memory, memory} = Process.info(self(), :memory)

    # Calculate message rate (messages per second)
    # This is the actual rate over the measurement period since last health check
    now = System.system_time(:millisecond)
    time_since_last_check = now - socket.assigns.last_health_check_time

    # Calculate rate based on messages received since last health check
    rate =
      if time_since_last_check > 0 do
        # Convert to messages per second (time_since_last_check is in milliseconds)
        socket.assigns.message_count * 1000.0 / time_since_last_check
      else
        0.0
      end

    # Emit telemetry
    :telemetry.execute(
      @telemetry_prefix ++ [:health],
      %{
        message_queue_len: queue_len,
        memory_bytes: memory,
        message_rate: rate,
        dropped_messages: socket.assigns.dropped_messages,
        displayed_count: socket.assigns.displayed_count
      },
      %{pid: self(), paused: socket.assigns.paused}
    )

    # Warn if queue is getting too large
    if queue_len > 1000 do
      Logger.warning("[ProxyMonitor] Message queue overflow: #{queue_len} messages pending")

      # Emit warning telemetry
      :telemetry.execute(
        @telemetry_prefix ++ [:queue_overflow],
        %{queue_length: queue_len},
        %{pid: self()}
      )
    end

    # Update socket with current stats for UI display
    # Reset message count for next period measurement
    {:noreply,
     socket
     |> assign(:message_rate, rate)
     |> assign(:message_queue_len, queue_len)
     |> assign(:memory_usage, format_memory(memory))
     # Reset counter for next period
     |> assign(:message_count, 0)
     # Track when we last checked
     |> assign(:last_health_check_time, now)}
  end

  # Removed unused batch processing functions (process_batch_update, process_requests, process_responses)

  @impl true
  def handle_info({:apply_filters, _filters_from_message}, socket) do
    # Use the filters from the socket assigns, not the ones from the message
    # because the socket may have been updated multiple times during the debounce period
    apply_filters_immediately(socket, socket.assigns.filters)
  end

  # Removed unused buffered message processing function

  # Removed unused flush_proxy_messages function

  # Removed unused memory management function (maybe_reset_stream_for_memory)

  # Removed unused circuit breaker functions (maybe_open_circuit_breaker, maybe_close_circuit_breaker)

  # Helper function to handle auto-pause/resume based on expanded rows
  defp handle_auto_pause_resume(socket, updated_expanded_rows) do
    # Check if auto-pause is enabled in settings
    auto_pause_enabled = socket.assigns.auto_pause_enabled

    # If auto-pause is disabled, do nothing
    if not auto_pause_enabled do
      socket
    else
      has_expanded_rows = MapSet.size(updated_expanded_rows) > 0
      currently_paused = socket.assigns.paused
      manually_paused = socket.assigns.manually_paused

      cond do
        # Don't auto-resume if manually paused
        manually_paused ->
          socket

        # Auto-pause if we have expanded rows and not currently paused
        has_expanded_rows && !currently_paused ->
          socket
          |> assign(:paused, true)
          |> assign(:pending_updates, 0)

        # Auto-resume if no expanded rows and currently paused (but not manually paused)
        !has_expanded_rows && currently_paused ->
          # Refresh data when resuming
          limit = get_row_limit(socket.assigns.filters)

          all_exchanges =
            load_http_exchanges(limit, socket.assigns.filters, socket.assigns[:current_user])

          filtered_exchanges = apply_filters(all_exchanges, socket.assigns.filters)

          socket
          |> assign(:paused, false)
          |> assign(:pending_updates, 0)
          |> assign(:dropped_messages, 0)
          |> stream(:http_exchanges, filtered_exchanges,
            reset: true,
            limit: get_stream_limit(socket.assigns.filters)
          )
          |> assign(:displayed_count, length(filtered_exchanges))
          |> assign(:total_count, length(all_exchanges))
          |> assign(:last_request_id, get_last_request_id(all_exchanges))

        # No change needed
        true ->
          socket
      end
    end
  end

  @impl true
  def handle_event("toggle_pause", _params, socket) do
    new_paused_state = !socket.assigns.paused

    socket =
      try do
        if new_paused_state do
          # Manual pausing - just update state
          socket
          |> assign(:paused, true)
          |> assign(:manually_paused, true)
          |> assign(:pending_updates, 0)
        else
          # Manual resuming - refresh data since messages were ignored

          limit = get_row_limit(socket.assigns.filters)

          all_exchanges =
            load_http_exchanges(limit, socket.assigns.filters, socket.assigns[:current_user])

          filtered_exchanges = apply_filters(all_exchanges, socket.assigns.filters)

          socket
          |> assign(:paused, false)
          |> assign(:manually_paused, false)
          |> assign(:pending_updates, 0)
          |> assign(:dropped_messages, 0)
          |> stream(:http_exchanges, filtered_exchanges,
            reset: true,
            limit: get_stream_limit(socket.assigns.filters)
          )
          |> assign(:displayed_count, length(filtered_exchanges))
          |> assign(:total_count, length(all_exchanges))
          |> assign(:last_request_id, get_last_request_id(all_exchanges))
        end
      rescue
        error ->
          require Logger
          Logger.error("Error toggling pause state: #{inspect(error)}")
          # If there's an error, just toggle the pause state without refreshing
          socket
          |> assign(:paused, new_paused_state)
          |> assign(:manually_paused, new_paused_state)
          |> assign(:pending_updates, 0)
      end

    {:noreply, socket}
  end

  def handle_event("refresh", _params, socket) do
    # Reload all data with current row limit
    limit = get_row_limit(socket.assigns.filters)

    all_exchanges =
      load_http_exchanges(limit, socket.assigns.filters, socket.assigns[:current_user])

    filtered_exchanges = apply_filters(all_exchanges, socket.assigns.filters)

    # Limit to prevent memory issues
    stream_limit = get_stream_limit(socket.assigns.filters)
    limited_exchanges = Enum.take(filtered_exchanges, stream_limit)

    socket =
      socket
      |> assign(:last_request_id, get_last_request_id(all_exchanges))
      |> stream(:http_exchanges, limited_exchanges, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_exchanges))
      |> assign(:total_count, length(all_exchanges))

    {:noreply, socket}
  end

  def handle_event("clear", _params, socket) do
    # Clear the display without deleting from database
    socket =
      socket
      |> stream(:http_exchanges, [], reset: true, limit: get_stream_limit(socket.assigns.filters))
      |> assign(:displayed_count, 0)
      |> assign(:total_count, 0)
      |> assign(:expanded_rows, MapSet.new())

    {:noreply, socket}
  end

  def handle_event("update_filters", params, socket) do
    filters = Map.get(params, "filters", %{})

    # Cancel previous timer if it exists
    if socket.assigns.filter_timer do
      Process.cancel_timer(socket.assigns.filter_timer)
    end

    # For immediate response on checkboxes and dropdowns, apply filters right away
    # For text inputs, use a small debounce
    should_debounce = has_text_input_changes?(socket.assigns.filters, filters)

    if should_debounce do
      # Debounce text inputs by 300ms
      timer = Process.send_after(self(), {:apply_filters, filters}, 300)
      # Update the filters in the socket immediately so they're available when the timer fires
      socket =
        socket
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:filter_timer, timer)

      {:noreply, socket}
    else
      # Apply filters immediately for checkboxes and dropdowns
      apply_filters_immediately(socket, filters)
    end
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
      "all" => "",
      "methods" => [],
      "status" => "",
      "url" => "",
      "query_params" => "",
      "headers" => "",
      "body" => "",
      "response_time_min" => "",
      "response_time_max" => "",
      "request_body_size" => "",
      "response_body_size" => "",
      "row_limit" => "10"
    }

    # Reload all data without filters
    limit = get_row_limit(initial_filters)
    all_exchanges = load_http_exchanges(limit, initial_filters, socket.assigns[:current_user])

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> stream(:http_exchanges, all_exchanges,
        reset: true,
        limit: get_stream_limit(initial_filters)
      )
      |> assign(:displayed_count, length(all_exchanges))
      |> assign(:total_count, length(all_exchanges))
      |> assign(:active_filter_count, 0)
      |> assign(:filter_errors, %{})
      |> push_patch(to: ~p"/monitor")

    {:noreply, socket}
  end

  def handle_event("collapse_row", %{"id" => row_id}, socket) do
    # Only collapse the row, don't affect selection
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)

    {:noreply, socket}
  end

  def handle_event("client_expanded_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.put(expanded_rows, row_id)

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)
      |> maybe_fetch_row_details(row_id)

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

    # Find the current exchange from the stream and update it with collapsed state
    # We need to fetch it from the database since we can't access stream contents directly
    socket =
      case get_exchange_from_db(row_id, socket.assigns[:current_user]) do
        {:ok, exchange} ->
          # Update the stream item with expanded: false
          socket
          |> stream_insert(:http_exchanges, Map.put(exchange, :expanded, false))

        _ ->
          socket
      end

    socket =
      socket
      |> assign(:expanded_rows, updated_rows)
      |> handle_auto_pause_resume(updated_rows)

    {:noreply, socket}
  end

  # Keep old toggle_row for backward compatibility but it's not used anymore
  def handle_event("toggle_row", %{"id" => _row_id}, socket) do
    # This is no longer used, expansion is handled client-side
    {:noreply, socket}
  end

  def handle_event("add_host_to_ignore", %{"url" => url}, socket) do
    # Extract host from URL
    host =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> host
      end

    if host do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case AliveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if host is already in the list
            if host in current_hosts do
              socket =
                socket
                |> notify_info("Host #{host} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Host #{host} is already in the ignore list"
                })

              {:noreply, socket}
            else
              # Add the new host to the ignore list
              updated_hosts = [host | current_hosts]

              case AliveProxy.Accounts.Tenant.update(tenant, %{ignored_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, _updated_tenant} ->
                  socket =
                    socket
                    |> notify_success("Added #{host} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        # Fall back to legacy Settings for users without tenant
        # This is temporary until all users are migrated
        case AliveProxy.Proxy.Settings.read() do
          {:ok, [settings | _]} ->
            current_hosts = settings.ignored_hosts || []

            if host in current_hosts do
              socket =
                socket
                |> notify_info("Host #{host} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Host #{host} is already in the ignore list"
                })

              {:noreply, socket}
            else
              updated_hosts = [host | current_hosts]

              case AliveProxy.Proxy.Settings.update(settings, %{ignored_hosts: updated_hosts}) do
                {:ok, _updated_settings} ->
                  AliveProxy.SettingsCache.refresh()

                  socket =
                    socket
                    |> notify_success("Added #{host} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          _ ->
            socket =
              socket
              |> notify_error("Failed to load settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load settings. Please try again."
              })

            {:noreply, socket}
        end
      end
    else
      socket =
        socket
        |> notify_error("Could not extract host from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract host from URL"
        })

      {:noreply, socket}
    end
  end

  def handle_event("ignore_domain", %{"url" => url}, socket) do
    # Extract the top-level domain from the URL
    domain =
      case URI.parse(url) do
        %URI{host: nil} -> nil
        %URI{host: host} -> extract_top_domain(host)
      end

    if domain do
      current_user = socket.assigns[:current_user]

      if current_user && current_user.current_tenant_id do
        # Get tenant settings
        case AliveProxy.Accounts.Tenant.get_by_id(%{id: current_user.current_tenant_id},
               actor: current_user
             ) do
          {:ok, tenant} ->
            current_hosts = tenant.ignored_hosts || []

            # Check if domain is already in the list
            if domain in current_hosts do
              socket =
                socket
                |> notify_info("Domain #{domain} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Domain #{domain} is already in the ignore list"
                })

              {:noreply, socket}
            else
              # Add the new domain to the ignore list
              updated_hosts = [domain | current_hosts]

              case AliveProxy.Accounts.Tenant.update(tenant, %{ignored_hosts: updated_hosts},
                     actor: current_user
                   ) do
                {:ok, _updated_tenant} ->
                  socket =
                    socket
                    |> notify_success("Added domain #{domain} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          {:error, _} ->
            socket =
              socket
              |> notify_error("Failed to load tenant settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load tenant settings. Please try again."
              })

            {:noreply, socket}
        end
      else
        # Fall back to legacy Settings for users without tenant
        # This is temporary until all users are migrated
        case AliveProxy.Proxy.Settings.read() do
          {:ok, [settings | _]} ->
            current_hosts = settings.ignored_hosts || []

            if domain in current_hosts do
              socket =
                socket
                |> notify_info("Domain #{domain} is already in the ignore list")
                |> push_event("notification", %{
                  type: "info",
                  message: "Domain #{domain} is already in the ignore list"
                })

              {:noreply, socket}
            else
              updated_hosts = [domain | current_hosts]

              case AliveProxy.Proxy.Settings.update(settings, %{ignored_hosts: updated_hosts}) do
                {:ok, _updated_settings} ->
                  AliveProxy.SettingsCache.refresh()

                  socket =
                    socket
                    |> notify_success("Added domain #{domain} to ignore list")
                    |> push_event("notification", %{
                      type: "success",
                      message:
                        "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
                    })

                  {:noreply, socket}

                {:error, _error} ->
                  socket =
                    socket
                    |> notify_error("Failed to update ignore list")
                    |> push_event("notification", %{
                      type: "error",
                      message: "Failed to update ignore list. Please try again."
                    })

                  {:noreply, socket}
              end
            end

          _ ->
            socket =
              socket
              |> notify_error("Failed to load settings")
              |> push_event("notification", %{
                type: "error",
                message: "Failed to load settings. Please try again."
              })

            {:noreply, socket}
        end
      end
    else
      socket =
        socket
        |> notify_error("Could not extract domain from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract domain from URL"
        })

      {:noreply, socket}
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
            filename = generate_download_filename(record, type)

            socket =
              socket
              |> push_event("download", %{
                "content" => Base.encode64(content),
                "filename" => filename,
                "content_type" => content_type || "application/octet-stream"
              })

            {:noreply, socket}

          {:error, _reason} ->
            socket = notify_error(socket, "Failed to read body file from disk")
            {:noreply, socket}
        end

      %{storage_type: storage_type, content_type: content_type}
      when storage_type in [:inline_text, :inline_binary] ->
        # Inline-stored body
        content =
          case storage_type do
            :inline_text -> record.text_body || ""
            :inline_binary -> record.binary_body || ""
          end

        if is_binary(content) and byte_size(content) > 0 do
          filename = generate_download_filename(record, type)

          socket =
            socket
            |> push_event("download", %{
              "content" => Base.encode64(content),
              "filename" => filename,
              "content_type" => content_type || "application/octet-stream"
            })

          {:noreply, socket}
        else
          socket = notify_error(socket, "No body content to download")
          {:noreply, socket}
        end

      _ ->
        socket = notify_error(socket, "Cannot download body content")
        {:noreply, socket}
    end
  end

  def handle_event("add_to_mocks", %{"request-id" => request_id}, socket) do
    current_user = socket.assigns.current_user
    current_tenant = socket.assigns.current_tenant
    tenant_id = if current_tenant, do: current_tenant.id, else: nil

    # Load the exchange with all its data
    case AliveProxy.Proxy.HttpExchange
         |> Ash.get(request_id, actor: current_user, tenant: tenant_id) do
      {:ok, exchange} ->
        # Check if the exchange has a response (status_code present)
        if exchange.status_code do
          # Create mock from exchange data
          mock_params = %{
            tenant_id: tenant_id,
            name: nil,
            description: nil,
            enabled: true,
            method: exchange.method,
            url: exchange.url,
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
            response_headers: exchange.response_headers,
            response_text_body: exchange.response_text_body,
            response_binary_body: exchange.response_binary_body,
            response_body_file_path: exchange.response_body_file_path,
            response_content_type: exchange.response_content_type,
            response_body_size: exchange.response_body_size,
            response_storage_type: exchange.response_storage_type,
            response_is_truncated: exchange.response_is_truncated,
            response_time_ms: exchange.response_time_ms,
            client_ip: exchange.client_ip,
            user_agent: exchange.user_agent,
            created_from_request_id: exchange.id
          }

          case AliveProxy.Proxy.Mock.create(mock_params, actor: current_user, tenant: tenant_id) do
            {:ok, _mock} ->
              socket = notify_success(socket, "Mock created successfully")
              {:noreply, socket}

            {:error, _changeset} ->
              socket = notify_error(socket, "Failed to create mock")
              {:noreply, socket}
          end
        else
          socket = notify_error(socket, "Request must have a response to create a mock")
          {:noreply, socket}
        end

      {:error, _} ->
        socket = notify_error(socket, "Request not found")
        {:noreply, socket}
    end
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

  def handle_event(
        "expand_nested_json",
        params,
        socket
      ) do
    # Handle both old hyphenated and new underscore formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]
    # Find the record to get the full content
    record =
      find_record_by_id_and_type_from_db(record_id, record_type, socket.assigns[:current_user])

    case record do
      nil ->
        {:noreply, socket}

      _ ->
        # Get the displayable content
        case AliveProxy.DataMasker.get_displayable_body_content(
               record,
               socket.assigns.current_user.current_tenant_id,
               nil
             ) do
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
  end

  def handle_event("prettify_body", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # Extract body_type from body_id (e.g., "body-request-..." -> "request")
    body_type =
      cond do
        String.contains?(body_id || "", "request") -> "request"
        String.contains?(body_id || "", "response") -> "response"
        true -> nil
      end

    # Check if content has nested JSON for the expand button
    has_nested =
      case find_record_by_id_and_type_from_db(
             record_id,
             record_type,
             socket.assigns[:current_user]
           ) do
        nil ->
          # Record lookup failed, don't make assumptions
          nil

        record ->
          case AliveProxy.DataMasker.get_displayable_body_content(
                 record,
                 socket.assigns.current_user.current_tenant_id,
                 body_type
               ) do
            {:ok, :text, content} ->
              case Jason.decode(content) do
                {:ok, json} -> JsonFormatter.has_nested_json?(json)
                _ -> false
              end

            # Can't determine
            _ ->
              nil
          end
      end

    # Toggle back to prettified state with nested detection
    event_payload =
      if is_nil(has_nested) do
        # Don't include has_nested if we couldn't determine it
        %{
          "body_id" => body_id,
          "is_prettified" => true
        }
      else
        %{
          "body_id" => body_id,
          "is_prettified" => true,
          "has_nested" => has_nested
        }
      end

    socket = push_event(socket, "update_body_display", event_payload)

    {:noreply, socket}
  end

  def handle_event("expand_nested_json", params, socket) do
    # Handle both formats
    body_id = params["body_id"] || params["body-id"]
    record_id = params["record_id"] || params["record-id"]
    record_type = params["record_type"] || params["record-type"]

    # Extract body_type from body_id (e.g., "body-request-..." -> "request")
    body_type =
      cond do
        String.contains?(body_id || "", "request") -> "request"
        String.contains?(body_id || "", "response") -> "response"
        true -> nil
      end

    # Get the full record and its content
    case find_record_by_id_and_type_from_db(record_id, record_type, socket.assigns[:current_user]) do
      nil ->
        {:noreply, socket}

      record ->
        case AliveProxy.DataMasker.get_displayable_body_content(
               record,
               socket.assigns.current_user.current_tenant_id,
               body_type
             ) do
          {:ok, :text, content} ->
            # Expand nested JSON using prettify_json_with_nested with expand flag
            case JsonFormatter.prettify_json_with_nested(content, true) do
              {:ok, expanded} ->
                # Colorize the expanded JSON
                colored = JsonFormatter.colorize_json(expanded, true)

                # Push event to update the display client-side
                socket =
                  push_event(socket, "update_body_display", %{
                    "body_id" => body_id,
                    "content" => colored,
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
  end

  defp apply_filters_immediately(socket, filters) do
    apply_filters_immediately(socket, filters, true)
  end

  defp apply_filters_immediately(socket, filters, should_update_url) do
    # Validate size filters
    filter_errors = validate_size_filters(filters)

    # Reload data and apply filters
    limit = get_row_limit(filters)
    all_exchanges = load_http_exchanges(limit, filters, socket.assigns[:current_user])
    filtered_exchanges = apply_filters(all_exchanges, filters)
    active_count = count_active_filters(filters)

    # Limit to prevent memory issues
    stream_limit = get_stream_limit(filters)
    limited_exchanges = Enum.take(filtered_exchanges, stream_limit)

    # Clear expanded rows when filters change to avoid confusion
    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:expanded_rows, MapSet.new())
      |> stream(:http_exchanges, limited_exchanges, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_exchanges))
      |> assign(:total_count, length(all_exchanges))
      |> assign(:active_filter_count, active_count)
      |> assign(:filter_timer, nil)
      |> assign(:filter_errors, filter_errors)

    socket =
      if should_update_url do
        # Update URL with current filters
        query_params = filters_to_url_params(filters)
        push_patch(socket, to: ~p"/monitor?#{query_params}")
      else
        socket
      end

    {:noreply, socket}
  end

  defp has_text_input_changes?(old_filters, new_filters) do
    old_filters["all"] != new_filters["all"] or
      old_filters["url"] != new_filters["url"] or
      old_filters["query_params"] != new_filters["query_params"] or
      old_filters["headers"] != new_filters["headers"] or
      old_filters["body"] != new_filters["body"] or
      old_filters["response_time_min"] != new_filters["response_time_min"] or
      old_filters["response_time_max"] != new_filters["response_time_max"] or
      old_filters["request_body_size"] != new_filters["request_body_size"] or
      old_filters["response_body_size"] != new_filters["response_body_size"]
  end

  defp needs_extra_fields_for_filters?(filters) do
    # Check if any filter that needs extra fields is active
    filters["all"] not in [nil, ""] or
      filters["headers"] not in [nil, ""] or
      filters["query_params"] not in [nil, ""] or
      filters["body"] not in [nil, ""]
  end

  # Define default arguments once
  defp load_http_exchanges(limit, filters \\ %{}, current_user \\ nil)

  defp load_http_exchanges(limit, filters, current_user) do
    # Load recent HTTP exchanges from the new combined table
    # Dynamically load fields based on active filters

    # Base fields always needed for table display
    base_fields = [
      :id,
      :method,
      :url,
      :requested_at,
      :request_body_size,
      :request_storage_type,
      :request_is_truncated,
      :status_code,
      :response_time_ms,
      :responded_at,
      :response_body_size,
      :response_storage_type,
      :response_is_truncated,
      :proxy_user_id
    ]

    # Add fields needed for filtering if filters are active
    fields =
      if needs_extra_fields_for_filters?(filters) do
        base_fields ++
          [
            :request_headers,
            :query_params,
            :user_agent,
            :client_ip,
            :request_text_body,
            :request_binary_body,
            :response_headers,
            :response_text_body,
            :response_binary_body
          ]
      else
        base_fields
      end

    query =
      HttpExchange
      |> Ash.Query.sort(requested_at: :desc)
      |> Ash.Query.limit(limit)
      |> Ash.Query.select(fields)

    # Set tenant context if user has current_tenant_id
    query =
      if current_user && current_user.current_tenant_id do
        Ash.Query.set_tenant(query, current_user.current_tenant_id)
      else
        query
      end

    # Use the current_user as actor if available, otherwise system
    actor = current_user || :system

    case Ash.read(query, actor: actor, authorize?: current_user != nil) do
      {:ok, exchanges} ->
        Logger.info("Loaded #{length(exchanges)} exchanges from http_exchanges table")

        # Load proxy_user relationship to show display names
        case Ash.load(exchanges, [:proxy_user],
               actor: actor,
               authorize?: current_user != nil,
               tenant: current_user && current_user.current_tenant_id
             ) do
          {:ok, loaded_exchanges} ->
            build_exchanges_from_table(loaded_exchanges)

          _ ->
            build_exchanges_from_table(exchanges)
        end

      {:error, reason} ->
        require Logger
        Logger.error("Failed to load HTTP exchanges: #{inspect(reason)}")
        []
    end
  end

  defp get_last_request_id([]), do: nil
  defp get_last_request_id([%{request: %{id: id}} | _]), do: id

  # Removed unused batch_stream_operations function

  # UNUSED:   defp build_exchanges(requests) do
  # UNUSED:     Enum.map(requests, fn request ->
  # UNUSED:       # Response is already loaded from the initial query
  # UNUSED:       response =
  # UNUSED:         case request.response do
  # UNUSED:           %ProxyResponse{} = resp -> resp
  # UNUSED:           _ -> nil
  # UNUSED:         end
  # UNUSED: 
  # UNUSED:       %{
  # UNUSED:         id: request.id,
  # UNUSED:         request: request,
  # UNUSED:         response: response,
  # UNUSED:         timestamp: request.requested_at,
  # UNUSED:         # Default to collapsed
  # UNUSED:         expanded: false
  # UNUSED:       }
  # UNUSED:     end)
  # UNUSED:   end

  defp build_exchanges_from_table(exchanges) do
    Enum.map(exchanges, fn exchange ->
      # Convert HttpExchange to the format expected by the UI
      request = %{
        id: exchange.id,
        method: exchange.method,
        url: exchange.url,
        requested_at: exchange.requested_at,
        body_size: exchange.request_body_size || 0,
        storage_type: exchange.request_storage_type,
        is_truncated: exchange.request_is_truncated || false,
        headers: exchange.request_headers || %{},
        query_params: exchange.query_params || %{},
        client_ip: exchange.client_ip,
        user_agent: exchange.user_agent,
        text_body: Map.get(exchange, :request_text_body),
        binary_body: Map.get(exchange, :request_binary_body),
        proxy_user: Map.get(exchange, :proxy_user),
        proxy_user_name: get_proxy_user_name(exchange)
      }

      response =
        if exchange.status_code do
          %{
            id: exchange.id,
            status_code: exchange.status_code,
            response_time_ms: exchange.response_time_ms,
            responded_at: exchange.responded_at,
            body_size: exchange.response_body_size || 0,
            storage_type: exchange.response_storage_type,
            is_truncated: exchange.response_is_truncated || false,
            headers: Map.get(exchange, :response_headers, %{}),
            text_body: Map.get(exchange, :response_text_body),
            binary_body: Map.get(exchange, :response_binary_body),
            retry_count: exchange.retry_count || 0
          }
        else
          nil
        end

      %{
        id: exchange.id,
        request: request,
        response: response,
        timestamp: exchange.requested_at,
        expanded: false
      }
    end)
  end

  defp apply_filters(exchanges, filters) do
    result =
      exchanges
      |> filter_by_all(filters["all"])
      |> filter_by_methods(filters["methods"])
      |> filter_by_status(filters["status"])
      |> filter_by_url(filters["url"])
      |> filter_by_query_params(filters["query_params"])
      |> filter_by_headers(filters["headers"])
      |> filter_by_body(filters["body"])
      |> filter_by_response_time(filters["response_time_min"], filters["response_time_max"])
      |> filter_by_request_body_size(filters["request_body_size"])
      |> filter_by_response_body_size(filters["response_body_size"])

    result
  end

  defp filter_by_all(exchanges, nil), do: exchanges
  defp filter_by_all(exchanges, ""), do: exchanges

  defp filter_by_all(exchanges, search_query) do
    search_terms = parse_or_terms(search_query)

    exchanges
    |> Enum.filter(fn exchange ->
      # Create a single searchable string from all relevant fields
      searchable_content =
        [
          # Request fields
          exchange.request.method,
          exchange.request.url,
          headers_to_searchable_string(Map.get(exchange.request, :headers)),
          map_to_searchable_string(Map.get(exchange.request, :query_params)),
          get_body_content(exchange.request),
          value_to_string(Map.get(exchange.request, :user_agent)),
          value_to_string(Map.get(exchange.request, :client_ip)),

          # Response fields (if present)
          if exchange.response do
            [
              to_string(exchange.response.status_code),
              headers_to_searchable_string(Map.get(exchange.response, :headers)),
              get_body_content(exchange.response)
            ]
          else
            []
          end
        ]
        |> List.flatten()
        |> Enum.filter(& &1)
        |> Enum.join(" ")
        |> String.downcase()

      # Check if any search term matches
      Enum.any?(search_terms, fn term ->
        String.contains?(searchable_content, String.downcase(term))
      end)
    end)
  end

  defp value_to_string(nil), do: ""
  defp value_to_string(%Ash.NotLoaded{}), do: ""
  defp value_to_string(value) when is_binary(value), do: value
  defp value_to_string(value), do: to_string(value)

  defp headers_to_searchable_string(nil), do: ""
  defp headers_to_searchable_string(%Ash.NotLoaded{}), do: ""

  defp headers_to_searchable_string(headers) when is_map(headers) do
    # Skip if it's a struct that's not a plain map
    if is_struct(headers) do
      ""
    else
      headers
      |> Enum.map(fn {key, value} -> "#{key}: #{value}" end)
      |> Enum.join(" ")
    end
  end

  defp headers_to_searchable_string(_), do: ""

  defp map_to_searchable_string(nil), do: ""
  defp map_to_searchable_string(%Ash.NotLoaded{}), do: ""

  defp map_to_searchable_string(map) when is_map(map) do
    # Skip if it's a struct that's not a plain map
    if is_struct(map) do
      ""
    else
      map
      |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)
      |> Enum.join(" ")
    end
  end

  defp map_to_searchable_string(_), do: ""

  defp get_body_content(nil), do: ""

  defp get_body_content(%{text_body: %Ash.NotLoaded{}}), do: ""
  defp get_body_content(%{text_body: text}) when is_binary(text), do: text

  defp get_body_content(%{binary_body: %Ash.NotLoaded{}}), do: ""

  defp get_body_content(%{binary_body: binary}) when is_binary(binary) do
    # Try to convert binary to string if possible
    case String.valid?(binary) do
      true -> binary
      false -> ""
    end
  end

  defp get_body_content(_), do: ""

  defp filter_by_methods(exchanges, nil), do: exchanges
  defp filter_by_methods(exchanges, []), do: exchanges

  defp filter_by_methods(exchanges, methods) when is_list(methods) do
    Enum.filter(exchanges, fn exchange ->
      exchange.request.method in methods
    end)
  end

  defp filter_by_status(exchanges, nil), do: exchanges
  defp filter_by_status(exchanges, ""), do: exchanges

  defp filter_by_status(exchanges, status_filter) do
    Enum.filter(exchanges, fn exchange ->
      case {status_filter, exchange.response} do
        {_, nil} ->
          false

        {"0", %{status_code: 0}} ->
          true

        {"2xx", %{status_code: code}} ->
          code >= 200 and code < 300

        {"3xx", %{status_code: code}} ->
          code >= 300 and code < 400

        {"4xx", %{status_code: code}} ->
          code >= 400 and code < 500

        {"5xx", %{status_code: code}} ->
          code >= 500 and code < 600

        {filter, %{status_code: code}} ->
          case Integer.parse(filter) do
            {parsed_code, ""} -> code == parsed_code
            _ -> false
          end
      end
    end)
  end

  defp filter_by_url(exchanges, nil), do: exchanges
  defp filter_by_url(exchanges, ""), do: exchanges

  defp filter_by_url(exchanges, url_filter) do
    search_terms = parse_or_terms(url_filter)

    Enum.filter(exchanges, fn exchange ->
      lowercase_url = String.downcase(exchange.request.url)

      Enum.any?(search_terms, fn term ->
        String.contains?(lowercase_url, term)
      end)
    end)
  end

  defp filter_by_query_params(exchanges, nil), do: exchanges
  defp filter_by_query_params(exchanges, ""), do: exchanges

  defp filter_by_query_params(exchanges, query_filter) do
    search_terms = parse_or_terms(query_filter)

    Enum.filter(exchanges, fn exchange ->
      search_structured_query_params(Map.get(exchange.request, :query_params), search_terms)
    end)
  end

  defp search_structured_query_params(nil, _search_terms), do: false
  defp search_structured_query_params(%Ash.NotLoaded{}, _search_terms), do: false

  defp search_structured_query_params(query_params, search_terms) when is_map(query_params) do
    # Skip if it's a struct (like Ash.NotLoaded)
    if is_struct(query_params) do
      false
    else
      # Conditionally mask query parameters for search based on settings
      search_query_params = DataMasker.mask_query_params_for_search(query_params)

      # Convert query params map to a searchable string format
      query_text =
        search_query_params
        |> Enum.map(fn {key, value} -> "#{key}=#{value}" end)
        |> Enum.join("&")
        |> String.downcase()

      Enum.any?(search_terms, fn search_term ->
        String.contains?(query_text, search_term)
      end)
    end
  end

  defp search_structured_query_params(_query_params, _search_terms), do: false

  defp filter_by_headers(exchanges, nil), do: exchanges
  defp filter_by_headers(exchanges, ""), do: exchanges

  defp filter_by_headers(exchanges, header_search) do
    search_terms = parse_or_terms(header_search)

    Enum.filter(exchanges, fn exchange ->
      request_match =
        search_headers_map_with_terms(Map.get(exchange.request, :headers), search_terms)

      response_match =
        case exchange.response do
          nil -> false
          response -> search_headers_map_with_terms(Map.get(response, :headers), search_terms)
        end

      request_match or response_match
    end)
  end

  defp search_headers_map_with_terms(nil, _search_terms), do: false
  defp search_headers_map_with_terms(%Ash.NotLoaded{}, _search_terms), do: false

  defp search_headers_map_with_terms(headers, search_terms) when is_map(headers) do
    # Skip if it's a struct (like Ash.NotLoaded)
    if is_struct(headers) do
      false
    else
      # Conditionally mask headers for search based on settings
      search_headers = DataMasker.mask_headers_for_search(headers)

      Enum.any?(search_terms, fn search_term ->
        Enum.any?(search_headers, fn {key, value} ->
          key_match = String.contains?(String.downcase(to_string(key)), search_term)
          value_match = String.contains?(String.downcase(to_string(value)), search_term)
          key_match or value_match
        end)
      end)
    end
  end

  defp search_headers_map_with_terms(_, _search_terms), do: false

  defp filter_by_body(exchanges, nil), do: exchanges
  defp filter_by_body(exchanges, ""), do: exchanges

  defp filter_by_body(exchanges, body_search) do
    search_terms = parse_or_terms(body_search)

    Enum.filter(exchanges, fn exchange ->
      request_match = search_body_content_new(exchange.request, search_terms)

      response_match =
        case exchange.response do
          nil -> false
          response -> search_body_content_new(response, search_terms)
        end

      request_match or response_match
    end)
  end

  defp search_body_content_new(record, search_terms) when is_map(record) do
    # Use new DataMasker function for body search
    search_body = DataMasker.get_body_for_search(record)

    if search_body != "" do
      lowercase_body = String.downcase(search_body)

      Enum.any?(search_terms, fn search_term ->
        String.contains?(lowercase_body, search_term)
      end)
    else
      false
    end
  end

  defp search_body_content_new(_, _search_terms), do: false

  # Legacy function for backward compatibility (can be removed later)

  defp parse_or_terms(search_string) do
    search_string
    |> String.split("|")
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.map(&String.downcase/1)
  end

  defp filter_by_response_time(exchanges, min, max) do
    exchanges
    |> filter_by_response_time_min(min)
    |> filter_by_response_time_max(max)
  end

  defp filter_by_response_time_min(exchanges, nil), do: exchanges
  defp filter_by_response_time_min(exchanges, ""), do: exchanges

  defp filter_by_response_time_min(exchanges, min_str) do
    case Integer.parse(min_str) do
      {min, ""} ->
        Enum.filter(exchanges, fn exchange ->
          case exchange.response do
            nil -> false
            %{response_time_ms: nil} -> false
            %{response_time_ms: time} -> time >= min
          end
        end)

      _ ->
        exchanges
    end
  end

  defp filter_by_response_time_max(exchanges, nil), do: exchanges
  defp filter_by_response_time_max(exchanges, ""), do: exchanges

  defp filter_by_response_time_max(exchanges, max_str) do
    case Integer.parse(max_str) do
      {max, ""} ->
        Enum.filter(exchanges, fn exchange ->
          case exchange.response do
            nil -> false
            %{response_time_ms: nil} -> false
            %{response_time_ms: time} -> time <= max
          end
        end)

      _ ->
        exchanges
    end
  end

  # Body size filtering functions

  defp filter_by_request_body_size(exchanges, nil), do: exchanges
  defp filter_by_request_body_size(exchanges, ""), do: exchanges

  defp filter_by_request_body_size(exchanges, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(exchanges, fn exchange ->
          request_size = get_body_size(exchange.request)
          apply_size_filter(request_size, operator, size_bytes, unit)
        end)

      :error ->
        exchanges
    end
  end

  defp filter_by_response_body_size(exchanges, nil), do: exchanges
  defp filter_by_response_body_size(exchanges, ""), do: exchanges

  defp filter_by_response_body_size(exchanges, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(exchanges, fn exchange ->
          case exchange.response do
            nil ->
              false

            response ->
              response_size = get_body_size(response)
              apply_size_filter(response_size, operator, size_bytes, unit)
          end
        end)

      :error ->
        exchanges
    end
  end

  # Parse size filter input like ">100KB", "<1MB", "500KB"
  defp parse_size_filter(input) when is_binary(input) do
    input = String.trim(input)

    cond do
      String.starts_with?(input, ">=") ->
        case parse_size_with_unit(String.slice(input, 2..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :>=, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "<=") ->
        case parse_size_with_unit(String.slice(input, 2..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :<=, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, ">") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :>, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "<") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, _unit} -> {:ok, :<, bytes, nil}
          :error -> :error
        end

      String.starts_with?(input, "=") ->
        case parse_size_with_unit(String.slice(input, 1..-1//1)) do
          {:ok, bytes, unit} -> {:ok, :==, bytes, unit}
          :error -> :error
        end

      true ->
        # Default to == (equal to) if no operator specified
        case parse_size_with_unit(input) do
          {:ok, bytes, unit} -> {:ok, :==, bytes, unit}
          :error -> :error
        end
    end
  end

  # Extract top-level domain from a host
  defp extract_top_domain(host) when is_binary(host) do
    parts = String.split(host, ".")

    case length(parts) do
      # Single part (e.g., "localhost")
      1 ->
        host

      # Two parts (e.g., "example.com")
      2 ->
        host

      # Three or more parts - take last two for most cases
      _ ->
        # Handle special cases like co.uk, com.au, etc.
        if Enum.at(parts, -2) in ["co", "com", "net", "org", "edu", "gov"] and
             Enum.at(parts, -1) in ["uk", "au", "jp", "nz", "za", "in", "br"] do
          # Special second-level domain (e.g., "example.co.uk")
          Enum.slice(parts, -3, 3) |> Enum.join(".")
        else
          # Standard domain (e.g., "subdomain.example.com" -> "example.com")
          Enum.slice(parts, -2, 2) |> Enum.join(".")
        end
    end
  end

  # Validate size filter inputs
  defp validate_size_filters(filters) do
    errors = %{}

    # Validate row limit
    errors =
      case validate_row_limit(filters["row_limit"]) do
        {:ok, _} ->
          errors

        {:error, message} ->
          Map.put(errors, :row_limit, message)
      end

    # Validate request body size filter
    errors =
      case filters["request_body_size"] do
        nil ->
          errors

        "" ->
          errors

        size_filter ->
          case parse_size_filter(size_filter) do
            {:ok, _, _, _} ->
              errors

            :error ->
              Map.put(
                errors,
                :request_body_size,
                "Invalid format. Use: >100KB, <1MB, 500KB (exact), etc."
              )
          end
      end

    # Validate response body size filter
    case filters["response_body_size"] do
      nil ->
        errors

      "" ->
        errors

      size_filter ->
        case parse_size_filter(size_filter) do
          {:ok, _, _, _} ->
            errors

          :error ->
            Map.put(
              errors,
              :response_body_size,
              "Invalid format. Use: >100KB, <1MB, 500KB (exact), etc."
            )
        end
    end
  end

  # Parse size with unit like "100KB", "1MB", "500" (bytes)
  # Returns {:ok, bytes, unit} where unit is :gb, :mb, :kb, :b or nil
  defp parse_size_with_unit(input) when is_binary(input) do
    input = String.trim(input)
    upper_input = String.upcase(input)

    cond do
      String.ends_with?(upper_input, "GB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024 * 1024), :gb}
          :error -> :error
        end

      String.ends_with?(upper_input, "MB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024 * 1024), :mb}
          :error -> :error
        end

      String.ends_with?(upper_input, "KB") ->
        num_part = String.slice(input, 0..-3//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num * 1024), :kb}
          :error -> :error
        end

      String.ends_with?(upper_input, "B") ->
        num_part = String.slice(input, 0..-2//1)

        case parse_number(num_part) do
          {:ok, num} -> {:ok, trunc(num), :b}
          :error -> :error
        end

      true ->
        # No unit specified, treat as bytes
        case parse_number(input) do
          {:ok, num} -> {:ok, trunc(num), :b}
          :error -> :error
        end
    end
  end

  # Parse number that could be integer or float
  defp parse_number(input) when is_binary(input) do
    input = String.trim(input)

    case Float.parse(input) do
      {num, ""} ->
        {:ok, num}

      _ ->
        case Integer.parse(input) do
          {num, ""} -> {:ok, num}
          _ -> :error
        end
    end
  end

  # Apply size comparison with tolerance for unit-based equality
  defp apply_size_filter(actual_size, operator, target_size, unit) do
    case operator do
      :> ->
        actual_size > target_size

      :>= ->
        actual_size >= target_size

      :< ->
        actual_size < target_size

      :<= ->
        actual_size <= target_size

      :== ->
        # For equality with units, apply tolerance based on the unit's precision
        case unit do
          :kb ->
            # For KB, tolerance is ±512 bytes (half a KB)
            abs(actual_size - target_size) <= 512

          :mb ->
            # For MB, tolerance is ±512KB
            abs(actual_size - target_size) <= 512 * 1024

          :gb ->
            # For GB, tolerance is ±512MB  
            abs(actual_size - target_size) <= 512 * 1024 * 1024

          _ ->
            # For bytes or no unit, exact match
            actual_size == target_size
        end
    end
  end

  defp count_active_filters(filters) do
    filters
    |> Enum.count(fn
      {"methods", methods} when is_list(methods) -> length(methods) > 0
      # Don't count row_limit as an active filter
      {"row_limit", _} -> false
      {_key, value} -> value != nil and value != ""
    end)
  end

  defp get_row_limit(filters) do
    case filters["row_limit"] do
      nil ->
        50

      "" ->
        50

      limit_str when is_binary(limit_str) ->
        case Integer.parse(limit_str) do
          {limit, ""} when limit > 0 and limit <= 50 -> limit
          _ -> 50
        end

      limit when is_integer(limit) and limit > 0 and limit <= 50 ->
        limit

      _ ->
        50
    end
  end

  # Get the stream limit based on user's row_limit setting
  # This ensures the stream respects the user's configured limit
  defp get_stream_limit(filters) do
    get_row_limit(filters)
  end

  # Validate row limit is within acceptable range
  defp validate_row_limit(row_limit_str) when is_binary(row_limit_str) do
    case Integer.parse(row_limit_str) do
      {limit, ""} when limit > 0 and limit <= 50 ->
        {:ok, limit}

      {limit, ""} when limit > 50 ->
        {:error, "Row limit cannot exceed 50"}

      {_limit, ""} ->
        {:error, "Row limit must be at least 1"}

      _ ->
        {:error, "Row limit must be a valid number"}
    end
  end

  defp validate_row_limit(""), do: {:ok, 10}
  defp validate_row_limit(nil), do: {:ok, 10}

  # Masking functions for sensitive data

  defp clean_filter_params(filters) when is_map(filters) do
    filters
    |> Enum.map(fn
      {key, ""} -> {key, ""}
      {key, nil} -> {key, ""}
      {"methods", methods} when is_list(methods) -> {"methods", methods}
      {"methods", _} -> {"methods", []}
      {key, value} when is_binary(value) -> {key, String.trim(value)}
      {key, value} -> {key, value}
    end)
    |> Map.new()
  end

  defp clean_filter_params(filters), do: filters

  # URL parameter handling functions
  defp load_filters_from_params(params, default_filters) do
    default_filters
    |> Map.merge(%{
      "all" => params["all"] || "",
      "methods" => params["methods"] || [],
      "status" => params["status"] || "",
      "url" => params["url"] || "",
      "query_params" => params["query_params"] || "",
      "headers" => params["headers"] || "",
      "body" => params["body"] || "",
      "response_time_min" => params["response_time_min"] || "",
      "response_time_max" => params["response_time_max"] || "",
      "request_body_size" => params["request_body_size"] || "",
      "response_body_size" => params["response_body_size"] || "",
      "row_limit" => params["row_limit"] || "10"
    })
    |> clean_filter_params()
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      # Skip empty values except for methods array
      {"methods", methods} when is_list(methods) -> length(methods) > 0
      # Skip default row limit
      {"row_limit", "10"} -> false
      {_key, ""} -> false
      {_key, nil} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  # Helper to get settings
  defp get_proxy_user_name(exchange) do
    case Map.get(exchange, :proxy_user) do
      %{display_name: display_name} when is_binary(display_name) -> display_name
      %{username: username} when is_binary(username) -> username
      _ -> "Unknown"
    end
  end

  defp get_settings(current_user \\ nil)

  defp get_settings(current_user) do
    # For now, still use the legacy Settings until we fully migrate to user-level settings
    # TODO: Update to use current_user.auto_pause_on_expand and current_user.timezone
    if current_user do
      %{
        auto_pause_on_expand: current_user.auto_pause_on_expand || false,
        timezone: current_user.timezone || "UTC"
      }
    else
      # Fallback to legacy Settings
      case AliveProxy.Proxy.Settings.read(actor: :system, authorize?: false) do
        {:ok, [settings]} -> settings
        # Use first if multiple exist
        {:ok, [settings | _rest]} -> settings
        # Default if no settings exist
        {:ok, []} -> %{auto_pause_on_expand: false, timezone: "UTC"}
        # Default on error
        {:error, _} -> %{auto_pause_on_expand: false, timezone: "UTC"}
      end
    end
  end

  # Format memory size for display
  defp format_memory(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} B"
    end
  end

  defp format_memory(_), do: "0 KB"

  # Parse memory value in MB from string like "50.5 MB"
  defp parse_memory_mb(memory_str) do
    case Regex.run(~r/^([\d.]+)\s*MB/, memory_str) do
      [_, value] ->
        case Float.parse(value) do
          {num, _} -> num
          _ -> 0.0
        end

      _ ->
        0.0
    end
  end

  # Get body size from record based on storage type
  defp get_body_size(record) do
    case Map.get(record, :storage_type) do
      :inline_text ->
        text_body = Map.get(record, :text_body, "")
        if is_binary(text_body), do: byte_size(text_body), else: 0

      :inline_binary ->
        binary_body = Map.get(record, :binary_body, <<>>)
        if is_binary(binary_body), do: byte_size(binary_body), else: 0

      :file ->
        Map.get(record, :body_size, 0) || 0

      _ ->
        0
    end
  end

  # Helper functions for download functionality

  # Define default argument once
  defp find_record_by_id_and_type_from_db(record_id, type, current_user \\ nil)

  defp find_record_by_id_and_type_from_db(record_id, "request", current_user) do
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

  defp find_record_by_id_and_type_from_db(_record_id, _type, _current_user), do: nil

  # Helper to find a request by ID for response updates

  # Check if an exchange passes all current filters
  defp passes_all_filters(exchange, filters) do
    [exchange]
    |> filter_by_all(filters["all"])
    |> filter_by_methods(filters["methods"])
    |> filter_by_status(filters["status"])
    |> filter_by_url(filters["url"])
    |> filter_by_query_params(filters["query_params"])
    |> filter_by_headers(filters["headers"])
    |> filter_by_body(filters["body"])
    |> filter_by_response_time(filters["response_time_min"], filters["response_time_max"])
    |> filter_by_request_body_size(filters["request_body_size"])
    |> filter_by_response_body_size(filters["response_body_size"])
    |> length() > 0
  end

  defp generate_download_filename(record, type) do
    # Create a timestamp for uniqueness
    timestamp = DateTime.utc_now() |> DateTime.to_unix()

    # Get file extension based on content type
    extension =
      case Map.get(record, :content_type) do
        "application/json" -> ".json"
        "text/plain" -> ".txt"
        "text/html" -> ".html"
        "application/xml" -> ".xml"
        "text/xml" -> ".xml"
        "application/javascript" -> ".js"
        "text/css" -> ".css"
        "image/png" -> ".png"
        "image/jpeg" -> ".jpg"
        "image/gif" -> ".gif"
        "application/pdf" -> ".pdf"
        _ -> ".bin"
      end

    "#{type}_body_#{timestamp}#{extension}"
  end

  # Helper to get an exchange from the database
  defp get_exchange_from_db(row_id, current_user \\ nil)

  defp get_exchange_from_db(row_id, current_user) do
    tenant_id = current_user && current_user.current_tenant_id
    actor = current_user || :system

    opts = [
      actor: actor,
      authorize?: current_user != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, row_id, opts) do
      {:ok, exchange} ->
        # Load proxy_user relationship
        load_opts = opts

        exchange =
          case Ash.load(exchange, [:proxy_user], load_opts) do
            {:ok, loaded} -> loaded
            _ -> exchange
          end

        # Convert exchange to expected format
        request_data = %{
          id: exchange.id,
          method: exchange.method,
          url: exchange.url,
          requested_at: exchange.requested_at,
          body_size: exchange.request_body_size || 0,
          storage_type: exchange.request_storage_type,
          is_truncated: exchange.request_is_truncated || false,
          headers: exchange.request_headers || %{},
          query_params: exchange.query_params || %{},
          client_ip: exchange.client_ip,
          user_agent: exchange.user_agent,
          proxy_user: Map.get(exchange, :proxy_user),
          proxy_user_name: get_proxy_user_name(exchange)
        }

        response_data =
          if exchange.status_code do
            %{
              id: exchange.id,
              status_code: exchange.status_code,
              response_time_ms: exchange.response_time_ms,
              responded_at: exchange.responded_at,
              body_size: exchange.response_body_size || 0,
              storage_type: exchange.response_storage_type,
              is_truncated: exchange.response_is_truncated || false,
              headers: exchange.response_headers || %{},
              retry_count: exchange.retry_count || 0
            }
          else
            nil
          end

        {:ok,
         %{
           id: exchange.id,
           request: request_data,
           response: response_data,
           timestamp: exchange.requested_at
         }}

      _ ->
        {:error, :not_found}
    end
  end

  # Helper function to fetch full details for an expanded row
  defp maybe_fetch_row_details(socket, row_id) do
    # Fetch full details for the HTTP exchange - don't use select so we get ALL fields
    tenant_id = socket.assigns[:current_user] && socket.assigns.current_user.current_tenant_id
    actor = socket.assigns[:current_user] || :system

    opts = [
      actor: actor,
      authorize?: socket.assigns[:current_user] != nil
    ]

    opts = if tenant_id, do: Keyword.put(opts, :tenant, tenant_id), else: opts

    case Ash.get(HttpExchange, row_id, opts) do
      {:ok, exchange} ->
        # Load the proxy_user relationship if needed
        load_opts = [
          actor: actor,
          authorize?: socket.assigns[:current_user] != nil
        ]

        load_opts = if tenant_id, do: Keyword.put(load_opts, :tenant, tenant_id), else: load_opts

        case Ash.load(exchange, [:proxy_user], load_opts) do
          {:ok, loaded_exchange} ->
            # Convert exchange to the format expected by the UI
            request_data = %{
              id: loaded_exchange.id,
              method: loaded_exchange.method,
              url: loaded_exchange.url,
              requested_at: loaded_exchange.requested_at,
              body_size: loaded_exchange.request_body_size || 0,
              storage_type: loaded_exchange.request_storage_type,
              is_truncated: loaded_exchange.request_is_truncated || false,
              headers: loaded_exchange.request_headers || %{},
              query_params: loaded_exchange.query_params || %{},
              client_ip: loaded_exchange.client_ip,
              user_agent: loaded_exchange.user_agent,
              text_body: loaded_exchange.request_text_body,
              binary_body: loaded_exchange.request_binary_body,
              content_type: loaded_exchange.request_content_type,
              proxy_user: loaded_exchange.proxy_user,
              proxy_user_name: get_proxy_user_name(loaded_exchange),
              # Keep for legacy support
              user: loaded_exchange.user
            }

            response_data =
              if loaded_exchange.status_code do
                %{
                  id: loaded_exchange.id,
                  status_code: loaded_exchange.status_code,
                  response_time_ms: loaded_exchange.response_time_ms,
                  responded_at: loaded_exchange.responded_at,
                  body_size: loaded_exchange.response_body_size || 0,
                  storage_type: loaded_exchange.response_storage_type,
                  is_truncated: loaded_exchange.response_is_truncated || false,
                  headers: loaded_exchange.response_headers || %{},
                  text_body: loaded_exchange.response_text_body,
                  binary_body: loaded_exchange.response_binary_body,
                  content_type: loaded_exchange.response_content_type,
                  retry_count: loaded_exchange.retry_count || 0
                }
              else
                nil
              end

            # Store the detailed data with expanded state
            detailed_exchange = %{
              id: loaded_exchange.id,
              request: request_data,
              response: response_data,
              # Include the full exchange for body_display component
              exchange: loaded_exchange,
              # Mark as expanded so the template renders it correctly
              expanded: true
            }

            # Update the stream item with the detailed data
            socket
            |> stream_insert(:http_exchanges, detailed_exchange)

          {:error, _} ->
            socket
        end

      {:error, _} ->
        socket
    end
  end
end
