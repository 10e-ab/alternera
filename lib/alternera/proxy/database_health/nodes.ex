defmodule Alternera.Proxy.DatabaseHealth.Nodes do
  @moduledoc """
  The offline mode's state on every node, for the Admin page: each node
  checks the database itself, and has a spool and a file to start from of its
  own.
  """

  require Logger

  alias Alternera.Proxy.DatabaseHealth
  alias Alternera.Proxy.NodeSnapshot
  alias Alternera.Proxy.RecordingSpool
  alias Alternera.Proxy.RecordingSpool.Replayer

  @timeout_ms 1_000

  @type state :: %{
          node: node(),
          database: DatabaseHealth.status(),
          spool: RecordingSpool.status(),
          replay: Replayer.status(),
          start: NodeSnapshot.status()
        }

  @doc """
  This node first and then the others by name. A node that does not answer
  within a second is `{node, :no_answer}`.
  """
  @spec all() :: [state() | {node(), :no_answer}]
  def all do
    others = Enum.sort(Node.list())

    answers =
      others
      |> :erpc.multicall(__MODULE__, :local, [], @timeout_ms)
      |> Enum.zip_with(others, fn
        {:ok, state}, _node ->
          state

        error, node ->
          Logger.warning("[DatabaseHealth] no state from #{node}: #{inspect(error, limit: 5)}")
          {node, :no_answer}
      end)

    [local() | answers]
  end

  @doc "This node's state."
  @spec local() :: state()
  def local do
    %{
      node: node(),
      database: DatabaseHealth.status(),
      spool: RecordingSpool.status(),
      replay: Replayer.status(),
      start: NodeSnapshot.status()
    }
  end
end
