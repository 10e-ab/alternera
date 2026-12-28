defmodule Alternera.NodeRole do
  @moduledoc """
  What this node is for: `:proxy`, the default, or `:load`.

  A load node is the same program started with `ALTERNERA_NODE_ROLE=load`
  (`config :alternera, :node_role`). It joins the cluster and sends the
  requests of simulation runs (`Alternera.Testing.Simulator.Sender`) to the
  doors of the proxy nodes, over the network. It serves no traffic and owns
  nothing the cluster shares:

    * no listener at either door (`Proxy.Supervisor`, `ReverseProxy.Supervisor`)
    * no place in the ring of the synchronized stores (`Pipelines.Store.Ring`
      watches the members and joins none of its own keys), so no key moves
      when a load node comes or goes
    * no pipeline triggers, no background jobs' queues and no alert watcher
      (`config/runtime.exs` turns the first two off)
    * no simulation run of its own (`Simulator.start/2` refuses), and it is
      not one of the nodes a run's calls can arrive at
      (`Simulator.Registry.nodes/0`)

  Everything else starts as on a proxy node: a sender prepares requests with
  pipelines, reads the recorded window from the database and signs requests
  with auth profiles.
  """

  @type t :: :proxy | :load

  @doc "This node's role."
  @spec current() :: t()
  def current, do: Application.get_env(:alternera, :node_role, :proxy)

  @doc "Whether this node only sends simulated requests."
  @spec load?() :: boolean()
  def load?, do: current() == :load
end
