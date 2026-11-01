defmodule AlterneraProxy.StreamBuffer.ClusterRelayTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamBuffer.ClusterRelay

  @http :http_exchanges_tenant_relay
  @metrics :metrics_snapshots_tenant_relay

  describe "relayed?/1" do
    test "takes per-row event streams and leaves a node's own aggregates" do
      assert ClusterRelay.relayed?(@http)
      assert ClusterRelay.relayed?(:inbound_connections_tenant_relay)

      refute ClusterRelay.relayed?(@metrics)
      refute ClusterRelay.relayed?(:pool_stats_tenant_relay)
      refute ClusterRelay.relayed?(:passthrough_stats_tenant_relay)
      refute ClusterRelay.relayed?(:rate_limit_stats_tenant_relay)
    end
  end

  describe "the StreamBuffer side" do
    setup do
      {:ok, server} = StreamBuffer.start_test_instance(self())
      %{server: server}
    end

    test "a relay hears local watchers, without counting as one" do
      relay = spawn_collector()
      :ok = StreamBuffer.subscribe([], relay, relay: true)
      assert_collected(relay, {:local_watched, MapSet.new()})

      :ok = StreamBuffer.update_active_streams(relay, [@http])
      refute_collected(relay, {:local_watched, MapSet.new([@http])})

      :ok = StreamBuffer.subscribe([@http], self())
      assert_collected(relay, {:local_watched, MapSet.new([@http])})
    end

    test "a remote batch reaches local subscribers but not the relay", %{server: server} do
      relay = spawn_collector()
      :ok = StreamBuffer.subscribe([@http], relay, relay: true)
      :ok = StreamBuffer.subscribe([@http], self())

      batch = %{messages: [:remote], count: 1, dropped: 0}
      send(server, {:remote_batch, @http, batch})

      assert_receive {:stream_batch, @http, ^batch}
      refute_collected(relay, {:stream_batch, @http, batch})
    end

    test "a paused subscriber gets no remote batch", %{server: server} do
      :ok = StreamBuffer.subscribe([@http], self())
      :ok = StreamBuffer.update_pause_state(self(), @http, true)

      send(server, {:remote_batch, @http, %{messages: [:remote], count: 1, dropped: 0}})

      refute_receive {:stream_batch, @http, _}, 50
    end

    test "a relay stuck behind its queue gets no more batches, local subscribers do" do
      relay = spawn(fn -> Process.sleep(:infinity) end)
      for _ <- 1..200, do: send(relay, :backlog)

      :ok = StreamBuffer.subscribe([@http], relay, relay: true)
      :ok = StreamBuffer.subscribe([@http], self())
      :ok = StreamBuffer.add_message(@http, :local)

      assert_receive {:stream_batch, @http, %{messages: [:local]}}, 500
      {:message_queue_len, queued} = Process.info(relay, :message_queue_len)
      # The backlog plus the two `:local_watched` notices, no batch.
      assert queued <= 202
    end
  end

  defp spawn_collector do
    test = self()

    spawn_link(fn ->
      collect = fn collect ->
        receive do
          message ->
            send(test, {:collected, self(), message})
            collect.(collect)
        end
      end

      collect.(collect)
    end)
  end

  defp assert_collected(relay, message) do
    assert_receive {:collected, ^relay, ^message}, 500
  end

  defp refute_collected(relay, message) do
    refute_receive {:collected, ^relay, ^message}, 50
  end
end
