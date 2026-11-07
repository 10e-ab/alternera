defmodule AlterneraProxy.Plugins.Guards.Application do
  @moduledoc """
  Starts the gates' `Registry` and `DynamicSupervisor`
  (`Plugins.Guards.Gate`), under which each gate's process starts on first
  use. The package is a dependency of the proxy's application, so they are up
  before anything enters a gate.
  """

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      {Registry, keys: :unique, name: AlterneraProxy.Plugins.Guards.Registry},
      {DynamicSupervisor, name: AlterneraProxy.Plugins.Guards.Supervisor, strategy: :one_for_one}
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: __MODULE__)
  end
end
