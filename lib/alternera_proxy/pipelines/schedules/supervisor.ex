defmodule AlterneraProxy.Pipelines.Schedules.Supervisor do
  @moduledoc """
  The schedule engine on one node (`Pipelines.Schedules`): the registry
  runners register in, the supervisor of the runners, and the coordinator
  that starts and stops them. Started with the pipelines' service children
  after the store's ring, whose owners it reads (`Pipelines.ProxyHook`).

  Children stop in reverse order: the coordinator first, so nothing new
  starts, then the runners, each letting its runs end and releasing its
  lease.
  """

  use Supervisor

  @doc false
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    children = [
      {Registry, keys: :unique, name: AlterneraProxy.Pipelines.Schedules.Registry},
      {DynamicSupervisor,
       name: AlterneraProxy.Pipelines.Schedules.RunnerSupervisor, strategy: :one_for_one},
      AlterneraProxy.Pipelines.Schedules.Coordinator
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
