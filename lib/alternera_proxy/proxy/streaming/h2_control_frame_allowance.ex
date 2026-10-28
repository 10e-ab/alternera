defmodule AlterneraProxy.Proxy.Streaming.H2ControlFrameAllowance do
  @moduledoc """
  How many frames an HTTP/2 peer may send that make us write or that carry no
  progress: a burst, refilled at a steady rate, per connection. Both ends keep
  one, `H2HolderCodec` for its client and `H2ConnectionHolder` for its
  upstream.

  DATA is bounded by the receive windows we grant. The frames counted here
  are not bounded by anything else:

    * PING and SETTINGS without the ACK flag: each one makes us write an ACK
      (CVE-2019-9512, CVE-2019-9515);
    * DATA with an empty payload and no END_STREAM, PRIORITY, PRIORITY_UPDATE,
      a WINDOW_UPDATE for a stream that was never opened, and an empty
      CONTINUATION: each one costs a parse and a dispatch and moves nothing
      along (CVE-2019-9518). An empty CONTINUATION never leaves
      `H2FrameRouter`; the caller charges `H2FrameRouter.take_empty_continuations/1`.

  A WINDOW_UPDATE for a stream already closed is not counted. A peer still
  crediting the bytes it read when the stream ended sends them as a matter
  of course: a browser's last WINDOW_UPDATE for a response often lands after
  our END_STREAM, so on a busy connection they alone outrun the refill. Each
  costs a map lookup, like a frame type the router skips.

  The bucket is counted in thousandths of a frame so the refill needs no
  floats, the same as the codec's client-reset allowance. Past it the owner
  answers GOAWAY(ENHANCE_YOUR_CALM) and closes the connection.
  """

  # The burst covers a peer that pings or tweaks SETTINGS in a run (gRPC's
  # BDP probe pings once per read burst); the rate one that keeps doing it
  # for the life of the connection. A flood runs at many thousands a second.
  @burst 1_000
  @refill_per_second 100

  defstruct [:burst_milli, :refill_per_second, :tokens_milli, :at_ms]

  @opaque t :: %__MODULE__{
            burst_milli: non_neg_integer(),
            refill_per_second: non_neg_integer(),
            tokens_milli: non_neg_integer(),
            at_ms: integer()
          }

  @doc "The defaults: `%{burst: 1000, refill_per_second: 100}`."
  @spec defaults() :: %{burst: pos_integer(), refill_per_second: pos_integer()}
  def defaults, do: %{burst: @burst, refill_per_second: @refill_per_second}

  @doc """
  A full bucket. `opts` may carry `:control_frame_burst` and
  `:control_frame_refill_per_second` (tests lower them).
  """
  @spec new(keyword(), integer()) :: t()
  def new(opts \\ [], now_ms \\ System.monotonic_time(:millisecond)) do
    burst_milli = 1_000 * Keyword.get(opts, :control_frame_burst, @burst)

    %__MODULE__{
      burst_milli: burst_milli,
      refill_per_second: Keyword.get(opts, :control_frame_refill_per_second, @refill_per_second),
      tokens_milli: burst_milli,
      at_ms: now_ms
    }
  end

  @doc """
  Whether `frame`, as `H2FrameRouter` emits it, is one the allowance counts.
  `never_opened?` answers, for a stream id, whether that stream was never
  opened on the connection (RFC 9113 §5.1 "idle").
  """
  @spec counts?(tuple(), (pos_integer() -> boolean())) :: boolean()
  def counts?({:ping, false, _payload}, _never_opened?), do: true
  def counts?({:settings, false, _settings}, _never_opened?), do: true
  def counts?({:data, _sid, false, <<>>, _flow_size}, _never_opened?), do: true
  def counts?({:priority, _sid, _dep}, _never_opened?), do: true
  def counts?({:priority_update, _sid, _payload}, _never_opened?), do: true

  def counts?({:window_update, sid, _increment}, never_opened?),
    do: sid != 0 and never_opened?.(sid)

  def counts?(_frame, _never_opened?), do: false

  @doc """
  Spend `count` frames. `{:ok, allowance}` while the bucket holds them,
  `:spent` once it does not.
  """
  @spec charge(t(), non_neg_integer(), integer()) :: {:ok, t()} | :spent
  def charge(allowance, count, now_ms \\ System.monotonic_time(:millisecond))

  def charge(allowance, 0, _now_ms), do: {:ok, allowance}

  def charge(%__MODULE__{} = allowance, count, now_ms) do
    refill = max(now_ms - allowance.at_ms, 0) * allowance.refill_per_second
    tokens = min(allowance.tokens_milli + refill, allowance.burst_milli)
    cost = 1_000 * count

    if tokens >= cost do
      {:ok, %{allowance | tokens_milli: tokens - cost, at_ms: now_ms}}
    else
      :spent
    end
  end

  @doc "The allowance in words, for the log line that ends a connection."
  @spec describe(t()) :: String.t()
  def describe(%__MODULE__{} = allowance) do
    "#{div(allowance.burst_milli, 1_000)} plus #{allowance.refill_per_second}/s"
  end
end
