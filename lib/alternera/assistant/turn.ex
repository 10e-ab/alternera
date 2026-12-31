defmodule Alternera.Assistant.Turn do
  @moduledoc """
  One turn of the coding agent: a process that owns the agent's Port, reads
  its stream-json lines, and tells its owner (the conversation's server)
  what happened.

  The owner receives, in order:

  * `{:turn_event, turn, event}` for each parsed line worth showing
    (`Alternera.Assistant.Turn.Parser`), except text deltas, which are
    joined and sent as `{:turn_event, turn, {:text, chunk}}` at most every
    `:batch_ms` (150 ms by default, C3). Pending text is always sent before
    the next non-text event, so the order holds.
  * then exactly one of `{:turn_done, turn, info}` (the agent wrote a
    `result` line; `info` has `:exit_status`, `:result` and `:stopped?`) or
    `{:turn_error, turn, reason}`:
    - `{:mcp_failed, server, status}` — our MCP server did not connect;
      the agent is killed at once, since it would run without the proxy's
      tools and its permission tool;
    - `{:permission_mode, mode}` — the agent's init line reports another
      mode than the turn was started in (it ignored `--permission-mode`);
      killed at once;
    - `:unknown_session` — `--resume` named a session the agent no longer
      has;
    - `{:no_result, exit_status, stderr_tail}` — the agent exited without
      a `result` line;
    - `:ceiling` — the agent wrote nothing for `:ceiling_ms` (30 min), or
      the turn ran past `:max_ms` (4 h), and it was stopped. A turn that
      keeps working is not cut off: a long task (a subagent in the
      foreground, a test run) writes lines as it goes;
    - `{:spawn_failed, reason}`.

  `turn` is this process's pid. The process stops after the last message.

  ## Stopping

  `stop/1` sends SIGINT to the agent, which then writes a `result` line
  with `terminal_reason: "aborted_streaming"` and exits 0; the owner gets a
  `:turn_done` with `stopped?: true`. An agent stopped before it got that
  far (still starting) exits 130 with no `result` line; that is a
  `:turn_done` with `stopped?: true` too, on a `result` that counts
  nothing but the time, not a `:no_result` failure. If the agent has not exited 5 s
  later its process tree gets SIGTERM, 5 s after that SIGKILL
  (`Alternera.Observatory.ProcessTree.kill_targets/1`, plus the agent's
  own process group, which still holds a child that outlived the agent).
  The same escalation starts 10 s after a `result` line when the agent has
  not exited by then: the Port reports an exit only once stdout closes, and
  a leftover child of the agent can keep it open. If the owner dies, the
  tree is killed the same way without the SIGINT.

  A `result` line is not always the agent's last word. A subagent started
  in the background (`{:task_started, %{backgrounded?: true}}`) keeps
  working after it, and the agent goes on (another `result` line) once the
  task ends (`{:task_ended, _}`); a resumed session first answers a task's
  notification left from before, with a `result` line of its own, and only
  then takes the user's message (that answer, the CLI's "No response
  requested.", is skipped, `Parser`, and the `result` closing it arms
  nothing). So the 10 s wait is armed only when no task is running, and
  every line the agent writes after it starts the wait again: ending the agent 10 s after its first `result` lost the
  user's message and killed its background work. The owner hears of tasks
  as `{:turn_event, turn, {:task_started, task}}` and
  `{:turn_event, turn, {:task_ended, ending}}`.

  ## stderr

  The spec's wrapper appends the agent's stderr to a per-conversation file
  (`Agent.Claude`). The turn notes the file's size when it starts and reads
  what this turn added (its last 20 lines) when the agent fails, logs it at
  warning, and puts it into the `:no_result` reason.
  """

  use GenServer, restart: :temporary

  require Logger

  alias Alternera.Assistant.Turn.Parser
  alias Alternera.LogSafe
  alias Alternera.Observatory.ProcessTree

  @batch_ms 150
  @ceiling_ms 30 * 60_000
  @max_ms 4 * 60 * 60_000
  @grace_ms 5_000
  # `--permission-mode manual` reports itself as "default" on the init line
  # (spike, 2.1.302).
  @default_modes ["default", "manual"]
  # How long the agent may take to exit after its result line before its
  # process group is ended (a child it started can hold stdout open, and the
  # Port reports the exit only once stdout closes).
  @exit_wait_ms 10_000
  @stderr_tail_lines 20
  @unknown_session "No conversation found with session ID"

  @doc """
  Starts a turn for `owner` from an `Agent.Claude.spec/1` map. Options:
  `:batch_ms`, `:ceiling_ms`, `:grace_ms` (the wait between SIGINT,
  SIGTERM and SIGKILL), `:label` (for log lines, e.g. the conversation id).
  The turn is not linked; the owner monitors it.
  """
  @spec start(pid(), map(), keyword()) :: GenServer.on_start()
  def start(owner, spec, opts \\ []) do
    GenServer.start(__MODULE__, {owner, spec, opts, Alternera.ScopedEnv.caller_chain()})
  end

  @doc "Asks the agent to stop (SIGINT, then SIGTERM, then SIGKILL)."
  @spec stop(pid()) :: :ok
  def stop(turn), do: GenServer.cast(turn, :stop)

  @impl true
  def init({owner, spec, opts, chain}) do
    Process.flag(:trap_exit, true)
    # The starter's `$callers` chain: under the test sandbox it reaches the
    # test's overrides. A no-op outside the test build (see
    # `Alternera.ScopedEnv`).
    Alternera.ScopedEnv.adopt_callers(chain)
    owner_ref = Process.monitor(owner)

    state = %{
      owner: owner,
      owner_ref: owner_ref,
      spec: spec,
      label: Keyword.get(opts, :label, "turn"),
      batch_ms: Keyword.get(opts, :batch_ms, @batch_ms),
      grace_ms: Keyword.get(opts, :grace_ms, @grace_ms),
      exit_wait_ms: Keyword.get(opts, :exit_wait_ms, @exit_wait_ms),
      port: nil,
      os_pid: nil,
      group: nil,
      buffer: "",
      text: [],
      batch_timer: nil,
      result: nil,
      outcome: nil,
      stopping: nil,
      tasks: %{},
      exit_timer: nil,
      notification_answer?: false,
      stderr_offset: file_size(spec.stderr_path),
      started_at: System.monotonic_time(:millisecond),
      last_activity: System.monotonic_time(:millisecond),
      ceiling_ms: Keyword.get(opts, :ceiling_ms, @ceiling_ms),
      max_ms: Keyword.get(opts, :max_ms, @max_ms)
    }

    Process.send_after(self(), :ceiling, Keyword.get(opts, :ceiling_ms, @ceiling_ms))
    {:ok, state, {:continue, :spawn}}
  end

  # A crash report and `:sys.get_status/1` print the state: without what the
  # agent is started with, which has the conversation's key, and its output.
  @impl true
  def format_status(status) do
    LogSafe.status(status, fn
      %{spec: _} = state ->
        %{
          state
          | spec: LogSafe.redacted(),
            buffer: byte_size(state.buffer),
            text: length(state.text)
        }

      state ->
        state
    end)
  end

  @impl true
  def handle_continue(:spawn, state) do
    %{spec: spec} = state

    with :ok <- File.mkdir_p(Path.dirname(spec.stderr_path)),
         :ok <- write_private(spec.files),
         {:ok, port} <- open_port(spec) do
      {:os_pid, os_pid} = Port.info(port, :os_pid)
      Logger.info("Assistant #{state.label}: agent started (os pid #{os_pid})")
      {:noreply, %{state | port: port, os_pid: os_pid, group: agent_group(os_pid)}}
    else
      {:error, reason} ->
        Logger.error("Assistant #{state.label}: could not start the agent: #{inspect(reason)}")
        finish(state, {:error, {:spawn_failed, reason}})
    end
  end

  @impl true
  def handle_cast(:stop, %{stopping: nil, os_pid: os_pid} = state) when is_integer(os_pid) do
    Logger.info("Assistant #{state.label}: stop requested")
    signal([os_pid], "INT")
    Process.send_after(self(), {:escalate, "TERM"}, state.grace_ms)
    {:noreply, %{state | stopping: :requested}}
  end

  def handle_cast(:stop, state), do: {:noreply, state}

  @impl true
  def handle_info({port, {:data, data}}, %{port: port} = state) do
    state = Map.put(state, :last_activity, System.monotonic_time(:millisecond))
    {lines, rest} = split_lines(state.buffer <> data)
    state = Enum.reduce(lines, %{state | buffer: rest}, &handle_line/2)

    case {state.outcome, state.stopping} do
      # The agent would run without our tools, or run tools without asking:
      # end it now.
      {{:error, reason}, nil}
      when elem(reason, 0) in [:mcp_failed, :permission_mode] ->
        kill_tree(state, "TERM")
        Process.send_after(self(), {:escalate, "KILL"}, state.grace_ms)
        {:noreply, %{state | stopping: :killed}}

      _ ->
        {:noreply, state}
    end
  end

  def handle_info({port, {:exit_status, status}}, %{port: port} = state) do
    state =
      if state.buffer != "", do: handle_line(state.buffer, %{state | buffer: ""}), else: state

    state = flush_text(state)
    finish(%{state | port: nil}, outcome(state, status))
  end

  def handle_info(:flush_text, state), do: {:noreply, flush_text(%{state | batch_timer: nil})}

  # Silence, not age: the check comes again for what is left of the
  # silence it allows while the agent writes, up to the hard cap.
  def handle_info(:ceiling, %{port: port} = state) when is_port(port) do
    now = System.monotonic_time(:millisecond)
    ceiling_ms = Map.get(state, :ceiling_ms, @ceiling_ms)
    quiet = now - Map.get(state, :last_activity, state.started_at)
    to_max = Map.get(state, :max_ms, @max_ms) - (now - state.started_at)

    # A background task reports only when it ends: the agent is silent
    # while it works, so silence counts only when none runs.
    left =
      if map_size(tasks_of(state)) > 0,
        do: to_max,
        else: min(ceiling_ms - quiet, to_max)

    if left > 0 do
      Process.send_after(self(), :ceiling, left)
      {:noreply, state}
    else
      ceiling(state)
    end
  end

  def handle_info(:ceiling, state), do: {:noreply, state}

  def handle_info({:escalate, sig}, %{port: port} = state) when is_port(port) do
    Logger.warning("Assistant #{state.label}: the agent is still running; sending SIG#{sig}")
    kill_tree(state, sig)
    if sig == "TERM", do: Process.send_after(self(), {:escalate, "KILL"}, state.grace_ms)
    {:noreply, state}
  end

  def handle_info({:escalate, _sig}, state), do: {:noreply, state}

  # The agent wrote nothing for `exit_wait_ms` after a `result` line, with
  # no task running, and has not exited: a leftover child keeps stdout open.
  def handle_info({:exit_wait, ref}, %{exit_timer: ref, port: port} = state)
      when is_port(port) do
    Logger.warning(
      "Assistant #{state.label}: the agent has not exited after its result; ending it"
    )

    kill_tree(state, "TERM")
    Process.send_after(self(), {:escalate, "KILL"}, state.grace_ms)
    {:noreply, Map.put(state, :exit_timer, nil)}
  end

  def handle_info({:exit_wait, _ref}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, reason}, %{owner_ref: ref} = state) do
    Logger.info(
      "Assistant #{state.label}: owner went away (#{inspect(reason)}); killing the agent"
    )

    if state.port, do: kill_tree(state, "KILL")
    {:stop, :normal, state}
  end

  def handle_info({:EXIT, _port, _reason}, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, state) do
    Enum.each(state.spec.files, fn {path, _content} -> remove_private(path, state.label) end)
    :ok
  end

  defp ceiling(state) do
    Logger.warning(
      "Assistant #{state.label}: the agent wrote nothing for #{div(Map.get(state, :ceiling_ms, @ceiling_ms), 60_000)} min, " <>
        "or ran past the turn's limit; stopping it"
    )

    # An answer that has arrived stays the turn's answer: the agent is
    # stopped, not failed.
    outcome = state.outcome || if(Map.get(state, :result), do: nil, else: {:error, :ceiling})
    handle_cast(:stop, %{state | outcome: outcome})
  end

  # A leftover MCP config file would hold a live key: a failure to remove
  # one is logged (a file already gone is not a failure).
  defp remove_private(path, label) do
    case File.rm(path) do
      :ok ->
        :ok

      {:error, :enoent} ->
        :ok

      {:error, reason} ->
        Logger.error(
          "Assistant #{label}: could not remove the turn file #{path}: #{inspect(reason)}"
        )
    end
  end

  # The turn's files (the prompt line, the MCP config with the conversation
  # key). Their folder is made 0700 first, so no other local user can open
  # a file in it at any moment; each file is created fresh (a stale one is
  # removed, so no old owner or mode carries over) and set to 0600 before
  # its content is written.
  defp write_private(files) do
    Enum.reduce_while(files, :ok, fn {path, content}, :ok ->
      dir = Path.dirname(path)

      with :ok <- File.mkdir_p(dir),
           :ok <- File.chmod(dir, 0o700),
           :ok <- remove_stale(path),
           :ok <- File.write(path, "", [:exclusive]),
           :ok <- File.chmod(path, 0o600),
           :ok <- File.write(path, content) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {path, reason}}}
      end
    end)
  end

  defp remove_stale(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, _reason} = error -> error
    end
  end

  # A working folder that is not there makes the port program
  # (`erl_child_setup`) exit when it cannot `cd`, which takes the whole VM
  # down: the turn fails instead, before the port is opened. The folder can
  # go between the owner's `mkdir_p` and here (this process opens the port
  # on its own, after `init/1`).
  defp open_port(%{cwd: cwd} = spec) when is_binary(cwd) do
    if File.dir?(cwd),
      do: open_port_in(spec),
      else: {:error, {:no_working_dir, cwd}}
  end

  defp open_port(spec), do: open_port_in(spec)

  defp open_port_in(spec) do
    port =
      Port.open({:spawn_executable, spec.executable}, [
        :binary,
        :exit_status,
        :use_stdio,
        args: spec.args,
        cd: spec.cwd,
        env: spec.env
      ])

    {:ok, port}
  rescue
    error -> {:error, Exception.message(error)}
  end

  defp handle_line("", state), do: state

  defp handle_line(line, state) do
    line
    |> handle_parsed(state)
    |> still_working()
  end

  # Any line after a `result` means the agent is still at work: the exit
  # wait starts again (see the moduledoc).
  defp still_working(state) when not is_map_key(state, :exit_timer), do: state
  defp still_working(%{exit_timer: nil} = state), do: state
  defp still_working(state), do: arm_exit_wait(state)

  # After a `result` line: wait for the agent to exit, unless a task still
  # runs, in which case its end (or the next `result`) arms the wait.
  defp arm_exit_wait(%{result: nil} = state), do: state

  defp arm_exit_wait(state) do
    if Map.get(state, :exit_timer), do: Process.cancel_timer(Map.get(state, :exit_timer))

    if map_size(tasks_of(state)) == 0 do
      ref = make_ref()
      Process.send_after(self(), {:exit_wait, ref}, state.exit_wait_ms)
      Map.put(state, :exit_timer, ref)
    else
      Map.put(state, :exit_timer, nil)
    end
  end

  defp handle_parsed(line, state), do: on_parsed(Parser.parse_line(line), line, state)

  defp on_parsed({:text_delta, text}, _line, state) do
    timer = state.batch_timer || Process.send_after(self(), :flush_text, state.batch_ms)
    %{state | text: [state.text | text], batch_timer: timer}
  end

  defp on_parsed({:skip, :not_json}, line, state) do
    Logger.warning(
      "Assistant #{state.label}: non-JSON line from the agent: #{String.slice(line, 0, 200)}"
    )

    state
  end

  # The CLI answered a task's notification by itself: the `result` line
  # that closes that answer is not the end of the user's turn, which
  # comes next (a model call can be silent for longer than the wait).
  defp on_parsed({:skip, :synthetic}, _line, state) do
    Map.put(state, :notification_answer?, true)
  end

  defp on_parsed({:skip, _reason}, _line, state) do
    state
  end

  defp on_parsed({:mcp_failed, server, status} = event, _line, state) do
    Logger.error("Assistant #{state.label}: MCP server #{server} is #{status} in the agent")
    %{state | outcome: {:error, event}}
  end

  defp on_parsed({:init, %{permission_mode: mode}} = event, _line, state) do
    if expected_mode?(mode, state.spec) do
      send(state.owner, {:turn_event, self(), event})
      state
    else
      # The CLI ignored --permission-mode (a renamed value, a new version,
      # a mode this login cannot use): it would run tools under other
      # rules than the conversation shows. Stop before it acts.
      Logger.error(
        "Assistant #{state.label}: the agent runs in permission mode #{inspect(mode)}, not #{inspect(requested_mode(state.spec))}; stopping it"
      )

      send(state.owner, {:turn_event, self(), event})
      %{state | outcome: {:error, {:permission_mode, mode}}}
    end
  end

  # Not the end of the user's turn: the CLI answered a task's
  # notification by itself (with or without its "No response
  # requested."), which takes no model call (`num_turns` 0), or it still
  # has turns queued. The user's message comes next, and its model call
  # can be silent for longer than the exit wait.
  defp on_parsed(
         {:result, %{queued_turns: queued, num_turns: turns} = result} = event,
         _line,
         state
       )
       when (is_map_key(state, :notification_answer?) and
               :erlang.map_get(:notification_answer?, state)) or queued > 0 or turns == 0 do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})

    Logger.info(
      "Assistant #{state.label}: a result with more to come (#{turns || "?"} agent " <>
        "turns, #{queued} queued); the turn goes on"
    )

    # Kept as the turn's result until a later one replaces it: an agent
    # that exits after it (a session it no longer has, a Stop before the
    # first model call) is judged on it. Only the exit wait is not armed.
    Map.merge(state, %{notification_answer?: false, result: result})
  end

  defp on_parsed({:result, result} = event, _line, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})

    if map_size(tasks_of(state)) > 0 do
      Logger.info(
        "Assistant #{state.label}: result with #{map_size(tasks_of(state))} task(s) still running; waiting for them"
      )
    end

    arm_exit_wait(%{state | result: result})
  end

  # Only a task in the background outlives a `result` line: one in the
  # foreground blocks its tool call, and its end comes as that call's
  # result (no task_notification may follow), so it is not tracked.
  defp on_parsed({:task_started, %{backgrounded?: false}} = event, _line, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})
    state
  end

  defp on_parsed({:task_started, task} = event, _line, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})
    tasks = Map.put(tasks_of(state), task.task_id, task)
    if Map.get(state, :exit_timer), do: Process.cancel_timer(Map.get(state, :exit_timer))
    Map.merge(state, %{tasks: tasks, exit_timer: nil})
  end

  defp on_parsed({:task_ended, ending} = event, _line, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})
    arm_exit_wait(Map.put(state, :tasks, Map.delete(tasks_of(state), ending.task_id)))
  end

  defp on_parsed(event, _line, state) do
    state = flush_text(state)
    send(state.owner, {:turn_event, self(), event})
    state
  end

  # A turn that started under older code (a code reload mid-turn, in
  # development) has no task fields yet.
  defp tasks_of(state), do: Map.get(state, :tasks, %{})

  defp flush_text(%{text: []} = state), do: state

  defp flush_text(state) do
    if state.batch_timer, do: Process.cancel_timer(state.batch_timer)
    send(state.owner, {:turn_event, self(), {:text, IO.iodata_to_binary(state.text)}})
    %{state | text: [], batch_timer: nil}
  end

  defp outcome(%{outcome: {:error, _} = error}, _status), do: error

  defp outcome(%{result: %{errors: errors} = result} = state, status) do
    if Enum.any?(errors, &String.contains?(to_string(&1), @unknown_session)) do
      {:error, :unknown_session}
    else
      {:done, %{exit_status: status, result: result, stopped?: state.stopping != nil}}
    end
  end

  defp outcome(state, status) do
    tail = stderr_tail(state)

    cond do
      String.contains?(tail, @unknown_session) ->
        {:error, :unknown_session}

      # Stopped before the agent wrote its `result` line (a SIGINT while it
      # starts up exits 130 with none): the user's Stop, not a failure.
      state.stopping != nil ->
        {:done, %{exit_status: status, result: stopped_result(state), stopped?: true}}

      true ->
        {:error, {:no_result, status, tail}}
    end
  end

  # The `result` a turn stopped before the agent wrote one stands on:
  # nothing counted but the time it ran.
  defp stopped_result(state) do
    %{
      subtype: nil,
      is_error: false,
      terminal_reason: "aborted_streaming",
      errors: [],
      text: nil,
      session_id: nil,
      num_turns: 0,
      duration_ms: System.monotonic_time(:millisecond) - state.started_at,
      total_cost_usd: nil,
      permission_denials: [],
      queued_turns: 0
    }
  end

  defp finish(state, outcome) do
    duration = System.monotonic_time(:millisecond) - state.started_at

    case outcome do
      {:done, info} ->
        Logger.info(
          "Assistant #{state.label}: turn finished in #{duration} ms, exit #{info.exit_status}, " <>
            "#{info.result.num_turns || 0} agent turns#{if info.stopped?, do: ", stopped", else: ""}"
        )

        send(state.owner, {:turn_done, self(), info})

      {:error, reason} ->
        tail = stderr_tail(state)
        if tail != "", do: Logger.warning("Assistant #{state.label}: agent stderr:\n#{tail}")

        Logger.error(
          "Assistant #{state.label}: turn failed after #{duration} ms: #{inspect(reason)}"
        )

        send(state.owner, {:turn_error, self(), reason})
    end

    {:stop, :normal, state}
  end

  # The agent's subtree, and its process group when it has one of its own:
  # a child that outlived the agent (it holds stdout open) is in that group
  # but no longer below the agent.
  defp kill_tree(%{os_pid: os_pid, group: group}, sig) when is_integer(os_pid) do
    group = group || agent_group(os_pid)
    signal(ProcessTree.kill_targets(os_pid) ++ List.wrap(group && -group), sig)
  end

  defp kill_tree(_state, _sig), do: :ok

  # Through the shell's builtin `kill`, as `Observatory.TestWorker` does:
  # a slim image has no `kill` program, and System.cmd("kill", …) raises
  # there. Negative targets are process groups.
  defp signal(targets, sig) do
    args = Enum.map_join(targets, " ", &Integer.to_string/1)

    case System.cmd("/bin/sh", ["-c", "kill -#{sig} #{args}"], stderr_to_stdout: true) do
      {_out, 0} -> :ok
      # The process may have exited between the check and the signal.
      {out, status} -> Logger.debug("kill -#{sig} #{args} exited #{status}: #{String.trim(out)}")
    end

    :ok
  rescue
    error ->
      Logger.error(
        "Assistant: could not send SIG#{sig} to #{inspect(targets)}: #{Exception.message(error)}"
      )

      :ok
  end

  # The agent's process group: only one the agent leads (its id is the
  # agent's pid), and never the BEAM's own. A port's program moves into a
  # group of its own just after erl_child_setup forks it; read before that,
  # its group is still erl_child_setup's, and `kill -KILL -<that group>`
  # kills the port helper and with it the VM ("erl_child_setup closed").
  # Read too early, the group is nil here and `kill_tree/2` asks again.
  defp agent_group(os_pid) do
    own = ProcessTree.pgid_of(:os.getpid() |> List.to_integer())

    case ProcessTree.pgid_of(os_pid) do
      ^own -> nil
      ^os_pid -> os_pid
      _not_its_own -> nil
    end
  end

  defp split_lines(data) do
    {complete, [rest]} = data |> String.split("\n") |> Enum.split(-1)
    {complete, rest}
  end

  defp expected_mode?(reported, spec) do
    case requested_mode(spec) do
      "manual" -> reported in @default_modes
      mode -> reported == mode
    end
  end

  defp requested_mode(spec), do: Map.get(spec, :permission_mode, "manual")

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %{size: size}} -> size
      {:error, _} -> 0
    end
  end

  defp stderr_tail(%{spec: %{stderr_path: path}, stderr_offset: offset}) do
    with {:ok, file} <- File.open(path, [:read, :binary]),
         {:ok, _} <- :file.position(file, offset) do
      data =
        case IO.binread(file, :eof) do
          data when is_binary(data) -> data
          _ -> ""
        end

      File.close(file)

      data
      |> String.split("\n", trim: true)
      |> Enum.take(-@stderr_tail_lines)
      |> Enum.join("\n")
    else
      # No stderr file: the agent wrote nothing there.
      {:error, :enoent} ->
        ""

      {:error, reason} ->
        Logger.warning(
          "Assistant: could not read the agent's stderr file #{path}: #{inspect(reason)}"
        )

        ""
    end
  end
end
