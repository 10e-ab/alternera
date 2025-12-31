defmodule ReactiveProxy.Proxy.ProtocolTrackingEnhancement do
  @moduledoc """
  Enhancements for tracking HTTP protocol versions (HTTP/1.1 vs HTTP/2) in exchanges.
  This module provides functions to enhance existing recording with protocol information.
  """

  require Logger

  @doc """
  Adds protocol version information to prepared request data.
  """
  def add_protocol_to_request(prepared_request, protocol_info) do
    Map.merge(prepared_request, %{
      protocol_version: protocol_info[:version] || detect_protocol_version(protocol_info),
      protocol_negotiated: protocol_info[:negotiated] || false,
      alpn_protocol: protocol_info[:alpn_protocol],
      upgrade_method: protocol_info[:upgrade_method],
      http2_stream_id: protocol_info[:stream_id],
      http2_multiplexed: protocol_info[:multiplexed] || false
    })
  end

  @doc """
  Adds protocol statistics to response data.
  """
  def add_protocol_to_response(response, protocol_stats) do
    Map.merge(response, %{
      protocol_version: protocol_stats[:version] || "HTTP/1.1",
      http2_streams_active: protocol_stats[:streams_active],
      http2_window_updates: protocol_stats[:window_updates],
      http2_settings_exchanged: protocol_stats[:settings_exchanged] || false,
      connection_reused: protocol_stats[:connection_reused] || false
    })
  end

  @doc """
  Tracks protocol usage statistics for monitoring.
  """
  def track_protocol_stats(protocol, host, success?) do
    # Update ETS table with protocol statistics
    key = {host, protocol}

    case :ets.lookup(:protocol_stats, key) do
      [{^key, stats}] ->
        updated_stats = update_stats(stats, success?)
        :ets.insert(:protocol_stats, {key, updated_stats})

      [] ->
        new_stats = %{
          protocol: protocol,
          host: host,
          total_requests: 1,
          successful: if(success?, do: 1, else: 0),
          failed: if(success?, do: 0, else: 1),
          last_used: DateTime.utc_now()
        }

        :ets.insert(:protocol_stats, {key, new_stats})
    end
  rescue
    ArgumentError ->
      # Create table if it doesn't exist
      :ets.new(:protocol_stats, [:set, :public, :named_table])
      track_protocol_stats(protocol, host, success?)
  end

  @doc """
  Gets aggregated protocol statistics for monitoring dashboard.
  """
  def get_protocol_statistics do
    # Check if table exists first to avoid rescue overhead
    if not ets_table_exists?(:protocol_stats) do
      %{}
    else
      do_get_protocol_statistics()
    end
  rescue
    _ -> %{}
  end

  defp do_get_protocol_statistics do
    # Use ets.foldl to aggregate without loading all entries into memory
    aggregated =
      :ets.foldl(
        fn {{_host, protocol}, host_stats}, acc ->
          proto_key = protocol_to_string(protocol)

          current =
            Map.get(acc, proto_key, %{
              total_requests: 0,
              successful: 0,
              failed: 0,
              unique_hosts: 0,
              hosts: MapSet.new()
            })

          updated = %{
            total_requests: current.total_requests + host_stats.total_requests,
            successful: current.successful + host_stats.successful,
            failed: current.failed + host_stats.failed,
            unique_hosts: current.unique_hosts + 1,
            hosts: MapSet.put(current.hosts, host_stats.host)
          }

          Map.put(acc, proto_key, updated)
        end,
        %{},
        :protocol_stats
      )

    # Add percentages and convert MapSets to lists
    total_all =
      aggregated
      |> Map.values()
      |> Enum.map(& &1.total_requests)
      |> Enum.sum()

    if total_all > 0 do
      Enum.map(aggregated, fn {protocol, stats} ->
        percentage = Float.round(stats.total_requests * 100.0 / total_all, 1)

        {protocol,
         stats
         |> Map.put(:hosts, MapSet.to_list(stats.hosts))
         |> Map.merge(%{
           percentage: percentage,
           success_rate: calculate_success_rate(stats)
         })}
      end)
      |> Map.new()
    else
      %{}
    end
  end

  @doc """
  Determines if HTTP/2 should be attempted for a given host.
  """
  def should_use_http2?(host) do
    case get_host_protocol_history(host) do
      {:ok, history} ->
        # Use HTTP/2 if it succeeded recently
        history.last_http2_success &&
          DateTime.diff(DateTime.utc_now(), history.last_http2_success, :second) < 3600

      _ ->
        # Default to trying HTTP/2 for new hosts
        true
    end
  end

  @doc """
  Records protocol negotiation result for future reference.
  """
  def record_protocol_negotiation(host, protocol, success?, metadata \\ %{}) do
    key = {:protocol_history, host}

    history =
      case :ets.lookup(:protocol_cache, key) do
        [{^key, data}] -> data
        [] -> %{attempts: [], last_http2_success: nil, last_http1_fallback: nil}
      end

    attempt = %{
      protocol: protocol,
      success: success?,
      timestamp: DateTime.utc_now(),
      metadata: metadata
    }

    updated_history =
      history
      |> Map.update(:attempts, [attempt], fn attempts ->
        # Keep last 10 attempts
        [attempt | Enum.take(attempts, 9)]
      end)
      |> maybe_update_success_timestamp(protocol, success?)

    :ets.insert(:protocol_cache, {key, updated_history})
  rescue
    ArgumentError ->
      :ets.new(:protocol_cache, [:set, :public, :named_table])
      record_protocol_negotiation(host, protocol, success?, metadata)
  end

  # Private functions

  defp detect_protocol_version(protocol_info) do
    cond do
      protocol_info[:http2] == true -> "HTTP/2"
      protocol_info[:protocol] == :http2 -> "HTTP/2"
      protocol_info[:h2c] == true -> "HTTP/2"
      true -> "HTTP/1.1"
    end
  end

  defp update_stats(stats, success?) do
    %{
      stats
      | total_requests: stats.total_requests + 1,
        successful: stats.successful + if(success?, do: 1, else: 0),
        failed: stats.failed + if(success?, do: 0, else: 1),
        last_used: DateTime.utc_now()
    }
  end

  defp protocol_to_string(:http2), do: "HTTP/2"
  defp protocol_to_string(:http1), do: "HTTP/1.1"
  defp protocol_to_string("h2"), do: "HTTP/2"
  defp protocol_to_string("http/1.1"), do: "HTTP/1.1"
  defp protocol_to_string(other), do: to_string(other)

  defp calculate_success_rate(%{successful: successful, total_requests: total}) when total > 0 do
    Float.round(successful * 100.0 / total, 1)
  end

  defp calculate_success_rate(_), do: 0.0

  defp get_host_protocol_history(host) do
    key = {:protocol_history, host}

    case :ets.lookup(:protocol_cache, key) do
      [{^key, history}] -> {:ok, history}
      [] -> {:error, :no_history}
    end
  rescue
    _ -> {:error, :cache_error}
  end

  defp maybe_update_success_timestamp(history, :http2, true) do
    Map.put(history, :last_http2_success, DateTime.utc_now())
  end

  defp maybe_update_success_timestamp(history, :http1, true) do
    Map.put(history, :last_http1_fallback, DateTime.utc_now())
  end

  defp maybe_update_success_timestamp(history, _, _), do: history

  defp ets_table_exists?(table_name) do
    case :ets.whereis(table_name) do
      :undefined -> false
      _tid -> true
    end
  end
end
