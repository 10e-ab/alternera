defmodule AlterneraProxy.Proxy.Streaming.H2FrameRouter do
  @moduledoc """
  Incremental HTTP/2 frame parser. Reads bytes from a socket and emits one
  parsed frame at a time.

  `feed/2` accepts arbitrary-size byte chunks (including those that split a
  frame), accumulates internal state, and returns as many complete frames as
  the input allows. Header blocks are returned un-decoded (raw HPACK bytes);
  HPACK decoding is `H2HpackCodecPair`'s responsibility.

  HEADERS / PUSH_PROMISE frames without END_HEADERS are reassembled here:
  the fragment is buffered, subsequent CONTINUATION frames for the same
  stream are appended, and ONE logical `:headers` / `:push_promise` frame
  with the concatenated block is emitted once END_HEADERS arrives (RFC 7540
  §6.10). Interleaved frames or a CONTINUATION with no preceding fragment
  are protocol errors; `:continuation` frames never escape `feed/2`.

  Used by `Streaming.H2Codec` to parse both inbound and upstream byte
  streams.

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  defstruct buffer: <<>>,
            max_frame_size: 16_384,
            header_acc: nil,
            now_ms: 0,
            empty_continuations: 0

  # While a HEADERS/PUSH_PROMISE → CONTINUATION sequence is in flight,
  # `header_acc` holds the partial header block:
  #   %{kind: :headers | :push_promise, stream_id: sid,
  #     end_stream?: boolean, promised_id: pos_integer | nil,
  #     fragments: iodata, size: bytes-accumulated, frames: count,
  #     opened_ms: the clock when its first frame arrived}
  # `now_ms` is the clock of the `feed/3` call being parsed.
  # `empty_continuations` counts the CONTINUATION frames with an empty
  # fragment since `take_empty_continuations/1` last read it: they carry
  # nothing and never leave the router, so its owner charges them to its
  # `H2ControlFrameAllowance` from here.
  @opaque t :: %__MODULE__{
            buffer: binary(),
            max_frame_size: pos_integer(),
            header_acc: map() | nil,
            now_ms: integer(),
            empty_continuations: non_neg_integer()
          }

  # Cap on a reassembled header block. A peer can otherwise stream
  # CONTINUATION frames forever and grow the accumulator unbounded, and the
  # block is decoded whole before its list is measured, so this is also what
  # bounds that decode. Four times the header list limit: Huffman coding
  # spends at most 30 bits on an octet, so no list inside the limit needs a
  # larger block.
  @max_header_block_size 4 *
                           AlterneraProxy.Proxy.Streaming.H2HpackCodecPair.max_header_list_size()

  # Cap on the frames of one header block. The size cap counts bytes, and an
  # empty CONTINUATION carries none: a peer could send them without end, each
  # one a frame to parse and a fragment to hold. A block at the size cap in
  # full-size frames is 64 of them, so the cap leaves a sender that splits
  # its block four times as finely alone. Over it the block is refused with
  # the size cap's error.
  @max_header_block_frames 256

  # How long a header block may stay open, from its first frame. The two caps
  # above bound what a block holds; without this one a peer that sends a
  # CONTINUATION inside each idle timeout, which every frame restarts, kept
  # the block and its connection for 256 idle timeouts. The 30 seconds are
  # what the HTTP/1.1 doors give a request head. Checked when a frame of the
  # block arrives: a peer that sends nothing more is the idle timeout's.
  @header_block_deadline_ms 30_000

  # Frame type codes (RFC 7540 §6 + RFC 9218 PRIORITY_UPDATE).
  @data 0x0
  @headers 0x1
  @priority 0x2
  @rst_stream 0x3
  @settings 0x4
  @push_promise 0x5
  @ping 0x6
  @goaway 0x7
  @window_update 0x8
  @continuation 0x9
  @altsvc 0xA
  @origin 0xC
  @priority_update 0x10

  # Flag bits.
  @flag_end_stream 0x1
  @flag_ack 0x1
  @flag_end_headers 0x4
  @flag_padded 0x8
  @flag_priority 0x20

  # SETTINGS identifiers (RFC 7540 §6.5.2).
  @setting_ids %{
    0x1 => :header_table_size,
    0x2 => :enable_push,
    0x3 => :max_concurrent_streams,
    0x4 => :initial_window_size,
    0x5 => :max_frame_size,
    0x6 => :max_header_list_size
  }

  # NOTE: `:headers` frames emitted by `feed/2` always carry a COMPLETE
  # header block (end_headers is always true) — CONTINUATION reassembly
  # happens inside the router. The 5-tuple shape is kept for caller
  # compatibility.
  @type frame ::
          {:data, pos_integer, boolean, binary(), non_neg_integer}
          | {:headers, pos_integer, boolean, boolean, binary()}
          | {:settings, boolean, keyword()}
          | {:window_update, non_neg_integer, pos_integer}
          | {:rst_stream, pos_integer, non_neg_integer}
          | {:push_promise, pos_integer, pos_integer, binary()}
          | {:ping, boolean, binary()}
          | {:goaway, non_neg_integer, non_neg_integer, binary()}
          | {:altsvc, non_neg_integer, binary()}
          | {:origin, binary()}
          | {:priority_update, pos_integer, binary()}
          | {:priority, pos_integer, non_neg_integer}
          | {:priority_error, pos_integer, :frame_size | :self_dependency}
          | {:headers_priority_error, pos_integer, binary()}

  # RFC 9113 §6.5.2 value ranges + error codes for validate_settings/1.
  @max_window 2_147_483_647
  @rfc_min_max_frame_size 16_384
  @rfc_max_max_frame_size 16_777_215
  @h2_protocol_error 0x1
  @h2_flow_control_error 0x3

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  RFC 9113 §6.5.2 SETTINGS value-range validation, shared by the inbound
  codec and the upstream connection holder so both directions enforce the
  same ranges. Returns `{:error, error_code, reason}` (numeric H2 error
  code) for the first violation, else `:ok`. Out-of-range values must be
  treated as connection errors — notably `max_frame_size` is used raw to
  size outgoing frames, where 0 crashes the encoder and > 2^24-1 wraps the
  24-bit length field.
  """
  @spec validate_settings(map()) :: :ok | {:error, non_neg_integer(), String.t()}
  def validate_settings(settings) when is_map(settings) do
    cond do
      (v = Map.get(settings, :initial_window_size)) && v > @max_window ->
        {:error, @h2_flow_control_error, "SETTINGS_INITIAL_WINDOW_SIZE #{v} > 2^31-1"}

      (v = Map.get(settings, :max_frame_size)) &&
          (v < @rfc_min_max_frame_size or v > @rfc_max_max_frame_size) ->
        {:error, @h2_protocol_error, "SETTINGS_MAX_FRAME_SIZE #{v} out of range"}

      (v = Map.get(settings, :enable_push)) && v not in [0, 1] ->
        {:error, @h2_protocol_error, "SETTINGS_ENABLE_PUSH #{v} not 0 or 1"}

      true ->
        :ok
    end
  end

  @doc """
  The number of CONTINUATION frames with an empty fragment parsed since the
  last call, and the router with the count reset.
  """
  @spec take_empty_continuations(t()) :: {non_neg_integer(), t()}
  def take_empty_continuations(%__MODULE__{empty_continuations: count} = state),
    do: {count, %__MODULE__{state | empty_continuations: 0}}

  @doc "Bytes received but not yet parsed into a complete frame (partial-frame remainder)."
  @spec pending(t()) :: binary()
  def pending(%__MODULE__{buffer: buffer}), do: buffer

  @doc """
  Parse `bytes`, with what an earlier call left over, into frames.

  `now_ms` is a monotonic clock in milliseconds, read by the deadline on an
  open header block; a test passes its own.
  """
  @spec feed(t(), binary(), integer()) :: {:ok, [frame()], t()} | {:error, term()}
  def feed(%__MODULE__{} = state, bytes, now_ms \\ System.monotonic_time(:millisecond))
      when is_binary(bytes) and is_integer(now_ms) do
    parse_loop(%__MODULE__{state | buffer: state.buffer <> bytes, now_ms: now_ms}, [])
  end

  @doc """
  Encode a header block as one HEADERS frame plus as many CONTINUATION
  frames as needed so no single frame payload exceeds `max_frame_size`
  (RFC 7540 §6.2/§6.10).

  END_STREAM (if `end_stream?`) is set on the HEADERS frame only; END_HEADERS
  is set on the last frame of the sequence (the HEADERS frame itself when the
  block fits in one frame).
  """
  @spec encode_headers_with_continuation(pos_integer(), iodata(), boolean(), pos_integer()) ::
          iodata()
  def encode_headers_with_continuation(stream_id, header_block, end_stream?, max_frame_size)
      when is_integer(stream_id) and stream_id > 0 and is_integer(max_frame_size) and
             max_frame_size > 0 do
    [first | rest] = split_block(IO.iodata_to_binary(header_block), max_frame_size)
    end_stream_flag = if end_stream?, do: @flag_end_stream, else: 0

    case rest do
      [] ->
        [encode_frame(@headers, end_stream_flag ||| @flag_end_headers, stream_id, first)]

      _ ->
        {middle, [last]} = Enum.split(rest, -1)

        [
          encode_frame(@headers, end_stream_flag, stream_id, first)
          | Enum.map(middle, &encode_frame(@continuation, 0, stream_id, &1))
        ] ++ [encode_frame(@continuation, @flag_end_headers, stream_id, last)]
    end
  end

  defp split_block(bin, chunk_size) when byte_size(bin) <= chunk_size, do: [bin]

  defp split_block(bin, chunk_size) do
    <<head::binary-size(^chunk_size), tail::binary>> = bin
    [head | split_block(tail, chunk_size)]
  end

  @doc """
  Encode one HTTP/2 frame header + payload.

  Public because the HEADERS-peek loop in `Http2Handler` answers control
  frames before any codec exists, and hand-written frame literals there are
  exactly where a wrong flag bit or length would go unnoticed by the codec
  tests.
  """
  @spec encode_frame(non_neg_integer(), non_neg_integer(), non_neg_integer(), binary()) ::
          binary()
  def encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  defp left ||| right, do: Bitwise.bor(left, right)

  defp parse_loop(%__MODULE__{buffer: buffer} = state, acc) do
    case parse_one(buffer, state.max_frame_size) do
      {:ok, frame, rest} ->
        case integrate(%__MODULE__{state | buffer: rest}, frame) do
          {:emit, out_frame, new_state} -> parse_loop(new_state, [out_frame | acc])
          {:hold, new_state} -> parse_loop(new_state, acc)
          {:error, _} = error -> error
        end

      {:skip, rest} when state.header_acc == nil ->
        parse_loop(%__MODULE__{state | buffer: rest}, acc)

      {:skip, _rest} ->
        # RFC 9113 §6.10: a header-block sequence may be interrupted ONLY by
        # CONTINUATION frames for the same stream. A type we discard is still
        # a frame on the wire, and consuming it here — before `integrate/2`
        # sees it — let a peer interleave exactly what the spec says must
        # abort the sequence, while we carried on accumulating (F21).
        {:error, :continuation_interleaved}

      :need_more ->
        {:ok, Enum.reverse(acc), state}

      {:error, _} = error ->
        error
    end
  end

  # ── CONTINUATION reassembly (RFC 7540 §6.10) ──────────────────────────────
  #
  # A HEADERS/PUSH_PROMISE without END_HEADERS starts an accumulation; only
  # CONTINUATION frames for the SAME stream may follow until END_HEADERS.
  # Anything else interleaved is a connection-level PROTOCOL_ERROR.

  # No reassembly in flight.
  defp integrate(%__MODULE__{header_acc: nil} = state, {:headers, sid, end_stream?, false, block}) do
    start_header_acc(state, %{
      kind: :headers,
      stream_id: sid,
      end_stream?: end_stream?,
      promised_id: nil,
      fragments: block,
      size: byte_size(block),
      frames: 1,
      opened_ms: state.now_ms
    })
  end

  defp integrate(
         %__MODULE__{header_acc: nil} = state,
         {:push_promise_partial, sid, promised_id, true, block}
       ) do
    {:emit, {:push_promise, sid, promised_id, block}, state}
  end

  defp integrate(
         %__MODULE__{header_acc: nil} = state,
         {:push_promise_partial, sid, promised_id, false, block}
       ) do
    start_header_acc(state, %{
      kind: :push_promise,
      stream_id: sid,
      end_stream?: false,
      promised_id: promised_id,
      fragments: block,
      size: byte_size(block),
      frames: 1,
      opened_ms: state.now_ms
    })
  end

  defp integrate(%__MODULE__{header_acc: nil}, {:continuation, _sid, _end_headers?, _block}) do
    # CONTINUATION with no preceding END_HEADERS-less HEADERS/PUSH_PROMISE.
    {:error, :unexpected_continuation}
  end

  defp integrate(%__MODULE__{header_acc: nil} = state, frame), do: {:emit, frame, state}

  # Reassembly in flight: only CONTINUATION on the same stream is legal.
  defp integrate(
         %__MODULE__{header_acc: %{stream_id: sid} = acc} = state,
         {:continuation, sid, end_headers?, block}
       ) do
    state =
      if block == <<>>,
        do: %__MODULE__{state | empty_continuations: state.empty_continuations + 1},
        else: state

    size = acc.size + byte_size(block)
    frames = acc.frames + 1

    cond do
      size > @max_header_block_size or frames > @max_header_block_frames ->
        {:error, :header_block_too_large}

      state.now_ms - acc.opened_ms > @header_block_deadline_ms ->
        {:error, :header_block_timeout}

      end_headers? ->
        full_block = IO.iodata_to_binary([acc.fragments, block])

        frame =
          case acc.kind do
            :headers -> {:headers, acc.stream_id, acc.end_stream?, true, full_block}
            :push_promise -> {:push_promise, acc.stream_id, acc.promised_id, full_block}
          end

        {:emit, frame, %__MODULE__{state | header_acc: nil}}

      true ->
        {:hold,
         %__MODULE__{
           state
           | header_acc: %{
               acc
               | fragments: [acc.fragments, block],
                 size: size,
                 frames: frames
             }
         }}
    end
  end

  defp integrate(%__MODULE__{header_acc: %{}}, _frame) do
    # Any non-CONTINUATION frame (or CONTINUATION for a different stream)
    # interleaved in a header-block sequence — connection error per §6.10.
    {:error, :continuation_interleaved}
  end

  defp start_header_acc(%__MODULE__{} = state, acc) do
    if acc.size > @max_header_block_size do
      {:error, :header_block_too_large}
    else
      {:hold, %__MODULE__{state | header_acc: acc}}
    end
  end

  # Frame header is 9 bytes; bail out if we don't have it yet.
  defp parse_one(buffer, _max_frame_size) when byte_size(buffer) < 9, do: :need_more

  defp parse_one(<<length::24, _rest::binary>>, max_frame_size) when length > max_frame_size do
    {:error, :frame_size_error}
  end

  defp parse_one(
         <<length::24, type::8, flags::8, _r::1, stream_id::31, rest::binary>>,
         _max_frame_size
       )
       when byte_size(rest) >= length do
    <<payload::binary-size(^length), tail::binary>> = rest

    case decode_frame(type, flags, stream_id, payload) do
      {:ok, frame} -> {:ok, frame, tail}
      :skip -> {:skip, tail}
      {:error, _} = error -> error
    end
  end

  defp parse_one(_buffer, _max_frame_size), do: :need_more

  # ── DATA ──────────────────────────────────────────────────────────────────
  defp decode_frame(@data, flags, stream_id, payload) when stream_id > 0 do
    end_stream = bit_set?(flags, @flag_end_stream)

    case strip_padding(flags, payload) do
      # `flow_size` is the FULL frame payload length (Pad Length octet + Data +
      # Padding), which is what the peer debits from its send window per RFC
      # 7540 §6.9.1 — not `byte_size(data)`. WINDOW_UPDATE crediting must use
      # `flow_size` or a padding-heavy peer permanently under-credits and stalls.
      {:ok, data} -> {:ok, {:data, stream_id, end_stream, data, byte_size(payload)}}
      {:error, _} = err -> err
    end
  end

  # ── HEADERS ───────────────────────────────────────────────────────────────
  defp decode_frame(@headers, flags, stream_id, payload) when stream_id > 0 do
    end_stream = bit_set?(flags, @flag_end_stream)
    end_headers = bit_set?(flags, @flag_end_headers)

    with {:ok, depadded} <- strip_padding(flags, payload),
         {:ok, header_block} <- strip_priority(flags, depadded, stream_id) do
      {:ok, {:headers, stream_id, end_stream, end_headers, header_block}}
    else
      {:self_dependency, header_block} when end_headers ->
        # §5.3.1: self-dependency in the HEADERS priority field is a STREAM
        # error of type PROTOCOL_ERROR. The header block rides along so the
        # consumer can keep its HPACK decoder in step before resetting just
        # that stream.
        {:ok, {:headers_priority_error, stream_id, header_block}}

      {:self_dependency, _header_block} ->
        # Without END_HEADERS the refused stream would need CONTINUATION
        # reassembly we don't do for error shapes — the connection error is
        # the conservative answer for this pathological combination.
        {:error, :protocol_error}

      {:error, _} = err ->
        err
    end
  end

  # ── CONTINUATION ──────────────────────────────────────────────────────────
  defp decode_frame(@continuation, flags, stream_id, payload) when stream_id > 0 do
    end_headers = bit_set?(flags, @flag_end_headers)
    {:ok, {:continuation, stream_id, end_headers, payload}}
  end

  # ── SETTINGS ──────────────────────────────────────────────────────────────
  defp decode_frame(@settings, flags, 0, payload) do
    ack = bit_set?(flags, @flag_ack)

    cond do
      ack and payload == <<>> ->
        {:ok, {:settings, true, []}}

      ack ->
        {:error, :frame_size_error}

      rem(byte_size(payload), 6) != 0 ->
        {:error, :frame_size_error}

      true ->
        {:ok, {:settings, false, decode_settings(payload, [])}}
    end
  end

  # ── WINDOW_UPDATE ─────────────────────────────────────────────────────────
  defp decode_frame(@window_update, _flags, stream_id, <<_r::1, increment::31>>) do
    {:ok, {:window_update, stream_id, increment}}
  end

  # ── RST_STREAM ────────────────────────────────────────────────────────────
  defp decode_frame(@rst_stream, _flags, stream_id, <<error_code::32>>) when stream_id > 0 do
    {:ok, {:rst_stream, stream_id, error_code}}
  end

  # ── PUSH_PROMISE ──────────────────────────────────────────────────────────
  # Internal shape (`:push_promise_partial`) carries the END_HEADERS flag so
  # integrate/2 can reassemble CONTINUATION sequences; the public frame is
  # always the complete 4-tuple `{:push_promise, sid, promised_id, block}`.
  defp decode_frame(@push_promise, flags, stream_id, payload) when stream_id > 0 do
    end_headers = bit_set?(flags, @flag_end_headers)

    case strip_padding(flags, payload) do
      {:ok, <<_r::1, promised_id::31, header_block::binary>>} ->
        {:ok, {:push_promise_partial, stream_id, promised_id, end_headers, header_block}}

      {:ok, _other} ->
        {:error, :frame_size_error}

      {:error, _} = err ->
        err
    end
  end

  # ── PING ──────────────────────────────────────────────────────────────────
  defp decode_frame(@ping, flags, 0, payload) when byte_size(payload) == 8 do
    {:ok, {:ping, bit_set?(flags, @flag_ack), payload}}
  end

  # ── GOAWAY ────────────────────────────────────────────────────────────────
  defp decode_frame(
         @goaway,
         _flags,
         0,
         <<_r::1, last_stream_id::31, error_code::32, debug::binary>>
       ) do
    {:ok, {:goaway, last_stream_id, error_code, debug}}
  end

  # ── ALTSVC ────────────────────────────────────────────────────────────────
  defp decode_frame(@altsvc, _flags, stream_id, payload) do
    {:ok, {:altsvc, stream_id, payload}}
  end

  # ── ORIGIN ────────────────────────────────────────────────────────────────
  defp decode_frame(@origin, _flags, 0, payload) do
    {:ok, {:origin, payload}}
  end

  # ── PRIORITY_UPDATE (RFC 9218) ────────────────────────────────────────────
  defp decode_frame(@priority_update, _flags, 0, <<_r::1, stream_id::31, priority::binary>>) do
    {:ok, {:priority_update, stream_id, priority}}
  end

  # ── PRIORITY (RFC 9113 §5.3.2 deprecates the SCHEME, not the frame) ──────
  # We still ignore the priority signal itself, but the frame's own rules are
  # MUSTs: stream 0 is a connection PROTOCOL_ERROR and a length other than 5 a
  # STREAM FRAME_SIZE_ERROR (§6.3), and a stream that depends on itself is a
  # PROTOCOL_ERROR (§5.3.1). Skipping the frame before reading a byte also hid
  # it from `integrate/2`, so an interleaved PRIORITY slipped past the §6.10
  # CONTINUATION check — decoding it is what puts it back there (F20, F21).
  defp decode_frame(@priority, _flags, 0, _payload), do: {:error, :protocol_error}

  defp decode_frame(@priority, _flags, stream_id, <<_exclusive::1, stream_dep::31, _weight::8>>) do
    if stream_dep == stream_id do
      # §5.3.1: a stream cannot depend on itself — a STREAM error of type
      # PROTOCOL_ERROR, so it is emitted as a frame the codec answers with
      # RST_STREAM, not an `{:error, _}` that would tear down the whole
      # (multi-tenant, on the upstream side) connection.
      {:ok, {:priority_error, stream_id, :self_dependency}}
    else
      {:ok, {:priority, stream_id, stream_dep}}
    end
  end

  # §6.3: "A PRIORITY frame with a length other than 5 octets MUST be treated
  # as a stream error of type FRAME_SIZE_ERROR" — a stream error, so it is
  # emitted as a frame the codec answers with RST_STREAM, not an `{:error, _}`
  # that would tear down the whole connection.
  defp decode_frame(@priority, _flags, stream_id, _payload) do
    {:ok, {:priority_error, stream_id, :frame_size}}
  end

  # ── W8.9: malformed KNOWN control frames are connection errors ───────────
  # These previously fell through to the unknown-type catch-all and were
  # silently discarded — a desynced/malicious peer got no error and left no
  # trace. RFC 9113 mandates connection errors:
  #   §6.9 WINDOW_UPDATE length ≠ 4        → FRAME_SIZE_ERROR
  #   §6.4 RST_STREAM length ≠ 4 / sid = 0 → FRAME_SIZE_ERROR / PROTOCOL_ERROR
  #   §6.7 PING length ≠ 8 / sid ≠ 0       → FRAME_SIZE_ERROR / PROTOCOL_ERROR
  #   §6.5 SETTINGS sid ≠ 0                → PROTOCOL_ERROR
  #   §6.8 GOAWAY sid ≠ 0 / length < 8     → PROTOCOL_ERROR / FRAME_SIZE_ERROR
  # The matched-clause guards above make these the only way the listed types
  # reach this point.
  defp decode_frame(@window_update, _flags, _sid, _payload), do: {:error, :frame_size_error}

  defp decode_frame(@rst_stream, _flags, 0, _payload), do: {:error, :protocol_error}
  defp decode_frame(@rst_stream, _flags, _sid, _payload), do: {:error, :frame_size_error}

  defp decode_frame(@ping, _flags, 0, _payload), do: {:error, :frame_size_error}
  defp decode_frame(@ping, _flags, _sid, _payload), do: {:error, :protocol_error}

  defp decode_frame(@settings, _flags, _sid, _payload), do: {:error, :protocol_error}

  defp decode_frame(@goaway, _flags, 0, _payload), do: {:error, :frame_size_error}
  defp decode_frame(@goaway, _flags, _sid, _payload), do: {:error, :protocol_error}

  # Stream-bound frame types on stream 0 are likewise connection errors, not
  # unknown types to discard. RFC 9113 mandates PROTOCOL_ERROR:
  #   §6.1 DATA sid = 0, §6.2 HEADERS sid = 0,
  #   §6.10 CONTINUATION sid = 0, §6.6 PUSH_PROMISE sid = 0
  # Silently skipping a stream-0 HEADERS would additionally desync our HPACK
  # decoder from the peer's encoder dynamic table (the block is never decoded),
  # deferring the failure to a confusing COMPRESSION_ERROR later.
  defp decode_frame(@data, _flags, 0, _payload), do: {:error, :protocol_error}
  defp decode_frame(@headers, _flags, 0, _payload), do: {:error, :protocol_error}
  defp decode_frame(@continuation, _flags, 0, _payload), do: {:error, :protocol_error}
  defp decode_frame(@push_promise, _flags, 0, _payload), do: {:error, :protocol_error}

  # Unknown / unsupported frame types: per RFC 7540 §4.1, discard.
  defp decode_frame(_type, _flags, _stream_id, _payload), do: :skip

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp bit_set?(flags, mask), do: Bitwise.band(flags, mask) != 0

  defp strip_padding(flags, payload) do
    if bit_set?(flags, @flag_padded) do
      case payload do
        <<pad_length::8, rest::binary>> when byte_size(rest) >= pad_length ->
          data_length = byte_size(rest) - pad_length
          <<data::binary-size(^data_length), _padding::binary>> = rest
          {:ok, data}

        _ ->
          {:error, :frame_size_error}
      end
    else
      {:ok, payload}
    end
  end

  defp strip_priority(flags, payload, stream_id) do
    if bit_set?(flags, @flag_priority) do
      case payload do
        <<_exclusive::1, stream_dep::31, _weight::8, header_block::binary>> ->
          # RFC 9113 §5.3.1: a stream cannot depend on itself — in a HEADERS
          # priority field just as in a PRIORITY frame. A STREAM error, so it
          # is reported with the block (see decode_frame/4) rather than as a
          # connection-fatal `{:error, _}`.
          if stream_dep == stream_id do
            {:self_dependency, header_block}
          else
            {:ok, header_block}
          end

        _ ->
          {:error, :frame_size_error}
      end
    else
      {:ok, payload}
    end
  end

  defp decode_settings(<<>>, acc), do: Enum.reverse(acc)

  defp decode_settings(<<id::16, value::32, rest::binary>>, acc) do
    case Map.get(@setting_ids, id) do
      nil ->
        # Per RFC 7540 §6.5.2, unknown setting identifiers MUST be ignored
        # (not raised as errors).
        decode_settings(rest, acc)

      key ->
        decode_settings(rest, [{key, value} | acc])
    end
  end
end
