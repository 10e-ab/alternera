defmodule ReactiveProxyWeb.ProxyMonitor.Shared.SubscriptionHelpers do
  @moduledoc """
  Stream subscription and routing helpers for ProxyMonitor.

  Delegates to `ReactiveProxy.StreamTypes` for stream atom generation.
  """

  alias ReactiveProxy.StreamTypes

  @doc """
  Returns the base stream types for a given tab.
  """
  defdelegate base_streams_for_tab(tab), to: StreamTypes

  @doc """
  Converts base stream types to tenant-specific stream atoms.
  """
  def tenant_streams(base_streams, tenant_id) do
    tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)

    Enum.map(base_streams, fn base ->
      stream_for_base(base, tenant_id_str)
    end)
  end

  @doc """
  Builds tenant-specific streams for a tab.
  Combines base_streams_for_tab and tenant_streams.
  """
  defdelegate streams_for_tab(tab, tenant_id), to: StreamTypes

  @doc """
  Returns all tenant-specific streams for subscription.
  """
  defdelegate all_tenant_streams(tenant_id), to: StreamTypes, as: :all_streams

  @doc """
  Extracts base stream type from tenant-specific stream type.
  E.g., :http_exchanges_tenant_abc123 -> :http_exchanges
  """
  defdelegate extract_base_stream_type(stream_type), to: StreamTypes, as: :extract_base_type

  @doc """
  Normalizes tenant_id to string format.
  """
  defdelegate normalize_tenant_id(tenant_id), to: StreamTypes

  # Private helper to map base type to stream function
  defp stream_for_base(:http_exchanges, tenant_id), do: StreamTypes.http_exchanges(tenant_id)

  defp stream_for_base(:websocket_sessions, tenant_id),
    do: StreamTypes.websocket_sessions(tenant_id)

  defp stream_for_base(:websocket_messages, tenant_id),
    do: StreamTypes.websocket_messages(tenant_id)

  defp stream_for_base(:certificate_errors, tenant_id),
    do: StreamTypes.certificate_errors(tenant_id)

  defp stream_for_base(:rule_executions, tenant_id), do: StreamTypes.rule_executions(tenant_id)

  defp stream_for_base(:passthrough_stats, tenant_id),
    do: StreamTypes.passthrough_stats(tenant_id)

  defp stream_for_base(:rate_limit_stats, tenant_id), do: StreamTypes.rate_limit_stats(tenant_id)

  defp stream_for_base(:metrics_snapshots, tenant_id),
    do: StreamTypes.metrics_snapshots(tenant_id)

  defp stream_for_base(:pool_stats, tenant_id),
    do: StreamTypes.pool_stats(tenant_id)

  defp stream_for_base(:inbound_connections, tenant_id),
    do: StreamTypes.inbound_connections(tenant_id)

  defp stream_for_base(:outbound_connections, tenant_id),
    do: StreamTypes.outbound_connections(tenant_id)
end
