defmodule AlterneraProxy.Testing.PipelineProbe do
  @moduledoc """
  What the pipeline system and load tests need to see, or briefly change,
  inside the proxy node while large bodies go through it: the held-bytes
  budget, the spool files a pipeline holds on disk, and the processes
  holding them.

  Called over RPC from `system_test/support/proxy_probe.ex` and from the
  load-test sampler (through `LoadTestProbe.snapshot/1`). It lives in `lib/`
  for the same reason `LoadTestProbe` does: a closure from an `.exs` script
  cannot run on a remote node.

  The reads are always allowed. The calls that change something (the budget
  limit, a forced sweep, killing a handler) are refused with
  `{:error, :test_mode_disabled}` unless `:test_mode_enabled` is on, the
  same switch that guards `/api/test/*`.

  `budget` is the `HeldBytesBudget` instance; only unit tests pass another.
  """

  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.BodySpool
  alias AlterneraProxy.Proxy.HeldBytesBudget
  alias AlterneraProxy.ScopedEnv
  alias AlterneraProxy.TempFileCleanup

  @doc "The held-bytes budget: its limit, the bytes held and the open claims."
  @spec held_bytes(atom()) :: %{
          limit_bytes: non_neg_integer(),
          held_bytes: non_neg_integer(),
          claims: non_neg_integer()
        }
  def held_bytes(budget \\ HeldBytesBudget), do: HeldBytesBudget.stats(budget)

  @doc """
  The spool files (`<exchange>-held-<side>…`) in today's and yesterday's
  date directories of `tenant_id`, or of every tenant for `:all`, as
  `%{path, bytes}` maps. These are the directories `BodySpool` writes to.
  """
  @spec spool_files(String.t() | :all) :: [%{path: String.t(), bytes: non_neg_integer()}]
  def spool_files(tenant_id) do
    today = Date.utc_today()

    for date <- [today, Date.add(today, -1)],
        path <- Path.wildcard(Path.join(spool_dir(tenant_id, date), "*-held-*")),
        BodySpool.held_file?(path),
        %File.Stat{size: size} <- [stat(path)] do
      %{path: path, bytes: size}
    end
  end

  @doc """
  The size of `path` on this node, 0 when it is missing: where a test starts
  reading a log it then reads with `read_from/2`.
  """
  @spec file_size(String.t()) :: non_neg_integer()
  def file_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} -> size
      {:error, _reason} -> 0
    end
  end

  @doc """
  What `path` on this node holds past `offset`: the lines a log gained while
  a test ran, without moving the whole file over RPC.
  """
  @spec read_from(String.t(), non_neg_integer()) :: {:ok, binary()} | {:error, term()}
  def read_from(path, offset) when is_integer(offset) and offset >= 0 do
    with {:ok, file} <- :file.open(path, [:read, :binary, :raw]) do
      try do
        case :file.pread(file, offset, max(file_size(path) - offset, 0)) do
          {:ok, data} -> {:ok, data}
          :eof -> {:ok, ""}
          {:error, _reason} = error -> error
        end
      after
        :file.close(file)
      end
    end
  end

  @doc "Count and total size of `spool_files/1`."
  @spec spool_summary(String.t() | :all) :: %{files: non_neg_integer(), bytes: non_neg_integer()}
  def spool_summary(tenant_id) do
    files = spool_files(tenant_id)
    %{files: length(files), bytes: files |> Enum.map(& &1.bytes) |> Enum.sum()}
  end

  @doc """
  Replaces the held-bytes budget's limit. Returns the limit before, which
  the caller hands back to `set_budget_limit/2` when it is done.
  """
  @spec set_budget_limit(non_neg_integer(), atom()) ::
          {:ok, non_neg_integer()} | {:error, :test_mode_disabled | :budget_not_running}
  def set_budget_limit(bytes, budget \\ HeldBytesBudget) when is_integer(bytes) and bytes >= 0 do
    with :ok <- test_mode() do
      {:ok, HeldBytesBudget.set_limit(bytes, budget)}
    end
  rescue
    error in ArgumentError ->
      Logger.error("PipelineProbe: cannot set the held-bytes budget: #{Exception.message(error)}")
      {:error, :budget_not_running}
  end

  @doc """
  Puts the held-bytes budget's limit back to what the instance started with
  (`HeldBytesBudget.configured_limit_bytes/0`). The load harness's tenant
  reset calls it, so a run killed while it ran with a smaller budget
  (`set_budget_limit/2`) does not leave it smaller.
  """
  @spec reset_budget_limit(atom()) ::
          {:ok, non_neg_integer()} | {:error, :test_mode_disabled | :budget_not_running}
  def reset_budget_limit(budget \\ HeldBytesBudget),
    do: set_budget_limit(HeldBytesBudget.configured_limit_bytes(), budget)

  @doc """
  Runs the held-body pass of `TempFileCleanup` now, removing spool files
  older than `max_age_ms`. Returns the sweep's stats.
  """
  @spec sweep_held_files(non_neg_integer()) :: {:ok, map()} | {:error, :test_mode_disabled}
  def sweep_held_files(max_age_ms) when is_integer(max_age_ms) and max_age_ms >= 0 do
    with :ok <- test_mode() do
      {:ok, TempFileCleanup.cleanup_held_bodies(max_age_ms)}
    end
  end

  @doc """
  Kills the process holding a body for the pipelines, found through its
  held-bytes claim (no registry maps a request id to its handler). Refuses
  unless exactly one process holds a claim, so a test never kills someone
  else's connection: `{:error, {:claimants, n}}` otherwise.
  """
  @spec kill_body_holder(atom()) ::
          {:ok, String.t()} | {:error, :test_mode_disabled | {:claimants, non_neg_integer()}}
  def kill_body_holder(budget \\ HeldBytesBudget) do
    with :ok <- test_mode() do
      case HeldBytesBudget.claimants(budget) do
        [pid] ->
          Logger.warning("PipelineProbe: killing body holder #{inspect(pid)} on a test's request")
          Process.exit(pid, :kill)
          {:ok, inspect(pid)}

        others ->
          Logger.warning(
            "PipelineProbe: not killing a body holder, #{length(others)} processes hold a claim"
          )

          {:error, {:claimants, length(others)}}
      end
    end
  end

  defp test_mode do
    if ScopedEnv.get(:test_mode_enabled, false) == true do
      :ok
    else
      Logger.warning("PipelineProbe: refused, :test_mode_enabled is off")
      {:error, :test_mode_disabled}
    end
  end

  # `BodyStorage.date_dir/2` is the one function that knows the layout; for
  # every tenant its tenant segment becomes a wildcard.
  defp spool_dir(:all, date) do
    tenant_dir = BodyStorage.date_dir("00000000-0000-0000-0000-000000000000", date)
    root = Path.join(BodyStorage.storage_root(), "tenants")
    [_tenant | rest] = tenant_dir |> Path.expand() |> Path.relative_to(root) |> Path.split()
    Path.join([root, "*" | rest])
  end

  defp spool_dir(tenant_id, date), do: Path.expand(BodyStorage.date_dir(tenant_id, date))

  # A spool file can go between the wildcard and the stat; that is a file
  # no longer there, not an error. Any other failure is logged and the file
  # still counts (size unknown, 0): this listing is a leak check, and a file
  # it cannot read is still a file left behind.
  defp stat(path) do
    case File.stat(path) do
      {:ok, stat} ->
        stat

      {:error, :enoent} ->
        nil

      {:error, reason} ->
        Logger.error("PipelineProbe: cannot stat spool file #{path}: #{inspect(reason)}")
        %File.Stat{size: 0}
    end
  end
end
