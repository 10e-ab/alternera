defmodule Alternera.Proxy.RecordingSpoolTest do
  use ExUnit.Case, async: true

  import Alternera.SpoolHelpers
  import Bitwise

  alias Alternera.Proxy.RecordingSpool

  @a "0197c000-0000-7000-8000-00000000000a"
  @b "0197c000-0000-7000-8000-00000000000b"

  defp append(spool, tenant, entries, opts \\ []),
    do: RecordingSpool.append(tenant, length(entries), entries, [spool: spool] ++ opts)

  defp files(dir), do: dir |> Path.join("*/*") |> Path.wildcard() |> Enum.map(&Path.extname/1)

  test "frames are kept in order until the segment is done" do
    dir = spool_dir()
    spool = start_spool(dir: dir)
    assert RecordingSpool.empty?(spool)
    assert RecordingSpool.oldest(spool) == :empty

    assert :ok = append(spool, @a, [:one, :two])
    assert :ok = append(spool, @b, [:three])
    assert %{rows: 3, bytes: bytes, tenants: %{@a => a, @b => b}} = RecordingSpool.status(spool)
    assert bytes == a + b + RecordingSpool.Segment.header_bytes()

    {ref, frames} = read_oldest(spool)
    assert Enum.map(frames, & &1.entries) == [[:one, :two], [:three]]
    assert ref.this_run?
    assert File.stat!(ref.path).size == bytes
    assert (File.stat!(ref.path).mode &&& 0o777) == 0o600

    # Handed out, it is closed: what comes now is in the next one.
    assert :ok = append(spool, @a, [:four])
    assert :ok = RecordingSpool.done(spool, ref.id)
    {ref, [%{entries: [:four]}]} = read_oldest(spool)
    assert :ok = RecordingSpool.done(spool, ref.id)
    assert RecordingSpool.empty?(spool)
    assert %{rows: 0, bytes: 0} = RecordingSpool.status(spool)
    refute ".spool" in files(dir)
  end

  test "writers at the same time lose nothing, over several segments" do
    spool = start_spool(segment_bytes: 2_000)

    1..200
    |> Task.async_stream(&append(spool, @a, [{&1, :crypto.strong_rand_bytes(100)}]))
    |> Enum.each(fn {:ok, answer} -> assert answer == :ok end)

    assert drain(spool, []) == Enum.to_list(1..200)
    assert %{rows: 0, bytes: 0} = RecordingSpool.status(spool)
  end

  defp drain(spool, acc) do
    case RecordingSpool.oldest(spool) do
      :empty ->
        Enum.sort(acc)

      {:ok, _ref} ->
        {ref, frames} = read_oldest(spool)
        :ok = RecordingSpool.done(spool, ref.id)
        drain(spool, for(%{entries: [{n, _}]} <- frames, do: n) ++ acc)
    end
  end

  test "a new writer finds what an earlier one left, torn end and all" do
    dir = spool_dir()
    spool = start_spool(dir: dir)
    :ok = append(spool, @a, [:one])
    :ok = append(spool, @b, [:two])
    # Killed: nothing is closed.
    pid = Process.whereis(spool)
    ref = Process.monitor(pid)
    ExUnit.Callbacks.stop_supervised!(spool)
    assert_receive {:DOWN, ^ref, _, _, _}
    [path] = dir |> Path.join("*/*.spool") |> Path.wildcard()
    File.write!(path, "half a fra", [:append])

    spool = start_spool(dir: dir)
    assert %{rows: 2, tenants: %{@a => _, @b => _}} = RecordingSpool.status(spool)
    {ref, frames} = read_oldest(spool)
    refute ref.this_run?
    assert [%{entries: [:one]}, %{entries: [:two]}, {:torn, 10}] = frames
    :ok = RecordingSpool.done(spool, ref.id)
    assert %{rows: 0, bytes: 0} = RecordingSpool.status(spool)
  end

  test "the limit stops everyone, and above half of it each tenant has its share" do
    limit = :atomics.new(1, [])
    :atomics.put(limit, 1, 10_000)
    spool = start_spool(max_bytes: fn -> :atomics.get(limit, 1) end)
    block = fn -> [:crypto.strong_rand_bytes(3_000)] end

    :ok = append(spool, @a, block.())
    assert RecordingSpool.room?(spool, @a)
    :ok = append(spool, @a, block.())
    # Alone it may have all of it.
    assert RecordingSpool.room?(spool, @a)
    :ok = append(spool, @b, [:small])
    # With two tenants the share is 5,000.
    refute RecordingSpool.room?(spool, @a)
    assert append(spool, @a, [:more]) == {:error, :full}
    assert RecordingSpool.room?(spool, @b)
    assert RecordingSpool.status(spool).blocked == nil

    :ok = append(spool, @b, [:crypto.strong_rand_bytes(4_500)])
    assert RecordingSpool.status(spool).blocked == :limit
    assert append(spool, @b, [:more]) == {:error, :full}
    assert :ok = append(spool, @b, [:the_last], force: true)

    :atomics.put(limit, 1, 100_000)
    assert RecordingSpool.room?(spool, @a)
  end

  test "no room on a disk that is nearly full" do
    spool = start_spool(free_bytes: fn -> {:ok, 99} end, min_free_bytes: fn -> 100 end)
    assert RecordingSpool.status(spool).blocked == :disk_low
    assert append(spool, @a, [:one]) == {:error, :full}
  end

  test "a directory that cannot be written is an error, and the spool then has no room" do
    dir = spool_dir()
    File.mkdir_p!(Path.dirname(dir))
    File.write!(dir, "a file where the directory should be")

    spool = start_spool(dir: dir)
    assert {:error, _reason} = append(spool, @a, [:one])
    assert RecordingSpool.status(spool).blocked == :write_failed
    refute RecordingSpool.room?(spool, @a)
  end

  test "off, it takes nothing new but what must follow" do
    spool = start_spool(enabled?: fn -> false end)
    refute RecordingSpool.enabled?(spool)
    assert append(spool, @a, [:one]) == {:error, :disabled}
    assert append(spool, @a, [:one], force: true) == :ok
    assert append(spool, nil, [:two], force: true) == :ok
    {_ref, [_, %{tenant: tenant}]} = read_oldest(spool)
    assert tenant == RecordingSpool.no_tenant()
  end

  test "without a key nothing is written" do
    spool = start_spool(keys: fn -> [] end)
    assert append(spool, @a, [:one], force: true) == {:error, :no_key}
  end

  test "a segment that cannot be read is kept under another name" do
    dir = spool_dir()
    spool = start_spool(dir: dir)
    :ok = append(spool, @a, [:one])
    {:ok, ref} = RecordingSpool.oldest(spool)
    assert :ok = RecordingSpool.set_aside(spool, ref.id, :unknown_key)
    assert RecordingSpool.empty?(spool)
    assert ".unreadable" in files(dir)
  end

  test "the segments of an instance that is gone are taken over, a live one's are not" do
    dir = spool_dir()

    for {name, age} <- [{"gone", 3_600}, {"alive", 0}] do
      other = Path.join(dir, name)
      File.mkdir_p!(other)
      {header, segment} = RecordingSpool.Segment.new(key(), <<1::128>>)
      tenant = Ecto.UUID.dump!(@a)
      frame = RecordingSpool.Segment.encode(segment, 1, tenant, 1, [name])
      File.write!(Path.join(other, "1-#{name}.spool"), [header, frame])
      File.touch!(Path.join(other, "alive"), System.os_time(:second) - age)
    end

    spool = start_spool(dir: dir)
    send(spool, :tick)
    {ref, [%{entries: ["gone"]}]} = read_oldest(spool)
    refute ref.this_run?
    :ok = RecordingSpool.done(spool, ref.id)
    assert RecordingSpool.oldest(spool) == :empty
    assert File.exists?(Path.join(dir, "alive/1-alive.spool"))
  end

  # Killed without a chance to say so.
  defp kill(spool) do
    pid = Process.whereis(spool)
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, _, _, _}
  end

  defp start_unsupervised(name, dir, opts \\ []) do
    defaults = [
      name: name,
      dir: dir,
      enabled?: fn -> true end,
      max_bytes: fn -> 1_000_000 end,
      keys: fn -> [key()] end,
      free_bytes: fn -> {:ok, 1_000_000_000_000} end
    ]

    {:ok, pid} = GenServer.start(RecordingSpool, Keyword.merge(defaults, opts), name: name)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    name
  end

  test "two nodes with the same instance id leave each other's segments alone" do
    dir = spool_dir()
    first = start_unsupervised(:"first_#{System.unique_integer([:positive])}", dir)
    :ok = append(first, @a, [:one])
    second = start_unsupervised(:"second_#{System.unique_integer([:positive])}", dir)
    assert RecordingSpool.empty?(second)
    :ok = append(second, @a, [:two])
    :ok = append(first, @a, [:three])
    assert {_ref, [%{entries: [:one]}, %{entries: [:three]}]} = read_oldest(first)
    assert {_ref, [%{entries: [:two]}]} = read_oldest(second)
  end

  test "what a killed run left is taken over once nobody writes there" do
    dir = spool_dir()
    first = start_unsupervised(:"first_#{System.unique_integer([:positive])}", dir)
    :ok = append(first, @a, [:one])
    kill(first)

    waits = start_unsupervised(:"waits_#{System.unique_integer([:positive])}", dir)
    assert RecordingSpool.empty?(waits)

    takes =
      start_unsupervised(:"takes_#{System.unique_integer([:positive])}", dir, silent_ms: 0)

    assert {%{this_run?: false}, [%{entries: [:one]}]} = read_oldest(takes)
  end

  test "a writer whose segment was taken over begins a new one" do
    dir = spool_dir()
    spool = start_spool(dir: dir)
    :ok = append(spool, @a, [:one])
    [path] = dir |> Path.join("*/*.spool") |> Path.wildcard()
    File.rename!(path, Path.join(dir, "elsewhere"))
    assert :ok = append(spool, @a, [:two])
    {:ok, %{id: lost}} = RecordingSpool.oldest(spool)
    assert :ok = RecordingSpool.done(spool, lost)
    assert {_ref, [%{entries: [:two]}]} = read_oldest(spool)
  end

  test "a stopped writer leaves no empty directory behind" do
    dir = spool_dir()
    spool = start_spool(dir: dir)
    :ok = append(spool, @a, [:one])
    {:ok, ref} = RecordingSpool.oldest(spool)
    :ok = RecordingSpool.done(spool, ref.id)
    stop_supervised!(spool)
    assert File.ls!(dir) == []
  end
end
