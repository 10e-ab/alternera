defmodule AlterneraProxy.Proxy.Streaming.H2HolderRegistry do
  @moduledoc """
  Registry for `AlterneraProxy.Proxy.Streaming.H2ConnectionHolder` processes.

  Registered under name `__MODULE__` with `keys: :duplicate` (multiple
  holders may share the same key when one is at >80% capacity and a new
  one was spawned). Value is the holder pid; the holder's load is
  fetched via `H2ConnectionHolder.capacity/1` at lookup time.

  Started from `AlterneraProxy.Proxy.Supervisor`.
  """

  def child_spec(_opts) do
    Registry.child_spec(keys: :duplicate, name: __MODULE__)
  end
end
