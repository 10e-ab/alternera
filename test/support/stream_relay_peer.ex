defmodule AlterneraProxy.StreamRelayPeer do
  @moduledoc """
  Boots a `StreamBuffer` and its `ClusterRelay`, and no other part of the
  application, on a `:peer` node. Lives here rather than in the test because
  test modules are compiled in memory and a peer could not load one.
  """

  alias AlterneraProxy.StreamBuffer
  alias AlterneraProxy.StreamBuffer.ClusterRelay

  def boot(test_node) do
    true = Node.connect(test_node)

    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)

    Application.put_env(:alternera_proxy, :stream_buffer, %{
      enabled: true,
      streams: %{http_exchanges: %{enabled: true, batch_interval: 10, max_buffer_size: 100}}
    })

    # Everything is owned by this spawned process: the caller is an `:erpc`
    # process, which ends with the call and would take a table and a link with it.
    caller = self()

    spawn(fn ->
      StreamBuffer.init_watch_table()

      {:ok, _supervisor} =
        Supervisor.start_link(
          [
            {Phoenix.PubSub, name: AlterneraProxy.PubSub},
            ClusterRelay.pg_child_spec(),
            StreamBuffer,
            ClusterRelay
          ],
          strategy: :one_for_one
        )

      send(caller, :booted)
      Process.sleep(:infinity)
    end)

    receive do
      :booted -> :ok
    after
      5_000 -> raise "peer did not boot"
    end
  end
end
