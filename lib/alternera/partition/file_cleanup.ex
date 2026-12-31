defmodule Alternera.Partition.FileCleanup do
  @moduledoc """
  Deletes the body files belonging to a traffic partition, so that dropping
  or truncating a partition reclaims its bytes on disk as well as in the
  database.

  Two on-disk layouts have to be swept, because two writers exist:

    * the **date tree** — `{storage_dir}/tenants/{tenant_id}/[ws/]{YYYY}/{MM}/{DD}/`,
      written by `BodyStorage.date_dir/3` (HTTP bodies via `store_body/9` and
      `BodyTee`, WebSocket payloads via `WebSocketRecorder`). This is where
      every body written by the streaming path lands.

    * the **period tree** — `{storage_dir}/{tenant_id}/{subdir}/{period}/{record_id}/body.{ext}`,
      which nothing writes any more. Still swept so existing installs reclaim
      their old files.

  Only the period tree used to be deleted here, so every body the streaming
  path spilled survived retention forever — silently, since a missing
  directory is a successful no-op.

  Today's date directory is never deleted: the current period can be
  truncated by hand while the proxy is still recording into it. See
  `period_dates/1`.

  ## Hours

  A day directory holds the files of 24 hour partitions, so an hour cannot
  take it whole. Its own files are told by their names, which start with the
  record's id, a UUIDv7 that says when the record began: exactly what decided
  its partition. Once no other partition of the table touches the day, and the
  day is over, the directory goes whole, with whatever the names did not tell
  (a file written after midnight for a record from the day before).
  """

  require Logger

  alias Alternera.BodyStorage
  alias Alternera.Partition.Manager
  alias Alternera.Partition.Naming
  alias Alternera.Partition.Period
  alias Alternera.Partition.UUIDv7
  alias Alternera.StorageUsage

  # Date-tree subdirectory per table type (nil = directly under the tenant
  # directory). Table types absent from this map store no body files.
  @date_tree_subdirs %{
    http_exchanges: nil,
    websocket_messages: "ws"
  }

  @doc """
  Deletes all files for a specific table type, tenant, and week.

  Equivalent to `delete_period_files/3` with a weekly `Period`.
  The operation is idempotent - deleting a non-existent directory succeeds.

  For table types without file storage (websocket_sessions, pipeline_executions),
  this is a no-op and returns :ok.

  ## Examples

      iex> FileCleanup.delete_week_files(:http_exchanges, "88db662f-...", 2025, 48)
      :ok

      iex> FileCleanup.delete_week_files(:websocket_messages, "88db662f-...", 2025, 48)
      :ok
  """
  @spec delete_week_files(Naming.table_type(), String.t(), integer(), integer()) ::
          :ok | {:error, term()}
  def delete_week_files(table_type, tenant_id, year, week)
      when is_atom(table_type) and is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    delete_period_files(table_type, tenant_id, Period.new(:week, {year, week}))
  end

  @doc """
  Deletes all files for a specific tenant and week (backward compatible).

  Defaults to :http_exchanges table type.

  ## Examples

      iex> FileCleanup.delete_week_files("88db662f-...", 2025, 48)
      :ok
  """
  @spec delete_week_files(String.t(), integer(), integer()) :: :ok | {:error, term()}
  def delete_week_files(tenant_id, year, week)
      when is_binary(tenant_id) and is_integer(year) and is_integer(week) do
    delete_week_files(:http_exchanges, tenant_id, year, week)
  end

  @doc """
  Deletes all files for a specific table type, tenant, and Period.

  Works with any interval (hour, day, week, month).
  For table types without file storage, this is a no-op.
  """
  @spec delete_period_files(Naming.table_type(), String.t(), Period.t()) ::
          :ok | {:error, term()}
  def delete_period_files(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    # Both trees are swept even when one of them is empty: an install can hold
    # files written by either writer, and a partition covers whatever each
    # wrote for its dates.
    date_tree = delete_date_tree_files(table_type, tenant_id, period)
    period_tree = delete_period_tree_files(table_type, tenant_id, period)

    case {date_tree, period_tree} do
      {:ok, :ok} -> :ok
      {{:error, reason}, _} -> {:error, reason}
      {_, {:error, reason}} -> {:error, reason}
    end
  end

  # Date tree: one directory per day, so a period deletes every day it covers.
  #
  # A body file is written under the date it was RECORDED, which is the day
  # the request arrived except for a request that straddles midnight. Such a
  # file lands in the following period's directory and is reclaimed one
  # period later — never the other way round, so this can never delete a file
  # a live row still points at.
  defp delete_date_tree_files(table_type, tenant_id, %Period{} = period) do
    case Map.fetch(@date_tree_subdirs, table_type) do
      :error ->
        :ok

      {:ok, subdir} when period.interval == :hour ->
        if elapsed?(period),
          do: delete_hour_files(table_type, tenant_id, period, subdir),
          else: :ok

      {:ok, subdir} ->
        period
        |> period_dates()
        |> Enum.map(&BodyStorage.date_dir(tenant_id, &1, subdir))
        |> Enum.reduce({0, nil}, fn dir, {deleted, error} ->
          # Every day is attempted. The partition is already gone by the time
          # we run, so there is no later retry: letting one unreadable
          # directory strand the rest of the period would leak those files
          # for good, and only the first failure would ever be logged.
          case remove_dir(dir, BodyStorage.storage_root()) do
            :deleted -> {deleted + 1, error}
            :absent -> {deleted, error}
            {:error, reason} -> {deleted, error || reason}
          end
        end)
        |> log_date_tree_result(table_type, tenant_id, period)
    end
  end

  defp delete_hour_files(table_type, tenant_id, period, subdir) do
    dir = BodyStorage.date_dir(tenant_id, period.start_date, subdir)

    cond do
      not File.dir?(dir) ->
        :ok

      day_over?(period) and last_of_its_day?(table_type, tenant_id, period) ->
        case remove_dir(dir, BodyStorage.storage_root()) do
          :deleted -> log_date_tree_result({1, nil}, table_type, tenant_id, period)
          :absent -> :ok
          {:error, reason} -> {:error, reason}
        end

      true ->
        delete_files_of_hour(dir, table_type, tenant_id, period)
    end
  end

  defp day_over?(%Period{end_date: end_date}),
    do: not Date.after?(end_date, Date.utc_today())

  # Whether the table has no other partition that touches the hour's day. The
  # hour's own is gone when it was dropped, and still there when truncated.
  # When the partitions cannot be listed the answer is no: the hour's own files
  # go, and the day's directory stays for the hour that finds it alone.
  defp last_of_its_day?(table_type, tenant_id, period) do
    case Manager.fetch_periods([table_type], tenant_id) do
      {:ok, periods} ->
        Enum.all?(periods, fn {_table_type, other} ->
          Period.compare(other, period) == :eq or
            not Date.before?(other.start_date, period.end_date) or
            not Date.after?(other.end_date, period.start_date)
        end)

      {:error, _logged} ->
        false
    end
  end

  defp delete_files_of_hour(dir, table_type, tenant_id, period) do
    case File.ls(dir) do
      {:ok, names} ->
        {deleted, error} =
          names
          |> Enum.filter(&recorded_in?(&1, period))
          |> Enum.reduce({0, nil}, fn name, {deleted, error} ->
            path = Path.join(dir, name)

            case File.rm(path) do
              :ok ->
                {deleted + 1, error}

              {:error, :enoent} ->
                {deleted, error}

              {:error, reason} ->
                Logger.error("Failed to delete body file #{path}: #{inspect(reason)}")
                {deleted, error || {reason, path}}
            end
          end)

        if deleted > 0 do
          Logger.info(
            "Deleted #{deleted} #{table_type} body file(s) for tenant #{tenant_id} " <>
              Period.name_suffix(period)
          )

          StorageUsage.measure_soon(tenant_id)
        end

        if error, do: {:error, error}, else: :ok

      {:error, reason} ->
        Logger.error("Failed to list body files in #{dir}: #{inspect(reason)}")
        {:error, {reason, dir}}
    end
  end

  # `<id>-request_…`, `<id>-response_…` or `<id>_…`: whether the id is a
  # UUIDv7 of the period. A file of any other name waits for the directory.
  defp recorded_in?(<<id::binary-size(36), rest::binary>> = name, period) do
    with <<_::binary-size(14), "7", _::binary>> <- id,
         <<separator, _::binary>> when separator in [?-, ?_] <- rest,
         false <- BodyStorage.held_file?(name),
         {:ok, at} <- UUIDv7.to_datetime(id) do
      not DateTime.before?(at, period.start_at) and DateTime.before?(at, period.end_at)
    else
      _ -> false
    end
  end

  defp recorded_in?(_name, _period), do: false

  # Period tree: a single directory for the WHOLE period, so there is no
  # per-day granularity to hold today back with — the only safe move is to
  # leave a period that has not ended alone, and truncate is offered for
  # exactly that period. Nothing leaks by waiting: retention and
  # manual drop only ever act on elapsed periods, and an elapsed directory
  # can no longer gain a writer.
  defp delete_period_tree_files(table_type, tenant_id, %Period{} = period) do
    with true <- elapsed?(period),
         relative_path when not is_nil(relative_path) <-
           Naming.storage_path(table_type, tenant_id, period) do
      full_path = Path.join(get_storage_dir(), relative_path)

      case remove_dir(full_path, get_storage_dir()) do
        :deleted ->
          Logger.info("Deleted #{table_type} period files: #{full_path}")
          :ok

        :absent ->
          :ok

        {:error, reason} ->
          {:error, reason}
      end
    else
      # Not elapsed, or a table type without file storage.
      _ -> :ok
    end
  end

  # end_at is exclusive, so the period has ended once now has reached it.
  defp elapsed?(%Period{end_at: end_at}),
    do: not DateTime.after?(end_at, DateTime.utc_now())

  # Days the period covers, up to but NOT including today.
  #
  # end_date is exclusive (it is the next period's start), and today is held
  # back because truncate is offered for the CURRENT period: the proxy keeps
  # recording into it while the button is clicked, and `TRUNCATE` does not
  # block concurrent inserts. Deleting today's directory would cut the file
  # out from under an in-flight body and orphan rows written after the
  # truncate committed. Those bytes are instead reclaimed when the period is
  # later dropped — a bounded delay, against a corruption we could not undo.
  #
  # Retention and manual drop only ever act on periods that already ended, so
  # this holds nothing back for them.
  defp period_dates(%Period{start_date: start_date, end_date: end_date}) do
    last =
      Enum.min_by(
        [Date.add(end_date, -1), Date.add(Date.utc_today(), -1)],
        &Date.to_gregorian_days/1
      )

    # A future period has no eligible day at all — and Date.range/2 would
    # count BACKWARDS over past days if handed an inverted pair.
    if Date.compare(last, start_date) == :lt do
      []
    else
      Date.range(start_date, last)
    end
  end

  # A directory that isn't there is `:absent`, not a failure — cleanup is
  # idempotent, and most periods only wrote on some of their days.
  defp remove_dir(path, root) do
    if File.dir?(path) do
      case File.rm_rf(path) do
        {:ok, _entries} ->
          prune_empty_parents(Path.dirname(path), Path.expand(root))
          :deleted

        {:error, reason, file} ->
          Logger.error("Failed to delete body files #{path}: #{inspect(reason)} at #{file}")
          {:error, {reason, file}}
      end
    else
      :absent
    end
  end

  # A day directory leaves its year/month parents behind. Remove them while
  # they are empty so the store doesn't accumulate skeleton directories.
  # `File.rmdir/1` refuses a non-empty directory, which is exactly the guard
  # we want, and the walk stops as soon as one refuses.
  defp prune_empty_parents(dir, root) do
    expanded = Path.expand(dir)

    # Stop at the storage root itself, and never walk above it.
    if expanded != root and String.starts_with?(expanded, root <> "/") and File.dir?(dir) do
      case File.rmdir(dir) do
        :ok -> prune_empty_parents(Path.dirname(dir), root)
        {:error, _reason} -> :ok
      end
    else
      :ok
    end
  end

  defp log_date_tree_result({count, error}, table_type, tenant_id, period) do
    if count > 0 do
      Logger.info(
        "Deleted #{table_type} body files for tenant #{tenant_id} " <>
          "#{Period.name_suffix(period)}: #{count} day director#{if count == 1, do: "y", else: "ies"}"
      )

      StorageUsage.measure_soon(tenant_id)
    end

    if error, do: {:error, error}, else: :ok
  end

  @doc """
  Returns the base storage directory for body files.
  """
  @spec get_storage_dir() :: String.t()
  def get_storage_dir do
    Application.get_env(:alternera, :storage_paths, [])
    |> Keyword.get(:body_storage_dir, "/tmp/proxy_data/body_storage")
  end

  @doc """
  The folder the MCP body tools save a tenant's exports in. Expanded: the
  configured value is relative by default, and would otherwise resolve
  against whatever folder the release is started in.
  """
  @spec mcp_export_dir(String.t()) :: String.t()
  def mcp_export_dir(tenant_id) do
    (Application.get_env(:alternera, :storage_paths, [])[:mcp_export_dir] || "priv/mcp_exports")
    |> Path.join(tenant_id)
    |> Path.expand()
  end
end
