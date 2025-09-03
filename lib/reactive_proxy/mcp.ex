defmodule ReactiveProxy.Mcp do
  @moduledoc """
  MCP Domain for ReactiveProxy tools
  """

  use Ash.Domain,
    extensions: [AshAi],
    validate_config_inclusion?: false

  tools do
    tool :search_http_proxy_logs, ReactiveProxy.Mcp.ProxyTools, :search_http_proxy_logs do
      description """
      Search HTTP proxy traffic logs with advanced filtering.

      Supports filtering by:
      - HTTP methods (array of strings like ["GET", "POST"])
      - Status codes (string like "200", "2xx", "4xx")
      - URL content (string, supports | for OR: "google|microsoft")
      - Query parameters (string, supports | for OR)
      - Headers content (string, supports | for OR)
      - Body content (string, supports | for OR)
      - Response time ranges (integers in milliseconds)
      - Body size filters (strings like ">100KB", "<1MB")
      """
    end
  end

  resources do
    resource ReactiveProxy.Mcp.ProxyTools
  end
end
