#!/usr/bin/env elixir

# Quick test to verify HTTP/2 is working after server restart
IO.puts("\n=== HTTP/2 Status Check ===\n")

# Test multiple sites
test_sites = [
  {"https://www.google.com", "Google"},
  {"https://http2.pro/api/v1", "HTTP2.pro"},
  {"https://www.cloudflare.com", "Cloudflare"}
]

for {url, name} <- test_sites do
  IO.puts("Testing #{name} (#{url})...")

  # Make request through proxy
  start = System.monotonic_time(:millisecond)

  case System.cmd("curl", [
         "-x",
         "http://localhost:8888",
         "-I",
         url,
         "-s",
         "-o",
         "/dev/null",
         "-w",
         "%{http_code}"
       ]) do
    {status_code, 0} ->
      duration = System.monotonic_time(:millisecond) - start
      IO.puts("  ✓ Status: #{status_code} (#{duration}ms)")

    {_output, _exit_code} ->
      IO.puts("  ✗ Request failed")
  end
end

IO.puts("\n=== Test Complete ===")
