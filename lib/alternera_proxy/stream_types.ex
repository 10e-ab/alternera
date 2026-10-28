defmodule AlterneraProxy.StreamTypes do
  @moduledoc """
  Centralized tenant-specific stream type atom generation.

  This module provides a single source of truth for creating stream type atoms
  used by StreamBuffer for tenant-specific message routing.

  ## Usage

  Producers normalize tenant_id once, then use for both stream and metadata:

      tenant_id_str = StreamTypes.normalize_tenant_id(tenant_id)
      stream_type = StreamTypes.http_exchanges(tenant_id_str)
      StreamBuffer.add_message(stream_type, msg, %{tenant_id: tenant_id_str})

  Consumers use these for subscribing:

      streams = StreamTypes.all_streams(tenant_id)
      StreamBuffer.subscribe(streams, self())
  """

  @base_stream_types ~w(
    http_exchanges
    websocket_sessions
    websocket_messages
    certificate_errors
    pipeline_executions
    test_executions
    passthrough_stats
    rate_limit_stats
    metrics_snapshots
    pool_stats
    inbound_connections
    outbound_connections
  )a

  # Stream type functions - expect normalized string tenant_id

  @doc "Returns the http_exchanges stream atom for a tenant."
  def http_exchanges(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("http_exchanges_tenant_#{tenant_id_str}")
  end

  @doc "Returns the websocket_sessions stream atom for a tenant."
  def websocket_sessions(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("websocket_sessions_tenant_#{tenant_id_str}")
  end

  @doc "Returns the websocket_messages stream atom for a tenant."
  def websocket_messages(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("websocket_messages_tenant_#{tenant_id_str}")
  end

  @doc "Returns the certificate_errors stream atom for a tenant."
  def certificate_errors(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("certificate_errors_tenant_#{tenant_id_str}")
  end

  @doc "Returns the pipeline_executions stream atom for a tenant."
  def pipeline_executions(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("pipeline_executions_tenant_#{tenant_id_str}")
  end

  @doc "Returns the test_executions stream atom for a tenant."
  def test_executions(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("test_executions_tenant_#{tenant_id_str}")
  end

  @doc "Returns the passthrough_stats stream atom for a tenant."
  def passthrough_stats(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("passthrough_stats_tenant_#{tenant_id_str}")
  end

  @doc "Returns the rate_limit_stats stream atom for a tenant."
  def rate_limit_stats(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("rate_limit_stats_tenant_#{tenant_id_str}")
  end

  @doc "Returns the metrics_snapshots stream atom for a tenant."
  def metrics_snapshots(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("metrics_snapshots_tenant_#{tenant_id_str}")
  end

  @doc "Returns the pool_stats stream atom for a tenant."
  def pool_stats(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("pool_stats_tenant_#{tenant_id_str}")
  end

  @doc "Returns the inbound_connections stream atom for a tenant."
  def inbound_connections(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("inbound_connections_tenant_#{tenant_id_str}")
  end

  @doc "Returns the outbound_connections stream atom for a tenant."
  def outbound_connections(tenant_id_str) when is_binary(tenant_id_str) do
    String.to_atom("outbound_connections_tenant_#{tenant_id_str}")
  end

  # Utility functions

  @doc """
  Returns all stream atoms for a tenant.
  Accepts raw tenant_id (binary UUID or string) and normalizes internally.
  """
  def all_streams(tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    Enum.map(@base_stream_types, fn base ->
      stream_for_base(base, tenant_id_str)
    end)
  end

  @doc """
  Returns stream atoms for a specific tab.
  Accepts raw tenant_id (binary UUID or string) and normalizes internally.
  """
  def streams_for_tab(tab, tenant_id) do
    tenant_id_str = normalize_tenant_id(tenant_id)

    tab
    |> base_streams_for_tab()
    |> Enum.map(&stream_for_base(&1, tenant_id_str))
  end

  @doc """
  Returns the base stream types for a given tab.
  """
  def base_streams_for_tab(tab) do
    case tab do
      "http" -> [:http_exchanges, :rate_limit_stats]
      # The Sessions tab renders sessions. It used to activate the messages
      # stream instead, which the monitor ignores on this tab, so StreamBuffer
      # never delivered a session and the tab never updated live.
      "websocket" -> [:websocket_sessions]
      "websocket_messages" -> [:websocket_messages]
      "ssl_errors" -> [:certificate_errors]
      "passthrough" -> [:passthrough_stats]
      "metrics" -> [:metrics_snapshots, :pool_stats]
      "connections" -> [:inbound_connections, :outbound_connections]
      _ -> []
    end
  end

  @doc """
  Extracts base stream type from tenant-specific stream atom.

  ## Examples

      iex> extract_base_type(:http_exchanges_tenant_abc123)
      :http_exchanges
  """
  def extract_base_type(stream_atom) when is_atom(stream_atom) do
    stream_atom
    |> Atom.to_string()
    |> String.split("_tenant_")
    |> List.first()
    |> String.to_atom()
  end

  @doc """
  Normalizes tenant_id to string format.

  Handles both binary UUID (16 bytes) and string UUID formats.
  """
  def normalize_tenant_id(nil), do: nil
  def normalize_tenant_id(<<_::128>> = binary_uuid), do: Ecto.UUID.cast!(binary_uuid)
  def normalize_tenant_id(str) when is_binary(str), do: str

  # Private helpers

  defp stream_for_base(:http_exchanges, tenant_id_str), do: http_exchanges(tenant_id_str)
  defp stream_for_base(:websocket_sessions, tenant_id_str), do: websocket_sessions(tenant_id_str)
  defp stream_for_base(:websocket_messages, tenant_id_str), do: websocket_messages(tenant_id_str)
  defp stream_for_base(:certificate_errors, tenant_id_str), do: certificate_errors(tenant_id_str)

  defp stream_for_base(:pipeline_executions, tenant_id_str),
    do: pipeline_executions(tenant_id_str)

  defp stream_for_base(:test_executions, tenant_id_str), do: test_executions(tenant_id_str)
  defp stream_for_base(:passthrough_stats, tenant_id_str), do: passthrough_stats(tenant_id_str)
  defp stream_for_base(:rate_limit_stats, tenant_id_str), do: rate_limit_stats(tenant_id_str)
  defp stream_for_base(:metrics_snapshots, tenant_id_str), do: metrics_snapshots(tenant_id_str)
  defp stream_for_base(:pool_stats, tenant_id_str), do: pool_stats(tenant_id_str)

  defp stream_for_base(:inbound_connections, tenant_id_str),
    do: inbound_connections(tenant_id_str)

  defp stream_for_base(:outbound_connections, tenant_id_str),
    do: outbound_connections(tenant_id_str)
end
