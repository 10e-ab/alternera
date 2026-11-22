defmodule AlterneraProxy.BodySpoolHelpers do
  @moduledoc """
  For tests of bodies a pipeline holds over the spool threshold
  (`Proxy.BodySpool`): a scratch body storage directory for the test, and
  the `[:alternera_proxy, :body_spool, :spilled]` events sent to the test
  process as `{:spilled, metadata}`.

  The storage directory is the global `:storage_paths` config, so a test
  module using `spool_storage/0` must be `async: false`.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @doc """
  Points the body storage directory at a fresh scratch directory and
  forwards spill events to the test process. Returns `%{scratch: dir}` for
  a `setup` block.
  """
  @spec spool_storage() :: %{scratch: String.t()}
  def spool_storage do
    scratch = Path.join(System.tmp_dir!(), "spool_#{System.unique_integer([:positive])}")
    File.mkdir_p!(scratch)
    prev = Application.get_env(:alternera_proxy, :storage_paths, [])

    Application.put_env(
      :alternera_proxy,
      :storage_paths,
      Keyword.put(prev, :body_storage_dir, scratch)
    )

    test_pid = self()
    handler = {__MODULE__, System.unique_integer()}

    :telemetry.attach(
      handler,
      [:alternera_proxy, :body_spool, :spilled],
      fn _event, _measurements, metadata, _ -> send(test_pid, {:spilled, metadata}) end,
      nil
    )

    on_exit(fn ->
      :telemetry.detach(handler)
      Application.put_env(:alternera_proxy, :storage_paths, prev)
      File.chmod(scratch, 0o755)
      File.chmod(Path.join(scratch, "tenants"), 0o755)
      File.rm_rf(scratch)
    end)

    %{scratch: scratch}
  end

  @doc """
  The record ids of the spills `spool_storage/0`'s handler has sent this
  process so far, in order, taken from its mailbox.
  """
  @spec spilled_record_ids() :: [String.t()]
  def spilled_record_ids, do: spilled_record_ids([])

  defp spilled_record_ids(acc) do
    receive do
      {:spilled, %{record_id: id}} -> spilled_record_ids([id | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  @doc """
  Asserts that a body compressed again went into a spool of its own
  (`BodySpool.open_encoded/1`) on `side`.
  """
  @spec assert_encoded_spill(:request | :response) :: :ok
  def assert_encoded_spill(side) do
    spilled = spilled_record_ids()

    ExUnit.Assertions.assert(
      Enum.any?(spilled, &(&1 =~ "-held-#{side}-encoded-")),
      "no #{side}-encoded spill in #{inspect(spilled)}"
    )

    :ok
  end

  @doc "The held-body files left under `scratch`."
  @spec held_files(String.t()) :: [String.t()]
  def held_files(scratch), do: Path.wildcard(Path.join(scratch, "**/*-held-*"))

  @doc """
  Asserts that no held-body file is left under `scratch`, waiting up to
  `timeout_ms` for the codec to release them: it does so just after the
  exchange's last byte, which the test may read first.
  """
  @spec assert_no_held_files(String.t(), non_neg_integer()) :: :ok
  def assert_no_held_files(scratch, timeout_ms \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    wait_no_held_files(scratch, deadline)
  end

  defp wait_no_held_files(scratch, deadline) do
    case held_files(scratch) do
      [] ->
        :ok

      files ->
        if System.monotonic_time(:millisecond) >= deadline do
          ExUnit.Assertions.flunk("held files left: #{inspect(files)}")
        else
          Process.sleep(20)
          wait_no_held_files(scratch, deadline)
        end
    end
  end

  @doc """
  Makes the storage directory unwritable: the next spill fails. `tenants/`
  is closed too: the storage directory is global config, so a body file
  the previous test's recorder writes late (its `-rewritten-` copy) may
  already have made it here, and an open `tenants/` lets the spill create
  the tenant's date directory after all.
  """
  @spec break_storage(String.t()) :: :ok
  def break_storage(scratch) do
    tenants = Path.join(scratch, "tenants")
    File.mkdir_p!(tenants)
    File.chmod!(tenants, 0o500)
    File.chmod!(scratch, 0o500)
  end
end
