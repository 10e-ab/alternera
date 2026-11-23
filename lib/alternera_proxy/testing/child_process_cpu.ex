defmodule AlterneraProxy.Testing.ChildProcessCpu do
  @moduledoc """
  The CPU time the node's descendant processes of the operating system have
  spent: a WebAssembly port runtime, a plugin host's JVM or command, and
  whatever else the node started. Step work there runs outside the BEAM's
  schedulers, so neither the node's reductions nor its scheduler time see
  it; a load run reads this at its baseline and its end
  (`Testing.LoadTestProbe.outside_cpu/0`) and charges the difference per
  request.

  Only processes alive at both readings count whole: one that exited in
  between takes its CPU time with it (an undercount), and one started in
  between counts from nothing. The scan reads `/proc` on Linux and runs
  `ps` elsewhere; nil where neither answers.
  """

  require Logger

  @doc "`%{cpu_ms, processes}` summed over the node's descendants, or nil."
  @spec read() :: %{cpu_ms: float(), processes: non_neg_integer()} | nil
  def read do
    beam = String.to_integer(System.pid())

    case processes() do
      {:ok, table} ->
        descendants = descendants(table, beam)

        %{
          cpu_ms:
            descendants |> Enum.map(&elem(Map.fetch!(table, &1), 1)) |> Enum.sum() |> round_ms(),
          processes: length(descendants)
        }

      {:error, reason} ->
        Logger.warning("Child process CPU could not be read: #{inspect(reason)}")
        nil
    end
  end

  defp round_ms(ms), do: Float.round(ms * 1.0, 1)

  # pid => {ppid, cpu_ms}
  defp processes do
    if File.dir?("/proc/self/task"), do: proc_table(), else: ps_table()
  end

  defp descendants(table, root) do
    children =
      Enum.reduce(table, %{}, fn {pid, {ppid, _cpu}}, acc ->
        Map.update(acc, ppid, [pid], &[pid | &1])
      end)

    walk(Map.get(children, root, []), children, [])
  end

  defp walk([], _children, acc), do: acc

  defp walk([pid | rest], children, acc),
    do: walk(Map.get(children, pid, []) ++ rest, children, [pid | acc])

  # Linux: /proc/<pid>/stat of every process.
  defp proc_table do
    ticks = clock_ticks()

    table =
      for entry <- File.ls!("/proc"),
          Regex.match?(~r/^\d+$/, entry),
          {:ok, stat} <- [File.read("/proc/#{entry}/stat")],
          {ppid, ticks_used} <- [parse_stat(stat)],
          into: %{} do
        {String.to_integer(entry), {ppid, ticks_used * 1000 / ticks}}
      end

    {:ok, table}
  rescue
    error -> {:error, error}
  end

  @doc false
  # Fields 4 (ppid), 14 (utime) and 15 (stime) of a `/proc/<pid>/stat` line,
  # as `{ppid, utime + stime}` in clock ticks. The command name in field 2
  # may hold spaces and parentheses, so the fields are read after its last
  # ") ".
  @spec parse_stat(String.t()) :: {integer(), integer()} | nil
  def parse_stat(stat) do
    case :binary.matches(stat, ") ") do
      [] ->
        nil

      matches ->
        {at, _len} = List.last(matches)
        # After the name: state(3) ppid(4) … utime(14) stime(15).
        fields = stat |> binary_part(at + 2, byte_size(stat) - at - 2) |> String.split(" ")
        ppid = String.to_integer(Enum.at(fields, 1))
        {ppid, String.to_integer(Enum.at(fields, 11)) + String.to_integer(Enum.at(fields, 12))}
    end
  end

  defp clock_ticks do
    case :persistent_term.get({__MODULE__, :ticks}, nil) do
      nil ->
        ticks =
          case System.cmd("getconf", ["CLK_TCK"], stderr_to_stdout: true) do
            {out, 0} -> out |> String.trim() |> String.to_integer()
            _other -> 100
          end

        :persistent_term.put({__MODULE__, :ticks}, ticks)
        ticks

      ticks ->
        ticks
    end
  end

  # Elsewhere (macOS): `ps`, whose `time` is `[[dd-]hh:]mm:ss.cc`.
  defp ps_table do
    case System.cmd("ps", ["-A", "-o", "pid=,ppid=,time="], stderr_to_stdout: true) do
      {out, 0} ->
        table =
          for line <- String.split(out, "\n", trim: true),
              [pid, ppid, time] <- [String.split(line)],
              into: %{} do
            {String.to_integer(pid), {String.to_integer(ppid), ps_time_ms(time)}}
          end

        {:ok, table}

      {out, status} ->
        {:error, {:ps, status, out}}
    end
  rescue
    error -> {:error, error}
  end

  defp ps_time_ms(time) do
    {days, clock} =
      case String.split(time, "-", parts: 2) do
        [days, clock] -> {String.to_integer(days), clock}
        [clock] -> {0, clock}
      end

    seconds =
      clock
      |> String.split(":")
      |> Enum.reduce(0.0, fn part, acc -> acc * 60 + parse_number(part) end)

    (days * 86_400 + seconds) * 1000
  end

  defp parse_number(part) do
    case Float.parse(part) do
      {n, _rest} -> n
      :error -> 0.0
    end
  end
end
