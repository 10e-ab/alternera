defmodule AliveProxyWeb.ProxyMonitorLive do
  @moduledoc """
  LiveView for monitoring proxy requests and responses in real-time.
  Displays streaming requests/responses with visual linking.
  """

  use AliveProxyWeb, :live_view
  require Logger

  alias AliveProxy.Proxy.{ProxyRequest, ProxyResponse}
  alias AliveProxy.DataMasker

  on_mount {AliveProxyWeb.LiveUserAuth, :live_user_required}

  # Telemetry event prefixes
  @telemetry_prefix [:alive_proxy, :live_view, :proxy_monitor]
  @health_check_interval 5_000
  # Default maximum items in stream - now configurable via the row_limit filter
  # When new items are added beyond this limit, the oldest items are removed
  @default_stream_size 100
  # Messages per second to trigger protection
  @high_load_threshold 50
  # Process messages in smaller batches
  @batch_size 10

  @impl true
  def mount(params, _session, socket) do
    # Log mount event with connection status
    mount_type = if connected?(socket), do: "connected", else: "static"
    Logger.info("[ProxyMonitor] Mounting LiveView - Type: #{mount_type}, PID: #{inspect(self())}")

    # Emit telemetry event for mount
    :telemetry.execute(
      @telemetry_prefix ++ [:mount],
      %{count: 1},
      %{connected: connected?(socket), pid: self()}
    )

    # Load settings for auto-pause configuration and timezone
    settings = get_settings()
    auto_pause_enabled = Map.get(settings, :auto_pause_on_expand, false)
    timezone = Map.get(settings, :timezone, "UTC")

    # Initialize filters from URL parameters if present
    initial_filters = %{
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
      "row_limit" => "100"
    }

    # Load filters from URL params
    filters = load_filters_from_params(params, initial_filters)

    # Load initial data with filter-based limit
    limit = get_row_limit(filters)
    all_request_pairs = load_request_response_pairs(limit)

    # Apply filters to initial data
    filtered_pairs = apply_filters(all_request_pairs, filters)
    active_count = count_active_filters(filters)

    # Limit initial load to prevent memory issues
    stream_limit = get_stream_limit(filters)
    limited_pairs = Enum.take(filtered_pairs, stream_limit)

    socket =
      socket
      |> assign(:page_title, "Proxy Monitor")
      |> assign(:current_scope, socket.assigns[:current_user])
      |> assign(:last_request_id, get_last_request_id(all_request_pairs))
      |> assign(:expanded_rows, MapSet.new())
      |> stream(:request_pairs, limited_pairs, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_pairs))
      |> assign(:total_count, length(all_request_pairs))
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
      |> assign(:message_buffer, {[], []})
      |> assign(:circuit_breaker_open, false)
      |> assign(:message_count, 0)
      |> assign(:mount_time, System.system_time(:millisecond))
      |> assign(:last_message_time, System.system_time(:millisecond))
      |> assign(:message_rate, 0.0)
      |> assign(:dropped_messages, 0)
      |> assign(:message_queue_len, 0)
      |> assign(:memory_usage, "0 KB")

    socket =
      if connected?(socket) do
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

        # Subscribe directly to PubSub for simpler debugging
        Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:requests")
        Phoenix.PubSub.subscribe(AliveProxy.PubSub, "proxy:responses")

        # Start health monitoring
        Process.send_after(self(), :monitor_health, @health_check_interval)

        # Track mount count for reconnect detection
        socket
        |> assign(:mount_count, (socket.assigns[:mount_count] || 0) + 1)
        |> assign(:is_reconnect, reconnect)
      else
        Logger.debug("[ProxyMonitor] Static mount - no subscriptions")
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
        "row_limit" => "100"
      })

    # Check if filters actually changed to avoid infinite loops
    if filters != socket.assigns.filters do
      # Validate size filters
      filter_errors = validate_size_filters(filters)

      # Apply the new filters - reload and restream
      limit = get_row_limit(filters)
      all_request_pairs = load_request_response_pairs(limit)
      filtered_pairs = apply_filters(all_request_pairs, filters)
      active_count = count_active_filters(filters)

      socket =
        socket
        |> assign(:filters, filters)
        |> assign(:filter_form, to_form(filters))
        |> assign(:expanded_rows, MapSet.new())
        |> stream(:request_pairs, filtered_pairs, reset: true, limit: get_stream_limit(socket.assigns.filters))
        |> assign(:displayed_count, length(filtered_pairs))
        |> assign(:total_count, length(all_request_pairs))
        |> assign(:active_filter_count, active_count)
        |> assign(:filter_errors, filter_errors)

      {:noreply, socket}
    else
      {:noreply, socket}
    end
  end

  @impl true
  def handle_info({:new_request, request}, socket) do
    # Update message tracking
    now = System.system_time(:millisecond)

    socket =
      socket
      |> assign(:message_count, socket.assigns.message_count + 1)
      |> assign(:last_message_time, now)

    # Emit telemetry for request received
    :telemetry.execute(
      @telemetry_prefix ++ [:request_received],
      %{count: 1},
      %{paused: socket.assigns.paused, displayed_count: socket.assigns.displayed_count}
    )

    # Handle individual request - much simpler than batch processing
    if socket.assigns.paused do
      # When paused, completely ignore messages to prevent process overload
      Logger.debug("[ProxyMonitor] Dropping request while paused: #{request.id}")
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
      new_pair = %{
        id: request.id,
        request: request,
        response: nil
      }

      if passes_all_filters(new_pair, socket.assigns.filters) do
        socket =
          socket
          |> stream_insert(:request_pairs, new_pair, at: 0, limit: get_stream_limit(socket.assigns.filters))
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
    end
  end

  def handle_info({:new_response, request, response}, socket) do
    # Handle individual response - much simpler
    if socket.assigns.paused do
      # When paused, completely ignore messages to prevent process overload
      {:noreply, socket}
    else
      try do
        updated_pair = %{
          id: request.id,
          request: request,
          response: response,
          timestamp: request.requested_at
        }

        if passes_all_filters(updated_pair, socket.assigns.filters) do
          socket =
            socket
            |> stream_delete(:request_pairs, %{id: request.id})
            |> stream_insert(:request_pairs, updated_pair, at: 0, limit: get_stream_limit(socket.assigns.filters))

          {:noreply, socket}
        else
          socket =
            socket
            |> stream_delete(:request_pairs, %{id: request.id})
            |> update(:displayed_count, &max(0, &1 - 1))

          {:noreply, socket}
        end
      rescue
        _error ->
          # If stream operation fails, just drop the message
          {:noreply, socket}
      end
    end
  end

  @impl true
  def handle_info(:monitor_health, socket) do
    # Schedule next health check
    Process.send_after(self(), :monitor_health, @health_check_interval)

    # Get process info
    {:message_queue_len, queue_len} = Process.info(self(), :message_queue_len)
    {:memory, memory} = Process.info(self(), :memory)

    # Calculate message rate (messages per second)
    now = System.system_time(:millisecond)
    time_diff = now - socket.assigns.last_message_time

    rate =
      if time_diff > 0 do
        socket.assigns.message_count * 1000 / time_diff
      else
        0.0
      end

    # Log health metrics
    Logger.debug(
      "[ProxyMonitor] Health: Queue=#{queue_len}, Memory=#{memory}, Rate=#{Float.round(rate, 2)}/s, Dropped=#{socket.assigns.dropped_messages}"
    )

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
    {:noreply, 
     socket
     |> assign(:message_rate, rate)
     |> assign(:message_queue_len, queue_len)
     |> assign(:memory_usage, format_memory(memory))}
  end

  # Process batch updates from the GenServer
  defp process_batch_update(socket, batch) do
    socket = process_requests(socket, batch.requests)
    socket = process_responses(socket, batch.responses)
    socket
  end

  defp process_requests(socket, requests) do
    # Check if we need to reset the stream to prevent memory issues
    socket = maybe_reset_stream_for_memory(socket)

    Enum.reduce(requests, socket, fn request, acc ->
      try do
        new_pair = %{
          id: request.id,
          request: request,
          response: nil
        }

        passes_filter = passes_all_filters(new_pair, acc.assigns.filters)

        acc =
          if passes_filter && acc.assigns.displayed_count < 300 do
            acc
            |> stream_insert(:request_pairs, new_pair, at: 0, limit: get_stream_limit(socket.assigns.filters))
            |> update(:displayed_count, &(&1 + 1))
          else
            acc
          end

        acc
        |> update(:total_count, &(&1 + 1))
        |> assign(:last_request_id, request.id)
      rescue
        error ->
          require Logger
          Logger.debug("Error processing request: #{inspect(error)}")
          acc
      end
    end)
  end

  defp process_responses(socket, responses) do
    # Check if we need to reset the stream to prevent memory issues
    socket = maybe_reset_stream_for_memory(socket)

    Enum.reduce(responses, socket, fn {request, response}, acc ->
      try do
        updated_pair = %{
          id: request.id,
          request: request,
          response: response,
          timestamp: request.requested_at
        }

        passes_filter = passes_all_filters(updated_pair, acc.assigns.filters)

        if passes_filter do
          acc
          |> stream_delete(:request_pairs, %{id: request.id})
          |> stream_insert(:request_pairs, updated_pair, at: 0, limit: get_stream_limit(socket.assigns.filters))
        else
          acc
          |> stream_delete(:request_pairs, %{id: request.id})
          |> update(:displayed_count, &max(0, &1 - 1))
        end
      rescue
        error ->
          require Logger
          Logger.debug("Error processing response: #{inspect(error)}")
          acc
      end
    end)
  end

  @impl true
  def handle_info({:apply_filters, filters}, socket) do
    apply_filters_immediately(socket, filters)
  end

  # Process buffered messages in batch
  defp process_buffered_messages(socket) do
    {requests, responses} = socket.assigns.message_buffer

    # Limit batch size to prevent overwhelming the stream
    max_batch_size = 50
    limited_requests = Enum.take(requests, max_batch_size)
    limited_responses = Enum.take(responses, max_batch_size)

    # Store remaining items for next batch
    remaining_requests = Enum.drop(requests, max_batch_size)
    remaining_responses = Enum.drop(responses, max_batch_size)

    # Process requests (reversed to maintain order)
    socket =
      Enum.reduce(Enum.reverse(limited_requests), socket, fn request, acc ->
        try do
          new_pair = %{
            id: request.id,
            request: request,
            response: nil
          }

          passes_filter = passes_all_filters(new_pair, acc.assigns.filters)

          acc =
            if passes_filter && acc.assigns.displayed_count < 1000 do
              acc
              |> stream_insert(:request_pairs, new_pair, at: 0)
              |> update(:displayed_count, &(&1 + 1))
            else
              acc
            end

          acc
          |> update(:total_count, &(&1 + 1))
          |> assign(:last_request_id, request.id)
        rescue
          error ->
            require Logger
            Logger.debug("Error processing request in batch: #{inspect(error)}")
            acc
        end
      end)

    # Process responses (reversed to maintain order)
    socket =
      Enum.reduce(Enum.reverse(limited_responses), socket, fn {request, response}, acc ->
        try do
          updated_pair = %{
            id: request.id,
            request: request,
            response: response,
            timestamp: request.requested_at
          }

          passes_filter = passes_all_filters(updated_pair, acc.assigns.filters)

          if passes_filter do
            acc
            |> stream_delete(:request_pairs, %{id: request.id})
            |> stream_insert(:request_pairs, updated_pair, at: 0, limit: get_stream_limit(socket.assigns.filters))
          else
            acc
            |> stream_delete(:request_pairs, %{id: request.id})
            |> update(:displayed_count, &max(0, &1 - 1))
          end
        rescue
          error ->
            require Logger
            Logger.debug("Error processing response in batch: #{inspect(error)}")
            acc
        end
      end)

    # Update buffer with remaining items and reset counters
    socket =
      socket
      |> assign(:message_buffer, {remaining_requests, remaining_responses})
      |> assign(:message_count, length(remaining_requests) + length(remaining_responses))
      |> maybe_close_circuit_breaker()

    socket
  end

  # Flush all proxy messages from the process mailbox when pausing
  defp flush_proxy_messages() do
    # Non-recursive approach to avoid stack overflow
    # Limit to 1000 messages to prevent infinite loops
    Enum.reduce_while(1..1000, 0, fn _, count ->
      receive do
        {:new_request, _request} ->
          {:cont, count + 1}

        {:new_response, _request, _response} ->
          {:cont, count + 1}
      after
        0 ->
          # No more messages in mailbox
          {:halt, count}
      end
    end)
  end

  # Memory management function to prevent browser crashes
  defp maybe_reset_stream_for_memory(socket) do
    # If displayed_count is high, reset the stream to prevent memory issues
    if socket.assigns.displayed_count > 250 do
      require Logger

      Logger.debug(
        "Resetting stream to prevent memory issues (count: #{socket.assigns.displayed_count})"
      )

      # Load recent request pairs to repopulate
      limit = get_row_limit(socket.assigns.filters)
      recent_pairs = load_request_response_pairs(min(limit, 100))
      filtered_pairs = apply_filters(recent_pairs, socket.assigns.filters)

      socket
      |> stream(:request_pairs, filtered_pairs, reset: true, limit: get_stream_limit(socket.assigns.filters))
      |> assign(:displayed_count, length(filtered_pairs))
    else
      socket
    end
  end

  # Circuit breaker functions to prevent message overflow
  defp maybe_open_circuit_breaker(socket, message_count) do
    # Open circuit breaker if we have more than 200 messages queued
    if message_count > 200 && !socket.assigns.circuit_breaker_open do
      require Logger
      Logger.warning("Circuit breaker opened - too many messages queued (#{message_count})")
      assign(socket, :circuit_breaker_open, true)
    else
      socket
    end
  end

  defp maybe_close_circuit_breaker(socket) do
    # Close circuit breaker when message count is manageable
    if socket.assigns.message_count < 50 && socket.assigns.circuit_breaker_open do
      require Logger

      Logger.info(
        "Circuit breaker closed - message queue manageable (#{socket.assigns.message_count})"
      )

      assign(socket, :circuit_breaker_open, false)
    else
      socket
    end
  end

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
          all_request_pairs = load_request_response_pairs(limit)
          filtered_pairs = apply_filters(all_request_pairs, socket.assigns.filters)

          socket
          |> assign(:paused, false)
          |> assign(:pending_updates, 0)
          |> stream(:request_pairs, filtered_pairs, reset: true, limit: get_stream_limit(socket.assigns.filters))
          |> assign(:displayed_count, length(filtered_pairs))
          |> assign(:total_count, length(all_request_pairs))
          |> assign(:last_request_id, get_last_request_id(all_request_pairs))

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
          all_request_pairs = load_request_response_pairs(limit)
          filtered_pairs = apply_filters(all_request_pairs, socket.assigns.filters)

          socket
          |> assign(:paused, false)
          |> assign(:manually_paused, false)
          |> assign(:pending_updates, 0)
          |> stream(:request_pairs, filtered_pairs, reset: true, limit: get_stream_limit(socket.assigns.filters))
          |> assign(:displayed_count, length(filtered_pairs))
          |> assign(:total_count, length(all_request_pairs))
          |> assign(:last_request_id, get_last_request_id(all_request_pairs))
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
    all_request_pairs = load_request_response_pairs(limit)
    filtered_pairs = apply_filters(all_request_pairs, socket.assigns.filters)

    # Limit to prevent memory issues
    stream_limit = get_stream_limit(socket.assigns.filters)
    limited_pairs = Enum.take(filtered_pairs, stream_limit)

    socket =
      socket
      |> assign(:last_request_id, get_last_request_id(all_request_pairs))
      |> stream(:request_pairs, limited_pairs, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_pairs))
      |> assign(:total_count, length(all_request_pairs))

    {:noreply, socket}
  end

  def handle_event("clear", _params, socket) do
    # Clear the display without deleting from database
    socket =
      socket
      |> stream(:request_pairs, [], reset: true, limit: get_stream_limit(socket.assigns.filters))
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
      socket = assign(socket, :filter_timer, timer)
      {:noreply, socket}
    else
      # Apply filters immediately for checkboxes and dropdowns
      apply_filters_immediately(socket, filters)
    end
  end

  def handle_event("clear_filters", _params, socket) do
    initial_filters = %{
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
      "row_limit" => "100"
    }

    # Reload all data without filters
    limit = get_row_limit(initial_filters)
    all_request_pairs = load_request_response_pairs(limit)

    socket =
      socket
      |> assign(:filters, initial_filters)
      |> assign(:filter_form, to_form(initial_filters))
      |> stream(:request_pairs, all_request_pairs, reset: true, limit: get_stream_limit(initial_filters))
      |> assign(:displayed_count, length(all_request_pairs))
      |> assign(:total_count, length(all_request_pairs))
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

    {:noreply, socket}
  end

  def handle_event("client_collapsed_row", %{"id" => row_id}, socket) do
    expanded_rows = socket.assigns.expanded_rows
    updated_rows = MapSet.delete(expanded_rows, row_id)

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
      # Get current settings
      case AliveProxy.Proxy.Settings.read() do
        {:ok, [settings | _]} ->
          current_hosts = settings.ignored_hosts || []

          # Check if host is already in the list
          if host in current_hosts do
            socket =
              socket
              |> put_flash(:info, "Host #{host} is already in the ignore list")
              |> push_event("notification", %{
                type: "info",
                message: "Host #{host} is already in the ignore list"
              })

            {:noreply, socket}
          else
            # Add the new host to the ignore list
            updated_hosts = [host | current_hosts]

            case AliveProxy.Proxy.Settings.update(settings, %{ignored_hosts: updated_hosts}) do
              {:ok, _updated_settings} ->
                # Refresh the cache to force reload
                AliveProxy.SettingsCache.refresh()

                socket =
                  socket
                  |> put_flash(:success, "✅ Added #{host} to ignore list")
                  |> push_event("notification", %{
                    type: "success",
                    message:
                      "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
                  })

                {:noreply, socket}

              {:error, _error} ->
                socket =
                  socket
                  |> put_flash(:error, "Failed to update ignore list")
                  |> push_event("notification", %{
                    type: "error",
                    message: "Failed to update ignore list. Please try again."
                  })

                {:noreply, socket}
            end
          end

        {:ok, []} ->
          # No settings exist, create with this host
          case AliveProxy.Proxy.Settings.create(%{ignored_hosts: [host]}) do
            {:ok, _settings} ->
              AliveProxy.SettingsCache.refresh()

              socket =
                socket
                |> put_flash(:success, "✅ Added #{host} to ignore list")
                |> push_event("notification", %{
                  type: "success",
                  message:
                    "Successfully added #{host} to ignore list. Future requests will be passed through without interception."
                })

              {:noreply, socket}

            {:error, _error} ->
              socket =
                socket
                |> put_flash(:error, "Failed to create settings")
                |> push_event("notification", %{
                  type: "error",
                  message: "Failed to create settings. Please try again."
                })

              {:noreply, socket}
          end

        {:error, _} ->
          socket =
            socket
            |> put_flash(:error, "Failed to load settings")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to load settings. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> put_flash(:error, "Could not extract host from URL")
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
      # Get current settings
      case AliveProxy.Proxy.Settings.read() do
        {:ok, [settings | _]} ->
          current_hosts = settings.ignored_hosts || []

          # Check if domain is already in the list
          if domain in current_hosts do
            socket =
              socket
              |> put_flash(:info, "Domain #{domain} is already in the ignore list")
              |> push_event("notification", %{
                type: "info",
                message: "Domain #{domain} is already in the ignore list"
              })

            {:noreply, socket}
          else
            # Add the new domain to the ignore list
            updated_hosts = [domain | current_hosts]

            case AliveProxy.Proxy.Settings.update(settings, %{ignored_hosts: updated_hosts}) do
              {:ok, _updated_settings} ->
                # Refresh the cache to force reload
                AliveProxy.SettingsCache.refresh()

                socket =
                  socket
                  |> put_flash(:success, "✅ Added domain #{domain} to ignore list")
                  |> push_event("notification", %{
                    type: "success",
                    message:
                      "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
                  })

                {:noreply, socket}

              {:error, _error} ->
                socket =
                  socket
                  |> put_flash(:error, "Failed to update ignore list")
                  |> push_event("notification", %{
                    type: "error",
                    message: "Failed to update ignore list. Please try again."
                  })

                {:noreply, socket}
            end
          end

        {:ok, []} ->
          # No settings exist, create with this domain
          case AliveProxy.Proxy.Settings.create(%{ignored_hosts: [domain]}) do
            {:ok, _settings} ->
              AliveProxy.SettingsCache.refresh()

              socket =
                socket
                |> put_flash(:success, "✅ Added domain #{domain} to ignore list")
                |> push_event("notification", %{
                  type: "success",
                  message:
                    "Successfully added #{domain} to ignore list. All subdomains will be passed through without interception."
                })

              {:noreply, socket}

            {:error, _error} ->
              socket =
                socket
                |> put_flash(:error, "Failed to create settings")
                |> push_event("notification", %{
                  type: "error",
                  message: "Failed to create settings. Please try again."
                })

              {:noreply, socket}
          end

        {:error, _} ->
          socket =
            socket
            |> put_flash(:error, "Failed to load settings")
            |> push_event("notification", %{
              type: "error",
              message: "Failed to load settings. Please try again."
            })

          {:noreply, socket}
      end
    else
      socket =
        socket
        |> put_flash(:error, "Could not extract domain from URL")
        |> push_event("notification", %{
          type: "error",
          message: "Could not extract domain from URL"
        })

      {:noreply, socket}
    end
  end

  def handle_event("download_body", %{"record-id" => record_id, "type" => type}, socket) do
    # Find the record directly from database since streams don't maintain full data
    record = find_record_by_id_and_type_from_db(record_id, type)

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
            socket = put_flash(socket, :error, "Failed to read body file from disk")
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
          socket = put_flash(socket, :error, "No body content to download")
          {:noreply, socket}
        end

      _ ->
        socket = put_flash(socket, :error, "Cannot download body content")
        {:noreply, socket}
    end
  end
  
  def handle_event("show_raw_body", %{"body-id" => body_id}, socket) do
    # Simply push event to restore raw content
    socket = push_event(socket, "update_body_display", %{
      "body_id" => body_id,
      "is_prettified" => false
    })
    {:noreply, socket}
  end
  
  def handle_event("collapse_nested_json", %{"body-id" => body_id}, socket) do
    # Push event to collapse back to prettified state
    socket = push_event(socket, "update_body_display", %{
      "body_id" => body_id,
      "is_collapsed" => true
    })
    {:noreply, socket}
  end
  
  def handle_event("expand_nested_json", %{"body-id" => body_id, "record-id" => record_id, "record-type" => record_type}, socket) do
    # Find the record to get the full content
    record = find_record_by_id_and_type_from_db(record_id, record_type)
    
    case record do
      nil ->
        {:noreply, socket}
      
      _ ->
        # Get the displayable content
        case AliveProxy.DataMasker.get_displayable_body_content(record) do
          {:ok, :text, content} ->
            # Try to prettify with nested expansion
            case prettify_json_with_nested(content, true) do
              {:ok, expanded} ->
                # Push event to update the display client-side
                socket = push_event(socket, "update_body_display", %{
                  "body_id" => body_id,
                  "content" => expanded,
                  "is_expanded" => true,
                  "is_prettified" => true
                })
                {:noreply, socket}
              
              :error ->
                # If expansion fails, show error
                socket = put_flash(socket, :error, "Failed to expand nested JSON")
                {:noreply, socket}
            end
          
          _ ->
            {:noreply, socket}
        end
    end
  end
  
  def handle_event("prettify_body", params, socket) do
    body_id = params["body-id"]
    record_id = params["record-id"]
    record_type = params["record-type"]
    has_nested_from_param = params["has-nested"] == "true"
    
    # Find the record to get the full content
    record = find_record_by_id_and_type_from_db(record_id, record_type)
    
    case record do
      nil ->
        {:noreply, socket}
      
      _ ->
        # Get the displayable content
        case AliveProxy.DataMasker.get_displayable_body_content(record) do
          {:ok, :text, content} ->
            # Try to prettify as JSON
            case prettify_json(content) do
              {:ok, prettified} ->
                # Check if the JSON actually has nested JSON
                actual_has_nested = case Jason.decode(content) do
                  {:ok, json} -> has_nested_json?(json)
                  _ -> false
                end
                
                # Push event to update the display client-side
                socket = push_event(socket, "update_body_display", %{
                  "body_id" => body_id,
                  "content" => prettified,
                  "is_prettified" => true,
                  "has_nested" => actual_has_nested
                })
                {:noreply, socket}
              
              :error ->
                # If prettification fails, show error
                socket = put_flash(socket, :error, "Failed to prettify - content may not be valid JSON")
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
    all_request_pairs = load_request_response_pairs(limit)
    filtered_pairs = apply_filters(all_request_pairs, filters)
    active_count = count_active_filters(filters)

    # Limit to prevent memory issues
    stream_limit = get_stream_limit(filters)
    limited_pairs = Enum.take(filtered_pairs, stream_limit)

    # Clear expanded rows when filters change to avoid confusion
    socket =
      socket
      |> assign(:filters, filters)
      |> assign(:filter_form, to_form(filters))
      |> assign(:expanded_rows, MapSet.new())
      |> stream(:request_pairs, limited_pairs, reset: true, limit: stream_limit)
      |> assign(:displayed_count, length(limited_pairs))
      |> assign(:total_count, length(all_request_pairs))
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
    old_filters["url"] != new_filters["url"] or
      old_filters["query_params"] != new_filters["query_params"] or
      old_filters["headers"] != new_filters["headers"] or
      old_filters["body"] != new_filters["body"] or
      old_filters["response_time_min"] != new_filters["response_time_min"] or
      old_filters["response_time_max"] != new_filters["response_time_max"] or
      old_filters["request_body_size"] != new_filters["request_body_size"] or
      old_filters["response_body_size"] != new_filters["response_body_size"]
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div phx-hook="Download" id="download-handler" style="display: none;"></div>
      <div phx-hook="Notification" id="notification-handler"></div>
      <div
        class="min-h-screen bg-gray-50 dark:bg-gray-900"
        phx-hook="FilterPersistence"
        id="monitor-container"
      >
        <div class="w-full px-4 py-2">
          <%!-- Header Section --%>
          <div class="mb-4">
            <h1 class="text-2xl font-bold text-gray-900 dark:text-white">
              Proxy Monitor
              <span
                :if={@paused}
                class="ml-2 text-sm font-normal text-amber-600 dark:text-amber-400"
              >
                (Paused)
              </span>
            </h1>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              <%= if @paused do %>
                <%= if MapSet.size(@expanded_rows) > 0 do %>
                  Updates auto-paused while viewing details - Collapse rows to resume
                <% else %>
                  Updates paused - Click Resume to continue monitoring
                <% end %>
              <% else %>
                Real-time monitoring of proxy requests and responses
              <% end %>
            </p>
          </div>

          <%!-- Statistics Section --%>
          <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg p-6 mb-6">
            <h2 class="text-lg font-semibold text-gray-900 dark:text-white mb-4">
              System Statistics
            </h2>
            
            <div class="grid grid-cols-2 md:grid-cols-3 lg:grid-cols-6 gap-4">
              <%!-- Displayed/Total Count --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Showing
                </div>
                <div class="text-2xl font-bold text-gray-900 dark:text-white">
                  {@displayed_count}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  of {@total_count} total
                </div>
              </div>
              
              <%!-- Dropped Messages --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Dropped
                </div>
                <div class={[
                  "text-2xl font-bold",
                  if(@dropped_messages > 0, do: "text-red-600 dark:text-red-400", else: "text-gray-900 dark:text-white")
                ]}>
                  {@dropped_messages}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  messages
                </div>
              </div>
              
              <%!-- Message Queue --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Queue
                </div>
                <div class={[
                  "text-2xl font-bold",
                  cond do
                    @message_queue_len > 1000 -> "text-red-600 dark:text-red-400"
                    @message_queue_len > 100 -> "text-amber-600 dark:text-amber-400"
                    true -> "text-gray-900 dark:text-white"
                  end
                ]}>
                  {@message_queue_len}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  pending
                </div>
              </div>
              
              <%!-- Message Rate --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Rate
                </div>
                <div class="text-2xl font-bold text-gray-900 dark:text-white">
                  {Float.round(@message_rate, 1)}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  msg/sec
                </div>
              </div>
              
              <%!-- Memory Usage --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Memory
                </div>
                <div class={[
                  "text-2xl font-bold",
                  if(String.contains?(@memory_usage, "MB") && parse_memory_mb(@memory_usage) > 50.0,
                     do: "text-amber-600 dark:text-amber-400",
                     else: "text-gray-900 dark:text-white")
                ]}>
                  {@memory_usage}
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  used
                </div>
              </div>
              
              <%!-- Circuit Breaker Status --%>
              <div class="bg-gray-50 dark:bg-gray-700 rounded-lg p-4">
                <div class="text-xs font-medium text-gray-500 dark:text-gray-400 uppercase tracking-wider mb-1">
                  Protection
                </div>
                <div class={[
                  "text-2xl font-bold",
                  if(@circuit_breaker_open, do: "text-red-600 dark:text-red-400", else: "text-green-600 dark:text-green-400")
                ]}>
                  <%= if @circuit_breaker_open do %>
                    Active
                  <% else %>
                    Normal
                  <% end %>
                </div>
                <div class="text-xs text-gray-600 dark:text-gray-400">
                  circuit
                </div>
              </div>
            </div>
            
            <%!-- Warnings/Alerts --%>
            <div :if={@dropped_messages > 0 || @message_queue_len > 100 || @circuit_breaker_open} class="mt-4">
              <div :if={@circuit_breaker_open} class="bg-red-50 dark:bg-red-900/20 border border-red-200 dark:border-red-800 rounded-lg p-3 mb-2">
                <div class="flex items-center">
                  <.icon name="hero-exclamation-triangle" class="w-5 h-5 text-red-600 dark:text-red-400 mr-2" />
                  <span class="text-sm text-red-800 dark:text-red-200">
                    Circuit breaker activated - system is under heavy load
                  </span>
                </div>
              </div>
              
              <div :if={@message_queue_len > 1000} class="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded-lg p-3 mb-2">
                <div class="flex items-center">
                  <.icon name="hero-exclamation-circle" class="w-5 h-5 text-amber-600 dark:text-amber-400 mr-2" />
                  <span class="text-sm text-amber-800 dark:text-amber-200">
                    High message queue - consider pausing to catch up
                  </span>
                </div>
              </div>
              
              <div :if={@dropped_messages > 0} class="bg-amber-50 dark:bg-amber-900/20 border border-amber-200 dark:border-amber-800 rounded-lg p-3">
                <div class="flex items-center">
                  <.icon name="hero-information-circle" class="w-5 h-5 text-amber-600 dark:text-amber-400 mr-2" />
                  <span class="text-sm text-amber-800 dark:text-amber-200">
                    {@dropped_messages} messages were dropped due to system overload
                  </span>
                </div>
              </div>
            </div>
          </div>


          <%!-- Filter Panel --%>
          <div class="mb-6 bg-white dark:bg-gray-800 shadow-sm rounded-lg p-4">
            <.form for={@filter_form} phx-change="update_filters" id="filter-form">
              <div class="grid grid-cols-1 md:grid-cols-3 lg:grid-cols-9 gap-4" id="filter-inputs">
                <%!-- Method Filter --%>
                <div class="row-span-2">
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-2 whitespace-nowrap">
                    Methods
                  </label>
                  <div class="space-y-2 max-h-[7.5rem] overflow-y-auto border border-gray-300 rounded-md p-2 bg-white dark:bg-gray-700 dark:border-gray-600">
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="GET"
                        checked={"GET" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">GET</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="POST"
                        checked={"POST" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">POST</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="PUT"
                        checked={"PUT" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">PUT</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="DELETE"
                        checked={"DELETE" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">DELETE</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="PATCH"
                        checked={"PATCH" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">PATCH</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="OPTIONS"
                        checked={"OPTIONS" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">OPTIONS</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="HEAD"
                        checked={"HEAD" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">HEAD</span>
                    </label>
                    <label class="flex items-center space-x-2 text-sm">
                      <input
                        type="checkbox"
                        name="filters[methods][]"
                        value="CONNECT"
                        checked={"CONNECT" in (@filters["methods"] || [])}
                        class="rounded text-blue-600 focus:ring-blue-500"
                      />
                      <span class="text-gray-700 dark:text-gray-300">CONNECT</span>
                    </label>
                  </div>
                </div>

                <%!-- URL Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    URL Contains
                  </label>
                  <input
                    type="text"
                    name="filters[url]"
                    id="url-filter"
                    value={@filters["url"] || ""}
                    placeholder="Search URL... (use | for OR: google|microsoft)"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Query Params Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Query Params
                  </label>
                  <input
                    type="text"
                    name="filters[query_params]"
                    id="query-params-filter"
                    value={@filters["query_params"] || ""}
                    placeholder="Search params... (use | for OR: user_id|api_key)"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Headers Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Headers
                  </label>
                  <input
                    type="text"
                    name="filters[headers]"
                    id="headers-filter"
                    value={@filters["headers"] || ""}
                    placeholder="Search headers... (use | for OR: json|xml|yaml)"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Body Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Body
                  </label>
                  <input
                    type="text"
                    name="filters[body]"
                    id="body-filter"
                    value={@filters["body"] || ""}
                    placeholder="Search body... (use | for OR: error|success)"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Status Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Status
                  </label>
                  <select
                    name="filters[status]"
                    id="status-filter"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  >
                    <option value="" selected={(@filters["status"] || "") == ""}>All</option>
                    <optgroup label="Status Ranges">
                      <option value="0" selected={@filters["status"] == "0"}>
                        Failed (No Response)
                      </option>
                      <option value="2xx" selected={@filters["status"] == "2xx"}>2xx Success</option>
                      <option value="3xx" selected={@filters["status"] == "3xx"}>3xx Redirect</option>
                      <option value="4xx" selected={@filters["status"] == "4xx"}>
                        4xx Client Error
                      </option>
                      <option value="5xx" selected={@filters["status"] == "5xx"}>
                        5xx Server Error
                      </option>
                    </optgroup>
                    <optgroup label="Common Codes">
                      <option value="0" selected={@filters["status"] == "0"}>
                        0 Connection Failed
                      </option>
                      <option value="200" selected={@filters["status"] == "200"}>200 OK</option>
                      <option value="404" selected={@filters["status"] == "404"}>
                        404 Not Found
                      </option>
                      <option value="500" selected={@filters["status"] == "500"}>
                        500 Server Error
                      </option>
                    </optgroup>
                  </select>
                </div>

                <%!-- Response Time Min --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Min Time (ms)
                  </label>
                  <input
                    type="number"
                    name="filters[response_time_min]"
                    id="min-time-filter"
                    value={@filters["response_time_min"] || ""}
                    placeholder="0"
                    min="0"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Response Time Max --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Max Time (ms)
                  </label>
                  <input
                    type="number"
                    name="filters[response_time_max]"
                    id="max-time-filter"
                    value={@filters["response_time_max"] || ""}
                    placeholder="∞"
                    min="0"
                    class="w-full px-3 py-2 border border-gray-300 rounded-md focus:outline-none focus:ring-2 focus:ring-blue-500 dark:bg-gray-700 dark:border-gray-600 dark:text-white"
                  />
                </div>

                <%!-- Request Body Size Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    ⬆️ Request Size
                  </label>
                  <input
                    type="text"
                    name="filters[request_body_size]"
                    id="request-body-size-filter"
                    value={@filters["request_body_size"] || ""}
                    placeholder=">100KB, <1MB, 500KB"
                    class={[
                      "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2",
                      if Map.get(@filter_errors, :request_body_size) do
                        "border-red-500 dark:border-red-500 focus:ring-red-500"
                      else
                        "border-gray-300 dark:border-gray-600 focus:ring-blue-500"
                      end,
                      "dark:bg-gray-700 dark:text-white"
                    ]}
                  />
                  <p
                    :if={Map.get(@filter_errors, :request_body_size)}
                    class="mt-1 text-xs text-red-600 dark:text-red-400"
                  >
                    {Map.get(@filter_errors, :request_body_size)}
                  </p>
                </div>

                <%!-- Response Body Size Filter --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    ⬇️ Response Size
                  </label>
                  <input
                    type="text"
                    name="filters[response_body_size]"
                    id="response-body-size-filter"
                    value={@filters["response_body_size"] || ""}
                    placeholder=">100KB, <1MB, 500KB"
                    class={[
                      "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2",
                      if Map.get(@filter_errors, :response_body_size) do
                        "border-red-500 dark:border-red-500 focus:ring-red-500"
                      else
                        "border-gray-300 dark:border-gray-600 focus:ring-blue-500"
                      end,
                      "dark:bg-gray-700 dark:text-white"
                    ]}
                  />
                  <p
                    :if={Map.get(@filter_errors, :response_body_size)}
                    class="mt-1 text-xs text-red-600 dark:text-red-400"
                  >
                    {Map.get(@filter_errors, :response_body_size)}
                  </p>
                </div>

                <%!-- Row Limit --%>
                <div>
                  <label class="block text-sm font-medium text-gray-700 dark:text-gray-300 mb-1 whitespace-nowrap">
                    Row Limit (1-100)
                  </label>
                  <input
                    type="number"
                    name="filters[row_limit]"
                    id="row-limit-filter"
                    value={@filters["row_limit"] || "100"}
                    placeholder="100"
                    min="1"
                    max="100"
                    title="Enter a value between 1 and 100"
                    class={[
                      "w-full px-3 py-2 border rounded-md focus:outline-none focus:ring-2",
                      if Map.get(@filter_errors, :row_limit) do
                        "border-red-500 dark:border-red-500 focus:ring-red-500"
                      else
                        "border-gray-300 dark:border-gray-600 focus:ring-blue-500"
                      end,
                      "dark:bg-gray-700 dark:text-white"
                    ]}
                  />
                  <p
                    :if={Map.get(@filter_errors, :row_limit)}
                    class="mt-1 text-xs text-red-600 dark:text-red-400"
                  >
                    {Map.get(@filter_errors, :row_limit)}
                  </p>
                </div>
              </div>

              <div class="mt-4 flex justify-between items-center">
                <div class="text-sm text-gray-600 dark:text-gray-400">
                  Showing {@displayed_count} of {@total_count} requests
                </div>
                <div class="flex items-center space-x-2">
                  <span
                    :if={@active_filter_count > 0}
                    class="px-2 py-1 text-xs bg-blue-600 text-white rounded-full whitespace-nowrap"
                  >
                    {@active_filter_count} active filters
                  </span>
                  <span
                    :if={@paused && @pending_updates > 0}
                    class="px-2 py-1 text-xs bg-amber-600 text-white rounded-full animate-pulse whitespace-nowrap"
                  >
                    {@pending_updates} pending
                  </span>
                  <.button
                    type="button"
                    phx-click="clear_filters"
                    class="bg-gray-600 hover:bg-gray-700 whitespace-nowrap"
                  >
                    Clear All Filters
                  </.button>
                  <.button
                    type="button"
                    phx-click="toggle_pause"
                    phx-disable-with="Processing..."
                    class={"whitespace-nowrap " <> if(@paused, do: "bg-amber-600 hover:bg-amber-700", else: "bg-gray-600 hover:bg-gray-700")}
                  >
                    <%= if @paused do %>
                      <.icon name="hero-play" class="w-4 h-4 mr-1" /> Resume
                    <% else %>
                      <.icon name="hero-pause" class="w-4 h-4 mr-1" /> Pause
                    <% end %>
                  </.button>
                  <.button
                    type="button"
                    phx-click="refresh"
                    class="bg-blue-600 hover:bg-blue-700 whitespace-nowrap"
                  >
                    <.icon name="hero-arrow-path" class="w-4 h-4 mr-1" /> Refresh
                  </.button>
                  <.button
                    type="button"
                    phx-click="clear"
                    phx-disable-with="Clearing..."
                    data-confirm="Are you sure? This will clear all request/response data from the current view."
                    class="bg-red-600 hover:bg-red-700 whitespace-nowrap"
                  >
                    <.icon name="hero-trash" class="w-4 h-4 mr-1" /> Clear
                  </.button>
                </div>
              </div>
            </.form>
          </div>

          <div class="bg-white dark:bg-gray-800 shadow-sm rounded-lg overflow-hidden">
            <div class="overflow-x-auto">
              <table class="w-full table-fixed divide-y divide-gray-200 dark:divide-gray-700">
                <thead class="bg-gray-50 dark:bg-gray-700">
                  <tr>
                    <th
                      scope="col"
                      class="w-48 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      Timestamp
                      <span class="text-gray-400 normal-case">
                        ({get_timezone_abbreviation(@timezone)})
                      </span>
                    </th>
                    <th
                      scope="col"
                      class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      Method
                    </th>
                    <th
                      scope="col"
                      class="min-w-0 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      URL
                    </th>
                    <th
                      scope="col"
                      class="w-20 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      Status
                    </th>
                    <th
                      scope="col"
                      class="w-24 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      Time
                    </th>
                    <th
                      scope="col"
                      class="w-52 px-6 py-3 text-left text-xs font-medium text-gray-500 dark:text-gray-300 uppercase tracking-wider"
                    >
                      Size
                    </th>
                  </tr>
                </thead>
                <tbody
                  id="request-pairs-stream"
                  phx-update="stream"
                  phx-hook="RowExpander"
                  class="bg-white dark:bg-gray-800 divide-y divide-gray-200 dark:divide-gray-700"
                >
                  <%= for {dom_id, pair} <- @streams.request_pairs do %>
                    <tr
                      id={dom_id}
                      data-row-id={pair.id}
                      class="group transition-colors duration-150 hover:bg-gray-50 dark:hover:bg-gray-700"
                    >
                      <td colspan="6" class="p-0">
                        <!-- Main row content using table layout for perfect alignment -->
                        <div class="main-row-content table table-fixed w-full cursor-pointer">
                          <div class="table-cell w-48 px-6 py-4 whitespace-nowrap text-sm text-gray-500 dark:text-gray-400 align-middle">
                            {format_timestamp(pair.request.requested_at, @timezone)}
                          </div>
                          <div class="table-cell w-24 px-6 py-4 whitespace-nowrap align-middle">
                            <.badge
                              color={method_color(pair.request.method)}
                              variant="solid"
                              class="text-xs"
                            >
                              {pair.request.method}
                            </.badge>
                          </div>
                          <div class="table-cell px-6 py-4 text-sm text-gray-900 dark:text-white font-mono align-middle">
                            <div class="truncate">
                              <span class="cursor-help" title={pair.request.url}>
                                {pair.request.url}
                              </span>
                            </div>
                          </div>
                          <div class="table-cell w-20 px-6 py-4 whitespace-nowrap align-middle">
                            <%= if pair.response do %>
                              <.badge
                                color={status_color(pair.response.status_code)}
                                variant="solid"
                                class="text-xs"
                              >
                                {format_status_code(pair.response.status_code)}
                              </.badge>
                            <% else %>
                              <span class="text-gray-400 text-sm">Pending...</span>
                            <% end %>
                          </div>
                          <div class="table-cell w-24 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white align-middle">
                            <%= if pair.response && pair.response.response_time_ms do %>
                              {pair.response.response_time_ms}ms
                            <% else %>
                              <span class="text-gray-400">-</span>
                            <% end %>
                          </div>
                          <div class="table-cell w-52 px-6 py-4 whitespace-nowrap text-sm text-gray-900 dark:text-white align-middle">
                            {body_sizes_display(pair)}
                          </div>
                        </div>
                        
    <!-- Expanded details (always in DOM, hidden by default) -->
                        <div
                          class="row-details px-6 py-4 border-t border-gray-200 dark:border-gray-700"
                          style="display: none;"
                        >
                          <!-- Collapse header -->
                          <div class="flex items-center mb-4">
                            <button
                              type="button"
                              class="collapse-btn flex items-center px-3 py-1.5 text-xs text-gray-500 hover:text-gray-700 dark:text-gray-400 dark:hover:text-gray-200 hover:bg-gray-100 dark:hover:bg-gray-600 rounded-md border border-gray-300 dark:border-gray-600 hover:border-gray-400 dark:hover:border-gray-500 transition-all duration-150 mr-3"
                              title="Collapse details"
                              aria-label="Collapse row details"
                            >
                              <.icon name="hero-chevron-up" class="w-3.5 h-3.5 mr-1" />
                              <span class="hidden sm:inline">Collapse</span>
                            </button>
                            <h3 class="text-sm font-medium text-gray-700 dark:text-gray-300">
                              Request & Response Details
                            </h3>
                          </div>
                          <!-- Existing details -->
                          <.row_details pair={pair} timezone={@timezone} />
                        </div>
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>

            <div :if={@displayed_count == 0} class="text-center py-12">
              <div class="text-gray-500 dark:text-gray-400">
                <h3 class="text-lg font-medium">No requests yet</h3>
                <p class="mt-1">Proxy requests and responses will appear here in real-time.</p>
              </div>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp method_color("CONNECT"), do: "purple"
  defp method_color("GET"), do: "green"
  defp method_color("POST"), do: "blue"
  defp method_color("PUT"), do: "yellow"
  defp method_color("PATCH"), do: "orange"
  defp method_color("DELETE"), do: "red"
  defp method_color("HEAD"), do: "indigo"
  defp method_color("OPTIONS"), do: "cyan"
  defp method_color(_), do: "gray"

  defp status_color(0), do: "red"
  defp status_color(code) when code in 200..299, do: "green"
  defp status_color(code) when code in 300..399, do: "yellow"
  defp status_color(code) when code in 400..499, do: "orange"
  defp status_color(code) when code >= 500, do: "red"
  defp status_color(_), do: "gray"

  defp format_status_code(0), do: "Failed"
  defp format_status_code(code), do: to_string(code)

  defp row_details(assigns) do
    ~H"""
    <div class="grid grid-cols-1 lg:grid-cols-2 gap-6">
      <!-- Request Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Request</h4>

        <div class="space-y-3">
          <div>
            <div class="flex items-center justify-between mb-1">
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">URL:</span>
              <div class="flex gap-2">
                <button
                  type="button"
                  phx-click="add_host_to_ignore"
                  phx-value-url={@pair.request.url}
                  class="inline-flex items-center px-3 py-1.5 text-xs font-medium text-white bg-indigo-600 hover:bg-indigo-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-indigo-500 rounded-md shadow-sm hover:shadow-md transform transition-all duration-150 hover:scale-105 active:scale-95 cursor-pointer"
                  title="Add exact host to ignore list"
                  data-confirm="Are you sure you want to add this exact host to the ignore list? Future requests will be passed through without interception."
                >
                  <.icon name="hero-eye-slash" class="w-3.5 h-3.5 mr-1.5" />
                  <span>Ignore Host</span>
                </button>
                <button
                  type="button"
                  phx-click="ignore_domain"
                  phx-value-url={@pair.request.url}
                  class="inline-flex items-center px-3 py-1.5 text-xs font-medium text-white bg-purple-600 hover:bg-purple-700 focus:outline-none focus:ring-2 focus:ring-offset-2 focus:ring-purple-500 rounded-md shadow-sm hover:shadow-md transform transition-all duration-150 hover:scale-105 active:scale-95 cursor-pointer"
                  title="Add entire domain to ignore list (includes all subdomains)"
                  data-confirm="Are you sure you want to add the entire domain to the ignore list? All subdomains will be passed through without interception."
                >
                  <.icon name="hero-globe-alt" class="w-3.5 h-3.5 mr-1.5" />
                  <span>Ignore Domain</span>
                </button>
              </div>
            </div>
            <p class="mt-1 text-sm text-gray-900 dark:text-white font-mono break-all">
              {@pair.request.url}
            </p>
          </div>

          <div>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Requested At:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
              {format_timestamp(@pair.request.requested_at, assigns.timezone)}
            </p>
          </div>

          <div :if={@pair.request.client_ip}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Client IP:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.request.client_ip}
            </p>
          </div>

          <div :if={@pair.request.headers && map_size(@pair.request.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- mask_headers(@pair.request.headers)} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class={[
                    "text-gray-600 dark:text-gray-400 break-all",
                    if(value == AliveProxy.DataMasker.mask_value(),
                      do: "font-mono text-red-600 dark:text-red-400"
                    )
                  ]}>
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>

          <div :if={@pair.request.query_params && map_size(@pair.request.query_params) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">
              Query Parameters:
            </span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- mask_query_params(@pair.request.query_params)} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class={[
                    "text-gray-600 dark:text-gray-400 break-all",
                    if(value == AliveProxy.DataMasker.mask_value(),
                      do: "font-mono text-red-600 dark:text-red-400"
                    )
                  ]}>
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>

          <div :if={DataMasker.record_has_body?(@pair.request)}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <.body_display_new record={@pair.request} />
          </div>
        </div>
      </div>
      
    <!-- Response Details -->
      <div class="space-y-4">
        <h4 class="font-semibold text-gray-900 dark:text-white border-b pb-2">Response</h4>

        <div :if={@pair.response} class="space-y-3">
          <div class="grid grid-cols-1 gap-4">
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Status:</span>
              <p class="mt-1">
                <.badge color={status_color(@pair.response.status_code)} variant="solid">
                  {format_status_code(@pair.response.status_code)}
                </.badge>
              </p>
            </div>
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Responded At:</span>
              <p class="mt-1 text-sm text-gray-600 dark:text-gray-400 font-mono">
                {format_timestamp(@pair.response.responded_at, assigns.timezone)}
              </p>
            </div>
            <div>
              <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Response Time:</span>
              <p class="mt-1 text-sm text-gray-900 dark:text-white">
                {format_response_time(@pair.response.response_time_ms)}
              </p>
            </div>
          </div>

          <div :if={@pair.response.retry_count > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Retries:</span>
            <p class="mt-1 text-sm text-gray-600 dark:text-gray-400">
              {@pair.response.retry_count}
            </p>
          </div>

          <div :if={@pair.response.headers && map_size(@pair.response.headers) > 0}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Headers:</span>
            <div class="mt-1 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-48 overflow-y-auto">
              <dl class="text-xs space-y-1">
                <div :for={{key, value} <- mask_headers(@pair.response.headers)} class="flex">
                  <dt class="font-medium text-gray-700 dark:text-gray-300 mr-2">
                    {key}:
                  </dt>
                  <dd class={[
                    "text-gray-600 dark:text-gray-400 break-all",
                    if(value == AliveProxy.DataMasker.mask_value(),
                      do: "font-mono text-red-600 dark:text-red-400"
                    )
                  ]}>
                    {value}
                  </dd>
                </div>
              </dl>
            </div>
          </div>

          <div :if={DataMasker.record_has_body?(@pair.response)}>
            <span class="text-sm font-medium text-gray-700 dark:text-gray-300">Body:</span>
            <.body_display_new record={@pair.response} />
          </div>
        </div>

        <div :if={!@pair.response} class="flex items-center justify-center py-8">
          <div class="text-center">
            <div class="animate-spin rounded-full h-8 w-8 border-b-2 border-gray-900 dark:border-white mx-auto mb-2">
            </div>
            <p class="text-sm text-gray-500 dark:text-gray-400">
              Waiting for response...
            </p>
          </div>
        </div>
      </div>
    </div>
    """
  end

  defp format_timestamp(timestamp, timezone) do
    # Convert UTC timestamp to the specified timezone
    case DateTime.shift_zone(timestamp, timezone) do
      {:ok, shifted} ->
        # Format as YYYY-MM-DD HH:MM:SS.mmm
        Calendar.strftime(shifted, "%Y-%m-%d %H:%M:%S") <>
          "." <> String.pad_leading(to_string(div(shifted.microsecond |> elem(0), 1000)), 3, "0")

      {:error, _} ->
        # Fallback to UTC if timezone conversion fails
        Calendar.strftime(timestamp, "%Y-%m-%d %H:%M:%S") <>
          "." <>
          String.pad_leading(to_string(div(timestamp.microsecond |> elem(0), 1000)), 3, "0")
    end
  end

  defp format_response_time(nil), do: ""
  defp format_response_time(ms), do: "#{ms}ms"

  defp get_timezone_abbreviation(timezone) do
    # Get current time in the timezone to determine abbreviation
    case DateTime.now(timezone) do
      {:ok, dt} ->
        # Try to get abbreviation from the zone_abbr field
        dt.zone_abbr || timezone

      {:error, _} ->
        timezone
    end
  end

  defp load_request_response_pairs(limit) do
    # Load recent requests with their responses, ordered by newest first
    # IMPORTANT: Apply sorting and limiting at the database level to avoid memory issues
    query =
      ProxyRequest
      |> Ash.Query.sort(requested_at: :desc)
      |> Ash.Query.limit(limit)
      |> Ash.Query.load(:response)

    case Ash.read(query, actor: :system, authorize?: false) do
      {:ok, requests} ->
        build_pairs(requests)

      {:error, reason} ->
        require Logger
        Logger.error("Failed to load initial requests: #{inspect(reason)}")
        []
    end
  end

  defp get_last_request_id([]), do: nil
  defp get_last_request_id([%{request: %{id: id}} | _]), do: id


  defp batch_stream_operations(socket, items, stream_name, opts \\ []) do
    # Process items in batches to avoid overwhelming the stream
    items
    |> Enum.chunk_every(@batch_size)
    |> Enum.reduce(socket, fn batch, acc_socket ->
      Enum.reduce(batch, acc_socket, fn item, inner_socket ->
        stream_insert(inner_socket, stream_name, item, opts)
      end)
    end)
  end

  defp build_pairs(requests) do
    Enum.map(requests, fn request ->
      # Response is already loaded from the initial query
      response =
        case request.response do
          %ProxyResponse{} = resp -> resp
          _ -> nil
        end

      %{
        id: request.id,
        request: request,
        response: response,
        timestamp: request.requested_at
      }
    end)
  end

  defp apply_filters(pairs, filters) do
    pairs
    |> filter_by_methods(filters["methods"])
    |> filter_by_status(filters["status"])
    |> filter_by_url(filters["url"])
    |> filter_by_query_params(filters["query_params"])
    |> filter_by_headers(filters["headers"])
    |> filter_by_body(filters["body"])
    |> filter_by_response_time(filters["response_time_min"], filters["response_time_max"])
    |> filter_by_request_body_size(filters["request_body_size"])
    |> filter_by_response_body_size(filters["response_body_size"])
  end

  defp filter_by_methods(pairs, nil), do: pairs
  defp filter_by_methods(pairs, []), do: pairs

  defp filter_by_methods(pairs, methods) when is_list(methods) do
    Enum.filter(pairs, fn pair ->
      pair.request.method in methods
    end)
  end

  defp filter_by_status(pairs, nil), do: pairs
  defp filter_by_status(pairs, ""), do: pairs

  defp filter_by_status(pairs, status_filter) do
    Enum.filter(pairs, fn pair ->
      case {status_filter, pair.response} do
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

  defp filter_by_url(pairs, nil), do: pairs
  defp filter_by_url(pairs, ""), do: pairs

  defp filter_by_url(pairs, url_filter) do
    search_terms = parse_or_terms(url_filter)

    Enum.filter(pairs, fn pair ->
      lowercase_url = String.downcase(pair.request.url)

      Enum.any?(search_terms, fn term ->
        String.contains?(lowercase_url, term)
      end)
    end)
  end

  defp filter_by_query_params(pairs, nil), do: pairs
  defp filter_by_query_params(pairs, ""), do: pairs

  defp filter_by_query_params(pairs, query_filter) do
    search_terms = parse_or_terms(query_filter)

    Enum.filter(pairs, fn pair ->
      search_structured_query_params(pair.request.query_params, search_terms)
    end)
  end

  defp search_structured_query_params(nil, _search_terms), do: false

  defp search_structured_query_params(query_params, search_terms) when is_map(query_params) do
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

  defp search_structured_query_params(_query_params, _search_terms), do: false

  defp filter_by_headers(pairs, nil), do: pairs
  defp filter_by_headers(pairs, ""), do: pairs

  defp filter_by_headers(pairs, header_search) do
    search_terms = parse_or_terms(header_search)

    Enum.filter(pairs, fn pair ->
      request_match = search_headers_map_with_terms(pair.request.headers, search_terms)

      response_match =
        case pair.response do
          nil -> false
          response -> search_headers_map_with_terms(response.headers, search_terms)
        end

      request_match or response_match
    end)
  end

  defp search_headers_map_with_terms(headers, search_terms) when is_map(headers) do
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

  defp search_headers_map_with_terms(nil, _search_terms), do: false
  defp search_headers_map_with_terms(_, _search_terms), do: false

  defp filter_by_body(pairs, nil), do: pairs
  defp filter_by_body(pairs, ""), do: pairs

  defp filter_by_body(pairs, body_search) do
    search_terms = parse_or_terms(body_search)

    Enum.filter(pairs, fn pair ->
      request_match = search_body_content_new(pair.request, search_terms)

      response_match =
        case pair.response do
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

  defp filter_by_response_time(pairs, min, max) do
    pairs
    |> filter_by_response_time_min(min)
    |> filter_by_response_time_max(max)
  end

  defp filter_by_response_time_min(pairs, nil), do: pairs
  defp filter_by_response_time_min(pairs, ""), do: pairs

  defp filter_by_response_time_min(pairs, min_str) do
    case Integer.parse(min_str) do
      {min, ""} ->
        Enum.filter(pairs, fn pair ->
          case pair.response do
            nil -> false
            %{response_time_ms: nil} -> false
            %{response_time_ms: time} -> time >= min
          end
        end)

      _ ->
        pairs
    end
  end

  defp filter_by_response_time_max(pairs, nil), do: pairs
  defp filter_by_response_time_max(pairs, ""), do: pairs

  defp filter_by_response_time_max(pairs, max_str) do
    case Integer.parse(max_str) do
      {max, ""} ->
        Enum.filter(pairs, fn pair ->
          case pair.response do
            nil -> false
            %{response_time_ms: nil} -> false
            %{response_time_ms: time} -> time <= max
          end
        end)

      _ ->
        pairs
    end
  end

  # Body size filtering functions

  defp filter_by_request_body_size(pairs, nil), do: pairs
  defp filter_by_request_body_size(pairs, ""), do: pairs

  defp filter_by_request_body_size(pairs, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(pairs, fn pair ->
          request_size = get_body_size(pair.request)
          apply_size_filter(request_size, operator, size_bytes, unit)
        end)

      :error ->
        pairs
    end
  end

  defp filter_by_response_body_size(pairs, nil), do: pairs
  defp filter_by_response_body_size(pairs, ""), do: pairs

  defp filter_by_response_body_size(pairs, size_filter) do
    case parse_size_filter(size_filter) do
      {:ok, operator, size_bytes, unit} ->
        Enum.filter(pairs, fn pair ->
          case pair.response do
            nil ->
              false

            response ->
              response_size = get_body_size(response)
              apply_size_filter(response_size, operator, size_bytes, unit)
          end
        end)

      :error ->
        pairs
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
        100

      "" ->
        100

      limit_str when is_binary(limit_str) ->
        case Integer.parse(limit_str) do
          {limit, ""} when limit > 0 and limit <= 100 -> limit
          _ -> 100
        end

      limit when is_integer(limit) and limit > 0 and limit <= 100 ->
        limit

      _ ->
        100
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
      {limit, ""} when limit > 0 and limit <= 100 ->
        {:ok, limit}
      {limit, ""} when limit > 100 ->
        {:error, "Row limit cannot exceed 100"}
      {_limit, ""} ->
        {:error, "Row limit must be at least 1"}
      _ ->
        {:error, "Row limit must be a valid number"}
    end
  end

  defp validate_row_limit(""), do: {:ok, 100}
  defp validate_row_limit(nil), do: {:ok, 100}

  # Masking functions for sensitive data
  defp mask_headers(headers) do
    AliveProxy.DataMasker.mask_headers(headers)
  end

  defp mask_query_params(query_params) do
    AliveProxy.DataMasker.mask_query_params(query_params)
  end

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
      "row_limit" => params["row_limit"] || "100"
    })
    |> clean_filter_params()
  end

  defp filters_to_url_params(filters) do
    filters
    |> Enum.filter(fn
      # Skip empty values except for methods array
      {"methods", methods} when is_list(methods) -> length(methods) > 0
      # Skip default row limit
      {"row_limit", "100"} -> false
      {_key, ""} -> false
      {_key, nil} -> false
      {_key, _value} -> true
    end)
    |> Enum.into(%{})
  end

  # Helper to get settings
  defp get_settings do
    case AliveProxy.Proxy.Settings.read(actor: :system, authorize?: false) do
      {:ok, [settings]} -> settings
      # Use first if multiple exist
      {:ok, [settings | _rest]} -> settings
      # Default if no settings exist
      {:ok, []} -> %{auto_pause_on_expand: false}
      # Default on error
      {:error, _} -> %{auto_pause_on_expand: false}
    end
  end

  # New components for handling different body storage types

  defp body_display_new(assigns) do
    # Determine if this is a request or response record based on the struct module
    record_type =
      case assigns.record.__struct__ do
        AliveProxy.Proxy.ProxyRequest -> "request"
        AliveProxy.Proxy.ProxyResponse -> "response"
        _ -> "unknown"
      end

    assigns = assign(assigns, :record_type, record_type)
    
    # Generate a unique ID for this body display
    body_id = "body-#{record_type}-#{assigns.record.id}"
    assigns = assign(assigns, :body_id, body_id)

    case AliveProxy.DataMasker.get_displayable_body_content(assigns.record) do
      {:ok, :text, content} ->
        assigns = assign(assigns, :content, content)
        assigns = assign(assigns, :content_type, :text)
        
        # Check if content might be JSON
        is_json = is_json_content?(assigns.record.content_type, content)
        assigns = assign(assigns, :is_json, is_json)
        
        # Check for nested JSON if this is JSON content
        has_nested = if is_json do
          case Jason.decode(content) do
            {:ok, json} -> has_nested_json?(json)
            _ -> false
          end
        else
          false
        end
        assigns = assign(assigns, :has_nested, has_nested)

        ~H"""
        <div class="text-body-display">
          <div
            :if={@record.is_truncated}
            class="mb-2 p-2 bg-yellow-100 dark:bg-yellow-900 border border-yellow-300 dark:border-yellow-700 rounded text-sm text-yellow-800 dark:text-yellow-200"
          >
            📄 Large content stored as file - Total size: {format_file_size(@record.body_size)}
            <span :if={@record.storage_type == :file} class="ml-2">
              <button
                class="underline hover:no-underline"
                phx-click="download_body"
                phx-value-record-id={@record.id}
                phx-value-type={@record_type}
              >
                Download full content
              </button>
            </span>
          </div>
          
          <div class="relative">
            <div :if={@is_json} class="absolute top-2 right-2 z-10 flex gap-1">
              <button
                type="button"
                phx-click="prettify_body"
                phx-value-body-id={@body_id}
                phx-value-record-id={@record.id}
                phx-value-record-type={@record_type}
                phx-value-has-nested={@has_nested}
                class="inline-flex items-center px-2 py-1 text-xs font-medium text-gray-700 bg-white hover:bg-gray-50 dark:bg-gray-700 dark:text-gray-300 dark:hover:bg-gray-600 border border-gray-300 dark:border-gray-600 rounded shadow-sm transition-colors duration-150"
                title="Prettify JSON"
              >
                <.icon name="hero-code-bracket" class="w-3 h-3 mr-1" />
                Prettify
              </button>
              
              <button
                id={"expand-button-#{@body_id}"}
                style="display: none;"
                type="button"
                phx-click="expand_nested_json"
                phx-value-body-id={@body_id}
                phx-value-record-id={@record.id}
                phx-value-record-type={@record_type}
                phx-value-has-nested={@has_nested}
                class="inline-flex items-center px-2 py-1 text-xs font-medium text-purple-700 bg-purple-50 hover:bg-purple-100 dark:bg-purple-900 dark:text-purple-300 dark:hover:bg-purple-800 border border-purple-300 dark:border-purple-600 rounded shadow-sm transition-colors duration-150"
                title="Prettify nested JSON strings"
              >
                <.icon name="hero-arrows-pointing-out" class="w-3 h-3 mr-1" />
                Prettify nested
              </button>
            </div>
            
            <pre 
              id={@body_id}
              class="text-xs text-gray-600 dark:text-gray-400 bg-gray-50 dark:bg-gray-800 rounded p-3 max-h-96 overflow-auto whitespace-pre-wrap break-all"
              phx-hook="BodyDisplay"
              data-original-content={@content}
            ><%= @content %></pre>
          </div>

          <div :if={@record.storage_type == :file} class="mt-2 text-xs text-gray-500 dark:text-gray-400">
            Stored as file: {format_file_size(@record.body_size)} | Type: {@record.content_type ||
              "unknown"}
          </div>
        </div>
        """

      {:ok, :binary, hex_preview} ->
        assigns = assign(assigns, :hex_preview, hex_preview)

        ~H"""
        <div class="binary-body-display">
          <div class="mb-2 p-2 bg-blue-100 dark:bg-blue-900 border border-blue-300 dark:border-blue-700 rounded text-sm text-blue-800 dark:text-blue-200">
            📁 Binary content ({format_file_size(@record.body_size)}) - {@record.content_type ||
              "unknown type"}
            <span :if={@record.storage_type == :file} class="ml-2">
              <button
                class="underline hover:no-underline"
                phx-click="download_body"
                phx-value-record-id={@record.id}
                phx-value-type={@record_type}
              >
                Download
              </button>
            </span>
          </div>

          <div class="text-xs text-gray-500 dark:text-gray-400 mb-2">Hex preview (first 256 bytes):</div>
          <pre class="text-xs font-mono text-gray-600 dark:text-gray-400 bg-gray-900 dark:bg-gray-950 text-green-400 rounded p-3 max-h-64 overflow-auto"><%= @hex_preview %></pre>
        </div>
        """

      {:ok, :empty, _} ->
        ~H"""
        <div class="text-xs text-gray-500 dark:text-gray-400 italic">
          No body content
        </div>
        """

      {:error, reason} ->
        assigns = assign(assigns, :error_reason, reason)

        ~H"""
        <div class="text-xs text-red-600 dark:text-red-400">
          <div class="font-semibold">Error loading body content</div>
          <div class="text-xs text-gray-500 dark:text-gray-400 mt-1">
            <%= cond do %>
              <% @error_reason == :display_error -> %>
                Internal display error. Check logs for details.
              <% @error_reason == :file_not_found -> %>
                Body file not found on disk.
              <% is_atom(@error_reason) -> %>
                Error: {Atom.to_string(@error_reason)}
              <% true -> %>
                Error: {inspect(@error_reason)}
            <% end %>
          </div>
          <div class="text-xs text-gray-400 mt-1">
            Record type: {Map.get(assigns.record, :storage_type, "unknown")}
          </div>
        </div>
        """
    end
  end

  defp format_file_size(bytes) when is_integer(bytes) do
    cond do
      bytes >= 1_073_741_824 -> "#{Float.round(bytes / 1_073_741_824, 2)} GB"
      bytes >= 1_048_576 -> "#{Float.round(bytes / 1_048_576, 2)} MB"
      bytes >= 1024 -> "#{Float.round(bytes / 1024, 2)} KB"
      true -> "#{bytes} bytes"
    end
  end

  defp format_file_size(_), do: "0 bytes"
  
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
      _ -> 0.0
    end
  end
  
  # Check if content is likely JSON based on content type or content structure
  defp is_json_content?(content_type, content) when is_binary(content) do
    # Check content type first
    is_json_type = content_type && String.contains?(String.downcase(content_type), "json")
    
    # If not JSON by content type, check if content looks like JSON
    if is_json_type do
      true
    else
      # Simple heuristic: check if it starts with { or [ after trimming
      trimmed = String.trim(content)
      String.starts_with?(trimmed, "{") || String.starts_with?(trimmed, "[")
    end
  end
  
  defp is_json_content?(_, _), do: false
  
  # Prettify JSON content
  defp prettify_json(content) when is_binary(content) do
    try do
      # Try to decode and re-encode with pretty printing
      case Jason.decode(content) do
        {:ok, json} ->
          case Jason.encode(json, pretty: true) do
            {:ok, prettified} -> 
              # Add syntax highlighting
              colorized = colorize_json(prettified, false)
              {:ok, colorized}
            {:error, _} -> :error
          end
        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end
  
  defp prettify_json(_), do: :error
  
  # Detect if a string contains nested JSON
  defp detect_nested_json(str) when is_binary(str) do
    trimmed = String.trim(str)
    if String.starts_with?(trimmed, ["{", "["]) do
      case Jason.decode(str) do
        {:ok, _} -> true
        {:error, _} -> false
      end
    else
      false
    end
  end
  
  defp detect_nested_json(_), do: false
  
  # Check if JSON contains any nested JSON strings
  defp has_nested_json?(json) when is_map(json) do
    Enum.any?(json, fn
      {_key, value} when is_binary(value) -> detect_nested_json(value)
      {_key, value} when is_map(value) -> has_nested_json?(value)
      {_key, value} when is_list(value) -> has_nested_json?(value)
      _ -> false
    end)
  end
  
  defp has_nested_json?(json) when is_list(json) do
    Enum.any?(json, fn
      value when is_binary(value) -> detect_nested_json(value)
      value when is_map(value) -> has_nested_json?(value)
      value when is_list(value) -> has_nested_json?(value)
      _ -> false
    end)
  end
  
  defp has_nested_json?(_), do: false
  
  # Prettify JSON with nested JSON expansion
  defp prettify_json_with_nested(content, expand_nested \\ false) when is_binary(content) do
    try do
      case Jason.decode(content) do
        {:ok, json} ->
          processed = if expand_nested do
            expand_nested_json(json)
          else
            prettify_nested_strings(json)
          end
          
          case Jason.encode(processed, pretty: true) do
            {:ok, prettified} ->
              colorized = colorize_json(prettified, expand_nested)
              {:ok, colorized}
            {:error, _} -> :error
          end
        {:error, _} ->
          :error
      end
    rescue
      _ -> :error
    end
  end
  
  defp prettify_json_with_nested(_, _), do: :error
  
  # Expand nested JSON strings into actual objects
  defp expand_nested_json(value) when is_binary(value) do
    if detect_nested_json(value) do
      case Jason.decode(value) do
        {:ok, nested} -> expand_nested_json(nested)
        {:error, _} -> value
      end
    else
      value
    end
  end
  
  defp expand_nested_json(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, expand_nested_json(v)} end)
  end
  
  defp expand_nested_json(value) when is_list(value) do
    Enum.map(value, &expand_nested_json/1)
  end
  
  defp expand_nested_json(value), do: value
  
  # Prettify nested JSON strings but keep them as strings
  defp prettify_nested_strings(value) when is_binary(value) do
    if detect_nested_json(value) do
      case Jason.decode(value) do
        {:ok, nested} ->
          prettified_nested = prettify_nested_strings(nested)
          case Jason.encode(prettified_nested, pretty: true) do
            {:ok, pretty_str} -> pretty_str
            {:error, _} -> value
          end
        {:error, _} -> value
      end
    else
      value
    end
  end
  
  defp prettify_nested_strings(value) when is_map(value) do
    Map.new(value, fn {k, v} -> {k, prettify_nested_strings(v)} end)
  end
  
  defp prettify_nested_strings(value) when is_list(value) do
    Enum.map(value, &prettify_nested_strings/1)
  end
  
  defp prettify_nested_strings(value), do: value
  
  # Add JSON syntax highlighting with HTML
  defp colorize_json(json_string, mark_nested \\ false) do
    json_string
    # Escape HTML first
    |> Phoenix.HTML.html_escape()
    |> Phoenix.HTML.safe_to_string()
    # Color brackets and braces first (dark gray)
    |> String.replace(~r/(\{|\}|\[|\])/, "<span class=\"json-bracket\">\\1</span>")
    # Color strings (using &quot; for escaped quotes, matching everything except unescaped quotes)
    |> String.replace(
      ~r/&quot;((?:[^&]|&(?!quot;))*)&quot;/,
      "<span class=\"json-string\">&quot;\\1&quot;</span>"
    )
    # Color property names (blue) - they are strings followed by colon
    |> String.replace(
      ~r/<span class="json-string">&quot;((?:[^&]|&(?!quot;))*)&quot;<\/span>(\s*):/, 
      "<span class=\"json-key\">&quot;\\1&quot;</span>\\2:"
    )
    # Color numbers (orange) - match numbers not in quotes
    |> String.replace(
      ~r/:\s*(-?\d+\.?\d*)(?=\s*[,\}\]])/,
      ": <span class=\"json-number\">\\1</span>"
    )
    # Color array numbers (including first element)
    |> String.replace(
      ~r/(\[\s*|\,\s*)(-?\d+\.?\d*)(?=\s*[,\]])/,
      "\\1<span class=\"json-number\">\\2</span>"
    )
    # Color standalone numbers in arrays
    |> String.replace(
      ~r/(\s+)(\d+\.?\d*)(?=\s*[,\]])/,
      "\\1<span class=\"json-number\">\\2</span>"
    )
    # Color booleans (purple)
    |> String.replace(
      ~r/:\s*(true|false)(?=\s*[,\}\]])/,
      ": <span class=\"json-boolean\">\\1</span>"
    )
    # Color array booleans
    |> String.replace(
      ~r/(\[\s*|\,\s*)(true|false)(?=\s*[,\]])/,
      "\\1<span class=\"json-boolean\">\\2</span>"
    )
    # Color null (gray)
    |> String.replace(
      ~r/:\s*(null)(?=\s*[,\}\]]?)/,
      ": <span class=\"json-null\">\\1</span>"
    )
    # Color array nulls
    |> String.replace(
      ~r/(\[\s*|\,\s*)(null)(?=\s*[,\]])/,
      "\\1<span class=\"json-null\">\\2</span>"
    )
  end

  # Display body sizes for both request and response with emojis
  defp body_sizes_display(pair) do
    request_display =
      if AliveProxy.DataMasker.record_has_body?(pair.request) do
        size = get_body_size(pair.request)
        truncated = if Map.get(pair.request, :is_truncated, false), do: "✂️", else: ""
        "⬆️ #{format_file_size(size)}#{truncated}"
      else
        nil
      end

    response_display =
      if pair.response && AliveProxy.DataMasker.record_has_body?(pair.response) do
        size = get_body_size(pair.response)
        truncated = if Map.get(pair.response, :is_truncated, false), do: "✂️", else: ""
        "⬇️ #{format_file_size(size)}#{truncated}"
      else
        nil
      end

    case {request_display, response_display} do
      {nil, nil} -> "-"
      {req, nil} -> req
      {nil, resp} -> resp
      {req, resp} -> "#{req} #{resp}"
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

  defp find_record_by_id_and_type_from_db(record_id, "request") do
    case Ash.get(ProxyRequest, record_id, actor: :system, authorize?: false) do
      {:ok, request} -> request
      _ -> nil
    end
  end

  defp find_record_by_id_and_type_from_db(record_id, "response") do
    case Ash.get(ProxyResponse, record_id, actor: :system, authorize?: false) do
      {:ok, response} -> response
      _ -> nil
    end
  end

  defp find_record_by_id_and_type_from_db(_record_id, _type), do: nil

  # Helper to find a request by ID for response updates

  # Check if a pair passes all current filters
  defp passes_all_filters(pair, filters) do
    [pair]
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
end
