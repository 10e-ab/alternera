defmodule Alternera.Proxy.Streaming.H2FlowControl do
  @moduledoc """
  Per-side connection-level + per-stream HTTP/2 flow-control window
  bookkeeping.

  `consume_send/3` is called before sending DATA; decrements both the
  connection-level and per-stream send windows and returns
  `{:error, :insufficient_window}` when either is exhausted (caller queues).
  `apply_window_update/3` applies received WINDOW_UPDATE frames (stream_id 0
  = connection). `record_recv/3` decrements recv windows.
  `window_update_to_send/2` decides when to emit a WINDOW_UPDATE upstream.
  `apply_settings/2` applies INITIAL_WINDOW_SIZE deltas to existing streams
  per RFC 7540 §6.5.2.

  The receive windows are what the peer may still send: the size it was
  advertised (`new/2`, `grow_connection_recv/2`), less the DATA recorded,
  plus every WINDOW_UPDATE the caller reports with `window_update_sent/3`.
  `check_recv/3` answers whether a DATA frame fits them, before it is
  recorded. A peer that honours flow control never fails it, because a
  WINDOW_UPDATE is counted here no later than the peer can see it.

  Receive-side backpressure (credit-on-ack, used by `H2ConnectionHolder`):
  `record_recv_unacked/3` records received bytes as dispatched-but-unacked —
  the recv windows shrink but the drained counters that drive
  `window_update_to_send/2` do NOT advance until `ack_recv/3` confirms the
  consumer actually wrote (or bounded-queued) the bytes toward the inbound
  side. `credit_unacked_on_release/2` folds a closing stream's outstanding
  unacked bytes into the connection-level accounting so the shared
  connection window can't leak when a stream dies mid-flight.

  Used by `Streaming.H2Codec` (one instance per side).

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  @rfc_default_window 65_535
  @max_window 2_147_483_647
  # The most stream WINDOW_UPDATEs one window of DATA earns once
  # `pace_stream_credit/1` is applied.
  @stream_credits_per_window 32

  defstruct connection_send: @rfc_default_window,
            connection_recv: @rfc_default_window,
            stream_send: %{},
            stream_recv: %{},
            connection_drained: 0,
            stream_drained: %{},
            connection_unacked: 0,
            stream_unacked: %{},
            initial_window_size: @rfc_default_window,
            local_initial_window_size: @rfc_default_window,
            stream_credit_threshold: div(@rfc_default_window, 2),
            connection_credit_threshold: div(@rfc_default_window, 2)

  @opaque t :: %__MODULE__{
            connection_send: integer,
            connection_recv: integer,
            stream_send: %{pos_integer => integer},
            stream_recv: %{pos_integer => integer},
            connection_drained: non_neg_integer,
            stream_drained: %{pos_integer => non_neg_integer},
            connection_unacked: non_neg_integer,
            stream_unacked: %{pos_integer => non_neg_integer},
            initial_window_size: non_neg_integer,
            local_initial_window_size: non_neg_integer,
            stream_credit_threshold: non_neg_integer,
            connection_credit_threshold: non_neg_integer
          }

  @doc """
  The most DATA one socket write carries, on either side of a connection:
  four frames at the 16 KiB default frame size, the size of one read on the
  HTTP/1.1 path. `H2ConnectionHolder` writes request DATA to the upstream in
  pieces of this size and `H2HolderCodec` response DATA to the client; the
  codec also merges a client's request DATA frames up to it.
  """
  @spec max_write_bytes() :: pos_integer
  def max_write_bytes, do: 65_536

  @doc """
  `initial_window_size` is the PEER's advertised SETTINGS_INITIAL_WINDOW_SIZE
  (sizes OUR per-stream send windows; later overwritten by `apply_settings/2`).
  `local_initial_window_size` is the value WE advertised in our own SETTINGS
  frame — it sizes OUR per-stream receive-window bookkeeping in
  `record_recv/3`. Never derive our-side values from `initial_window_size`.
  """
  @spec new(non_neg_integer, non_neg_integer) :: t()
  def new(initial_window_size, local_initial_window_size \\ @rfc_default_window)
      when is_integer(initial_window_size) and initial_window_size >= 0 and
             is_integer(local_initial_window_size) and local_initial_window_size >= 0 do
    %__MODULE__{
      connection_send: @rfc_default_window,
      connection_recv: @rfc_default_window,
      initial_window_size: initial_window_size,
      local_initial_window_size: local_initial_window_size
    }
  end

  @spec consume_send(t(), pos_integer, pos_integer) ::
          {:ok, t()} | {:error, :insufficient_window}
  def consume_send(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    case Map.fetch(fc.stream_send, stream_id) do
      :error ->
        {:error, :insufficient_window}

      {:ok, stream_window} when stream_window < bytes ->
        {:error, :insufficient_window}

      {:ok, _stream_window} when fc.connection_send < bytes ->
        {:error, :insufficient_window}

      {:ok, stream_window} ->
        {:ok,
         %__MODULE__{
           fc
           | connection_send: fc.connection_send - bytes,
             stream_send: Map.put(fc.stream_send, stream_id, stream_window - bytes)
         }}
    end
  end

  @doc """
  Debit ONLY the connection-level send window for synthetic DATA (mock or
  bridge-refusal responses) that is not gated by a per-stream send window.

  These bytes still consume the peer's real connection-level receive window,
  so we must account for them: otherwise, when the peer later credits them
  back via `WINDOW_UPDATE(stream 0)`, `apply_window_update/3` inflates
  `connection_send` above the peer's true window. The drift is cumulative
  across every synthetic response on the connection and eventually lets a
  proxied response overrun the peer's window → `GOAWAY(FLOW_CONTROL_ERROR)`,
  killing every stream on the connection. The value may go negative (we have
  transiently oversent the connection window); subsequent WINDOW_UPDATEs
  restore it and `available_send/2` floors real sends at 0 until it does.
  """
  @spec consume_connection_send(t(), non_neg_integer) :: t()
  def consume_connection_send(%__MODULE__{} = fc, bytes)
      when is_integer(bytes) and bytes >= 0 do
    %__MODULE__{fc | connection_send: fc.connection_send - bytes}
  end

  @doc """
  Bytes that may be sent *right now* on `stream_id` — the lesser of the
  per-stream and connection send windows, floored at 0. Callers send a partial
  DATA frame of this size when a whole chunk doesn't fit (RFC 7540 §6.9), rather
  than buffering the chunk and leaving the window unused.
  """
  @spec available_send(t(), pos_integer) :: non_neg_integer
  def available_send(%__MODULE__{} = fc, stream_id) do
    stream_window = Map.get(fc.stream_send, stream_id, 0)
    max(0, min(stream_window, fc.connection_send))
  end

  @spec apply_window_update(t(), non_neg_integer, non_neg_integer) ::
          {:ok, t()} | {:error, :overflow | :zero_increment}
  def apply_window_update(%__MODULE__{}, stream_id, 0)
      when is_integer(stream_id) and stream_id >= 0 do
    # RFC 7540 §6.9: a WINDOW_UPDATE increment of 0 is a PROTOCOL_ERROR —
    # stream error when stream_id > 0, connection error when stream_id == 0.
    # Surfaced as an error tuple (alongside :overflow) so callers can RST
    # the stream / GOAWAY the connection instead of crashing on a
    # FunctionClauseError.
    {:error, :zero_increment}
  end

  def apply_window_update(%__MODULE__{} = fc, 0, increment)
      when is_integer(increment) and increment > 0 do
    new_value = fc.connection_send + increment

    if new_value > @max_window do
      {:error, :overflow}
    else
      {:ok, %__MODULE__{fc | connection_send: new_value}}
    end
  end

  def apply_window_update(%__MODULE__{} = fc, stream_id, increment)
      when is_integer(stream_id) and stream_id > 0 and
             is_integer(increment) and increment > 0 do
    current = Map.get(fc.stream_send, stream_id, 0)
    new_value = current + increment

    if new_value > @max_window do
      {:error, :overflow}
    else
      {:ok, %__MODULE__{fc | stream_send: Map.put(fc.stream_send, stream_id, new_value)}}
    end
  end

  @doc """
  Whether `bytes` of DATA on `stream_id` fit the receive windows the peer
  was given. Ask before recording the frame. Stream 0 asks about the
  connection alone, for DATA on a stream that is no longer tracked.

  RFC 9113 §6.9.1 makes an overrun a FLOW_CONTROL_ERROR: of the connection
  for `:connection_window`, of the stream (or the connection) for
  `:stream_window`.
  """
  @spec check_recv(t(), non_neg_integer, non_neg_integer) ::
          :ok | {:error, :connection_window | :stream_window}
  def check_recv(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id >= 0 and is_integer(bytes) and bytes >= 0 do
    cond do
      bytes > fc.connection_recv ->
        {:error, :connection_window}

      stream_id > 0 and
          bytes > Map.get(fc.stream_recv, stream_id, fc.local_initial_window_size) ->
        {:error, :stream_window}

      true ->
        :ok
    end
  end

  @doc """
  Raise the connection-level receive window by `increment`: the caller sent
  a WINDOW_UPDATE on stream 0 that lifts the window above the RFC default,
  rather than one that returns DATA already consumed.
  """
  @spec grow_connection_recv(t(), pos_integer) :: t()
  def grow_connection_recv(%__MODULE__{} = fc, increment)
      when is_integer(increment) and increment > 0 do
    %__MODULE__{fc | connection_recv: fc.connection_recv + increment}
  end

  @doc """
  The caller sent the WINDOW_UPDATE that `window_update_to_send/2` asked
  for: the peer may send `increment` more at that level (stream 0 = the
  connection), and the drained count that produced it starts again.
  """
  @spec window_update_sent(t(), non_neg_integer, pos_integer) :: t()
  def window_update_sent(%__MODULE__{} = fc, 0, increment)
      when is_integer(increment) and increment > 0 do
    %__MODULE__{fc | connection_recv: fc.connection_recv + increment, connection_drained: 0}
  end

  def window_update_sent(%__MODULE__{} = fc, stream_id, increment)
      when is_integer(stream_id) and stream_id > 0 and is_integer(increment) and increment > 0 do
    stream_recv = Map.get(fc.stream_recv, stream_id, fc.local_initial_window_size)

    %__MODULE__{
      fc
      | stream_recv: Map.put(fc.stream_recv, stream_id, stream_recv + increment),
        stream_drained: Map.put(fc.stream_drained, stream_id, 0)
    }
  end

  @spec record_recv(t(), pos_integer, pos_integer) :: t()
  def record_recv(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    # OUR-side recv window starts from the value WE advertised
    # (local_initial_window_size), NOT `fc.initial_window_size` — that field
    # tracks the PEER's advertised value (see new/2 doc + apply_settings/2).
    stream_recv = Map.get(fc.stream_recv, stream_id, fc.local_initial_window_size)
    stream_drained = Map.get(fc.stream_drained, stream_id, 0)

    %__MODULE__{
      fc
      | connection_recv: fc.connection_recv - bytes,
        connection_drained: fc.connection_drained + bytes,
        stream_recv: Map.put(fc.stream_recv, stream_id, stream_recv - bytes),
        stream_drained: Map.put(fc.stream_drained, stream_id, stream_drained + bytes)
    }
  end

  @doc """
  Record bytes received on `stream_id` as dispatched-but-unacked. The recv
  windows shrink immediately (the bytes ARE on our side of the wire) but —
  unlike `record_recv/3` — the drained counters that drive
  `window_update_to_send/2` only advance once `ack_recv/3` confirms the
  consumer wrote (or bounded-queued) the bytes toward the inbound side.
  This chains WINDOW_UPDATE crediting to the slowest consumer instead of
  decoupling it from consumption (the unbounded-mailbox OOM).
  """
  @spec record_recv_unacked(t(), pos_integer, pos_integer) :: t()
  def record_recv_unacked(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    stream_recv = Map.get(fc.stream_recv, stream_id, fc.local_initial_window_size)

    %__MODULE__{
      fc
      | connection_recv: fc.connection_recv - bytes,
        connection_unacked: fc.connection_unacked + bytes,
        stream_recv: Map.put(fc.stream_recv, stream_id, stream_recv - bytes),
        stream_unacked: Map.update(fc.stream_unacked, stream_id, bytes, &(&1 + bytes))
    }
  end

  @doc """
  Record `bytes` received on `stream_id` of which `held` are credited to the
  STREAM only later, by `credit_held/3`. The connection-level accounting
  advances at once, exactly as in `record_recv/3`, and so does the stream's
  for the `bytes - held` that are not held (frame padding).

  Used by `H2HolderCodec` for a same-protocol (H2→H2) upload: the stream's
  WINDOW_UPDATE waits until the upstream holder has written the bytes, which
  bounds what one stream can have queued towards a slow upstream at the
  stream window, while the connection window keeps flowing so the client's
  other streams are not held up behind it. The caller keeps the count of held
  bytes (it dies with the caller's stream entry, so a release needs no
  clean-up here) and must not credit more than it recorded.
  """
  @spec record_recv_held(t(), pos_integer, pos_integer, non_neg_integer) :: t()
  def record_recv_held(%__MODULE__{} = fc, stream_id, bytes, held)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 and
             is_integer(held) and held >= 0 and held <= bytes do
    stream_recv = Map.get(fc.stream_recv, stream_id, fc.local_initial_window_size)
    stream_drained = Map.get(fc.stream_drained, stream_id, 0)

    %__MODULE__{
      fc
      | connection_recv: fc.connection_recv - bytes,
        connection_drained: fc.connection_drained + bytes,
        stream_recv: Map.put(fc.stream_recv, stream_id, stream_recv - bytes),
        stream_drained: Map.put(fc.stream_drained, stream_id, stream_drained + bytes - held)
    }
  end

  @doc """
  Credit `bytes` that `record_recv_held/4` held back to `stream_id`, so that
  `window_update_to_send/2` can hand them to the peer. Stream level only —
  the connection was credited on receipt.
  """
  @spec credit_held(t(), pos_integer, pos_integer) :: t()
  def credit_held(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    stream_drained = Map.get(fc.stream_drained, stream_id, 0)

    %__MODULE__{
      fc
      | stream_drained: Map.put(fc.stream_drained, stream_id, stream_drained + bytes)
    }
  end

  @doc """
  Connection-level-only variant of `record_recv/3` for DATA arriving on a
  stream we have already released (e.g. racing our own RST_STREAM). The bytes
  still count against — and must be credited back to — the shared connection
  window, but no consumer will ever ack them and the stream-level
  bookkeeping is gone; resurrecting it would leak map entries per stream.
  """
  @spec record_recv_orphan(t(), pos_integer) :: t()
  def record_recv_orphan(%__MODULE__{} = fc, bytes) when is_integer(bytes) and bytes > 0 do
    %__MODULE__{
      fc
      | connection_recv: fc.connection_recv - bytes,
        connection_drained: fc.connection_drained + bytes
    }
  end

  @doc """
  Acknowledge that `bytes` previously recorded via `record_recv_unacked/3`
  have been consumed (written / bounded-queued toward the inbound side):
  moves them from the unacked to the drained accounting so
  `window_update_to_send/2` can credit the peer. Clamped to the stream's
  outstanding unacked count — a late or duplicate ack can never inflate the
  window. No-op when the stream has no unacked entry (it was already
  credited by `credit_unacked_on_release/2`).
  """
  @spec ack_recv(t(), pos_integer, pos_integer) :: t()
  def ack_recv(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    case Map.get(fc.stream_unacked, stream_id, 0) do
      0 ->
        fc

      unacked ->
        take = min(unacked, bytes)
        stream_drained = Map.get(fc.stream_drained, stream_id, 0)

        %__MODULE__{
          fc
          | connection_unacked: max(fc.connection_unacked - take, 0),
            connection_drained: fc.connection_drained + take,
            stream_unacked: Map.put(fc.stream_unacked, stream_id, unacked - take),
            stream_drained: Map.put(fc.stream_drained, stream_id, stream_drained + take)
        }
    end
  end

  @doc """
  Credit the CONNECTION-level accounting for a closing stream's
  dispatched-but-unacked bytes and drop its unacked entry. The stream-level
  window dies with the stream (no stream WINDOW_UPDATE can be sent for it),
  but the bytes still occupy the shared connection window — without this
  credit the connection window leaks on every stream torn down mid-flight
  and the whole holder starves. Late `ack_recv/3` calls for the released
  stream become no-ops.
  """
  @spec credit_unacked_on_release(t(), pos_integer) :: t()
  def credit_unacked_on_release(%__MODULE__{} = fc, stream_id)
      when is_integer(stream_id) and stream_id > 0 do
    {unacked, stream_unacked} = Map.pop(fc.stream_unacked, stream_id, 0)

    %__MODULE__{
      fc
      | stream_unacked: stream_unacked,
        connection_unacked: max(fc.connection_unacked - unacked, 0),
        connection_drained: fc.connection_drained + unacked
    }
  end

  @doc """
  Spread stream WINDOW_UPDATEs in proportion to the window we advertised,
  for a side whose peer may not read them as they arrive: past a thirty-second
  of `local_initial_window_size`, never below half the RFC default.

  Each update is a message to the peer's stream, and a stream that is busy
  sending may not read them until its send window runs out, so one window can
  leave window/threshold of them unread. At 4 MiB and half the RFC default
  that was 128, past the 100 at which Bandit 1.14 resets a stream with
  ENHANCE_YOUR_CALM; a thirty-second of the window bounds it at 32. It stops
  well short of the usual half window because an update is also what a blocked
  sender waits for: Bandit fails a send 15 seconds after it blocks, so a
  consumer has to drain one threshold in that time, about 9 KiB/s at 128 KiB
  where half the window would ask for 140 KiB/s.
  """
  @spec pace_stream_credit(t()) :: t()
  def pace_stream_credit(%__MODULE__{} = fc) do
    paced = div(fc.local_initial_window_size, @stream_credits_per_window)

    %__MODULE__{fc | stream_credit_threshold: max(fc.stream_credit_threshold, paced)}
  end

  @doc """
  Spread connection WINDOW_UPDATEs in proportion to the connection window
  the caller lifted the peer to (`window`): past a thirty-second of it, never
  below half the RFC default.

  Every update is a frame of its own on the wire, and at half the RFC default
  a body earned one for every two 16 KiB DATA frames: 1,024 writes for 32 MiB.
  A thirty-second of a 4 MiB window is 128 KiB and of 16 MiB 512 KiB, which
  leaves the peer at least 31/32 of the window to send into while one update
  is outstanding.
  """
  @spec pace_connection_credit(t(), pos_integer) :: t()
  def pace_connection_credit(%__MODULE__{} = fc, window) when is_integer(window) and window > 0 do
    paced = div(window, @stream_credits_per_window)

    %__MODULE__{fc | connection_credit_threshold: max(fc.connection_credit_threshold, paced)}
  end

  @spec window_update_to_send(t(), non_neg_integer) ::
          {:ok, pos_integer} | :no_update_needed
  def window_update_to_send(%__MODULE__{} = fc, 0) do
    threshold = fc.connection_credit_threshold

    if fc.connection_drained > threshold do
      {:ok, fc.connection_drained}
    else
      :no_update_needed
    end
  end

  def window_update_to_send(%__MODULE__{} = fc, stream_id)
      when is_integer(stream_id) and stream_id > 0 do
    # The threshold never derives from `fc.initial_window_size`. That field
    # tracks the PEER's advertised initial window (what they accept on streams
    # we send to) — irrelevant to when WE should send WINDOW_UPDATE for our
    # recv side. The peer's send window was sized from OUR advertised initial
    # window in SETTINGS; if we haven't advertised an override they assume RFC
    # default 65,535. It stands at half the RFC default until
    # `pace_stream_credit/1`, which keeps the peer's send window replenished
    # frequently regardless of what they advertised on their side. (Real
    # upstreams — e.g. Cloudflare-fronted hosts — advertise 1 MiB, which made
    # a threshold of half the peer's value 512 KiB and stalled streams at
    # exactly 65,535 bytes since we never drained enough to trigger an update
    # under the peer's value.)
    threshold = fc.stream_credit_threshold

    case Map.get(fc.stream_drained, stream_id, 0) do
      drained when drained > threshold -> {:ok, drained}
      _ -> :no_update_needed
    end
  end

  @spec apply_settings(t(), %{atom => integer}) :: t()
  def apply_settings(%__MODULE__{} = fc, settings) when is_map(settings) do
    case Map.fetch(settings, :initial_window_size) do
      {:ok, new_init} when is_integer(new_init) and new_init >= 0 ->
        delta = new_init - fc.initial_window_size
        adjusted_stream_send = adjust_streams(fc.stream_send, delta)

        %__MODULE__{
          fc
          | initial_window_size: new_init,
            stream_send: adjusted_stream_send
        }

      _ ->
        fc
    end
  end

  defp adjust_streams(stream_send, 0), do: stream_send

  defp adjust_streams(stream_send, delta) do
    Map.new(stream_send, fn {stream_id, window} -> {stream_id, window + delta} end)
  end
end
