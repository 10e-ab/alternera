defmodule ReactiveProxy.Proxy.Streaming.H2FrameRouter do
  @moduledoc """
  Incremental HTTP/2 frame parser. Reads bytes from a socket and emits one
  parsed frame at a time.

  `feed/2` accepts arbitrary-size byte chunks (including those that split a
  frame), accumulates internal state, and returns as many complete frames as
  the input allows. Header blocks are returned un-decoded (raw HPACK bytes);
  HPACK decoding is `H2HpackCodecPair`'s responsibility.

  Used by `Streaming.H2Codec` to parse both inbound and upstream byte
  streams.

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  defstruct buffer: <<>>, max_frame_size: 16_384

  @opaque t :: %__MODULE__{buffer: binary(), max_frame_size: pos_integer()}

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

  @type frame ::
          {:data, pos_integer, boolean, binary()}
          | {:headers, pos_integer, boolean, boolean, binary()}
          | {:continuation, pos_integer, boolean, binary()}
          | {:settings, boolean, keyword()}
          | {:window_update, non_neg_integer, pos_integer}
          | {:rst_stream, pos_integer, non_neg_integer}
          | {:push_promise, pos_integer, pos_integer, binary()}
          | {:ping, boolean, binary()}
          | {:goaway, non_neg_integer, non_neg_integer, binary()}
          | {:altsvc, non_neg_integer, binary()}
          | {:origin, binary()}
          | {:priority_update, pos_integer, binary()}

  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Bytes received but not yet parsed into a complete frame (partial-frame remainder)."
  @spec pending(t()) :: binary()
  def pending(%__MODULE__{buffer: buffer}), do: buffer

  @spec feed(t(), binary()) :: {:ok, [frame()], t()} | {:error, term()}
  def feed(%__MODULE__{} = state, bytes) when is_binary(bytes) do
    parse_loop(%__MODULE__{state | buffer: state.buffer <> bytes}, [])
  end

  defp parse_loop(%__MODULE__{buffer: buffer} = state, acc) do
    case parse_one(buffer, state.max_frame_size) do
      {:ok, frame, rest} ->
        parse_loop(%__MODULE__{state | buffer: rest}, [frame | acc])

      {:skip, rest} ->
        parse_loop(%__MODULE__{state | buffer: rest}, acc)

      :need_more ->
        {:ok, Enum.reverse(acc), state}

      {:error, _} = error ->
        error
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
    <<payload::binary-size(length), tail::binary>> = rest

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
      {:ok, data} -> {:ok, {:data, stream_id, end_stream, data}}
      {:error, _} = err -> err
    end
  end

  # ── HEADERS ───────────────────────────────────────────────────────────────
  defp decode_frame(@headers, flags, stream_id, payload) when stream_id > 0 do
    end_stream = bit_set?(flags, @flag_end_stream)
    end_headers = bit_set?(flags, @flag_end_headers)

    with {:ok, depadded} <- strip_padding(flags, payload),
         {:ok, header_block} <- strip_priority(flags, depadded) do
      {:ok, {:headers, stream_id, end_stream, end_headers, header_block}}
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
  defp decode_frame(@push_promise, flags, stream_id, payload) when stream_id > 0 do
    case strip_padding(flags, payload) do
      {:ok, <<_r::1, promised_id::31, header_block::binary>>} ->
        {:ok, {:push_promise, stream_id, promised_id, header_block}}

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

  # ── PRIORITY (deprecated by RFC 9113) — silently skip ────────────────────
  defp decode_frame(@priority, _flags, _stream_id, _payload), do: :skip

  # Unknown / unsupported frame types: per RFC 7540 §4.1, discard.
  defp decode_frame(_type, _flags, _stream_id, _payload), do: :skip

  # ── Helpers ───────────────────────────────────────────────────────────────

  defp bit_set?(flags, mask), do: Bitwise.band(flags, mask) != 0

  defp strip_padding(flags, payload) do
    if bit_set?(flags, @flag_padded) do
      case payload do
        <<pad_length::8, rest::binary>> when byte_size(rest) >= pad_length ->
          data_length = byte_size(rest) - pad_length
          <<data::binary-size(data_length), _padding::binary>> = rest
          {:ok, data}

        _ ->
          {:error, :frame_size_error}
      end
    else
      {:ok, payload}
    end
  end

  defp strip_priority(flags, payload) do
    if bit_set?(flags, @flag_priority) do
      case payload do
        <<_exclusive::1, _stream_dep::31, _weight::8, header_block::binary>> ->
          {:ok, header_block}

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
