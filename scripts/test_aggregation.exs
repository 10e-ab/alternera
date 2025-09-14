#!/usr/bin/env elixir

# Script to test passthrough stats aggregation
# Run with: elixir scripts/test_aggregation.exs

IO.puts("Testing Passthrough Stats Aggregation")
IO.puts("=" |> String.duplicate(40))

# Connect to the running node
node_name = :"reactive_proxy@127.0.0.1"
cookie = :reactive_proxy_secret

IO.puts("\nConnecting to node: #{node_name}")
:net_kernel.start([:test_aggregation, :shortnames])
:erlang.set_cookie(cookie)

case Node.connect(node_name) do
  true ->
    IO.puts("✓ Connected successfully")

    # Trigger manual aggregation
    IO.puts("\nTriggering manual aggregation...")
    result = :rpc.call(node_name, ReactiveProxy.Proxy.PassthroughStatsAggregator, :run_aggregation, [])

    case result do
      :ok ->
        IO.puts("✓ Aggregation triggered successfully")
        IO.puts("\nCheck the logs for aggregation details")
        IO.puts("Check the database for aggregated records:")
        IO.puts("  - Records with aggregation_level='hour' for data 24h-7d old")
        IO.puts("  - Records with aggregation_level='day' for data 7d-30d old")
      error ->
        IO.puts("✗ Failed to trigger aggregation: #{inspect(error)}")
    end

  false ->
    IO.puts("✗ Failed to connect to node")
    IO.puts("Make sure the server is running with:")
    IO.puts("  iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server")
end

IO.puts("\n" <> ("=" |> String.duplicate(40)))