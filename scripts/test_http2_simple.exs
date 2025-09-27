#!/usr/bin/env elixir

# Simple test to verify HTTP/2 connection to Google
require Logger

Logger.info("Testing HTTP/2 connection to www.google.com...")

case ReactiveProxy.Proxy.SimpleHttp2Client.request(
  :get,
  "https://www.google.com/",
  [{"user-agent", "HTTP2-Test"}],
  nil,
  [tenant_id: "test-tenant", timeout: 10_000]
) do
  {:ok, response} ->
    Logger.info("Success!")
    Logger.info("  Status: #{response.status}")
    Logger.info("  Protocol: #{response.protocol}")
    Logger.info("  Negotiated: #{response[:negotiated] || false}")
    Logger.info("  Connection reused: #{response[:connection_reused] || false}")
    Logger.info("  Body length: #{String.length(response.body || "")} bytes")

  {:error, reason} ->
    Logger.error("Request failed: #{inspect(reason)}")
end