#!/usr/bin/env elixir

# Test Google HTTP/2 through the proxy using curl
defmodule TestGoogleProxy do
  def run do
    IO.puts("\n=== Testing Google HTTP/2 Through Proxy ===\n")

    # First make a request through the proxy
    IO.puts("1. Making request to Google through proxy...")

    {output, _exit_code} =
      System.cmd("curl", [
        "-x",
        "http://localhost:8888",
        # Headers only
        "-I",
        # Silent
        "-s",
        "https://www.google.com"
      ])

    if output =~ "200" do
      IO.puts("   ✓ Request succeeded")
    else
      IO.puts("   ✗ Request failed")
    end

    # Give it a moment to record in database
    Process.sleep(500)

    # Now check the database for the protocol used
    IO.puts("\n2. Checking database for protocol version...")
    check_database()
  end

  def check_database do
    # Connect to the running instance
    node_name = :"reactive_proxy@127.0.0.1"

    # Set up local node
    Node.start(:"test_client@127.0.0.1")
    Node.set_cookie(:reactive_proxy_secret)

    case Node.connect(node_name) do
      true ->
        IO.puts("   Connected to reactive_proxy node")

        # Query recent Google requests
        sql_result =
          :rpc.call(node_name, ReactiveProxy.Repo, :query, [
            """
            SELECT method, url, protocol_version, created_at
            FROM http_exchanges
            WHERE url LIKE '%google.com%'
            ORDER BY created_at DESC
            LIMIT 3
            """,
            []
          ])

        case sql_result do
          {:ok, %{rows: rows}} when length(rows) > 0 ->
            IO.puts("\n   Recent Google requests:")

            for [method, url, protocol, created_at] <- rows do
              IO.puts("   #{method} #{url}")

              protocol_str = protocol || "unknown"

              if protocol_str == "HTTP/2" do
                IO.puts(
                  "     " <> IO.ANSI.green() <> "✓ Protocol: #{protocol_str}" <> IO.ANSI.reset()
                )
              else
                IO.puts(
                  "     " <> IO.ANSI.red() <> "✗ Protocol: #{protocol_str}" <> IO.ANSI.reset()
                )
              end

              IO.puts("     Time: #{created_at}")
              IO.puts("")
            end

            # Check if most recent is HTTP/2
            [[_, _, first_protocol, _] | _] = rows

            if first_protocol == "HTTP/2" do
              IO.puts(IO.ANSI.green() <> "✓ SUCCESS: Google is using HTTP/2!" <> IO.ANSI.reset())
            else
              IO.puts(
                IO.ANSI.red() <>
                  "✗ FAILED: Google is still using #{first_protocol || "unknown"}" <>
                  IO.ANSI.reset()
              )
            end

          {:ok, %{rows: []}} ->
            IO.puts("   No Google requests found in database")

          error ->
            IO.puts("   Could not query database: #{inspect(error)}")
        end

      false ->
        IO.puts("   Could not connect to reactive_proxy node")
        IO.puts("   Make sure server is running with:")

        IO.puts(
          "   iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server"
        )
    end
  end
end

TestGoogleProxy.run()
