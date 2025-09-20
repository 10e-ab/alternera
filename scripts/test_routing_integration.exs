#!/usr/bin/env elixir

# Test script for routing rule integration with the proxy
# Assumes the proxy is running on port 8888

defmodule RoutingIntegrationTest do
  require Logger

  @proxy_url "http://localhost:8888"

  def run do
    Logger.configure(level: :info)

    IO.puts """
    ========================================
    Routing Rules Integration Test
    ========================================

    This script tests the integration of routing rules with the proxy server.
    Make sure:
    1. The proxy server is running (mix phx.server)
    2. You have created some routing rules in the UI

    Press Enter to continue...
    """

    IO.gets("")

    # Test 1: Basic HTTP request through proxy
    test_basic_http_request()

    # Test 2: Test with mock header
    test_mock_request()

    # Test 3: Test HTTPS request (CONNECT)
    test_https_request()

    IO.puts "\n✅ All tests completed!"
    IO.puts "Check the Monitor UI at http://localhost:4000/monitor to see recorded requests"
    IO.puts "Check the Routing Rules UI at http://localhost:4000/routing_rules to see rule executions"
  end

  defp test_basic_http_request do
    IO.puts "\n📝 Test 1: Basic HTTP request through proxy"

    # Use Req with proxy configuration
    response = Req.get!("http://httpbin.dev/get",
      proxy: {:http, "localhost", 8888, []},
      headers: [
        {"proxy-authorization", "Basic " <> Base.encode64("test@example.com:test123")}
      ]
    )

    if response.status == 200 do
      IO.puts "  ✅ Basic HTTP request successful (status: #{response.status})"
      IO.puts "  Response contains: #{response.body |> Jason.encode!() |> String.slice(0..100)}..."
    else
      IO.puts "  ❌ Basic HTTP request failed (status: #{response.status})"
    end
  rescue
    error ->
      IO.puts "  ❌ Error: #{inspect(error)}"
  end

  defp test_mock_request do
    IO.puts "\n📝 Test 2: Mock request test"

    # First make a request that we'll mock later
    IO.puts "  Making initial request to create a recordable exchange..."

    response = Req.get!("http://httpbin.dev/json",
      proxy: {:http, "localhost", 8888, []},
      headers: [
        {"proxy-authorization", "Basic " <> Base.encode64("test@example.com:test123")}
      ]
    )

    IO.puts "  ✅ Initial request successful (status: #{response.status})"
    IO.puts "  Note: You can now use this request ID for mocking in the Monitor UI"
  rescue
    error ->
      IO.puts "  ❌ Error: #{inspect(error)}"
  end

  defp test_https_request do
    IO.puts "\n📝 Test 3: HTTPS request through proxy (CONNECT method)"

    # HTTPS requests use CONNECT method
    response = Req.get!("https://httpbin.dev/get",
      proxy: {:http, "localhost", 8888, []},
      headers: [
        {"proxy-authorization", "Basic " <> Base.encode64("test@example.com:test123")}
      ],
      ssl: [verify: :verify_none]  # For testing with self-signed certs
    )

    if response.status == 200 do
      IO.puts "  ✅ HTTPS request successful (status: #{response.status})"
      IO.puts "  Response contains: #{response.body |> Jason.encode!() |> String.slice(0..100)}..."
    else
      IO.puts "  ❌ HTTPS request failed (status: #{response.status})"
    end
  rescue
    error ->
      IO.puts "  ❌ Error: #{inspect(error)}"
  end
end

# Run the tests
RoutingIntegrationTest.run()