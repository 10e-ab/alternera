defmodule Alternera.Testing.Simulator.Supervisor do
  @moduledoc """
  The simulator's processes on a node: the registry every door asks (its
  `:pg` scope first), the names of the runs this node owns, and the runs.
  """

  use Supervisor

  alias Alternera.Testing.Simulator.Registry, as: Runs

  @names Alternera.Testing.Simulator.Names
  @runs Alternera.Testing.Simulator.RunSupervisor

  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "The supervisor a run is started under."
  def runs, do: @runs

  @doc "The name of a run's process on the node that owns it, by run or by simulation."
  def name(key), do: {:via, Registry, {@names, key}}

  # A registry that is gone takes its tables with it, so the runs on this
  # node end with it.
  @impl true
  def init(_opts) do
    Supervisor.init(
      [
        Runs.pg_child_spec(),
        {Registry, keys: :unique, name: @names},
        Runs,
        {DynamicSupervisor, name: @runs, strategy: :one_for_one}
      ],
      strategy: :rest_for_one
    )
  end
end
