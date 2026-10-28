defmodule AlterneraProxy.Proxy.Streaming.H2AcquireRegistry do
  @moduledoc """
  Registry for `AlterneraProxy.Proxy.Streaming.H2AcquireCoordinator`
  processes. Keys are upstream tuples `{tenant_id, host, port, scheme}`
  with `keys: :unique` so concurrent acquires for the same key
  collapse onto a single coordinator (and therefore a single
  TCP+TLS+H2 handshake) instead of racing to spawn duplicate holders.

  Started from `AlterneraProxy.Proxy.Supervisor`.
  """

  def child_spec(_opts) do
    Registry.child_spec(keys: :unique, name: __MODULE__)
  end
end
