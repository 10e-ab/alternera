defmodule Alternera.Proxy.WebSocketFrameRecorder do
  @moduledoc """
  Per-direction passive WebSocket frame parser used by the WebSocket relay
  (`Streaming.WebSocketUpgrade` / `Streaming.WebSocketRelay`).

  STREAMING capture (docs/design/WS_RECORDER_DROP_RETHINK.md — "behave like the
  other recorders"): the relay copies bytes between sockets untouched; this
  side-observer consumes each DATA frame's payload INCREMENTALLY as chunks
  arrive — never a whole frame, never a whole message in memory — and feeds
  a per-message `BodyTee` (`:truncate` mode) that keeps the first
  `capture_threshold` bytes (the inline storage threshold, 64 KiB default)
  and counts the rest. EVERY completed text/binary message is recorded with
  its captured prefix, TRUE total size, and a truncated flag — a message of
  any size can no longer be skipped, and per-connection recording memory is
  ~capture_threshold + one socket chunk, regardless of message size.

  When the direction has redaction patterns (`WebSocketRecorder.redacts?/2`,
  asked as each message starts), the tee keeps twice the threshold: the
  second half is never stored, it lets a pattern match a secret the cut
  splits. The message is handed over with `:keep`, the bytes to keep of it.

  permessage-deflate payloads inflate incrementally (the zlib context is
  preserved across chunks and messages per RFC 7692); inflated output past
  the capture threshold is discarded by the tee but still counted. A
  decompression-output ceiling (`@max_inflate_output`, tunable per test)
  bounds the CPU amplification of deflate bombs — hitting it (or a
  malformed/unparseable stream) is the only remaining stop condition, and
  both stamp `recording_stopped_reason` on the session (gap visibility,
  L1.2).

  Conventions:

    * `direction` is `:client_to_server` or `:server_to_client`.
    * Control frames (ping/pong/close) are consumed but not recorded.
    * A frame it cannot represent (a 64-bit length with its top bit set, a
      control frame over 125 bytes or fragmented, a reserved opcode, a
      continuation with no message open) stops recording for the session,
      stamped like the other stops. A message whose final frame never
      comes is recorded, marked truncated, when the next message starts or
      the session ends.
    * Failure here MUST NOT affect forwarding — the relay's `safe_record`
      contract wraps every callback.
  """

  alias Alternera.Proxy.BodyTee
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.Settings.Defaults

  require Logger

  # DoS guard on decompression CPU, not memory (memory is flat either way):
  # 1 KiB of compressed input may legally inflate ~1000x, so a hostile
  # stream could buy gigabytes of inflate work for kilobytes of traffic.
  # Past this much inflated output in ONE message we stop decoding; the
  # shared zlib context is then unusable, so recording stops for the
  # session (stamped). Tunable via the `:max_inflate_output` opt in tests.
  @max_inflate_output 16 * 1024 * 1024

  @type direction :: :client_to_server | :server_to_client

  @type session_ctx :: %{
          :session_id => String.t(),
          :db_id => String.t() | nil,
          :tenant_id => String.t() | nil,
          :upstream_url => String.t() | nil,
          optional(:redaction) => map()
        }

  @type t :: %__MODULE__{
          session_id: String.t(),
          session_ctx: session_ctx() | nil,
          direction: direction(),
          mask_expected: boolean(),
          buffer: binary(),
          frame: nil | map(),
          message: nil | map(),
          pmd?: boolean(),
          inflate: nil | :zlib.zstream(),
          capture_threshold: pos_integer(),
          max_inflate_output: pos_integer(),
          record_fun: (term(), direction(), atom(), binary(), map() -> any()),
          dead: boolean()
        }

  defstruct [
    :session_id,
    :session_ctx,
    :direction,
    :mask_expected,
    :inflate,
    :capture_threshold,
    :record_fun,
    pmd?: false,
    buffer: <<>>,
    # In-progress frame: %{remaining, mask: nil | {key, offset}, fin, kind}
    # where kind is :data (feeds the current message) or :skip (control /
    # reserved / orphan-continuation — consumed and discarded).
    frame: nil,
    # In-progress (possibly fragmented) data message:
    # %{type: :text | :binary, pmd?: boolean, tee: BodyTee.t(), inflated: n}
    message: nil,
    max_inflate_output: @max_inflate_output,
    dead: false
  ]

  @doc """
  Build a new recorder state.

  ## Options

    * `:pmd` — boolean. `true` when the negotiated WebSocket extensions
      include `permessage-deflate` for this direction; the recorder
      sets up a zlib inflate context per RFC 7692.
    * `:session_ctx` — session context map (`session_id`, `db_id`,
      `tenant_id`, `upstream_url`, and `redaction`, the handshake's
      Configuration directives) carried on every `record_message`
      call so recording works even when the session is not tracked in
      `WebSocketRecorder`'s in-memory map.
    * `:capture_threshold` — captured-prefix size per message; defaults
      to the inline storage threshold (`body_inline_threshold_bytes`,
      64 KiB). Bytes past it are counted, not kept.
    * `:max_inflate_output` — deflate-bomb CPU ceiling (tests).
    * `:record_fun` — 5-arity recording callback (tests); defaults to
      `WebSocketRecorder.record_message/5`.
  """
  @spec new(String.t(), direction(), keyword()) :: t()
  def new(session_id, direction, opts \\ []) do
    %__MODULE__{
      session_id: session_id,
      session_ctx: Keyword.get(opts, :session_ctx),
      direction: direction,
      mask_expected: direction == :client_to_server,
      pmd?: Keyword.get(opts, :pmd, false),
      # Opened on FIRST USE, not here — see `ensure_inflate/1`.
      inflate: nil,
      capture_threshold:
        Keyword.get(opts, :capture_threshold, Defaults.body_inline_threshold_bytes()),
      max_inflate_output: Keyword.get(opts, :max_inflate_output, @max_inflate_output),
      record_fun: Keyword.get(opts, :record_fun, &WebSocketRecorder.record_message/5)
    }
  end

  @doc """
  Feed a chunk of bytes into the recorder. Consumes as much as possible
  (whole headers, partial payloads), records completed messages, and
  returns the updated state.
  """
  @spec feed(t(), binary()) :: t()
  def feed(%__MODULE__{dead: true} = state, _bytes), do: state

  def feed(%__MODULE__{} = state, bytes) when is_binary(bytes) do
    drain(%{state | buffer: state.buffer <> bytes})
  end

  @doc """
  True once the recorder has given up on its direction (a frame it could not
  parse, or inflated output past the ceiling): `feed/2` ignores everything
  after that. The relay asks, for a tenant that wants the session closed
  rather than relayed unrecorded.
  """
  @spec stopped?(t()) :: boolean()
  def stopped?(%__MODULE__{dead: dead}), do: dead == true

  @doc """
  Records a message still open (its final frame never came) as a truncated
  row, so a message relayed in full without a FIN is not lost, and
  releases zlib resources. Call when the session ends.
  """
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = state) do
    _ = record_open_message(state)
    release_inflate(state)
  end

  defp release_inflate(%{inflate: nil}), do: :ok

  defp release_inflate(%{inflate: z}) do
    try do
      :zlib.close(z)
    catch
      _, _ -> :ok
    end

    :ok
  end

  # The message whose final frame has not come, recorded with what was
  # captured of it and marked truncated: its bytes were relayed whether or
  # not a FIN follows. A compressed one is recorded as inflated so far.
  defp record_open_message(%{message: nil} = state), do: state

  defp record_open_message(%{message: msg} = state) do
    Logger.warning(
      "WebSocketFrameRecorder: a #{msg.type} message on #{state.direction} never got its " <>
        "final frame; recording what was captured, marked truncated"
    )

    case BodyTee.finalize(msg.tee) do
      {:inline, captured, total_size, _truncated?} ->
        safe_record(state, msg.type, captured, capture_meta(state, captured, total_size, true))

      other ->
        Logger.error(
          "WebSocketFrameRecorder: unexpected tee finalize #{inspect(other)} " <>
            "on #{state.direction}; open message not recorded"
        )
    end

    %{state | message: nil}
  end

  # ---- incremental parse/consume loop ----

  defp drain(%{dead: true} = state), do: state

  defp drain(%{frame: nil, buffer: buf} = state) do
    case parse_header(buf, state.mask_expected) do
      :need_more ->
        state

      :malformed ->
        Logger.warning(
          "WebSocketFrameRecorder: malformed frame on #{state.direction}; " <>
            "stopping recording for this session"
        )

        go_dead(state, "malformed_frame")

      {:ok, header, rest} ->
        state = begin_frame(%{state | buffer: rest}, header)
        if state.dead, do: state, else: drain(state)
    end
  end

  defp drain(%{frame: frame, buffer: buf} = state) do
    cond do
      frame.remaining == 0 ->
        state = end_frame(state)
        if state.dead, do: state, else: drain(state)

      buf == <<>> ->
        state

      true ->
        take = min(frame.remaining, byte_size(buf))
        <<raw::binary-size(^take), rest::binary>> = buf
        {chunk, mask} = unmask_chunk(raw, frame.mask)
        frame = %{frame | remaining: frame.remaining - take, mask: mask}
        state = %{state | buffer: rest, frame: frame}

        state =
          case frame.kind do
            :data -> feed_message(state, chunk)
            :skip -> state
          end

        if state.dead, do: state, else: drain(state)
    end
  end

  # Parse one frame header (first two bytes + extended length + mask key).
  # Never touches payload bytes — those are consumed incrementally.
  defp parse_header(
         <<fin::1, rsv1::1, _rsv23::2, opcode::4, mask_bit::1, len::7, rest::binary>>,
         mask_expected
       ) do
    if mask_bit == bool_to_bit(mask_expected) do
      with {:ok, payload_len, rest} <- extract_length(rest, len),
           {:ok, mask, rest} <- extract_mask(rest, mask_bit) do
        {:ok, %{fin: fin, rsv1: rsv1, opcode: opcode, len: payload_len, mask: mask}, rest}
      end
    else
      :malformed
    end
  end

  defp parse_header(_, _), do: :need_more

  defp extract_length(<<l::16, rest::binary>>, 126), do: {:ok, l, rest}
  # RFC 6455 §5.2: the most significant bit of a 64-bit length is 0. One
  # header with it set would make every later byte of the direction the
  # payload of a frame that never ends, parsed and recorded by no one.
  defp extract_length(<<1::1, _::63, _rest::binary>>, 127), do: :malformed
  defp extract_length(<<l::64, rest::binary>>, 127), do: {:ok, l, rest}
  defp extract_length(rest, len) when len < 126, do: {:ok, len, rest}
  defp extract_length(_, _), do: :need_more

  defp extract_mask(rest, 0), do: {:ok, nil, rest}
  defp extract_mask(<<key::binary-size(4), rest::binary>>, 1), do: {:ok, {key, 0}, rest}
  defp extract_mask(_, 1), do: :need_more

  # Decide what the arriving frame's payload feeds. A frame the recorder
  # cannot represent stops recording for the direction (stamped on the
  # session, and closing it under `websocket_close_on_recording_stop`)
  # rather than being relayed unrecorded: a control frame longer than 125
  # bytes or fragmented, a reserved opcode, a continuation with no message
  # open (RFC 6455 §5.2, §5.4, §5.5).
  defp begin_frame(state, %{opcode: op, len: len, fin: fin})
       when op in 0x8..0xA and (len > 125 or fin == 0) do
    Logger.warning(
      "WebSocketFrameRecorder: control frame #{op} of #{len} bytes, fin #{fin}, on " <>
        "#{state.direction}; stopping recording for this session"
    )

    go_dead(state, "invalid_control_frame")
  end

  defp begin_frame(state, %{opcode: op}) when op in 0x3..0x7 or op in 0xB..0xF do
    Logger.warning(
      "WebSocketFrameRecorder: reserved opcode #{op} on #{state.direction}; " <>
        "stopping recording for this session"
    )

    go_dead(state, "reserved_opcode")
  end

  defp begin_frame(%{message: nil} = state, %{opcode: 0x0}) do
    Logger.warning(
      "WebSocketFrameRecorder: continuation frame with no message open on " <>
        "#{state.direction}; stopping recording for this session"
    )

    go_dead(state, "orphan_continuation")
  end

  defp begin_frame(state, %{fin: fin, rsv1: rsv1, opcode: op, len: len, mask: mask}) do
    {state, kind} =
      cond do
        op in [0x1, 0x2] ->
          # New data message. An already-open fragmented message at this
          # point is an RFC violation from the peer; what was captured of
          # it is recorded, marked truncated, since its bytes were relayed,
          # and recording goes on from this fresh message.
          state = record_open_message(state)

          compressed? = rsv1 == 1 and state.pmd?
          state = if compressed?, do: ensure_inflate(state), else: state

          message = %{
            type: if(op == 0x1, do: :text, else: :binary),
            pmd?: compressed?,
            tee: BodyTee.init(on_overflow: :truncate, threshold: capture_window(state)),
            inflated: 0
          }

          {%{state | message: message}, :data}

        op == 0x0 ->
          # Continuation of the open message (an orphan stopped above).
          {state, :data}

        true ->
          # Control frames (8-10, at most 125 bytes, fin=1): consumed, never
          # recorded. They legally interleave with fragmented messages —
          # kind :skip keeps them from finalizing the open data message in
          # end_frame/1.
          {state, :skip}
      end

    %{state | frame: %{remaining: len, mask: mask, fin: fin, kind: kind}}
  end

  # A zlib stream belongs to the process that called `:zlib.open/0`, and
  # using it from any other process fails with
  # `{:error, :not_on_controlling_process}`. These recorders are BUILT by
  # `Streaming.WebSocketUpgrade` in the connection process and then FED by
  # `Streaming.WebSocketRelay`'s per-direction processes, so the context
  # has to be opened where it will be used: on the first compressed
  # message, in the feeding process. Opening it in `new/3` made every
  # permessage-deflate session stop recording on its first frame.
  defp ensure_inflate(%{inflate: nil} = state) do
    z = :zlib.open()
    :ok = :zlib.inflateInit(z, -15)
    %{state | inflate: z}
  end

  defp ensure_inflate(state), do: state

  defp end_frame(%{frame: frame} = state) do
    state = %{state | frame: nil}

    if frame.kind == :data and frame.fin == 1 do
      finalize_message(state)
    else
      state
    end
  end

  # ---- message accumulation (bounded by the tee) ----

  defp feed_message(%{message: nil} = state, _chunk), do: state

  defp feed_message(%{message: %{pmd?: false} = msg} = state, chunk) do
    %{state | message: %{msg | tee: BodyTee.capture(msg.tee, chunk)}}
  end

  defp feed_message(%{message: %{pmd?: true} = msg} = state, chunk) do
    case inflate_chunk(state, chunk, msg) do
      {:ok, msg} ->
        %{state | message: msg}

      :ceiling ->
        Logger.warning(
          "WebSocketFrameRecorder: PMD message inflates past " <>
            "#{state.max_inflate_output} bytes on #{state.direction} (deflate bomb?); " <>
            "stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_ceiling")

      {:error, why} ->
        Logger.warning(
          "WebSocketFrameRecorder: PMD inflate failed on #{state.direction} " <>
            "(#{inspect(why)}); stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_error")
    end
  end

  defp finalize_message(%{message: msg} = state) do
    result =
      if msg.pmd? do
        # RFC 7692: the on-wire message omits the trailing 00 00 FF FF —
        # append it to flush the inflate stream at message end.
        case inflate_chunk(state, <<0x00, 0x00, 0xFF, 0xFF>>, msg) do
          {:ok, msg} -> {:ok, msg.tee}
          other -> other
        end
      else
        {:ok, msg.tee}
      end

    case result do
      {:ok, tee} ->
        state = %{state | message: nil}

        case BodyTee.finalize(tee) do
          {:inline, captured, total_size, truncated?} ->
            meta = capture_meta(state, captured, total_size, truncated?)
            safe_record(state, msg.type, captured, meta)

            state

          other ->
            # :truncate-mode tees can't reach file/discard/capture_failed
            # shapes; if one ever does, say so instead of recording garbage.
            Logger.error(
              "WebSocketFrameRecorder: unexpected tee finalize #{inspect(other)} " <>
                "on #{state.direction}; message not recorded"
            )

            state
        end

      :ceiling ->
        Logger.warning(
          "WebSocketFrameRecorder: PMD message inflates past " <>
            "#{state.max_inflate_output} bytes on #{state.direction} (deflate bomb?); " <>
            "stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_ceiling")

      {:error, why} ->
        Logger.warning(
          "WebSocketFrameRecorder: PMD inflate failed at message end on " <>
            "#{state.direction} (#{inspect(why)}); stopping recording for this session"
        )

        go_dead(state, "pmd_inflate_error")
    end
  end

  # How much of a message the tee holds: what is kept, and as much again for
  # the redaction patterns when there are any. Runs in `feed/2`, outside
  # `safe_record/4`, so it catches for itself: no failure may reach the relay.
  defp capture_window(state) do
    if WebSocketRecorder.redacts?(state.session_ctx, state.direction),
      do: 2 * state.capture_threshold,
      else: state.capture_threshold
  rescue
    e ->
      Logger.error("WebSocketFrameRecorder: redaction patterns not read: #{inspect(e)}")
      2 * state.capture_threshold
  catch
    kind, reason ->
      Logger.error(
        "WebSocketFrameRecorder: redaction patterns not read: #{kind} #{inspect(reason)}"
      )

      2 * state.capture_threshold
  end

  defp capture_meta(%{capture_threshold: keep}, captured, total_size, truncated?) do
    if byte_size(captured) > keep,
      do: %{total_size: total_size, truncated?: true, keep: keep},
      else: %{total_size: total_size, truncated?: truncated?}
  end

  # The open message is not recorded here: the stop is stamped on the
  # session instead, which says what the recorder could not follow.
  defp go_dead(state, reason) do
    release_inflate(state)
    safe_notify_stopped(state, reason)
    %{state | dead: true, buffer: <<>>, frame: nil, message: nil, inflate: nil}
  end

  # ---- incremental inflate ----

  # Feed one chunk of compressed bytes through the shared zlib context and
  # hand each slice of output to the message's tee as it is produced.
  # `:zlib.safeInflate/2` yields one bounded slice per call, so memory stays
  # flat even when a tiny input inflates enormously; the ceiling bounds the
  # CPU spent doing so. The slices used to be gathered for the whole chunk
  # first, which held up to the ceiling (16 MiB) at once for one 16 KiB
  # input.
  defp inflate_chunk(%{inflate: z, max_inflate_output: ceiling}, data, msg) do
    collect_inflate(z, :zlib.safeInflate(z, data), msg, ceiling)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp collect_inflate(z, {verb, out}, msg, ceiling) when verb in [:continue, :finished] do
    out_size = IO.iodata_length(out)
    inflated = msg.inflated + out_size

    cond do
      inflated > ceiling ->
        :ceiling

      out_size == 0 ->
        {:ok, msg}

      true ->
        msg = %{msg | tee: BodyTee.capture(msg.tee, out), inflated: inflated}

        if verb == :finished,
          do: {:ok, msg},
          else: collect_inflate(z, :zlib.safeInflate(z, []), msg, ceiling)
    end
  end

  # ---- masking ----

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

  # Incremental unmasking: a frame's payload arrives in arbitrary chunks,
  # so the mask key is rotated by the number of payload bytes already
  # consumed (mod 4) before the plain unmask.
  defp unmask_chunk(raw, nil), do: {raw, nil}

  defp unmask_chunk(raw, {key, offset}) do
    rotation = rem(offset, 4)

    rotated =
      if rotation == 0 do
        key
      else
        binary_part(key <> key, rotation, 4)
      end

    {unmask(raw, rotated), {key, offset + byte_size(raw)}}
  end

  defp bool_to_bit(true), do: 1
  defp bool_to_bit(false), do: 0

  # ---- recorder bridge ----

  defp safe_record(state, type, payload, meta) do
    emit_message_telemetry(state, meta)

    try do
      state.record_fun.(
        state.session_ctx || state.session_id,
        state.direction,
        type,
        payload,
        meta
      )
    rescue
      e ->
        Logger.error("WebSocketFrameRecorder.safe_record/4 failed: #{inspect(e)}")
    catch
      kind, reason ->
        Logger.error("WebSocketFrameRecorder.safe_record/4 caught #{kind}: #{inspect(reason)}")
    end

    :ok
  end

  # Feature 033 (contract C1): per-direction WebSocket message counts for the
  # Metrics tab. This is the frame-boundary path — a complete (possibly
  # fragmented, possibly deflated) message has just been assembled — so it
  # costs the relay's `direction_loop/6` nothing extra; the parse already
  # happened for recording. `total_size` is the DECODED message size, which is
  # what an operator reading "messages relayed" expects.
  #
  # Documented limitation: a tenant with WebSocket recording disabled builds
  # no frame recorders, so message counts are absent for it. Sessions, bytes
  # and upgrade latency are still measured — those come off the relay summary.
  defp emit_message_telemetry(state, meta) do
    :telemetry.execute(
      [:alternera, :streaming, :websocket, :message],
      %{count: 1, bytes: Map.get(meta, :total_size, 0)},
      %{
        tenant_id: session_tenant_id(state),
        direction: telemetry_direction(state.direction)
      }
    )

    :ok
  rescue
    _ -> :ok
  end

  defp session_tenant_id(%{session_ctx: %{tenant_id: tenant_id}}), do: tenant_id
  defp session_tenant_id(_), do: nil

  defp telemetry_direction(:client_to_server), do: :c2u
  defp telemetry_direction(:server_to_client), do: :u2c

  # Gap visibility (L1.2): stamp recording stops on the session row so a
  # recording gap never looks like "no traffic". Failure to notify must
  # not affect the relay (same contract as safe_record/4).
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
