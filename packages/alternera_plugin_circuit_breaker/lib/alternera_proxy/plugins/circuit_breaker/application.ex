defmodule AlterneraProxy.Plugins.CircuitBreaker.Application do
  @moduledoc """
  Starts the gate's `Registry` and `DynamicSupervisor`
  (`Plugins.CircuitBreaker.Gate`), under which each named state's process starts on
  first use. The package is a dependency of the proxy's application, so they
  are up before anything enters the gate.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AlterneraProxy.Plugins.CircuitBreaker.Registry},
      {DynamicSupervisor,
       name: AlterneraProxy.Plugins.CircuitBreaker.Supervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
  end
end
