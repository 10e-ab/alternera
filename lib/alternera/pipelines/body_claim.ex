defmodule Alternera.Pipelines.BodyClaim do
  @moduledoc """
  What a step that loads bodies into memory claims from the instance's
  held-bytes budget (`Proxy.HeldBytesBudget`) before it reads them: its
  plugin's memory factor times their bytes (`Plugin.memory_factor/1`, kept
  on the prepared step as `memory_factor`), or `@default_factor` times
  them for a plugin that declares none. It is an estimate of the step's
  peak, not a bound (the step's heap limit,
  `Plugin.Provisional.StepHeap`, is the bound). Bodies within the inline
  threshold (`BodyStorage.inline_threshold/0`) claim nothing.

  The plugins that declare a factor were measured with
  `Plugin.Provisional.HeapPeak` on 8 MB of JSON objects: a parse peaks
  at 11 to 14 times the body (Validate JSON, Set, Map) and a parse that
  writes the body back at 14 (Transform's JSON actions), while edits of
  the bytes stay under 8. The process's own size is in the measure, so a
  smaller body measures higher: about 17 times at 1 MB. The default, 10,
  is the factor every plugin was claimed at before plugins declared one,
  kept for those not yet measured (Camel, Command, Response cache, Serve
  API, Validate API) rather than raised on a guess. A claim has no floor:
  a step on a body just over the threshold claims a few hundred
  kilobytes, not a fixed amount that would let only a few hundred such
  steps run at once.

  The runner claims for a step it hands bodies to (`Pipelines.Runner`),
  and a step that takes handles claims through the plugin host when a
  JSON path reads a spooled body (`Plugin.Host.claim_held_bytes/2`). The
  codec's claim for the held body stays as it is, so a body is counted
  twice.

  A claim the budget cannot take waits in the budget's line
  (`HeldBytesBudget.claim_waiting/3`; in order, except that smaller
  claims may pass a head during its first second), until the wait given
  runs out (`claim/3`), then is refused as the instance's load (`:busy`);
  so is one that finds the line full (`HeldBytesBudget.claim_queue_max/0`). A claim
  larger than the budget's whole limit as set (before memory pressure
  lowers it, `HeldBytesBudget.scale_limit/2`) never fits and is refused
  at once as the bodies' size (`:size`).

  Each claim the budget grants is noted for the step the calling
  process runs (`take_noted/0`): the runner puts the factor, the bytes and
  the time it waited on the step's outcome (`memory_factor`,
  `memory_claim_bytes`, `memory_claim_wait_ms`), so an execution shows
  what the step reserved. A step that claims more than once (a JSON path
  read per path, a Script run per record and then as written) keeps its
  largest claim and the waits added up.

  The runner gives a step's task the wait it may spend on a claim
  (`put_step_wait/1`), at most `wait_ms/0` and half the step's time; a claim
  the plugin host makes for the step (`Plugin.Host.claim_held_bytes/2`)
  waits what is left of it (`wait_left/0`). An inline step, run in the
  exchange's process, waits at most a second and half its time
  (`put_inline_wait/1`), and so does a claim where no wait was set: that
  process may carry other exchanges, which a wait would stall. A step that
  runs without the task its plugin asks for keeps the task's wait, for which
  that process would have waited too.
  """

  alias Alternera.BodyStorage
  alias Alternera.Proxy.HeldBytesBudget
  alias Alternera.Proxy.Streaming.BodyRewrite.Unheld

  @default_factor 10

  @typedoc "Why a claim was refused, with what it asked and the limit it met."
  @type refusal :: %{
          kind: :size | :busy,
          bytes: pos_integer(),
          loaded: non_neg_integer(),
          limit: non_neg_integer()
        }

  @doc "The factor a plugin that declares none is claimed for."
  @spec default_factor() :: pos_integer()
  def default_factor, do: @default_factor

  @doc """
  The bytes claimed for bodies of `loaded` bytes at `factor` bytes a byte
  (nil: `default_factor/0`); 0 within the inline threshold.
  """
  @spec bytes(non_neg_integer(), pos_integer() | nil) :: non_neg_integer()
  def bytes(loaded, factor \\ nil) when is_integer(loaded) and loaded >= 0 do
    if loaded > BodyStorage.inline_threshold(),
      do: (factor || @default_factor) * loaded,
      else: 0
  end

  @doc "The most a claim waits for room (`HeldBytesBudget.claim_wait_ms/0`)."
  @spec wait_ms() :: non_neg_integer()
  defdelegate wait_ms, to: HeldBytesBudget, as: :claim_wait_ms

  @doc """
  Claims for bodies of `loaded` bytes at `factor` (`bytes/2`) in the
  calling process, waiting up to `wait_ms` in the budget's line for room.
  `{:ok, nil}` when nothing is claimed.
  """
  @spec claim(non_neg_integer(), non_neg_integer(), pos_integer() | nil) ::
          {:ok, HeldBytesBudget.claim()} | {:error, refusal()}
  def claim(loaded, wait_ms, factor \\ nil) do
    case bytes(loaded, factor) do
      0 -> {:ok, nil}
      bytes -> claim_waiting(bytes, loaded, wait_ms, factor)
    end
  end

  # Whether it could ever fit is judged against the limit as set, not the
  # share of it memory pressure leaves in force: a claim refused only while
  # the instance is short is its load, never the size.
  defp claim_waiting(bytes, loaded, wait_ms, factor) do
    started = System.monotonic_time(:millisecond)
    claimed = HeldBytesBudget.claim_waiting(bytes, wait_ms)

    case claimed do
      # Noted only when reserved: a refusal is the step's error, and a
      # budget that is off reserved nothing.
      {:ok, nil} ->
        {:ok, nil}

      {:ok, claim} ->
        note(factor || @default_factor, bytes, System.monotonic_time(:millisecond) - started)
        {:ok, claim}

      {:error, reason} ->
        stats = HeldBytesBudget.stats()
        limit = Map.get(stats, :base_limit_bytes, stats.limit_bytes)
        kind = if reason == :too_large, do: :size, else: :busy
        {:error, %{kind: kind, bytes: bytes, loaded: loaded, limit: limit}}
    end
  end

  @noted_key {__MODULE__, :noted}

  @typedoc "What a step claimed (`take_noted/0`)."
  @type noted :: %{factor: pos_integer(), bytes: pos_integer(), wait_ms: non_neg_integer()}

  # The largest claim keeps its factor and bytes; the waits add up.
  defp note(factor, bytes, wait_ms) do
    noted =
      case Process.get(@noted_key) do
        %{bytes: seen} = before when seen >= bytes ->
          %{before | wait_ms: before.wait_ms + wait_ms}

        before ->
          %{factor: factor, bytes: bytes, wait_ms: wait_ms + ((before && before.wait_ms) || 0)}
      end

    Process.put(@noted_key, noted)
    :ok
  end

  @doc """
  What the calling process claimed since the last call, cleared: the
  largest claim's factor and bytes and the milliseconds all its claims
  waited; nil when it claimed nothing. The runner reads it around a step
  (`Pipelines.Runner`).
  """
  @spec take_noted() :: noted() | nil
  def take_noted, do: Process.delete(@noted_key)

  @doc "Notes what `take_noted/0` returned in another process (nil: nothing)."
  @spec note(noted() | nil) :: :ok
  def note(nil), do: :ok
  def note(%{factor: factor, bytes: bytes, wait_ms: wait_ms}), do: note(factor, bytes, wait_ms)

  @wait_key {__MODULE__, :wait_until}

  # The most a claim waits in a process that may carry more than one
  # exchange (an inline step, in the connection's process, or one the
  # runner set no wait for): waiting there stalls the others.
  @inline_wait_ms 1_000

  @doc """
  Sets how long claims in the calling process may wait for room, from
  now: the runner's step task, with the step's time left.
  """
  @spec put_wait(non_neg_integer()) :: :ok
  def put_wait(wait_ms) do
    Process.put(@wait_key, System.monotonic_time(:millisecond) + wait_ms)
    :ok
  end

  @doc """
  Sets the wait of an inline step, run in the exchange's process
  (`put_wait/1`): at most a second and half its `time_left_ms`, since that
  process may carry other exchanges. Returns what was set before, for
  `restore_wait/1`.
  """
  @spec put_inline_wait(non_neg_integer()) :: integer() | nil
  def put_inline_wait(time_left_ms) do
    before = Process.get(@wait_key)
    put_wait(min(min(wait_ms(), @inline_wait_ms), div(time_left_ms, 2)))
    before
  end

  @doc """
  Sets the wait of a step in a task of its own, or of one that runs without
  the task its plugin asks for (`run_in_task:` with `inline:`): up to
  `wait_ms/0` and half its `time_left_ms`. Returns what was set before, for
  `restore_wait/1`.
  """
  @spec put_step_wait(non_neg_integer()) :: integer() | nil
  def put_step_wait(time_left_ms) do
    before = Process.get(@wait_key)
    put_wait(min(wait_ms(), div(time_left_ms, 2)))
    before
  end

  @doc "Puts back the wait `put_inline_wait/1` or `put_step_wait/1` replaced."
  @spec restore_wait(integer() | nil) :: :ok
  def restore_wait(nil),
    do:
      (
        Process.delete(@wait_key)
        :ok
      )

  def restore_wait(until),
    do:
      (
        Process.put(@wait_key, until)
        :ok
      )

  @doc """
  What is left of the wait `put_wait/1` set in the calling process, or,
  when none was set, a second at most (`wait_ms/0` if lower): a process
  the runner set no wait for may carry other exchanges.
  """
  @spec wait_left() :: non_neg_integer()
  def wait_left do
    case Process.get(@wait_key) do
      nil -> min(wait_ms(), @inline_wait_ms)
      until -> max(until - System.monotonic_time(:millisecond), 0)
    end
  end

  @doc "Gives a claim back (`claim/2`)."
  @spec release(HeldBytesBudget.claim()) :: :ok
  defdelegate release(claim), to: HeldBytesBudget

  @doc """
  The step error a refusal of `kind` is in `phase`, for the runner and the
  plugins that claim through the host (`Plugin.Host.claim_refusal/2`): a
  claim that could never fit is the body's size (`body_too_large`, 413 for
  a request, 502 for a response), one refused for the instance's load is
  `memory_limit`, 503 with the budget's `Retry-After` for a request and 502
  for a response.
  """
  @spec answer(:size | :busy, atom()) :: %{
          required(:type) => String.t(),
          required(:status) => pos_integer(),
          optional(:retry_after_ms) => pos_integer()
        }
  def answer(kind, phase) do
    request? = phase in [:request, :request_body]

    case kind do
      :size ->
        %{type: "body_too_large", status: if(request?, do: 413, else: 502)}

      :busy when request? ->
        %{
          type: "memory_limit",
          status: 503,
          retry_after_ms: Unheld.retry_after_ms(Unheld.budget(), :request)
        }

      :busy ->
        %{type: "memory_limit", status: 502}
    end
  end

  @doc "What a refusal says, for the step's error."
  @spec message(refusal(), String.t()) :: String.t()
  def message(%{kind: :size} = refusal, what) do
    "#{what} would hold about #{mib(refusal.bytes)} MiB for #{refusal.loaded} body bytes, " <>
      "more than the proxy's whole held-bytes budget of #{mib(refusal.limit)} MiB"
  end

  def message(%{kind: :busy} = refusal, what) do
    "the proxy's held-bytes budget could not take the #{mib(refusal.bytes)} MiB " <>
      "#{what} would hold for #{refusal.loaded} body bytes"
  end

  defp mib(bytes), do: Float.round(bytes / 1_048_576, 1)
end
