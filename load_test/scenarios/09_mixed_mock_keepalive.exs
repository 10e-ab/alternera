# Scenario 9: Mixed mocked + forwarded traffic on a keep-alive connection
#
# Pattern (per specs/021-implement-a-byte/contracts/observatory-baseline.md §9):
#   - Client opens 1 inbound connection.
#   - Sends 100 sequential pipelined requests, half match a mock, half forwarded.
#   - Verify: mock requests have NO upstream connection; forwarded requests do.
#   - Verify: per-request latency is consistent for both kinds.
#   - Pass criterion: no errors; forwarded throughput matches scenario #1.
#
# This script issues the requests and times each one. Mock-vs-forwarded
# verification (whether an upstream connection was opened) must be observed
# via Observatory recording (`forwarding_mode: :mock` vs `:byte_faithful`).
#
# Prereq: a mock for `GET /healthcheck` must be configured on the tenant.
# When `--mode byte_faithful` is selected the script will warn that the
# byte-faithful mock-bridge is currently a deferred gap (see CLAUDE.md
# memory & T037 triage notes); mock requests will fall through to upstream
# until the bridge lands.
#
# Usage:
#   LOAD_TEST_TENANT_ID=<id> \
#     elixir --name lt_$$@127.0.0.1 --cookie alternera_secret --erl "-kernel inet_dist_use_interface {127,0,0,1}" \
#     load_test/scenarios/09_mixed_mock_keepalive.exs \
#     --mode byte_faithful [--requests 100]

Code.require_file(Path.join(__DIR__, "byte_faithful_helper.exs"))

