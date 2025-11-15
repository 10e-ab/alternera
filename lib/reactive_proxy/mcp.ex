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

    tool :get_http_exchange_body, ReactiveProxy.Mcp.ProxyTools, :get_http_exchange_body do
      description """
      Download the full body content for a specific HTTP exchange.

      This tool retrieves the complete request or response body for a given exchange ID.
      Use the search_http_proxy_logs tool first to find exchanges and check if full body
      content is available (body_info.full_body_available).

      Parameters:
      - exchange_id: UUID of the HTTP exchange
      - body_type: Either "request" or "response"

      Returns:
      - content: The full body content (text or Base64-encoded binary)
      - encoding: "text" or "base64"
      - content_type: MIME type
      - size: Original size in bytes
      - returned_size: Size of content returned (may be less if truncated to fit MCP limits)
      - is_truncated: Whether content was truncated
      - storage_type: How the body is stored (inline_text, inline_binary, or file)

      Note: Due to MCP protocol limits, responses are capped at ~1MB. For larger bodies,
      only a truncated version will be returned with a clear truncation indicator.
      """
    end
  end

  resources do
    resource ReactiveProxy.Mcp.ProxyTools
  end
end
