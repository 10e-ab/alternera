defmodule ReactiveProxy.Proxy.Streaming.H1PoolRegistry do
  @moduledoc """
  Unique-keyed `Registry` for `H1ConnectionPool`. Maps
  `{tenant_id, host, port, scheme}` → poolboy pool pid.

  Pools register themselves via `{:via, Registry, {__MODULE__, key}}` as
  their `:name` opt, so the entry's lifetime tracks the pool's exit
  automatically — when the pool dies, the entry vanishes.
  """

  def child_spec(_opts) do
    Registry.child_spec(keys: :unique, name: __MODULE__)
  end
end
