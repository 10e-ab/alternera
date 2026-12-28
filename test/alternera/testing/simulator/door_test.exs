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

  test "loopback is the door's host only between nodes named after the same host" do
    door = %{@door | node: :"proxy@127.0.0.1"}

    assert Door.resolve(Door.seen_from(door, :"load@127.0.0.1"), :"load@127.0.0.1") == :ok

    assert Door.resolve(Door.seen_from(door, :"load@10.0.0.6"), :"load@10.0.0.6") ==
             {:error, :loopback_of_another_machine}
  end
end
