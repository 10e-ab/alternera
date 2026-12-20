defmodule Alternera.SSL.KeyExchangeTest do
  @moduledoc """
  How a connection's key-exchange group is named and classified. The names
  come from two places, OTP's atoms (terminated legs) and the registry's ids
  (a ServerHello the passthrough tunnel reads), and must agree, since a
  filter and the Monitor's pill read the stored name.
  """
  use ExUnit.Case, async: true

  alias Alternera.SSL.KeyExchange

  describe "name/1" do
    test "names OTP's atoms and the registry's ids the same way" do
      assert KeyExchange.name(:x25519mlkem768) == "X25519MLKEM768"
      assert KeyExchange.name(0x11EC) == "X25519MLKEM768"
      assert KeyExchange.name(:secp384r1mlkem1024) == KeyExchange.name(0x11ED)
      assert KeyExchange.name(:mlkem768) == KeyExchange.name(0x0201)
      assert KeyExchange.name(:x25519) == KeyExchange.name(0x001D)
      assert KeyExchange.name(:secp256r1) == KeyExchange.name(0x0017)
    end

    test "names every group this runtime can negotiate" do
      for group <- :ssl.groups() do
        assert is_binary(KeyExchange.name(group)), "no name for #{inspect(group)}"
      end
    end

    test "says nothing for no group, and names an unknown id by its value" do
      assert KeyExchange.name(nil) == nil
      assert KeyExchange.name(:undefined) == nil
      assert KeyExchange.name(0x2A2A) == "0x2A2A"
    end
  end

  describe "post_quantum?/1" do
    test "is true for every group with ML-KEM, hybrid or alone, and the Kyber draft" do
      for group <- ["X25519MLKEM768", "SecP256r1MLKEM768", "SecP384r1MLKEM1024", "MLKEM1024"] do
        assert KeyExchange.post_quantum?(group), group
      end

      assert KeyExchange.post_quantum?(0x6399)
      assert KeyExchange.post_quantum?(:x25519mlkem768)
    end

    test "is false for the classical groups and for nothing" do
      for group <- ["x25519", "x448", "secp256r1", "ffdhe2048", nil] do
        refute KeyExchange.post_quantum?(group), inspect(group)
      end
    end

    test "this runtime offers a post-quantum group first by default" do
      assert [first | _] = :ssl.groups(:default)
      assert KeyExchange.post_quantum?(first)
    end
  end

  describe "offers_post_quantum?/1" do
    test "reads a client's offer, and knows nothing without one" do
      assert KeyExchange.offers_post_quantum?([:x25519mlkem768, :x25519])
      assert KeyExchange.offers_post_quantum?([0x001D, 0x11EC])
      refute KeyExchange.offers_post_quantum?([:x25519, :secp256r1])
      assert KeyExchange.offers_post_quantum?([]) == nil
      assert KeyExchange.offers_post_quantum?(nil) == nil
    end

    test "reads a TLS 1.2 hello's curve OIDs as classical, without crashing" do
      # What the reverse listener sees from a TLS 1.2-only client.
      assert KeyExchange.offers_post_quantum?([{1, 2, 840, 10_045, 3, 1, 7}]) == false
      assert KeyExchange.name({1, 2, 840, 10_045, 3, 1, 7}) == nil
    end
  end

  describe "kind/2" do
    test "post-quantum, classical, TLS 1.2 or nothing, in both version spellings" do
      assert KeyExchange.kind("TLS 1.3", "X25519MLKEM768") == :post_quantum
      assert KeyExchange.kind("TLSv1.3", "X25519MLKEM768") == :post_quantum
      assert KeyExchange.kind("TLS 1.3", "x25519") == :classical
      assert KeyExchange.kind("TLSv1.3", "secp256r1") == :classical
      assert KeyExchange.kind("TLS 1.2", "secp256r1") == :tls12
      assert KeyExchange.kind("TLSv1.2", nil) == :tls12
      assert KeyExchange.kind(nil, nil) == nil
    end

    test "claims nothing for a TLS 1.3 row that recorded no group" do
      assert KeyExchange.kind("TLS 1.3", nil) == nil
      assert KeyExchange.kind("TLSv1.3", "") == nil
    end
  end

  describe "offered_names/1" do
    test "names a socket's own list, OTP's default record, and nothing else" do
      assert KeyExchange.offered_names([:x25519mlkem768, :x25519]) == ["X25519MLKEM768", "x25519"]

      assert KeyExchange.offered_names({:supported_groups, [:x25519, :secp256r1]}) ==
               ["x25519", "secp256r1"]

      assert KeyExchange.offered_names(nil) == nil
      assert KeyExchange.offered_names([]) == nil
      # A TLS 1.2 curve list: OIDs, no group to name.
      assert KeyExchange.offered_names([{1, 2, 840, 10_045, 3, 1, 7}]) == nil
    end

    # What the connectors read from a dialed socket: the groups its hello
    # carried, the dial's own list or, without one, OTP's default.
    test "reads what a dialed socket offered, best first" do
      port = serve()

      assert offered_by_dial(port, supported_groups: [:x25519, :secp256r1]) ==
               ["x25519", "secp256r1"]

      assert offered_by_dial(port, []) == Enum.map(:ssl.groups(:default), &KeyExchange.name/1)
    end
  end

  defp offered_by_dial(port, opts) do
    {:ok, socket} =
      :ssl.connect(~c"localhost", port, [verify: :verify_none, active: false] ++ opts, 5_000)

    {:ok, info} = :ssl.connection_information(socket, [:supported_groups])
    :ssl.close(socket)
    KeyExchange.offered_names(info[:supported_groups])
  end

  # A TLS 1.3 server that accepts two handshakes and keeps each open briefly.
  defp serve do
    %{server_config: server_config} =
      :public_key.pkix_test_data(%{
        server_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        },
        client_chain: %{
          root: [{:key, {:rsa, 2048, 65_537}}],
          peer: [{:key, {:rsa, 2048, 65_537}}]
        }
      })

    server_opts = Keyword.take(server_config, [:cert, :key, :cacerts])
    {:ok, listen} = :ssl.listen(0, server_opts ++ [active: false, reuseaddr: true])
    {:ok, {_, port}} = :ssl.sockname(listen)

    test_pid = self()

    spawn_link(fn ->
      for _ <- 1..2 do
        {:ok, socket} = :ssl.transport_accept(listen, 5_000)
        {:ok, _} = :ssl.handshake(socket, 5_000)
      end

      ref = Process.monitor(test_pid)
      receive do: ({:DOWN, ^ref, _, _, _} -> :ok)
    end)

    port
  end
end
