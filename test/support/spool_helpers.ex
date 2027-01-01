defmodule Alternera.SpoolHelpers do
  @moduledoc """
  A recording spool of a test's own (`Alternera.Proxy.RecordingSpool`), in a
  directory that is removed when the test exits.
  """

  use Boundary, top_level?: true, check: [in: false, out: false]

  import ExUnit.Callbacks, only: [on_exit: 1, start_supervised!: 2]

  alias Alternera.Proxy.RecordingAndCleanupSupervisor
  alias Alternera.Proxy.RecordingSpool

  @doc "A key no installation uses."
  def key(byte \\ 7), do: :binary.copy(<<byte>>, 32)

  @doc "An empty directory of the test's own."
  def spool_dir do
    dir =
      Path.join(System.tmp_dir!(), "spool-#{System.unique_integer([:positive])}-#{System.pid()}")

    on_exit(fn -> File.rm_rf!(dir) end)
    dir
  end

  @doc "Starts a writer under a name of its own and answers the name."
  def start_spool(opts \\ []) do
    name = Keyword.get_lazy(opts, :name, fn -> :"spool_#{System.unique_integer([:positive])}" end)

    start_supervised!(
      {RecordingSpool, opts |> Keyword.put(:name, name) |> Keyword.merge(defaults(opts))},
      id: name
    )

    name
  end

  @doc """
  Puts a writer of the test's own in the place of the node's until the test
  exits, so that the recording buffers use it. The node's replay is stopped
  meanwhile: it would empty the spool under the test. For `async: false` tests.
  """
  def replace_spool(opts \\ []) do
    children = [RecordingSpool, RecordingSpool.Replayer]

    for child <- children,
        do: :ok = Supervisor.terminate_child(RecordingAndCleanupSupervisor, child)

    on_exit(fn ->
      for child <- children,
          do: {:ok, _pid} = Supervisor.restart_child(RecordingAndCleanupSupervisor, child)
    end)

    start_spool(Keyword.put(opts, :name, RecordingSpool))
  end

  defp defaults(opts) do
    [
      dir: opts[:dir] || spool_dir(),
      enabled?: opts[:enabled?] || fn -> true end,
      max_bytes: opts[:max_bytes] || fn -> 1_073_741_824 end,
      keys: opts[:keys] || fn -> [key()] end,
      free_bytes: opts[:free_bytes] || fn -> {:ok, 1_099_511_627_776} end
    ]
  end

  @doc "Every frame in the spool's oldest segment, read with `keys`."
  def read_oldest(spool, keys \\ [key()]) do
    {:ok, ref} = RecordingSpool.oldest(spool)
    {:ok, device, segment} = RecordingSpool.Segment.open(ref.path, keys)
    frames = read_all(device, segment, RecordingSpool.Segment.header_bytes(), [])
    :file.close(device)
    {ref, frames}
  end

  defp read_all(device, segment, offset, acc) do
    case RecordingSpool.Segment.read(device, segment, offset) do
      {:ok, frame, next} -> read_all(device, segment, next, [frame | acc])
      :eof -> Enum.reverse(acc)
      other -> Enum.reverse([other | acc])
    end
  end
end
