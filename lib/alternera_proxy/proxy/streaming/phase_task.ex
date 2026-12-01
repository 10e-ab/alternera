defmodule AlterneraProxy.Proxy.Streaming.PhaseTask do
  @moduledoc """
  Runs a pipeline phase in a task of its own on a codec's behalf and waits
  for it, so a step that runs past its timeout is stopped with the task
  (`Pipelines.StepWatchdog`) and never with the client's connection, and a
  phase that hangs ends at the bound (`bound_ms/0`) with an answer instead
  of a held socket (`docs/STEP_TIMEOUT_ENFORCEMENT.md`).

  The HTTP/1.1 forwarder runs the request decision and every
  response-side phase through `phase/3` and waits: its connection process
  serves one exchange. The HTTP/2 codec serves every stream of a
  connection, so it waits (`run/2`) only for the rules on a body that went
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

  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.SettingsCache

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
  (`config :alternera_proxy, :pipeline_decision_timeout_ms`). The HTTP/2
  codec's request decision runs under the same bound.
  """
  @spec bound_ms() :: pos_integer()
  def bound_ms do
    Application.get_env(:alternera_proxy, :pipeline_decision_timeout_ms) ||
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
  (`AlterneraProxy.Application`), picked by the caller's pid, so the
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
  def run(fun, label) do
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
  error for an upstream failure) through `run/2`: `{:ok, result}` is what
  `phase` returned, or re-raised here when it raised, so the caller's own
  handling applies; `{:stopped, exchange}` the exchange with the stop a
  phase that could not run leaves (a step's timeout killed the task, it
  died, or it ran past the bound), which the caller serves as a stop its
  steps made (`PipelineHook.stop/1`).
  """
  @spec phase(PipelineHook.exchange() | nil, label(), (-> term())) ::
          {:ok, term()} | {:stopped, PipelineHook.exchange()}
  def phase(exchange, label, phase), do: settle(run(phase, label), exchange, label)

  @doc """
  What a phase's task came back with (`run/2`'s result, or the answer,
  `:DOWN` or bound of a `start/1` task) as `phase/3` answers it: `{:ok,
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