defmodule LoadTest.Scenarios.MixedMock do
  @mock_path "/healthcheck"
  @real_path "/realpath"

  def request_bytes(method, path, target_host, target_port, run_id, mode, kind, idx) do
    target_url = "http://#{target_host}:#{target_port}#{path}"

    [
      method,
      " ",
      target_url,
      " HTTP/1.1\r\n",
      "Host: ",
      target_host,
      ":",
      to_string(target_port),
      "\r\nConnection: keep-alive\r\n",
      "x-load-test-run-id: ",
      run_id,
      "\r\n",
      "x-load-test-scenario: 9\r\n",
      "x-load-test-mode: ",
      to_string(mode),
      "\r\n",
      "x-load-test-kind: ",
      to_string(kind),
      "\r\n",
      "x-load-test-idx: ",
      to_string(idx),
      "\r\n\r\n"
    ]
    |> IO.iodata_to_binary()
  end

  def mock_path, do: @mock_path
  def real_path, do: @real_path

  # Read one HTTP/1.1 response from `sock`. Returns {:ok, %{status, body, …}, leftover}.
  # Body framing: Content-Length or chunked. Connection: close not handled (we're
  # keep-alive). Leftover bytes are returned for the next response.
  def read_response(sock, leftover \\ "", deadline_us) do
    with {:ok, head, rest} <- read_headers(sock, leftover, deadline_us),
         {:ok, status, headers} <- parse_head(head),
         {:ok, body, rest2} <- read_body(sock, rest, headers, deadline_us) do
      {:ok, %{status: status, headers: headers, body: body}, rest2}
    end
  end

  defp read_headers(sock, buf, deadline_us) do
    case :binary.match(buf, "\r\n\r\n") do
      {pos, 4} ->
        head = :binary.part(buf, 0, pos + 4)
        rest = :binary.part(buf, pos + 4, byte_size(buf) - pos - 4)
        {:ok, head, rest}

      :nomatch ->
        timeout_ms = max(1, div(deadline_us - System.monotonic_time(:microsecond), 1000))

        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, data} -> read_headers(sock, buf <> data, deadline_us)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp parse_head(head) do
    [status_line | header_lines] =
      head
      |> String.trim_trailing("\r\n\r\n")
      |> String.split("\r\n")

    case String.split(status_line, " ", parts: 3) do
      [_http, code, _reason] ->
        headers =
          header_lines
          |> Enum.map(fn line ->
            [k, v] = String.split(line, ":", parts: 2)
            {String.downcase(String.trim(k)), String.trim(v)}
          end)

        {:ok, String.to_integer(code), headers}

      _ ->
        {:error, {:bad_status_line, status_line}}
    end
  end

  defp read_body(sock, buf, headers, deadline_us) do
    cond do
      Enum.any?(headers, fn {k, v} -> k == "transfer-encoding" and v =~ "chunked" end) ->
        read_chunked(sock, buf, [], deadline_us)

      length = Enum.find_value(headers, fn {k, v} -> k == "content-length" and v end) ->
        len = String.to_integer(length)
        read_n_bytes(sock, buf, len, deadline_us)

      true ->
        {:ok, "", buf}
    end
  end

  defp read_n_bytes(_sock, buf, n, _deadline_us) when byte_size(buf) >= n do
    body = :binary.part(buf, 0, n)
    rest = :binary.part(buf, n, byte_size(buf) - n)
    {:ok, body, rest}
  end

  defp read_n_bytes(sock, buf, n, deadline_us) do
    timeout_ms = max(1, div(deadline_us - System.monotonic_time(:microsecond), 1000))

    case :gen_tcp.recv(sock, 0, timeout_ms) do
      {:ok, data} -> read_n_bytes(sock, buf <> data, n, deadline_us)
      {:error, reason} -> {:error, reason}
    end
  end

  defp read_chunked(sock, buf, acc, deadline_us) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        size_line = :binary.part(buf, 0, pos)
        rest = :binary.part(buf, pos + 2, byte_size(buf) - pos - 2)

        size =
          size_line
          |> String.split(";", parts: 2)
          |> List.first()
          |> String.trim()
          |> String.to_integer(16)

        if size == 0 do
          # Drain trailing CRLF (and optional trailers — best-effort).
          {:ok, _trailer, final_rest} = drain_to_double_crlf(sock, rest, deadline_us)
          {:ok, IO.iodata_to_binary(acc), final_rest}
        else
          case read_n_bytes(sock, rest, size + 2, deadline_us) do
            {:ok, chunk_with_crlf, rest2} ->
              chunk = :binary.part(chunk_with_crlf, 0, size)
              read_chunked(sock, rest2, [acc, chunk], deadline_us)

            err ->
              err
          end
        end

      :nomatch ->
        timeout_ms = max(1, div(deadline_us - System.monotonic_time(:microsecond), 1000))

        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, data} -> read_chunked(sock, buf <> data, acc, deadline_us)
          {:error, reason} -> {:error, reason}
        end
    end
  end

  defp drain_to_double_crlf(sock, buf, deadline_us) do
    case :binary.match(buf, "\r\n") do
      {pos, 2} ->
        head = :binary.part(buf, 0, pos)
        rest = :binary.part(buf, pos + 2, byte_size(buf) - pos - 2)

        if head == "" do
          {:ok, "", rest}
        else
          drain_to_double_crlf(sock, rest, deadline_us)
        end

      :nomatch ->
        timeout_ms = max(1, div(deadline_us - System.monotonic_time(:microsecond), 1000))

        case :gen_tcp.recv(sock, 0, timeout_ms) do
          {:ok, data} -> drain_to_double_crlf(sock, buf <> data, deadline_us)
          {:error, reason} -> {:error, reason}
        end
    end
  end
end

alias LoadTest.Scenarios.ByteFaithfulHelper, as: H
alias LoadTest.Scenarios.MixedMock

%{mode: mode, opts: opts} = H.parse_args(System.argv())

total_requests = opts[:requests] || 100
proxy_host = System.get_env("PROXY_HOST", "127.0.0.1")
proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
target_host = System.get_env("LOAD_TEST_TARGET_HOST", "localhost")
target_port = String.to_integer(System.get_env("LOAD_TEST_TARGET_PORT", "8081"))

