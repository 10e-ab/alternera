defmodule Mix.Tasks.Test.Changed.Partitions do
  @moduledoc """
  Runs a large `mix test.changed` selection as parallel BEAMs, one
  database each; `mix test.changed --all` (`mix test.parallel`) runs the
  whole suite this way.

  ExUnit runs the `async: false` modules one at a time after the async
  ones, and they dominate a large selection's wall time: a one-line
  change to a module many tests reach selected 384 files, of which the
  serial phase took 226 s and the async phase 67 s. Splitting the serial
  files over four BEAMs divides that phase by about four.

  A selection is split only when it holds at least `@serial_threshold`
  serial files; a smaller one runs in this BEAM, since each partition pays
  a BEAM start and a database check of about five seconds.

  Files are dealt longest first, each to the partition with the least
  time so far (`Mix.Tasks.Test.Changed.Timings` has how long each file
  took when last run). A serial file costs its time; an async file runs
  beside up to five others (`max_cases` is twice the schedulers), so it
  costs a sixth of its time. A file with no time yet costs the median of
  the known files of its kind, or a second when there are none. Dealing
  by count instead put two of the slowest serial modules in one partition,
  which then ran twice as long as the others.

  Each partition is a `mix test.changed.worker` process on its database,
  `alternera_test<MIX_TEST_PARTITION><i>`, which runs its files through the
  `test` alias (so the database is created and migrated, as for any
  `mix test`), records the references as an in-BEAM run does and writes
  them to a file this module reads back. There are never more partitions
  than files: `mix test` given no file runs the whole suite. Every BEAM
  gets `+S 4` (`+S 3` on a machine with fewer than 16 cores; `SCHEDULERS`
  sets it) and the scheduler busy-wait flags, added to any
  `ELIXIR_ERL_OPTIONS` already set, and reverse-proxy ports of its own (a slot per
  `MIX_TEST_PARTITION` base, so two runs on different bases do not clash).
  Four BEAMs of four schedulers kept the 18-core development machine
  about 13 cores busy where three kept it 12, and ran the suite in 114 s
  where three took 129 s; five BEAMs of three took 145 s. Each BEAM's
  database pools follow its schedulers (`config/test.exs`), so four of
  four hold 4 x (Repo 12, Traffic 12, Search 2, Oban 4) = 120 connections,
  well inside Postgres' `max_connections` beside a dev server. Output goes to a file per partition;
  a partition that passes prints its summary, one that fails prints all
  of its output.
  """

  use Boundary, classify_to: AlterneraWeb

  alias Mix.Tasks.Test.Changed.Timings

  @serial_threshold 20
  # An async file shares its partition's BEAM with up to five others.
  @async_share 6
  # Per BEAM: four where four partitions of four fit the cores, else three.
  @schedulers 4
  @schedulers_small 3
  # Reverse-proxy ports: a slot per `MIX_TEST_PARTITION` base, so runs on
  # different bases (two worktrees) do not bind the same ports, and one port
  # per partition inside it.
  @http_port_base 20_000
  @tls_port_base 24_000
  @port_slots 300
  # `use SomeCase, async: true`, the options on one line or continued on
  # the next while a line ends in a comma.
  @async_use ~r/^[ \t]*use[ \t]+[\w.]++(?:[^\n]*,[ \t]*\n)*[^\n]*?\basync:\s*true/m
  @ports_per_slot 10

  @doc """
  How many partitions to run `selected` as: 1, or `parallel` (at most one
  per file) when the selection is large.
  """
  @spec count([Path.t()], pos_integer()) :: pos_integer()
  def count(_selected, 1), do: 1

  def count(selected, parallel) do
    if Enum.count(selected, &serial?/1) >= @serial_threshold,
      do: min(parallel, length(selected)),
      else: 1
  end

  @doc """
  Runs `selected` as `n` partitions, balanced by `times`, and returns what
  each file referenced and how long it took, the indexes of the partitions
  that failed, and the output directory.
  """
  @spec run([Path.t()], pos_integer(), [String.t()], Timings.t()) ::
          {{%{Path.t() => [module()]}, Timings.t()}, [pos_integer()], Path.t()}
  def run(selected, n, passthrough, times) do
    dir =
      Path.join(System.tmp_dir!(), "alternera_test_changed_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    groups = split(selected, n, times)
    n = length(groups)

    Mix.shell().info(
      "Running #{length(selected)} test file(s) as #{n} partitions " <>
        "(#{Enum.map_join(groups, " + ", &length/1)}); output in #{dir}"
    )

    started = System.monotonic_time(:second)

    results =
      groups
      |> Enum.with_index(1)
      |> Task.async_stream(&run_partition(&1, dir, passthrough),
        timeout: :infinity,
        max_concurrency: n,
        ordered: true
      )
      |> Enum.map(fn {:ok, result} -> result end)

    Enum.each(results, &report/1)
    Mix.shell().info("wall clock: #{System.monotonic_time(:second) - started}s")

    recorded = results |> Enum.map(&elem(&1.recorded, 0)) |> Enum.reduce(%{}, &Map.merge/2)
    times = results |> Enum.map(&elem(&1.recorded, 1)) |> Enum.reduce(%{}, &Map.merge/2)
    failed = for %{status: status, index: i} <- results, status != 0, do: i
    {{recorded, times}, failed, dir}
  end

  defp run_partition({files, i}, dir, passthrough) do
    files_file = Path.join(dir, "files_#{i}.txt")
    record_file = Path.join(dir, "refs_#{i}.bin")
    output_file = Path.join(dir, "partition_#{i}.txt")
    File.write!(files_file, Enum.join(files, "\n"))

    {_, status} =
      System.cmd(mix!(), ["test.changed.worker", files_file, record_file | passthrough],
        env: env(i),
        stderr_to_stdout: true,
        into: File.stream!(output_file)
      )

    recorded =
      case File.read(record_file) do
        {:ok, bin} ->
          {%{}, %{}} = recorded = :erlang.binary_to_term(bin)
          recorded

        {:error, reason} ->
          # The worker writes the file after `mix test` returns; a run that
          # raised (a test file that does not compile) writes none.
          Mix.shell().error(
            "partition #{i}: no references recorded (#{record_file}: " <>
              "#{:file.format_error(reason)}); its files run again next time"
          )

          {%{}, %{}}
      end

    %{index: i, files: length(files), status: status, output: output_file, recorded: recorded}
  end

  defp env(i) do
    base = System.get_env("MIX_TEST_PARTITION", "")
    {http_port, tls_port} = ports(base, i)

    [
      {"MIX_ENV", "test"},
      {"MIX_TEST_PARTITION", "#{base}#{i}"},
      {"ELIXIR_ERL_OPTIONS", erl_options()},
      {"ALTERNERA_REVERSE_PROXY_HTTP_PORT", to_string(http_port)},
      {"ALTERNERA_REVERSE_PROXY_TLS_PORT", to_string(tls_port)}
    ]
  end

  @doc false
  # Partition `i`'s reverse-proxy ports for a run on database base `base`.
  # Two bases share a slot one time in `@port_slots`.
  def ports(base, i) when i >= 1 and i < @ports_per_slot do
    offset = :erlang.phash2(base, @port_slots) * @ports_per_slot + i
    {@http_port_base + offset, @tls_port_base + offset}
  end

  # The caller's flags, then this module's, which win where they overlap
  # (the emulator takes the last of a repeated flag).
  defp erl_options do
    own = "+S #{schedulers()} +sbwt none +sbwtdcpu none +sbwtdio none"

    case System.get_env("ELIXIR_ERL_OPTIONS", "") |> String.trim() do
      "" -> own
      inherited -> inherited <> " " <> own
    end
  end

  defp schedulers do
    case Integer.parse(System.get_env("SCHEDULERS", "")) do
      {n, ""} when n > 0 ->
        n

      _ ->
        if 4 * @schedulers <= :erlang.system_info(:logical_processors_available),
          do: @schedulers,
          else: @schedulers_small
    end
  end

  defp mix! do
    System.find_executable("mix") || Mix.raise("cannot find the mix executable on the PATH")
  end

  defp report(%{index: i, files: files, status: 0, output: output}) do
    Mix.shell().info("partition #{i} (#{files} files): #{summary(output)}")
  end

  defp report(%{index: i, files: files, status: status, output: output}) do
    Mix.shell().info("\n==> partition #{i} (#{files} files) exited with #{status}:\n")
    # As bytes: a test's output need not be valid UTF-8, and `Mix.shell().info/1`
    # raised on it, which hid the failures it was there to show.
    IO.binwrite(File.read!(output))
  end

  defp summary(output) do
    output
    |> File.stream!()
    |> Enum.filter(&String.match?(&1, ~r/^(Finished|Result|\d+ (tests|doctests))/))
    |> Enum.map_join(" ", &String.trim/1)
  end

  @doc false
  # Serial unless its `use …Case` options say `async: true`, as ExUnit's
  # default is. Only the options count (on the `use` line, or the lines
  # after it while each ends in a comma): a doc or comment that mentions `async: true` does not
  # make a serial file async.
  def serial?(path), do: not String.match?(File.read!(path), @async_use)

  @doc false
  # The files in at most `n` non-empty groups of about equal time.
  def split(files, n, times \\ %{}) do
    {serial, async} = Enum.split_with(files, &serial?/1)
    serial_default = median_or(Enum.flat_map(serial, &List.wrap(times[&1])), 1_000)
    async_default = median_or(Enum.flat_map(async, &List.wrap(times[&1])), 1_000)

    costs =
      Enum.map(serial, &{&1, Map.get(times, &1, serial_default)}) ++
        Enum.map(async, &{&1, Map.get(times, &1, async_default) / @async_share})

    empty = Map.new(1..n, &{&1, {0, []}})

    costs
    # Longest first; the path breaks ties, so a split is reproducible.
    |> Enum.sort_by(fn {file, cost} -> {-cost, file} end)
    |> Enum.reduce(empty, fn {file, cost}, groups ->
      {i, {load, files}} = Enum.min_by(groups, fn {i, {load, _files}} -> {load, i} end)
      Map.put(groups, i, {load + cost, [file | files]})
    end)
    |> Enum.sort()
    |> Enum.map(fn {_i, {_load, files}} -> Enum.reverse(files) end)
    # Given no file, `mix test` runs the whole suite.
    |> Enum.reject(&(&1 == []))
  end

  defp median_or([], default), do: default

  defp median_or(values, _default) do
    sorted = Enum.sort(values)
    Enum.at(sorted, div(length(sorted), 2))
  end
end
