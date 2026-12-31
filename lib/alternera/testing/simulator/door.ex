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

  require Logger

  alias Alternera.Proxy.HttpProxyServer

  @type t :: %{
          node: node(),
          host: String.t(),
          forward_port: :inet.port_number(),
          reverse_tls_port: :inet.port_number() | nil,
          reverse_http_port: :inet.port_number() | nil
        }

  @loopback "127.0.0.1"
  @cluster_timeout_ms 5_000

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

  @doc """
  Whether a sender on `sender_node` (this node) can find the door's host:
  `:ok`, or the reason it cannot. A host that is this machine's loopback is
  the door's only when both nodes are named after the same host; from any
  other machine it would lead to the sender's own.
  """
  @spec resolve(t(), node()) :: :ok | {:error, :inet.posix() | :loopback_of_another_machine}
  def resolve(%{host: host, node: door_node}, sender_node \\ node()) do
    name = String.to_charlist(host)

    with {:error, _reason} <- :inet.getaddr(name, :inet),
         {:error, reason} <- :inet.getaddr(name, :inet6) do
      {:error, reason}
    else
      {:ok, found} ->
        if loopback?(found) and address(door_node) != address(sender_node),
          do: {:error, :loopback_of_another_machine},
          else: :ok
    end
  end

  @doc """
  The addresses the nodes `nodes` may connect from: what each one's name
  leads to from here, and the addresses of its own network interfaces. Not
  one that an address translation between the nodes gives it: the door
  refuses such a load node (`InternalAuth.consume/2`).
  """
  @spec addresses([node()]) :: [:inet.ip_address()]
  def addresses([]), do: []

  def addresses(nodes) do
    own = :erpc.multicall(nodes, :inet, :getifaddrs, [], @cluster_timeout_ms)

    nodes
    |> Enum.zip(own)
    |> Enum.flat_map(fn {node, answer} -> named(node) ++ interfaces(node, answer) end)
    |> Enum.uniq()
    |> Enum.reject(&loopback?/1)
  end

  defp named(node) do
    name = node |> address() |> String.to_charlist()

    for family <- [:inet, :inet6],
        {:ok, found} <- [:inet.getaddrs(name, family)],
        address <- found,
        do: address
  end

  defp interfaces(_node, {:ok, {:ok, interfaces}}),
    do: for({_name, options} <- interfaces, {:addr, address} <- options, do: address)

  defp interfaces(node, failed) do
    Logger.warning(
      "[Simulator] The addresses of load node #{node} could not be read; its login is good " <>
        "from the address in its name only: #{inspect(failed)}"
    )

    []
  end

  defp loopback?({127, _, _, _}), do: true
  defp loopback?({0, 0, 0, 0, 0, 0, 0, 1}), do: true
  defp loopback?(_address), do: false

  # A node without distribution is `nonode@nohost`, whose "nohost" no resolver
  # knows. It has no other node to send from, so a sender on it takes the
  # door as it is (`seen_from/2`), and `resolve/2` would refuse the name.
  @doc "The address in a node's name, or loopback for a node without one."
  @spec address(node()) :: String.t()
  def address(node) do
    case node |> Atom.to_string() |> String.split("@", parts: 2) do
      [_name, host] when host != "" -> host
      _nameless -> @loopback
    end
  end
end
