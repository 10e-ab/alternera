# Scenario 8: Slow upstream / fast client backpressure
#
# Pattern (per specs/021-implement-a-byte/contracts/observatory-baseline.md §8):
#   - Client uploads a large body at line rate.
#   - Upstream reads at ~10 Mbit/s (rate-limited).
#
# Measure: peak per-connection memory in the proxy during the upload.
# Pass criterion: peak per-connection memory MUST NOT scale with body size
# (target ≤ 256 KB). Validates the request-side Http1BodyTee read-then-send
# loop — the proxy can't pull bytes from the client faster than it can push
# them to the slow upstream.
#
# This script is the *client side* of the test. It opens a connection through
# the proxy and writes a large body as fast as possible. The slow upstream is
# expected to be a separate fixture (e.g. a Caddy/test-server that throttles
# the receive side via socket-level rate limiting). Without that fixture
# this script measures only the inverse: a fast upstream will accept the
# upload at line rate.
#
# Configure the throttling fixture out-of-band; this script does not provide
# one. See `system_test/byte_faithful_streaming_test.exs` for the pattern.
#
# Usage:
#   LOAD_TEST_TENANT_ID=<id> \
#     elixir --name lt_$$@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     load_test/scenarios/08_slow_upstream_backpressure.exs \
#     --mode byte_faithful [--duration 30] \
#     [--target-url http://upstream/upload]

Code.require_file(Path.join(__DIR__, "../support/common.exs"))
Code.require_file(Path.join(__DIR__, "../support/proxy_sampler.exs"))
Code.require_file(Path.join(__DIR__, "byte_faithful_helper.exs"))

defmodule LoadTest.Scenarios.SlowUpstream do
  def request_head_bytes(target_url, content_length, run_id, mode) do
    host = URI.parse(target_url).host || "localhost"

    [
      "POST ",
      target_url,
      " HTTP/1.1\r\n",
      "Host: ",
      host,
      "\r\nContent-Length: ",
      to_string(content_length),
      "\r\nContent-Type: application/octet-stream\r\n",
      "Connection: close\r\n",
      "x-load-test-run-id: ",
      run_id,
      "\r\n",
      "x-load-test-scenario: 8\r\n",
      "x-load-test-mode: ",
      to_string(mode),
      "\r\n\r\n"
    ]
    |> IO.iodata_to_binary()
  end

  # Send `total_bytes` to socket in 16 KB chunks. Returns elapsed_us.
  def send_body(sock, total_bytes) do
    chunk = :binary.copy(<<0::8>>, 16_384)
    start = System.monotonic_time(:microsecond)

    do_send(sock, total_bytes, chunk, byte_size(chunk), start)
  end

  defp do_send(_sock, remaining, _chunk, _chunk_size, start) when remaining <= 0 do
    {:ok, System.monotonic_time(:microsecond) - start}
  end

  defp do_send(sock, remaining, chunk, chunk_size, start) do
    write_size = min(remaining, chunk_size)

    payload =
      if write_size == chunk_size, do: chunk, else: :binary.part(chunk, 0, write_size)

    case :gen_tcp.send(sock, payload) do
      :ok -> do_send(sock, remaining - write_size, chunk, chunk_size, start)
      {:error, reason} -> {:error, reason}
    end
  end

  def drain_response(sock) do
    drain_response_loop(sock, [])
  end

  defp drain_response_loop(sock, acc) do
    case :gen_tcp.recv(sock, 0, 30_000) do
      {:ok, data} -> drain_response_loop(sock, [acc, data])
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
    end
  end
end

alias LoadTest.Scenarios.ByteFaithfulHelper, as: H
alias LoadTest.Scenarios.SlowUpstream

%{mode: mode, opts: opts} = H.parse_args(System.argv())

# Upload size: env or default 100 MB.
upload_mb = String.to_integer(System.get_env("LOAD_TEST_UPLOAD_MB", "100"))
upload_bytes = upload_mb * 1_048_576

proxy_host = System.get_env("PROXY_HOST", "127.0.0.1")
proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
target_url = System.get_env("LOAD_TEST_TARGET_URL", "http://localhost:8081/upload")
duration_s = opts[:duration] || 60

run_id = H.banner(8, "Slow upstream / fast client backpressure", mode)
IO.puts("  Proxy:          #{proxy_host}:#{proxy_port}")
IO.puts("  Target URL:     #{target_url}")
IO.puts("  Upload size:    #{upload_mb} MB (#{upload_bytes} bytes)")
IO.puts("  Duration cap:   #{duration_s} s")
IO.puts("")
IO.puts("  NOTE: Upstream must be configured to receive at ~10 Mbit/s for the")
IO.puts("  backpressure assertion to be meaningful. Proxy memory is sampled during")
IO.puts("  the upload; pass criterion is binary growth under the ceiling")
IO.puts("  (LOAD_TEST_MAX_BINARY_GROWTH_MB, default 32), far below the body size.")
IO.puts("")

H.set_path_mode(mode)

head = SlowUpstream.request_head_bytes(target_url, upload_bytes, run_id, mode)

# The transfer runs under the proxy sampler: whether backpressure held is read
# from the proxy's own memory, not from this client's timings.
H.run_sampled(
  fn ->
    case :gen_tcp.connect(String.to_charlist(proxy_host), proxy_port,
           [:binary, active: false, packet: :raw, nodelay: true, sndbuf: 65_536],
           5_000
         ) do
      {:ok, sock} ->
        :ok = :gen_tcp.send(sock, head)
        upload_start = System.monotonic_time(:microsecond)

        case SlowUpstream.send_body(sock, upload_bytes) do
          {:ok, send_us} ->
            :inet.setopts(sock, [{:packet, :raw}])

            case SlowUpstream.drain_response(sock) do
              {:ok, response} ->
                :gen_tcp.close(sock)
                total_us = System.monotonic_time(:microsecond) - upload_start
                send_mbps = upload_bytes * 8 / send_us

                IO.puts(String.duplicate("-", 70))
                IO.puts("Bytes uploaded:    #{upload_bytes} (#{upload_mb} MB)")
                IO.puts("Send time:         #{Float.round(send_us / 1_000_000, 2)} s (#{Float.round(send_mbps, 1)} Mbit/s)")
                IO.puts("Total time:        #{Float.round(total_us / 1_000_000, 2)} s")

                status_line =
                  response
                  |> :binary.split("\r\n")
                  |> List.first()
                  |> Kernel.||("<no response>")

                IO.puts("Response line:     #{status_line}")
                IO.puts(String.duplicate("=", 70))
                0

              {:error, reason} ->
                :gen_tcp.close(sock)
                IO.puts("ERROR draining response: #{inspect(reason)}")
                1
            end

          {:error, reason} ->
            :gen_tcp.close(sock)
            IO.puts("ERROR sending body: #{inspect(reason)}")
            1
        end

      {:error, reason} ->
        IO.puts("ERROR connecting to proxy: #{inspect(reason)}")
        1
    end
  end
)

_ = duration_s
