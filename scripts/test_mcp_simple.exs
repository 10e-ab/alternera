# Simple test for MCP tool
# Run with: mix run test_mcp_simple.exs

alias ReactiveProxy.Mcp.ProxyTools

IO.puts("Testing MCP Tool Actions...")
IO.puts("=" <> String.duplicate("=", 50))

# Test the action directly using Ash
input = %{
  limit: 10
}

IO.puts("\nCalling get_proxy_requests action with limit: 10")

case Ash.run_action(ProxyTools, %{
       type: :action,
       name: :get_proxy_requests,
       arguments: input
     }) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} requests")

    if length(results) > 0 do
      IO.puts("\nFirst result structure:")
      first = List.first(results)
      IO.inspect(first, pretty: true, limit: 5)
    else
      IO.puts("No requests found. The proxy may not have captured any traffic yet.")
    end

  {:error, error} ->
    IO.puts("Error calling action: #{inspect(error)}")
end

# Try another approach - use the action input structure
IO.puts("\n" <> String.duplicate("-", 50))
IO.puts("Testing with filters...")

input2 = %{
  methods: ["GET"],
  limit: 5
}

action_input = %Ash.ActionInput{
  action: %{
    type: :action,
    name: :get_proxy_requests,
    returns: {:array, ProxyTools.ProxyPair},
    arguments: [
      %{name: :methods, type: {:array, :string}},
      %{name: :limit, type: :integer}
    ],
    run: nil
  },
  resource: ProxyTools,
  arguments: input2,
  context: %{}
}

case Ash.run_action(action_input, authorize?: false) do
  {:ok, results} ->
    IO.puts("Filter test success! Found #{length(results)} GET requests")

    Enum.each(results, fn req ->
      IO.puts("  - #{req.method} #{req.url}")
    end)

  {:error, error} ->
    IO.puts("Error with filter test: #{inspect(error)}")
end
