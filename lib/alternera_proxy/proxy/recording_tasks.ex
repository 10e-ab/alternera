defmodule AlterneraProxy.Proxy.RecordingTasks do
  @moduledoc """
  Every unlinked process a recording write runs on, counted so shutdown can
  wait for them.

  ## The gap this closes

  A recorder hands its DB work to `Task.start/1` so the connection handler
  never waits on it. That process is unlinked AND unsupervised, so nothing in
  the supervision tree knows it exists: when the tree comes down, a writer that
  has not yet reached its buffer's ETS table dies with the node and its row is
  gone. `ExchangeBuffer.terminate/2` drains the table faithfully, but a row
  that never got INTO the table is not in that drain — a silent loss, which is
  the one thing recording is not allowed to do (see
  `docs/WS_RECORDER_DROP_RETHINK.md`; the policy is backpressure, never drop).
  `Application.prep_stop/1`'s hold would cover it, but that is 0 by default.

  ## Why a counter and not a supervisor

  `AlterneraProxy.TaskSupervisor` exists, and `Task.Supervisor.start_child/2`
  would give the same shutdown guarantee for free — but it is a `GenServer.call`
  to a singleton, on a path that runs at least once per proxied exchange.
  Measured per spawn (40k spawns, this machine): `Task.start/1` 1.01 µs at one
  producer and 0.39 µs at 32, getting FASTER as producers are added, against
  2.36 µs and 3.70 µs for the supervisor, getting slower. That is the
  singleton-on-the-hot-path shape `PerformanceMetrics` was just moved off; it
  is not worth re-introducing for a shutdown guarantee a counter also provides.

  ## Why the counter is sharded

  One shared counter row measured 0.54 µs at one producer but **14.4 µs** at
  eight — ETS bucket-lock contention, the same trap documented on
  `MetricsAccumulator`, and worse than the supervisor it was meant to beat. Per
  scheduler it is 0.55-1.36 µs, i.e. a fraction of a microsecond over the bare
  `Task.start/1` it replaces.

  ## The one way the count can lie

  The decrement runs in an `after`, so a raising write still clears its slot.
  A writer killed with an untrappable exit does not, and leaks its slot for the
  life of the node. Nothing kills these processes today; if something starts
  to, `await_drain/1` returns `{:timeout, n}` and the barrier logs it rather
  than hanging, so the symptom is visible instead of silent.
  """

  alias AlterneraProxy.Proxy.Streaming.PhaseTask

  @table :recording_tasks_in_flight

  # Long enough that a writer mid-`insert_with_retry` (5 attempts, 1.6s of
  # backoff, plus DBConnection queue time) can finish, short enough not to
  # stall an orchestrator's grace period on its own.
  @default_drain_ms 15_000

  @poll_ms 25

  @doc """
  Create the counter table. Called once from `Application.start/2` (the
  `StreamBuffer.init_watch_table/0` pattern) so it is owned by the long-lived
  application starter and outlives any restart of the recording island.
  """
  @spec init() :: :ok
  def init do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :set,
        :public,
        {:write_concurrency, true},
        {:decentralized_counters, true}
      ])
    end

    :ok
  end

  @doc """
  Run `fun` on an unlinked process that shutdown will wait for.

  A drop-in for `Task.start/1` and returns exactly what it returns, `{:ok,
  pid}` — several call sites hand that back to tests, which monitor the pid
  instead of sleeping a guess at how long the write needs.
  """
  @spec start((-> any())) :: {:ok, pid()} | {:error, term()}
  def start(fun) when is_function(fun, 0) do
    slot = enter()

    # `Task.start/1` inside this function, not a bare `spawn`: it is what
    # propagates `$callers`, which the Ecto SQL sandbox needs to resolve the
    # owner connection by allowance in tests. This runs in the CALLER's
    # process, so the chain it captures is the same one the old direct
    # `Task.start/1` captured.
    Task.start(fn ->
      # Room for the row it builds (`PhaseTask.roomy_heap/0`).
      PhaseTask.roomy_heap()

      try do
        fun.()
      after
        leave(slot)
      end
    end)
  end

  @doc """
  Claim a slot for a writer the caller is about to spawn itself.

  For writers that cannot use `start/1` because they need a bespoke spawn —
  `ConnectionRecorder` hand-propagates `$callers` and hands the pid to an
  ordering registry. Call this in the CALLER, before spawning, and `leave/1`
  from the spawned process in an `after`; claiming it inside the new process
  would leave a window where a shutdown sees zero while a writer is on its way.
  """
  @spec enter() :: pos_integer() | nil
  def enter do
    shard = :erlang.system_info(:scheduler_id)
    if bump(shard, 1), do: shard, else: nil
  end

  @doc "Release a slot claimed by `enter/0`. A `nil` slot was never counted."
  @spec leave(pos_integer() | nil) :: :ok
  def leave(nil), do: :ok

  def leave(shard) do
    bump(shard, -1)
    :ok
  end

  @doc """
  How many recording writers are running right now.

  Clamped at zero. A slot released after its shard row was removed reads
  negative, and an unclamped negative would never equal the zero
  `await_drain/1` waits for — turning a bookkeeping oddity into a shutdown
  that always burns its whole budget.
  """
  @spec in_flight() :: non_neg_integer()
  def in_flight do
    # A `whereis` guard rather than `rescue ArgumentError`: the rescue is what
    # a missing table needs, but it also swallows a genuine mistake. It did —
    # this function briefly piped the table in as `foldl/3`'s FIRST argument,
    # so every call raised and reported a confident 0, and the barrier would
    # have waited for nobody. Only the table's absence is special-cased now.
    case :ets.whereis(@table) do
      :undefined ->
        0

      table ->
        # Not a pipe: `foldl/3` takes the table LAST, so `table |> :ets.foldl(f, 0)`
        # passes it as the function. That is the mistake described above.
        max(:ets.foldl(fn {_shard, n}, acc -> acc + n end, 0, table), 0)
    end
  end

  @doc """
  Block until no recording writer is left, or `budget_ms` elapses.

  Returns `{:ok, waited_ms}` or `{:timeout, still_running}`.
  """
  @spec await_drain(non_neg_integer()) :: {:ok, non_neg_integer()} | {:timeout, pos_integer()}
  def await_drain(budget_ms \\ default_drain_ms()) do
    poll_until_drained(System.monotonic_time(:millisecond), budget_ms)
  end

  defp poll_until_drained(started_at, budget_ms) do
    waited = System.monotonic_time(:millisecond) - started_at

    case in_flight() do
      0 ->
        {:ok, waited}

      running when waited >= budget_ms ->
        {:timeout, running}

      _running ->
        Process.sleep(@poll_ms)
        poll_until_drained(started_at, budget_ms)
    end
  end

  @doc "Shutdown budget for the drain, in ms."
  @spec default_drain_ms() :: non_neg_integer()
  def default_drain_ms do
    Application.get_env(:alternera_proxy, :recording_task_drain_ms, @default_drain_ms)
  end

  # False when the table is missing, which only happens outside a started
  # application. The write still runs — failing open costs an uncounted writer
  # at shutdown, failing closed would cost the row itself.
  defp bump(shard, delta) do
    :ets.update_counter(@table, shard, delta, {shard, 0})
    true
  rescue
    ArgumentError -> false
  end
end
