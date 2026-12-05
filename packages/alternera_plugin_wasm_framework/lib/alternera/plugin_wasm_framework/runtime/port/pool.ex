defmodule Alternera.PluginWasmFramework.Runtime.Port.Pool do
  @moduledoc """
  The node's `alternera_wasm_host serve` processes for `Runtime.Port`,
  each an Erlang port running one call at a time.

  ## Checkout and checkin

  `checkout/2` answers a free process within the caller's deadline and
  makes the caller its port's owner (`Port.connect/2`): the caller then
  reads and writes the port itself, so a call costs one pipe round trip
  and no relay through this server. `checkin/1` hands the port back. A
  caller that waits past its deadline withdraws; a port granted as it gave
  up is checked straight back in. The port is linked to its owner, so an
  owner killed in mid-call (a step's task the runner stopped) closes the
  port, the OS process reads end of file and exits, and the pool starts
  another.

  A parked guest, one waiting on a `pipeline.call`, keeps its process:
  `port_max` therefore bounds how many language steps are in flight on
  the node, parked ones included, not only how many run. A nested call
  made while its caller's holder is parked in a host call runs on that
  holder's port (`held_port/0`), so one request holds one process
  whatever its depth.

  ## Lending

  The table holds a row per holder and port, `{{pid, port}, depth,
  state}`: `depth` counts the calls stacked in the OS process (the
  holder's own is 1, each borrow one more), `state` is `:busy` while the
  call at that depth drives the port and `:lendable` while it is parked in
  a host call (`lend/3`). `held_port/0` takes a lendable port by moving
  its row one depth deeper and `:busy` in one ETS operation, so two
  borrowers never share it, and a call up the chain whose guest is
  running is never lent one: it checks out a process of its own. A
  borrower's end (`give_back/3`) moves the row back a depth, and a driver
  leaving its host call takes it back (`reclaim/4`) only at its own
  depth: the host runs the calls as a stack, so a driver waits while a
  borrower deeper still has the port, parked or not (an Async step's task
  that outlives the host call that started it), until its deadline. A
  holder's rows go with its port, so a holder killed mid-call leaves none.

  ## Size and lifecycle

  The pool starts `port_min` processes when warmed (`warm/0`, by the
  application when `Runtime.Port` is the runtime), grows on demand to
  `port_max`, and closes idle processes past `port_min` after
  `port_idle_ms`. A process is replaced after `port_max_calls` calls, and
  when idle with more than `port_max_rss_mib` resident, so a slow leak in
  the host or the engine cannot build up. A process that exits is
  replaced. Starts that fail back off, doubling from 100 ms to 30 s;
  after five in a row the runtime is unavailable, every waiting call and
  every new one fails at once with the reason, and the pool keeps trying
  one start at each backoff, warmed or not, until one succeeds. A
  starter that crashes counts as a failed start.

  Each process says hello (the protocol version must be
  `Protocol.version/0`) and loads the shipped modules (`preload/1`) before
  it serves.

  The application env keys, with their defaults: `port_min` (the slot
  limit, `Slots.limit/0`), `port_max` (four times `port_min`),
  `port_idle_ms` (60,000), `port_max_calls` (100,000), `port_max_rss_mib`
  (512).

  ## Telemetry

    * `[:alternera, :wasm_port, :pool]` every 10 s: `ports`,
      `busy`, `idle`, `waiting`, `rss_bytes` (the processes' resident
      memory together);
    * `[:alternera, :wasm_port, :start]`: `duration_ms` of a
      process's start, hello and preloads;
    * `[:alternera, :wasm_port, :exit]`: a process that exited
      unasked, with `reason` in the metadata.
  """

  use GenServer

  require Logger

  alias Alternera.PluginWasmFramework.Runtime.Port.Binary
  alias Alternera.PluginWasmFramework.Runtime.Port.Compiler
  alias Alternera.PluginWasmFramework.Runtime.Port.Protocol
  alias Alternera.PluginWasmFramework.Slots

  @table __MODULE__.Table
  @protocol Protocol.version()
  @tick_ms 10_000
  @hello_timeout_ms 10_000
  @backoff_min_ms 100
  @backoff_max_ms 30_000
  @max_failures 5

  @typedoc "A checked-out process: its port and OS pid."
  @type lease :: %{port: port(), os_pid: pos_integer(), pool: pid()}

  ## API

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  A process for the calling process, which becomes its port's owner,
  waiting until `deadline` (monotonic ms). `:busy` when none came in time;
  `{:error, reason}` when the runtime is unavailable.
  """
  @spec checkout(integer()) :: {:ok, lease()} | :busy | {:error, String.t()}
  def checkout(deadline) do
    ref = make_ref()
    GenServer.cast(__MODULE__, {:checkout, ref, self()})

    receive do
      {^ref, reply} -> reply
    after
      max(deadline - now(), 0) ->
        # Answered after any grant already sent, so the flush finds it.
        # No time limit: the pool never waits on a host, so it answers.
        :ok = GenServer.call(__MODULE__, {:withdraw, ref}, :infinity)

        receive do
          {^ref, {:ok, lease}} -> checkin(lease)
          {^ref, _other} -> :ok
        after
          0 -> :ok
        end

        :busy
    end
  end

  @doc "Hands a checked-out process back."
  @spec checkin(lease()) :: :ok
  def checkin(%{port: port, pool: pool}) do
    try do
      Port.connect(port, pool)
      Process.unlink(port)
    rescue
      # The port closed in the call (killed, or the host died): the pool
      # hears of it from its monitor.
      ArgumentError -> :ok
    end

    GenServer.cast(pool, {:checkin, port})
  end

  @doc "Notes that the calling process holds `port` for a call, driving it."
  @spec hold(port()) :: :ok
  def hold(port) do
    :ets.insert(@table, {{self(), port}, 1, :busy})
    :ok
  end

  @doc """
  Says that the driver at `depth` of `holder`'s port is parked in a host
  call: a call up the chain may borrow the port for the next depth.
  """
  @spec lend(pid(), port(), pos_integer()) :: :ok
  def lend(holder, port, depth) do
    _ = swap({holder, port}, depth, :busy, depth, :lendable)
    :ok
  end

  @doc """
  Ends a borrow at `depth`: the port goes back to the driver below it,
  still parked in its host call, so lendable again.
  """
  @spec give_back(pid(), port(), pos_integer()) :: :ok
  def give_back(holder, port, depth) do
    key = {holder, port}

    _ =
      swap(key, depth, :busy, depth - 1, :lendable) or
        swap(key, depth, :lendable, depth - 1, :lendable)

    :ok
  end

  @doc """
  Takes `holder`'s port back for the driver at `depth` leaving its host
  call, waiting while a borrower deeper still has it, until `deadline`
  (monotonic ms). Only that depth matches, so a borrower parked in a host
  call of its own is never taken from. `:closed` when the port went
  meanwhile, `:timeout` when a borrower kept it past the deadline.
  """
  @spec reclaim(pid(), port(), pos_integer(), integer()) :: :ok | :closed | :timeout
  def reclaim(holder, port, depth, deadline) do
    cond do
      swap({holder, port}, depth, :lendable, depth, :busy) -> :ok
      Port.info(port) == nil -> :closed
      :ets.lookup(@table, {holder, port}) == [] -> :closed
      now() >= deadline -> :timeout
      true -> Process.sleep(1) && reclaim(holder, port, depth, deadline)
    end
  end

  # One row from `{depth, state}` to `{depth2, state2}` in one operation:
  # true when this process changed it.
  defp swap(key, depth, state, depth2, state2) do
    :ets.select_replace(@table, [{{key, depth, state}, [], [{{{key}, depth2, state2}}]}]) == 1
  end

  @doc "Notes that the calling process no longer holds `port`."
  @spec unhold(port()) :: :ok
  def unhold(port) do
    :ets.delete(@table, {self(), port})
    :ok
  end

  @doc """
  A port to borrow for a nested call: that of the nearest holder up this
  process's chain of callers (itself, then `$callers`) whose driver is
  parked in a host call, taken (`:busy`, one depth deeper) so no other
  caller borrows it meanwhile. Answers the holder, the port and the
  borrow's depth; end it with `give_back/3`. `:none` when no holder up the
  chain is parked, or when a borrow would stack more calls in its process
  than the host holds instances for (`Binary.instances/0`; sibling Async
  tasks, each parked in a host call, stack one deeper each): the call
  checks out a process of its own.
  """
  @spec held_port() :: {:ok, pid(), port(), pos_integer()} | :none
  def held_port do
    deepest = Binary.instances() - 1

    # `$callers` is OTP's own record of who started this process.
    Enum.find_value([self() | Process.get(:"$callers", [])], :none, fn pid ->
      @table
      |> :ets.select([
        {{{pid, :"$1"}, :"$2", :lendable}, [{:"=<", :"$2", deepest}], [{{:"$1", :"$2"}}]}
      ])
      |> Enum.find_value(fn {port, depth} ->
        if swap({pid, port}, depth, :lendable, depth + 1, :busy),
          do: {:ok, pid, port, depth + 1}
      end)
    end)
  end

  @doc false
  # The rows of `pid`'s ports, `{port, depth, state}`, for a test.
  def rows(pid),
    do: :ets.select(@table, [{{{pid, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}])

  @doc """
  Says that `module` (`Runtime.Port`) is a shipped language's: every
  process loads it as it starts and keeps it; one already running loads
  it on its first call that needs it.
  """
  @spec preload(struct()) :: :ok
  def preload(module), do: GenServer.call(__MODULE__, {:preload, module})

  @doc "Whether `raw_digest` is a preloaded module's (a call loads it pinned)."
  @spec preloaded?(binary()) :: boolean()
  def preloaded?(raw_digest), do: :ets.member(@table, {:preload, raw_digest})

  @doc "Starts `port_min` processes and keeps that many from now on."
  @spec warm() :: :ok
  def warm, do: GenServer.cast(__MODULE__, :warm)

  @doc "The pool's counts, for a test or a look."
  @spec stats() :: map()
  def stats, do: GenServer.call(__MODULE__, :stats)

  @doc "Closes every process (a test's clean slate); the pool stays up."
  @spec drain() :: :ok
  def drain, do: GenServer.call(__MODULE__, :drain, 30_000)

  @doc false
  def table, do: @table

  ## Server

  @impl GenServer
  def init(_opts) do
    Process.flag(:trap_exit, true)
    :ets.new(@table, [:named_table, :public, :ordered_set, read_concurrency: true])
    Process.send_after(self(), :tick, @tick_ms)

    {:ok,
     %{
       ports: %{},
       idle: [],
       waiting: :queue.new(),
       watchers: %{},
       starting: 0,
       failures: 0,
       unavailable: nil,
       retry: nil,
       preload: %{},
       warm?: false,
       retiring: MapSet.new(),
       starters: MapSet.new()
     }}
  end

  @impl GenServer
  def handle_cast({:checkout, ref, pid}, %{unavailable: reason} = state) when reason != nil do
    send(pid, {ref, {:error, reason}})
    {:noreply, state}
  end

  def handle_cast({:checkout, ref, pid}, state) do
    watcher = Process.monitor(pid)

    state = %{
      state
      | waiting: :queue.in({ref, pid}, state.waiting),
        watchers: Map.put(state.watchers, ref, watcher)
    }

    {:noreply, state |> serve_waiting() |> grow()}
  end

  def handle_cast({:checkin, port}, state) do
    case Map.fetch(state.ports, port) do
      {:ok, entry} ->
        entry = %{entry | holder: nil, calls: entry.calls + 1, idle_since: now()}
        state = put_in(state.ports[port], entry)

        if entry.calls >= setting(:port_max_calls, 100_000),
          do: {:noreply, state |> retire(port) |> grow()},
          else: {:noreply, serve_waiting(%{state | idle: [port | state.idle]})}

      :error ->
        {:noreply, state}
    end
  end

  def handle_cast(:warm, state), do: {:noreply, grow(%{state | warm?: true})}

  @impl GenServer
  def handle_call({:withdraw, ref}, _from, state), do: {:reply, :ok, forget_waiter(state, ref)}

  # Loads nothing here: a load waits on the host, and this server must keep
  # answering checkouts. A process started from now on loads the module as
  # it starts; one already running loads it, pinned, on its first call
  # (`Runtime.Port` answers `not_loaded` with a load).
  def handle_call({:preload, module}, _from, state) do
    :ets.insert(@table, {{:preload, module.raw}, true})
    {:reply, :ok, %{state | preload: Map.put(state.preload, module.raw, module)}}
  end

  def handle_call(:stats, _from, state) do
    stats = %{
      ports: map_size(state.ports),
      idle: length(state.idle),
      busy: map_size(state.ports) - length(state.idle),
      waiting: :queue.len(state.waiting),
      starting: state.starting,
      unavailable: state.unavailable
    }

    {:reply, stats, state}
  end

  def handle_call(:drain, _from, state) do
    state = Enum.reduce(Map.keys(state.ports), %{state | warm?: false}, &retire(&2, &1))
    {:reply, :ok, state}
  end

  @impl GenServer
  def handle_info({:started, port, os_pid, ms}, state) do
    monitor = Port.monitor(port)
    entry = %{os_pid: os_pid, monitor: monitor, holder: nil, calls: 0, idle_since: now()}
    :telemetry.execute([:alternera, :wasm_port, :start], %{duration_ms: ms}, %{})
    # A start that worked ends the backoff another one's failure began.
    if state.retry, do: Process.cancel_timer(state.retry)

    state = %{
      state
      | ports: Map.put(state.ports, port, entry),
        idle: [port | state.idle],
        starting: state.starting - 1,
        failures: 0,
        unavailable: nil,
        retry: nil
    }

    {:noreply, state |> serve_waiting() |> grow()}
  end

  def handle_info({:start_failed, reason}, state) do
    failures = state.failures + 1
    Logger.error("A WebAssembly host process did not start (#{failures} in a row): #{reason}")
    state = %{state | starting: state.starting - 1, failures: failures}

    state =
      if failures >= @max_failures do
        message =
          "the WebAssembly host is unavailable after #{failures} failed starts: #{reason}"

        for {ref, pid} <- :queue.to_list(state.waiting), do: send(pid, {ref, {:error, message}})
        Enum.each(state.watchers, fn {_ref, watcher} -> Process.demonitor(watcher, [:flush]) end)
        %{state | unavailable: message, waiting: :queue.new(), watchers: %{}}
      else
        state
      end

    delay = min(@backoff_min_ms * Integer.pow(2, failures - 1), @backoff_max_ms)
    # Starts that fail together keep one backoff, the latest.
    if state.retry, do: Process.cancel_timer(state.retry)
    {:noreply, %{state | retry: Process.send_after(self(), :retry, delay)}}
  end

  def handle_info(:retry, state), do: {:noreply, grow(%{state | retry: nil}, :retry)}

  def handle_info({:DOWN, _monitor, :port, port, reason}, state) do
    retiring? = MapSet.member?(state.retiring, port)

    # No log line here: a port's monitor says `:normal` however its process
    # ended. An idle one's exit status reached the pool first and was logged
    # (the `:exit_status` clause); a held one's holder logs its call stopping.
    if Map.has_key?(state.ports, port) and not retiring? do
      :telemetry.execute([:alternera, :wasm_port, :exit], %{count: 1}, %{
        reason: reason
      })
    end

    # The rows of a holder that went without `unhold/1` (a step's task
    # the runner killed mid-call closes its port with it).
    :ets.match_delete(@table, {{:_, port}, :_, :_})

    state = %{
      state
      | ports: Map.delete(state.ports, port),
        idle: List.delete(state.idle, port),
        retiring: MapSet.delete(state.retiring, port)
    }

    {:noreply, grow(state)}
  end

  def handle_info({:DOWN, watcher, :process, _pid, _reason}, state) do
    case Enum.find(state.watchers, fn {_ref, w} -> w == watcher end) do
      {ref, _watcher} -> {:noreply, forget_waiter(state, ref)}
      nil -> {:noreply, state}
    end
  end

  # An idle process that exited: its status (the monitor reports it).
  def handle_info({port, {:exit_status, status}}, state) when is_port(port) do
    unless MapSet.member?(state.retiring, port),
      do: Logger.error("An idle WebAssembly host process exited with status #{status}")

    {:noreply, state}
  end

  def handle_info({port, {:data, frame}}, state) when is_port(port) do
    Logger.error("An idle WebAssembly host process sent #{inspect(frame, limit: 8)}; closing it")
    {:noreply, state |> retire(port) |> grow()}
  end

  # A starter that ended: normally after its `:started` or `:start_failed`;
  # a crash sent neither, so it is a failed start.
  def handle_info({:EXIT, pid, reason}, state) do
    if MapSet.member?(state.starters, pid) do
      state = %{state | starters: MapSet.delete(state.starters, pid)}

      if reason == :normal,
        do: {:noreply, state},
        else: handle_info({:start_failed, "the starter crashed: #{inspect(reason)}"}, state)
    else
      {:noreply, state}
    end
  end

  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, @tick_ms)
    rss = rss(state)
    state = state |> reap() |> recycle(rss) |> grow()

    :telemetry.execute(
      [:alternera, :wasm_port, :pool],
      %{
        ports: map_size(state.ports),
        busy: map_size(state.ports) - length(state.idle),
        idle: length(state.idle),
        waiting: :queue.len(state.waiting),
        rss_bytes: rss |> Map.values() |> Enum.sum()
      },
      %{}
    )

    {:noreply, state}
  end

  ## Waiting and granting

  defp serve_waiting(%{idle: []} = state), do: state

  defp serve_waiting(%{idle: [port | idle]} = state) do
    case :queue.out(state.waiting) do
      {:empty, _queue} ->
        state

      {{:value, {ref, pid}}, waiting} ->
        {watcher, watchers} = Map.pop(state.watchers, ref)
        if watcher, do: Process.demonitor(watcher, [:flush])
        state = %{state | waiting: waiting, watchers: watchers, idle: idle}

        case grant(port, pid) do
          :ok ->
            entry = state.ports[port]
            send(pid, {ref, {:ok, %{port: port, os_pid: entry.os_pid, pool: self()}}})
            serve_waiting(put_in(state.ports[port].holder, pid))

          :closed ->
            # Closed while idle: its monitor will say so. The waiter goes
            # back to the front.
            serve_waiting(%{
              state
              | waiting: :queue.in_r({ref, pid}, state.waiting),
                watchers: Map.put(state.watchers, ref, Process.monitor(pid))
            })
        end
    end
  end

  defp grant(port, pid) do
    Port.connect(port, pid)
    Process.unlink(port)
    :ok
  rescue
    ArgumentError -> :closed
  end

  defp forget_waiter(state, ref) do
    {watcher, watchers} = Map.pop(state.watchers, ref)
    if watcher, do: Process.demonitor(watcher, [:flush])
    waiting = :queue.filter(fn {r, _pid} -> r != ref end, state.waiting)
    %{state | waiting: waiting, watchers: watchers}
  end

  ## Size

  # Starts what the waiting calls and the warm minimum need, within
  # port_max and not while backing off.
  defp grow(state, why \\ :need)
  defp grow(%{retry: retry} = state, :need) when retry != nil, do: state

  defp grow(state, why) do
    total = map_size(state.ports) + state.starting
    min = if state.warm?, do: port_min(), else: 0
    want_for_waiting = :queue.len(state.waiting) - length(state.idle) - state.starting
    # An unavailable runtime has no waiting calls to grow for: its retry
    # tries one start anyway, or it would never come back.
    probe = if why == :retry and state.unavailable != nil, do: 1 - total, else: 0
    want = Enum.max([min - total, want_for_waiting, probe]) |> min(port_max() - total) |> max(0)

    # After a failure, one start at a time until one succeeds.
    want = if state.failures > 0, do: min(want, 1 - state.starting) |> max(0), else: want

    Enum.reduce(1..want//1, state, fn _n, acc -> start_port(acc) end)
  end

  defp start_port(state) do
    pool = self()
    preloads = Map.values(state.preload)
    starter = spawn_link(fn -> starter(pool, preloads) end)
    %{state | starting: state.starting + 1, starters: MapSet.put(state.starters, starter)}
  end

  @doc """
  Starts one host process in the calling process, checks its hello (the
  binary is there, runs, and speaks this node's protocol) and closes it:
  `:ok`, or why not, in words that name the path. `Runtime.resolve/0`
  asks before it chooses the port runtime, so a binary of an older
  protocol is not found out only by every step failing.
  """
  @spec probe() :: :ok | {:error, String.t()}
  def probe do
    # The host runs under a process of its own. A host that exits before
    # it reads its hello closes the port with `:epipe`, an exit signal to
    # the port's owner that would otherwise take the caller (the node's
    # boot, through `Runtime.resolve/0`) down with it.
    {pid, ref} = spawn_monitor(fn -> exit({:probed, probe_here()}) end)

    receive do
      {:DOWN, ^ref, :process, ^pid, {:probed, result}} ->
        result

      {:DOWN, ^ref, :process, ^pid, reason} ->
        {:error,
         "the WebAssembly host program #{Binary.path()} cannot serve: " <>
           "the host exited before its hello (#{inspect(reason)})"}
    end
  end

  defp probe_here do
    case open([]) do
      {:ok, port, os_pid} ->
        catch_close(port)
        Compiler.kill(os_pid)
        :ok

      {:error, reason} ->
        {:error, "the WebAssembly host program #{Binary.path()} cannot serve: #{reason}"}
    end
  end

  defp starter(pool, preloads) do
    started = now()

    case open(preloads) do
      {:ok, port, os_pid} ->
        Port.connect(port, pool)
        Process.unlink(port)
        send(pool, {:started, port, os_pid, now() - started})

      {:error, reason} ->
        send(pool, {:start_failed, reason})
    end
  end

  defp open(preloads) do
    with :ok <- Binary.available(),
         {:ok, port, os_pid} <- spawn_host() do
      with :ok <- hello(port),
           :ok <- load_all(port, preloads) do
        {:ok, port, os_pid}
      else
        {:error, reason} ->
          Compiler.kill(os_pid)
          catch_close(port)
          {:error, reason}
      end
    end
  end

  # The binary may go between the check and the start (a rebuild), and
  # the process may exit before it is asked for its pid.
  defp spawn_host do
    port =
      Port.open({:spawn_executable, Binary.path()}, [
        :binary,
        {:packet, 4},
        :exit_status,
        :use_stdio,
        env: Binary.env(),
        args: ["serve" | Binary.args()]
      ])

    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> {:ok, port, os_pid}
      nil -> {:error, "the host exited as it started"}
    end
  rescue
    error in [ArgumentError, ErlangError] ->
      {:error, "the host could not be started: #{Exception.message(error)}"}
  end

  defp hello(port) do
    Port.command(port, Protocol.hello())

    receive do
      {^port, {:data, frame}} ->
        case Protocol.decode_hello(frame) do
          {:ok, %{protocol: version}} when version == @protocol ->
            :ok

          {:ok, hello} ->
            {:error,
             "the host speaks protocol #{hello.protocol}, this node #{Protocol.version()}"}

          :error ->
            {:error, "the host answered hello with #{inspect(frame, limit: 8)}"}
        end

      {^port, {:exit_status, status}} ->
        {:error, "the host exited with status #{status} before its hello"}
    after
      @hello_timeout_ms -> {:error, "the host did not answer hello in #{@hello_timeout_ms} ms"}
    end
  end

  defp load_all(port, preloads) do
    Enum.reduce_while(preloads, :ok, fn module, :ok ->
      case Protocol.load_into(port, module.raw, true, module.path) do
        :ok -> {:cont, :ok}
        {_error, reason} -> {:halt, {:error, "could not load a shipped module: #{reason}"}}
      end
    end)
  end

  # Closes a process on purpose: its exit is not logged as a failure.
  defp retire(state, port) do
    catch_close(port)

    %{
      state
      | idle: List.delete(state.idle, port),
        retiring: MapSet.put(state.retiring, port)
    }
  end

  defp catch_close(port) do
    Port.close(port)
  rescue
    ArgumentError -> :ok
  end

  defp reap(state) do
    idle_ms = setting(:port_idle_ms, 60_000)
    keep = if state.warm?, do: port_min(), else: 0

    {_kept, state} =
      state.idle
      |> Enum.sort_by(&state.ports[&1].idle_since, :desc)
      |> Enum.reduce({map_size(state.ports), state}, fn port, {count, acc} ->
        if count > keep and now() - acc.ports[port].idle_since > idle_ms,
          do: {count - 1, retire(acc, port)},
          else: {count, acc}
      end)

    state
  end

  defp recycle(state, rss) do
    limit = setting(:port_max_rss_mib, 512) * 1_048_576

    Enum.reduce(state.idle, state, fn port, acc ->
      if Map.get(rss, port, 0) > limit do
        Logger.info("Replacing a WebAssembly host process with #{rss[port]} bytes resident")
        retire(acc, port)
      else
        acc
      end
    end)
  end

  # Resident bytes per port: from `/proc` on Linux (a slim container may
  # have no `ps`), else from one `ps` for all of them.
  defp rss(%{ports: ports}) when map_size(ports) == 0, do: %{}

  defp rss(state) do
    if File.dir?("/proc/self"), do: proc_rss(state), else: ps_rss(state)
  end

  # A process that exited since the pool last heard of it has no status
  # file: expected, so it is left out without a log, and its `:DOWN`
  # follows.
  defp proc_rss(state) do
    for {port, entry} <- state.ports,
        {:ok, status} <- [File.read("/proc/#{entry.os_pid}/status")],
        [_line, kib] <- [Regex.run(~r/^VmRSS:\s+(\d+) kB/m, status)],
        into: %{},
        do: {port, String.to_integer(kib) * 1024}
  end

  defp ps_rss(state) do
    by_pid = Map.new(state.ports, fn {port, entry} -> {Integer.to_string(entry.os_pid), port} end)
    pids = by_pid |> Map.keys() |> Enum.join(",")

    case System.cmd("ps", ["-o", "pid=,rss=", "-p", pids], stderr_to_stdout: true) do
      {out, _status} ->
        for line <- String.split(out, "\n", trim: true),
            [pid, kib] <- [String.split(line)],
            port = by_pid[pid],
            port != nil,
            {kib, ""} <- [Integer.parse(kib)],
            into: %{},
            do: {port, kib * 1024}
    end
  rescue
    error in ErlangError ->
      Logger.warning(
        "Could not read the WebAssembly host processes' memory: #{Exception.message(error)}"
      )

      %{}
  end

  ## Settings

  defp port_min, do: setting(:port_min, Slots.limit())
  defp port_max, do: max(setting(:port_max, 4 * port_min()), 1)

  defp setting(key, default) do
    case Application.get_env(:alternera_plugin_wasm_framework, key) do
      value when is_integer(value) and value >= 0 -> value
      _unset -> default
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
