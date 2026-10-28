defmodule AlterneraProxy.Proxy.Streaming.BodyRateFloor do
  @moduledoc """
  Deadline arithmetic for reading an inbound request body: an idle bound AND a
  throughput floor in one value, shared by every inbound body path (the H2→H1
  translator, the H1→H1 pumps, the H1→H2 drain, the body prebuffer, and the H2
  codec's own streams, which check it from a per-stream timer since their
  frames arrive as messages rather than blocking reads).

  The idle bound alone (`read_timeout_ms`) closes the "client went silent"
  case but not the slow drip: one real byte just inside every idle window holds
  an upstream pool worker forever at a cost of a few bytes a minute
  (R.U.D.Y.). The floor closes that with Apache `mod_reqtimeout`'s `MinRate`
  rule — progress EXTENDS the deadline by `bytes / min_rate` seconds instead of
  resetting it — clamped so the deadline never runs further ahead than one idle
  window. That clamp is what keeps the idle bound exactly as it was: a client
  above the floor sees no change at all, a client at the floor keeps pace, and
  a one-byte drip earns two milliseconds per frame and dies on its second one.
  The first byte still gets a full idle window of grace.

  Time the proxy spends blocked on something OTHER than the client — the
  upstream socket write, a flow-control pause — must be handed back with
  `exclude/2`, or a slow upstream would make a healthy client look slow. The
  floor measures only the time the proxy was actually waiting on the client.

  `min_rate == 0` disables the floor; the value then degenerates to the plain
  idle deadline the loops had before.

  Pure: every function takes `now` (monotonic milliseconds) so the arithmetic
  is unit-tested without sockets or sleeps; the loops pass `now/0`.
  """

  @enforce_keys [:deadline, :idle_ms, :min_rate, :last_progress]
  defstruct [:deadline, :idle_ms, :min_rate, :last_progress, carry: 0]

  @type t :: %__MODULE__{
          deadline: integer(),
          idle_ms: pos_integer(),
          min_rate: non_neg_integer(),
          last_progress: integer(),
          carry: non_neg_integer()
        }

  @type reason :: :inbound_body_timeout | :inbound_body_too_slow

  @doc """
  The HTTP status for either expiry: 408, "the server did not receive a
  complete request message within the time that it was prepared to wait"
  (RFC 9110 §15.5.9). The proxy is the server on this hop and no upstream was
  involved, so the gateway codes would blame the wrong hop. One constant for
  every door so they cannot drift; on HTTP/2 the codec synthesizes this
  response and follows it with RST_STREAM(NO_ERROR) (RFC 9113 §8.1).
  """
  @spec refusal_status() :: 408
  def refusal_status, do: 408

  @doc "The response body for an expiry, by reason."
  @spec refusal_body(reason()) :: String.t()
  def refusal_body(:inbound_body_timeout),
    do: "Request timeout - request body not received in time"

  def refusal_body(:inbound_body_too_slow),
    do: "Request timeout - request body arrived below the minimum rate"

  @doc "Monotonic clock in milliseconds — the `now` every other function takes."
  @spec now() :: integer()
  def now, do: System.monotonic_time(:millisecond)

  @doc """
  Start the clock for one request body. `idle_ms` is the tenant's
  `read_timeout_ms`; `min_rate` is bytes per second, 0 to disable the floor.
  """
  @spec new(pos_integer(), non_neg_integer(), integer()) :: t()
  def new(idle_ms, min_rate, now \\ now())
      when is_integer(idle_ms) and idle_ms > 0 and is_integer(min_rate) and min_rate >= 0 do
    %__MODULE__{deadline: now + idle_ms, idle_ms: idle_ms, min_rate: min_rate, last_progress: now}
  end

  @doc """
  Milliseconds left to wait for the client — the timeout to hand the next
  receive. 0 means the body is overdue; ask `expired_reason/2` which bound
  tripped.
  """
  @spec remaining(t(), integer()) :: non_neg_integer()
  def remaining(%__MODULE__{deadline: deadline}, now \\ now()), do: max(deadline - now, 0)

  @doc """
  Record `bytes` of real body progress received at `now`.

  With the floor off the deadline resets to a full idle window. With it on,
  the deadline is extended by `bytes / min_rate` seconds (sub-millisecond
  remainders carry over exactly, so a stream of tiny frames is not
  short-changed) and clamped to one idle window from `now`.
  """
  @spec progress(t(), non_neg_integer(), integer()) :: t()
  def progress(floor, bytes, now \\ now())

  def progress(%__MODULE__{min_rate: 0, idle_ms: idle_ms} = floor, _bytes, now) do
    %{floor | deadline: now + idle_ms, last_progress: now}
  end

  def progress(%__MODULE__{} = floor, bytes, now) when is_integer(bytes) and bytes >= 0 do
    total = bytes * 1000 + floor.carry
    credit_ms = div(total, floor.min_rate)
    carry = rem(total, floor.min_rate)

    %{
      floor
      | deadline: min(floor.deadline + credit_ms, now + floor.idle_ms),
        carry: carry,
        last_progress: now
    }
  end

  @doc """
  Hand back `elapsed_ms` the proxy spent blocked on something other than the
  client (an upstream write, a flow-control pause). Moves both the deadline and
  the progress stamp forward so neither bound charges the client for it.
  """
  @spec exclude(t(), non_neg_integer()) :: t()
  def exclude(%__MODULE__{} = floor, elapsed_ms)
      when is_integer(elapsed_ms) and elapsed_ms >= 0 do
    %{
      floor
      | deadline: floor.deadline + elapsed_ms,
        last_progress: floor.last_progress + elapsed_ms
    }
  end

  @doc """
  Which bound tripped once `remaining/2` is 0: `:inbound_body_timeout` when the
  client has sent nothing for a whole idle window, `:inbound_body_too_slow` when
  it kept sending but under the floor. The label matters — one is a client
  that went away, the other is a drip to log and count.
  """
  @spec expired_reason(t(), integer()) :: reason()
  def expired_reason(%__MODULE__{} = floor, now \\ now()) do
    if now - floor.last_progress >= floor.idle_ms do
      :inbound_body_timeout
    else
      :inbound_body_too_slow
    end
  end
end
