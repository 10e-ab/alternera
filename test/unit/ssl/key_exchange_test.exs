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
end
