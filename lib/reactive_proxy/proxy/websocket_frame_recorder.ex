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
  """

  alias ReactiveProxy.Proxy.WebSocketRecorder

  require Logger

  @type direction :: :client_to_server | :server_to_client

  @type t :: %__MODULE__{
          session_id: String.t(),
          direction: direction(),
          mask_expected: boolean(),
          buffer: binary(),
          fragment: nil | {:text | :binary, iodata(), 0 | 1},
          inflate: nil | :zlib.zstream(),
          dead: boolean()
        }

  defstruct [
    :session_id,
    :direction,
    :mask_expected,
    :inflate,
    buffer: <<>>,
    fragment: nil,
    dead: false
  ]

  @doc """
  Build a new recorder state.

  ## Options

    * `:pmd` — boolean. `true` when the negotiated WebSocket extensions
      include `permessage-deflate` for this direction; the recorder
      sets up a zlib inflate context per RFC 7692.
  """
  @spec new(String.t(), direction(), keyword()) :: t()
  def new(session_id, direction, opts \\ []) do
    pmd? = Keyword.get(opts, :pmd, false)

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
      direction: direction,
      mask_expected: direction == :client_to_server,
      inflate: inflate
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

  defp drain(%{buffer: buf} = state) do
    case parse_frame(buf, state.mask_expected) do
      :need_more ->
        state

      :malformed ->
        Logger.debug(
          "WebSocketFrameRecorder: malformed frame on #{state.direction}; " <>
            "stopping recording for this session"
        )

        close(state)
        %{state | dead: true, buffer: <<>>, fragment: nil, inflate: nil}

      {:ok, frame, rest} ->
        state = %{state | buffer: rest}
        drain(handle_frame(state, frame))
    end
  end

  # Parse one WebSocket frame from the buffer. Returns:
  #   :need_more — buffer doesn't contain a complete frame
  #   :malformed — frame is structurally invalid (bad mask bit etc.)
  #   {:ok, %{fin, rsv1, opcode, payload}, rest}
  defp parse_frame(
         <<fin::1, rsv1::1, _rsv23::2, opcode::4, mask_bit::1, len::7, rest::binary>>,
         mask_expected
       ) do
    cond do
      mask_bit == bool_to_bit(mask_expected) ->
        case extract_length(rest, len) do
          {:ok, payload_len, after_len} ->
            extract_payload(after_len, payload_len, mask_bit, fin, rsv1, opcode)

          :need_more ->
            :need_more
        end

      true ->
        :malformed
    end
  end

  defp parse_frame(_, _), do: :need_more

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

    case decompress(state, p, rsv1) do
      {:ok, data} ->
        safe_record(state, type, data)
        state

      :error ->
        # Decompress failed — stop recording but keep state.fragment cleared.
        close(state)
        %{state | dead: true, inflate: nil}
    end
  end

  # Start of a fragmented data message (FIN=0, opcode=text/binary).
  defp handle_frame(state, %{fin: 0, opcode: op, payload: p, rsv1: rsv1})
       when op in [0x1, 0x2] do
    type = if op == 0x1, do: :text, else: :binary
    %{state | fragment: {type, [p], rsv1}}
  end

  # Continuation frame (opcode=0). Append to current fragment.
  defp handle_frame(state, %{fin: fin, opcode: 0, payload: p}) do
    case state.fragment do
      {type, parts, rsv1} ->
        parts = parts ++ [p]

        if fin == 1 do
          combined = IO.iodata_to_binary(parts)

          case decompress(state, combined, rsv1) do
            {:ok, data} ->
              safe_record(state, type, data)
              %{state | fragment: nil}

            :error ->
              close(state)
              %{state | dead: true, inflate: nil, fragment: nil}
          end
        else
          %{state | fragment: {type, parts, rsv1}}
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

  # PMD-encoded payload — append RFC 7692 trailer + inflate.
  defp decompress(%{inflate: z}, payload, 1) when z != nil do
    try do
      data =
        z
        |> :zlib.inflate(<<payload::binary, 0x00, 0x00, 0xFF, 0xFF>>)
        |> IO.iodata_to_binary()

      {:ok, data}
    catch
      _, _ -> :error
    end
  end

  defp decompress(_state, payload, _rsv1), do: {:ok, payload}

  # ---- recorder bridge ----

  defp safe_record(state, type, payload) do
    try do
      WebSocketRecorder.record_message(state.session_id, state.direction, type, payload)
    rescue
      e ->
        Logger.error("WebSocketFrameRecorder.safe_record/3 failed: #{inspect(e)}")
    catch
      kind, reason ->
        Logger.error("WebSocketFrameRecorder.safe_record/3 caught #{kind}: #{inspect(reason)}")
    end

    :ok
  end
end
