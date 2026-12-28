defmodule Alternera.Testing.Simulator.Door do
  @moduledoc """
  Where a run's requests go in: the doors of the node that owns the run.

  A sender on that node connects to them on loopback. A sender on a load
  node (`Alternera.NodeRole`) connects over the network, to the address in
  the owning node's name: the part after the `@`, which is how the nodes of
  a cluster reach each other already.

  The description is made on the owning node (`here/0`) and travels with the
  sender's share, so a load node needs no settings of its own for the ports.
  """

  alias Alternera.Proxy.HttpProxyServer

  @type t :: %{
          node: node(),
          host: String.t(),
          forward_port: :inet.port_number(),
          reverse_tls_port: :inet.port_number() | nil,
          reverse_http_port: :inet.port_number() | nil
        }

  @loopback "127.0.0.1"

  @doc "This node's doors, as a sender on this node reaches them."
  @spec here() :: t()
  def here do
    reverse = Application.get_env(:alternera, :reverse_proxy, [])

    %{
      node: node(),
      host: @loopback,
      forward_port: HttpProxyServer.bound_port(),
      reverse_tls_port: Keyword.get(reverse, :tls_port),
      reverse_http_port: Keyword.get(reverse, :http_port)
    }
  end

  @doc "`door` as a sender on `sender_node` reaches it."
  @spec seen_from(t(), node()) :: t()
  def seen_from(%{node: node} = door, sender_node) when node == sender_node, do: door
  def seen_from(door, _sender_node), do: %{door | host: address(door.node)}

  @doc "Whether this node can look up the door's host: `:ok`, or the reason it cannot."
  @spec resolve(t()) :: :ok | {:error, :inet.posix()}
  def resolve(%{host: host}) do
    name = String.to_charlist(host)

    with {:error, _reason} <- :inet.getaddr(name, :inet),
         {:error, reason} <- :inet.getaddr(name, :inet6) do
      {:error, reason}
    else
      {:ok, _address} -> :ok
    end
  end

  @doc "The address in a node's name, or loopback for a node without one."
  @spec address(node()) :: String.t()
  def address(node) do
    case node |> Atom.to_string() |> String.split("@", parts: 2) do
      [_name, host] when host != "" -> host
      _nameless -> @loopback
    end
  end
end
