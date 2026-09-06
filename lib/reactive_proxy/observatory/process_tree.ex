defmodule ReactiveProxy.Observatory.ProcessTree do
  @moduledoc """
  Finding — and safely naming — the operating-system processes behind a
  running Observatory test, so an abort or a timeout can actually stop them.

  ## Why this exists

  Runner scripts are spawned through `setsid --wait`, which forks: the process
  the Erlang port knows about is setsid's PARENT, and the runner itself is the
  child, in a NEW session and process group of its own. Signalling the port's
  own pid therefore kills the waiter and leaves the runner — and all the
  traffic it generates — running.

  So the tree is read from `/proc`: the port process's children, and each
  child's process group.

  ## The guard that matters

  `own_pgid` is excluded from every result. A child that never called
  `setsid()` shares the BEAM's process group, and signalling that group would
  kill the application itself. Nothing here may return the caller's own group.
  """

  @doc """
  Signal targets for the process behind `os_pid`, in `kill` argument form:
  negative numbers are process groups, positive ones single processes.

  Returns `[]` when the process is gone. `own_pgid` is never included.
  """
  @spec kill_targets(pos_integer(), pos_integer() | nil) :: [integer()]
  def kill_targets(os_pid, own_pgid \\ nil) do
    own_pgid = own_pgid || pgid_of(:os.getpid() |> List.to_integer())

    group_targets =
      os_pid
      |> children_of()
      |> Enum.map(&pgid_of/1)
      |> Enum.reject(&(is_nil(&1) or &1 == own_pgid))
      |> Enum.uniq()
      |> Enum.map(&(-&1))

    # The waiter itself, so it does not linger once its child is gone.
    group_targets ++ [os_pid]
  end

  @doc "Pids of `os_pid`'s direct children, or `[]` when it has none."
  @spec children_of(pos_integer()) :: [pos_integer()]
  def children_of(os_pid) do
    case File.read("/proc/#{os_pid}/task/#{os_pid}/children") do
      {:ok, content} ->
        content
        |> String.split()
        |> Enum.flat_map(fn pid ->
          case Integer.parse(pid) do
            {n, _rest} -> [n]
            :error -> []
          end
        end)

      {:error, _reason} ->
        []
    end
  end

  @doc """
  Is `pid` a process that is still doing something?

  ⚠️ A ZOMBIE is not. `/proc/<pid>/stat` still exists for a process that has
  exited but not been reaped — its parent may itself have just been killed —
  so a "does /proc say it exists" check reports a killed runner as alive and
  makes anything waiting on it flap.
  """
  @spec alive?(pos_integer()) :: boolean()
  def alive?(pid) do
    case state_of(pid) do
      nil -> false
      "Z" -> false
      _running -> true
    end
  end

  @doc "Single-letter process state from /proc, or nil when the pid is gone."
  @spec state_of(pos_integer()) :: String.t() | nil
  def state_of(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_comm, rest] <- split_after_comm(stat),
         [state | _] <- String.split(rest, " ", trim: true) do
      state
    else
      _other -> nil
    end
  end

  @doc """
  Process-group id of `pid`, or `nil` when it is gone.

  ⚠️ `/proc/<pid>/stat` cannot be split on whitespace: the second field is the
  executable name in parentheses and may itself contain spaces or brackets
  (`(mix run foo)`). Everything up to the LAST `)` is skipped, after which the
  fields are `state ppid pgrp …`.
  """
  @spec pgid_of(pos_integer()) :: pos_integer() | nil
  def pgid_of(pid) do
    with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
         [_comm, rest] <- split_after_comm(stat),
         [_state, _ppid, pgrp | _] <- String.split(rest, " ", trim: true),
         {pgid, _} <- Integer.parse(pgrp) do
      pgid
    else
      _other -> nil
    end
  end

  @doc false
  # Public for the parser test: the comm field is the only tricky part.
  def split_after_comm(stat) do
    case :binary.matches(stat, ")") do
      [] ->
        :no_comm

      matches ->
        {at, _len} = List.last(matches)
        [binary_part(stat, 0, at), binary_part(stat, at + 1, byte_size(stat) - at - 1)]
    end
  end
end
