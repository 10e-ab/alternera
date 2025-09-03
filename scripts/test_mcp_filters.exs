#!/usr/bin/env elixir

# Test MCP proxy tools with updated filter logic
IO.puts("Testing MCP Proxy Tools with updated filters...")

# Start required applications
{:ok, _} = Application.ensure_all_started(:reactive_proxy)

# Test different filter combinations
test_cases = [
  %{
    name: "Test URL filter with ilike",
    args: %{
      url_contains: "example",
      limit: 5
    }
  },
  %{
    name: "Test status filter with exists",
    args: %{
      status: "200",
      limit: 5
    }
  },
  %{
    name: "Test status range filter",
    args: %{
      status: "4xx",
      limit: 5
    }
  },
  %{
    name: "Test headers filter (request and response)",
    args: %{
      headers_contain: "content-type",
      limit: 5
    }
  },
  %{
    name: "Test body filter (request and response)",
    args: %{
      body_contains: "test",
      limit: 5
    }
  },
  %{
    name: "Test response time filter",
    args: %{
      response_time_min: 100,
      response_time_max: 5000,
      limit: 5
    }
  },
  %{
    name: "Test body size filter",
    args: %{
      request_body_size: ">1KB",
      response_body_size: "<100KB",
      limit: 5
    }
  },
  %{
    name: "Test 'all' filter with full-text search",
    args: %{
      all: "api | test",
      limit: 5
    }
  },
  %{
    name: "Test combined filters",
    args: %{
      methods: ["GET", "POST"],
      status: "2xx",
      url_contains: "api",
      limit: 10
    }
  }
]

Enum.each(test_cases, fn test_case ->
  IO.puts("\n#{test_case.name}")
  IO.puts("Args: #{inspect(test_case.args)}")

  try do
    result =
      ReactiveProxy.Mcp.ProxyTools.get_proxy_requests!(test_case.args,
        actor: :system,
        authorize?: false
      )

    IO.puts("✓ Success - Found #{result.count} results")

    if result.count > 0 do
      first_request = List.first(result.requests)
      IO.puts("  First result: #{first_request.method} #{first_request.url}")

      if first_request[:response] do
        IO.puts("  Response status: #{first_request.response.status_code}")
      end
    end
  rescue
    e ->
      IO.puts("✗ Error: #{Exception.message(e)}")
      IO.inspect(e, label: "Exception")
  end
end)

IO.puts("\n✅ All filter tests completed!")
