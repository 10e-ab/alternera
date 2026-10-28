defmodule AlterneraProxy.Proxy.Streaming.H2HolderSupervisor do
  @moduledoc """
  DynamicSupervisor for `H2ConnectionHolder` children.

  Strategy: `:one_for_one`, holders are `:temporary` (a holder crash
  kills all streams on it; callers receive
  `{:h2_holder, _, {:closed, :crash}}` and re-acquire — auto-restart
  would resurrect a holder with no streams and no callers).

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

  @doc "Start a holder under the supervisor. Holder child spec is :temporary."
  def start_holder(holder_opts) do
    spec = %{
      id: :h2_connection_holder,
      start: {AlterneraProxy.Proxy.Streaming.H2ConnectionHolder, :start_link, [holder_opts]},
      restart: :temporary,
      type: :worker
    }

    DynamicSupervisor.start_child(__MODULE__, spec)
  end
end
