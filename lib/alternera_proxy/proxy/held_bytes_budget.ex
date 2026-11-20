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

  A restart recreates the tables empty; holds claimed before it release
  into nothing, which is harmless. Between a crash and the restart a claim
  succeeds uncounted rather than raising in the codec.
  """

  use GenServer
  require Logger

  @exhausted_event [:alternera_proxy, :held_bytes_budget, :exhausted]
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
      tables -> claim_in(tables, budget, bytes)
    end
  rescue
    # The tables went with a budget process that crashed: uncounted.
    ArgumentError -> {:ok, nil}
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
  (`scale_limit/2`).
  """
  @spec stats(atom()) :: %{
          required(:limit_bytes) => non_neg_integer(),
          required(:held_bytes) => non_neg_integer(),
          required(:claims) => non_neg_integer(),
          optional(:base_limit_bytes) => non_neg_integer(),
          optional(:scale_percent) => 1..100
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
          scale_percent: tables.scale
        }
    end
  rescue
    ArgumentError -> %{limit_bytes: 0, held_bytes: 0, claims: 0}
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
  defp claim_in(tables, budget, bytes) do
    ref = make_ref()
    pid = self()
    :ets.insert(tables.ledger, {ref, pid, bytes})
    held = :atomics.add_get(tables.held, 1, bytes)

    if held > tables.limit do
      :atomics.sub(tables.held, 1, bytes)
      :ets.delete(tables.ledger, ref)
      warn_exhausted(tables, bytes, held - bytes, :claim)

      :telemetry.execute(
        @exhausted_event,
        %{requested_bytes: bytes, held_bytes: held - bytes, limit_bytes: tables.limit},
        %{}
      )

      {:error, :budget_exhausted}
    else
      GenServer.cast(budget, {:watch, pid})
      {:ok, {budget, ref}}
    end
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
      warn_exhausted(tables, bytes, held - bytes, :grow)

      :telemetry.execute(
        @exhausted_event,
        %{requested_bytes: bytes, held_bytes: held - bytes, limit_bytes: tables.limit},
        %{grow: true}
      )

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

    :persistent_term.put(
      {__MODULE__, name},
      %{counts: counts, ledger: ledger, held: held, limit: limit, base: limit, scale: 100}
    )

    Logger.info("[HeldBytesBudget] limit #{limit} bytes#{if limit == 0, do: " (off)", else: ""}")

    {:ok, %{name: name, monitored: %{}}}
  end

  # The limit's changes (`set_limit/2`, `scale_limit/2`) are made here, one
  # at a time: each reads the tables and writes them back whole.
  @impl true
  def handle_call({:set_limit, bytes}, _from, state) do
    %{base: before, scale: scale} = tables = :persistent_term.get({__MODULE__, state.name})
    put_tables(state.name, %{tables | base: bytes, limit: scaled(bytes, scale)})
    {:reply, before, state}
  end

  def handle_call({:scale_limit, percent}, _from, state) do
    tables = :persistent_term.get({__MODULE__, state.name})

    unless tables.scale == percent,
      do: put_tables(state.name, %{tables | scale: percent, limit: scaled(tables.base, percent)})

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:watch, pid}, state) do
    if Map.has_key?(state.monitored, pid) do
      {:noreply, state}
    else
      {:noreply, %{state | monitored: Map.put(state.monitored, pid, Process.monitor(pid))}}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, _reason}, state) do
    with %{} = tables <- tables(state.name) do
      for {ref, ^pid, _bytes} <- :ets.match_object(tables.ledger, {:_, pid, :_}),
          [{^ref, ^pid, bytes}] <- [:ets.take(tables.ledger, ref)] do
        :atomics.sub(tables.held, 1, bytes)
      end
    end

    {:noreply, %{state | monitored: Map.delete(state.monitored, pid)}}
  end

  def handle_info(_message, state), do: {:noreply, state}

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
