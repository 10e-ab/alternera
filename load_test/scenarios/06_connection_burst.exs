# Scenario 6: HTTP/1.1 high concurrent connection burst
#
# Pattern (per specs/021-implement-a-byte/contracts/observatory-baseline.md §6):
#   - 1000+ concurrent client connections, each making a single HTTP/1.1 request.
#   - Tests the no-pooling overhead of the byte-faithful path (FR-009): every
#     inbound connection opens a fresh upstream connection, no reuse across
#     inbounds. Parse-reserialize uses pooling.
#
# Metric of interest: connection-establishment p95 latency, peak proxy memory
# during the burst. Pass criterion: byte-faithful's no-pooling cost is the
# documented trade-off; absolute number must still be acceptable for production.
#
# Usage:
#   LOAD_TEST_TENANT_ID=<id> \
#     elixir --name lt_$$@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     load_test/scenarios/06_connection_burst.exs \
#     --mode byte_faithful [--concurrency 1000] [--requests 1000]

Code.require_file(Path.join(__DIR__, "byte_faithful_helper.exs"))

defmodule LoadTest.Scenarios.Burst do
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
      "x-load-test-scenario: 6\r\n",
      "x-load-test-mode: ",
      to_string(mode),
      "\r\n\r\n"
    ]
    |> IO.iodata_to_binary()
  end

  def run_one(host, port, request) do
    start = System.monotonic_time(:microsecond)

    case :gen_tcp.connect(String.to_charlist(host), port,
           [:binary, active: false, packet: :raw, nodelay: true],
           5_000
         ) do
      {:ok, sock} ->
        connected_at = System.monotonic_time(:microsecond)

        with :ok <- :gen_tcp.send(sock, request),
             {:ok, _bytes} <- drain(sock, []) do
          :gen_tcp.close(sock)
          done_at = System.monotonic_time(:microsecond)
          {:ok, %{connect_us: connected_at - start, total_us: done_at - start}}
        else
          {:error, reason} ->
            :gen_tcp.close(sock)
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp drain(sock, acc) do
    case :gen_tcp.recv(sock, 0, 10_000) do
      {:ok, data} -> drain(sock, [acc, data])
      {:error, :closed} -> {:ok, IO.iodata_to_binary(acc)}
      {:error, reason} -> {:error, reason}
    end
  end

  def percentile([], _), do: 0

  def percentile(list, p) do
    idx = max(0, round(length(list) * p) - 1)
    Enum.at(list, idx)
  end
end

alias LoadTest.Scenarios.Burst
alias LoadTest.Scenarios.ByteFaithfulHelper, as: H

%{mode: mode, opts: opts} = H.parse_args(System.argv())

concurrency = opts[:concurrency] || 1000
total_requests = opts[:requests] || concurrency
proxy_host = System.get_env("PROXY_HOST", "127.0.0.1")
proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
target_url = System.get_env("LOAD_TEST_TARGET_URL", "http://localhost:8081/fast")

run_id = H.banner(6, "HTTP/1.1 high concurrent connection burst", mode)
IO.puts("  Concurrency:    #{concurrency}")
IO.puts("  Total requests: #{total_requests} (1 per connection)")
IO.puts("  Proxy:          #{proxy_host}:#{proxy_port}")
IO.puts("  Target URL:     #{target_url}")
IO.puts("")

H.set_path_mode(mode)

request = Burst.request_bytes(target_url, run_id, mode)

IO.puts("Starting burst at #{DateTime.utc_now() |> DateTime.to_iso8601()}…")
burst_start = System.monotonic_time(:millisecond)

results =
  1..total_requests
  |> Task.async_stream(
    fn _ -> Burst.run_one(proxy_host, proxy_port, request) end,
    max_concurrency: concurrency,
    ordered: false,
    timeout: 30_000
  )
  |> Enum.map(fn
    {:ok, r} -> r
    {:exit, reason} -> {:error, {:exit, reason}}
  end)

burst_ms = System.monotonic_time(:millisecond) - burst_start

successes = Enum.filter(results, &match?({:ok, _}, &1)) |> Enum.map(fn {:ok, m} -> m end)
errors = Enum.filter(results, &match?({:error, _}, &1)) |> Enum.map(fn {:error, r} -> r end)

connect_times = successes |> Enum.map(& &1.connect_us) |> Enum.sort()
total_times = successes |> Enum.map(& &1.total_us) |> Enum.sort()

IO.puts("")
IO.puts(String.duplicate("-", 70))
IO.puts("Burst duration:     #{burst_ms} ms")
IO.puts("Successful:         #{length(successes)}/#{total_requests}")
IO.puts("Errors:             #{length(errors)}")

if connect_times != [] do
  IO.puts(
    "Connect time (µs):  p50=#{Burst.percentile(connect_times, 0.50)} " <>
      "p95=#{Burst.percentile(connect_times, 0.95)} " <>
      "p99=#{Burst.percentile(connect_times, 0.99)}"
  )

  IO.puts(
    "Total time   (µs):  p50=#{Burst.percentile(total_times, 0.50)} " <>
      "p95=#{Burst.percentile(total_times, 0.95)} " <>
      "p99=#{Burst.percentile(total_times, 0.99)}"
  )
end

if errors != [] do
  errors
  |> Enum.frequencies()
  |> Enum.sort_by(fn {_, c} -> -c end)
  |> Enum.take(5)
  |> Enum.each(fn {reason, count} ->
    IO.puts("  ERROR x#{count}: #{inspect(reason)}")
  end)
end

IO.puts(String.duplicate("=", 70))

if errors != [], do: System.halt(1), else: System.halt(0)
