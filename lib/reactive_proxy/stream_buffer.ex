defmodule ReactiveProxy.StreamBuffer do
  @moduledoc """
  Generic message buffering GenServer for high-frequency LiveView updates.

  Batches messages from multiple stream types to prevent LiveView process mailbox
  overflow under high load. Reduces message processing by 98%+ by converting
  1000 individual messages/sec into 10 batches/sec (with 100ms batching).

  ## Multi-Tenant Architecture

  StreamBuffer creates **dynamic per-tenant buffers** for complete tenant isolation.
  Instead of a single global `:http_exchanges` buffer, each tenant gets their own
  `:http_exchanges_tenant_<uuid>` buffer. This provides:

  - **O(1) filtering**: No need to filter messages per subscriber
  - **Complete isolation**: Tenant data never crosses boundaries
  - **Horizontal scaling**: Each tenant's buffer is independent

  ### How Tenant Isolation Works

  1. **Producers** specify tenant_id in metadata when adding messages:
     ```elixir
     StreamBuffer.add_message(
       String.to_atom("http_exchanges_tenant_\#{tenant_id}"),
       {:new_request, request},
       %{tenant_id: tenant_id}
     )
     ```

  2. **StreamBuffer** creates buffers dynamically on first message:
     - Buffer name: `:http_exchanges_tenant_88db662f-f514-439a-b1cc-11c0c67085bb`
     - Configuration inherited from base type (`:http_exchanges`)
     - Dedicated batch timer for each tenant buffer

  3. **Consumers** subscribe to tenant-specific streams:
     ```elixir
     tenant_streams = [
       String.to_atom("http_exchanges_tenant_\#{tenant_id}"),
       String.to_atom("websocket_messages_tenant_\#{tenant_id}")
     ]
     StreamBuffer.subscribe(tenant_streams, self(), active_tab: :recorded)
     ```

  ## Base Stream Types

  Configuration uses base stream types (without tenant suffix):

  - `:http_exchanges` - HTTP requests and responses
  - `:websocket_messages` - WebSocket message events
  - `:certificate_errors` - SSL certificate errors
  - `:rule_executions` - Routing rule applications
  - `:passthrough_stats` - Statistics updates
  - `:rate_limit_stats` - Rate limiting statistics and mode changes

  ## Configuration

  Configuration is loaded from application environment using base types:

      config :reactive_proxy,
        stream_buffer: %{
          enabled: true,
          streams: %{
            http_exchanges: %{
              enabled: true,
              batch_interval: 100,
              max_buffer_size: 500
            }
          }
        }

  All tenant-specific buffers (e.g., `:http_exchanges_tenant_123`) inherit
  configuration from their base type (`:http_exchanges`).

  ## Usage Example

  ### Producers (broadcasters)

      # Build tenant-specific stream type
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      stream_type = String.to_atom("http_exchanges_tenant_\#{tenant_id_str}")

      # Add message with tenant metadata
      StreamBuffer.add_message(
        stream_type,
        {:new_request, request},
        %{tenant_id: tenant_id_str}
      )

  ### Consumers (LiveViews)

      # In mount/3:
      def mount(_params, _session, socket) do
        if connected?(socket) do
          tenant_id = socket.assigns.current_tenant.id
          tenant_id_str = Ecto.UUID.cast!(tenant_id)

          # Build tenant-specific stream types
          tenant_streams = [
            String.to_atom("http_exchanges_tenant_\#{tenant_id_str}"),
            String.to_atom("websocket_messages_tenant_\#{tenant_id_str}")
          ]

          # Subscribe to tenant-specific streams
          StreamBuffer.subscribe(
            tenant_streams,
            self(),
            active_tab: socket.assigns.active_tab,
            paused: socket.assigns.paused
          )

          # Monitor StreamBuffer for crash recovery
          stream_buffer_ref = Process.monitor(ReactiveProxy.StreamBuffer)
          socket = assign(socket, :stream_buffer_ref, stream_buffer_ref)
        end

        {:ok, socket}
      end

      # In handle_info/2:
      def handle_info({:stream_batch, stream_type, batch}, socket) do
        # Extract base type from tenant-specific stream
        base_type = stream_type
          |> Atom.to_string()
          |> String.split("_tenant_")
          |> List.first()
          |> String.to_atom()

        # Process messages based on base type
        socket = process_messages(socket, base_type, batch.messages)
        {:noreply, socket}
      end

      # Handle StreamBuffer crashes
      def handle_info({:DOWN, _ref, :process, _pid, _reason}, socket) do
        # Resubscribe to all tenant streams
        tenant_id_str = Ecto.UUID.cast!(socket.assigns.current_tenant.id)
        tenant_streams = build_tenant_streams(tenant_id_str)

        StreamBuffer.subscribe(tenant_streams, self(),
          active_tab: socket.assigns.active_tab,
          paused: socket.assigns.paused
        )

        stream_buffer_ref = Process.monitor(ReactiveProxy.StreamBuffer)
        {:noreply, assign(socket, :stream_buffer_ref, stream_buffer_ref)}
      end

      # In terminate/2:
      def terminate(_reason, socket) do
        if connected?(socket) do
          StreamBuffer.unsubscribe(self())
        end
        :ok
      end

  ## Tab-Aware Streaming

  Update active streams when user switches tabs:

      def handle_event("change_tab", %{"tab" => new_tab}, socket) do
        # Build tenant-specific streams for the new tab
        active_streams = streams_for_tab(new_tab, socket)
        StreamBuffer.update_active_streams(self(), active_streams)
        {:noreply, assign(socket, active_tab: new_tab)}
      end

  ## Pause/Resume

  Pause streams to prevent accumulation when UI is hidden:

      tenant_stream = String.to_atom("http_exchanges_tenant_\#{tenant_id}")
      StreamBuffer.update_pause_state(self(), tenant_stream, true)
  """

  use GenServer
  require Logger

  @stream_types [
    :http_exchanges,
    :websocket_messages,
    :certificate_errors,
    :rule_executions,
    :passthrough_stats,
    :rate_limit_stats
  ]

  # Client API

  @doc """
  Starts the StreamBuffer GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Adds a message to the specified stream buffer.

  Messages are buffered and sent in batches at configured intervals.
  Messages may be dropped if:
  - Stream is disabled in configuration
  - No active subscribers exist for the stream
  - Buffer is full (max_buffer_size exceeded)

  ## Parameters

  - `stream_type` - Tenant-specific stream atom like `:http_exchanges_tenant_<uuid>`
  - `message` - Any term to buffer (typically a tuple like `{:new_request, data}`)
  - `metadata` - Map with `:tenant_id` key for dynamic buffer creation

  ## Examples

      # Tenant-specific stream (recommended)
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      stream_type = String.to_atom("http_exchanges_tenant_\#{tenant_id_str}")
      StreamBuffer.add_message(stream_type, {:new_request, request}, %{tenant_id: tenant_id_str})

      # Base types also work for backward compatibility
      StreamBuffer.add_message(:http_exchanges, {:new_request, request})

  """
  def add_message(stream_type, message, metadata \\ %{}) do
    GenServer.cast(__MODULE__, {:add_message, stream_type, message, metadata})
  end

  @doc """
  Subscribes a process to receive batched messages for specified stream types.

  The subscriber will receive messages in the format:
  `{:stream_batch, stream_type, batch}`

  Where `batch` is a map with:
  - `:messages` - List of buffered messages
  - `:count` - Number of messages in batch
  - `:timestamp` - DateTime when batch was created
  - `:dropped` - Number of messages dropped since last batch
  - `:metadata` - Map with stream_type and other context

  ## Parameters

  - `stream_types` - List of tenant-specific stream atoms (e.g., `[:http_exchanges_tenant_<uuid>]`)
  - `pid` - Process to receive batches (defaults to `self()`)
  - `opts` - Options:
    - `:active_tab` - String indicating which tab is active (for tab-aware filtering)
    - `:paused` - Boolean, if true subscriber starts in paused state

  ## Examples

      # Subscribe to tenant-specific streams
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      tenant_streams = [
        String.to_atom("http_exchanges_tenant_\#{tenant_id_str}"),
        String.to_atom("websocket_messages_tenant_\#{tenant_id_str}")
      ]
      StreamBuffer.subscribe(tenant_streams, self(), active_tab: "recorded", paused: false)

  """
  def subscribe(stream_types, pid \\ self(), opts \\ []) do
    GenServer.call(__MODULE__, {:subscribe, stream_types, pid, opts})
  end

  @doc """
  Updates which streams are currently active for a subscriber.

  Used when switching between tabs to only receive messages for visible content.
  Paused streams not in the new list are cleared.

  ## Examples

      # User switched to websocket tab
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      websocket_stream = String.to_atom("websocket_messages_tenant_\#{tenant_id_str}")
      StreamBuffer.update_active_streams(self(), [websocket_stream])

  """
  def update_active_streams(pid, stream_types) do
    GenServer.cast(__MODULE__, {:update_active_streams, pid, stream_types})
  end

  @doc """
  Updates the pause state for a specific stream and subscriber.

  When paused, messages for that stream are not sent to the subscriber,
  preventing buffer accumulation when UI is not visible.

  ## Examples

      # Pause tenant-specific http_exchanges stream
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      stream = String.to_atom("http_exchanges_tenant_\#{tenant_id_str}")
      StreamBuffer.update_pause_state(self(), stream, true)

      # Resume the stream
      StreamBuffer.update_pause_state(self(), stream, false)

  """
  def update_pause_state(pid, stream_type, paused) do
    GenServer.cast(__MODULE__, {:update_pause_state, pid, stream_type, paused})
  end

  @doc """
  Unsubscribes a process from all streams.

  This should be called in the subscriber's terminate/2 callback to clean up.
  Idempotent - safe to call multiple times.

  ## Examples

      def terminate(_reason, _socket) do
        StreamBuffer.unsubscribe(self())
        :ok
      end

  """
  def unsubscribe(pid \\ self()) do
    GenServer.cast(__MODULE__, {:unsubscribe, pid})
  end

  @doc """
  Returns statistics for one or all streams.

  ## Parameters

  - `stream_type` - Atom stream type or `:all` for all streams

  ## Returns

  For a specific stream:

      %{
        buffer_size: 42,
        dropped_count: 5,
        subscriber_count: 3,
        active_subscriber_count: 2,
        paused_subscriber_count: 1
      }

  For `:all`:

      %{
        http_exchanges: %{buffer_size: 42, ...},
        websocket_messages: %{buffer_size: 0, ...},
        ...
      }

  ## Examples

      StreamBuffer.get_stats(:http_exchanges)
      StreamBuffer.get_stats(:all)

  """
  def get_stats(stream_type) do
    GenServer.call(__MODULE__, {:get_stats, stream_type})
  end

  # Server Callbacks

  @impl true
  def init(_opts) do
    # Load configuration
    config = Application.get_env(:reactive_proxy, :stream_buffer, %{})

    # Start with empty buffers - they will be created dynamically per tenant
    # e.g., :http_exchanges_tenant_123, :websocket_messages_tenant_456
    state = %{
      buffers: %{},
      subscribers: %{},
      # pid => %{active_streams: MapSet, paused_streams: MapSet, monitor_ref: ref}
      config: config
    }

    Logger.info("[StreamBuffer] Started with dynamic per-tenant buffer support")

    {:ok, state}
  end

  @impl true
  def handle_cast({:add_message, stream_type, message, metadata}, state) do
    # Get or create buffer for this stream type (tenant-specific)
    # stream_type should be like :http_exchanges_tenant_123
    {buffer, state} = ensure_buffer_exists(state, stream_type, metadata)

    if buffer do
      cond do
        # Stream disabled
        !buffer.enabled ->
          emit_telemetry(:message_dropped, %{count: 1}, %{
            stream_type: stream_type,
            reason: :stream_disabled
          })

          {:noreply, state}

        # No active subscribers
        !has_active_subscribers?(state, stream_type) ->
          # Log periodically to track no-subscriber drops
          # Use the stream's dropped count if buffer exists, otherwise use a counter
          drop_count = if buffer, do: buffer.dropped + 1, else: 1

          if rem(drop_count, 100) == 1 do
            subscriber_info =
              if map_size(state.subscribers) > 0 do
                Enum.map(state.subscribers, fn {pid, config} ->
                  has_stream = MapSet.member?(config.active_streams, stream_type)
                  is_paused = MapSet.member?(config.paused_streams, stream_type)
                  active_list = MapSet.to_list(config.active_streams) |> Enum.take(3)

                  "#{inspect(pid)}[has_stream=#{has_stream}, paused=#{is_paused}, active=#{inspect(active_list)}]"
                end)
                |> Enum.join(", ")
              else
                "none"
              end

            Logger.info(
              "[StreamBuffer] No active subscribers for #{stream_type}, dropped #{drop_count} messages. " <>
                "Subscribers: #{subscriber_info}"
            )
          end

          emit_telemetry(:message_dropped, %{count: 1}, %{
            stream_type: stream_type,
            reason: :no_subscribers
          })

          {:noreply, state}

        # Buffer full - drop OLDEST message, keep NEW one (circular buffer pattern)
        buffer.count >= buffer.max_buffer_size ->
          # Remove oldest message from queue (O(1))
          {{:value, _oldest}, queue_without_oldest} = :queue.out(buffer.messages)

          # Add new message with timestamp to end of queue (O(1))
          now = System.monotonic_time(:second)
          new_queue = :queue.in({message, now}, queue_without_oldest)

          new_buffer = %{
            buffer
            | messages: new_queue,
              count: :queue.len(new_queue),
              dropped: buffer.dropped + 1
          }

          new_buffers = Map.put(state.buffers, stream_type, new_buffer)

          # Log warning every 100 dropped messages to avoid log spam
          if rem(new_buffer.dropped, 100) == 1 do
            # Get detailed subscriber info to debug active_streams mismatch
            subscriber_info =
              Enum.map(state.subscribers, fn {pid, config} ->
                has_stream = MapSet.member?(config.active_streams, stream_type)
                is_paused = MapSet.member?(config.paused_streams, stream_type)
                active_list = MapSet.to_list(config.active_streams) |> Enum.take(3)

                "#{inspect(pid)}[has_stream=#{has_stream}, paused=#{is_paused}, active=#{inspect(active_list)}]"
              end)
              |> Enum.join(", ")

            Logger.warning(
              "[StreamBuffer] Buffer full for #{stream_type}: #{new_buffer.dropped} OLD messages dropped (keeping fresh), " <>
                "#{buffer.count} buffered, #{map_size(state.subscribers)} subscriber(s) - #{subscriber_info}"
            )
          end

          emit_telemetry(:message_dropped, %{count: 1}, %{
            stream_type: stream_type,
            reason: :buffer_full
          })

          {:noreply, %{state | buffers: new_buffers}}

        # Add message to buffer with timestamp
        true ->
          now = System.monotonic_time(:second)
          new_queue = :queue.in({message, now}, buffer.messages)

          new_buffer = %{
            buffer
            | messages: new_queue,
              count: :queue.len(new_queue)
          }

          new_buffers = Map.put(state.buffers, stream_type, new_buffer)

          emit_telemetry(:message_added, %{count: 1}, %{stream_type: stream_type})

          {:noreply, %{state | buffers: new_buffers}}
      end
    end
  end

  @impl true
  def handle_cast({:update_active_streams, pid, stream_types}, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        # Unknown subscriber - ignore gracefully
        {:noreply, state}

      subscriber_config ->
        old_active = subscriber_config.active_streams
        new_active = MapSet.new(stream_types)

        # Find streams that were removed from active list
        removed_streams = MapSet.difference(old_active, new_active)

        # Clear buffers for removed streams to prevent memory leak
        new_buffers =
          if MapSet.size(removed_streams) > 0 do
            Enum.reduce(removed_streams, state.buffers, fn stream_type, buffers ->
              case Map.get(buffers, stream_type) do
                nil ->
                  buffers

                buffer when buffer.count > 0 ->
                  Logger.info(
                    "[StreamBuffer] Clearing #{buffer.count} stale messages from #{stream_type} " <>
                      "(#{buffer.dropped} dropped) - stream removed from active_streams for #{inspect(pid)}"
                  )

                  Map.put(buffers, stream_type, %{
                    buffer
                    | messages: :queue.new(),
                      count: 0,
                      dropped: 0
                  })

                _buffer ->
                  buffers
              end
            end)
          else
            state.buffers
          end

        # Clear paused streams not in new active list
        new_paused =
          subscriber_config.paused_streams
          |> MapSet.intersection(new_active)

        new_config = %{
          subscriber_config
          | active_streams: new_active,
            paused_streams: new_paused
        }

        new_subscribers = Map.put(state.subscribers, pid, new_config)

        {:noreply, %{state | subscribers: new_subscribers, buffers: new_buffers}}
    end
  end

  @impl true
  def handle_cast({:update_pause_state, pid, stream_type, paused}, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        # Unknown subscriber - ignore gracefully
        {:noreply, state}

      subscriber_config ->
        new_paused =
          if paused do
            MapSet.put(subscriber_config.paused_streams, stream_type)
          else
            MapSet.delete(subscriber_config.paused_streams, stream_type)
          end

        new_config = %{subscriber_config | paused_streams: new_paused}
        new_subscribers = Map.put(state.subscribers, pid, new_config)

        {:noreply, %{state | subscribers: new_subscribers}}
    end
  end

  @impl true
  def handle_cast({:unsubscribe, pid}, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        # Already unsubscribed - idempotent
        {:noreply, state}

      subscriber_config ->
        # Demonitor process
        if subscriber_config.monitor_ref do
          Process.demonitor(subscriber_config.monitor_ref, [:flush])
        end

        new_subscribers = Map.delete(state.subscribers, pid)

        emit_telemetry(:subscriber_removed, %{count: 1}, %{pid: pid})

        {:noreply, %{state | subscribers: new_subscribers}}
    end
  end

  @impl true
  def handle_call({:subscribe, stream_types, pid, opts}, _from, state) do
    # Monitor the subscriber process for automatic cleanup
    monitor_ref = Process.monitor(pid)

    # Parse options
    active_tab = Keyword.get(opts, :active_tab)
    paused = Keyword.get(opts, :paused, false)

    # Determine active streams based on options
    active_streams =
      if active_tab do
        # Filter stream_types based on active_tab
        filter_streams_by_tab(stream_types, active_tab)
      else
        MapSet.new(stream_types)
      end

    # Initialize paused streams
    paused_streams =
      if paused do
        MapSet.new(stream_types)
      else
        MapSet.new()
      end

    subscriber_config = %{
      active_streams: active_streams,
      paused_streams: paused_streams,
      monitor_ref: monitor_ref
    }

    new_subscribers = Map.put(state.subscribers, pid, subscriber_config)

    # Emit telemetry for each stream type
    Enum.each(stream_types, fn stream_type ->
      emit_telemetry(:subscriber_added, %{count: 1}, %{stream_type: stream_type, pid: pid})
    end)

    Logger.debug(
      "[StreamBuffer] Subscriber #{inspect(pid)} added for streams: #{inspect(Enum.to_list(active_streams))}, " <>
        "paused: #{paused}, total subscribers: #{map_size(new_subscribers)}"
    )

    {:reply, :ok, %{state | subscribers: new_subscribers}}
  end

  @impl true
  def handle_call({:get_stats, stream_type}, _from, state) do
    stats =
      if stream_type == :all do
        # Return stats for all known stream types (even if they don't have buffers yet)
        Enum.reduce(@stream_types, %{}, fn type, acc ->
          Map.put(acc, type, calculate_stream_stats(state, type))
        end)
      else
        # Return stats for specific stream
        calculate_stream_stats(state, stream_type)
      end

    {:reply, stats, state}
  end

  @impl true
  def handle_info({:process_batch, stream_type}, state) do
    buffer = Map.get(state.buffers, stream_type)

    # Guard against unknown stream types or disabled streams
    if is_nil(buffer) || !buffer.enabled do
      Logger.warning(
        "[StreamBuffer] Batch timer fired for unknown or disabled stream: #{inspect(stream_type)}"
      )

      {:noreply, state}
    else
      # Get active subscribers for this stream type
      active_subscribers = get_active_subscribers_for_stream(state, stream_type)

      # Debug logging for troubleshooting
      if buffer.count > 0 do
        Logger.debug(
          "[StreamBuffer] process_batch fired: stream=#{stream_type}, " <>
            "messages=#{buffer.count}, active_subs=#{length(active_subscribers)}, " <>
            "total_subs=#{map_size(state.subscribers)}"
        )

        if length(active_subscribers) == 0 && map_size(state.subscribers) > 0 do
          # We have subscribers but none are active for this stream - debug this
          subscriber_info =
            state.subscribers
            |> Enum.map(fn {pid, config} ->
              has_stream = MapSet.member?(config.active_streams, stream_type)
              is_paused = MapSet.member?(config.paused_streams, stream_type)

              active_list =
                config.active_streams |> MapSet.to_list() |> Enum.take(3) |> Enum.map(&inspect/1)

              paused_list =
                config.paused_streams |> MapSet.to_list() |> Enum.take(3) |> Enum.map(&inspect/1)

              "#{inspect(pid)}[has_stream=#{has_stream}, paused=#{is_paused}, active=#{inspect(active_list)}, paused_streams=#{inspect(paused_list)}]"
            end)
            |> Enum.join(", ")

          Logger.info(
            "[StreamBuffer] No active subscribers for #{stream_type} but #{map_size(state.subscribers)} total. " <>
              "Buffer: #{buffer.count} messages. Subscribers: #{subscriber_info}"
          )
        end
      end

      # Slow consumer detection
      utilization = buffer.count / buffer.max_buffer_size

      if utilization >= 0.8 && length(active_subscribers) > 0 do
        Logger.warning(
          "[StreamBuffer] Slow consumer detected for #{stream_type}: " <>
            "buffer #{buffer.count}/#{buffer.max_buffer_size} (#{trunc(utilization * 100)}% full), " <>
            "#{length(active_subscribers)} subscriber(s)"
        )

        emit_telemetry(
          :slow_consumer_detected,
          %{
            utilization: utilization,
            buffer_size: buffer.count,
            max_size: buffer.max_buffer_size
          },
          %{stream_type: stream_type}
        )
      end

      # Send batch if messages exist and subscribers are listening
      new_buffer =
        if buffer.count > 0 && length(active_subscribers) > 0 do
          # Expire old messages (time-based eviction)
          now = System.monotonic_time(:second)
          max_age = buffer.max_message_age

          # Convert queue to list and filter expired messages
          fresh_messages =
            buffer.messages
            |> :queue.to_list()
            |> Enum.filter(fn {_msg, ts} -> now - ts < max_age end)

          expired_count = buffer.count - length(fresh_messages)

          if expired_count > 0 do
            Logger.info(
              "[StreamBuffer] Expired #{expired_count} stale messages from #{stream_type} " <>
                "(older than #{max_age} seconds)"
            )

            emit_telemetry(:messages_expired, %{count: expired_count}, %{
              stream_type: stream_type
            })
          end

          # Extract just the messages (without timestamps) for the batch
          batch_messages = Enum.map(fresh_messages, fn {msg, _ts} -> msg end)

          # Create batch message
          batch = %{
            messages: batch_messages,
            count: length(batch_messages),
            timestamp: DateTime.utc_now(),
            dropped: buffer.dropped,
            expired: expired_count,
            metadata: %{
              stream_type: stream_type,
              batch_interval: buffer.batch_interval
            }
          }

          # Send to all active subscribers with error handling
          Enum.each(active_subscribers, fn pid ->
            try do
              send(pid, {:stream_batch, stream_type, batch})
            rescue
              error ->
                Logger.error(
                  "[StreamBuffer] Failed to send batch to #{inspect(pid)}: #{inspect(error)}"
                )
            end
          end)

          # Emit telemetry
          emit_telemetry(
            :batch_sent,
            %{batch_size: length(batch_messages), subscribers: length(active_subscribers)},
            %{
              stream_type: stream_type
            }
          )

          # Log large batches or drops
          if length(batch_messages) > 50 || buffer.dropped > 0 || expired_count > 0 do
            Logger.debug(
              "[StreamBuffer] Batch sent for #{stream_type}: #{length(batch_messages)} messages, " <>
                "#{buffer.dropped} dropped, #{expired_count} expired, #{length(active_subscribers)} subscriber(s)"
            )
          end

          # Clear buffer and reset dropped count
          %{buffer | messages: :queue.new(), count: 0, dropped: 0}
        else
          # No messages or no subscribers - just clear if needed
          if buffer.count > 0 do
            # Clear stale messages even if no subscribers, and reset dropped count
            Logger.debug(
              "[StreamBuffer] Clearing #{buffer.count} stale messages for #{stream_type} (no subscribers), " <>
                "#{buffer.dropped} messages were dropped before clearing"
            )

            %{buffer | messages: :queue.new(), count: 0, dropped: 0}
          else
            buffer
          end
        end

      # Update state
      new_buffers = Map.put(state.buffers, stream_type, new_buffer)

      # Re-schedule next batch (Phoenix pattern: reschedule immediately, no timer ref storage)
      if buffer.enabled do
        Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)

        if buffer.count > 0 do
          Logger.debug(
            "[StreamBuffer] Rescheduled batch timer for #{stream_type} (interval: #{buffer.batch_interval}ms)"
          )
        end
      end

      {:noreply, %{state | buffers: new_buffers}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    # Subscriber process died - clean up automatically
    case Map.get(state.subscribers, pid) do
      nil ->
        # Already cleaned up or unknown subscriber
        {:noreply, state}

      subscriber_config ->
        new_subscribers = Map.delete(state.subscribers, pid)

        Logger.debug(
          "[StreamBuffer] Subscriber #{inspect(pid)} disconnected (reason: #{inspect(reason)}), " <>
            "was subscribed to: #{inspect(Enum.to_list(subscriber_config.active_streams))}, " <>
            "remaining subscribers: #{map_size(new_subscribers)}"
        )

        {:noreply, %{state | subscribers: new_subscribers}}
    end
  end

  # Private Helpers

  defp has_active_subscribers?(state, stream_type) do
    Enum.any?(state.subscribers, fn {_pid, config} ->
      MapSet.member?(config.active_streams, stream_type) &&
        !MapSet.member?(config.paused_streams, stream_type)
    end)
  end

  defp get_active_subscribers_for_stream(state, stream_type) do
    state.subscribers
    |> Enum.filter(fn {_pid, config} ->
      MapSet.member?(config.active_streams, stream_type) &&
        !MapSet.member?(config.paused_streams, stream_type)
    end)
    |> Enum.map(fn {pid, _config} -> pid end)
  end

  defp calculate_stream_stats(state, stream_type) do
    buffer = Map.get(state.buffers, stream_type)

    # Count subscribers for this stream
    total_subscribers =
      Enum.count(state.subscribers, fn {_pid, config} ->
        MapSet.member?(config.active_streams, stream_type)
      end)

    active_subscribers =
      Enum.count(state.subscribers, fn {_pid, config} ->
        MapSet.member?(config.active_streams, stream_type) &&
          !MapSet.member?(config.paused_streams, stream_type)
      end)

    paused_subscribers = total_subscribers - active_subscribers

    # Handle case where buffer doesn't exist yet (stream not initialized)
    {buffer_size, dropped_count} =
      if buffer do
        {buffer.count, buffer.dropped}
      else
        {0, 0}
      end

    %{
      buffer_size: buffer_size,
      dropped_count: dropped_count,
      subscriber_count: total_subscribers,
      active_subscriber_count: active_subscribers,
      paused_subscriber_count: paused_subscribers
    }
  end

  defp filter_streams_by_tab(stream_types, active_tab) do
    # Map tabs to their relevant BASE stream types (using string keys to match LiveView)
    tab_base_streams = %{
      "recorded" => ["http_exchanges"],
      "websocket" => ["websocket_messages"],
      "websocket_messages" => ["websocket_messages"],
      "ssl_errors" => ["certificate_errors"],
      "applied_rules" => ["rule_executions"],
      "passthrough" => ["passthrough_stats"]
    }

    relevant_base_streams = Map.get(tab_base_streams, active_tab, [])

    if relevant_base_streams == [] && active_tab do
      Logger.warning(
        "[StreamBuffer] Unknown tab '#{active_tab}' in filter_streams_by_tab, not filtering streams"
      )
    end

    # Filter stream_types by checking if their base type matches
    stream_types
    |> Enum.filter(fn stream_type ->
      base_type =
        stream_type
        |> Atom.to_string()
        |> String.split("_tenant_")
        |> List.first()

      base_type in relevant_base_streams
    end)
    |> MapSet.new()
  end

  # Ensure buffer exists for stream type, creating it dynamically if needed
  defp ensure_buffer_exists(state, stream_type, metadata) do
    case Map.get(state.buffers, stream_type) do
      nil ->
        # Buffer doesn't exist - create it dynamically
        base_type = get_base_stream_type(stream_type)

        if base_type in @stream_types do
          {buffer, updated_state} = create_buffer(state, stream_type, base_type, metadata)
          {buffer, updated_state}
        else
          # Unknown base stream type
          Logger.warning(
            "[StreamBuffer] Unknown base stream type for #{inspect(stream_type)}, ignoring"
          )

          {nil, state}
        end

      buffer ->
        # Buffer exists
        {buffer, state}
    end
  end

  # Extract base stream type from tenant-specific stream type
  # :http_exchanges_tenant_123 -> :http_exchanges
  # :websocket_messages_tenant_456 -> :websocket_messages
  defp get_base_stream_type(stream_type) do
    stream_type
    |> Atom.to_string()
    |> String.split("_tenant_")
    |> List.first()
    |> String.to_atom()
  end

  # Create a new buffer for a stream type with configuration
  defp create_buffer(state, stream_type, base_type, metadata) do
    global_enabled = Map.get(state.config, :enabled, true)
    stream_configs = Map.get(state.config, :streams, %{})
    stream_config = Map.get(stream_configs, base_type, %{})

    buffer_state = %{
      messages: :queue.new(),
      count: 0,
      dropped: 0,
      enabled: global_enabled && Map.get(stream_config, :enabled, true),
      batch_interval: Map.get(stream_config, :batch_interval, 100),
      max_buffer_size: Map.get(stream_config, :max_buffer_size, 500),
      max_message_age: Map.get(stream_config, :max_message_age, 5)
    }

    # Add buffer to state
    new_buffers = Map.put(state.buffers, stream_type, buffer_state)

    # Schedule batch timer if enabled (Phoenix pattern: no timer ref storage)
    if buffer_state.enabled do
      Process.send_after(self(), {:process_batch, stream_type}, buffer_state.batch_interval)
    end

    updated_state = %{state | buffers: new_buffers}

    tenant_id = Map.get(metadata, :tenant_id, "unknown")

    Logger.debug(
      "[StreamBuffer] Created buffer for #{base_type} tenant #{tenant_id} " <>
        "(stream: #{stream_type}, interval: #{buffer_state.batch_interval}ms)"
    )

    {buffer_state, updated_state}
  end

  defp emit_telemetry(event, measurements, metadata) do
    :telemetry.execute(
      [:reactive_proxy, :stream_buffer, event],
      measurements,
      metadata
    )
  end
end
