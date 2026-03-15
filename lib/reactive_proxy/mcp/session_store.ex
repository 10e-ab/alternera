defmodule ReactiveProxy.Mcp.SessionStore do
  # Sessions expire after 4 hours
  @ttl_hours 4
  @ttl_seconds @ttl_hours * 3_600

  # Reject new sessions once the table reaches this size
  @max_sessions 10_000

  @moduledoc """
  ETS-backed store for MCP session state.
  Tracks the active tenant per session across multiple HTTP requests.

  Sessions expire after #{@ttl_hours} hours of inactivity (lazy eviction on read).
  The table is bounded to #{@max_sessions} entries to prevent unbounded growth
  from arbitrary client-controlled MCP-Session-ID header values.
  """

  require Logger

  @table :mcp_session_store

  @doc "Initialize the ETS table. Called during application startup."
  def init do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ok
  end

  @doc "Get the active tenant for a session. Returns {:ok, tenant_id} or {:error, :not_found}."
  def get_tenant(nil), do: {:error, :not_found}

  def get_tenant(session_id) do
    case :ets.lookup(@table, session_id) do
      [{^session_id, tenant_id, inserted_at}] ->
        if System.monotonic_time(:second) - inserted_at > @ttl_seconds do
          :ets.delete(@table, session_id)
          {:error, :not_found}
        else
          {:ok, tenant_id}
        end

      [] ->
        {:error, :not_found}
    end
  end

  @doc "Set the active tenant for a session."
  def set_tenant(nil, _tenant_id), do: :ok

  def set_tenant(session_id, tenant_id) do
    if :ets.info(@table, :size) >= @max_sessions do
      Logger.warning(
        "MCP SessionStore at capacity (#{@max_sessions} sessions) — rejecting session #{inspect(session_id)}"
      )
    else
      :ets.insert(@table, {session_id, tenant_id, System.monotonic_time(:second)})
    end

    :ok
  end

  @doc "Delete a session entry."
  def delete(nil), do: :ok

  def delete(session_id) do
    :ets.delete(@table, session_id)
    :ok
  end
end
