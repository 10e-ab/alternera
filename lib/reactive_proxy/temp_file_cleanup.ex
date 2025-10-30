defmodule ReactiveProxy.TempFileCleanup do
  @moduledoc """
  GenServer that periodically cleans up orphaned temporary files created during streaming body collection.

  Temp files can be orphaned if:
  - The proxy process crashes during streaming
  - Network errors occur and cleanup fails
  - The collector is cancelled but File.rm fails

  This worker scans for files older than a threshold and removes them.
  """

  use GenServer
  require Logger

  # Configuration
  @cleanup_interval_ms :timer.hours(1)
  @file_age_threshold_ms :timer.hours(1)
  @file_pattern "proxy_body_*.tmp"

  ## Client API

  @doc """
  Starts the TempFileCleanup GenServer.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Manually triggers cleanup (useful for testing).
  Returns {:ok, cleanup_stats} where cleanup_stats contains files deleted and errors.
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

    state = %{
      cleanup_interval: cleanup_interval,
      file_age_threshold: file_age_threshold,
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
    stats = perform_cleanup(state.file_age_threshold)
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

    stats = perform_cleanup(state.file_age_threshold)
    new_state = update_stats(state, stats)

    # Schedule next cleanup
    schedule_cleanup(state.cleanup_interval)

    {:noreply, new_state}
  end

  ## Private Functions

  defp schedule_cleanup(interval) do
    Process.send_after(self(), :cleanup, interval)
  end

  defp perform_cleanup(file_age_threshold) do
    temp_dir = System.tmp_dir!()
    now = System.os_time(:millisecond)
    cutoff_time = now - file_age_threshold

    Logger.debug("Scanning #{temp_dir} for orphaned temp files matching #{@file_pattern}")

    pattern = Path.join(temp_dir, @file_pattern)

    {deleted, errors} =
      pattern
      |> Path.wildcard()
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
        "Cleaned up #{stats.deleted_count} orphaned temp file(s) (#{stats.error_count} errors)"
      )
    end

    if stats.error_count > 0 do
      Logger.warning(
        "Failed to delete #{stats.error_count} temp file(s): #{inspect(Enum.map(stats.errors, fn {path, _} -> Path.basename(path) end))}"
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
