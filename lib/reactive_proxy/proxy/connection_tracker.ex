defmodule ReactiveProxy.Proxy.ConnectionTracker do
  @moduledoc """
  Tracks active proxy connections with last activity timestamps and connection types.

  ETS table structure: {conn_id, pid, last_activity, conn_type}

  Connection types:
  - :pending - Initial state before protocol detection
  - :http - Plain HTTP connection
  - :https - HTTPS/TLS connection
  - :http2 - HTTP/2 connection
  - :websocket - WebSocket connection
  """

  require Logger

  alias ReactiveProxy.Settings.Defaults

  @table :proxy_connections
  defp idle_timeout_seconds,
    do: Defaults.monitoring(:connection_idle_timeout_s, 300)

  @type conn_type :: :pending | :http | :https | :http2 | :websocket

  @doc """
  Creates the ETS table for connection tracking.
  Called once during HttpProxyServer initialization.
  """
  @spec init_table() :: :ok
  def init_table do
    :ets.new(@table, [:named_table, :public, :set, {:write_concurrency, true}])
    :ok
  end

  @doc """
  Registers a new connection with :pending type.
  """
  @spec register(term(), pid()) :: true
  def register(conn_id, pid) do
    if table_exists?() do
      :ets.insert(@table, {conn_id, pid, :os.system_time(:second), :pending})
    else
      true
    end
  end

  @doc """
  Updates the connection type after protocol detection.
  Also refreshes the last activity timestamp.
  """
  @spec set_type(term(), conn_type()) :: true
  def set_type(conn_id, conn_type) do
    if table_exists?() do
      now = :os.system_time(:second)

      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, _last_activity, _old_type}] ->
          :ets.insert(@table, {conn_id, pid, now, conn_type})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Updates the last activity timestamp for a connection.
  Call this after completing a request/response cycle or WebSocket message.
  """
  @spec touch(term()) :: true
  def touch(conn_id) do
    if table_exists?() do
      now = :os.system_time(:second)

      case :ets.lookup(@table, conn_id) do
        [{^conn_id, pid, _last_activity, conn_type}] ->
          :ets.insert(@table, {conn_id, pid, now, conn_type})

        [] ->
          # Connection already cleaned up, ignore
          true
      end
    else
      true
    end
  end

  @doc """
  Unregisters a connection when it closes.
  """
  @spec unregister(term()) :: true
  def unregister(conn_id) do
    if table_exists?() do
      :ets.delete(@table, conn_id)
    else
      true
    end
  end

  @doc """
  Cleans up connections associated with a dead process.
  """
  @spec cleanup_by_pid(pid()) :: true
  def cleanup_by_pid(pid) do
    if table_exists?() do
      :ets.match_delete(@table, {:_, pid, :_, :_})
    else
      true
    end
  end

  @doc """
  Returns the current connection count.
  """
  @spec count() :: non_neg_integer()
  def count do
    case :ets.info(@table, :size) do
      :undefined -> 0
      count -> count
    end
  end

  @doc """
  Checks if the table exists.
  """
  @spec table_exists?() :: boolean()
  def table_exists? do
    :ets.info(@table, :size) != :undefined
  end

  @doc """
  Cleans up stale (idle) connections.
  Only kills connections that have been idle for longer than the timeout.
  """
  @spec cleanup_stale() :: :ok
  def cleanup_stale do
    if table_exists?() do
      now = :os.system_time(:second)
      stale_threshold = now - idle_timeout_seconds()

      # Select connections where last_activity < stale_threshold
      stale =
        :ets.select(@table, [
          {
            {:"$1", :"$2", :"$3", :"$4"},
            [{:<, :"$3", stale_threshold}],
            [{{:"$1", :"$2", :"$4"}}]
          }
        ])

      Enum.each(stale, fn {conn_id, pid, conn_type} ->
        if Process.alive?(pid) do
          type_str = format_conn_type(conn_type)

          Logger.warning(
            "Killing stale #{type_str} connection #{conn_id} (idle for >#{idle_timeout_seconds()}s)"
          )

          Process.exit(pid, :timeout)
        end

        :ets.delete(@table, conn_id)
      end)

      if stale != [] do
        Logger.info("Cleaned up #{length(stale)} stale connections")
      end

      :ok
    else
      Logger.debug("Connection tracking table not initialized")
      :ok
    end
  end

  @doc """
  Gets info about a specific connection.
  """
  @spec get_info(term()) ::
          {:ok, %{pid: pid(), last_activity: integer(), conn_type: conn_type()}} | :not_found
  def get_info(conn_id) do
    case :ets.lookup(@table, conn_id) do
      [{^conn_id, pid, last_activity, conn_type}] ->
        {:ok, %{pid: pid, last_activity: last_activity, conn_type: conn_type}}

      [] ->
        :not_found
    end
  end

  # Private functions

  defp format_conn_type(:pending), do: "pending"
  defp format_conn_type(:http), do: "HTTP"
  defp format_conn_type(:https), do: "HTTPS"
  defp format_conn_type(:http2), do: "HTTP/2"
  defp format_conn_type(:websocket), do: "WebSocket"
  defp format_conn_type(other), do: inspect(other)
end
