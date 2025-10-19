defmodule ReactiveProxy.StreamBuffer do
  @moduledoc """
  Generic message buffering GenServer for high-frequency LiveView updates.

  Batches messages from multiple stream types to prevent LiveView process mailbox
  overflow under high load. Reduces message processing by 98%+ by converting
  1000 individual messages/sec into 10 batches/sec (with 100ms batching).

  ## Stream Types

  - `:http_exchanges` - HTTP requests and responses
  - `:websocket_messages` - WebSocket message events
  - `:certificate_errors` - SSL certificate errors
  - `:rule_executions` - Routing rule applications
  - `:passthrough_stats` - Statistics updates

  ## Configuration

  Configuration is loaded from application environment:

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

  ## Usage

  Producers (broadcasters) add messages:

      StreamBuffer.add_message(:http_exchanges, {:new_request, request}, %{tenant_id: id})

  Consumers (LiveViews) subscribe to batched messages:

      # In mount/3:
      StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self(),
        active_tab: :recorded,
        paused: false
      )

      # In handle_info/2:
      def handle_info({:stream_batch, stream_type, batch}, socket) do
        # Process batch.messages
        {:noreply, socket}
      end

      # In terminate/2:
      def terminate(_reason, socket) do
        StreamBuffer.unsubscribe(self())
        :ok
      end

  ## Tab-Aware Streaming

  Update active streams when user switches tabs:

      def handle_event("change_tab", %{"tab" => new_tab}, socket) do
        active_streams = streams_for_tab(new_tab)
        StreamBuffer.update_active_streams(self(), active_streams)
        {:noreply, assign(socket, active_tab: new_tab)}
      end

  ## Pause/Resume

  Pause streams to prevent accumulation when UI is hidden:

      StreamBuffer.update_pause_state(self(), :http_exchanges, true)
  """

  use GenServer
  require Logger

  @stream_types [
    :http_exchanges,
    :websocket_messages,
    :certificate_errors,
    :rule_executions,
    :passthrough_stats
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

  - `stream_type` - One of #{inspect(@stream_types)}
  - `message` - Any term to buffer (typically a tuple like `{:new_request, data}`)
  - `metadata` - Optional metadata map (default: `%{}`)

  ## Examples

      StreamBuffer.add_message(:http_exchanges, {:new_request, request})
      StreamBuffer.add_message(:http_exchanges, {:new_exchange, exchange}, %{tenant_id: "123"})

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

  - `stream_types` - List of stream types to subscribe to
  - `pid` - Process to receive batches (defaults to `self()`)
  - `opts` - Options:
    - `:active_tab` - Atom indicating which tab is active (for tab-aware filtering)
    - `:paused` - Boolean, if true subscriber starts in paused state

  ## Examples

      StreamBuffer.subscribe([:http_exchanges, :websocket_messages], self())
      StreamBuffer.subscribe([:http_exchanges], self(), active_tab: :recorded, paused: false)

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
      StreamBuffer.update_active_streams(self(), [:websocket_messages])

  """
  def update_active_streams(pid, stream_types) do
    GenServer.cast(__MODULE__, {:update_active_streams, pid, stream_types})
  end

  @doc """
  Updates the pause state for a specific stream and subscriber.

  When paused, messages for that stream are not sent to the subscriber,
  preventing buffer accumulation when UI is not visible.

  ## Examples

      # Pause http_exchanges stream
      StreamBuffer.update_pause_state(self(), :http_exchanges, true)

      # Resume http_exchanges stream
      StreamBuffer.update_pause_state(self(), :http_exchanges, false)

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
    global_enabled = Map.get(config, :enabled, true)
    stream_configs = Map.get(config, :streams, %{})

    # Initialize state for each stream type
    buffers =
      Enum.reduce(@stream_types, %{}, fn stream_type, acc ->
        stream_config = Map.get(stream_configs, stream_type, %{})

        buffer_state = %{
          messages: [],
          count: 0,
          dropped: 0,
          enabled: global_enabled && Map.get(stream_config, :enabled, true),
          batch_interval: Map.get(stream_config, :batch_interval, 100),
          max_buffer_size: Map.get(stream_config, :max_buffer_size, 500)
        }

        Map.put(acc, stream_type, buffer_state)
      end)

    # Schedule initial batch timers
    batch_timers =
      Enum.reduce(@stream_types, %{}, fn stream_type, acc ->
        buffer = Map.get(buffers, stream_type)

        timer_ref =
          if buffer.enabled do
            Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)
          else
            nil
          end

        Map.put(acc, stream_type, timer_ref)
      end)

    state = %{
      buffers: buffers,
      subscribers: %{},
      # pid => %{active_streams: MapSet, paused_streams: MapSet, monitor_ref: ref}
      batch_timers: batch_timers,
      config: config
    }

    # Log configuration summary
    enabled_streams =
      buffers
      |> Enum.filter(fn {_type, buffer} -> buffer.enabled end)
      |> Enum.map(fn {type, _buffer} -> type end)

    Logger.info(
      "[StreamBuffer] Started with #{length(enabled_streams)} enabled streams: #{inspect(enabled_streams)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_cast({:add_message, stream_type, message, _metadata}, state) do
    buffer = Map.get(state.buffers, stream_type)

    # Guard against unknown stream types
    if is_nil(buffer) do
      Logger.warning(
        "[StreamBuffer] Attempted to add message to unknown stream type: #{inspect(stream_type)}"
      )

      {:noreply, state}
    else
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
          emit_telemetry(:message_dropped, %{count: 1}, %{
            stream_type: stream_type,
            reason: :no_subscribers
          })

          {:noreply, state}

        # Buffer full
        buffer.count >= buffer.max_buffer_size ->
          new_buffer = %{buffer | dropped: buffer.dropped + 1}
          new_buffers = Map.put(state.buffers, stream_type, new_buffer)

          # Log warning every 100 dropped messages to avoid log spam
          if rem(new_buffer.dropped, 100) == 1 do
            Logger.warning(
              "[StreamBuffer] Buffer full for #{stream_type}: #{new_buffer.dropped} messages dropped, " <>
                "#{buffer.count} buffered, #{map_size(state.subscribers)} subscriber(s)"
            )
          end

          emit_telemetry(:message_dropped, %{count: 1}, %{
            stream_type: stream_type,
            reason: :buffer_full
          })

          {:noreply, %{state | buffers: new_buffers}}

        # Add message to buffer
        true ->
          new_buffer = %{
            buffer
            | messages: buffer.messages ++ [message],
              count: buffer.count + 1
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
        new_active = MapSet.new(stream_types)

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

        {:noreply, %{state | subscribers: new_subscribers}}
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
        # Return stats for all streams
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

      # Send batch if messages exist and subscribers are listening
      new_buffer =
        if buffer.count > 0 && length(active_subscribers) > 0 do
          # Create batch message
          batch = %{
            messages: buffer.messages,
            count: buffer.count,
            timestamp: DateTime.utc_now(),
            dropped: buffer.dropped,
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
            %{batch_size: buffer.count, subscribers: length(active_subscribers)},
            %{
              stream_type: stream_type
            }
          )

          # Log large batches or drops
          if buffer.count > 50 || buffer.dropped > 0 do
            Logger.debug(
              "[StreamBuffer] Batch sent for #{stream_type}: #{buffer.count} messages, " <>
                "#{buffer.dropped} dropped, #{length(active_subscribers)} subscriber(s)"
            )
          end

          # Clear buffer and reset dropped count
          %{buffer | messages: [], count: 0, dropped: 0}
        else
          # No messages or no subscribers - just clear if needed
          if buffer.count > 0 do
            # Clear stale messages even if no subscribers
            Logger.debug(
              "[StreamBuffer] Clearing #{buffer.count} stale messages for #{stream_type} (no subscribers)"
            )

            %{buffer | messages: [], count: 0}
          else
            buffer
          end
        end

      # Update state
      new_buffers = Map.put(state.buffers, stream_type, new_buffer)

      # Re-schedule next batch
      new_timer_ref =
        if buffer.enabled do
          Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)
        else
          nil
        end

      new_batch_timers = Map.put(state.batch_timers, stream_type, new_timer_ref)

      {:noreply, %{state | buffers: new_buffers, batch_timers: new_batch_timers}}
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

    %{
      buffer_size: buffer.count,
      dropped_count: buffer.dropped,
      subscriber_count: total_subscribers,
      active_subscriber_count: active_subscribers,
      paused_subscriber_count: paused_subscribers
    }
  end

  defp filter_streams_by_tab(stream_types, active_tab) do
    # Map tabs to their relevant stream types (using string keys to match LiveView)
    tab_streams = %{
      "recorded" => [:http_exchanges],
      "websocket" => [:websocket_messages],
      "certificates" => [:certificate_errors],
      "applied_rules" => [:rule_executions],
      "passthrough" => [:passthrough_stats]
    }

    relevant_streams = Map.get(tab_streams, active_tab, stream_types)

    stream_types
    |> MapSet.new()
    |> MapSet.intersection(MapSet.new(relevant_streams))
  end

  defp emit_telemetry(event, measurements, metadata) do
    :telemetry.execute(
      [:reactive_proxy, :stream_buffer, event],
      measurements,
      metadata
    )
  end
end
