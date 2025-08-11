defmodule AliveProxy.Mcp do
  @moduledoc """
  MCP Domain for AliveProxy tools
  """

  use Ash.Domain,
    extensions: [AshAi],
    validate_config_inclusion?: false

  tools do
    tool :get_proxy_requests, AliveProxy.Mcp.ProxyTools, :get_proxy_requests do
      description """
      Get recent proxy requests and responses with advanced filtering.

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
    resource AliveProxy.Mcp.ProxyTools
  end
end
