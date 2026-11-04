defmodule AlterneraProxy.Pipelines.StoreRingPeer do
  @moduledoc """
  Boots the pipeline store (its tables, writers, `:pg` scope and ring), and
  no other part of the application, on a `:peer` node, for the synchronized
  store's multi-node tests. Lives here rather than in the test because test
  modules are compiled in memory and a peer could not load one.

  A peer has no database: `seed_mode/3` writes a store's settings straight
  into `Store.Limits`' cache, and the tests pass resolved `Store.Limits` with
  every write.
  """

  alias AlterneraProxy.Pipelines.Store
  alias AlterneraProxy.Pipelines.Store.Limits
  alias AlterneraProxy.Pipelines.Store.Ring
  alias AlterneraProxy.Pipelines.Store.Table

  def boot(test_node) do
    true = Node.connect(test_node)

    {:ok, _} = Application.ensure_all_started(:logger)
    {:ok, _} = Application.ensure_all_started(:telemetry)
    {:ok, _} = Application.ensure_all_started(:phoenix_pubsub)
    {:ok, _} = Application.ensure_all_started(:ex_hash_ring)
    Application.put_env(:alternera_proxy, :features, %{synchronized_store: true})

    # Everything is owned by this spawned process: the caller is an `:erpc`
    # process, which ends with the call and would take a table and a link with it.
    caller = self()

    spawn(fn ->
      Table.init()
      Limits.init()

      {:ok, _supervisor} =
        Supervisor.start_link(
          [
            {Phoenix.PubSub, name: AlterneraProxy.PubSub},
            Store.writers_child_spec(),
            Ring.pg_child_spec(),
            Ring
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

  @doc """
  Makes the named store `name` of `tenant` synchronized on this node, with
  `on_unavailable`, as a `StoreConfig` row read into the cache would.
  """
  def seed_mode(tenant, name, on_unavailable) do
    config = %{name: name, kind: :synchronized, on_unavailable: on_unavailable, secret: false}

    # The cache keeps a copy for 30 s from `at`; a test is shorter.
    :ets.insert(
      :pipeline_store_limits,
      {tenant, %{name => config}, System.monotonic_time(:millisecond)}
    )

    :ok
  end
end
