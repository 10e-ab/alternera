defmodule AlterneraProxy.Proxy.Streaming.PhaseTask do
  @moduledoc """
  Runs a pipeline phase in a task of its own on a codec's behalf and waits
  for it, so a step that runs past its timeout is stopped with the task
  (`Pipelines.StepWatchdog`) and never with the client's connection, and a
  phase that hangs ends at the bound (`bound_ms/0`) with an answer instead
  of a held socket (`docs/STEP_TIMEOUT_ENFORCEMENT.md`).

  Both codecs use it where they run a phase and wait: the HTTP/1.1
  forwarder for the request decision and every response-side phase, the
  HTTP/2 codec for the response-side phases, which run in its loop. (The
  HTTP/2 request decision is a task the loop does not wait for,
  `H2HolderCodec.start_decision/5`.) The task copies a test's own
  settings-cache and engine instances, the mark that lets the watchdog
  kill it (`PipelineHook.decision_pdict_entries/0`) and the caller's log
  metadata, as the HTTP/2 decision task does.
  """

  require Logger

  alias AlterneraProxy.Proxy.Interceptors.PipelineHook
  alias AlterneraProxy.SettingsCache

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

  @doc """
  `fun` in a task under `AlterneraProxy.TaskSupervisor`, waited for here
  with `bound_ms/0` as the limit: `{:ok, result}`; `{:raised, kind,
  reason, stacktrace}` when it raised, threw or exited; `{:died, pid,
  reason}` when the task died before answering (a step's timeout killed
  it); `:bound` when the bound passed, the task killed and the kill
  logged under `label` (what the phase is, for the log line). A task that
  cannot start runs `fun` in the calling process, logged.
  """
  @spec run((-> term()), String.t()) :: result()
  def run(fun, label) do
    pdict = SettingsCache.instance_pdict_entries() ++ PipelineHook.decision_pdict_entries()
    metadata = Logger.metadata()
    parent = self()
    token = make_ref()

    task = fn ->
      Enum.each(pdict, fn {key, value} -> Process.put(key, value) end)
      Logger.metadata(metadata)
      send(parent, {:pipeline_task, token, caught(fun)})
    end

    case Task.Supervisor.start_child(AlterneraProxy.TaskSupervisor, task) do
      {:ok, pid} ->
        monitor = Process.monitor(pid)
        bound = bound_ms()

        receive do
          {:pipeline_task, ^token, result} ->
            Process.demonitor(monitor, [:flush])
            result

          {:DOWN, ^monitor, :process, ^pid, reason} ->
            {:died, pid, reason}
        after
          bound ->
            Process.exit(pid, :kill)
            Process.demonitor(monitor, [:flush])
            flush(token)
            Logger.error("#{label} ran past #{bound}ms and was stopped; answering 502")
            :bound
        end

      {:error, reason} ->
        Logger.error(
          "could not start a task for #{label}: #{inspect(reason)}; running it in the " <>
            "connection's process"
        )

        caught(fun)
    end
  end

  @doc """
  A phase on `exchange` (the response head's steps, a held body's, On
  error for an upstream failure) through `run/2`: `{:ok, result}` is what
  `phase` returned, or re-raised here when it raised, so the caller's own
  handling applies; `{:stopped, exchange}` the exchange with the stop a
  phase that could not run leaves (a step's timeout killed the task, it
  died, or it ran past the bound), which the caller serves as a stop its
  steps made (`PipelineHook.stop/1`).
  """
  @spec phase(PipelineHook.exchange() | nil, String.t(), (-> term())) ::
          {:ok, term()} | {:stopped, PipelineHook.exchange()}
  def phase(exchange, label, phase) do
    case run(phase, label) do
      {:ok, result} ->
        {:ok, result}

      {:raised, kind, reason, stacktrace} ->
        :erlang.raise(kind, reason, stacktrace)

      {:died, pid, reason} ->
        case PipelineHook.stopped_phase(pid, exchange) do
          {:ok, stopped} ->
            {:stopped, stopped}

          :none ->
            Logger.error("#{label} exited: #{inspect(reason, limit: 10)}; answering 502")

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
