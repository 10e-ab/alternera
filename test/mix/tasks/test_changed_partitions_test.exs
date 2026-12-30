defmodule Mix.Tasks.Test.Changed.PartitionsTest do
  use ExUnit.Case, async: true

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
end
