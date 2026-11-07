defmodule AlterneraProxy.StreamBuffer.ClusterRelay do
  @moduledoc """
  Carries `StreamBuffer` batches to the other nodes of a cluster, and only to
  nodes where somebody is watching that stream.

  `StreamBuffer` is node-local, and a balancer pins a browser to one node, so
  without this a monitor shows only the traffic its own node proxied.

  ## How a batch travels

  Each node's relay joins a `:pg` group, one per stream type, for the relayable
  streams its own `StreamBuffer` has a local watcher on, and leaves when the
  last watcher goes, pauses or switches tab. Every relay monitors the scope, so
  it knows which streams are watched on another node.

  A relay then subscribes to exactly those streams as an ordinary `StreamBuffer`
  subscriber. That one fact does the gating: the stream is watched as far as
  producers are concerned, so its messages reach the buffer, and with no watcher
  anywhere in the cluster the subscription is empty and nothing crosses the
  network. Batches it receives go out with `Phoenix.PubSub.direct_broadcast/4`
  to the watching nodes, never `broadcast/3`, which sends to every node and
  filters on arrival. The receiving `StreamBuffer` hands them to its local
  subscribers, so a LiveView cannot tell a remote batch from a local one.

  ## Why a process of its own

  `direct_broadcast/4` is a plain `send/2`, which suspends the caller while the
  distribution buffer to that node is over its limit (`+zdbbl`). Suspending
  `StreamBuffer` would stall every tenant's live view on the node, so the send
  happens here. `StreamBuffer` stops giving this process batches while its queue
  is long, which keeps the queue bounded while it is suspended; the live tail
  loses batches, as it does under any other overload, and recording is untouched.

  ## What is not relayed

  `@relayed_base_streams` lists the streams whose messages are events about one
  row. `metrics_snapshots`, `pool_stats`, `passthrough_stats` and
  `rate_limit_stats` are this node's own aggregates and a receiver replaces its
  figures with them, so relaying them would make a view flip between nodes.

  Without distribution there are no other nodes and this process does nothing
  beyond its `:pg` joins.
  """

  use GenServer

  require Logger

  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamTypes

  @scope :alternera_stream_buffer_relay

  @relayed_base_streams [
    :http_exchanges,
    :websocket_sessions,
    :websocket_messages,
    :certificate_errors,
    :pipeline_executions,
    :test_executions,
    :inbound_connections,
    :outbound_connections
  ]

  @doc """
  The `:pg` scope. It sits in the application supervisor, ahead of the proxy
  tree, so a restart of the recording island keeps it.
  """
  def pg_child_spec, do: %{id: @scope, start: {:pg, :start_link, [@scope]}}

  @doc "Whether messages on `stream_type` mean anything on another node."
  @spec relayed?(atom()) :: boolean()
  def relayed?(stream_type) do
    StreamTypes.extract_base_type(stream_type) in @relayed_base_streams
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    # Each is a dependency whose loss loses state this process cannot rebuild:
    # a new StreamBuffer has no subscription for us, a new scope has no joins.
    Process.monitor(@scope)
    Process.monitor(StreamBuffer)

    {pg_ref, groups} = :pg.monitor_scope(@scope)

    remote_watchers =
      for {stream_type, pids} <- groups, remote = remote_pids(pids), remote != [], into: %{} do
        {stream_type, MapSet.new(remote)}
      end

    state = %{
      pg_ref: pg_ref,
      # stream type => relays on other nodes that joined it
      remote_watchers: remote_watchers,
      # relayable streams this node's own subscribers watch
      joined: MapSet.new(),
      # what this relay is subscribed to on the local StreamBuffer
      subscribed: MapSet.new()
    }

    # Answered with `{:local_watched, streams}`.
    :ok = StreamBuffer.subscribe([], self(), relay: true)

    {:ok, sync_subscription(state)}
  end

  @impl true
  def handle_info({:local_watched, watched}, state) do
    joined = watched |> Enum.filter(&relayed?/1) |> MapSet.new()

    for stream_type <- MapSet.difference(joined, state.joined),
        do: :ok = :pg.join(@scope, stream_type, self())

    for stream_type <- MapSet.difference(state.joined, joined),
        do: :pg.leave(@scope, stream_type, self())

    {:noreply, %{state | joined: joined}}
  end

  def handle_info({:stream_batch, stream_type, batch}, state) do
    state.remote_watchers
    |> Map.get(stream_type, MapSet.new())
    |> Enum.map(&node/1)
    |> Enum.uniq()
    |> Enum.each(&forward(&1, stream_type, batch))

    {:noreply, state}
  end

  def handle_info({ref, :join, stream_type, pids}, %{pg_ref: ref} = state) do
    watchers =
      state.remote_watchers
      |> Map.get(stream_type, MapSet.new())
      |> MapSet.union(MapSet.new(remote_pids(pids)))

    {:noreply, put_watchers(state, stream_type, watchers)}
  end

  def handle_info({ref, :leave, stream_type, pids}, %{pg_ref: ref} = state) do
    watchers =
      state.remote_watchers
      |> Map.get(stream_type, MapSet.new())
      |> MapSet.difference(MapSet.new(pids))

    {:noreply, put_watchers(state, stream_type, watchers)}
  end

  def handle_info({:DOWN, _ref, :process, process, reason}, state) do
    Logger.warning(
      "[StreamBuffer.ClusterRelay] #{inspect(process)} went down (#{inspect(reason)}); restarting"
    )

    {:stop, {:dependency_down, process}, state}
  end

  # A message this code does not know, from a node on newer code during a
  # rolling deploy (`multi-instance.adoc`, Rolling deploys). A crash here
  # would lose what the sender broadcast next.
  def handle_info(message, state) do
    Logger.warning(
      "StreamBuffer.ClusterRelay ignored an unknown message: #{inspect(message, limit: 5, printable_limit: 200)}"
    )

    {:noreply, state}
  end

  defp forward(node, stream_type, batch) do
    message = {:remote_batch, stream_type, batch}

    case Phoenix.PubSub.direct_broadcast(
           node,
           AlterneraProxy.PubSub,
           StreamBuffer.remote_topic(),
           message
         ) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "[StreamBuffer.ClusterRelay] Failed to forward #{stream_type} to #{node}: " <>
            inspect(reason)
        )
    end
  end

  defp put_watchers(state, stream_type, watchers) do
    remote_watchers =
      if MapSet.size(watchers) == 0 do
        Map.delete(state.remote_watchers, stream_type)
      else
        Map.put(state.remote_watchers, stream_type, watchers)
      end

    sync_subscription(%{state | remote_watchers: remote_watchers})
  end

  defp sync_subscription(state) do
    wanted = state.remote_watchers |> Map.keys() |> MapSet.new()

    if wanted != state.subscribed do
      :ok = StreamBuffer.update_active_streams(self(), MapSet.to_list(wanted))
    end

    %{state | subscribed: wanted}
  end

  defp remote_pids(pids), do: Enum.reject(pids, &(node(&1) == node()))
end
