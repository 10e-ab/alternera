defmodule ReactiveProxy.Proxy.Streaming.H2FlowControl do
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

  Used by `Streaming.H2Codec` (one instance per side).

  See `specs/022-byte-faithful-http/contracts/internal-modules.md`.
  """

  @rfc_default_window 65_535
  @max_window 2_147_483_647

  defstruct connection_send: @rfc_default_window,
            connection_recv: @rfc_default_window,
            stream_send: %{},
            stream_recv: %{},
            connection_drained: 0,
            stream_drained: %{},
            initial_window_size: @rfc_default_window

  @opaque t :: %__MODULE__{
            connection_send: integer,
            connection_recv: non_neg_integer,
            stream_send: %{pos_integer => integer},
            stream_recv: %{pos_integer => non_neg_integer},
            connection_drained: non_neg_integer,
            stream_drained: %{pos_integer => non_neg_integer},
            initial_window_size: non_neg_integer
          }

  @spec new(pos_integer) :: t()
  def new(initial_window_size)
      when is_integer(initial_window_size) and initial_window_size >= 0 do
    %__MODULE__{
      connection_send: @rfc_default_window,
      connection_recv: @rfc_default_window,
      initial_window_size: initial_window_size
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

  @spec apply_window_update(t(), non_neg_integer, pos_integer) ::
          {:ok, t()} | {:error, :overflow}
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

  @spec record_recv(t(), pos_integer, pos_integer) :: t()
  def record_recv(%__MODULE__{} = fc, stream_id, bytes)
      when is_integer(stream_id) and stream_id > 0 and is_integer(bytes) and bytes > 0 do
    stream_recv = Map.get(fc.stream_recv, stream_id, fc.initial_window_size)
    stream_drained = Map.get(fc.stream_drained, stream_id, 0)

    %__MODULE__{
      fc
      | connection_recv: fc.connection_recv - bytes,
        connection_drained: fc.connection_drained + bytes,
        stream_recv: Map.put(fc.stream_recv, stream_id, stream_recv - bytes),
        stream_drained: Map.put(fc.stream_drained, stream_id, stream_drained + bytes)
    }
  end

  @spec window_update_to_send(t(), non_neg_integer) ::
          {:ok, pos_integer} | :no_update_needed
  def window_update_to_send(%__MODULE__{} = fc, 0) do
    threshold = div(@rfc_default_window, 2)

    if fc.connection_drained > threshold do
      {:ok, fc.connection_drained}
    else
      :no_update_needed
    end
  end

  def window_update_to_send(%__MODULE__{} = fc, stream_id)
      when is_integer(stream_id) and stream_id > 0 do
    # Use the RFC default as the threshold base, NOT `fc.initial_window_size`.
    # `fc.initial_window_size` tracks the PEER's advertised initial window
    # (what they accept on streams we send to) — irrelevant to when WE
    # should send WINDOW_UPDATE for our recv side. The peer's send window
    # was sized from OUR advertised initial window in SETTINGS; if we
    # haven't advertised an override they assume RFC default 65,535.
    # Triggering at half the RFC default keeps the peer's send window
    # replenished frequently regardless of what they advertised on their
    # side. (Real upstreams — e.g. Cloudflare-fronted hosts — advertise
    # 1 MiB, which made the old threshold 512 KiB and stalled streams
    # at exactly 65,535 bytes since we never drained enough to trigger
    # an update under the peer's value.)
    threshold = div(@rfc_default_window, 2)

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
