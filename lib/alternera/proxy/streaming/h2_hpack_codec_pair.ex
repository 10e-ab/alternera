defmodule Alternera.Proxy.Streaming.H2HpackCodecPair do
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

  ## Header list size

  `decode/2` refuses a block whose decoded list is larger than
  `max_header_list_size/0`. HPACK is a compression format: a block of a few
  kilobytes can stand for a list of gigabytes by referring to one table
  entry over and over, and every consumer after this point copies, joins or
  stores what it is given. The refusal is `{:error, {:header_list_too_large,
  limit}}`, a connection error like any other decode error, because the
  decoder state is not kept for a refused block. `error_code/1` gives the
  GOAWAY code for either kind.

  The list is still built before it is measured, since HPAX decodes a block
  in one call. What bounds that is the size of the block:
  `H2FrameRouter` accepts four times the list limit and no more.
  """

  require Logger

  # The limit on a decoded header list, counted as RFC 9113 §6.5.2 counts
  # it: name length plus value length plus 32 per field. 64 KiB is the cap
  # the HTTP/1.1 doors put on a request head (`Http1Head.max_head_bytes/0`)
  # and on an upstream response head.
  @max_header_list_size 64 * 1024

  @enhance_your_calm 0xB
  @compression_error 0x9

  @doc """
  The largest decoded header list `decode/2` accepts, in the octets of RFC
  9113 §6.5.2. Both hops advertise it as `SETTINGS_MAX_HEADER_LIST_SIZE`.
  """
  @spec max_header_list_size() :: pos_integer()
  def max_header_list_size, do: @max_header_list_size

  @doc """
  The GOAWAY error code for a `decode/2` error: `ENHANCE_YOUR_CALM` for a
  header list over the limit, `COMPRESSION_ERROR` (RFC 9113 §4.3) for a
  block that does not decode.
  """
  @spec error_code(term()) :: 0x9 | 0xB
  def error_code({:header_list_too_large, _limit}), do: @enhance_your_calm
  def error_code(_reason), do: @compression_error

  # Ceiling on our encoder's dynamic table, whatever size the peer's decoder
  # offers to keep. Sixteen times the protocol default of 4096.
  @max_encoder_table_size 65_536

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
      encoder: new_encoder(encoder_table_size)
    }
  end

  # hpax (1.1.1, CVE-2026-139970) never grows an encoding table past the size
  # `HPAX.new/2` gave it, so the encoder is created at our ceiling and resized
  # down to what the peer allows now; `apply_settings/2` can then grow it up
  # to the ceiling when the peer's SETTINGS allow more.
  defp new_encoder(encoder_table_size) do
    @max_encoder_table_size
    |> max(encoder_table_size)
    |> HPAX.new()
    |> HPAX.resize(encoder_table_size)
  end

  @spec decode(t(), binary()) ::
          {:ok, [{binary(), binary()}], t()} | {:error, term()}
  def decode(%__MODULE__{} = state, header_block) when is_binary(header_block) do
    case HPAX.decode(header_block, state.decoder) do
      {:ok, headers, new_decoder} ->
        if within_list_size?(headers, @max_header_list_size) do
          {:ok, normalize_decoded_values(headers), %{state | decoder: new_decoder}}
        else
          {:error, {:header_list_too_large, @max_header_list_size}}
        end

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

  # Stops at the field that crosses the limit. A `nil` value is the empty
  # one `normalize_decoded_values/1` turns into `""`.
  defp within_list_size?([], _room), do: true

  defp within_list_size?([{name, value} | rest], room) do
    room = room - byte_size(name) - byte_size(value || "") - 32
    room >= 0 and within_list_size?(rest, room)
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
  must not encode against a larger one). It is not what our encoder has to
  keep, though: an encoder may use a smaller table, which `HPAX.Table.resize/2`
  signals with a dynamic table size update at the start of the next block
  (RFC 7541 §4.2). The table is memory on our side of every connection and
  the peer may ask for up to 4 GiB of it, so the encoder's stops at
  `@max_encoder_table_size`. It says nothing about our **decoder**:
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
        size = min(new_size, @max_encoder_table_size)
        %{state | encoder: HPAX.Table.resize(state.encoder, size)}

      _ ->
        state
    end
  end
end
