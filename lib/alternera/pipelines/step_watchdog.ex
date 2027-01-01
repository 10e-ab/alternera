defmodule Alternera.Pipelines.StepWatchdog do
  @moduledoc """
  Stops a pipeline step that runs past its time left by killing the
  process that runs it (`docs/design/STEP_TIMEOUT_ENFORCEMENT.md`).

  Most plugins run their phase inline in the process that runs the
  decision (`Pipelines.Runner.invoke/4`), and a function call cannot be
  interrupted without ending its process. So the runner arms this
  watchdog before such a call (`arm/3`) and disarms it after
  (`disarm/1`), and a step still running when its time is up is stopped
  by a kill of the decision process. Arming is an ETS row and a BIF timer
  (`:erlang.send_after/3`) aimed at this one process per node; disarming
  cancels the timer and deletes the row. Nothing reaches the watchdog
  unless a timer fires, so a step that keeps its time costs the arming
  alone (measured under 0.3 µs).

  When a timer fires the watchdog takes the row (`:ets.take/2`): an empty
  take means the step finished and disarmed first, and nothing happens.
  A row means the step is still running: the watchdog writes a verdict
  for the owner under the killed process's pid (`verdict/1`, the step and
  its time left, read once by whoever monitors the process), logs the
  kill and kills the process. The take is atomic, so a step that finished
  a moment before its timer fired is never killed after the fact: either
  it disarmed first, or it was still running. A step that finishes between
  the take and the kill learns of it at its disarm (`kill_pending?/0`).

  The runner arms only in a process that may be killed: one that called
  `enable/0`, which the processes that run a decision in a task of their
  own do (the HTTP/2 and HTTP/1.1 codecs' decision tasks, a pipeline test
  run, a background preview). A decision that runs in a codec's loop, a
  connection process or a LiveView is never armed, since a kill there
  would take the client's connection or the page. An HTTP/1.1 connection
  runs only phases whose every step promises to return in time
  (`Pipelines.PhasePlace`).

  A plugin that stops itself at its time left and keeps its policy
  (`stoppable: true`: Script, whose sandbox the step's own process kills;
  Call and For each, whose callee's steps run armed themselves; Request,
  which runs in a task the runner kills) is not armed either: the kill
  would replace a cleaner stop.

  The table is this process's own: a restart loses the rows of the steps
  armed at the time, and those steps run on to the decision's outer bound
  (`config :alternera, :pipeline_decision_timeout_ms`), which stays
  the net. Every `@sweep_ms` the watchdog sweeps the table: verdicts
  nobody read (an owner that went away first) after `@verdict_ttl_ms`, and
  the rows of processes that are gone. A process killed at the decision
  bound disarms nothing: its row would else stay until its timer fires, or
  for good when the kill came between the timer's cancel and the delete.
  """

  use GenServer

  require Logger

  @table :alternera_pipelines_step_watchdog
  @enabled_key {__MODULE__, :enabled}
  @warned_key {__MODULE__, :warned}
  @kill_pending_key {__MODULE__, :kill_pending}
  @sweep_ms 10_000
  @verdict_ttl_ms 60_000

  @typedoc "What `arm/3` hands back and `disarm/1` takes."
  @opaque armed :: {reference(), reference()}

  @typedoc """
  The step a kill stopped, as the owner of the killed process reads it
  (`verdict/1`): the step's id and plugin, its pipeline, the phase, the
  time it had and the exchange it ran for.
  """
  @type verdict :: %{
          step_id: String.t() | nil,
          plugin: String.t() | nil,
          pipeline_id: String.t() | nil,
          pipeline_name: String.t() | nil,
          phase: atom(),
          time_left_ms: pos_integer(),
          exchange_id: String.t() | nil
        }

  @doc "The table's name."
  @spec table() :: atom()
  def table, do: @table

  # One per node, under its module name: `arm/3` aims every timer at it.
  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Marks this process as one the watchdog may kill: a decision task, a
  test run's task, a background preview. `arm/3` arms nothing in a
  process that has not called it.
  """
  @spec enable() :: :ok
  def enable do
    Process.put(@enabled_key, true)
    :ok
  end

  @doc """
  `enable/0` as process-dictionary entries, for a process that copies
  them into the task it starts (`PipelineHook.decision_pdict_entries/0`).
  """
  @spec pdict_entries() :: [{term(), true}]
  def pdict_entries, do: [{@enabled_key, true}]

  @doc "Whether `enable/0` was called in this process."
  @spec enabled?() :: boolean()
  def enabled?, do: Process.get(@enabled_key) == true

  @doc """
  Arms the watchdog for `step` in `phase`, with the step's context
  (`:time_left_ms` and its identity), or returns nil when this process
  may not be killed (`enable/0`) or the step stops itself
  (`stoppable?`). The caller disarms what it got, in an `after`.
  """
  @spec arm(map(), atom(), map()) :: armed() | nil
  def arm(step, phase, context) do
    time_left_ms = Map.get(context, :time_left_ms)

    if enabled?() and Map.get(step, :stoppable?) != true and is_integer(time_left_ms) and
         time_left_ms > 0 do
      ref = make_ref()

      verdict = %{
        step_id: Map.get(step, :id),
        plugin: Map.get(step, :plugin),
        pipeline_id: Map.get(context, :pipeline_id),
        pipeline_name: Map.get(context, :pipeline_name),
        phase: phase,
        time_left_ms: time_left_ms,
        exchange_id: Map.get(context, :exchange_id) || Logger.metadata()[:exch_id]
      }

      case insert({ref, self(), verdict}) do
        :ok -> {ref, :erlang.send_after(time_left_ms, __MODULE__, {:overdue, ref})}
        :error -> nil
      end
    end
  end

  @doc "Disarms what `arm/3` armed; nil is a no-op."
  @spec disarm(armed() | nil) :: :ok
  def disarm(nil), do: :ok

  def disarm({ref, timer}) do
    :erlang.cancel_timer(timer, async: true, info: false)
    _ = delete(ref)
    :ok
  end

  @doc """
  Whether a step of this process finished after the watchdog had taken
  its row (`disarm/1` found none), so that a kill of this process is on
  its way though the step it was for is done. A process that ends with
  its phase dies of it at most as it finishes; one that goes on to run
  other phases (`Proxy.Streaming.PhaseTask.kept/2`) asks, and ends
  instead, or the kill would land in a phase it was not meant for. Also
  true, harmlessly, after a restart of the watchdog lost the row.
  """
  @spec kill_pending?() :: boolean()
  def kill_pending?, do: Process.get(@kill_pending_key) == true

  @doc """
  The step a kill of `pid` stopped, read once and gone, or nil when the
  watchdog did not kill it (it exited for another reason, or the kill is
  not written yet: the verdict is written before the kill, so a monitor's
  `:DOWN` always finds it).
  """
  @spec verdict(pid()) :: verdict() | nil
  def verdict(pid) do
    case :ets.take(@table, {:verdict, pid}) do
      [{_key, verdict, _written_at}] -> verdict
      [] -> nil
    end
  rescue
    ArgumentError -> nil
  end

  # A missing table means the watchdog is down (restarting): logged once
  # per process, not once per step, so a restart loop cannot flood the log
  # from every connection.
  defp insert(row) do
    :ets.insert(@table, row)
    :ok
  rescue
    ArgumentError ->
      unless Process.get(@warned_key) do
        Process.put(@warned_key, true)

        Logger.warning(
          "Pipelines.StepWatchdog is not running: step timeouts are not enforced in this process"
        )
      end

      :error
  end

  # An empty take means the watchdog took the row first: its kill of this
  # process is on its way, and the process says so to whoever would use it
  # again (`kill_pending?/0`). A missing table (the watchdog is down) has
  # no kill coming.
  defp delete(ref) do
    case :ets.take(@table, ref) do
      [] -> Process.put(@kill_pending_key, true)
      [_row] -> :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @impl true
  def init(_opts) do
    _ = :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info({:overdue, ref}, state) do
    case :ets.take(@table, ref) do
      # A row whose process is gone already (killed at the decision bound,
      # or by anything else, before it could disarm) has nothing to stop,
      # and gets no verdict, which would be a false one.
      [{^ref, pid, verdict}] -> if Process.alive?(pid), do: stop(pid, verdict)
      [] -> :ok
    end

    {:noreply, state}
  end

  def handle_info(:sweep, state) do
    cutoff = System.monotonic_time(:millisecond) - @verdict_ttl_ms

    _ =
      :ets.select_delete(@table, [
        {{{:verdict, :_}, :_, :"$1"}, [{:<, :"$1", cutoff}], [true]}
      ])

    drop_rows_of_the_gone()
    schedule_sweep()
    {:noreply, state}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # A timer that fires for a row dropped here finds nothing, as for a step
  # that disarmed.
  defp drop_rows_of_the_gone do
    armed =
      :ets.select(@table, [{{:"$1", :"$2", :_}, [{:is_reference, :"$1"}], [{{:"$1", :"$2"}}]}])

    # `Process.alive?/1` raises for another node's process.
    for {ref, pid} <- armed,
        node(pid) == node(),
        not Process.alive?(pid),
        do: :ets.delete(@table, ref)

    :ok
  end

  # The verdict first, so the owner's `:DOWN` finds it; the kill before
  # the log line, so a slow logger never delays a kill or the timers
  # queued behind it in this one process.
  defp stop(pid, verdict) do
    :ets.insert(@table, {{:verdict, pid}, verdict, System.monotonic_time(:millisecond)})
    Process.exit(pid, :kill)

    Logger.error(
      "Pipeline step #{inspect(verdict.step_id)} (#{verdict.plugin}) of pipeline " <>
        "#{inspect(verdict.pipeline_name || verdict.pipeline_id)} ran past its " <>
        "#{verdict.time_left_ms} ms in #{verdict.phase} and was stopped" <>
        if(verdict.exchange_id, do: " (exchange #{verdict.exchange_id})", else: "")
    )
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @sweep_ms)
end
