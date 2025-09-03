# Testing MCP Tool in IEx Console

## Start the console
```bash
iex -S mix
```

## In the IEx console, run these commands:

```elixir
# Alias the modules for easier access
alias ReactiveProxy.Mcp.ProxyTools
alias ReactiveProxy.Proxy.{ProxyRequest, ProxyResponse}

# Test 1: Get all recent requests
{:ok, results} = ProxyTools.get_proxy_requests(%{limit: 5}, %{})
IO.inspect(results, limit: :infinity, pretty: true)

# Test 2: Filter by HTTP method
{:ok, get_requests} = ProxyTools.get_proxy_requests(%{methods: ["GET"], limit: 10}, %{})
Enum.each(get_requests, &IO.puts("#{&1.method} #{&1.url}"))

# Test 3: Filter by URL pattern (OR search)
{:ok, api_requests} = ProxyTools.get_proxy_requests(%{url_contains: "api|graphql", limit: 10}, %{})
length(api_requests)

# Test 4: Filter by status code range
{:ok, success_requests} = ProxyTools.get_proxy_requests(%{status: "2xx", limit: 10}, %{})
Enum.map(success_requests, fn r -> r.response && r.response.status_code end)

# Test 5: Filter by response time
{:ok, slow_requests} = ProxyTools.get_proxy_requests(%{
  response_time_min: 500,
  response_time_max: 5000,
  limit: 10
}, %{})

# Test 6: Filter by body size
{:ok, large_requests} = ProxyTools.get_proxy_requests(%{
  request_body_size: ">1KB",
  limit: 10
}, %{})

# Test 7: Complex multi-filter query
{:ok, filtered} = ProxyTools.get_proxy_requests(%{
  methods: ["POST", "PUT"],
  status: "2xx",
  headers_contain: "json",
  body_contains: "error|warning",
  response_time_max: 1000,
  limit: 20
}, %{})

# Check what fields are returned
filtered |> List.first() |> Map.keys()

# Look at a specific request's structure
filtered |> List.first() |> IO.inspect(pretty: true)
```