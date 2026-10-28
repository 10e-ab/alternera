defmodule AlterneraProxy.TempFileCleanup do
  @moduledoc """
  GenServer that periodically cleans up orphaned temporary files created during streaming body collection.

  Temp files can be orphaned if:
  - The proxy process crashes during streaming
  - Network errors occur and cleanup fails
  - The collector is cancelled but File.rm fails

  This worker scans for files older than a threshold and removes them.

  A second pass does the same for the bodies a pipeline held on disk while
  its steps ran (`Proxy.BodySpool`, `<exchange>-held-<side>` files): the
  exchange's process releases them, so one is left only when that process
  died first. They are written to the tenants' date directories
  (`BodyStorage.date_dir/3`) on the day they are made, so the hourly pass
  reads today's and yesterday's directories (`:recent`). A body held past
  midnight by an exchange that dies later is in an older one, so the first
  pass after start, every `full_held_scan_every`-th pass after it (24, once
  a day) and `trigger_cleanup/0` read every date directory of every tenant
  (`:all`): one listing of the date tree a day, not one an hour. A
  file is a held body when `Proxy.BodySpool.held_file?/1` says so. Its
  age is its mtime, which every reader refreshes while it sends the body
  (`Pipelines.Body.keep_fresh/2`), so a body still being sent to a slow
  peer is never taken. A streamed rewrite's spool (`streamed-<side>`) is
  written, not read, while its stream is open: each write moves the time,
  and a piece whose filters let nothing out refreshes it
  (`Proxy.BodySpool.keep_fresh/1`). A stream with no piece for an hour is
  not covered.
  """

  use GenServer
  require Logger

  alias AlterneraProxy.BodyStorage
  alias AlterneraProxy.Proxy.BodySpool

  # Configuration
  @cleanup_interval_ms :timer.hours(1)
  @file_age_threshold_ms :timer.hours(1)
  @file_pattern "proxy_body_*.tmp"
  # Every this many scheduled passes, the held pass reads every date
  # directory instead of today's and yesterday's.
  @full_held_scan_every 24

  ## Client API

  @doc """
  Starts the TempFileCleanup GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Manually triggers cleanup (useful for testing); its held pass reads
  every date directory. Returns {:ok, cleanup_stats} where cleanup_stats
  contains files deleted and errors.
  """
  def trigger_cleanup do
    GenServer.call(__MODULE__, :trigger_cleanup, :timer.minutes(5))
  end

  @doc """
  Returns current configuration.
  """
  def get_config do
    GenServer.call(__MODULE__, :get_config)
  end

  ## Server Callbacks

  @impl true
  def init(opts) do
    cleanup_interval = Keyword.get(opts, :cleanup_interval_ms, @cleanup_interval_ms)
    file_age_threshold = Keyword.get(opts, :file_age_threshold_ms, @file_age_threshold_ms)
    full_held_scan_every = Keyword.get(opts, :full_held_scan_every, @full_held_scan_every)

    unless is_integer(full_held_scan_every) and full_held_scan_every > 0,
      do: raise(ArgumentError, "full_held_scan_every must be a positive integer")

    state = %{
      cleanup_interval: cleanup_interval,
      file_age_threshold: file_age_threshold,
      full_held_scan_every: full_held_scan_every,
      passes: 0,
      last_cleanup: nil,
      total_files_deleted: 0,
      total_errors: 0
    }

    # Schedule first cleanup
    schedule_cleanup(cleanup_interval)

    Logger.info(
      "TempFileCleanup started - cleanup every #{format_duration(cleanup_interval)}, " <>
        "removing files older than #{format_duration(file_age_threshold)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_call(:trigger_cleanup, _from, state) do
    stats = perform_cleanup(state.file_age_threshold, :all)
    new_state = update_stats(state, stats)
    {:reply, {:ok, stats}, new_state}
  end

  @impl true
  def handle_call(:get_config, _from, state) do
    config = %{
      cleanup_interval_ms: state.cleanup_interval,
      file_age_threshold_ms: state.file_age_threshold,
      last_cleanup: state.last_cleanup,
      total_files_deleted: state.total_files_deleted,
      total_errors: state.total_errors
    }

    {:reply, config, state}
  end

  @impl true
  def handle_info(:cleanup, state) do
    Logger.debug("Running scheduled temp file cleanup")

    scope = if rem(state.passes, state.full_held_scan_every) == 0, do: :all, else: :recent
    stats = perform_cleanup(state.file_age_threshold, scope)
    new_state = %{update_stats(state, stats) | passes: state.passes + 1}

    # Schedule next cleanup
    schedule_cleanup(state.cleanup_interval)

    {:noreply, new_state}
  end

  ## Private Functions

  defp schedule_cleanup(interval) do
    Process.send_after(self(), :cleanup, interval)
  end

  defp perform_cleanup(file_age_threshold, held_scope) do
    temp = cleanup_temp_dir(file_age_threshold)
    held = cleanup_held_bodies(file_age_threshold, held_scope)

    %{
      deleted_files: temp.deleted_files ++ held.deleted_files,
      errors: temp.errors ++ held.errors,
      deleted_count: temp.deleted_count + held.deleted_count,
      error_count: temp.error_count + held.error_count,
      timestamp: temp.timestamp
    }
  end

  @doc """
  The second pass on its own: removes the held-body files
  (`<exchange>-held-<side>`) older than `file_age_threshold` ms in every
  tenant's date directories: today's and yesterday's for `:recent`, all of
  them for `:all`. Returns the same stats as a sweep.
  """
  @spec cleanup_held_bodies(non_neg_integer(), :recent | :all) :: map()
  def cleanup_held_bodies(file_age_threshold, scope \\ :recent) do
    cutoff_time = System.os_time(:millisecond) - file_age_threshold

    files =
      for pattern <- held_dir_patterns(scope),
          path <- Path.wildcard(Path.join(pattern, "*-held-*")),
          BodySpool.held_file?(path),
          do: path

    sweep(files, cutoff_time, "held body")
  end

  defp held_dir_patterns(:recent) do
    today = Date.utc_today()

    for date <- [today, Date.add(today, -1)] do
      {root, year_month_day} = tenants_root_and_date(date)
      Path.join([root, "*" | year_month_day])
    end
  end

  # Each digit of the date segments a digit wildcard, so every date matches
  # and a `ws/` subtree (`date_dir/3` with a subdir) never does.
  defp held_dir_patterns(:all) do
    {root, year_month_day} = tenants_root_and_date(Date.utc_today())
    any_date = Enum.map(year_month_day, &String.replace(&1, ~r/[0-9]/, "[0-9]"))
    [Path.join([root, "*" | any_date])]
  end

  # The tenants root and `date`'s segments under a tenant, taken from
  # `BodyStorage.date_dir/3`'s path for one tenant, so the layout stays that
  # one function's.
  defp tenants_root_and_date(date) do
    tenant_dir = BodyStorage.date_dir("00000000-0000-0000-0000-000000000000", date)
    root = Path.join(BodyStorage.storage_root(), "tenants")

    [_tenant | year_month_day] =
      tenant_dir |> Path.expand() |> Path.relative_to(root) |> Path.split()

    {root, year_month_day}
  end

  defp cleanup_temp_dir(file_age_threshold) do
    temp_dir = System.tmp_dir!()
    now = System.os_time(:millisecond)
    cutoff_time = now - file_age_threshold

    Logger.debug("Scanning #{temp_dir} for orphaned temp files matching #{@file_pattern}")

    temp_dir
    |> Path.join(@file_pattern)
    |> Path.wildcard()
    |> sweep(cutoff_time, "temp file")
  end

  defp sweep(files, cutoff_time, what) do
    {deleted, errors} =
      files
      |> Enum.reduce({[], []}, fn file_path, {deleted_acc, error_acc} ->
        case check_and_delete_if_old(file_path, cutoff_time) do
          {:deleted, file} -> {[file | deleted_acc], error_acc}
          {:skipped, _reason} -> {deleted_acc, error_acc}
          {:error, reason} -> {deleted_acc, [{file_path, reason} | error_acc]}
        end
      end)

    stats = %{
      deleted_files: Enum.reverse(deleted),
      errors: Enum.reverse(errors),
      deleted_count: length(deleted),
      error_count: length(errors),
      timestamp: DateTime.utc_now()
    }

    if stats.deleted_count > 0 do
      Logger.info(
        "Cleaned up #{stats.deleted_count} orphaned #{what}(s) (#{stats.error_count} errors)"
      )
    end

    if stats.error_count > 0 do
      Logger.warning(
        "Failed to delete #{stats.error_count} #{what}(s): #{inspect(Enum.map(stats.errors, fn {path, _} -> Path.basename(path) end))}"
      )
    end

    stats
  end

  defp check_and_delete_if_old(file_path, cutoff_time) do
    case File.stat(file_path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} ->
        mtime_ms = mtime * 1000

        if mtime_ms < cutoff_time do
          # File is old enough to be considered orphaned
          age_hours = (System.os_time(:millisecond) - mtime_ms) / :timer.hours(1)

          case File.rm(file_path) do
            :ok ->
              Logger.debug(
                "Deleted orphaned temp file: #{Path.basename(file_path)} (age: #{Float.round(age_hours, 2)}h)"
              )

              {:deleted, %{path: file_path, age_ms: System.os_time(:millisecond) - mtime_ms}}

            {:error, reason} ->
              Logger.error(
                "Failed to delete orphaned temp file #{Path.basename(file_path)}: #{inspect(reason)}"
              )

              {:error, reason}
          end
        else
          # File is too new, skip it
          {:skipped, :too_new}
        end

      {:error, :enoent} ->
        # File was deleted between wildcard and stat (race condition, harmless)
        {:skipped, :already_deleted}

      {:error, reason} ->
        Logger.error("Failed to stat temp file #{Path.basename(file_path)}: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp update_stats(state, cleanup_stats) do
    %{
      state
      | last_cleanup: cleanup_stats.timestamp,
        total_files_deleted: state.total_files_deleted + cleanup_stats.deleted_count,
        total_errors: state.total_errors + cleanup_stats.error_count
    }
  end

  # Constants for duration formatting
  @hour_ms 3_600_000
  @minute_ms 60_000
  @second_ms 1_000

  defp format_duration(ms) when ms >= @hour_ms do
    hours = div(ms, @hour_ms)
    "#{hours}h"
  end

  defp format_duration(ms) when ms >= @minute_ms do
    minutes = div(ms, @minute_ms)
    "#{minutes}m"
  end

  defp format_duration(ms) when ms >= @second_ms do
    seconds = div(ms, @second_ms)
    "#{seconds}s"
  end

  defp format_duration(ms), do: "#{ms}ms"
end
