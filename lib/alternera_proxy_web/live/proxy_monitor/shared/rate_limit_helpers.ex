defmodule AlterneraProxyWeb.ProxyMonitor.Shared.RateLimitHelpers do
  @moduledoc """
  Rate limit stats loading helpers for ProxyMonitor.
  """

  alias AlterneraProxy.RateLimiting.RateLimitChecker
  alias AlterneraProxy.RateLimiting.RateLimitManager

  @doc """
  Load rate limit stats for tenant.
  Returns a map with http/websocket stats and modes.
  """
  def load_rate_limit_stats(nil) do
    %{http: %{}, websocket: %{}, http_mode: :recording, websocket_mode: :recording}
  end

  def load_rate_limit_stats(tenant_id) do
    %{
      http: RateLimitChecker.get_current_stats(tenant_id, :http),
      websocket: RateLimitChecker.get_current_stats(tenant_id, :websocket),
      http_mode: RateLimitManager.get_mode(tenant_id, :http),
      websocket_mode: RateLimitManager.get_mode(tenant_id, :websocket)
    }
  end

  @doc """
  Update rate limit stats from StreamBuffer message data.
  Returns updated stats map.
  """
  def update_stats(current_stats, data) do
    case data.traffic_type do
      :http ->
        %{
          current_stats
          | http: data.counters,
            http_mode: data.mode
        }

      :websocket ->
        %{
          current_stats
          | websocket: data.counters,
            websocket_mode: data.mode
        }
    end
  end
end
