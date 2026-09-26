defmodule ReactiveProxy.Proxy.Streaming.H2HpackCodecPair do
  @moduledoc """
  Holds an HPAX decoder + encoder for one hop of the streaming HTTP/2 path
  (e.g. inbound side: decode client HEADERS, encode response HEADERS sent
  toward the client).

  `decode/2` MUST preserve header field order and return names/values in their
  wire byte forms. `encode/2` MUST emit a wire-valid HPACK block whose decode
  produces the input list verbatim — fidelity is at the field layer, not the
  wire HPACK layer (HPAX picks Huffman/static-table/dynamic-table choices).

  Used one instance per hop by `H2HolderCodec` (inbound) and
  `H2ConnectionHolder` (outbound).
  """

  require Logger

  defstruct [:decoder, :encoder]

  @type t :: %__MODULE__{
          decoder: HPAX.Table.t(),
          encoder: HPAX.Table.t()
        }

  @spec new(pos_integer, pos_integer) :: t()
  def new(decoder_table_size, encoder_table_size)
      when is_integer(decoder_table_size) and decoder_table_size > 0 and
             is_integer(encoder_table_size) and encoder_table_size > 0 do
    %__MODULE__{
      decoder: HPAX.new(decoder_table_size),
      encoder: HPAX.new(encoder_table_size)
    }
  end

  @spec decode(t(), binary()) ::
          {:ok, [{binary(), binary()}], t()} | {:error, term()}
  def decode(%__MODULE__{} = state, header_block) when is_binary(header_block) do
    case HPAX.decode(header_block, state.decoder) do
      {:ok, headers, new_decoder} ->
        {:ok, normalize_decoded_values(headers), %{state | decoder: new_decoder}}

      {:error, _} = error ->
        error
    end
  rescue
    # Up to hpax 1.0.x `HPAX.decode/2` returned `{:error, _}` for a bad index
    # or an over-limit dynamic-table size update, but RAISED on malformed
    # Huffman (`FunctionClauseError` in `HPAX.Huffman.decode/1` — h2spec
    # `hpack/5.2` sends exactly this: over-long padding, padding that is not
    # all ones, an encoded EOS symbol). Unrescued, the exception unwound
    # through the codec's `step/1` catch-all and closed the connection — every
    # multiplexed stream on it, with no GOAWAY. hpax 1.1.0 returns
    # `{:error, {:protocol_error, :invalid_huffman_encoding}}` for those too,
    # so this rescue is a backstop for whatever the library still raises on.
    # RFC 9113 §4.3: an HPACK processing error is a CONNECTION error of type
    # COMPRESSION_ERROR, which the callers' `{:error, reason}` branch sends for
    # either shape.
    e ->
      Logger.warning("[H2HpackCodecPair] HPACK decode raised: #{Exception.message(e)}")
      {:error, {:compression_error, Exception.message(e)}}
  catch
    kind, reason ->
      Logger.warning("[H2HpackCodecPair] HPACK decode threw: #{inspect({kind, reason})}")
      {:error, {:compression_error, {kind, reason}}}
  end

  # `HPAX.decode/2` up to 1.0.x returned `nil` — not `""` — as the value of a
  # static-table entry that has an empty value (index 1 `:authority`, index 58
  # `user-agent`, …) when the client sends it in INDEXED form; 1.1.0 returns
  # `""` and the all-binary fast path below makes this a no-op. Nothing forbids
  # that: any encoder that finds a static match for name *and* value may use
  # it. Downstream every consumer treats a header value as iodata, so the
  # `nil` raised in the H2→H1 translator ("not an iodata term"), which the
  # translator's rescue turned into a refused stream (h2spec `generic/5/1`).
  # The literal form of the same header (`{"user-agent", ""}`) was served
  # normally — normalise so both forms mean what the wire meant.
  defp normalize_decoded_values(headers) do
    if Enum.all?(headers, fn {_k, v} -> is_binary(v) end) do
      headers
    else
      Enum.map(headers, fn
        {k, nil} -> {k, ""}
        kv -> kv
      end)
    end
  end

  # `HPAX.encode/3` returns `{iodata, encoder}` — it never returns an error
  # tuple (it raises on truly unencodable input rather than returning one), so
  # `encode/2` is total on the `{:ok, ...}` shape. The spec reflects that: a
  # `{:error, _}` clause at a call site would be dead code (and the type
  # checker flags it as such).
  @spec encode(t(), [{binary(), term()}]) :: {:ok, binary(), t()}
  def encode(%__MODULE__{} = state, headers) when is_list(headers) do
    {iodata, new_encoder} = HPAX.encode(:store, coerce_binary_values(headers), state.encoder)
    {:ok, IO.iodata_to_binary(iodata), %{state | encoder: new_encoder}}
  end

  # `HPAX.encode/3` has NO function clause for a non-binary header name OR value
  # — a single `nil` value (e.g. an upstream that emits a valueless
  # `access-control-allow-origin`, whose value is nil/non-binary for reasons we
  # can't fully attribute yet) raises `FunctionClauseError` and crashes the whole
  # H2 connection, killing every multiplexed stream. Coerce both name and value
  # to a binary so one odd header can never do that; this is a deliberate
  # deviation from verbatim fidelity for otherwise-unencodable input. Fast-path
  # the common all-binary case (no rebuild).
  defp coerce_binary_values(headers) do
    if Enum.all?(headers, fn {k, v} -> is_binary(k) and is_binary(v) end) do
      headers
    else
      # Log which headers needed coercion — this branch is rare, and the
      # attribution question in the comment above can only be answered from
      # these occurrences.
      coerced = for {k, v} <- headers, not (is_binary(k) and is_binary(v)), do: {k, inspect(v)}

      Logger.warning(
        "[H2HpackCodecPair] coercing non-binary header name/value before HPACK " <>
          "encode: #{inspect(coerced)}"
      )

      Enum.map(headers, fn {k, v} -> {to_binary(k), to_binary(v)} end)
    end
  end

  defp to_binary(v) when is_binary(v), do: v
  defp to_binary(nil), do: ""
  defp to_binary(v), do: to_string(v)

  @doc """
  Apply a peer SETTINGS frame's `SETTINGS_HEADER_TABLE_SIZE`.

  The peer's advertised `header_table_size` bounds ONLY our **encoder**'s
  dynamic table (it is the largest table the peer's decoder will keep, so we
  must not encode against a larger one). It says nothing about our **decoder**:
  our decoder's max is the size WE advertised in our own SETTINGS
  (`new/2`'s first arg — never changed here). Resizing the decoder to the
  peer's value would shrink it below what we told the peer we accept, so a
  compliant peer that legitimately uses dynamic-table entries up to our
  advertised size would then fail to decode → a spurious
  GOAWAY(COMPRESSION_ERROR) that kills every stream on the connection.
  """
  @spec apply_settings(t(), %{atom => integer}) :: t()
  def apply_settings(%__MODULE__{} = state, settings) when is_map(settings) do
    case Map.fetch(settings, :header_table_size) do
      {:ok, new_size} when is_integer(new_size) and new_size >= 0 ->
        %{state | encoder: HPAX.Table.resize(state.encoder, new_size)}

      _ ->
        state
    end
  end
end
