defmodule AlterneraProxy.Observatory.ProcessTree do
  @moduledoc """
  Finding — and safely naming — the operating-system processes behind a
  running Observatory test, so an abort or a timeout can actually stop them.

  ## Why this exists

  Runner scripts are spawned through `setsid --wait` where that binary
  exists, which forks: the process the Erlang port knows about is setsid's
  PARENT, and the runner itself is the child, in a NEW session and process
  group of its own. Signalling the port's own pid therefore kills the waiter
  and leaves the runner — and all the traffic it generates — running.

  So the tree is read from the operating system: the port process's
  children, and each child's process group.

  ## Two backends

  On Linux everything comes from `/proc`, which costs no fork. Where there
  is no `/proc` (macOS, the BSDs) the same facts come from `ps` and
  `pgrep`, which exist on every such host. The results are identical in
  shape, so callers never know which one answered.

  ## The guard that matters

  `own_pgid` — the BEAM's own group unless the caller says otherwise — is
  never signalled: killing that group kills the application itself. ERTS
  starts a port's process in a group of its own, so in practice a runner's
  subtree is signallable as a group even without `setsid`; the guard exists
  because nothing may depend on that. A child found in the protected group
  is instead named explicitly, together with every descendant found by
  walking the tree, so the abort still reaches the whole subtree.
  """

  @max_depth 32

  @doc """
  Signal targets for the process behind `os_pid`, in `kill` argument form:
  negative numbers are process groups, positive ones single processes.

  A child in a session of its own is returned as its (negated) group. A
  child sharing `own_pgid` is returned as itself plus every descendant, so
  the group is never signalled. Returns `[os_pid]` alone when the process
  has no children; `own_pgid` is never included in any form.
  """
  @spec kill_targets(pos_integer(), pos_integer() | nil) :: [integer()]
  def kill_targets(os_pid, own_pgid \\ nil) do
    own_pgid = own_pgid || pgid_of(self_os_pid())

    targets =
      os_pid
      |> children_of()
      |> Enum.flat_map(fn child ->
        case pgid_of(child) do
          nil -> []
          ^own_pgid -> [child | descendants_of(child)]
          pgid -> [-pgid]
        end
      end)
      |> Enum.uniq()

    # The waiter itself, so it does not linger once its child is gone.
    targets ++ [os_pid]
  end

  @doc "Pids of `os_pid`'s direct children, or `[]` when it has none."
  @spec children_of(pos_integer()) :: [pos_integer()]
  def children_of(os_pid) do
    if proc?() do
      case File.read("/proc/#{os_pid}/task/#{os_pid}/children") do
        {:ok, content} -> parse_pids(content)
        # A kernel built without CONFIG_PROC_CHILDREN has no such file; ask
        # pgrep instead, which also answers [] for a pid that is gone.
        {:error, _reason} -> pgrep_children(os_pid)
      end
    else
      pgrep_children(os_pid)
    end
  end

  @doc "Every process below `os_pid`, breadth first, to a bounded depth."
  @spec descendants_of(pos_integer()) :: [pos_integer()]
  def descendants_of(os_pid), do: descendants_of(os_pid, @max_depth)

  defp descendants_of(_os_pid, 0), do: []

  defp descendants_of(os_pid, depth) do
    children = children_of(os_pid)
    children ++ Enum.flat_map(children, &descendants_of(&1, depth - 1))
  end

  @doc """
  Is `pid` a process that is still doing something?

  ⚠️ A ZOMBIE is not. A process that has exited but not been reaped — its
  parent may itself have just been killed — still shows up in `/proc` and
  in `ps`, so a "does it exist" check reports a killed runner as alive and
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

  @doc """
  Single-letter process state (`"R"`, `"S"`, `"Z"`, …), or nil when the pid
  is gone.
  """
  @spec state_of(pos_integer()) :: String.t() | nil
  def state_of(pid) do
    if proc?() do
      with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
           [_comm, rest] <- split_after_comm(stat),
           [state | _] <- String.split(rest, " ", trim: true) do
        state
      else
        _other -> nil
      end
    else
      case ps_field(pid, "stat=") do
        <<state::binary-size(1), _::binary>> -> state
        _other -> nil
      end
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
    if proc?() do
      with {:ok, stat} <- File.read("/proc/#{pid}/stat"),
           [_comm, rest] <- split_after_comm(stat),
           [_state, _ppid, pgrp | _] <- String.split(rest, " ", trim: true),
           {pgid, _} <- Integer.parse(pgrp) do
        pgid
      else
        _other -> nil
      end
    else
      case ps_field(pid, "pgid=") do
        nil -> nil
        value -> parse_pid(value)
      end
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

  # -- backends ---------------------------------------------------------------

  # `/proc/self` rather than `/proc`: a mount point can exist and be empty
  # (a container with procfs unmounted), and then the ps backend is right.
  defp proc?, do: File.dir?("/proc/self")

  defp self_os_pid, do: :os.getpid() |> List.to_integer()

  defp pgrep_children(os_pid) do
    case safe_cmd("pgrep", ["-P", Integer.to_string(os_pid)]) do
      {out, 0} -> parse_pids(out)
      # pgrep exits 1 for "no match", which is the honest answer for a pid
      # with no children or one that is gone.
      _other -> []
    end
  end

  # One field of `ps -o <field>= -p <pid>`, trimmed, or nil when ps does not
  # know the pid (it exits 1, and on macOS also refuses pids past its range).
  defp ps_field(pid, field) do
    case safe_cmd("ps", ["-o", field, "-p", Integer.to_string(pid)]) do
      {out, 0} ->
        case String.trim(out) do
          "" -> nil
          value -> value
        end

      _other ->
        nil
    end
  end

  # `System.cmd/3` raises when the executable is missing; on a host that has
  # neither /proc nor procps there is nothing to read, and "gone" is the only
  # safe answer for a process we cannot see.
  defp safe_cmd(executable, args) do
    System.cmd(executable, args, stderr_to_stdout: true)
  rescue
    ErlangError -> {"", 127}
  end

  defp parse_pids(content) do
    content
    |> String.split()
    |> Enum.flat_map(fn token ->
      case parse_pid(token) do
        nil -> []
        pid -> [pid]
      end
    end)
  end

  defp parse_pid(token) do
    case Integer.parse(token) do
      {n, _rest} when n > 0 -> n
      _other -> nil
    end
  end
end
