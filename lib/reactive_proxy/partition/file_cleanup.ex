defmodule ReactiveProxy.Partition.FileCleanup do
  @moduledoc """
  Handles file cleanup for week-aligned body storage.

  Files are organized by tenant and ISO week:
  `{storage_dir}/{tenant_id}/http/{year}w{week}/{record_id}/body.{ext}`

  This allows instant cleanup of an entire week's files using `rm -rf`.
  """

  require Logger

  alias ReactiveProxy.Partition.Naming
  alias ReactiveProxy.Partition.Period

  @doc """
  Deletes all files for a specific table type, tenant, and week.

  Uses `File.rm_rf!/1` for instant directory deletion.
  The operation is idempotent - deleting a non-existent directory succeeds.

  For table types without file storage (websocket_sessions, rule_executions),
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
    case Naming.week_storage_path(table_type, tenant_id, year, week) do
      nil ->
        # Table type doesn't have file storage
        :ok

      week_relative_path ->
        storage_dir = get_storage_dir()
        week_path = Path.join(storage_dir, week_relative_path)

        if File.exists?(week_path) do
          case File.rm_rf(week_path) do
            {:ok, _files} ->
              Logger.info("Deleted #{table_type} week files: #{week_path}")
              :ok

            {:error, reason, file} ->
              Logger.error(
                "Failed to delete #{table_type} week files #{week_path}: #{inspect(reason)} at #{file}"
              )

              {:error, {reason, file}}
          end
        else
          # Directory doesn't exist, nothing to delete
          :ok
        end
    end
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

  Works with any interval (day, week, month).
  For table types without file storage, this is a no-op.
  """
  @spec delete_period_files(Naming.table_type(), String.t(), Period.t()) ::
          :ok | {:error, term()}
  def delete_period_files(table_type, tenant_id, %Period{} = period)
      when is_atom(table_type) and is_binary(tenant_id) do
    case Naming.storage_path(table_type, tenant_id, period) do
      nil ->
        :ok

      relative_path ->
        storage_dir = get_storage_dir()
        full_path = Path.join(storage_dir, relative_path)

        if File.exists?(full_path) do
          case File.rm_rf(full_path) do
            {:ok, _files} ->
              Logger.info("Deleted #{table_type} period files: #{full_path}")
              :ok

            {:error, reason, file} ->
              Logger.error(
                "Failed to delete #{table_type} period files #{full_path}: #{inspect(reason)} at #{file}"
              )

              {:error, {reason, file}}
          end
        else
          :ok
        end
    end
  end

  @doc """
  Returns the base storage directory for body files.
  """
  @spec get_storage_dir() :: String.t()
  def get_storage_dir do
    Application.get_env(:reactive_proxy, :storage_paths, [])
    |> Keyword.get(:body_storage_dir, "/tmp/proxy_data/body_storage")
  end

  @doc """
  Lists all week directories for a tenant.

  Returns a list of `{year, week}` tuples for directories that exist.
  """
  @spec list_tenant_weeks(String.t()) :: [{integer(), integer()}]
  def list_tenant_weeks(tenant_id) when is_binary(tenant_id) do
    storage_dir = get_storage_dir()
    # HTTP exchange files are stored in {storage_dir}/{tenant_id}/http/{year}w{week}/
    http_path = Path.join([storage_dir, tenant_id, "http"])

    if File.exists?(http_path) do
      http_path
      |> File.ls!()
      |> Enum.filter(&week_dir?/1)
      |> Enum.map(&parse_week_dir/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.sort(:desc)
    else
      []
    end
  end

  @doc """
  Lists all period directories for a tenant (day, week, and month).

  Returns a list of Period structs for directories that exist.
  """
  @spec list_tenant_periods(String.t()) :: [Period.t()]
  def list_tenant_periods(tenant_id) when is_binary(tenant_id) do
    storage_dir = get_storage_dir()
    http_path = Path.join([storage_dir, tenant_id, "http"])

    if File.exists?(http_path) do
      http_path
      |> File.ls!()
      |> Enum.map(&Period.parse_suffix/1)
      |> Enum.filter(&match?({:ok, _}, &1))
      |> Enum.map(fn {:ok, period} -> period end)
      |> Enum.sort_by(& &1.start_date, :desc)
    else
      []
    end
  end

  @doc """
  Returns the full path for a record's body file.

  ## Examples

      iex> FileCleanup.record_path("tenant-id", 2025, 48, "record-id", "json")
      "{storage_dir}/tenant-id/http/2025w48/record-id/body.json"
  """
  @spec record_path(String.t(), integer(), integer(), String.t(), String.t()) :: String.t()
  def record_path(tenant_id, year, week, record_id, extension) do
    storage_dir = get_storage_dir()

    Path.join([
      storage_dir,
      Naming.week_storage_path(tenant_id, year, week),
      record_id,
      "body.#{extension}"
    ])
  end

  # Private helpers

  defp week_dir?(name) do
    Regex.match?(~r/^\d{4}w\d{2}$/, name)
  end

  defp parse_week_dir(name) do
    case Regex.run(~r/^(\d{4})w(\d{2})$/, name) do
      [_, year_str, week_str] ->
        {String.to_integer(year_str), String.to_integer(week_str)}

      _ ->
        nil
    end
  end
end
