#!/usr/bin/env elixir

# Manual verification script for HTTP streaming body capture
# Run with: elixir scripts/verify_streaming_modes.exs
#
# Requires:
# - ReactiveProxy running on localhost:8888 (mix phx.server)
# - Authentication configured (IP whitelist or credentials)

defmodule StreamingVerification do
  @proxy "http://localhost:8888"

  def run do
    IO.puts("\n🧪 HTTP Streaming Body Capture Verification")
    IO.puts(String.duplicate("=", 60))
    IO.puts("Proxy: #{@proxy}")
    IO.puts("")

    results = [
      verify_http11_chunked(),
      verify_http11_content_length(),
      verify_http2_streaming(),
      verify_http2_with_content_length(),
      verify_large_file(),
      verify_post_bodies()
    ]

    passed = Enum.count(results, &(&1 == :pass))
    failed = Enum.count(results, &(&1 == :fail))

    IO.puts("\n" <> String.duplicate("=", 60))
    IO.puts("📊 Results: #{passed} passed, #{failed} failed")

    if failed == 0 do
      IO.puts("✅ All streaming modes verified successfully!")
      IO.puts("\n💡 Check database or web UI to verify body capture:")
      IO.puts("   Web UI: http://localhost:4000/monitor")
      IO.puts("   Database: SELECT url, response_body_size FROM http_exchanges ORDER BY requested_at DESC LIMIT 10;")
    else
      IO.puts("❌ Some tests failed - check proxy logs")
    end

    IO.puts("")
  end

  defp verify_http11_chunked do
    test_name = "HTTP/1.1 Chunked Transfer Encoding"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /stream/5 endpoint (chunked JSON)")

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http1.1",
        "-k",
        "https://httpbin.org/stream/5",
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp verify_http11_content_length do
    test_name = "HTTP/1.1 with Content-Length"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /bytes/2048 endpoint")

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http1.1",
        "-k",
        "https://httpbin.org/bytes/2048",
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp verify_http2_streaming do
    test_name = "HTTP/2 Streaming (DATA frames)"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /bytes/4096 via HTTP/2")

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http2",
        "-k",
        "https://httpbin.org/bytes/4096",
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp verify_http2_with_content_length do
    test_name = "HTTP/2 with Content-Length header"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /json via HTTP/2")

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http2",
        "-k",
        "https://httpbin.org/json",
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp verify_large_file do
    test_name = "Large file streaming (1MB)"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /bytes/1048576 (should spill to disk)")

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http2",
        "-k",
        "https://httpbin.org/bytes/1048576",
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp verify_post_bodies do
    test_name = "POST request/response body capture"
    IO.puts("\n#{test_name}")
    IO.puts("  Testing: /post with JSON body")

    post_data = ~s({"test": "streaming_verification", "timestamp": #{System.system_time(:second)}})

    result =
      System.cmd("curl", [
        "--proxy",
        @proxy,
        "--http2",
        "-k",
        "https://httpbin.org/post",
        "-X",
        "POST",
        "-H",
        "Content-Type: application/json",
        "-d",
        post_data,
        "-s",
        "-o",
        "/dev/null",
        "-w",
        "%{http_code}"
      ])

    check_result(test_name, result, "200")
  end

  defp check_result(test_name, {output, exit_code}, expected_status) do
    status = String.trim(output)

    cond do
      exit_code != 0 ->
        IO.puts("  ❌ FAIL: curl exited with code #{exit_code}")
        :fail

      status != expected_status ->
        IO.puts("  ❌ FAIL: Expected #{expected_status}, got #{status}")
        :fail

      true ->
        IO.puts("  ✅ PASS: HTTP #{status}")
        :pass
    end
  end
end

StreamingVerification.run()
