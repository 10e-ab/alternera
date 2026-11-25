defmodule AlterneraProxy.Proxy.HeldBytesBudget do
  @moduledoc """
  The bytes of request and response bodies held in memory for pipelines'
  body steps, summed over the instance, and the limit on that sum.

  A pipeline may raise the body cap for the exchanges it matches
  (`body_max_bytes`, up to 16 MiB), so a burst of large bodies could hold
  far more than the tenant caps alone allow. Before a codec holds a body for
  the body steps it claims the bytes it will hold (`claim/2`); when the
  claim would take the sum past the limit, the codec does not hold the body
  and the body goes through untouched, recorded as skipped with
  `"held-bytes budget"`. A held body of unknown length claims a first step
  and grows the claim as it comes (`grow/2`, `Proxy.BodySpool`). The hold
  is released when the codec drops the buffer (`release/1`).

  The limit is the `:held_memory_budget_bytes` proxy setting
  (`ALTERNERA_PROXY_HELD_MEMORY_BUDGET_BYTES`), by default a quarter of the
  system's memory when the instance starts (`default_limit_bytes/1`). 0
  turns the budget off: every claim succeeds and nothing is counted.
  Under memory pressure `Proxy.MemoryPressure` lowers the limit in force to
  a share of that one (`scale_limit/2`), and raises it back as the
  pressure goes.

  Claims are counted from the claiming process, not by a call: the sum is
  an `:atomics` counter and each claim a row of an ETS ledger keyed by its
  own reference. The sum was an ETS row once, and every claim and release
  on the instance queued on that one row's lock: under load one claim in
  twenty took close to a millisecond. An atomic add takes none. This process monitors every claimant and gives a
  dead claimant's bytes back: a connection process killed mid-hold never
  releases its claim otherwise. A release and the janitor both take the
  claim's ledger row (`:ets.take/2`), so a claim is given back once.

  A claim that may wait for room (`claim_waiting/3`, the claims of
  pipeline steps, `Pipelines.BodyClaim`) waits in a line this process
  keeps: while anyone waits, a new waiting claim joins the end even when
  it would fit. The line is tried when a claim is released and every
  `@serve_ms` besides (a limit raised, memory pressure gone). A head that
  fits is granted. A head that does not fit may be passed during its
  first `@pass_ms`: every claim behind it that fits is granted, in order,
  so one huge claim does not stop all the small ones behind it. After
  that nobody passes it, and the memory given back goes to it, so a large
  claim is not passed over again and again by smaller ones; a head larger
  than the limit memory pressure leaves in force may be passed until the
  pressure is gone. A claim still waiting at its deadline is refused, a
  full line refuses a new claim at once, and so does a claim larger than
  the limit as set. A claimant whose call gives up first cancels its
  claim: out of the line, or given back if it was granted meanwhile. A codec's claim to hold a body
  (`claim/2`) does not wait and does not join the line: refused, its body
  goes through untouched; only an HTTP/1.1 connection's hold waits in
  line (`Streaming.BodyRewrite.claim_hold/3`), since its process carries
  one exchange at a time.

  Every claim that waited emits `[:alternera_proxy, :held_bytes_budget,
  :waited]` (`wait_ms`, `requested_bytes`; `outcome: :granted | :timed_out`)
  when it leaves the line, and every refusal `[:alternera_proxy,
  :held_bytes_budget, :exhausted]` (`reason: :refused | :timed_out |
  :line_full | :too_large`, or `grow: true` for a held body's next step). The same
  counts since the instance started are in `stats/1` for the metrics tab:
  claims waiting now, granted after a wait and how long they waited,
  the longest wait, and the refusals by reason.

  A restart recreates the tables empty; holds claimed before it release
  into nothing, which is harmless. Between a crash and the restart a claim
  succeeds uncounted rather than raising in the codec.
  """

  use GenServer
  require Logger

  @exhausted_event [:alternera_proxy, :held_bytes_budget, :exhausted]
  @waited_event [:alternera_proxy, :held_bytes_budget, :waited]

  # The tally's slots (`stats/1`): claims granted after waiting in line,
  # the milliseconds they waited, the longest any claim waited (granted or
  # not), claims refused when their wait ran out, claims refused for a full
  # line, and claims refused at once (no room and no wait, or too large ever to fit).
  @tally_waited 1
  @tally_wait_ms 2
  @tally_wait_ms_max 3
  @tally_timed_out 4
  @tally_line_full 5
  @tally_refused 6
  # How often the head of the waiting line is tried besides on a release
  # (`claim_waiting/3`).
  @serve_ms 25
  # How long the head of the line may be passed by claims behind it that
  # fit (`grant/2`).
  @pass_ms 1_000
  # How often a waiting claim with a `gone?` check runs it
  # (`claim_waiting/3`).
  @gone_check_ms 250
  @default_claim_wait_ms 10_000
  @default_claim_queue_max 100
  @fallback_limit_bytes 1_073_741_824

  @typedoc "A claim to give back with `release/1`; `nil` when the budget is off."
  @opaque claim :: {atom(), reference()} | nil

  # ── API ─────────────────────────────────────────────────────────────────

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, Keyword.put(opts, :name, name), name: name)
  end

  @doc """
  Claims `bytes` for the calling process. `{:error, :budget_exhausted}`
  when the claim would take the held bytes past the limit; the claim is
  then not counted. When the budget's process is not running (a node
  shutting down, a test without it), the claim succeeds uncounted.
  """
  @spec claim(non_neg_integer(), atom()) :: {:ok, claim()} | {:error, :budget_exhausted}
  def claim(bytes, budget \\ __MODULE__) when is_integer(bytes) and bytes >= 0 do
    case tables(budget) do
      nil -> {:ok, nil}
      %{limit: 0} -> {:ok, nil}
      tables -> claim_in(tables, budget, bytes, self(), false)
    end
  rescue
    # The tables went with a budget process that crashed: uncounted.
    ArgumentError -> {:ok, nil}
  end

  @doc """
  Claims `bytes` for the calling process as `claim/2` does, waiting up to
  `wait_ms` in the budget's line for room (see the moduledoc). Errors:
  `:too_large` when `bytes` exceed the limit as set
  (`set_limit/2`, before memory pressure scales it) and could never fit,
  `:queue_full` when `:max_waiting` claims (default `claim_queue_max/0`)
  wait already,
  `:budget_exhausted` when the wait ran out, and `:claimant_gone` when
  `:gone?`, a function of no arguments run every `@gone_check_ms` while
  the claim waits, returned `true`: the claimant has nothing left to hold
  a body for (an HTTP/1.1 client that hung up), and its claim leaves the
  line.
  """
  @spec claim_waiting(non_neg_integer(), non_neg_integer(), keyword()) ::
          {:ok, claim()}
          | {:error, :budget_exhausted | :queue_full | :too_large | :claimant_gone}
  def claim_waiting(bytes, wait_ms, opts \\ []) when is_integer(bytes) and bytes >= 0 do
    budget = Keyword.get(opts, :budget, __MODULE__)

    case tables(budget) do
      nil ->
        {:ok, nil}

      %{limit: 0} ->
        {:ok, nil}

      %{base: base} = tables when base > 0 and bytes > base ->
        report_exhausted(tables, bytes, :atomics.get(tables.held, 1), :too_large)
        {:error, :too_large}

      tables ->
        claim_or_wait(tables, budget, bytes, wait_ms, opts)
    end
  rescue
    ArgumentError -> {:ok, nil}
  end

  # Nobody waits: a claim that fits is taken here, without a call. Else it
  # joins the line, whose process replies when it is granted or refused.
  defp claim_or_wait(tables, budget, bytes, wait_ms, opts) do
    taken =
      if :atomics.get(tables.waiters, 1) == 0,
        do: claim_in(tables, budget, bytes, self(), wait_ms > 0),
        else: :wait

    case taken do
      {:ok, claim} ->
        {:ok, claim}

      # No wait asked, and others wait already: refused as `claim/2`
      # refuses (with nobody waiting `claim_in/5` reported it).
      :wait when wait_ms <= 0 ->
        report_exhausted(tables, bytes, :atomics.get(tables.held, 1), :claim)
        {:error, :budget_exhausted}

      _not_taken when wait_ms <= 0 ->
        {:error, :budget_exhausted}

      _not_taken ->
        wait_in_line(tables, budget, bytes, wait_ms, opts)
    end
  end

  # The claim's ledger ref is made here, so a claim the caller stopped
  # waiting for can be named: the line drops it, or, granted after all
  # (its reply came too late), gives its bytes back (`{:cancel, ref}`).
  # The waiters count goes up before the call, so a claim that fits does
  # not take its room past this one while it joins the line; the line
  # sets the true count when it is served.
  defp wait_in_line(tables, budget, bytes, wait_ms, opts) do
    deadline = System.monotonic_time(:millisecond) + wait_ms
    max = Keyword.get_lazy(opts, :max_waiting, &claim_queue_max/0)
    ref = make_ref()
    :atomics.add(tables.waiters, 1, 1)
    request = :gen_server.send_request(budget, {:wait, self(), ref, bytes, deadline, max})

    await_turn(request, budget, ref, bytes, deadline + 5_000, Keyword.get(opts, :gone?))
  end

  # The reply, checking the claimant's `gone?` every `@gone_check_ms`
  # while it waits: a claimant gone (an HTTP/1.1 client that hung up)
  # stops waiting and cancels its claim, as a call that gave up does. The
  # request is dropped first (its alias goes with `demonitor/2`), so a
  # grant sent after that never arrives; one that came before is flushed,
  # and the cancel gives its bytes back.
  defp await_turn(request, budget, ref, bytes, give_up_at, gone?) do
    left = max(give_up_at - System.monotonic_time(:millisecond), 0)
    step = if gone?, do: min(@gone_check_ms, left), else: left

    case :gen_server.wait_response(request, step) do
      {:reply, reply} ->
        reply

      {:error, {reason, _server}} ->
        cancelled(budget, ref, bytes, reason)

      :timeout when step >= left ->
        drop_request(request)
        cancelled(budget, ref, bytes, :timeout)

      :timeout ->
        if gone?.() do
          drop_request(request)

          Logger.info(
            "[HeldBytesBudget] a waiting claim of #{bytes} bytes left the line: its client hung up"
          )

          GenServer.cast(budget, {:cancel, ref})
          {:error, :claimant_gone}
        else
          await_turn(request, budget, ref, bytes, give_up_at, gone?)
        end
    end
  end

  defp drop_request(request) do
    :erlang.demonitor(request, [:flush])

    receive do
      {[:alias | ^request], _reply} -> :ok
    after
      0 -> :ok
    end
  end

  defp cancelled(budget, ref, bytes, reason) do
    Logger.warning(
      "[HeldBytesBudget] a waiting claim of #{bytes} bytes got no answer, cancelled: " <>
        inspect(reason)
    )

    GenServer.cast(budget, {:cancel, ref})
    {:error, :budget_exhausted}
  end

  @doc """
  The most a waiting claim waits for room: the `:held_memory_claim_wait_ms`
  proxy setting (`ALTERNERA_PROXY_HELD_MEMORY_CLAIM_WAIT_MS`), 10 seconds
  by default.
  """
  @spec claim_wait_ms() :: non_neg_integer()
  def claim_wait_ms, do: setting(:held_memory_claim_wait_ms, @default_claim_wait_ms)

  @doc """
  The most claims that wait in line at once: the
  `:held_memory_claim_queue_max` proxy setting
  (`ALTERNERA_PROXY_HELD_MEMORY_CLAIM_QUEUE_MAX`), 100 by default; one
  more is refused at once.
  """
  @spec claim_queue_max() :: non_neg_integer()
  def claim_queue_max, do: setting(:held_memory_claim_queue_max, @default_claim_queue_max)

  # Read as the limit is (`configured_limit/0`): the env overrides merge
  # into `:proxy_defaults` (config/runtime.exs).
  defp setting(key, default) do
    proxy = Application.get_env(:alternera_proxy, :proxy, [])
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    case Keyword.get(proxy, key, Keyword.get(defaults, key)) do
      value when is_integer(value) and value >= 0 -> value
      _unset -> default
    end
  end

  @doc """
  Adds `bytes` to a claim: a hold whose body's length is unknown claims a
  step at a time as the body comes (`Proxy.BodySpool`). `{:error,
  :budget_exhausted}` when the step would take the held bytes past the
  limit; the claim then keeps what it had. A claim the budget does not
  count (`nil`, or one released already) grows without counting.
  """
  @spec grow(claim(), non_neg_integer()) :: :ok | {:error, :budget_exhausted}
  def grow(nil, _bytes), do: :ok
  def grow(_claim, 0), do: :ok

  def grow({budget, ref}, bytes) when is_integer(bytes) and bytes > 0 do
    case tables(budget) do
      nil -> :ok
      %{limit: 0} -> :ok
      tables -> grow_in(tables, ref, bytes)
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "Gives a claim back. A claim is given back once; a second release is a no-op."
  @spec release(claim()) :: :ok
  def release(nil), do: :ok

  def release({budget, ref}) do
    with %{} = tables <- tables(budget),
         [{^ref, _pid, bytes}] <- :ets.take(tables.ledger, ref) do
      :atomics.sub(tables.held, 1, bytes)
      if :atomics.get(tables.waiters, 1) > 0, do: GenServer.cast(budget, :serve)
    end

    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Replaces the limit of a running budget; the bytes already held stay
  counted. The returned value is the limit before, as set, before any
  memory pressure scaled it (`scale_limit/2`), which goes on scaling the
  new one. Meant for tests (a sync test that needs a small budget) and for
  an operator's remote shell; the setting at start is
  `:held_memory_budget_bytes`. Unlike `claim/2`, `release/1` and `stats/1`,
  it raises (`ArgumentError`) when the budget is not running: there is no
  limit to replace. Each call rewrites a `:persistent_term`, which costs a
  global GC; `claim/2` only reads it. The budget's process makes the
  change, as it makes `scale_limit/2`'s, so the two never overwrite each
  other's.
  """
  @spec set_limit(non_neg_integer(), atom()) :: non_neg_integer()
  def set_limit(bytes, budget \\ __MODULE__) when is_integer(bytes) and bytes >= 0 do
    GenServer.call(budget, {:set_limit, bytes})
  catch
    :exit, {:noproc, _call} ->
      raise ArgumentError, "the held-bytes budget #{inspect(budget)} is not running"
  end

  @doc """
  Puts in force `percent` of the limit as set (at start or by
  `set_limit/2`): `Proxy.MemoryPressure` lowers it while the instance's
  memory is short and gives it back at 100. A budget that is off stays off,
  and a lowered one keeps at least one byte, so it never turns off.
  `{:error, :not_running}` when the budget is not running.
  """
  @spec scale_limit(1..100, atom()) :: :ok | {:error, :not_running}
  def scale_limit(percent, budget \\ __MODULE__) when percent in 1..100 do
    case tables(budget) do
      nil -> {:error, :not_running}
      %{scale: ^percent} -> :ok
      _tables -> GenServer.call(budget, {:scale_limit, percent})
    end
  catch
    :exit, {:noproc, _call} -> {:error, :not_running}
  end

  defp scaled(0, _percent), do: 0
  defp scaled(base, percent), do: max(div(base * percent, 100), 1)

  defp put_tables(budget, tables), do: :persistent_term.put({__MODULE__, budget}, tables)

  @doc """
  The limit the instance starts with: `:held_memory_budget_bytes`, or 25 %
  of system memory when it is unset (`default_limit_bytes/1`). What
  `set_limit/2` is put back to.
  """
  @spec configured_limit_bytes() :: non_neg_integer()
  def configured_limit_bytes, do: configured_limit()

  @doc """
  The limit in force, the bytes held and the number of open claims, and
  the limit as set with the share of it memory pressure leaves in force
  (`scale_limit/2`); and the waiting line (`claim_waiting/3`): the claims
  waiting now, and since the instance started the claims granted after a
  wait (`waited`) with the milliseconds they waited (`wait_ms_total`), the
  longest wait of any claim (`wait_ms_max`), and the refusals: wait run out
  (`timed_out`), line full (`line_full`), refused at once, no room or too large (`refused`).
  """
  @spec stats(atom()) :: %{
          required(:limit_bytes) => non_neg_integer(),
          required(:held_bytes) => non_neg_integer(),
          required(:claims) => non_neg_integer(),
          optional(:base_limit_bytes) => non_neg_integer(),
          optional(:scale_percent) => 1..100,
          optional(:waiting) => non_neg_integer(),
          optional(:waited) => non_neg_integer(),
          optional(:wait_ms_total) => non_neg_integer(),
          optional(:wait_ms_max) => non_neg_integer(),
          optional(:timed_out) => non_neg_integer(),
          optional(:line_full) => non_neg_integer(),
          optional(:refused) => non_neg_integer()
        }
  def stats(budget \\ __MODULE__) do
    case tables(budget) do
      nil ->
        %{limit_bytes: 0, held_bytes: 0, claims: 0}

      tables ->
        %{
          limit_bytes: tables.limit,
          held_bytes: :atomics.get(tables.held, 1),
          claims: :ets.info(tables.ledger, :size),
          base_limit_bytes: tables.base,
          scale_percent: tables.scale,
          waiting: :atomics.get(tables.waiters, 1),
          waited: :atomics.get(tables.tally, @tally_waited),
          wait_ms_total: :atomics.get(tables.tally, @tally_wait_ms),
          wait_ms_max: :atomics.get(tables.tally, @tally_wait_ms_max),
          timed_out: :atomics.get(tables.tally, @tally_timed_out),
          line_full: :atomics.get(tables.tally, @tally_line_full),
          refused: :atomics.get(tables.tally, @tally_refused)
        }
    end
  rescue
    ArgumentError -> %{limit_bytes: 0, held_bytes: 0, claims: 0}
  end

  @doc """
  The waiting line's counts since the last call, zeroed as they are read:
  for the metrics' per-minute snapshot (`Telemetry.PerformanceMetrics`),
  its one reader on the node. The keys are `stats/1`'s (`waited`,
  `wait_ms_total`, `wait_ms_max`, `timed_out`, `line_full`, `refused`),
  all 0 when the budget is off or not running.
  """
  @spec take_interval(atom()) :: %{atom() => non_neg_integer()}
  def take_interval(budget \\ __MODULE__) do
    keys = [
      waited: @tally_waited,
      wait_ms_total: @tally_wait_ms,
      wait_ms_max: @tally_wait_ms_max,
      timed_out: @tally_timed_out,
      line_full: @tally_line_full,
      refused: @tally_refused
    ]

    case tables(budget) do
      nil ->
        Map.new(keys, fn {key, _slot} -> {key, 0} end)

      tables ->
        Map.new(keys, fn {key, slot} -> {key, :atomics.exchange(tables.interval, slot, 0)} end)
    end
  rescue
    ArgumentError ->
      %{waited: 0, wait_ms_total: 0, wait_ms_max: 0, timed_out: 0, line_full: 0, refused: 0}
  end

  @doc """
  The processes holding an open claim, each once. For test tooling that
  has to find the connection process holding a body (`Testing.PipelineProbe`);
  `[]` when the budget is off or not running.
  """
  @spec claimants(atom()) :: [pid()]
  def claimants(budget \\ __MODULE__) do
    case tables(budget) do
      nil -> []
      tables -> tables.ledger |> :ets.select([{{:_, :"$1", :_}, [], [:"$1"]}]) |> Enum.uniq()
    end
  rescue
    ArgumentError -> []
  end

  @doc """
  The limit when none is given at start: `configured` (the
  `:held_memory_budget_bytes` setting) when set, else a quarter of
  `total_memory`, else 1 GiB when the system's memory is unknown.
  """
  @spec default_limit_bytes(keyword()) :: non_neg_integer()
  def default_limit_bytes(opts) do
    case {Keyword.get(opts, :configured), Keyword.get(opts, :total_memory, 0)} do
      {configured, _} when is_integer(configured) and configured >= 0 -> configured
      {_, total} when is_integer(total) and total > 0 -> div(total, 4)
      _ -> @fallback_limit_bytes
    end
  end

  # ── claim path ──────────────────────────────────────────────────────────

  # The ledger row first: with the budget process gone its table is gone,
  # the insert raises, and the claim succeeds uncounted (`claim/2`). Added
  # first, the bytes would stay in a sum that outlives the process (the
  # atomics ref in `:persistent_term`) with no row to give them back.
  #
  # A claim that will wait next (`quiet`) is not reported: the line
  # reports it if it is refused in the end (`refuse/3`), so a claim that
  # waited and got its room counts as no refusal.
  defp claim_in(tables, budget, bytes, pid, quiet) do
    case add(tables, bytes, pid) do
      {:ok, ref} ->
        GenServer.cast(budget, {:watch, pid})
        {:ok, {budget, ref}}

      {:error, held} ->
        unless quiet, do: report_exhausted(tables, bytes, held, :claim)
        {:error, :budget_exhausted}
    end
  end

  defp add(tables, bytes, pid, ref \\ make_ref()) do
    :ets.insert(tables.ledger, {ref, pid, bytes})
    held = :atomics.add_get(tables.held, 1, bytes)

    if held > tables.limit do
      :atomics.sub(tables.held, 1, bytes)
      :ets.delete(tables.ledger, ref)
      {:error, held - bytes}
    else
      {:ok, ref}
    end
  end

  defp report_exhausted(tables, bytes, held, what) do
    warn_exhausted(tables, bytes, held, what)

    case what do
      :claim -> count(tables, @tally_refused, 1)
      :waited -> count(tables, @tally_timed_out, 1)
      :queue_full -> count(tables, @tally_line_full, 1)
      :too_large -> count(tables, @tally_refused, 1)
      :grow -> :ok
    end

    :telemetry.execute(
      @exhausted_event,
      %{requested_bytes: bytes, held_bytes: held, limit_bytes: tables.limit},
      exhausted_meta(what)
    )
  end

  defp exhausted_meta(:grow), do: %{grow: true}
  defp exhausted_meta(:claim), do: %{reason: :refused}
  defp exhausted_meta(:waited), do: %{reason: :timed_out}
  defp exhausted_meta(:queue_full), do: %{reason: :line_full}
  defp exhausted_meta(:too_large), do: %{reason: :too_large}

  # A claim leaves the line, granted or refused at its deadline.
  defp report_waited(tables, waiter, outcome) do
    wait_ms = max(System.monotonic_time(:millisecond) - waiter.joined, 0)
    max_wait(tables.tally, wait_ms)
    max_wait(tables.interval, wait_ms)

    if outcome == :granted do
      count(tables, @tally_waited, 1)
      count(tables, @tally_wait_ms, wait_ms)
    end

    :telemetry.execute(
      @waited_event,
      %{wait_ms: wait_ms, requested_bytes: waiter.bytes},
      %{outcome: outcome}
    )
  end

  defp count(tables, slot, n) do
    :atomics.add(tables.tally, slot, n)
    :atomics.add(tables.interval, slot, n)
  end

  defp max_wait(tally, wait_ms) do
    seen = :atomics.get(tally, @tally_wait_ms_max)

    if wait_ms > seen and
         :atomics.compare_exchange(tally, @tally_wait_ms_max, seen, wait_ms) != :ok,
       do: max_wait(tally, wait_ms)
  end

  # The row first, as a claim's: a released claim has none, the update
  # raises and the step goes uncounted (`grow/2`), rather than adding bytes
  # no release would give back. The claimant alone grows and releases its
  # claim, and the janitor takes the row only once it is dead, so nothing
  # takes the row between the two adds.
  defp grow_in(tables, ref, bytes) do
    :ets.update_counter(tables.ledger, ref, {3, bytes})
    held = :atomics.add_get(tables.held, 1, bytes)

    if held > tables.limit do
      :atomics.sub(tables.held, 1, bytes)
      :ets.update_counter(tables.ledger, ref, {3, -bytes})
      report_exhausted(tables, bytes, held - bytes, :grow)
      {:error, :budget_exhausted}
    else
      :ok
    end
  end

  # One line a second, whichever claimant gets there first: under the
  # overload that exhausts the budget every exchange is refused, and a line
  # per refusal would be the log. The telemetry event above fires for each.
  defp warn_exhausted(tables, bytes, held, what) do
    bucket = div(System.monotonic_time(:millisecond), 1_000)

    if :ets.insert_new(tables.counts, {{:warned, bucket}, true}) do
      :ets.delete(tables.counts, {:warned, bucket - 1})

      Logger.warning(
        "[HeldBytesBudget] #{refused(what)}: #{bytes} bytes " <>
          "asked with #{held} held of #{tables.limit}; further refusals this second are not logged"
      )
    end
  end

  defp refused(:claim), do: "body not held for the pipelines' body steps"
  defp refused(:waited), do: "a step's claim waited its time out in line"
  defp refused(:queue_full), do: "a step's claim found the waiting line full"
  defp refused(:too_large), do: "a claim is larger than the whole budget and can never fit"
  defp refused(:grow), do: "a held body's next step does not fit in memory; it moves to disk"

  defp tables(budget) do
    :persistent_term.get({__MODULE__, budget}, nil)
  end

  # ── server ──────────────────────────────────────────────────────────────

  @impl true
  def init(opts) do
    name = Keyword.fetch!(opts, :name)
    limit = Keyword.get_lazy(opts, :limit_bytes, &configured_limit/0)

    # `counts` keeps the once-a-second warning marks; the sum is `held`.
    counts = :ets.new(:held_bytes_budget_counts, [:set, :public, write_concurrency: true])
    ledger = :ets.new(:held_bytes_budget_ledger, [:set, :public, write_concurrency: true])
    held = :atomics.new(1, signed: true)
    # The claims waiting in line (`claim_waiting/3`), kept by this process
    # for claimants to read: none, and a claim that fits takes its room
    # without a call.
    waiters = :atomics.new(1, signed: true)
    tally = :atomics.new(6, signed: false)
    # The same counts since the metrics last took them (`take_interval/1`).
    interval = :atomics.new(6, signed: false)

    :persistent_term.put(
      {__MODULE__, name},
      %{
        counts: counts,
        ledger: ledger,
        held: held,
        waiters: waiters,
        tally: tally,
        interval: interval,
        limit: limit,
        base: limit,
        scale: 100
      }
    )

    Logger.info("[HeldBytesBudget] limit #{limit} bytes#{if limit == 0, do: " (off)", else: ""}")

    {:ok, %{name: name, monitored: %{}, line: :queue.new(), timer: nil}}
  end

  # The limit's changes (`set_limit/2`, `scale_limit/2`) are made here, one
  # at a time: each reads the tables and writes them back whole.
  @impl true
  def handle_call({:set_limit, bytes}, _from, state) do
    %{base: before, scale: scale} = tables = :persistent_term.get({__MODULE__, state.name})
    put_tables(state.name, %{tables | base: bytes, limit: scaled(bytes, scale)})
    {:reply, before, serve(state)}
  end

  def handle_call({:scale_limit, percent}, _from, state) do
    tables = :persistent_term.get({__MODULE__, state.name})

    unless tables.scale == percent,
      do: put_tables(state.name, %{tables | scale: percent, limit: scaled(tables.base, percent)})

    {:reply, :ok, serve(state)}
  end

  def handle_call({:wait, pid, ref, bytes, deadline, max}, from, state) do
    tables = tables(state.name)

    if :queue.len(state.line) >= max do
      report_exhausted(tables, bytes, :atomics.get(tables.held, 1), :queue_full)
      # The caller counted itself in; it does not wait.
      :atomics.put(tables.waiters, 1, :queue.len(state.line))
      {:reply, {:error, :queue_full}, state}
    else
      waiter = %{
        from: from,
        pid: pid,
        ref: ref,
        bytes: bytes,
        deadline: deadline,
        joined: System.monotonic_time(:millisecond),
        mref: Process.monitor(pid)
      }

      {:noreply, serve(%{state | line: :queue.in(waiter, state.line)})}
    end
  end

  @impl true
  def handle_cast({:watch, pid}, state), do: {:noreply, watch(state, pid)}
  def handle_cast(:serve, state), do: {:noreply, serve(state)}

  # A claimant stopped waiting (its call exited): out of the line, or, if
  # it was granted after all, its bytes given back.
  def handle_cast({:cancel, ref}, state) do
    {gone, line} = Enum.split_with(:queue.to_list(state.line), &(&1.ref == ref))
    Enum.each(gone, &Process.demonitor(&1.mref, [:flush]))
    line = :queue.from_list(line)

    with %{} = tables <- tables(state.name),
         [{^ref, _pid, bytes}] <- :ets.take(tables.ledger, ref) do
      :atomics.sub(tables.held, 1, bytes)
    end

    {:noreply, serve(%{state | line: line})}
  end

  @impl true
  def handle_info({:DOWN, mref, :process, pid, _reason}, state) do
    with %{} = tables <- tables(state.name) do
      for {ref, ^pid, _bytes} <- :ets.match_object(tables.ledger, {:_, pid, :_}),
          [{^ref, ^pid, bytes}] <- [:ets.take(tables.ledger, ref)] do
        :atomics.sub(tables.held, 1, bytes)
      end
    end

    # A claimant gone while it waited leaves the line.
    line = :queue.filter(&(&1.mref != mref), state.line)

    monitored =
      if state.monitored[pid] == mref, do: Map.delete(state.monitored, pid), else: state.monitored

    {:noreply, serve(%{state | monitored: monitored, line: line})}
  end

  def handle_info(:serve, state), do: {:noreply, serve(%{state | timer: nil})}
  def handle_info(_message, state), do: {:noreply, state}

  defp watch(state, pid) do
    if Map.has_key?(state.monitored, pid),
      do: state,
      else: %{state | monitored: Map.put(state.monitored, pid, Process.monitor(pid))}
  end

  # Refuses the claims whose wait ran out, wherever they are in the line,
  # then grants from the head while the head fits; one that does not keeps
  # the rest waiting. While anyone waits the line is tried again every
  # `@serve_ms`, whether or not a release comes.
  defp serve(%{line: line} = state) do
    case tables(state.name) do
      nil ->
        state

      tables ->
        now = System.monotonic_time(:millisecond)
        {expired, line} = Enum.split_with(:queue.to_list(line), &(&1.deadline <= now))
        Enum.each(expired, &refuse(&1, tables, :waited))
        state = grant(%{state | line: :queue.from_list(line)}, tables)
        :atomics.put(tables.waiters, 1, :queue.len(state.line))
        schedule(state)
    end
  end

  defp grant(state, tables) do
    case :queue.out(state.line) do
      {{:value, head}, rest} ->
        case add(tables, head.bytes, head.pid, head.ref) do
          {:ok, ref} ->
            grant(granted(%{state | line: rest}, tables, head, ref), tables)

          {:error, _held} ->
            if passable?(head, tables),
              do: pass(state, tables, head, :queue.to_list(rest)),
              else: state
        end

      {:empty, _line} ->
        state
    end
  end

  # A head that has waited less than `@pass_ms` may be passed: each claim
  # behind it that fits now is granted, in order, and the rest keep their
  # places. Past that, nobody passes it, so the memory running steps give
  # back goes to it, and a huge claim delays the line by about `@pass_ms`
  # and the time it takes that memory to drain, not its whole wait. A head
  # larger than the limit in force (memory pressure has lowered it below
  # the limit as set) cannot fit until the pressure is gone, so it may be
  # passed all the while.
  defp passable?(head, tables),
    do:
      head.bytes > tables.limit or
        System.monotonic_time(:millisecond) - head.joined < @pass_ms

  defp pass(state, tables, head, behind) do
    {state, kept} =
      Enum.reduce(behind, {state, []}, fn waiter, {state, kept} ->
        case add(tables, waiter.bytes, waiter.pid, waiter.ref) do
          {:ok, ref} -> {granted(state, tables, waiter, ref), kept}
          {:error, _held} -> {state, [waiter | kept]}
        end
      end)

    %{state | line: :queue.from_list([head | Enum.reverse(kept)])}
  end

  defp granted(state, tables, waiter, ref) do
    Process.demonitor(waiter.mref, [:flush])
    report_waited(tables, waiter, :granted)
    GenServer.reply(waiter.from, {:ok, {state.name, ref}})
    watch(state, waiter.pid)
  end

  defp refuse(waiter, tables, why) do
    Process.demonitor(waiter.mref, [:flush])
    report_waited(tables, waiter, :timed_out)
    report_exhausted(tables, waiter.bytes, :atomics.get(tables.held, 1), why)
    GenServer.reply(waiter.from, {:error, :budget_exhausted})
  end

  defp schedule(%{timer: nil, line: line} = state) do
    if :queue.is_empty(line),
      do: state,
      else: %{state | timer: Process.send_after(self(), :serve, @serve_ms)}
  end

  defp schedule(state), do: state

  @impl true
  def terminate(_reason, state) do
    :persistent_term.erase({__MODULE__, state.name})
    :ok
  end

  defp configured_limit do
    proxy = Application.get_env(:alternera_proxy, :proxy, [])
    defaults = Application.get_env(:alternera_proxy, :proxy_defaults, [])

    configured =
      Keyword.get(
        proxy,
        :held_memory_budget_bytes,
        Keyword.get(defaults, :held_memory_budget_bytes)
      )

    default_limit_bytes(configured: configured, total_memory: system_memory())
  end

  defp system_memory do
    :memsup.get_system_memory_data() |> Keyword.get(:total_memory, 0)
  catch
    kind, reason ->
      Logger.warning(
        "[HeldBytesBudget] system memory unknown (#{inspect(kind)} #{inspect(reason)}); " <>
          "the limit falls back to 1 GiB"
      )

      0
  end
end
