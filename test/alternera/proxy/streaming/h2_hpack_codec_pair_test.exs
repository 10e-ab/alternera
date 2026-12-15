defmodule Alternera.Proxy.Streaming.H2HpackCodecPairTest do
  @moduledoc """
  TDD Phase 3.2 (T009) — failing-first tests for the streaming H2 HPACK codec pair.

  Adapted from `test/alternera/proxy/h2_hpack_codec_pair_test.exs` onto
  the new `Streaming.*` namespace.

  Contract: `specs/023-streaming-proxy/contracts/h2-codec.md` — four HPACK
  states (inbound/outbound × encoder/decoder); encode preserves header list
  ORDER (call with list, not map); independent dynamic tables.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H2HpackCodecPair

  @default_table 4096

  defp pair, do: H2HpackCodecPair.new(@default_table, @default_table)

  defp paired_decoder(_encoder_codec) do
    H2HpackCodecPair.new(@default_table, @default_table)
  end

  describe "decode/2" do
    test "decodes the static-table example from RFC 7541 Appendix C.2.4 ('GET /')" do
      block = <<0x82, 0x86, 0x84>>

      assert {:ok, headers, _state} = H2HpackCodecPair.decode(pair(), block)

      assert headers == [
               {":method", "GET"},
               {":scheme", "http"},
               {":path", "/"}
             ]
    end

    test "an INDEXED static-table entry with an empty value decodes as \"\", not nil (F17)" do
      # 0x82 = static index 2 (:method GET), 0xba = index 58 (user-agent, empty
      # value), 0x81 = index 1 (:authority, empty value). HPAX hands both empty
      # ones back as `nil`; the H2->H1 translator builds the H1 head as iodata
      # and raised on them ("not an iodata term"), which the rescue turned into
      # a refused stream. h2spec `generic/5/1` is exactly this block.
      assert {:ok, headers, _state} = H2HpackCodecPair.decode(pair(), <<0x82, 0xBA, 0x81>>)

      assert headers == [
               {":method", "GET"},
               {"user-agent", ""},
               {":authority", ""}
             ]

      assert Enum.all?(headers, fn {_k, v} -> is_binary(v) end)
    end

    test "malformed Huffman returns an error tuple instead of raising (F18)" do
      # The three shapes h2spec `hpack/5.2` sends. Up to hpax 1.0.x HPAX
      # returned `{:error, _}` for a bad index, an over-limit table-size update
      # and Huffman padding that is not all ones, but RAISED on the other two.
      # The unrescued raise closed the whole connection (every multiplexed
      # stream) with no GOAWAY. The suite could not see it: a closed connection
      # satisfies its "GOAWAY(COMPRESSION_ERROR) / Connection closed" check.
      # hpax 1.1.0 returns `{:error, {:protocol_error, :invalid_huffman_encoding}}`
      # for all three itself; the wrapper's rescue stays as a backstop and tags
      # anything it catches `:compression_error`. Every caller turns either
      # shape into a connection error of type COMPRESSION_ERROR (RFC 9113 §4.3),
      # so the assertion is on the tuple, not the tag.
      malformed = [
        # padding longer than 7 bits
        <<0x40, 0x01, 0x61, 0x83, 0xFF, 0xFF, 0xFF>>,
        # the EOS symbol encoded explicitly
        <<0x40, 0x01, 0x61, 0x84, 0xFF, 0xFF, 0xFF, 0xFF>>,
        # padding that is not all ones
        <<0x40, 0x01, 0x61, 0x81, 0x00>>
      ]

      for block <- malformed do
        assert {:error, {tag, _detail}} = H2HpackCodecPair.decode(pair(), block)
        assert tag in [:protocol_error, :compression_error]
      end
    end

    test "preserves header field byte values verbatim (no normalization)" do
      raw_value = "abc; q=0.5, def"
      headers = [{":method", "POST"}, {"x-custom", raw_value}]

      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, decoded, _dec} = H2HpackCodecPair.decode(pair(), block)

      assert {"x-custom", ^raw_value} = List.keyfind(decoded, "x-custom", 0)
    end
  end

  # The holder's upstream encoder is shared by every client of a tenant that
  # reaches one origin: a stored credential was sent as one index byte the
  # next time anyone sent the same value, which the frame size gives away.
  describe "encode/2 — credentials are never indexed" do
    test "a repeated credential is sent as a literal each time and stays out of the table" do
      headers = [
        {":method", "GET"},
        {":authority", "api.example"},
        {"authorization", "Bearer s3cret-value"},
        {"cookie", "sid=abc123"},
        {"x-api-key", "k-123456"},
        {"x-session-id", "sess-1"},
        {"accept", "application/json"}
      ]

      {:ok, first, enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, second, enc} = H2HpackCodecPair.encode(enc, headers)

      stored = for {name, value} <- enc.encoder.entries, do: name <> ": " <> value
      assert "accept: application/json" in stored
      assert ":authority: api.example" in stored

      for name <- ~w(authorization cookie x-api-key x-session-id) do
        refute Enum.any?(stored, &String.starts_with?(&1, name <> ":")), "#{name} was stored"
      end

      # What was stored is an index byte the second time; the credentials are
      # their whole value again.
      assert byte_size(second) < byte_size(first)

      credentials = Enum.filter(headers, fn {name, _} -> H2HpackCodecPair.never_index?(name) end)
      # The first block also carries the encoder's table size update
      # (`new_encoder/1` resizes it), so the second and third are compared.
      {:ok, _alone_first, alone_enc} = H2HpackCodecPair.encode(pair(), credentials)
      {:ok, alone_second, alone_enc} = H2HpackCodecPair.encode(alone_enc, credentials)
      {:ok, alone_third, _} = H2HpackCodecPair.encode(alone_enc, credentials)
      assert byte_size(alone_third) == byte_size(alone_second)

      # A peer's decoder sees the "never indexed" representation (RFC 7541
      # §6.2.3) and reads the list unchanged.
      {:ok, decoded, _} = H2HpackCodecPair.decode(pair(), first)
      assert decoded == headers
    end

    test "pseudo-headers and ordinary headers are indexed" do
      refute H2HpackCodecPair.never_index?(":authority")
      refute H2HpackCodecPair.never_index?("accept")
      refute H2HpackCodecPair.never_index?("content-type")
      assert H2HpackCodecPair.never_index?("proxy-authorization")
      assert H2HpackCodecPair.never_index?("set-cookie")
      assert H2HpackCodecPair.never_index?("x-auth-token")
    end
  end

  describe "encode/2 — list, not map" do
    test "encode preserves header list ORDER end-to-end" do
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

    test "encode coerces a nil header value to \"\" instead of crashing HPAX" do
      # Regression: a nil value (e.g. a valueless `access-control-allow-origin`)
      # raised FunctionClauseError in HPAX.encode_headers/3, crashing the whole
      # H2 connection (every multiplexed stream).
      headers = [
        {":status", "200"},
        {"access-control-allow-origin", nil},
        {"content-length", "0"}
      ]

      {:ok, block, _enc} = H2HpackCodecPair.encode(pair(), headers)
      {:ok, decoded, _dec} = H2HpackCodecPair.decode(paired_decoder(pair()), block)

      assert decoded == [
               {":status", "200"},
               {"access-control-allow-origin", ""},
               {"content-length", "0"}
             ]
    end
  end

  describe "independent dynamic tables (inbound vs outbound)" do
    test "evolving the inbound encoder does NOT affect the outbound encoder" do
      # The codec pair maintains 4 HPACK contexts. Encoding seed headers via
      # the inbound side must not change what the outbound side produces.
      seed = [{":method", "POST"}, {"x-trace", String.duplicate("z", 100)}]
      headers = [{":method", "GET"}, {"x-trace", String.duplicate("z", 100)}]

      pair1 = pair()
      pair2 = pair()

      {:ok, block1, pair1} = H2HpackCodecPair.encode(pair1, seed)
      {:ok, block_after_seed, _pair1} = H2HpackCodecPair.encode(pair1, headers)
      {:ok, block_fresh, _pair2} = H2HpackCodecPair.encode(pair2, headers)

      # HPACK decoders are stateful: a decoder must process every block the
      # encoder emitted, IN ORDER, to track the encoder's evolving dynamic
      # table. `block_after_seed` references dynamic-table entries added while
      # encoding `seed`, so its paired decoder must first decode `block1`.
      dec1 = paired_decoder(pair1)
      {:ok, _seed_decoded, dec1} = H2HpackCodecPair.decode(dec1, block1)
      assert {:ok, decoded_a, _} = H2HpackCodecPair.decode(dec1, block_after_seed)

      # pair2 is a fresh, independent encoder; its single block decodes against
      # a fresh paired decoder. The decoded view must be identical regardless of
      # the differing wire bytes/table state between the two pairs (faithfulness).
      assert {:ok, decoded_b, _} = H2HpackCodecPair.decode(paired_decoder(pair2), block_fresh)
      assert decoded_a == headers
      assert decoded_b == headers
    end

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
    test "shrinking :header_table_size shrinks the ENCODER dynamic table per RFC 7541 §6.3" do
      state = pair()
      seed = [{":method", "POST"}, {"x-large-token", String.duplicate("a", 200)}]
      {:ok, _block, state} = H2HpackCodecPair.encode(state, seed)

      shrunken = H2HpackCodecPair.apply_settings(state, %{header_table_size: 256})

      assert shrunken.encoder.protocol_max_table_size == 256

      headers = [{":method", "GET"}, {"x-tenant", "beta"}]
      {:ok, block, shrunken_after} = H2HpackCodecPair.encode(shrunken, headers)
      assert is_binary(block)

      {:ok, decoded, _dec} = H2HpackCodecPair.decode(shrunken_after, block)
      assert decoded == headers
    end

    # The peer's value is the most its decoder will keep, not what our
    # encoder has to keep for it: a table is memory on our side of every
    # connection, so it stops at a ceiling of our own.
    test "the encoder's table stops at 64 KiB however much the peer allows" do
      huge = H2HpackCodecPair.apply_settings(pair(), %{header_table_size: 4_000_000_000})

      assert huge.encoder.protocol_max_table_size == 65_536
      assert huge.encoder.max_table_size == 65_536

      # What it encodes with that table decodes on the peer's side: the
      # block opens with the size update to 64 KiB, which a decoder that
      # offered more accepts.
      peer = H2HpackCodecPair.new(1_048_576, @default_table)
      headers = [{":method", "GET"}, {"x-tenant", "beta"}]
      {:ok, block, _huge} = H2HpackCodecPair.encode(huge, headers)
      assert {:ok, ^headers, _} = H2HpackCodecPair.decode(peer, block)

      # A size inside the ceiling is taken as it is: the table itself grows
      # from the 4096 it starts at, not only the limit it records.
      assert pair().encoder.max_table_size == @default_table
      modest = H2HpackCodecPair.apply_settings(pair(), %{header_table_size: 8_192})
      assert modest.encoder.protocol_max_table_size == 8_192
      assert modest.encoder.max_table_size == 8_192
    end

    test "does NOT resize the decoder (peer header_table_size bounds our encoder only)" do
      # The peer's SETTINGS_HEADER_TABLE_SIZE constrains what WE encode; our
      # decoder's max is what WE advertised (4096). Shrinking the decoder here
      # would make us fail-decode a compliant peer that uses dynamic-table
      # entries up to 4096 → spurious GOAWAY(COMPRESSION_ERROR).
      shrunken = H2HpackCodecPair.apply_settings(pair(), %{header_table_size: 0})

      assert shrunken.decoder.protocol_max_table_size == @default_table
      assert shrunken.decoder.max_table_size == @default_table
      assert shrunken.encoder.protocol_max_table_size == 0
    end

    test "a peer advertising header_table_size: 0 still lets us decode its full-table HEADERS" do
      # Simulate: peer (their encoder) keeps using a 4096 table and references a
      # dynamic entry; our decoder (advertised 4096) must still decode it after
      # we processed their SETTINGS(header_table_size: 0).
      our_side = H2HpackCodecPair.apply_settings(pair(), %{header_table_size: 0})

      peer_encoder = pair()
      seed = [{":method", "POST"}, {"x-trace", String.duplicate("z", 100)}]
      {:ok, block1, peer_encoder} = H2HpackCodecPair.encode(peer_encoder, seed)
      # second block references the dynamic-table entry added by the first
      {:ok, block2, _peer_encoder} = H2HpackCodecPair.encode(peer_encoder, seed)

      {:ok, _d1, our_side} = H2HpackCodecPair.decode(our_side, block1)
      assert {:ok, decoded2, _} = H2HpackCodecPair.decode(our_side, block2)
      assert decoded2 == seed
    end
  end

  describe "decode/2 — header list size" do
    # RFC 9113 §6.5.2: name length + value length + 32 per field.
    defp list_size(headers),
      do: Enum.reduce(headers, 0, fn {k, v}, acc -> acc + byte_size(k) + byte_size(v) + 32 end)

    test "the limit is 64 KiB, as on the HTTP/1.1 head" do
      assert H2HpackCodecPair.max_header_list_size() == 65_536
    end

    test "a list at the limit decodes, in order" do
      filler = for n <- 1..15, do: {"x-filler-#{n}", String.duplicate("v", 4_000)}
      room = H2HpackCodecPair.max_header_list_size() - list_size(filler) - 32 - 6
      headers = filler ++ [{"x-last", String.duplicate("z", room)}]
      assert list_size(headers) == H2HpackCodecPair.max_header_list_size()

      {:ok, block, _} = H2HpackCodecPair.encode(pair(), headers)

      assert {:ok, ^headers, _state} = H2HpackCodecPair.decode(pair(), block)
    end

    test "a list one byte over the limit is refused" do
      filler = for n <- 1..15, do: {"x-filler-#{n}", String.duplicate("v", 4_000)}
      room = H2HpackCodecPair.max_header_list_size() - list_size(filler) - 32 - 6
      headers = filler ++ [{"x-last", String.duplicate("z", room + 1)}]

      {:ok, block, _} = H2HpackCodecPair.encode(pair(), headers)

      assert {:error, {:header_list_too_large, 65_536}} =
               H2HpackCodecPair.decode(pair(), block)
    end

    test "a small block that repeats one field past the limit is refused" do
      # The encoder turns every repeat into a one-byte reference, so the
      # block stays small while the list it stands for does not.
      headers = List.duplicate({"x-repeated", String.duplicate("v", 3_000)}, 30)

      {:ok, block, _} = H2HpackCodecPair.encode(pair(), headers)
      assert byte_size(block) < 4_096

      assert {:error, {:header_list_too_large, 65_536}} =
               H2HpackCodecPair.decode(pair(), block)
    end

    test "error_code/1 tells the two failures apart" do
      assert H2HpackCodecPair.error_code({:header_list_too_large, 65_536}) == 0xB
      assert H2HpackCodecPair.error_code({:protocol_error, :invalid_huffman_encoding}) == 0x9
    end
  end
end
