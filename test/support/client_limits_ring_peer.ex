defmodule Alternera.Pipelines.ClientLimitsRingPeer do
  @moduledoc """
  Boots what the client limits' rate needs in a cluster, and nothing else
  of the application, on a `:peer` node: the pipeline store's `:pg` scope
  and ring (which name each key's owner), the pipeline hook that reads the
  ring for the proxy, and `ClientLimits.Rate`. Lives here rather than in
  the test because a peer cannot load a module compiled in memory.
  """

  alias Alternera.Pipelines.ProxyHook
  alias Alternera.Pipelines.Store.Ring
  alias Alternera.Proxy.ClientLimits.Rate
  alias Alternera.Proxy.Interceptors.PipelineHook

  def boot(test_node) do
    true = Node.connect(test_node)

    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Application.ensure_all_started(:ex_hash_ring)
    PipelineHook.register(ProxyHook)

    # Owned by this spawned process: the client is an `:erpc` process,
    # which ends with the call and would take the tables with it.
    client = self()

    spawn(fn ->
      {:ok, _supervisor} =
        Supervisor.start_link(
          [
            {Phoenix.PubSub, name: Alternera.PubSub},
            Ring.pg_child_spec(),
            Ring,
            Rate
          ],
          strategy: :one_for_one
        )

      send(client, :booted)
      Process.sleep(:infinity)
    end)

    receive do
      :booted -> :ok
    after
      5_000 -> raise "peer did not boot"
    end
  end
end
