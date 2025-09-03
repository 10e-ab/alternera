#!/usr/bin/env elixir

# Test the new MCP filter features
IO.puts("Testing new MCP filter features...")

# Example usage of the updated filters
test_cases = [
  %{
    name: "Filter by specific request ID",
    filters: %{
      request_id: "some-uuid-here",
      limit: 1
    }
  },
  %{
    name: "Filter by date range (last 24 hours)",
    filters: %{
      date_from: DateTime.add(DateTime.utc_now(), -86400, :second) |> DateTime.to_iso8601(),
      date_to: DateTime.utc_now() |> DateTime.to_iso8601(),
      limit: 10
    }
  },
  %{
    name: "Combined filters - date range + status + method",
    filters: %{
      date_from: DateTime.add(DateTime.utc_now(), -3600, :second) |> DateTime.to_iso8601(),
      methods: ["GET", "POST"],
      status: "2xx",
      limit: 5
    }
  },
  %{
    name: "Full-text search with 'all' filter",
    filters: %{
      all: "api | test | example",
      limit: 10
    }
  },
  %{
    name: "Headers and body search in both request and response",
    filters: %{
      headers_contain: "content-type | authorization",
      body_contains: "error | success",
      limit: 5
    }
  }
]

IO.puts("\nExample filter configurations:\n")

Enum.each(test_cases, fn test ->
  IO.puts("#{test.name}:")
  IO.puts("  Filters: #{inspect(test.filters, pretty: true)}")
  IO.puts("")
end)

IO.puts("""
To use these filters with the MCP server:

1. Via Elixir code:
   result = ReactiveProxy.Mcp.ProxyTools.get_proxy_requests!(
     %{
       request_id: "specific-id",
       date_from: "2024-01-01T00:00:00Z",
       date_to: "2024-01-02T00:00:00Z",
       methods: ["GET"],
       status: "200",
       url_contains: "api",
       all: "search term",
       limit: 10
     },
     actor: :system,
     authorize?: false
   )

2. Via MCP JSON-RPC:
   {
     "jsonrpc": "2.0",
     "method": "tools/call",
     "params": {
       "name": "get_proxy_requests",
       "arguments": {
         "request_id": "specific-id",
         "date_from": "2024-01-01T00:00:00Z",
         "date_to": "2024-01-02T00:00:00Z",
         "methods": ["GET", "POST"],
         "status": "2xx",
         "url_contains": "example.com",
         "headers_contain": "content-type",
         "body_contains": "test",
         "response_time_min": 100,
         "response_time_max": 5000,
         "request_body_size": ">1KB",
         "response_body_size": "<100KB",
         "all": "api | test",
         "limit": 50
       }
     },
     "id": 1
   }

Available filters:
- request_id: Filter by exact request ID
- date_from/date_to: Date range in ISO 8601 format
- methods: Array of HTTP methods
- status: Status code or range (200, 2xx, 4xx, etc.)
- url_contains: URL substring search
- query_params_contain: Query parameter search
- headers_contain: Headers search (request and response)
- body_contains: Body content search (request and response)
- response_time_min/max: Response time range in milliseconds
- request_body_size: Request body size filter (e.g., ">1KB", "<1MB")
- response_body_size: Response body size filter
- all: Full-text search across all fields
- limit: Maximum results (default 100, max 1000)
""")
