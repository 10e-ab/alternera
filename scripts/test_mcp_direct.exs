# Direct test of MCP tool action
# Run with: mix run test_mcp_direct.exs

alias ReactiveProxy.Mcp.ProxyTools

IO.puts("Testing MCP Tool directly...")
IO.puts("=" <> String.duplicate("=", 50))

# Get the action definition
action = Ash.Resource.Info.action(ProxyTools, :get_proxy_requests)
IO.puts("\nAction found: #{action.name}")
IO.puts("Action type: #{action.type}")

# Create an action input
input = %{
  limit: 10
}

# Run the action's run function directly
IO.puts("\nRunning action directly...")

# The action's run function expects input and context
case action.run.(
       %{arguments: input, context: %{otp_app: :reactive_proxy}},
       %{}
     ) do
  {:ok, results} ->
    IO.puts("Success! Found #{length(results)} requests")

    if length(results) > 0 do
      IO.puts("\nSample results:")

      Enum.take(results, 3)
      |> Enum.each(fn req ->
        response_status = if req[:response], do: " -> #{req.response.status_code}", else: ""
        IO.puts("  #{req.method} #{req.url}#{response_status}")
      end)
    else
      IO.puts("No requests found.")
    end

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end

# Test with filters
IO.puts("\n" <> String.duplicate("-", 50))
IO.puts("Testing with GET filter...")

input_filtered = %{
  methods: ["GET"],
  limit: 5
}

case action.run.(
       %{arguments: input_filtered, context: %{otp_app: :reactive_proxy}},
       %{}
     ) do
  {:ok, results} ->
    IO.puts("Found #{length(results)} GET requests")

    Enum.each(results, fn req ->
      IO.puts("  #{req.method} #{req.url}")
    end)

  {:error, error} ->
    IO.puts("Error: #{inspect(error)}")
end