run_id = H.banner(9, "Mixed mock + forwarded keep-alive", mode)
IO.puts("  Proxy:          #{proxy_host}:#{proxy_port}")
IO.puts("  Target:         #{target_host}:#{target_port}")
IO.puts("  Total requests: #{total_requests} (alternating mock/forwarded)")
IO.puts("  Mock path:      #{MixedMock.mock_path()} (must be configured on tenant)")
IO.puts("  Real path:      #{MixedMock.real_path()}")
IO.puts("")

if mode == :byte_faithful do
  IO.puts("  WARNING: byte-faithful mock-bridge is currently deferred.")
  IO.puts("  Mock requests will fall through to upstream until that wiring lands.")
  IO.puts("  See specs/021-implement-a-byte/T037-triage-notes.md §3.")
  IO.puts("")
end

H.set_path_mode(mode)

case :gen_tcp.connect(String.to_charlist(proxy_host), proxy_port,
       [:binary, active: false, packet: :raw, nodelay: true],
       5_000
     ) do
  {:ok, sock} ->
    {timings_rev, leftover, errors_rev} =
      Enum.reduce(1..total_requests, {[], "", []}, fn idx, {timings, buf, errors} ->
        kind = if rem(idx, 2) == 0, do: :forwarded, else: :mock
        path = if kind == :mock, do: MixedMock.mock_path(), else: MixedMock.real_path()

        request =
          MixedMock.request_bytes("GET", path, target_host, target_port, run_id, mode, kind, idx)

        sent_at = System.monotonic_time(:microsecond)
        deadline_us = sent_at + 30_000_000

        with :ok <- :gen_tcp.send(sock, request),
             {:ok, %{status: status}, rest} <-
               MixedMock.read_response(sock, buf, deadline_us) do
          done_at = System.monotonic_time(:microsecond)

          {[%{idx: idx, kind: kind, status: status, latency_us: done_at - sent_at} | timings],
           rest, errors}
        else
          {:error, reason} ->
            {timings, buf, [%{idx: idx, kind: kind, error: reason} | errors]}
        end
      end)

    :gen_tcp.close(sock)
    _ = leftover

    timings = Enum.reverse(timings_rev)
    errors = Enum.reverse(errors_rev)

    IO.puts(String.duplicate("-", 70))
    IO.puts("Completed:         #{length(timings)} / #{total_requests}")
    IO.puts("Errors:            #{length(errors)}")

    [:mock, :forwarded]
    |> Enum.each(fn kind ->
      kind_timings = Enum.filter(timings, &(&1.kind == kind))
      lat = kind_timings |> Enum.map(& &1.latency_us) |> Enum.sort()

      if lat == [] do
        IO.puts("#{kind}: no successful requests")
      else
        p = fn list, x ->
          idx = max(0, round(length(list) * x) - 1)
          Enum.at(list, idx)
        end

        IO.puts(
          "#{kind}: count=#{length(lat)} " <>
            "p50=#{p.(lat, 0.50)}µs p95=#{p.(lat, 0.95)}µs p99=#{p.(lat, 0.99)}µs"
        )
      end
    end)

    if errors != [] do
      errors
      |> Enum.take(5)
      |> Enum.each(fn e ->
        IO.puts("  err idx=#{e.idx} kind=#{e.kind}: #{inspect(e.error)}")
      end)
    end

    IO.puts(String.duplicate("=", 70))
    IO.puts("Verify in Observatory: mock requests have forwarding_mode: :mock")
    IO.puts("and no recorded outbound connection. Forwarded requests reuse one")
    IO.puts("upstream connection per FR-010.")

    if errors != [], do: System.halt(1), else: System.halt(0)

  {:error, reason} ->
    IO.puts("ERROR connecting to proxy: #{inspect(reason)}")
    System.halt(1)
end
