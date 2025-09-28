#!/usr/bin/env elixir

# Test client-controlled protocol selection
#
# Usage: elixir test_client_protocol_control.exs

defmodule ClientProtocolTest do
  @moduledoc """
  Test that clients can control which protocol is used for upstream connections.
  """

  require Logger

  def run do
    IO.puts("\n=== CLIENT-CONTROLLED PROTOCOL SELECTION TEST ===\n")

    # Test 1: Default behavior (auto-detection)
    test_auto_detection()

    # Test 2: Client requests HTTP/1.1 explicitly
    test_explicit_http1()

    # Test 3: Client requests HTTP/2 via header
    test_explicit_http2_header()

    # Test 4: Client requests h2c upgrade
    test_h2c_upgrade()

    # Test 5: Option override
    test_option_override()

    IO.puts("\n=== ALL TESTS COMPLETE ===")
  end

  defp test_auto_detection do
    IO.puts("\nTest 1: Auto-detection (default behavior)")
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"

    # No special headers, should auto-detect HTTP/2 for HTTPS
    result =
      ReactiveProxy.Proxy.TenantPoolHttpClient.request(
        :get,
        url,
        [],
        "",
        tenant_id: "test_auto",
        timeout: 10_000
      )

    case result do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"
        IO.puts("✓ Auto-detected protocol: #{protocol}")

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  defp test_explicit_http1 do
    IO.puts("\nTest 2: Client explicitly requests HTTP/1.1")
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"

    # Use X-Upstream-Protocol header to force HTTP/1.1
    headers = [{"X-Upstream-Protocol", "http1.1"}]

    result =
      ReactiveProxy.Proxy.TenantPoolHttpClient.request(
        :get,
        url,
        headers,
        "",
        tenant_id: "test_http1",
        timeout: 10_000
      )

    case result do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"

        if protocol == "HTTP/1.1" do
          IO.puts("✓ Correctly used HTTP/1.1 as requested by client")
        else
          IO.puts("✗ Used #{protocol} instead of requested HTTP/1.1")
        end

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  defp test_explicit_http2_header do
    IO.puts("\nTest 3: Client requests HTTP/2 via header")
    IO.puts("-" |> String.duplicate(50))

    url = "https://httpbin.org/get"

    # Use X-Upstream-Protocol header to request HTTP/2
    headers = [{"X-Upstream-Protocol", "http2"}]

    result =
      ReactiveProxy.Proxy.TenantPoolHttpClient.request(
        :get,
        url,
        headers,
        "",
        tenant_id: "test_http2_header",
        timeout: 10_000
      )

    case result do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"
        IO.puts("Protocol used: #{protocol}")

        if protocol == "HTTP/2" do
          IO.puts("✓ Successfully used HTTP/2 as requested")
        else
          IO.puts("ℹ Fallback to #{protocol} (server may not support HTTP/2)")
        end

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  defp test_h2c_upgrade do
    IO.puts("\nTest 4: Client requests h2c upgrade (HTTP/2 over cleartext)")
    IO.puts("-" |> String.duplicate(50))

    url = "http://httpbin.org/get"

    # h2c upgrade headers
    headers = [
      {"Connection", "Upgrade, HTTP2-Settings"},
      {"Upgrade", "h2c"},
      # Empty for this test
      {"HTTP2-Settings", ""}
    ]

    result =
      ReactiveProxy.Proxy.TenantPoolHttpClient.request(
        :get,
        url,
        headers,
        "",
        tenant_id: "test_h2c",
        timeout: 10_000
      )

    case result do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"
        IO.puts("Protocol used: #{protocol}")
        IO.puts("ℹ h2c upgrade currently falls back to HTTP/1.1 (TODO: implement h2c)")

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  defp test_option_override do
    IO.puts("\nTest 5: Option override takes precedence")
    IO.puts("-" |> String.duplicate(50))

    url = "https://http2.pro/api/v1"

    # Client header says HTTP/2, but option says HTTP/1.1
    headers = [{"X-Upstream-Protocol", "http2"}]

    result =
      ReactiveProxy.Proxy.TenantPoolHttpClient.request(
        :get,
        url,
        headers,
        "",
        tenant_id: "test_override",
        timeout: 10_000,
        protocol_preference: :http1
      )

    case result do
      {:ok, response} ->
        protocol = get_in(response.private, [:protocol_version]) || "Unknown"

        if protocol == "HTTP/1.1" do
          IO.puts("✓ Option override worked: used HTTP/1.1 despite header requesting HTTP/2")
        else
          IO.puts("✗ Option override failed: used #{protocol}")
        end

      {:error, reason} ->
        IO.puts("✗ Request failed: #{inspect(reason)}")
    end
  end

  def test_detection do
    IO.puts("\nTest: Protocol Detection from Headers")
    IO.puts("-" |> String.duplicate(50))

    test_cases = [
      {[], :auto, "No headers"},
      {[{"X-Upstream-Protocol", "http2"}], :http2, "X-Upstream-Protocol: http2"},
      {[{"X-Upstream-Protocol", "http1.1"}], :http1, "X-Upstream-Protocol: http1.1"},
      {[{"Upgrade", "h2c"}, {"Connection", "Upgrade"}], :http2, "h2c upgrade headers"},
      {[{"Connection", "close"}], :auto, "Connection: close"}
    ]

    for {headers, expected, description} <- test_cases do
      detected = ReactiveProxy.Proxy.ProtocolDetector.detect_client_preference(headers)

      if detected == expected do
        IO.puts("✓ #{description}: correctly detected as #{detected}")
      else
        IO.puts("✗ #{description}: expected #{expected}, got #{detected}")
      end
    end
  end
end

# First test the detection logic
IO.puts("\n=== Testing Protocol Detection Logic ===")
ClientProtocolTest.test_detection()

# Then run the full integration tests
ClientProtocolTest.run()
