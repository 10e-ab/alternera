defmodule ReactiveProxyWeb.ProxyMonitor.Shared.SubscriptionHelpers do
  @moduledoc """
  Stream subscription and routing helpers for ProxyMonitor.
  """

  require Logger

  @doc """
  Returns the base stream types for a given tab.
  """
  def base_streams_for_tab(tab) do
    case tab do
      "recorded" ->
        ["http_exchanges"]

      "websocket" ->
        ["websocket_messages"]

      "websocket_messages" ->
        ["websocket_messages"]

      "ssl_errors" ->
        ["certificate_errors"]

      "applied_rules" ->
        ["rule_executions"]

      "passthrough" ->
        ["passthrough_stats"]

      _ ->
        Logger.warning("[ProxyMonitor] Unknown tab '#{tab}', not subscribing to any streams")
        []
    end
  end

  @doc """
  Converts base stream types to tenant-specific stream atoms.
  """
  def tenant_streams(base_streams, tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    Enum.map(base_streams, fn base ->
      String.to_atom("#{base}_tenant_#{tenant_id_str}")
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
  """
  def all_tenant_streams(tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    [
      String.to_atom("http_exchanges_tenant_#{tenant_id_str}"),
      String.to_atom("websocket_sessions_tenant_#{tenant_id_str}"),
      String.to_atom("websocket_messages_tenant_#{tenant_id_str}"),
      String.to_atom("certificate_errors_tenant_#{tenant_id_str}"),
      String.to_atom("rule_executions_tenant_#{tenant_id_str}"),
      String.to_atom("passthrough_stats_tenant_#{tenant_id_str}"),
      String.to_atom("rate_limit_stats_tenant_#{tenant_id_str}")
    ]
  end

  @doc """
  Extracts base stream type from tenant-specific stream type.
  E.g., :http_exchanges_tenant_abc123 -> :http_exchanges
  """
  def extract_base_stream_type(stream_type) when is_atom(stream_type) do
    stream_type
    |> Atom.to_string()
    |> String.split("_tenant_")
    |> List.first()
    |> String.to_atom()
  end

  @doc """
  Normalizes tenant_id to string format.
  """
  def normalize_tenant_id(nil), do: nil
  def normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  def normalize_tenant_id(str) when is_binary(str), do: str
end
