defmodule Alternera.Testing.Simulator.PortableTest do
  use ExUnit.Case, async: true

  alias Alternera.HostPattern
  alias Alternera.Testing.Simulator.Door
  alias Alternera.Testing.Simulator.Portable

  describe "revive/1" do
    test "compiles every regular expression again, wherever it sits" do
      {:ok, pattern} = HostPattern.parse("api-*.example.com")
      term = %{rules: [%{host: pattern, id: "r1"}], rest: {:any, ~r/^a+$/i}, at: ~D[2026-12-28]}

      # As it arrives from another node: the compiled form is not there.
      revived = term |> :erlang.term_to_binary() |> :erlang.binary_to_term() |> Portable.revive()

      assert %{rules: [%{host: host, id: "r1"}], rest: {:any, regex}, at: ~D[2026-12-28]} =
               revived

      assert HostPattern.match?(host, "api-7.example.com")
      refute HostPattern.match?(host, "www.example.com")
      assert Regex.match?(regex, "AAA")
      assert regex.opts == ~r/^a+$/i.opts
    end

    test "leaves a term without one as it is" do
      term = %{a: [1, "two", {:three, nil}], b: MapSet.new([1]), c: {}}
      assert Portable.revive(term) == term
    end
  end

  describe "Door" do
    test "a sender on the door's node goes to loopback, another to the node's address" do
      door = %{
        node: :"alternera_server@10.0.0.5",
        host: "127.0.0.1",
        forward_port: 8888,
        reverse_tls_port: 8443,
        reverse_http_port: 8080
      }

      assert Door.seen_from(door, :"alternera_server@10.0.0.5") == door
      assert %{host: "10.0.0.5", forward_port: 8888} = Door.seen_from(door, :"load@10.0.0.9")
      assert Door.address(:nonode) == "127.0.0.1"
      assert Door.here().node == node()
    end
  end
end
