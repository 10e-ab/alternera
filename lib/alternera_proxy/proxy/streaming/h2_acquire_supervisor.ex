defmodule AlterneraProxy.Proxy.Streaming.H2AcquireSupervisor do
  @moduledoc """
  DynamicSupervisor for `H2AcquireCoordinator` children. Coordinators
  are short-lived (one per `(tenant_id, host, port, scheme)` key)
  and serialize concurrent `H2ConnectionHolder.acquire/5` calls onto
  a single connect+handshake cycle.

  Strategy: `:one_for_one`. Coordinators are `:transient` (a coordinator
  crash should not auto-restart — the next acquire call will start a
  fresh one).

  Started from `AlterneraProxy.Proxy.Supervisor`.
  """

  use DynamicSupervisor

  def start_link(opts \\ []) do
    DynamicSupervisor.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @impl true
  def init(:ok) do
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  @doc "Start (or look up) a coordinator for the given key."
  @spec start_coordinator(tuple()) :: {:ok, pid()} | {:error, term()}
  def start_coordinator(key) when is_tuple(key) do
    spec = %{
      id: :h2_acquire_coordinator,
      start: {AlterneraProxy.Proxy.Streaming.H2AcquireCoordinator, :start_link, [[key: key]]},
      restart: :transient,
      type: :worker
    }

    case DynamicSupervisor.start_child(__MODULE__, spec) do
      {:ok, pid} -> {:ok, pid}
      {:error, {:already_started, pid}} -> {:ok, pid}
      {:error, _} = err -> err
    end
  end
end
