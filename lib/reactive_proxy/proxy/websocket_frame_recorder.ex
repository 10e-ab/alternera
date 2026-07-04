defmodule ReactiveProxy.Proxy.WebSocketFrameRecorder do
  @moduledoc """
  Per-direction passive WebSocket frame parser used by the WebSocket
  relay (originally spec § 021-implement-a-byte FR-019m; carried into
  the streaming substrate's `Streaming.WebSocketRelay` in feature 024
  Phase G — see `Streaming.WebSocketUpgrade`).

  This is a **side observer** — it does not transform or buffer the
  bytes the relay copies between sockets. Bytes flow through the relay
  unchanged; this recorder takes a copy of each chunk, decodes
  WebSocket frames, reassembles fragmented messages, decompresses
  per-message-deflate-encoded payloads, and emits one
  `WebSocketRecorder.record_message/4` call per completed text/binary
  message.

  Conventions match the parse-reserialize handler
  (`websocket_handler.ex`):

    * `direction` is `:client_to_server` or `:server_to_client`.
    * `message_type` is `:text` or `:binary`.
    * Control frames (ping/pong/close) are NOT recorded as messages —
      they are session-level events. The relay tracks them via byte
      counts and the close_reason summary.

  Failure mode: any parse error here MUST NOT affect forwarding. The
  recorder silently drops its state and stops emitting for the rest of
  the session if it sees a malformed frame.

  Memory bound (W5.2): a message larger than the recording byte cap —
  by declared frame length, by reassembled fragment total, or by
  permessage-deflate inflated size — flips the recorder `dead` the same
  way a malformed frame does. Forwarding is unaffected; the recorder
  just stops buffering, so one bulky WS session cannot OOM the node.
  """

  alias ReactiveProxy.Proxy.WebSocketRecorder

  require Logger

  # Recording byte cap per message: declared single-frame payload length,
  # aggregate fragment total, and PMD-inflated size are all checked against
  # this. Storage truncates far below it anyway (inline threshold /
  # websocket_max_body_size); this is the memory-safety bound for the
  # recorder process, not a fidelity knob.
  @max_message_bytes 16 * 1024 * 1024

  @type direction :: :client_to_server | :server_to_client

  @type session_ctx :: %{
          session_id: String.t(),
          db_id: String.t() | nil,
          tenant_id: String.t() | nil,
          upstream_url: String.t() | nil
        }

  @type t :: %__MODULE__{
          session_id: String.t(),
          session_ctx: session_ctx() | nil,
          direction: direction(),
          mask_expected: boolean(),
          buffer: binary(),
          fragment: nil | {:text | :binary, [binary()], non_neg_integer(), 0 | 1},
          inflate: nil | :zlib.zstream(),
          max_message_bytes: pos_integer(),
          skip_remaining: non_neg_integer(),
          dead: boolean()
        }

  defstruct [
    :session_id,
    :session_ctx,
    :direction,
    :mask_expected,
    :inflate,
    buffer: <<>>,
    fragment: nil,
    max_message_bytes: @max_message_bytes,
    skip_remaining: 0,
    dead: false
  ]

  @doc """
  Build a new recorder state.

  ## Options

    * `:pmd` — boolean. `true` when the negotiated WebSocket extensions
      include `permessage-deflate` for this direction; the recorder
      sets up a zlib inflate context per RFC 7692.
    * `:max_message_bytes` — recording byte cap per message (tests);
      defaults to 16 MiB.
    * `:session_ctx` — session context map (`session_id`, `db_id`,
      `tenant_id`, `upstream_url`) carried on every `record_message`
      cast so recording works even when the session is not tracked in
      `WebSocketRecorder`'s in-memory map (over the in-memory session
      limit). Without it, messages on untracked sessions cannot be
      attributed and are counted as lost.
  """
  @spec new(String.t(), direction(), keyword()) :: t()
  def new(session_id, direction, opts \\ []) do
    pmd? = Keyword.get(opts, :pmd, false)
    max_message_bytes = Keyword.get(opts, :max_message_bytes, @max_message_bytes)
    session_ctx = Keyword.get(opts, :session_ctx)

    inflate =
      if pmd? do
        z = :zlib.open()
        :ok = :zlib.inflateInit(z, -15)
        z
      else
        nil
      end

    %__MODULE__{
      session_id: session_id,
      session_ctx: session_ctx,
      direction: direction,
      mask_expected: direction == :client_to_server,
      inflate: inflate,
      max_message_bytes: max_message_bytes
    }
  end

  @doc """
  Feed a chunk of bytes into the recorder. Parses as many complete
  frames as possible, records messages, and returns the updated state.
  """
  @spec feed(t(), binary()) :: t()
  def feed(%__MODULE__{dead: true} = state, _bytes), do: state

  def feed(%__MODULE__{} = state, bytes) when is_binary(bytes) do
    drain(%{state | buffer: state.buffer <> bytes})
  end

  @doc """
  Release zlib resources. Call when the session ends.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{inflate: nil}), do: :ok

  def close(%__MODULE__{inflate: z}) do
    try do
      :zlib.close(z)
    catch
      _, _ -> :ok
    end

    :ok
  end

  # ---- frame parsing ----

  # Skip mode (L1.2, docs/WS_RECORDER_DROP_RETHINK.md): an oversized frame is
  # consumed byte-by-byte without buffering, then parsing resumes at the next
  # frame boundary — ONE message is skipped (counted on the session row), the
  # rest of the session keeps recording. Only genuinely unrecoverable states
  # (malformed stream, PMD inflate failure/bomb) still flip the recorder dead,
  # and those stamp `recording_stopped_reason` on the session.
  defp drain(%{skip_remaining: n, buffer: buf} = state) when n > 0 do
    drop = min(n, byte_size(buf))

    state = %{
      state
      | buffer: binary_part(buf, drop, byte_size(buf) - drop),
        skip_remaining: n - drop
    }

    if state.skip_remaining > 0 do
      # Frame not fully consumed yet — wait for more bytes.
      state
    else
      drain(state)
    end
  end

  defp drain(%{buffer: buf} = state) do
    case parse_frame(buf, state.mask_expected, state.max_message_bytes) do
      :need_more ->
        state

      :malformed ->
        Logger.warning(
          "WebSocketFrameRecorder: malformed frame on #{state.direction}; " <>
            "stopping recording for this session"
        )

        go_dead(state, "malformed_frame")

      {:too_large, payload_len} ->
        # W5.2: a frame's 64-bit declared length is attacker-controlled; without
        # this cap the recorder would buffer toward it without bound while the
        # relay keeps forwarding. Skip THIS message (consume its bytes without
        # buffering), count the gap on the session, keep recording (L1.2).
        Logger.warning(
          "WebSocketFrameRecorder: frame declares #{payload_len} bytes on " <>
            "#{state.direction} (cap #{state.max_message_bytes}); " <>
            "skipping this message, recording continues"
        )

        safe_notify_skip(state)

        skip_total = frame_header_len(buf, state.mask_expected) + payload_len

        # A pending fragment belongs to the same logical message stream —
        # drop it too (its continuations will fall into the no-fragment
        # branch and be ignored until the next message starts).
        drain(%{state | fragment: nil, skip_remaining: skip_total})

      {:ok, frame, rest} ->
        state = %{state | buffer: rest}
        drain(handle_frame(state, frame))
    end
  end

  defp go_dead(state, reason) do
    close(state)
    safe_notify_stopped(state, reason)
    %{state | dead: true, buffer: <<>>, fragment: nil, inflate: nil}
  end

  # Total on-wire size of the frame whose header sits at the start of `buf`
  # (header itself + extended length + mask key). Only called after
  # parse_frame validated the mask bit and resolved the extended length, so
  # the first two bytes are guaranteed present.
  defp frame_header_len(<<_::9, len::7, _::binary>>, mask_expected) do
    ext =
      case len do
        126 -> 2
        127 -> 8
        _ -> 0
      end

    2 + ext + if(mask_expected, do: 4, else: 0)
  end

  # Parse one WebSocket frame from the buffer. Returns:
  #   :need_more — buffer doesn't contain a complete frame
  #   :malformed — frame is structurally invalid (bad mask bit etc.)
  #   {:too_large, len} — declared payload length exceeds the recording cap
  #   {:ok, %{fin, rsv1, opcode, payload}, rest}
  defp parse_frame(
         <<fin::1, rsv1::1, _rsv23::2, opcode::4, mask_bit::1, len::7, rest::binary>>,
         mask_expected,
         max_message_bytes
       ) do
    cond do
      mask_bit == bool_to_bit(mask_expected) ->
        case extract_length(rest, len) do
          {:ok, payload_len, _after_len} when payload_len > max_message_bytes ->
            {:too_large, payload_len}

          {:ok, payload_len, after_len} ->
            extract_payload(after_len, payload_len, mask_bit, fin, rsv1, opcode)

          :need_more ->
            :need_more
        end

      true ->
        :malformed
    end
  end

  defp parse_frame(_, _, _), do: :need_more

  defp extract_length(<<l::16, rest::binary>>, 126), do: {:ok, l, rest}
  defp extract_length(<<l::64, rest::binary>>, 127), do: {:ok, l, rest}
  defp extract_length(rest, len) when len < 126, do: {:ok, len, rest}
  defp extract_length(_, _), do: :need_more

  defp extract_payload(after_len, payload_len, 1 = _mask_bit, fin, rsv1, opcode) do
    case after_len do
      <<mask::binary-size(4), payload_and_rest::binary>>
      when byte_size(payload_and_rest) >= payload_len ->
        <<masked::binary-size(payload_len), rest::binary>> = payload_and_rest
        payload = unmask(masked, mask)
        {:ok, %{fin: fin, rsv1: rsv1, opcode: opcode, payload: payload}, rest}

      _ ->
        :need_more
    end
  end

  defp extract_payload(after_len, payload_len, 0 = _mask_bit, fin, rsv1, opcode) do
    case after_len do
      <<payload::binary-size(payload_len), rest::binary>> ->
        {:ok, %{fin: fin, rsv1: rsv1, opcode: opcode, payload: payload}, rest}

      _ ->
        :need_more
    end
  end

  # XOR the payload against the 4-byte mask key repeated to payload
  # length (RFC 6455 §5.3). Runs on the relay's hot path (client→server
  # frames are always masked), so this is a single `:crypto.exor` over
  # the whole payload rather than a per-byte recursion.
  #
  # Public (`@doc false`) so the unit test can pin byte-identical output
  # against a reference implementation.
  @doc false
  @spec unmask(binary(), <<_::32>>) :: binary()
  def unmask(<<>>, <<_::binary-size(4)>>), do: <<>>

  def unmask(data, <<_::binary-size(4)>> = mask) do
    size = byte_size(data)

    repeated =
      mask
      |> :binary.copy(div(size, 4) + 1)
      |> binary_part(0, size)

    :crypto.exor(data, repeated)
  end

  defp bool_to_bit(true), do: 1
  defp bool_to_bit(false), do: 0

  # ---- frame handling ----

  # Complete unfragmented data frame (FIN=1, opcode=text/binary).
  defp handle_frame(state, %{fin: 1, opcode: op, payload: p, rsv1: rsv1})
       when op in [0x1, 0x2] do
    type = if op == 0x1, do: :text, else: :binary
    record_or_die(state, type, p, rsv1)
  end

  # Start of a fragmented data message (FIN=0, opcode=text/binary).
  # Fragment parts are held PREPENDED (reversed at completion) — the old
  # `parts ++ [p]` append was O(n²) in fragment count (W5.2).
  defp handle_frame(state, %{fin: 0, opcode: op, payload: p, rsv1: rsv1})
       when op in [0x1, 0x2] do
    type = if op == 0x1, do: :text, else: :binary
    %{state | fragment: {type, [p], byte_size(p), rsv1}}
  end

  # Continuation frame (opcode=0). Prepend to current fragment.
  defp handle_frame(state, %{fin: fin, opcode: 0, payload: p}) do
    case state.fragment do
      {type, parts, size, rsv1} ->
        new_size = size + byte_size(p)

        cond do
          new_size > state.max_message_bytes ->
            # W5.2: per-frame lengths pass the parse-time cap individually, so
            # the reassembly total needs its own bound or unbounded
            # fragmentation buffers without limit. Skip THIS message (drop the
            # accumulated fragments; later continuations fall into the
            # no-fragment branch below), count the gap, keep recording (L1.2).
            Logger.warning(
              "WebSocketFrameRecorder: fragmented message exceeds #{state.max_message_bytes} " <>
                "bytes on #{state.direction}; skipping this message, recording continues"
            )

            safe_notify_skip(state)
            %{state | fragment: nil}

          fin == 1 ->
            combined = [p | parts] |> Enum.reverse() |> IO.iodata_to_binary()
            record_or_die(%{state | fragment: nil}, type, combined, rsv1)

          true ->
            %{state | fragment: {type, [p | parts], new_size, rsv1}}
        end

      nil ->
        # Continuation with no fragment in progress — malformed.
        # Drop silently rather than killing recording entirely.
        state
    end
  end

  # Control frames (ping=0x9, pong=0xA, close=0x8) — not recorded.
  defp handle_frame(state, %{opcode: op}) when op in [0x8, 0x9, 0xA], do: state

  # Anything else (reserved opcodes etc.) — ignore.
  defp handle_frame(state, _), do: state

  # ---- payload decompression ----

  # Decompress (when PMD) and record the completed message, or flip the
  # recorder dead when decompression fails / inflates past the cap.
  defp record_or_die(state, type, payload, rsv1) do
    case decompress(state, payload, rsv1) do
      {:ok, data} ->
        safe_record(state, type, data)
        state

      :too_large ->
        # W5.2: a small compressed payload can inflate to gigabytes
        # (deflate bomb) — bounded_inflate stopped at the cap. Aborting one
        # message's inflate corrupts the shared PMD context (context
        # takeover), so later messages could not decode either — this is an
        # unrecoverable stop, stamped on the session (L1.2).
        Logger.warning(
          "WebSocketFrameRecorder: PMD payload inflates past #{state.max_message_bytes} " <>
            "bytes on #{state.direction}; stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_overflow")

      :error ->
        Logger.warning(
          "WebSocketFrameRecorder: PMD inflate failed on #{state.direction}; " <>
            "stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_error")
    end
  end

  # PMD-encoded payload — append RFC 7692 trailer + inflate in bounded
  # slices (`:zlib.safeInflate` yields one internal buffer's worth per
  # call) so the decoded-size cap is checked mid-stream instead of after
  # the whole bomb has been materialized.
  defp decompress(%{inflate: z, max_message_bytes: cap}, payload, 1) when z != nil do
    try do
      bounded_inflate(z, <<payload::binary, 0x00, 0x00, 0xFF, 0xFF>>, cap)
    catch
      _, _ -> :error
    end
  end

  defp decompress(_state, payload, _rsv1), do: {:ok, payload}

  defp bounded_inflate(z, input, cap) do
    do_bounded_inflate(z, :zlib.safeInflate(z, input), [], 0, cap)
  end

  defp do_bounded_inflate(z, {:continue, out}, acc, size, cap) do
    new_size = size + IO.iodata_length(out)

    if new_size > cap do
      :too_large
    else
      do_bounded_inflate(z, :zlib.safeInflate(z, []), [acc, out], new_size, cap)
    end
  end

  defp do_bounded_inflate(_z, {:finished, out}, acc, size, cap) do
    if size + IO.iodata_length(out) > cap do
      :too_large
    else
      {:ok, IO.iodata_to_binary([acc, out])}
    end
  end

  # ---- recorder bridge ----

  defp safe_record(state, type, payload) do
    try do
      WebSocketRecorder.record_message(
        state.session_ctx || state.session_id,
        state.direction,
        type,
        payload
      )
    rescue
      e ->
        Logger.error("WebSocketFrameRecorder.safe_record/3 failed: #{inspect(e)}")
    catch
      kind, reason ->
        Logger.error("WebSocketFrameRecorder.safe_record/3 caught #{kind}: #{inspect(reason)}")
    end

    :ok
  end

  # Gap visibility (L1.2): stamp skips / recording stops on the session row
  # so a recording gap never looks like "no traffic". Failure to notify must
  # not affect the relay (same contract as safe_record/3).
  defp safe_notify_skip(state) do
    WebSocketRecorder.record_recording_skip(state.session_ctx || state.session_id)
    :ok
  rescue
    e -> Logger.error("WebSocketFrameRecorder.safe_notify_skip/1 failed: #{inspect(e)}")
  catch
    kind, reason ->
      Logger.error("WebSocketFrameRecorder.safe_notify_skip/1 caught #{kind}: #{inspect(reason)}")
  end

  defp safe_notify_stopped(state, reason) do
    WebSocketRecorder.record_recording_stopped(
      state.session_ctx || state.session_id,
      "#{reason}:#{state.direction}"
    )

    :ok
  rescue
    e -> Logger.error("WebSocketFrameRecorder.safe_notify_stopped/2 failed: #{inspect(e)}")
  catch
    kind, r ->
      Logger.error("WebSocketFrameRecorder.safe_notify_stopped/2 caught #{kind}: #{inspect(r)}")
  end
end
