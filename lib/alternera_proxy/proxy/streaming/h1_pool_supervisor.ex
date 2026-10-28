defmodule AlterneraProxy.Proxy.Streaming.H1PoolSupervisor do
  @moduledoc """
  `DynamicSupervisor` that owns the per-key NimblePool pools. Pools are
  started lazily by `H1ConnectionPool.acquire/5` and named via
  `H1PoolRegistry`, so the registry entry's lifetime tracks pool exit.

  Strategy is `:one_for_one` — one pool dying does not affect others.
  Pools are `:temporary` so a crashed pool is not auto-restarted; the
  next acquire spawns a fresh one (matching the H2 holder model).
  """

  use DynamicSupervisor

  def start_link(_opts) do
    DynamicSupervisor.start_link(__MODULE__, :ok, name: __MODULE__)
  end

  @impl true
  def init(:ok) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end
end
