# Scenario 7: Slow client / fast upstream backpressure
#
# Pattern (per specs/021-implement-a-byte/contracts/observatory-baseline.md §7):
#   - Upstream serves a large response at line rate.
#   - Client reads at ~10 Mbit/s (rate-limited).
#
# Measure: peak per-connection memory in the proxy during the transfer.
# Pass criterion: peak per-connection memory MUST NOT scale with response
# size (target ≤ 256 KB). Validates the read-then-send-then-capture loop
# in Http1BodyTee (research R3) on the response side — the proxy can't
# pull faster than the slow client can drain.
#
# This script is the *client side* of the test. It opens a normal HTTP/1.1
# connection through the proxy, reads bytes at a rate limited to a target
# bps, and times the full transfer. The proxy memory must be observed
# externally (Observatory / `:erlang.memory/0` snapshots / `:recon`) — this
# script samples it over distribution while the transfer runs
# (`support/proxy_sampler.exs`) and fails when binary memory grows past
# LOAD_TEST_MAX_BINARY_GROWTH_MB (default 32) — a bound far below the response
# size, so a proxy that buffered the body instead of pushing back cannot pass.
#
# Usage:
#   LOAD_TEST_TENANT_ID=<id> \
#     elixir --name lt_$$@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     load_test/scenarios/07_slow_client_backpressure.exs \
#     --mode byte_faithful [--duration 30] \
#     [--target-url http://upstream/large.bin] \
#     [--rate-mbps 10]

Code.require_file(Path.join(__DIR__, "../support/common.exs"))
Code.require_file(Path.join(__DIR__, "../support/proxy_sampler.exs"))
Code.require_file(Path.join(__DIR__, "byte_faithful_helper.exs"))

defmodule LoadTest.Scenarios.SlowClient do
  # Read at most `bytes_per_window` per `window_ms` to cap total throughput.
  def rate_limited_drain(sock, bytes_per_window, window_ms, deadline_ms) do
    drain_loop(sock, %{
      total: 0,
      window_start: System.monotonic_time(:millisecond),
      window_bytes: 0,
      bytes_per_window: bytes_per_window,
      window_ms: window_ms,
      deadline_ms: deadline_ms,
      first_byte_us: nil,
      start_us: System.monotonic_time(:microsecond)
    })
  end

  defp drain_loop(sock, st) do
    now = System.monotonic_time(:millisecond)

    if now > st.deadline_ms do
      {:ok, finalize(st, :deadline)}
    else
      remaining = st.bytes_per_window - st.window_bytes

      if remaining <= 0 do
        sleep_for = max(0, st.window_ms - (now - st.window_start))
        Process.sleep(sleep_for)

        drain_loop(sock, %{
          st
          | window_start: System.monotonic_time(:millisecond),
            window_bytes: 0
        })
      else
        # Read whatever bytes are immediately available (length 0). Rate is
        # enforced by the per-window byte budget at the top of the loop.
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, data} ->
            size = byte_size(data)

            first_byte_us =
              st.first_byte_us || System.monotonic_time(:microsecond) - st.start_us

            drain_loop(sock, %{
              st
              | total: st.total + size,
                window_bytes: st.window_bytes + size,
                first_byte_us: first_byte_us
            })

          {:error, :closed} ->
            {:ok, finalize(st, :closed)}

          {:error, reason} ->
            {:error, reason, finalize(st, {:error, reason})}
        end
      end
    end
  end

  defp finalize(st, end_reason) do
    elapsed_us = System.monotonic_time(:microsecond) - st.start_us

    %{
      total_bytes: st.total,
      elapsed_us: elapsed_us,
      mbps: if(elapsed_us > 0, do: st.total * 8 / elapsed_us, else: 0.0),
      first_byte_us: st.first_byte_us || 0,
      end_reason: end_reason
    }
  end

  def request_bytes(target_url, run_id, mode) do
    host = URI.parse(target_url).host || "localhost"

    [
      "GET ",
      target_url,
      " HTTP/1.1\r\n",
      "Host: ",
      host,
      "\r\nConnection: close\r\n",
      "x-load-test-run-id: ",
      run_id,
      "\r\n",
      "x-load-test-scenario: 7\r\n",
      "x-load-test-mode: ",
      to_string(mode),
      "\r\n\r\n"
    ]
    |> IO.iodata_to_binary()
  end
end

alias LoadTest.Scenarios.ByteFaithfulHelper, as: H
alias LoadTest.Scenarios.SlowClient

%{mode: mode, opts: opts} = H.parse_args(System.argv())

duration_s = opts[:duration] || 30
proxy_host = System.get_env("PROXY_HOST", "127.0.0.1")
proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))

target_url =
  System.get_env("LOAD_TEST_TARGET_URL", "http://localhost:8081/large?size=104857600")

# Default 10 Mbit/s — the spec criterion. 100ms windows ⇒ 125 KB per window.
rate_mbps = String.to_integer(System.get_env("LOAD_TEST_RATE_MBPS", "10"))
window_ms = 100
bytes_per_window = div(rate_mbps * 1_000_000 * window_ms, 8 * 1000)

run_id = H.banner(7, "Slow client / fast upstream backpressure", mode)
IO.puts("  Proxy:          #{proxy_host}:#{proxy_port}")
IO.puts("  Target URL:     #{target_url}")
IO.puts("  Client rate:    #{rate_mbps} Mbit/s (#{bytes_per_window} B / #{window_ms}ms)")
IO.puts("  Duration cap:   #{duration_s} s")
IO.puts("")
IO.puts("  Pass: proxy binary memory growth stays under the ceiling, i.e. does NOT scale")
IO.puts("  with response size. Sampled from the proxy node during the transfer.")
IO.puts("")

H.set_path_mode(mode)

request = SlowClient.request_bytes(target_url, run_id, mode)
deadline = System.monotonic_time(:millisecond) + duration_s * 1000

# The transfer runs under the proxy sampler: whether backpressure held is read
# from the proxy's own memory, not from this client's timings.
H.run_sampled(
  fn ->
    case :gen_tcp.connect(String.to_charlist(proxy_host), proxy_port,
           [:binary, active: false, packet: :raw, nodelay: true],
           5_000
         ) do
      {:ok, sock} ->
        :ok = :gen_tcp.send(sock, request)

        case SlowClient.rate_limited_drain(sock, bytes_per_window, window_ms, deadline) do
          {:ok, stats} ->
            :gen_tcp.close(sock)

            IO.puts(String.duplicate("-", 70))
            IO.puts("Bytes received:    #{stats.total_bytes} (#{Float.round(stats.total_bytes / 1_048_576, 2)} MB)")
            IO.puts("Elapsed:           #{Float.round(stats.elapsed_us / 1_000_000, 2)} s")
            IO.puts("Effective rate:    #{Float.round(stats.mbps, 2)} Mbit/s (target: #{rate_mbps} Mbit/s)")
            IO.puts("First byte:        #{Float.round(stats.first_byte_us / 1000, 1)} ms")
            IO.puts("End reason:        #{inspect(stats.end_reason)}")
            IO.puts(String.duplicate("=", 70))
            0

          {:error, reason, _stats} ->
            :gen_tcp.close(sock)
            IO.puts("ERROR during transfer: #{inspect(reason)}")
            1
        end

      {:error, reason} ->
        IO.puts("ERROR connecting to proxy: #{inspect(reason)}")
        1
    end
  end
)
