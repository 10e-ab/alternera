defmodule Alternera.Testing.Simulator.DoorTest do
  use ExUnit.Case, async: true

  alias Alternera.Testing.Simulator.Door

  @door %{node: :"proxy@10.0.0.5", host: "127.0.0.1", forward_port: 8888}

  test "a door is reached on loopback from its own node, by the node's host from another" do
    assert Door.seen_from(@door, :"proxy@10.0.0.5").host == "127.0.0.1"
    assert Door.seen_from(@door, :"load@10.0.0.6").host == "10.0.0.5"
    assert Door.address(:nonode) == "127.0.0.1"
  end

  test "a host this node cannot look up is told apart from one it can" do
    here = %{@door | node: node()}

    assert Door.resolve(here) == :ok
    assert Door.resolve(%{here | host: "localhost"}) == :ok
    assert {:error, _reason} = Door.resolve(%{here | host: "no-such-host.invalid"})
  end

  test "a load node connects from its interfaces' addresses, loopback left out" do
    assert Door.addresses([]) == []

    {:ok, interfaces} = :inet.getifaddrs()
    addresses = Door.addresses([node()])

    for {_name, options} <- interfaces, {:addr, address} <- options do
      loopback? = match?({127, _, _, _}, address) or address == {0, 0, 0, 0, 0, 0, 0, 1}
      assert address in addresses == not loopback?
    end

    # A node that does not answer is known by the address in its name alone.
    assert Door.addresses([:"gone@192.0.2.7"]) |> Enum.reject(&(tuple_size(&1) == 8)) ==
             [{192, 0, 2, 7}]
  end

  test "loopback is the door's host only between nodes named after the same host" do
    door = %{@door | node: :"proxy@127.0.0.1"}

    assert Door.resolve(Door.seen_from(door, :"load@127.0.0.1"), :"load@127.0.0.1") == :ok

    assert Door.resolve(Door.seen_from(door, :"load@10.0.0.6"), :"load@10.0.0.6") ==
             {:error, :loopback_of_another_machine}
  end
end
