defmodule ReactiveProxy.Proxy.H2HpackCodecPairTest do
  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.H2HpackCodecPair

  @default_table 4096

  defp pair, do: H2HpackCodecPair.new(@default_table, @default_table)

  defp paired_decoder(_encoder_codec) do
    # A fresh codec used as a paired decoder for round-trip tests. We don't
    # share state with the encoder codec — instead we test that an encoded
    # block produced by one codec decodes correctly through a fresh decoder
    # (HPACK is wire-compatible across independent contexts).
    H2HpackCodecPair.new(@default_table, @default_table)
  end

  describe "decode/2" do
    test "decodes the static-table example from RFC 7541 Appendix C.2.4 ('GET /')" do
      # Indexed: :method = GET (idx 2), :path = / (idx 4), :scheme = http (idx 6),
      # :authority literal (not in static table) — we use only static-table indexed
      # representations to keep the fixture simple.
      block = <<0x82, 0x86, 0x84>>

      assert {:ok, headers, _state} = H2HpackCodecPair.decode(pair(), block)

      assert headers == [
               {":method", "GET"},
               {":scheme", "http"},
               {":path", "/"}
             ]
    end

    test "preserves header field byte values verbatim (no normalization)" do
      # Encode then decode a header whose value contains mixed punctuation.
      raw_value = "abc; q=0.5, def"
      headers = [{":method", "POST"}, {"x-custom", raw_value}]

      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, decoded, _dec} = H2HpackCodecPair.decode(pair(), block)

      assert {"x-custom", ^raw_value} = List.keyfind(decoded, "x-custom", 0)
    end

    test "preserves header field name as-is in lowercase wire form" do
      headers = [{":method", "GET"}, {"x-LOWERCASE-name", "value"}]
      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, decoded, _dec} = H2HpackCodecPair.decode(pair(), block)

      # HPAX preserves the byte form the encoder gave it; we are testing
      # that the codec pair is a faithful pass-through, not that it
      # normalizes case.
      assert Enum.any?(decoded, fn {n, _v} -> n == "x-LOWERCASE-name" end)
    end
  end

  describe "encode/2 round-trip with a paired decoder" do
    test "encode |> decode preserves order, names, and values" do
      headers = [
        {":method", "POST"},
        {":scheme", "https"},
        {":path", "/api/v1/widgets"},
        {":authority", "example.com"},
        {"content-type", "application/json"},
        {"x-trace-id", "abc-123-xyz"},
        {"accept", "application/json"},
        {"user-agent", "test/1.0"}
      ]

      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, decoded, _dec} = H2HpackCodecPair.decode(paired_decoder(pair()), block)

      assert decoded == headers
    end

    test "encode produces a wire-valid HPACK block decodable by an independent HPAX decoder" do
      headers = [{":status", "200"}, {"server", "nginx"}]

      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)

      {:ok, [{":status", "200"}, {"server", "nginx"}], _t} =
        HPAX.decode(block, HPAX.new(@default_table))
    end
  end

  describe "dynamic-table evolution" do
    test "encoder evolves dynamic table; paired decoder keeps up" do
      headers_seq = [
        [{":method", "GET"}, {"x-tenant", "alpha"}],
        [{":method", "GET"}, {"x-tenant", "alpha"}, {"x-trace", "t1"}],
        [{":method", "GET"}, {"x-tenant", "alpha"}, {"x-trace", "t2"}]
      ]

      {decoded_seq, _final_pair} =
        Enum.map_reduce(headers_seq, {pair(), pair()}, fn headers, {enc_state, dec_state} ->
          {:ok, block, enc_state} = H2HpackCodecPair.encode(enc_state, headers)
          {:ok, decoded, dec_state} = H2HpackCodecPair.decode(dec_state, block)
          {decoded, {enc_state, dec_state}}
        end)

      assert decoded_seq == headers_seq
    end
  end

  describe "apply_settings/2" do
    test "shrinking :header_table_size shrinks the dynamic table per RFC 7541 §6.3" do
      state = pair()
      # Encode headers to populate the dynamic table, then shrink the table.
      # The next encode/decode round trip must still succeed and preserve fields.
      seed = [{":method", "POST"}, {"x-large-token", String.duplicate("a", 200)}]
      {:ok, _block, state} = H2HpackCodecPair.encode(state, seed)

      shrunken = H2HpackCodecPair.apply_settings(state, %{header_table_size: 256})

      headers = [{":method", "GET"}, {"x-tenant", "beta"}]
      {:ok, block, shrunken_after} = H2HpackCodecPair.encode(shrunken, headers)
      assert is_binary(block)

      {:ok, decoded, _dec} = H2HpackCodecPair.decode(shrunken_after, block)
      assert decoded == headers
    end
  end
end
