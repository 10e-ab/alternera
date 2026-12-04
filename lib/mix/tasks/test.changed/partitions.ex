defmodule Mix.Tasks.Test.Changed.Partitions do
  @moduledoc """
  Runs a large `mix test.changed` selection as parallel BEAMs, one
  database each, the way `mix test.parallel` runs the suite.

  ExUnit runs the `async: false` modules one at a time after the async
  ones, and they dominate a large selection's wall time: a one-line
  change to a module many tests reach selected 384 files, of which the
  serial phase took 226 s and the async phase 67 s. Splitting the serial
  files over four BEAMs divides that phase by about four.

  A selection is split only when it holds at least `@serial_threshold`
  serial files; a smaller one runs in this BEAM, since each partition pays
  a BEAM start and a database check of about five seconds. The serial
  files and the async ones are each dealt round-robin over the partitions
  (in an order fixed by a hash of the path, so neighbouring files, which
  tend to be alike in cost, spread out).

  Each partition is a `mix test.changed.worker` process on its database,
  `alternera_test<MIX_TEST_PARTITION><i>`, which runs its files through the
  `test` alias (so the database is created and migrated, as for any
  `mix test`), records the references as an in-BEAM run does and writes
  them to a file this module reads back. There are never more partitions
  than files: `mix test` given no file runs the whole suite. As in
  `scripts/run_parallel_tests.sh`, every BEAM gets `+S 3` and the
  scheduler busy-wait flags, added to any `ELIXIR_ERL_OPTIONS` already
  set (four BEAMs of three schedulers stay inside Postgres'
  `max_connections` beside a dev server), and reverse-proxy ports of its
  own. Output goes to a file per partition;
  a partition that passes prints its summary, one that fails prints all
  of its output.
  """

  use Boundary, classify_to: AlterneraWeb

  @serial_threshold 20
  @schedulers 3
  @http_port_base 18_080
  @tls_port_base 18_443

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
  Runs `selected` as `n` partitions and returns what each file referenced,
  the indexes of the partitions that failed, and the output directory.
  """
  @spec run([Path.t()], pos_integer(), [String.t()]) ::
          {%{Path.t() => [module()]}, [pos_integer()], Path.t()}
  def run(selected, n, passthrough) do
    dir =
      Path.join(System.tmp_dir!(), "alternera_test_changed_#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)
    groups = split(selected, n)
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

    recorded = results |> Enum.map(& &1.recorded) |> Enum.reduce(%{}, &Map.merge/2)
    failed = for %{status: status, index: i} <- results, status != 0, do: i
    {recorded, failed, dir}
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
          :erlang.binary_to_term(bin)

        {:error, reason} ->
          # The worker writes the file after `mix test` returns; a run that
          # raised (a test file that does not compile) writes none.
          Mix.shell().error(
            "partition #{i}: no references recorded (#{record_file}: " <>
              "#{:file.format_error(reason)}); its files run again next time"
          )

          %{}
      end

    %{index: i, files: length(files), status: status, output: output_file, recorded: recorded}
  end

  defp env(i) do
    base = System.get_env("MIX_TEST_PARTITION", "")

    [
      {"MIX_ENV", "test"},
      {"MIX_TEST_PARTITION", "#{base}#{i}"},
      {"ELIXIR_ERL_OPTIONS", erl_options()},
      {"ALTERNERA_REVERSE_PROXY_HTTP_PORT", to_string(@http_port_base + i * 10)},
      {"ALTERNERA_REVERSE_PROXY_TLS_PORT", to_string(@tls_port_base + i * 10)}
    ]
  end

  # The caller's flags, then this module's, which win where they overlap
  # (the emulator takes the last of a repeated flag).
  defp erl_options do
    own = "+S #{@schedulers} +sbwt none +sbwtdcpu none +sbwtdio none"

    case System.get_env("ELIXIR_ERL_OPTIONS", "") |> String.trim() do
      "" -> own
      inherited -> inherited <> " " <> own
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
    Mix.shell().info(File.read!(output))
  end

  defp summary(output) do
    output
    |> File.stream!()
    |> Enum.filter(&String.match?(&1, ~r/^(Finished|Result|\d+ (tests|doctests))/))
    |> Enum.map_join(" ", &String.trim/1)
  end

  @doc false
  # Serial unless the file says `async: true`, as ExUnit's default is.
  def serial?(path), do: not String.match?(File.read!(path), ~r/async:\s*true/)

  @doc false
  def split(files, n) do
    {serial, async} = Enum.split_with(files, &serial?/1)
    # The async files are dealt from the other end, so the partitions that
    # got one serial file fewer get the extra async ones. A partition left
    # empty is dropped: given no file, `mix test` runs the whole suite.
    deal(serial, n)
    |> Enum.zip_with(Enum.reverse(deal(async, n)), &(&1 ++ &2))
    |> Enum.reject(&(&1 == []))
  end

  defp deal(files, n) do
    files
    |> Enum.sort_by(&:erlang.phash2/1)
    |> Enum.with_index()
    |> Enum.group_by(fn {_file, index} -> rem(index, n) end, fn {file, _index} -> file end)
    |> then(fn groups -> for i <- 0..(n - 1), do: Map.get(groups, i, []) end)
  end
end
