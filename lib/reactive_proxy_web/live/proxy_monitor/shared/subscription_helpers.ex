defmodule ReactiveProxyWeb.ProxyMonitor.Shared.SubscriptionHelpers do
  @moduledoc """
  Stream subscription and routing helpers for ProxyMonitor.
  """

  require Logger

  # Cache ETS table name for tenant stream atoms
  @cache_table :tenant_stream_atom_cache

  # Base stream types that can be tenant-scoped
  @base_stream_types ~w(
    http_exchanges
    websocket_sessions
    websocket_messages
    certificate_errors
    rule_executions
    passthrough_stats
    rate_limit_stats
  )a

  @doc """
  Returns the base stream types for a given tab.
  """
  def base_streams_for_tab(tab) do
    case tab do
      "recorded" ->
        [:http_exchanges]

      "websocket" ->
        [:websocket_messages]

      "websocket_messages" ->
        [:websocket_messages]

      "ssl_errors" ->
        [:certificate_errors]

      "applied_rules" ->
        [:rule_executions]

      "passthrough" ->
        [:passthrough_stats]

      _ ->
        Logger.warning("[ProxyMonitor] Unknown tab '#{tab}', not subscribing to any streams")
        []
    end
  end

  @doc """
  Converts base stream types to tenant-specific stream atoms.
  Uses cached atoms to avoid repeated String.to_atom calls.
  """
  def tenant_streams(base_streams, tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    Enum.map(base_streams, fn base ->
      get_cached_stream_atom(base, tenant_id_str)
    end)
  end

  @doc """
  Builds tenant-specific streams for a tab.
  Combines base_streams_for_tab and tenant_streams.
  """
  def streams_for_tab(tab, tenant_id) do
    tab
    |> base_streams_for_tab()
    |> tenant_streams(tenant_id)
  end

  @doc """
  Returns all tenant-specific streams for subscription.
  Uses cached atoms to avoid repeated String.to_atom calls.
  """
  def all_tenant_streams(tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    Enum.map(@base_stream_types, fn base ->
      get_cached_stream_atom(base, tenant_id_str)
    end)
  end

  @doc """
  Extracts base stream type from tenant-specific stream type.
  E.g., :http_exchanges_tenant_abc123 -> :http_exchanges
  Uses cached base atoms.
  """
  def extract_base_stream_type(stream_type) when is_atom(stream_type) do
    stream_str = Atom.to_string(stream_type)

    case String.split(stream_str, "_tenant_") do
      [base | _] -> get_cached_base_atom(base)
      _ -> stream_type
    end
  end

  @doc """
  Normalizes tenant_id to string format.
  """
  def normalize_tenant_id(nil), do: nil
  def normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  def normalize_tenant_id(str) when is_binary(str), do: str

  # Gets a cached tenant-specific stream atom, creating and caching if needed
  defp get_cached_stream_atom(base, tenant_id_str) when is_atom(base) do
    get_cached_stream_atom(Atom.to_string(base), tenant_id_str)
  end

  defp get_cached_stream_atom(base, tenant_id_str) when is_binary(base) do
    cache_key = {base, tenant_id_str}

    case lookup_cache(cache_key) do
      {:ok, atom} ->
        atom

      :miss ->
        atom = String.to_atom("#{base}_tenant_#{tenant_id_str}")
        store_cache(cache_key, atom)
        atom
    end
  end

  # Gets a cached base stream atom
  defp get_cached_base_atom(base_str) when is_binary(base_str) do
    cache_key = {:base, base_str}

    case lookup_cache(cache_key) do
      {:ok, atom} ->
        atom

      :miss ->
        atom = String.to_atom(base_str)
        store_cache(cache_key, atom)
        atom
    end
  end

  # ETS cache operations with lazy initialization
  defp lookup_cache(key) do
    case :ets.whereis(@cache_table) do
      :undefined ->
        :miss

      _tid ->
        case :ets.lookup(@cache_table, key) do
          [{^key, atom}] -> {:ok, atom}
          [] -> :miss
        end
    end
  end

  defp store_cache(key, atom) do
    ensure_cache_table()
    :ets.insert(@cache_table, {key, atom})
  end

  defp ensure_cache_table do
    case :ets.whereis(@cache_table) do
      :undefined ->
        # Use try/catch to handle race condition where another process creates the table
        try do
          :ets.new(@cache_table, [:named_table, :public, :set, {:read_concurrency, true}])
        rescue
          ArgumentError -> :ok
        end

      _tid ->
        :ok
    end
  end
end
