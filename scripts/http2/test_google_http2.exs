#!/usr/bin/env elixir

# Test Google HTTP/2 through the proxy
defmodule TestGoogleHttp2 do
  def run do
    IO.puts("\n=== Testing Google HTTP/2 After Fix ===\n")

    # Configure proxy
    proxy_url = "http://localhost:8888"

    # Test URL - Google which supports HTTP/2
    url = "https://www.google.com"

    IO.puts("Making request to #{url} through proxy...")

    # Make request through proxy
    start_time = System.monotonic_time(:millisecond)

    result =
      :httpc.request(
        :get,
        {String.to_charlist(url), []},
        [
          proxy: {{String.to_charlist("localhost"), 8888}, []},
          ssl: [verify: :verify_none],
          timeout: 10_000
        ],
        []
      )

    duration = System.monotonic_time(:millisecond) - start_time

    case result do
      {:ok, {{_version, status, _reason}, _headers, _body}} ->
        IO.puts("✓ Request successful")
        IO.puts("  Status: #{status}")
        IO.puts("  Duration: #{duration}ms")

        # Now check what protocol was recorded in the database
        IO.puts("\nChecking database for recent Google requests...")
        check_database()

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  def check_database do
    # Connect to the running instance via RPC to check database
    node_name = :"reactive_proxy@127.0.0.1"

    # Set up local node
    Node.start(:"test_client@127.0.0.1")
    Node.set_cookie(:reactive_proxy_secret)

    case Node.connect(node_name) do
      true ->
        IO.puts("Connected to reactive_proxy node")

        # Query recent requests to Google
        result = :rpc.call(node_name, ReactiveProxy.Proxy.TenantHttp2Client, :get_stats, [])

        case result do
          {:badrpc, _} ->
            # Try different approach - check via SQL
            sql_result =
              :rpc.call(node_name, ReactiveProxy.Repo, :query, [
                "SELECT method, url, protocol_version, created_at FROM proxy_requests WHERE url LIKE '%google.com%' ORDER BY created_at DESC LIMIT 5",
                []
              ])

            case sql_result do
              {:ok, %{rows: rows}} ->
                IO.puts("\nRecent Google requests in database:")

                for [method, url, protocol, created_at] <- rows do
                  IO.puts("  #{method} #{url}")
                  IO.puts("    Protocol: #{protocol || "unknown"}")
                  IO.puts("    Time: #{created_at}")
                  IO.puts("")
                end

              error ->
                IO.puts("Could not query database: #{inspect(error)}")
            end

          stats ->
            IO.puts("HTTP/2 Stats: #{inspect(stats)}")
        end

      false ->
        IO.puts("Could not connect to reactive_proxy node")

        IO.puts(
          "Make sure server is running with: iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server"
        )
    end
  end
end

TestGoogleHttp2.run()
