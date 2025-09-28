#!/usr/bin/env elixir

# Simple test to verify HTTP/2 works with Google through the proxy
IO.puts("\n=== Testing Google with HTTP/2 through proxy ===\n")

# Make a request through the proxy using curl
System.cmd("curl", [
  "-x",
  "http://localhost:8888",
  # HEAD request
  "-I",
  # Silent
  "-s",
  # Discard output
  "-o",
  "/dev/null",
  # Write format
  "-w",
  "HTTP Version: %{http_version}\nStatus: %{http_code}\n",
  "https://www.google.com"
])
|> case do
  {output, 0} ->
    IO.puts("✅ Request successful")
    IO.puts(output)

  {_, code} ->
    IO.puts("❌ Request failed with exit code: #{code}")
end

# Now check the database to see what protocol was used
IO.puts("\nChecking database for protocol info...")

# Connect to the running node
Node.start(:"test@127.0.0.1")
Node.set_cookie(:reactive_proxy_secret)

case Node.connect(:"reactive_proxy@127.0.0.1") do
  true ->
    IO.puts("Connected to proxy node")

    # Query recent Google requests
    result =
      :rpc.call(
        :"reactive_proxy@127.0.0.1",
        ReactiveProxy.Repo,
        :query,
        [
          """
          SELECT url, protocol_version, created_at
          FROM proxy_requests
          WHERE url LIKE '%google.com%'
          ORDER BY created_at DESC
          LIMIT 5
          """,
          []
        ]
      )

    case result do
      {:ok, %{rows: rows}} when length(rows) > 0 ->
        IO.puts("\nRecent Google requests:")

        for [url, protocol, created_at] <- rows do
          IO.puts("  #{url}")
          IO.puts("    Protocol: #{protocol || "unknown"}")
          IO.puts("    Time: #{created_at}")
        end

      {:ok, %{rows: []}} ->
        IO.puts("No recent Google requests found")

      {:error, reason} ->
        IO.puts("Database query failed: #{inspect(reason)}")
    end

  false ->
    IO.puts("Could not connect to proxy node")
    IO.puts("Make sure server is running with:")

    IO.puts(
      "  iex --name reactive_proxy@127.0.0.1 --cookie reactive_proxy_secret -S mix phx.server"
    )
end
