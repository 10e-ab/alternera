defmodule AlterneraProxy.StreamBuffer do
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
     StreamBuffer.subscribe(tenant_streams, self(), active_tab: :http)
     ```

  ## Base Stream Types

  Configuration uses base stream types (without tenant suffix):

  - `:http_exchanges` - HTTP requests and responses
  - `:websocket_messages` - WebSocket message events
  - `:certificate_errors` - SSL certificate errors
  - `:pipeline_executions` - Pipeline applications
  - `:test_executions` - Test (mock/spy) executions
  - `:passthrough_stats` - Statistics updates
  - `:rate_limit_stats` - Rate limiting statistics and mode changes

  ## Configuration

  Configuration is loaded from application environment using base types:

      config :alternera_proxy,
        stream_buffer: %{
          enabled: true,
          streams: %{
            http_exchanges: %{
              enabled: true,
              batch_interval: 100,
              max_buffer_size: 100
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
          stream_buffer_ref = Process.monitor(AlterneraProxy.StreamBuffer)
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

        stream_buffer_ref = Process.monitor(AlterneraProxy.StreamBuffer)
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

  alias AlterneraProxy.StreamTypes

  @stream_types [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :certificate_errors,
    :pipeline_executions,
    :test_executions,
    :passthrough_stats,
    :rate_limit_stats,
    :metrics_snapshots,
    :pool_stats,
    :inbound_connections,
    :outbound_connections
  ]

  # Default server name
  @default_server __MODULE__

  # Process dictionary key for test isolation
  @pdict_server_key :stream_buffer_server

  # Idle buffer cleanup configuration
  # Buffers without subscribers for this duration will be removed
  @idle_buffer_timeout_ms :timer.minutes(5)
  # How often to check for idle buffers
  @idle_cleanup_interval_ms :timer.minutes(1)

  # Maximum number of pending cast messages allowed in the StreamBuffer mailbox.
  # If the mailbox exceeds this, add_message drops the message instead of casting,
  # preventing unbounded mailbox growth that blocks GenServer.call callers.
  @max_mailbox_size 2000

  # Which stream types somebody is watching right now, as `{server, stream_type}`
  # rows. `add_message/3` reads it before doing anything else: the recording
  # path calls `add_message/3` twice per proxied exchange, and with nobody on
  # the monitor every one of those calls used to cost a `Process.info/2`
  # against this singleton plus a cast the server then threw away. Sampled
  # under HTTP/2 load, 7% of the node's busy processes were connection
  # handlers sitting in that mailbox check, for a page nobody had open.
  #
  # Keyed by server pid so a test's own instance gates only itself. Written
  # only by the server, whenever its subscriber map changes.
  @watch_table :stream_buffer_watched_streams

  # Batches another node's `ClusterRelay` sends this node's singleton.
  @remote_topic "stream_buffer:remote_batches"

  # Batches the relay may have queued before it is given no more. It is
  # suspended while the link to a peer is congested, and everything it would
  # send by then is stale: this bounds its mailbox without bounding this process.
  @max_relay_queue 200

  # Client API

  @doc """
  Create the watched-streams table. Called once from `Application.start/2`
  (the `H1Connection.init_tls_gate/0` pattern) so it is owned by the
  long-lived application starter and outlives any StreamBuffer restart or
  test instance.
  """
  def init_watch_table do
    if :ets.whereis(@watch_table) == :undefined do
      :ets.new(@watch_table, [:named_table, :set, :public, {:read_concurrency, true}])
    end

    :ok
  end

  @doc """
  How this process reaches its StreamBuffer: the registered name of the
  application-wide singleton, or — inside a test that called
  `start_test_instance/2` — the pid of that test's own instance. Every call
  site hands the result straight to `GenServer`, which takes a pid as happily
  as a name.
  """
  def server_name do
    Process.get(@pdict_server_key, @default_server)
  end

  @doc """
  Start an isolated StreamBuffer instance for a test process.
  Sets up process dictionary so all calls from this process use the isolated instance.

  ## Example

      setup do
        {:ok, _pid} = StreamBuffer.start_test_instance(self())
        :ok
      end

  """
  def start_test_instance(test_pid, opts \\ []) when is_pid(test_pid) do
    # Deliberately started WITHOUT a registered name: the pid is the identity.
    # Instances used to register `:"stream_buffer_test_#{phash2({pid, now})}"`,
    # which minted an atom per test and, across a suite of thousands, collided
    # often enough to fail a setup outright with `{:error, {:already_started,
    # _}}` when the winner of the hash was still alive.
    #
    # Default to a fast batch interval (10ms) for tests unless specified.
    test_opts = Keyword.put_new(opts, :test_batch_interval, 10)

    with {:ok, pid} <- GenServer.start_link(__MODULE__, test_opts) do
      Process.put(@pdict_server_key, pid)
      {:ok, pid}
    end
  end

  @doc """
  Starts the StreamBuffer GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, Keyword.put(opts, :cluster_inbound, true), name: __MODULE__)
  end

  @doc "The PubSub topic a node's singleton takes other nodes' batches from."
  def remote_topic, do: @remote_topic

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
    # GenServer.whereis/1, not Process.whereis/1: a test instance resolves to a
    # pid rather than a registered name (see server_name/0).
    pid = GenServer.whereis(server_name())

    # TOCTOU: pid may exit between whereis and cast, or mailbox may grow between
    # the length check and the cast. Both are benign — cast to a dead pid is a
    # no-op, and slightly exceeding the mailbox limit is harmless (it's a soft cap).
    if pid && watched?(pid, stream_type) && mailbox_below_limit?(pid) do
      GenServer.cast(pid, {:add_message, stream_type, message, metadata})
    end

    :ok
  end

  @doc """
  Whether anyone is watching `stream_type` on the current StreamBuffer: a
  subscriber has it active and has not paused it. A producer whose message is
  expensive to build can ask before building it.

  One ETS read. Fails OPEN when the table is missing, which only happens
  outside a started application: the server still drops a message nobody
  subscribes to, so the cost of a wrong `true` is the old path, never a lost
  message.
  """
  @spec watched?(atom()) :: boolean()
  def watched?(stream_type) do
    case GenServer.whereis(server_name()) do
      nil -> false
      pid -> watched?(pid, stream_type)
    end
  end

  defp watched?(pid, stream_type) do
    :ets.member(@watch_table, {pid, stream_type})
  rescue
    ArgumentError ->
      warn_missing_watch_table("add_message/3 gate")
      true
  end

  # The fail-open above and in `publish_watched/1` is deliberate, but silent it
  # would hide an init-order regression: the gate degrades to the old
  # cast-and-drop path with no signal at all. Logged ONCE per process, because
  # `watched?/2` is on the per-exchange recording path and a missing table
  # would otherwise emit a line per message.
  defp warn_missing_watch_table(context) do
    unless Process.get(:stream_buffer_watch_table_warned) do
      Process.put(:stream_buffer_watch_table_warned, true)

      Logger.warning(
        "[StreamBuffer] #{@watch_table} is missing (#{context}) — falling back to the " <>
          "unfiltered path. Expected only outside a started application; in a running " <>
          "node it means init_watch_table/0 did not run."
      )
    end

    :ok
  end

  # The live tail should only carry live traffic. Rows that land long after
  # capture (a recording-buffer backlog draining after a burst — see
  # docs/WS_RECORDER_DROP_RETHINK.md) are recorded and visible in history
  # views, but they are not news.
  @live_max_age_seconds 5

  @doc """
  True when `captured_at` is recent enough for the LIVE tail.

  Producers call this before `add_message/3` to skip UI broadcasts for
  rows that land in the DB long after their capture time (e.g. a recording
  buffer draining a post-burst backlog for minutes). The buffer's own
  `max_message_age` cannot catch these — it measures from broadcast
  enqueue, which happens at INSERT time, not capture time.

  A missing/non-DateTime timestamp broadcasts (safe default).
  """
  def fresh?(captured_at, max_age_seconds \\ @live_max_age_seconds)

  def fresh?(%DateTime{} = captured_at, max_age_seconds) do
    DateTime.diff(DateTime.utc_now(), captured_at, :second) <= max_age_seconds
  end

  def fresh?(_captured_at, _max_age_seconds), do: true

  defp mailbox_below_limit?(pid, limit \\ @max_mailbox_size) do
    case Process.info(pid, :message_queue_len) do
      {:message_queue_len, len} -> len < limit
      nil -> false
    end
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
    - `:relay` - Boolean, marks the `ClusterRelay`: it does not count as a local
      watcher, it hears `{:local_watched, streams}` whenever those change, and
      it gets no remote batches back

  ## Examples

      # Subscribe to tenant-specific streams
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      tenant_streams = [
        String.to_atom("http_exchanges_tenant_\#{tenant_id_str}"),
        String.to_atom("websocket_messages_tenant_\#{tenant_id_str}")
      ]
      StreamBuffer.subscribe(tenant_streams, self(), active_tab: "http", paused: false)

  """
  def subscribe(stream_types, pid \\ self(), opts \\ []) do
    GenServer.call(server_name(), {:subscribe, stream_types, pid, opts})
  end

  @doc """
  Updates which streams are currently active for a subscriber.

  Used when switching between tabs to only receive messages for visible content.

  Pause state is left untouched: a subscriber that paused a stream stays paused
  across tab switches until it explicitly resumes via `update_pause_state/3`.

  ## Examples

      # User switched to websocket tab
      tenant_id_str = Ecto.UUID.cast!(tenant_id)
      websocket_stream = String.to_atom("websocket_messages_tenant_\#{tenant_id_str}")
      StreamBuffer.update_active_streams(self(), [websocket_stream])

  """
  # A CALL, not a cast, and the same reason applies to `update_pause_state/3`:
  # `add_message/3` skips the server entirely for a stream no `@watch_table` row
  # covers, and only the server writes that table. While a cast sat unprocessed
  # the caller had already switched tabs, so producers read the OLD watch set
  # and dropped messages for the newly-active stream — silently, without even
  # the `handle_no_subscribers/3` telemetry the server-side drop emits.
  # Returning only after `publish_watched/1` has run makes the subscriber
  # visible before the caller proceeds, the same guarantee `subscribe/3` gives.
  #
  # Blocking is bounded: `add_message/3` refuses to cast past
  # @max_mailbox_size, so this queues behind at most that many buffer appends.
  # `unsubscribe/1` stays a cast — its stale row reads `true`, which costs a
  # message the server then drops, never a lost one, and it runs in
  # `terminate/2` where blocking a dying process would be worse.
  def update_active_streams(pid, stream_types) do
    GenServer.call(server_name(), {:update_active_streams, pid, stream_types})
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
  # A call for the reason given on `update_active_streams/2`: resuming widens
  # the watch set, and a producer reading the pre-resume table drops the
  # message outright.
  def update_pause_state(pid, stream_type, paused) do
    GenServer.call(server_name(), {:update_pause_state, pid, stream_type, paused})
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
    GenServer.cast(server_name(), {:unsubscribe, pid})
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
    GenServer.call(server_name(), {:get_stats, stream_type})
  end

  @doc """
  Returns a list of tenant IDs that have active (non-paused) subscribers
  for the given base stream type (e.g., :pool_stats, :metrics_snapshots).

  This is useful for determining which tenants should receive broadcasts.
  """
  def get_tenants_with_active_subscribers(base_stream_type) do
    GenServer.call(server_name(), {:get_tenants_with_active_subscribers, base_stream_type})
  end

  # Server Callbacks

  @impl true
  def init(opts) do
    # Load configuration
    config = Application.get_env(:alternera_proxy, :stream_buffer, %{})

    # For tests, allow overriding batch_interval via opts
    # This speeds up tests that wait for batch delivery
    test_batch_interval = Keyword.get(opts, :test_batch_interval)

    config =
      if test_batch_interval do
        # Override batch_interval for all streams in test mode
        Map.put(config, :test_batch_interval, test_batch_interval)
      else
        config
      end

    # Start with empty buffers - they will be created dynamically per tenant
    # e.g., :http_exchanges_tenant_123, :websocket_messages_tenant_456
    state = %{
      buffers: %{},
      subscribers: %{},
      # pid => %{active_streams: MapSet, paused_streams: MapSet, monitor_ref: ref}
      config: config,
      # What this server has published to @watch_table (see publish_watched/1).
      watched: MapSet.new(),
      # The ClusterRelay, and the local watchers it was last told about.
      relay_pid: nil,
      local_watched: nil,
      relay_skipped: 0
    }

    purge_dead_servers_watch_rows()

    if Keyword.get(opts, :cluster_inbound, false) do
      Phoenix.PubSub.subscribe(AlterneraProxy.PubSub, @remote_topic)
    end

    # Schedule periodic cleanup of idle buffers
    Process.send_after(self(), :cleanup_idle_buffers, @idle_cleanup_interval_ms)

    Logger.info("[StreamBuffer] Started with dynamic per-tenant buffer support")

    {:ok, state}
  end

  @impl true
  def handle_cast({:add_message, stream_type, message, metadata}, state) do
    {buffer, state} = ensure_buffer_exists(state, stream_type, metadata)

    if buffer do
      process_add_message(state, stream_type, message, buffer)
    else
      {:noreply, state}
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

        {:noreply, publish_watched(%{state | subscribers: new_subscribers})}
    end
  end

  defp process_add_message(state, stream_type, _message, %{enabled: false}) do
    emit_telemetry(:message_dropped, %{count: 1}, %{
      stream_type: stream_type,
      reason: :stream_disabled
    })

    {:noreply, state}
  end

  defp process_add_message(state, stream_type, message, buffer) do
    cond do
      !has_active_subscribers?(state, stream_type) ->
        handle_no_subscribers(state, stream_type, buffer)

      buffer.count >= buffer.max_buffer_size ->
        handle_buffer_full(state, stream_type, message, buffer)

      true ->
        handle_add_to_buffer(state, stream_type, message, buffer)
    end
  end

  defp handle_no_subscribers(state, stream_type, buffer) do
    drop_count = if buffer, do: buffer.dropped + 1, else: 1
    maybe_log_no_subscribers(state, stream_type, drop_count)

    emit_telemetry(:message_dropped, %{count: 1}, %{
      stream_type: stream_type,
      reason: :no_subscribers
    })

    # Update buffer's dropped count so we don't log every message
    new_state =
      if buffer do
        new_buffer = %{buffer | dropped: drop_count}
        %{state | buffers: Map.put(state.buffers, stream_type, new_buffer)}
      else
        state
      end

    {:noreply, new_state}
  end

  defp maybe_log_no_subscribers(state, stream_type, drop_count) do
    if rem(drop_count, 100) == 1 do
      subscriber_info = build_subscriber_info(state.subscribers, stream_type)

      Logger.debug(
        "[StreamBuffer] No active subscribers for #{stream_type}, dropped #{drop_count} messages. Subscribers: #{subscriber_info}"
      )
    end
  end

  # Minimum interval between inline flushes (ms) to prevent WebSocket overload
  @min_flush_interval_ms 100

  defp handle_buffer_full(state, stream_type, message, buffer) do
    # Buffer is full - decide whether to flush or drop based on rate limiting
    active_subscribers = get_active_subscribers_for_stream(state, stream_type)
    now_ms = System.monotonic_time(:millisecond)

    new_buffer =
      if active_subscribers != [] do
        # Check if enough time has passed since last flush (rate limiting)
        time_since_flush = now_ms - (buffer[:last_flush_at] || 0)

        if time_since_flush >= @min_flush_interval_ms do
          # Enough time passed - flush to subscribers
          flushed_buffer = send_batch_to_subscribers(buffer, stream_type, active_subscribers)

          # Add the new message to the now-empty buffer
          now = System.monotonic_time(:second)
          new_queue = :queue.in({message, now}, flushed_buffer.messages)

          # Track flush time and ensure timer is scheduled
          buffer_with_message = %{
            flushed_buffer
            | messages: new_queue,
              count: 1,
              last_flush_at: now_ms
          }

          ensure_timer_scheduled(buffer_with_message, stream_type)
        else
          # Too soon since last flush - drop oldest message (rate limited)
          drop_oldest_and_add(buffer, message, stream_type, state)
        end
      else
        # No subscribers - just drop oldest and add new
        drop_oldest_and_add(buffer, message, stream_type, state)
      end

    new_buffers = Map.put(state.buffers, stream_type, new_buffer)
    {:noreply, %{state | buffers: new_buffers}}
  end

  defp drop_oldest_and_add(buffer, message, stream_type, state) do
    {{:value, _oldest}, queue_without_oldest} = :queue.out(buffer.messages)
    now = System.monotonic_time(:second)
    new_queue = :queue.in({message, now}, queue_without_oldest)

    new_buffer = %{buffer | dropped: buffer.dropped + 1}
    maybe_log_buffer_full(state, stream_type, buffer, new_buffer)

    emit_telemetry(:message_dropped, %{count: 1}, %{
      stream_type: stream_type,
      reason: :buffer_full
    })

    %{
      buffer
      | messages: new_queue,
        count: :queue.len(new_queue),
        dropped: buffer.dropped + 1
    }
  end

  # Ensure a batch timer is scheduled if not already
  defp ensure_timer_scheduled(buffer, stream_type) do
    if buffer.enabled && !buffer.timer_scheduled do
      Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)
      %{buffer | timer_scheduled: true}
    else
      buffer
    end
  end

  defp maybe_log_buffer_full(state, stream_type, buffer, new_buffer) do
    if rem(new_buffer.dropped, 100) == 1 do
      subscriber_info = build_subscriber_info(state.subscribers, stream_type)

      Logger.warning(
        "[StreamBuffer] Buffer full for #{stream_type}: #{new_buffer.dropped} OLD messages dropped (keeping fresh), #{buffer.count} buffered, #{map_size(state.subscribers)} subscriber(s) - #{subscriber_info}"
      )
    end
  end

  defp handle_add_to_buffer(state, stream_type, message, buffer) do
    now = System.monotonic_time(:second)
    new_queue = :queue.in({message, now}, buffer.messages)
    new_buffer = %{buffer | messages: new_queue, count: :queue.len(new_queue)}
    new_buffer = ensure_timer_scheduled(new_buffer, stream_type)
    new_buffers = Map.put(state.buffers, stream_type, new_buffer)

    emit_telemetry(:message_added, %{count: 1}, %{stream_type: stream_type})
    {:noreply, %{state | buffers: new_buffers}}
  end

  defp build_subscriber_info(subscribers, _stream_type) when map_size(subscribers) == 0,
    do: "none"

  defp build_subscriber_info(subscribers, stream_type) do
    Enum.map_join(subscribers, ", ", fn {pid, config} ->
      has_stream = MapSet.member?(config.active_streams, stream_type)
      is_paused = MapSet.member?(config.paused_streams, stream_type)
      active_list = config.active_streams |> MapSet.to_list() |> Enum.take(3)

      "#{inspect(pid)}[has_stream=#{has_stream}, paused=#{is_paused}, active=#{inspect(active_list)}]"
    end)
  end

  @impl true
  def handle_call({:update_active_streams, pid, stream_types}, _from, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        # Unknown subscriber - ignore gracefully
        {:reply, :ok, state}

      subscriber_config ->
        # Active streams say what the subscriber is interested in; they never
        # clear a pause. Doing so used to resume delivery behind the user's back
        # on every tab switch.
        new_config = %{subscriber_config | active_streams: MapSet.new(stream_types)}
        new_subscribers = Map.put(state.subscribers, pid, new_config)

        {:reply, :ok, publish_watched(%{state | subscribers: new_subscribers})}
    end
  end

  @impl true
  def handle_call({:update_pause_state, pid, stream_type, paused}, _from, state) do
    case Map.get(state.subscribers, pid) do
      nil ->
        # Unknown subscriber - ignore gracefully
        {:reply, :ok, state}

      subscriber_config ->
        new_paused =
          if paused do
            MapSet.put(subscriber_config.paused_streams, stream_type)
          else
            MapSet.delete(subscriber_config.paused_streams, stream_type)
          end

        new_config = %{subscriber_config | paused_streams: new_paused}
        new_subscribers = Map.put(state.subscribers, pid, new_config)
        new_state = publish_watched(%{state | subscribers: new_subscribers})

        # When unpausing, restart the batch timer if it was stopped
        new_state =
          if paused do
            new_state
          else
            case Map.get(new_state.buffers, stream_type) do
              %{enabled: true, timer_scheduled: false} = buffer ->
                Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)
                new_buffer = %{buffer | timer_scheduled: true}
                %{new_state | buffers: Map.put(new_state.buffers, stream_type, new_buffer)}

              _ ->
                new_state
            end
          end

        {:reply, :ok, new_state}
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

    # A new relay knows nothing yet, so forget what the last one was told.
    state =
      if Keyword.get(opts, :relay, false) do
        state |> Map.put(:relay_pid, pid) |> Map.put(:local_watched, nil)
      else
        state
      end

    # Published before the reply, so the subscriber's first message after
    # `subscribe/3` returns is never gated out.
    new_state = publish_watched(%{state | subscribers: new_subscribers})

    # Restart timers for existing buffers that had their timers stopped
    # (only for non-paused streams that the subscriber is active for)
    active_non_paused = MapSet.difference(active_streams, paused_streams)

    new_buffers =
      Enum.reduce(active_non_paused, new_state.buffers, fn stream_type, buffers ->
        case Map.get(buffers, stream_type) do
          nil ->
            # Buffer doesn't exist yet, will be created on first message
            buffers

          buffer when buffer.enabled and not buffer.timer_scheduled ->
            # Buffer exists but timer was stopped - restart it
            Logger.debug("[StreamBuffer] Restarting timer for #{stream_type} (new subscriber)")

            Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)
            Map.put(buffers, stream_type, %{buffer | timer_scheduled: true})

          _buffer ->
            # Timer already scheduled or buffer disabled
            buffers
        end
      end)

    new_state = %{new_state | buffers: new_buffers}

    # Emit telemetry for each stream type
    Enum.each(stream_types, fn stream_type ->
      emit_telemetry(:subscriber_added, %{count: 1}, %{stream_type: stream_type, pid: pid})
    end)

    Logger.debug(
      "[StreamBuffer] Subscriber #{inspect(pid)} added for streams: #{inspect(Enum.to_list(active_streams))}, " <>
        "paused: #{paused}, total subscribers: #{map_size(new_subscribers)}"
    )

    {:reply, :ok, new_state}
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
  def handle_call({:get_tenants_with_active_subscribers, base_stream_type}, _from, state) do
    # Find all tenant IDs that have active (non-paused) subscribers for the given base stream type
    # Stream names follow pattern: base_stream_type_tenant_<tenant_id>
    base_prefix = Atom.to_string(base_stream_type) <> "_tenant_"

    tenant_ids =
      state.subscribers
      |> Enum.flat_map(fn {_pid, config} ->
        # Find active streams that match the base type and are not paused
        config.active_streams
        |> MapSet.difference(config.paused_streams)
        |> Enum.filter(fn stream ->
          String.starts_with?(Atom.to_string(stream), base_prefix)
        end)
        |> Enum.map(fn stream ->
          # Extract tenant_id from stream name
          stream
          |> Atom.to_string()
          |> String.replace_prefix(base_prefix, "")
        end)
      end)
      |> Enum.uniq()

    {:reply, tenant_ids, state}
  end

  defp process_batch_for_stream(state, stream_type, buffer) do
    state = count_relay_skip(state, stream_type, buffer)
    active_subscribers = get_active_subscribers_for_stream(state, stream_type)

    log_batch_debug_info(buffer, stream_type, active_subscribers, state.subscribers)
    check_slow_consumer(buffer, stream_type, active_subscribers)

    new_buffer = process_buffer_messages(buffer, stream_type, active_subscribers)

    # Update last_activity_at if there were subscribers or messages
    now = System.monotonic_time(:millisecond)

    new_buffer =
      if active_subscribers != [] || buffer.count > 0 do
        %{new_buffer | last_activity_at: now}
      else
        new_buffer
      end

    # Reschedule only if there are active subscribers (returns updated buffer)
    new_buffer = reschedule_batch_if_enabled(state, new_buffer, stream_type)
    new_buffers = Map.put(state.buffers, stream_type, new_buffer)

    {:noreply, %{state | buffers: new_buffers}}
  end

  defp log_batch_debug_info(buffer, stream_type, active_subscribers, subscribers) do
    if buffer.count > 0 do
      Logger.debug(
        "[StreamBuffer] process_batch fired: stream=#{stream_type}, " <>
          "messages=#{buffer.count}, active_subs=#{length(active_subscribers)}, " <>
          "total_subs=#{map_size(subscribers)}"
      )

      if active_subscribers == [] && map_size(subscribers) > 0 do
        log_subscriber_debug_info(stream_type, buffer.count, subscribers)
      end
    end
  end

  defp log_subscriber_debug_info(stream_type, buffer_count, subscribers) do
    subscriber_info =
      Enum.map_join(subscribers, ", ", fn {pid, config} ->
        has_stream = MapSet.member?(config.active_streams, stream_type)
        is_paused = MapSet.member?(config.paused_streams, stream_type)

        active_list =
          config.active_streams |> MapSet.to_list() |> Enum.take(3) |> Enum.map(&inspect/1)

        paused_list =
          config.paused_streams |> MapSet.to_list() |> Enum.take(3) |> Enum.map(&inspect/1)

        "#{inspect(pid)}[has_stream=#{has_stream}, paused=#{is_paused}, active=#{inspect(active_list)}, paused_streams=#{inspect(paused_list)}]"
      end)

    Logger.debug(
      "[StreamBuffer] No active subscribers for #{stream_type} but #{map_size(subscribers)} total. " <>
        "Buffer: #{buffer_count} messages. Subscribers: #{subscriber_info}"
    )
  end

  defp check_slow_consumer(buffer, stream_type, active_subscribers) do
    utilization = buffer.count / buffer.max_buffer_size

    if utilization >= 0.8 && active_subscribers != [] do
      Logger.warning(
        "[StreamBuffer] Slow consumer detected for #{stream_type}: " <>
          "buffer #{buffer.count}/#{buffer.max_buffer_size} (#{trunc(utilization * 100)}% full), " <>
          "#{length(active_subscribers)} subscriber(s)"
      )

      emit_telemetry(
        :slow_consumer_detected,
        %{utilization: utilization, buffer_size: buffer.count, max_size: buffer.max_buffer_size},
        %{stream_type: stream_type}
      )
    end
  end

  defp process_buffer_messages(buffer, stream_type, active_subscribers) do
    cond do
      buffer.count > 0 && active_subscribers != [] ->
        send_batch_to_subscribers(buffer, stream_type, active_subscribers)

      buffer.count > 0 ->
        Logger.debug(
          "[StreamBuffer] Clearing #{buffer.count} stale messages for #{stream_type} (no subscribers), #{buffer.dropped} messages were dropped before clearing"
        )

        %{buffer | messages: :queue.new(), count: 0, dropped: 0}

      true ->
        buffer
    end
  end

  defp send_batch_to_subscribers(buffer, stream_type, active_subscribers) do
    {fresh_messages, expired_count} = filter_expired_messages(buffer)
    log_expired_messages(expired_count, stream_type, buffer.max_message_age)

    batch_messages = Enum.map(fresh_messages, fn {msg, _ts} -> msg end)

    batch =
      build_batch(
        batch_messages,
        buffer.dropped,
        expired_count,
        stream_type,
        buffer.batch_interval
      )

    deliver_batch_to_subscribers(active_subscribers, stream_type, batch)

    emit_telemetry(
      :batch_sent,
      %{batch_size: length(batch_messages), subscribers: length(active_subscribers)},
      %{stream_type: stream_type}
    )

    log_batch_sent_if_notable(
      batch_messages,
      buffer.dropped,
      expired_count,
      stream_type,
      active_subscribers
    )

    %{buffer | messages: :queue.new(), count: 0, dropped: 0}
  end

  defp filter_expired_messages(buffer) do
    now = System.monotonic_time(:second)

    fresh_messages =
      buffer.messages
      |> :queue.to_list()
      |> Enum.filter(fn {_msg, ts} -> now - ts < buffer.max_message_age end)

    expired_count = buffer.count - length(fresh_messages)
    {fresh_messages, expired_count}
  end

  defp log_expired_messages(0, _stream_type, _max_age), do: :ok

  defp log_expired_messages(expired_count, stream_type, max_age) do
    Logger.info(
      "[StreamBuffer] Expired #{expired_count} stale messages from #{stream_type} (older than #{max_age} seconds)"
    )

    emit_telemetry(:messages_expired, %{count: expired_count}, %{stream_type: stream_type})
  end

  defp build_batch(messages, dropped, expired, stream_type, batch_interval) do
    %{
      messages: messages,
      count: length(messages),
      timestamp: DateTime.utc_now(),
      dropped: dropped,
      expired: expired,
      metadata: %{stream_type: stream_type, batch_interval: batch_interval}
    }
  end

  defp deliver_batch_to_subscribers(subscribers, stream_type, batch) do
    Enum.each(subscribers, fn pid ->
      try do
        send(pid, {:stream_batch, stream_type, batch})
      rescue
        error ->
          Logger.error(
            "[StreamBuffer] Failed to send batch to #{inspect(pid)}: #{inspect(error)}"
          )
      end
    end)
  end

  defp log_batch_sent_if_notable(
         batch_messages,
         dropped,
         expired,
         stream_type,
         active_subscribers
       ) do
    if length(batch_messages) > 50 || dropped > 0 || expired > 0 do
      Logger.debug(
        "[StreamBuffer] Batch sent for #{stream_type}: #{length(batch_messages)} messages, #{dropped} dropped, #{expired} expired, #{length(active_subscribers)} subscriber(s)"
      )
    end
  end

  # Only reschedule if enabled AND there are active subscribers
  # This prevents idle CPU usage when no one is watching
  defp reschedule_batch_if_enabled(state, buffer, stream_type) do
    has_subscribers = has_active_subscribers?(state, stream_type)

    if buffer.enabled && has_subscribers do
      Process.send_after(self(), {:process_batch, stream_type}, buffer.batch_interval)

      if buffer.count > 0 do
        Logger.debug(
          "[StreamBuffer] Rescheduled batch timer for #{stream_type} (interval: #{buffer.batch_interval}ms)"
        )
      end

      # Return updated buffer with timer_scheduled = true
      %{buffer | timer_scheduled: true}
    else
      # No subscribers - don't reschedule, mark timer as not scheduled
      if buffer.timer_scheduled do
        Logger.debug("[StreamBuffer] Stopping timer for #{stream_type} (no active subscribers)")
      end

      %{buffer | timer_scheduled: false}
    end
  end

  @impl true
  def handle_info({:process_batch, stream_type}, state) do
    buffer = Map.get(state.buffers, stream_type)

    if is_nil(buffer) || !buffer.enabled do
      Logger.warning(
        "[StreamBuffer] Batch timer fired for unknown or disabled stream: #{inspect(stream_type)}"
      )

      {:noreply, state}
    else
      process_batch_for_stream(state, stream_type, buffer)
    end
  end

  @impl true
  def handle_info(:cleanup_idle_buffers, state) do
    now = System.monotonic_time(:millisecond)

    # Find buffers that have been idle (no subscribers, no messages) for too long
    {buffers_to_remove, buffers_to_keep} =
      state.buffers
      |> Enum.split_with(fn {stream_type, buffer} ->
        has_subs = has_active_subscribers?(state, stream_type)
        idle_duration = now - buffer.last_activity_at
        # Remove if: no subscribers, empty buffer, and idle for longer than timeout
        !has_subs && buffer.count == 0 && idle_duration > @idle_buffer_timeout_ms
      end)

    if buffers_to_remove != [] do
      removed_streams = Enum.map(buffers_to_remove, fn {stream_type, _} -> stream_type end)

      Logger.info(
        "[StreamBuffer] Cleaned up #{length(buffers_to_remove)} idle buffers: #{inspect(removed_streams)}"
      )

      emit_telemetry(:buffers_cleaned, %{count: length(buffers_to_remove)}, %{
        streams: removed_streams
      })
    end

    new_buffers = Map.new(buffers_to_keep)

    # Schedule next cleanup
    Process.send_after(self(), :cleanup_idle_buffers, @idle_cleanup_interval_ms)

    {:noreply, %{state | buffers: new_buffers}}
  end

  # Never re-enters a buffer and never reaches the relay, so a batch makes one
  # hop. The check is on the way in because these arrive whether or not this
  # node keeps up, which `add_message/3` cannot say of them.
  @impl true
  def handle_info({:remote_batch, stream_type, batch}, state) do
    if mailbox_below_limit?(self()) do
      state
      |> get_active_subscribers_for_stream(stream_type)
      |> List.delete(Map.get(state, :relay_pid))
      |> deliver_batch_to_subscribers(stream_type, batch)
    else
      emit_telemetry(:message_dropped, %{count: batch.count}, %{
        stream_type: stream_type,
        reason: :mailbox_full
      })
    end

    {:noreply, state}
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

        {:noreply, publish_watched(%{state | subscribers: new_subscribers})}
    end
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "StreamBuffer ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  # Private Helpers

  # Mirror "which streams have an active, unpaused subscriber" into
  # @watch_table. Must run after EVERY change to `state.subscribers`: a stream
  # missing from the table is a stream whose messages never reach this
  # process. The predicate is `has_active_subscribers?/2`'s, so the gate and
  # the server's own no-subscriber drop cannot disagree.
  defp publish_watched(state) do
    watched = watched_streams(state.subscribers)

    # `Map.get/3`, not `state.watched`: a process that was running before this
    # field existed (a hot code load) has no such key yet.
    published = Map.get(state, :watched, MapSet.new())

    for stream_type <- MapSet.difference(published, watched),
        do: :ets.delete(@watch_table, {self(), stream_type})

    for stream_type <- MapSet.difference(watched, published),
        do: :ets.insert(@watch_table, {{self(), stream_type}})

    state |> Map.put(:watched, watched) |> tell_relay_local_watched()
  rescue
    # No table (a bare GenServer start outside the application): producers
    # fail open, so there is nothing to publish to and nothing is lost.
    ArgumentError ->
      warn_missing_watch_table("publish_watched/1")
      state
  end

  defp watched_streams(subscribers) do
    Enum.reduce(subscribers, MapSet.new(), fn {_pid, config}, acc ->
      MapSet.union(acc, MapSet.difference(config.active_streams, config.paused_streams))
    end)
  end

  # The relay's own subscription is left out: it exists because another node
  # watches, and counting it as a watcher here would have the two nodes keep
  # each other subscribed after the last browser left.
  defp tell_relay_local_watched(state) do
    relay = Map.get(state, :relay_pid)
    local_watched = state.subscribers |> Map.delete(relay) |> watched_streams()

    if relay && local_watched != Map.get(state, :local_watched) do
      send(relay, {:local_watched, local_watched})
      Map.put(state, :local_watched, local_watched)
    else
      state
    end
  end

  # A restarted singleton, or a test instance that is gone, leaves its rows
  # behind: they are keyed by a pid nobody resolves to any more, so they gate
  # nothing, but they would accumulate.
  defp purge_dead_servers_watch_rows do
    for {{server, _stream_type}} = row <- :ets.tab2list(@watch_table),
        not Process.alive?(server),
        do: :ets.delete_object(@watch_table, row)

    :ok
  rescue
    ArgumentError -> warn_missing_watch_table("purge_dead_servers_watch_rows/0")
  end

  defp has_active_subscribers?(state, stream_type) do
    Enum.any?(state.subscribers, fn {_pid, config} ->
      MapSet.member?(config.active_streams, stream_type) &&
        !MapSet.member?(config.paused_streams, stream_type)
    end)
  end

  defp get_active_subscribers_for_stream(state, stream_type) do
    state |> active_subscriber_pids(stream_type) |> skip_busy_relay(state)
  end

  defp active_subscriber_pids(state, stream_type) do
    state.subscribers
    |> Enum.filter(fn {_pid, config} ->
      MapSet.member?(config.active_streams, stream_type) &&
        !MapSet.member?(config.paused_streams, stream_type)
    end)
    |> Enum.map(fn {pid, _config} -> pid end)
  end

  defp skip_busy_relay(subscribers, state) do
    if relay_busy?(subscribers, state) do
      List.delete(subscribers, Map.get(state, :relay_pid))
    else
      subscribers
    end
  end

  defp relay_busy?(subscribers, state) do
    relay = Map.get(state, :relay_pid)
    relay in subscribers and not mailbox_below_limit?(relay, @max_relay_queue)
  end

  # Counted on the batch tick, the one place a skipped relay costs a batch that
  # was actually there and the state can be updated. A stalled link skips every
  # stream on every tick, hence one log line in a hundred.
  defp count_relay_skip(state, _stream_type, %{count: 0}), do: state

  defp count_relay_skip(state, stream_type, %{count: count}) do
    if state |> active_subscriber_pids(stream_type) |> relay_busy?(state) do
      skipped = Map.get(state, :relay_skipped, 0) + 1

      emit_telemetry(:message_dropped, %{count: count}, %{
        stream_type: stream_type,
        reason: :relay_busy
      })

      if rem(skipped, 100) == 1 do
        Logger.warning(
          "[StreamBuffer] ClusterRelay is behind, other nodes are missing batches " <>
            "(latest #{stream_type}, #{skipped} skipped so far)"
        )
      end

      Map.put(state, :relay_skipped, skipped)
    else
      state
    end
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

  # The tab-to-stream mapping is `StreamTypes.base_streams_for_tab/1`'s, the
  # same one the monitor uses when a tab switch or a resume narrows delivery.
  # This module kept a copy of its own, and the two drifted: both sent the
  # WebSocket Sessions tab the messages stream, and the copy here decided what
  # a freshly mounted monitor received.
  defp filter_streams_by_tab(stream_types, active_tab) do
    relevant_base_streams =
      active_tab |> StreamTypes.base_streams_for_tab() |> Enum.map(&Atom.to_string/1)

    if relevant_base_streams == [] do
      Logger.warning(
        "[StreamBuffer] Unknown tab '#{active_tab}' in filter_streams_by_tab, delivering no streams"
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

    now = System.monotonic_time(:millisecond)

    # Use test_batch_interval if set (for faster tests), otherwise use stream config
    batch_interval =
      Map.get(state.config, :test_batch_interval) ||
        Map.get(stream_config, :batch_interval, 100)

    buffer_state = %{
      messages: :queue.new(),
      count: 0,
      dropped: 0,
      enabled: global_enabled && Map.get(stream_config, :enabled, true),
      batch_interval: batch_interval,
      max_buffer_size: Map.get(stream_config, :max_buffer_size, 100),
      max_message_age: Map.get(stream_config, :max_message_age, 5),
      # Track when buffer was last active (had subscribers or messages)
      last_activity_at: now,
      # Track if timer is currently scheduled (to avoid duplicate timers)
      timer_scheduled: false,
      # Track last flush time for rate limiting (prevents WebSocket overload)
      last_flush_at: 0
    }

    # Schedule batch timer if enabled and mark as scheduled
    buffer_state =
      if buffer_state.enabled do
        Process.send_after(self(), {:process_batch, stream_type}, buffer_state.batch_interval)
        %{buffer_state | timer_scheduled: true}
      else
        buffer_state
      end

    # Add buffer to state
    new_buffers = Map.put(state.buffers, stream_type, buffer_state)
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
      [:alternera_proxy, :stream_buffer, event],
      measurements,
      metadata
    )
  end
end
