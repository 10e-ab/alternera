defmodule ReactiveProxy.Mcp.SessionStore do
  @moduledoc """
  ETS-backed store for MCP session state.
  Tracks the active tenant per session across multiple HTTP requests.
  """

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
      [{^session_id, tenant_id}] -> {:ok, tenant_id}
      [] -> {:error, :not_found}
    end
  end

  @doc "Set the active tenant for a session."
  def set_tenant(nil, _tenant_id), do: :ok

  def set_tenant(session_id, tenant_id) do
    :ets.insert(@table, {session_id, tenant_id})
    :ok
  end

  @doc "Delete a session entry."
  def delete(nil), do: :ok

  def delete(session_id) do
    :ets.delete(@table, session_id)
    :ok
  end
end
