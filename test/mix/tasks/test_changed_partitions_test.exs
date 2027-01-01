defmodule Mix.Tasks.Test.Changed.PartitionsTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureIO

  alias Mix.Tasks.Test.Changed.Partitions

  @moduletag :tmp_dir

  defp write_tests(dir, kind, count) do
    for i <- 1..count//1 do
      path = Path.join(dir, "#{kind}_#{i}_test.exs")
      async = if kind == :async, do: "true", else: "false"
      File.write!(path, "defmodule T#{i} do\n  use ExUnit.Case, async: #{async}\nend\n")
      path
    end
  end

  test "a file is serial unless it says async: true", %{tmp_dir: dir} do
    [serial] = write_tests(dir, :serial, 1)
    [async] = write_tests(dir, :async, 1)
    default = Path.join(dir, "default_test.exs")
    File.write!(default, "defmodule D do\n  use ExUnit.Case\nend\n")

    assert Partitions.serial?(serial)
    assert Partitions.serial?(default)
    refute Partitions.serial?(async)
  end

  test "only the use line's options count, on one line or continued", %{tmp_dir: dir} do
    mentioned = Path.join(dir, "mentioned_test.exs")

    File.write!(mentioned, """
    defmodule M do
      @moduledoc "Split out of a module that is `async: true`."
      # async: true would race the global guard here.
      use ExUnit.Case, async: false
    end
    """)

    continued = Path.join(dir, "continued_test.exs")

    File.write!(continued, """
    defmodule C do
      use Alternera.DataCase,
        parameterize: [%{a: 1}],
        async: true
    end
    """)

    assert Partitions.serial?(mentioned)
    refute Partitions.serial?(continued)
  end

  test "partitions get ports of their own, in a slot per database base" do
    {http_1, tls_1} = Partitions.ports("", 1)
    {http_2, tls_2} = Partitions.ports("", 2)
    assert http_2 == http_1 + 1 and tls_2 == tls_1 + 1
    assert http_1 != tls_1

    # Two bases that hash to different slots never share a port.
    ports = fn base -> for i <- 1..4, {http, tls} = Partitions.ports(base, i), do: [http, tls] end

    assert MapSet.disjoint?(
             MapSet.new(List.flatten(ports.("_a"))),
             MapSet.new(List.flatten(ports.("_b")))
           )
  end

  test "each partition gets an even share of the serial files and of all files",
       %{tmp_dir: dir} do
    serial = write_tests(dir, :serial, 23)
    async = write_tests(dir, :async, 10)

    groups = Partitions.split(serial ++ async, 4)

    assert length(groups) == 4
    assert groups |> List.flatten() |> Enum.sort() == Enum.sort(serial ++ async)

    serial_counts = Enum.map(groups, fn g -> Enum.count(g, &(&1 in serial)) end)
    assert Enum.max(serial_counts) - Enum.min(serial_counts) <= 1
  end

  test "files are dealt by time, so two slow serial files land apart", %{tmp_dir: dir} do
    [slow1, slow2 | rest] = write_tests(dir, :serial, 10)
    times = Map.new(rest, &{&1, 1_000}) |> Map.merge(%{slow1 => 20_000, slow2 => 20_000})

    groups = Partitions.split([slow1, slow2 | rest], 2, times)

    assert Enum.find_index(groups, &(slow1 in &1)) != Enum.find_index(groups, &(slow2 in &1))
    assert Enum.map(groups, &length/1) == [5, 5]
  end

  test "an async file costs a sixth of its time; an unknown file the median", %{tmp_dir: dir} do
    [serial] = write_tests(dir, :serial, 1)
    asyncs = write_tests(dir, :async, 6)

    # 6 x 6000 ms async = 6000 ms of partition time, as much as the serial file.
    groups = Partitions.split([serial | asyncs], 2, Map.new([serial | asyncs], &{&1, 6_000}))
    assert Enum.sort(Enum.map(groups, &length/1)) == [1, 6]

    # No time for `unknown`: it costs the median of the other serial files.
    [a, b, c, unknown] = write_tests(Path.join(dir, "u") |> tap(&File.mkdir_p!/1), :serial, 4)
    groups = Partitions.split([a, b, c, unknown], 2, %{a => 4_000, b => 1_000, c => 1_000})
    # unknown costs 1000 ms, so b, c and it together still fit beside a.
    assert Enum.sort(Enum.map(groups, &Enum.sort/1)) ==
             Enum.sort([[a], Enum.sort([b, c, unknown])])
  end

  test "a selection splits only from 20 serial files, and never with --parallel 1",
       %{tmp_dir: dir} do
    few = write_tests(dir, :serial, 19) ++ write_tests(dir, :async, 50)
    assert Partitions.count(few, 4) == 1

    many = few ++ [Path.join(dir, "serial_20_test.exs") |> tap(&File.write!(&1, "x"))]
    assert Partitions.count(many, 4) == 4
    assert Partitions.count(many, 1) == 1
  end

  test "never more partitions than files, and no empty one", %{tmp_dir: dir} do
    serial = write_tests(dir, :serial, 20)
    assert Partitions.count(serial, 30) == 20

    few = Enum.take(serial, 5)
    groups = Partitions.split(few, 30)
    assert length(groups) == 5
    refute [] in groups
  end

  # Lines of options that each may be the last made the pattern try every
  # way to divide them, and Elixir 1.20.5 raises where it gives up.
  @tag :tmp_dir
  test "a serial file with many `use` lines inside it is read to its end", %{tmp_dir: dir} do
    path = Path.join(dir, "nested_test.exs")

    nested =
      String.duplicate(~s(    use Some.Plugin,\n      id: "a",\n      name: "b"\n), 2_000)

    File.write!(path, "defmodule T do\n  use ExUnit.Case, async: false\n" <> nested <> "end\n")

    assert Partitions.serial?(path)
  end

  describe "run/5" do
    # Runs one file as one partition whose `mix` is a shell script: it writes
    # a record, prints `output` and exits with `status`.
    defp run_stub(dir, output, opts \\ []) do
      record = Path.join(dir, "record.bin")

      File.write!(
        record,
        :erlang.term_to_binary({%{"a_test.exs" => [Enum]}, %{"a_test.exs" => 5}})
      )

      printed = Path.join(dir, "printed.txt")
      File.write!(printed, output)
      mix = Path.join(dir, "mix")

      File.write!(mix, """
      #!/bin/sh
      #{if Keyword.get(opts, :record, true), do: ~s(cp "#{record}" "$3")}
      echo "partition $MIX_TEST_PARTITION, database name ${DB_NAME:-unset}"
      cat "#{printed}"
      exit #{Keyword.get(opts, :status, 0)}
      """)

      File.chmod!(mix, 0o755)
      files = write_tests(dir, :serial, 1)

      {{recorded, failed, out_dir}, shown} =
        with_io(fn ->
          {errors, result} = run_capturing_stderr(files, Keyword.get(opts, :args, []), mix)
          IO.write(errors)
          result
        end)

      on_exit(fn -> File.rm_rf!(out_dir) end)
      %{recorded: recorded, failed: failed, shown: shown, dir: out_dir}
    end

    defp run_capturing_stderr(files, args, mix) do
      {result, errors} =
        with_io(:stderr, fn -> Partitions.run(files, 1, args, %{}, mix: mix, base: "_stub") end)

      {errors, result}
    end

    test "a partition with a result line passes and is recorded", %{tmp_dir: dir} do
      run = run_stub(dir, "...\nFinished in 0.1 seconds\n\nResult: 3 passed\n")

      assert run.failed == []
      assert run.recorded == {%{"a_test.exs" => [Enum]}, %{"a_test.exs" => 5}}
      assert run.shown =~ "partition 1 (1 files): Finished in 0.1 seconds Result: 3 passed"
    end

    test "a partition's database is named after the claimed base", %{tmp_dir: dir} do
      run = run_stub(dir, "Result: 1 passed\n")

      assert File.read!(Path.join(run.dir, "partition_1.txt")) =~
               "partition _stub1, database name unset"
    end

    test "one that exits with 0 in the middle of its tests fails and is not recorded",
         %{tmp_dir: dir} do
      run = run_stub(dir, String.duplicate("x", 10_000) <> "\nthe last test\n.....")

      assert run.failed == [1]
      assert run.recorded == {%{}, %{}}
      assert run.shown =~ "partition 1 (1 files) stopped before finishing"
      assert run.shown =~ "the last test\n....."
      # The end of the output, not all of it.
      refute run.shown =~ String.duplicate("x", 5_000)
    end

    test "a line that looks like a result does not hide an early stop", %{tmp_dir: dir} do
      run = run_stub(dir, "..\nResult: printed by a test\n...", record: false)

      assert run.failed == [1]
      assert run.recorded == {%{}, %{}}
      assert run.shown =~ "stopped before finishing"
    end

    test "the result line of an Elixir before 1.20 counts", %{tmp_dir: dir} do
      for line <- [
            "120 tests, 0 failures",
            "1 test, 0 failures",
            "1 doctest, 2 properties, 5 tests, 0 failures, 3 excluded",
            "0 failures"
          ] do
        run = run_stub(dir, "..\nFinished in 0.1 seconds\n#{line}\n")
        assert run.failed == []
        assert run.shown =~ "partition 1 (1 files): Finished in 0.1 seconds #{line}"
      end
    end

    test "one that stops before printing anything fails", %{tmp_dir: dir} do
      run = run_stub(dir, "", record: false)
      assert run.failed == [1]
      assert run.shown =~ "stopped before finishing"
    end

    test "one that had no test to run passes", %{tmp_dir: dir} do
      excluded =
        "All tests have been excluded.\n\nFinished in 0.0 seconds\n\nResult: 0 tests, 4 excluded\n"

      assert run_stub(dir, excluded).failed == []

      run = run_stub(dir, "There are no tests to run\n", args: ["--failed"])
      assert run.failed == []
      assert run.shown =~ "partition 1 (1 files): There are no tests to run"
    end

    test "with a formatter of the caller's, the record says it finished", %{tmp_dir: dir} do
      args = ["--formatter", "My.Formatter"]
      assert run_stub(dir, "ok\n", args: args).failed == []
      assert run_stub(dir, "ok\n", args: args, record: false).failed == [1]
    end

    test "one that exits with a failure prints all its output and is recorded", %{tmp_dir: dir} do
      run = run_stub(dir, "the first line\nResult: 2/3 passed\n", status: 2)

      assert run.failed == [1]
      assert run.recorded == {%{"a_test.exs" => [Enum]}, %{"a_test.exs" => 5}}
      assert run.shown =~ "exited with 2"
      assert run.shown =~ "the first line"
    end

    # A number counted up in one VM is not enough: another worktree's run is
    # another VM, which counts from the same start.
    test "the output directory has a random name", %{tmp_dir: dir} do
      run = run_stub(dir, "Result: 1 passed\n")
      assert Path.basename(run.dir) =~ ~r/\Aalternera_test_changed_[0-9a-f]{16}\z/
    end
  end
end
