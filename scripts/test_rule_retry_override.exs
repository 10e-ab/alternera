#!/usr/bin/env elixir

# Test script to verify routing rule retry_policy override
#
# This script:
# 1. Creates a routing rule for localhost:9999 with retry_policy: "all_methods"
# 2. Makes a POST request through the proxy
# 3. Verifies the POST was retried (normally POST isn't retried)

Mix.install([
  {:req, "~> 0.5"}
])

defmodule RetryOverrideTest do
  def run do
    IO.puts("\n🧪 Testing Routing Rule Retry Policy Override\n")
    IO.puts("=" |> String.duplicate(60))

    # Configuration
    proxy_url = "http://localhost:8888"
    target_url = "http://localhost:9999/api/test-retry-override"

    IO.puts("\n📋 Test Setup:")
    IO.puts("  Proxy: #{proxy_url}")
    IO.puts("  Target: #{target_url}")
    IO.puts("  Mock server drops first request, succeeds on retry")

    IO.puts("\n🔧 Step 1: Creating routing rule with retry_policy override...")

    # Note: We can't easily create a rule from this script without database access
    # So we'll assume a rule exists with:
    # - host_pattern: "localhost:9999"
    # - metadata: {"retry_policy": "all_methods"}

    IO.puts("  ℹ️  Please create a routing rule manually with:")
    IO.puts("     - Host Pattern: localhost:9999")
    IO.puts("     - Retry Policy: all_methods")
    IO.puts("     - Other fields: default values")
    IO.puts("\n  Press Enter when rule is created...")
    _ = IO.gets("")

    IO.puts("\n🚀 Step 2: Making POST request through proxy...")
    IO.puts("  This should retry (override from 'safe' to 'all_methods')")

    # Make request through proxy
    result = Req.post(target_url,
      connect_options: [
        proxy: {:http, "localhost", 8888, []}
      ],
      retry: false,  # Disable Req's built-in retry, rely on proxy retry
      receive_timeout: 30_000
    )

    case result do
      {:ok, response} ->
        IO.puts("\n✅ Request succeeded!")
        IO.puts("  Status: #{response.status}")
        IO.puts("  Body: #{response.body}")

        # Check if the response indicates retry happened
        if response.status in [200, 201] do
          # Try to parse JSON response
          case Jason.decode(response.body) do
            {:ok, %{"attempt" => attempt}} when attempt > 1 ->
              IO.puts("\n🎉 SUCCESS! POST was retried!")
              IO.puts("  Attempt ##{attempt} succeeded")
              IO.puts("  This confirms retry_policy override is working!")
              :ok

            {:ok, %{"attempt" => 1}} ->
              IO.puts("\n❌ UNEXPECTED: Request succeeded on first attempt")
              IO.puts("  Mock server should drop first request")
              :error

            _ ->
              IO.puts("\n⚠️  Cannot determine retry count from response")
              IO.puts("  But request succeeded, which is a good sign")
              :partial
          end
        else
          IO.puts("\n❌ Unexpected status code: #{response.status}")
          :error
        end

      {:error, %Req.TransportError{reason: :econnrefused}} ->
        IO.puts("\n❌ Connection refused - make sure proxy is running on port 8888")
        :error

      {:error, error} ->
        IO.puts("\n❌ Request failed!")
        IO.puts("  Error: #{inspect(error)}")
        IO.puts("\n  This might indicate:")
        IO.puts("    - Routing rule not created or not matching")
        IO.puts("    - Retry policy not being applied")
        IO.puts("    - Mock server not running")
        :error
    end

    IO.puts("\n" <> ("=" |> String.duplicate(60)))
  end
end

# Run the test
RetryOverrideTest.run()
