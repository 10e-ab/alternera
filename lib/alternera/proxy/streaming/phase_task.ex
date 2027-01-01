defmodule Alternera.Proxy.Streaming.PhaseTask do
  @moduledoc """
  Runs a pipeline phase in a task of its own on a codec's behalf and waits
  for it, so a step that runs past its timeout is stopped with the task
  (`Pipelines.StepWatchdog`) and never with the client's connection, and a
  phase that hangs ends at the bound (`bound_ms/0`) with an answer instead
  of a held socket (`docs/design/STEP_TIMEOUT_ENFORCEMENT.md`).

  The HTTP/1.1 forwarder runs a phase whose every step promises to return
  in time in its own process (`inline/1`, `Pipelines.PhasePlace`), since
  handing it over costs more than such a phase does. It runs any other
  request decision (`kept/2`) and later phase (`phase/4`) in one process it
  keeps for the connection, and waits: its connection process serves one
  exchange at a time, so the phases of an exchange and of the next ones on
  the connection share that process, which each phase finds as a task would
  be (`kept/2`). The HTTP/2 codec serves every stream of a connection, so
  it waits (`run/2`) only for the rules on a body that went
  over its hold and when `H2HolderCodec`'s cap on phases pending is
  reached; otherwise it starts a phase with `start/1` and goes on serving
  the other streams, and turns what comes back (the task's
  `{:pipeline_task, token, result}`, its `:DOWN`, or the bound passing)
  into the same answer with `settle/3`, or, for the rules on a held body,
  as a decision's end is answered. (The HTTP/2 request decision is a task of its own,
  `H2HolderCodec.start_decision/5`.) The task copies a test's own
  settings-cache and engine instances, the mark that lets the watchdog
  kill it (`PipelineHook.decision_pdict_entries/0`) and the caller's log
  metadata, as the HTTP/2 decision task does.
  """

  require Logger

  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.SettingsCache

  @typedoc """
  What a phase is called in a log line: the text, or a function that gives
  it, for a caller whose text takes building (an inspected id) and is
  wanted only when the phase fails.
  """
  @type label :: String.t() | (-> String.t())

  @typedoc "What `run/2` comes back with."
  @type result ::
          {:ok, term()}
          | {:raised, :error | :exit | :throw, term(), Exception.stacktrace()}
          | {:died, pid(), term()}
          | :bound

  @doc """
  The wall-clock bound on one phase: the longest timeout a step may set
  with a margin, unless the installation sets one
  (`config :alternera, :pipeline_decision_timeout_ms`). The HTTP/2
  codec's request decision runs under the same bound.
  """
  @spec bound_ms() :: pos_integer()
  def bound_ms do
    Alternera.ScopedEnv.get(:pipeline_decision_timeout_ms) ||
      PipelineHook.max_step_timeout_ms() + 1_000
  end

  @typedoc "A task `start/1` started: its pid, its monitor and the token its answer carries."
  @type task :: %{pid: pid(), monitor: reference(), token: reference()}

  @doc """
  `fun` in a task under one of the phase task supervisors (`supervisor/0`), not waited for:
  the task sends `{:pipeline_task, token, result}` to the caller, where
  `result` is `{:ok, value}` or `{:raised, kind, reason, stacktrace}`, and
  the caller monitors it. The caller keeps the bound (`bound_ms/0`)
  itself and kills the task when it passes. `{:error, reason}` when the
  task could not start.
  """
  @spec start((-> term())) :: {:ok, task()} | {:error, term()}
  def start(fun) do
    pdict = SettingsCache.instance_pdict_entries() ++ PipelineHook.decision_pdict_entries()
    metadata = Logger.metadata()
    parent = self()
    token = make_ref()

    task = fn ->
      roomy_heap()
      Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
      Logger.metadata(metadata)
      send(parent, {:pipeline_task, token, caught(fun)})
    end

    case Task.Supervisor.start_child(supervisor(), task) do
      {:ok, pid} -> {:ok, %{pid: pid, monitor: Process.monitor(pid), token: token}}
      {:error, reason} -> {:error, reason}
    end
  end

  # A process starts with 233 words of heap and grows it a step at a time,
  # copying what is live at each step; a task that runs a pipeline phase or
  # builds a recorded row outgrows that several times in its few hundred
  # microseconds.
  @task_heap_words 4096

  @doc """
  Gives the calling process, a task that lives for one phase or one
  recorded row, a heap of `#{@task_heap_words}` words (32 KiB) from its
  first collection on, so that it does not grow there a step at a time.
  Counted over a load run with a headers pipeline, the node made 35 % fewer
  garbage collections (18.5 a request to 12.0) and spent about 7 % less CPU
  a request. The heap is the task's own and goes with it; a long-lived
  process (a connection, a codec) is left at the VM's default, since there
  the room would be held for as long as the connection is.
  """
  @spec roomy_heap() :: :ok
  def roomy_heap do
    Process.flag(:min_heap_size, @task_heap_words)
    :ok
  end

  @doc """
  The supervisor a task started by the calling process goes under: one of
  the partitions of `#{inspect(__MODULE__)}.Supervisors`
  (`Alternera.Application`), picked by the caller's pid, so the
  codecs of a busy node spread their starts over as many supervisors as
  there are schedulers.
  """
  @spec supervisor() :: {:via, module(), {module(), pid()}}
  def supervisor, do: {:via, PartitionSupervisor, {__MODULE__.Supervisors, self()}}

  @doc """
  A task `start/1` started, stopped without its answer: the task killed,
  its monitor dropped and an answer already sent discarded.
  """
  @spec stop(task()) :: :ok
  def stop(%{pid: pid, monitor: monitor, token: token}) do
    Process.exit(pid, :kill)
    Process.demonitor(monitor, [:flush])
    flush(token)
  end

  @doc """
  `fun` in a task (`start/1`), waited for here with `bound_ms/0` as the
  limit: `{:ok, result}`; `{:raised, kind, reason, stacktrace}` when it
  raised, threw or exited; `{:died, pid, reason}` when the task died
  before answering (a step's timeout killed it); `:bound` when the bound
  passed, the task killed and the kill logged under `label` (what the
  phase is, for the log line). A task that cannot start runs `fun` in the
  calling process, logged.
  """
  @spec run((-> term()), label()) :: result()
  def run(fun, label), do: run_in_task(fun, label)

  @doc """
  `fun` in the calling process, for a phase whose steps all promise to
  return in time: nothing can stop it here. Answers as `kept/2` does,
  `{:ok, result}` or `{:raised, kind, reason, stacktrace}`. The phase finds
  the caller's process dictionary with the mark of an inline phase
  (`PipelineHook.inline_pdict_entries/0`), and the caller finds its own,
  log metadata included, as it was, except for the random state, which goes
  on from where the phase left it. A phase that left a large heap is
  collected after, as the kept process is after every phase: the connection
  may be idle next, for as long as the client keeps it open.
  """
  @spec inline((-> term())) :: result()
  def inline(fun) do
    saved = Process.get()
    Enum.each(PipelineHook.inline_pdict_entries(), fn {key, value} -> Process.put(key, value) end)
    result = caught(fun)
    seed = Process.get(:rand_seed)
    reset_pdict(saved)
    if seed, do: Process.put(:rand_seed, seed)
    collect_large()
    result
  end

  # 512 KiB on a 64-bit VM: what a phase of a few small steps never reaches.
  @large_heap_words 65_536

  defp collect_large do
    {:total_heap_size, words} = Process.info(self(), :total_heap_size)
    if words > @large_heap_words, do: :erlang.garbage_collect()
    :ok
  end

  # The caller's kept process, in its process dictionary: the handle is
  # this module's own, read and written here only, and a connection
  # process has no state of its own that reaches every phase's call.
  @kept_key {__MODULE__, :kept}

  # How long a kept process waits for a phase before it hibernates.
  @kept_idle_ms 1_000

  @doc """
  `fun` in the calling process's kept phase process, waited for here as
  `run/2` waits, with the same answers. For a caller that serves one
  exchange at a time and waits for each of its phases (the HTTP/1.1
  connection process): it starts the process at its first phase and uses
  it for the phases after, on this exchange and the next ones of the
  connection, so a phase costs two messages and not a process started
  under a supervisor and its exit.

  Each phase finds the process as a task would be: its process dictionary
  is put back to what it was at the start, then given the caller's
  entries and log metadata, as `start/1` gives a task. After a phase the
  process is kept only if it is as it started (`reusable?/1`) and no
  step's timeout is about to kill it (`PipelineHook.kill_pending?/0`);
  otherwise it ends and the next phase starts another, as it does after a
  phase that raised, a step's timeout that killed it
  (`Pipelines.StepWatchdog`) and the bound. A kept process collects its
  garbage after each phase, so it holds nothing of an exchange that is
  over, and drops any message that comes for it between two phases. It ends with the caller, and after `#{@kept_idle_ms}` ms without
  a phase it hibernates, so an idle connection holds no heap for it. A
  process that cannot start leaves the phase to `run/2`.
  """
  @spec kept((-> term()), label()) :: result()
  def kept(fun, label) do
    case kept_process() do
      {:ok, %{pid: pid, monitor: monitor}} ->
        token = make_ref()
        pdict = SettingsCache.instance_pdict_entries() ++ PipelineHook.decision_pdict_entries()
        send(pid, {:phase, self(), token, fun, pdict, Logger.metadata()})
        bound = bound_ms()

        receive do
          {:phase_done, ^token, result, true} ->
            result

          {:phase_done, ^token, result, false} ->
            forget_kept(monitor)
            result

          {:DOWN, ^monitor, :process, ^pid, reason} ->
            Process.delete(@kept_key)
            {:died, pid, reason}
        after
          bound ->
            Process.exit(pid, :kill)
            forget_kept(monitor)
            flush_kept(token)
            log_bound(label, bound)
            :bound
        end

      {:error, reason} ->
        Logger.warning(
          "could not start a phase process for #{text(label)}: #{inspect(reason)}; " <>
            "running it in a task"
        )

        run_in_task(fun, label)
    end
  end

  defp kept_process do
    case Process.get(@kept_key) do
      %{pid: pid, monitor: monitor} = kept ->
        if Process.alive?(pid) do
          {:ok, kept}
        else
          forget_kept(monitor)
          start_kept()
        end

      nil ->
        start_kept()
    end
  end

  defp start_kept do
    parent = self()

    start =
      Task.Supervisor.start_child(supervisor(), fn ->
        roomy_heap()
        parent_monitor = Process.monitor(parent)

        kept_loop(%{
          parent: parent,
          parent_monitor: parent_monitor,
          pdict: Process.get(),
          links: links()
        })
      end)

    with {:ok, pid} <- start do
      kept = %{pid: pid, monitor: Process.monitor(pid)}
      Process.put(@kept_key, kept)
      {:ok, kept}
    end
  end

  defp forget_kept(monitor) do
    Process.demonitor(monitor, [:flush])
    Process.delete(@kept_key)
    :ok
  end

  defp flush_kept(token) do
    receive do
      {:phase_done, ^token, _result, _keep?} -> :ok
    after
      0 -> :ok
    end
  end

  defp kept_loop(%{parent: parent, parent_monitor: parent_monitor} = kept) do
    receive do
      {:phase, ^parent, token, fun, pdict, metadata} ->
        Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
        Logger.metadata(metadata)
        result = caught(fun)
        kill_pending? = PipelineHook.kill_pending?()
        reset_pdict(kept.pdict)
        keep? = match?({:ok, _value}, result) and not kill_pending? and reusable?(kept)
        send(parent, {:phase_done, token, result, keep?})
        if keep?, do: collected_loop(kept), else: :ok

      {:DOWN, ^parent_monitor, :process, ^parent, _reason} ->
        :ok

      # Anything else that comes between two phases was meant for a phase
      # that is over (a timer it left, a late reply): dropped here, so the
      # next phase starts with the empty mailbox a new task has.
      _late ->
        kept_loop(kept)
    after
      @kept_idle_ms ->
        :proc_lib.hibernate(__MODULE__, :kept_loop_awake, [kept])
    end
  end

  # The phase's data is garbage by now and nothing of it is on this
  # function's stack, so a collection gives all of it back, and with it
  # the bodies it referred to: a task gave them back by ending, and this
  # process would hold them until its heap filled again, for as long as
  # the connection keeps sending requests.
  defp collected_loop(kept) do
    :erlang.garbage_collect()
    kept_loop(kept)
  end

  @doc false
  # Where a kept process goes on when a message wakes it from hibernation.
  def kept_loop_awake(kept), do: kept_loop(kept)

  defp reset_pdict(pdict) do
    _ = :erlang.erase()
    Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
  end

  # Whether the process is as it started, so the next phase finds what a
  # new task would give it: nothing left in its mailbox, no link, monitor
  # or exit trapping a step added, nobody but the caller watching it (a
  # lock, a registration or a pool slot that is given back when its holder
  # ends would otherwise be held for as long as the connection).
  defp reusable?(%{parent: parent, parent_monitor: _monitor, links: links}) do
    [
      message_queue_len: queued,
      links: links_now,
      monitors: monitors,
      monitored_by: watchers,
      trap_exit: trap_exit?
    ] =
      Process.info(self(), [:message_queue_len, :links, :monitors, :monitored_by, :trap_exit])

    queued == 0 and links_now == links and monitors == [process: parent] and
      watchers == [parent] and not trap_exit?
  end

  defp links do
    {:links, links} = Process.info(self(), :links)
    links
  end

  defp run_in_task(fun, label) do
    case start(fun) do
      {:ok, %{pid: pid, monitor: monitor, token: token} = task} ->
        bound = bound_ms()

        receive do
          {:pipeline_task, ^token, result} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, ^pid, reason} ->
            {:died, pid, reason}
        after
          bound ->
            stop(task)
            log_bound(label, bound)
            :bound
        end

      {:error, reason} ->
        Logger.error(
          "could not start a task for #{text(label)}: #{inspect(reason)}; running it in the " <>
            "connection's process"
        )

        caught(fun)
    end
  end

  @doc """
  Logs that the phase `label` ran past `bound` milliseconds and was
  stopped, for a caller that keeps the bound of a `start/1` task itself.
  """
  @spec log_bound(label(), pos_integer()) :: :ok
  def log_bound(label, bound),
    do: Logger.error("#{text(label)} ran past #{bound}ms and was stopped; answering 504")

  defp text(label) when is_function(label, 0), do: label.()
  defp text(label) when is_binary(label), do: label

  @doc """
  A phase on `exchange` (the response head's steps, a held body's, On
  error for an upstream failure) through `inline/1` when `inline?`, else
  through `kept/2`: `{:ok, result}` is what
  `phase` returned, or re-raised here when it raised, so the caller's own
  handling applies; `{:stopped, exchange}` the exchange with the stop a
  phase that could not run leaves (a step's timeout killed the task, it
  died, or it ran past the bound), which the caller serves as a stop its
  steps made (`PipelineHook.stop/1`).
  """
  @spec phase(PipelineHook.exchange() | nil, label(), (-> term()), boolean()) ::
          {:ok, term()} | {:stopped, PipelineHook.exchange()}
  def phase(exchange, label, phase, inline? \\ false) do
    result = if inline?, do: inline(phase), else: kept(phase, label)
    settle(result, exchange, label)
  end

  @doc """
  What a phase's task came back with (`run/2`'s result, or the answer,
  `:DOWN` or bound of a `start/1` task) as `phase/4` answers it: `{:ok,
  result}`, re-raised when the phase raised, or `{:stopped, exchange}`.
  """
  @spec settle(result(), PipelineHook.exchange() | nil, label()) ::
          {:ok, term()} | {:stopped, PipelineHook.exchange()}
  def settle(result, exchange, label) do
    case result do
      {:ok, result} ->
        {:ok, result}

      {:raised, kind, reason, stacktrace} ->
        :erlang.raise(kind, reason, stacktrace)

      {:died, pid, reason} ->
        case PipelineHook.stopped_phase(pid, exchange) do
          {:ok, stopped} ->
            {:stopped, stopped}

          :none ->
            Logger.error("#{text(label)} exited: #{inspect(reason, limit: 10)}; answering 500")

            {:stopped,
             PipelineHook.phase_failed(
               exchange,
               "crashed",
               "the process running the steps exited: #{inspect(reason, limit: 5)}"
             )}
        end

      :bound ->
        {:stopped,
         PipelineHook.phase_failed(exchange, "timeout", "the steps did not finish in time")}
    end
  end

  defp caught(fun) do
    {:ok, fun.()}
  catch
    kind, reason -> {:raised, kind, reason, __STACKTRACE__}
  end

  # A task that answered as it was killed at the bound: its late message
  # would otherwise sit in the caller's mailbox, a long-lived connection.
  defp flush(token) do
    receive do
      {:pipeline_task, ^token, _result} -> :ok
    after
      0 -> :ok
    end
  end
end
