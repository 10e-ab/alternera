defmodule AlterneraProxy.Assistant.Turn do
  @moduledoc """
  One turn of the coding agent: a process that owns the agent's Port, reads
  its stream-json lines, and tells its owner (the conversation's server)
  what happened.

  The owner receives, in order:

  * `{:turn_event, turn, event}` for each parsed line worth showing
    (`AlterneraProxy.Assistant.Turn.Parser`), except text deltas, which are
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
    - `:ceiling` — the turn ran past `:ceiling_ms` (30 min) and was stopped;
    - `{:spawn_failed, reason}`.

  `turn` is this process's pid. The process stops after the last message.

  ## Stopping

  `stop/1` sends SIGINT to the agent, which then writes a `result` line
  with `terminal_reason: "aborted_streaming"` and exits 0; the owner gets a
  `:turn_done` with `stopped?: true`. If the agent has not exited 5 s
  later its process tree gets SIGTERM, 5 s after that SIGKILL
  (`AlterneraProxy.Observatory.ProcessTree.kill_targets/1`, plus the agent's
  own process group, which still holds a child that outlived the agent).
  The same escalation starts 10 s after a `result` line when the agent has
  not exited by then: the Port reports an exit only once stdout closes, and
  a leftover child of the agent can keep it open. If the owner dies, the
  tree is killed the same way without the SIGINT.

  ## stderr

  The spec's wrapper appends the agent's stderr to a per-conversation file
  (`Agent.Claude`). The turn notes the file's size when it starts and reads
  what this turn added (its last 20 lines) when the agent fails, logs it at
  warning, and puts it into the `:no_result` reason.
  """

  use GenServer, restart: :temporary

  require Logger

  alias AlterneraProxy.Assistant.Turn.Parser
  alias AlterneraProxy.Observatory.ProcessTree

  @batch_ms 150
  @ceiling_ms 30 * 60_000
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
    GenServer.start(__MODULE__, {owner, spec, opts})
  end

  @doc "Asks the agent to stop (SIGINT, then SIGTERM, then SIGKILL)."
  @spec stop(pid()) :: :ok
  def stop(turn), do: GenServer.cast(turn, :stop)

  @impl true
  def init({owner, spec, opts}) do
    Process.flag(:trap_exit, true)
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
      stderr_offset: file_size(spec.stderr_path),
      started_at: System.monotonic_time(:millisecond)
    }

    Process.send_after(self(), :ceiling, Keyword.get(opts, :ceiling_ms, @ceiling_ms))
    {:ok, state, {:continue, :spawn}}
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

  def handle_info(:ceiling, %{port: port} = state) when is_port(port) do
    Logger.warning("Assistant #{state.label}: the agent did not finish in time; stopping it")
    handle_cast(:stop, %{state | outcome: state.outcome || {:error, :ceiling}})
  end

  def handle_info(:ceiling, state), do: {:noreply, state}

  def handle_info({:escalate, sig}, %{port: port} = state) when is_port(port) do
    Logger.warning("Assistant #{state.label}: the agent is still running; sending SIG#{sig}")
    kill_tree(state, sig)
    if sig == "TERM", do: Process.send_after(self(), {:escalate, "KILL"}, state.grace_ms)
    {:noreply, state}
  end

  def handle_info({:escalate, _sig}, state), do: {:noreply, state}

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
    case Parser.parse_line(line) do
      {:text_delta, text} ->
        timer = state.batch_timer || Process.send_after(self(), :flush_text, state.batch_ms)
        %{state | text: [state.text | text], batch_timer: timer}

      {:skip, :not_json} ->
        Logger.warning(
          "Assistant #{state.label}: non-JSON line from the agent: #{String.slice(line, 0, 200)}"
        )

        state

      {:skip, _reason} ->
        state

      {:mcp_failed, server, status} = event ->
        Logger.error("Assistant #{state.label}: MCP server #{server} is #{status} in the agent")
        %{state | outcome: {:error, event}}

      {:init, %{permission_mode: mode}} = event ->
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

      {:result, result} = event ->
        state = flush_text(state)
        send(state.owner, {:turn_event, self(), event})
        Process.send_after(self(), {:escalate, "TERM"}, state.exit_wait_ms)
        %{state | result: result}

      event ->
        state = flush_text(state)
        send(state.owner, {:turn_event, self(), event})
        state
    end
  end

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

    if String.contains?(tail, @unknown_session),
      do: {:error, :unknown_session},
      else: {:error, {:no_result, status, tail}}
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
