# Large file client for load testing (throughput testing - MB/s)
# Uses Mint library directly for connection control and byte tracking
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.LargeFileClient do
  @moduledoc """
  HTTP client optimized for large file download testing.
  Tracks bytes transferred and calculates MB/s throughput.
  Works with HTTP, HTTPS, and HTTP/2 protocols.

  The payload is a JSON array of exactly N MiB (`LoadTest.JsonPayload`),
  the same bytes the mock serves and the uploads send. Its integrity is
  checked as it streams, without holding it: by SHA-256 when the body
  should arrive as it was sent, and by counting the marks a body pipeline
  profile puts on it when one rewrites it (`LoadTest.Setup.profile_body_marks/0`).
  """

  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.Http1, as: Http1Tracker
  alias LoadTest.ConnectionTracker.Http2, as: Http2Tracker
  alias LoadTest.JsonPayload

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  @doc """
  Run a large file download scenario.
  Returns {all_results, duration, actual_total, extra_stats} where all_results
  is a list of per-request result maps suitable for Common.analyze_results,
  and extra_stats contains large-file-specific metrics (TTFB, integrity, etc.).

  Options:
  - verify_integrity: boolean (default: true) - compute SHA256 hash to verify payload integrity
  - methods: the HTTP methods to cycle through per request (default `[:get]`):
    GET downloads `/payload/<n>`; POST and PUT upload `n` MB of the same
    JSON array to `/upload`, streamed, which answers with what it received
    (bytes, SHA-256, records, marks), checked against what was sent (spec 047).
  - abort_ratio: the share of uploads closed halfway (default 0.0): the
    client walks away mid-body, as L-4 needs. They count as done, marked
    `aborted`, and are left out of the integrity figures.
  """
  def run_scenario(
        protocol,
        file_size_mb,
        concurrency,
        num_requests,
        num_ports,
        iterations,
        mode,
        ports,
        delay_ms \\ 0,
        opts \\ []
      ) do
    verify_integrity = Keyword.get(opts, :verify_integrity, true)
    methods = Keyword.get(opts, :methods, [:get])
    abort_ratio = Keyword.get(opts, :abort_ratio, 0.0)
    # Reset telemetry counters before this scenario
    reset_tracker(protocol)

    start_time = System.monotonic_time(:millisecond)

    # Calculate available ports for this scenario
    active_ports = Enum.take(ports, num_ports)

    # Calculate requests per worker per iteration
    requests_per_task = max(1, div(num_requests, concurrency))
    actual_total = concurrency * requests_per_task * iterations
    expected_bytes = file_size_mb * 1024 * 1024 * actual_total

    verb = if Enum.any?(methods, &(&1 in [:post, :put])), do: "Transferring", else: "Downloading"

    IO.puts(
      "      #{verb} #{file_size_mb}MB files (#{Enum.map_join(methods, "/", &String.upcase(to_string(&1)))}), " <>
        "#{actual_total} total requests (#{concurrency} concurrent)..."
    )

    # Run iterations
    all_results =
      Enum.flat_map(1..iterations, fn iteration ->
        if iterations > 1 and rem(iteration, 2) == 0 do
          IO.puts("        Iteration #{iteration}/#{iterations}...")
        end

        # Create tasks for concurrent downloads
        tasks =
          for i <- 1..concurrency do
            # Assign worker to a specific port (round-robin)
            assigned_port = Enum.at(active_ports, rem(i - 1, length(active_ports)))

            Task.async(fn ->
              run_downloads(
                protocol,
                file_size_mb,
                requests_per_task,
                i,
                assigned_port,
                mode,
                delay_ms,
                {verify_integrity, methods, abort_ratio}
              )
            end)
          end

        # Wait for all tasks - use longer timeout for large files
        timeout = max(300_000, file_size_mb * 10_000 * requests_per_task)
        Enum.flat_map(tasks, &Task.await(&1, timeout))
      end)

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Print completion summary
    success_count = Enum.count(all_results, &(&1.status == :success))
    error_count = Enum.count(all_results, &(&1.status == :error))

    total_bytes =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :bytes_received, 0))
      |> Enum.sum()

    IO.puts(
      "      Completed: #{success_count} successful, #{error_count} errors, #{Float.round(total_bytes / 1_048_576, 1)}MB transferred"
    )

    # Compute large-file-specific extra stats (TTFB, integrity, connection reuse)
    extra_stats =
      compute_extra_stats(all_results, expected_bytes, file_size_mb, verify_integrity, protocol)

    {all_results, duration, actual_total, extra_stats}
  end

  defp compute_extra_stats(all_results, expected_bytes, file_size_mb, verify_integrity, protocol) do
    # TTFB stats from successful results
    ttfb_times =
      all_results
      |> Enum.filter(&(&1.status == :success))
      |> Enum.map(&Map.get(&1, :time_to_first_byte, 0))
      |> Enum.sort()

    ttfb_stats = Common.calculate_percentiles(ttfb_times)

    # Integrity verification stats
    verified_results = Enum.filter(all_results, & &1[:integrity_verified])
    integrity_valid_count = Enum.count(verified_results, & &1[:hash_valid])
    integrity_invalid_count = Enum.count(verified_results, &(&1[:hash_valid] == false))

    # Connection stats
    conn_stats = get_tracker_stats(protocol)

    %{
      expected_bytes: expected_bytes,
      file_size_mb: file_size_mb,
      # Time to first byte
      ttfb_avg: ttfb_stats.avg,
      ttfb_min: ttfb_stats.min,
      ttfb_max: ttfb_stats.max,
      ttfb_p95: ttfb_stats.p95,
      # Connection stats
      conn_reuse_rate: conn_stats.conn_reuse_rate,
      conn_reused: conn_stats.conn_reused,
      conn_new: conn_stats.conn_new,
      # Integrity verification stats
      integrity_verified: verify_integrity,
      integrity_valid_count: integrity_valid_count,
      integrity_invalid_count: integrity_invalid_count
    }
  end

  defp run_downloads(
         protocol,
         file_size_mb,
         count,
         worker_id,
         assigned_port,
         mode,
         delay_ms,
         transfer
       ) do
    Process.put(:large_mode, mode)

    # Establish connection once and reuse for all downloads
    case connect(protocol, assigned_port, mode) do
      {:ok, conn} ->
        {results, conn} =
          run_downloads_on_conn(
            conn,
            protocol,
            file_size_mb,
            count,
            worker_id,
            assigned_port,
            mode,
            delay_ms,
            transfer
          )

        # Close connection when done
        if conn && Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
        results

      {:error, reason} ->
        # Return error results for all downloads
        for i <- 1..count do
          %{
            status: :error,
            bytes_received: 0,
            time_to_first_byte: 0,
            response_time: 0,
            error: inspect(reason),
            error_type: :connect_failed,
            endpoint: "#{protocol}://localhost:#{assigned_port}",
            worker_id: worker_id,
            request_id: i,
            port: assigned_port,
            mode: mode,
            hash_valid: false,
            integrity_verified: false
          }
        end
    end
  end

  defp run_downloads_on_conn(
         conn,
         protocol,
         file_size_mb,
         count,
         worker_id,
         assigned_port,
         mode,
         delay_ms,
         {verify_integrity, methods, abort_ratio}
       ) do
    # Through the proxy a body pipeline profile rewrites the body both ways:
    # what arrives is then checked by its marks, not by its hash.
    marks = if mode == :proxy, do: LoadTest.Setup.profile_body_marks(), else: nil
    size = file_size_mb * 1024 * 1024

    expected =
      cond do
        not verify_integrity -> nil
        marks == nil -> {:sha256, JsonPayload.sha256(size)}
        true -> {:marks, marks, JsonPayload.record_count(size)}
      end

    ctx = %{
      protocol: protocol,
      file_size_mb: file_size_mb,
      worker_id: worker_id,
      assigned_port: assigned_port,
      mode: mode,
      delay_ms: delay_ms,
      verify_integrity: verify_integrity,
      expected: expected,
      methods: methods,
      abort_ratio: abort_ratio
    }

    Enum.reduce(1..count, {[], conn}, fn i, {results, conn} ->
      run_one_download(i, conn, ctx, results)
    end)
    |> then(fn {results, conn} -> {Enum.reverse(results), conn} end)
  end

  defp run_one_download(i, conn, ctx, results) do
    if ctx.delay_ms > 0 and i > 1, do: Process.sleep(ctx.delay_ms)

    case Enum.at(ctx.methods, rem(i - 1, length(ctx.methods))) do
      :get -> run_one_get(i, conn, ctx, results)
      method -> run_one_upload(i, conn, ctx, results, method)
    end
  end

  defp run_one_get(i, conn, ctx, results) do
    path = "/payload/#{ctx.file_size_mb}"
    start_time = System.monotonic_time(:millisecond)

    case download_file(conn, path, start_time, ctx) do
      {:ok, conn, status_code, bytes_received, ttfb, digest} ->
        increment_reused(ctx.protocol)

        result =
          build_download_result(
            i,
            status_code,
            bytes_received,
            ttfb,
            start_time,
            download_valid?(digest, ctx.expected),
            path,
            ctx
          )

        {[result | results], conn}

      {:error, conn, reason, _hash} ->
        result = build_download_error(i, reason, start_time, path, ctx)
        conn = ensure_download_conn(conn, ctx)
        {[result | results], conn}
    end
  end

  ## ── uploads (spec 047) ─────────────────────────────────────────────────

  @upload_chunk 64 * 1024

  defp run_one_upload(i, conn, ctx, results, method) do
    path = "/upload"
    start_time = System.monotonic_time(:millisecond)
    size = ctx.file_size_mb * 1024 * 1024
    abort? = ctx.abort_ratio > 0 and :rand.uniform() < ctx.abort_ratio

    case upload_file(conn, method, path, size, abort?, ctx) do
      {:aborted, conn, sent} ->
        result = %{
          status: :success,
          aborted: true,
          bytes_received: sent,
          time_to_first_byte: 0,
          total_time: elapsed_ms(start_time),
          response_time: elapsed_ms(start_time),
          endpoint: "#{ctx.protocol}://localhost:#{ctx.assigned_port}#{path}",
          worker_id: ctx.worker_id,
          request_id: i,
          hash_valid: nil,
          integrity_verified: false
        }

        {[result | results], ensure_download_conn(conn, ctx)}

      {:ok, conn, status_code, body, ttfb} ->
        increment_reused(ctx.protocol)
        valid = upload_valid?(upload_answer(body), ctx.expected)

        result =
          build_download_result(i, status_code, size, ttfb, start_time, valid, path, ctx)

        {[result | results], conn}

      {:error, conn, reason} ->
        result = build_download_error(i, reason, start_time, path, ctx)
        {[result | results], ensure_download_conn(conn, ctx)}
    end
  end

  # The mock's answer is `[{"bytes":…,"sha256":"…","records":…,"marks":…}]`;
  # a body profile rewrites it on the way back (wraps it, or marks it), so
  # the fields are read out, not decoded, and its own marks counted.
  defp upload_answer(body) do
    body = body || ""

    %{
      sha256:
        case Regex.run(~r/"sha256":"([0-9a-f]{64})"/, body) do
          [_, hex] -> Base.decode16!(hex, case: :lower)
          _ -> nil
        end,
      records: field_integer(body, "records"),
      marks: field_integer(body, "marks"),
      response_marks: length(:binary.matches(body, ~s("lt":"res")))
    }
  end

  defp field_integer(body, name) do
    case Regex.run(~r/"#{name}":(\d+)/, body) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  # nil when integrity is not checked. A body profile marks the request
  # once (Transform wraps it) or on every record (Script), and the answer
  # on the way back once either way (it is one element).
  defp upload_valid?(_answer, nil), do: nil
  defp upload_valid?(answer, {:sha256, hash}), do: answer.sha256 == hash

  defp upload_valid?(answer, {:marks, per, records}),
    do:
      answer.records == records and answer.marks == marks_expected(per, records) and
        answer.response_marks == 1

  defp download_valid?(_digest, nil), do: nil
  defp download_valid?(digest, {:sha256, hash}), do: digest.sha256 == hash

  defp download_valid?(digest, {:marks, per, records}),
    do: digest.marks == marks_expected(per, records)

  defp marks_expected(:one, _records), do: 1
  defp marks_expected(:each, records), do: records

  defp upload_file(nil, _method, _path, _size, _abort?, _ctx), do: {:error, nil, :no_connection}

  defp upload_file(conn, method, path, size, abort?, ctx) do
    headers =
      proxy_auth_headers(ctx) ++
        Common.get_test_headers() ++
        [
          {"content-type", "application/json"},
          {"content-length", Integer.to_string(size)}
        ]

    headers =
      case Mint.HTTP.protocol(conn) do
        :http1 -> [{"connection", "keep-alive"} | headers]
        :http2 -> headers
      end

    headers =
      case Process.get(:h2c_target_port) do
        nil -> headers
        target_port -> [{"host", "#{Common.target_host()}:#{target_port}"} | headers]
      end

    method = method |> to_string() |> String.upcase()
    stop_at = if abort?, do: div(size, 2), else: size

    with {:ok, conn, ref} <- Mint.HTTP.request(conn, method, path, headers, :stream),
         {:ok, conn, sent} <- send_payload(conn, ref, {size, 0, <<>>}, 0, stop_at) do
      if abort? do
        {:ok, conn} = Mint.HTTP.close(conn)
        {:aborted, conn, sent}
      else
        finish_upload(conn, ref)
      end
    else
      {:error, conn, reason} -> {:error, conn, reason}
    end
  end

  defp finish_upload(conn, ref) do
    start = System.monotonic_time(:millisecond)

    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} ->
        case receive_download(conn, ref, start, 0, nil, nil, nil, 0, []) do
          {:ok, conn, status, _bytes, ttfb, _hash, body} -> {:ok, conn, status, body, ttfb}
          {:error, conn, reason, _hash} -> {:error, conn, reason}
        end

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # The JSON payload, `stop_at` bytes of it, chunk after chunk; over HTTP/2
  # each write takes no more than the flow-control window, so a write can
  # end anywhere in a chunk and the next one goes on from there.
  # `{size, next_chunk, pending}`: the payload, the chunk to cut next, and
  # what is left of the current one.
  defp send_payload(conn, _ref, _source, sent, stop_at) when sent >= stop_at,
    do: {:ok, conn, sent}

  defp send_payload(conn, ref, {size, index, <<>>}, sent, stop_at),
    do: send_payload(conn, ref, {size, index + 1, JsonPayload.chunk(size, index)}, sent, stop_at)

  defp send_payload(conn, ref, {size, index, pending} = source, sent, stop_at) do
    case window(conn, ref) do
      :stream_gone ->
        {:error, conn, :stream_closed_mid_upload}

      0 ->
        case Mint.HTTP.recv(conn, 0, 60_000) do
          {:ok, conn, _responses} -> send_payload(conn, ref, source, sent, stop_at)
          {:error, conn, reason, _responses} -> {:error, conn, reason}
        end

      room ->
        take = Enum.min([byte_size(pending), room, stop_at - sent])
        <<piece::binary-size(^take), rest::binary>> = pending

        case Mint.HTTP.stream_request_body(conn, ref, piece) do
          {:ok, conn} -> send_payload(conn, ref, {size, index, rest}, sent + take, stop_at)
          {:error, conn, reason} -> {:error, conn, reason}
        end
    end
  end

  # A stream the peer already ended or reset has no window: the upload stops
  # there and reads whatever answer came.
  defp window(%Mint.HTTP2{} = conn, ref) do
    min(
      Mint.HTTP2.get_window_size(conn, :connection),
      Mint.HTTP2.get_window_size(conn, {:request, ref})
    )
  rescue
    ArgumentError -> :stream_gone
  end

  defp window(_conn, _ref), do: @upload_chunk

  defp build_download_result(
         i,
         status_code,
         bytes_received,
         ttfb,
         start_time,
         valid,
         path,
         ctx
       ) do
    elapsed = System.monotonic_time(:millisecond) - start_time
    success? = is_integer(status_code) and status_code >= 200 and status_code < 300
    endpoint = "#{ctx.protocol}://localhost:#{ctx.assigned_port}#{path}"

    if success? do
      {hash_valid, integrity_verified} =
        if ctx.expected, do: {valid, true}, else: {nil, false}

      %{
        status: :success,
        bytes_received: bytes_received,
        time_to_first_byte: ttfb,
        total_time: elapsed,
        response_time: elapsed,
        endpoint: endpoint,
        worker_id: ctx.worker_id,
        request_id: i,
        hash_valid: hash_valid,
        integrity_verified: integrity_verified
      }
    else
      %{
        status: :error,
        bytes_received: bytes_received,
        time_to_first_byte: ttfb,
        total_time: elapsed,
        response_time: elapsed,
        error: if(is_integer(status_code), do: "HTTP #{status_code}", else: "no_status_received"),
        error_type: if(is_integer(status_code), do: :http_error, else: :no_status),
        endpoint: endpoint,
        worker_id: ctx.worker_id,
        request_id: i,
        hash_valid: false,
        integrity_verified: false
      }
    end
  end

  defp build_download_error(i, reason, start_time, path, ctx) do
    elapsed = System.monotonic_time(:millisecond) - start_time

    %{
      status: :error,
      bytes_received: 0,
      time_to_first_byte: 0,
      total_time: elapsed,
      response_time: elapsed,
      error: inspect(reason),
      error_type: :download_failed,
      endpoint: "#{ctx.protocol}://localhost:#{ctx.assigned_port}#{path}",
      worker_id: ctx.worker_id,
      request_id: i,
      port: ctx.assigned_port,
      mode: ctx.mode,
      hash_valid: false,
      integrity_verified: false
    }
  end

  defp ensure_download_conn(conn, ctx) do
    if conn && Mint.HTTP.open?(conn) do
      conn
    else
      case connect(ctx.protocol, ctx.assigned_port, ctx.mode) do
        {:ok, new_conn} ->
          increment_new(ctx.protocol)
          new_conn

        {:error, _} ->
          nil
      end
    end
  end

  defp connect(:http, port, :direct) do
    increment_new(:http)

    Mint.HTTP.connect(:http, "localhost", port,
      mode: :passive,
      transport_opts: LoadTest.Setup.bind_opts()
    )
  end

  # The reverse door (047): straight to the reverse listener, Host and SNI
  # the site host; the site's upstream is the first mock port.
  defp connect(protocol, port, :proxy) when protocol in [:http, :https, :http2] do
    case LoadTest.Setup.reverse_site() do
      nil -> connect_forward(protocol, port)
      site -> connect_reverse(protocol, site)
    end
  end

  defp connect(:https, port, :direct) do
    increment_new(:https)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http1],
      transport_opts: LoadTest.Setup.bind_opts() ++ [verify: :verify_none]
    )
  end

  # HTTP/2 connections
  defp connect(:http2, port, :direct) do
    increment_new(:http2)

    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http2],
      transport_opts: LoadTest.Setup.bind_opts() ++ [verify: :verify_none]
    )
  end

  # HTTP/2 cleartext (h2c) — prior-knowledge: plain TCP with HTTP/2 framing.
  defp connect(:http2c, port, :direct) do
    increment_new(:http2c)

    Mint.HTTP.connect(:http, "localhost", port,
      mode: :passive,
      protocols: [:http2],
      transport_opts: LoadTest.Setup.bind_opts()
    )
  end

  # h2c through the proxy: connect *directly* to the proxy with HTTP/2
  # prior-knowledge, then route via the `host` header on each request.
  # Mint's `proxy:` option doesn't support h2c — it downgrades to HTTP/1.1
  # with absolute URIs, which an h2c-only tenant rejects as
  # "Protocol not allowed: protocol=http1". Matches the small-payload
  # h2c client in `http2_client.exs:768-776`.
  # NOTE: h2c prior-knowledge has NO credential path — source-IP auth only.
  # Basic-auth identity mode never reaches this branch (the harness skips
  # h2c-to-proxy protocols at startup in load_test.exs).
  defp connect(:http2c, port, :proxy) do
    increment_new(:http2c)

    case Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
           mode: :passive,
           transport_opts: LoadTest.Setup.bind_opts()
         ) do
      {:ok, conn} ->
        Process.put(:h2c_target_port, port)
        {:ok, conn}

      error ->
        error
    end
  end

  defp connect_forward(:http, port) do
    increment_new(:http)

    # Absolute-form requests through the proxy: in basic-auth identity mode
    # the proxy-authorization header is added per request (see download_file/4).
    # Under TLS/mTLS ingress (029) this dials the proxy over TLS — the
    # per-byte crypto cost of the client→proxy leg shows up here, in MB/s.
    Mint.HTTP.connect(:http, Common.target_host(), port,
      mode: :passive,
      proxy:
        {LoadTest.Setup.proxy_scheme(), @proxy_host, @proxy_port,
         LoadTest.Setup.proxy_conn_opts()}
    )
  end

  defp connect_forward(:https, port) do
    increment_new(:https)

    # Under TLS/mTLS ingress the CONNECT rides inside the proxy leg's TLS,
    # which Mint cannot dial — SecureTunnelClient drives the nested handshake.
    # Without this branch a `-P large` tunnel run would quietly reach the proxy
    # in PLAINTEXT and report it under an mTLS label.
    if LoadTest.Setup.proxy_ingress() != :none do
      LoadTest.SecureTunnelClient.connect(Common.target_host(), port,
        protocols: [:http1],
        mode: :passive
      )
    else
      # Basic-auth identity mode: proxy auth rides the CONNECT (proxy_headers).
      Mint.HTTP.connect(:https, Common.target_host(), port,
        mode: :passive,
        protocols: [:http1],
        proxy: {:http, @proxy_host, @proxy_port, [transport_opts: LoadTest.Setup.bind_opts()]},
        proxy_headers: LoadTest.Setup.proxy_auth_headers(),
        transport_opts: [
          verify: :verify_none,
          verify_fun: {fn _, _, state -> {:valid, state} end, []}
        ]
      )
    end
  end

  defp connect_forward(:http2, port) do
    increment_new(:http2)

    if LoadTest.Setup.proxy_ingress() != :none do
      LoadTest.SecureTunnelClient.connect(Common.target_host(), port,
        protocols: [:http2],
        mode: :passive
      )
    else
      # Basic-auth identity mode: proxy auth rides the CONNECT (proxy_headers).
      Mint.HTTP.connect(:https, Common.target_host(), port,
        mode: :passive,
        protocols: [:http2],
        proxy: {:http, @proxy_host, @proxy_port, [transport_opts: LoadTest.Setup.bind_opts()]},
        proxy_headers: LoadTest.Setup.proxy_auth_headers(),
        transport_opts: [
          verify: :verify_none,
          verify_fun: {fn _, _, state -> {:valid, state} end, []}
        ]
      )
    end
  end

  defp connect_reverse(protocol, site) do
    increment_new(protocol)
    sni = [verify: :verify_none, server_name_indication: String.to_charlist(site.host)]

    {scheme, port, transport, protocols} =
      case protocol do
        :http -> {:http, site.http_port, [], [:http1]}
        :https -> {:https, site.tls_port, sni, [:http1]}
        :http2 -> {:https, site.tls_port, sni, [:http2]}
      end

    Mint.HTTP.connect(scheme, {127, 0, 0, 1}, port,
      mode: :passive,
      hostname: site.host,
      protocols: protocols,
      transport_opts: LoadTest.Setup.bind_opts() ++ transport
    )
  end

  defp proxy_auth_headers(%{mode: :proxy, protocol: :http}) do
    if LoadTest.Setup.reverse_site(), do: [], else: LoadTest.Setup.proxy_auth_headers()
  end

  defp proxy_auth_headers(_ctx), do: []

  defp download_file(nil, _path, _start_time, _ctx), do: {:error, nil, :no_connection, nil}

  defp download_file(conn, path, start_time, ctx) do
    verify_integrity = ctx.verify_integrity
    # Only include connection header for HTTP/1.x - it's forbidden in HTTP/2
    # Phase 2: Start with test headers, plus per-request proxy auth for the
    # absolute-form plain-HTTP-through-proxy path (basic-auth identity mode).
    # CONNECT-tunneled variants authenticate at connect time instead.
    base_headers = proxy_auth_headers(ctx) ++ Common.get_test_headers()

    headers =
      case Mint.HTTP.protocol(conn) do
        :http1 -> [{"connection", "keep-alive"} | base_headers]
        :http2 -> base_headers
      end

    # h2c-through-proxy: connection is to the proxy (port 8888), so Mint
    # would default `host` to `localhost:8888`. Override with the real
    # target so the proxy routes to the correct upstream mock server.
    headers =
      case Process.get(:h2c_target_port) do
        nil -> headers
        target_port -> [{"host", "#{Common.target_host()}:#{target_port}"} | headers]
      end

    case Mint.HTTP.request(conn, "GET", path, headers, nil) do
      {:ok, conn, ref} ->
        # Initialize the streaming check (hash and marks) only if enabled
        hash_state = if verify_integrity, do: digest_init(), else: nil
        receive_download(conn, ref, start_time, 0, nil, hash_state, nil, 0)

      {:error, conn, reason} ->
        {:error, conn, reason, nil}
    end
  end

  defp receive_download(
         conn,
         ref,
         start_time,
         bytes_received,
         ttfb,
         hash_state,
         status_code,
         retries
       ),
       do:
         receive_download(
           conn,
           ref,
           start_time,
           bytes_received,
           ttfb,
           hash_state,
           status_code,
           retries,
           nil
         )

  # `body`: nil for a download (only hashed), a list to collect an upload's
  # small answer; a collecting call returns the body as a seventh element.
  defp receive_download(
         conn,
         _ref,
         _start_time,
         _bytes_received,
         _ttfb,
         _hash_state,
         _status_code,
         retries,
         _body
       )
       when retries > 1000 do
    {:error, conn, :timeout, nil}
  end

  defp receive_download(
         conn,
         ref,
         start_time,
         bytes_received,
         ttfb,
         hash_state,
         status_code,
         retries,
         body
       ) do
    # Use longer timeout for large files (60 seconds)
    case Mint.HTTP.recv(conn, 0, 60_000) do
      {:ok, conn, []} ->
        receive_download(
          conn,
          ref,
          start_time,
          bytes_received,
          ttfb,
          hash_state,
          status_code,
          retries + 1,
          body
        )

      {:ok, conn, responses} ->
        acc0 = {conn, status_code, bytes_received, ttfb, hash_state, false}

        {conn, status_code, bytes_received, ttfb, hash_state, done?} =
          Enum.reduce(responses, acc0, &reduce_download_response(&1, &2, ref, start_time))

        body = collect_body(body, responses, ref)
        slow_read(conn)

        if done?,
          do: finish_receive(conn, status_code, bytes_received, ttfb, hash_state, body),
          else:
            receive_download(
              conn,
              ref,
              start_time,
              bytes_received,
              ttfb,
              hash_state,
              status_code,
              0,
              body
            )

      {:error, conn, reason, _responses} ->
        {:error, conn, reason, nil}
    end
  end

  # L-5: a slow reader. Only through the proxy, and only for downloads: a
  # passive connection reads no more until the next recv, so the proxy's
  # send window to this client fills and its pacing has to hold.
  defp slow_read(_conn) do
    case Process.get(:large_mode) do
      :proxy ->
        ms = LoadTest.Setup.slow_reader_ms()
        if ms > 0, do: Process.sleep(ms)

      _direct ->
        :ok
    end
  end

  # A collecting call (an upload's answer) returns the body; a download its hash.
  defp finish_receive(conn, status_code, bytes_received, ttfb, _hash_state, body)
       when is_list(body),
       do: {:ok, conn, status_code, bytes_received, ttfb || 0, nil, IO.iodata_to_binary(body)}

  defp finish_receive(conn, status_code, bytes_received, ttfb, hash_state, nil) do
    final_hash = if hash_state, do: digest_final(hash_state), else: nil
    {:ok, conn, status_code, bytes_received, ttfb || 0, final_hash}
  end

  defp collect_body(nil, _responses, _ref), do: nil

  defp collect_body(body, responses, ref),
    do: [body | for({:data, ^ref, data} <- responses, do: data)]

  defp reduce_download_response(
         {:status, ref, new_status},
         {conn, _status, bytes, ttfb, hash, done?},
         ref,
         start_time
       ) do
    {conn, new_status, bytes, ttfb || elapsed_ms(start_time), hash, done?}
  end

  defp reduce_download_response(
         {:headers, ref, _headers},
         {conn, status, bytes, ttfb, hash, done?},
         ref,
         start_time
       ) do
    {conn, status, bytes, ttfb || elapsed_ms(start_time), hash, done?}
  end

  defp reduce_download_response(
         {:data, ref, data},
         {conn, status, bytes, ttfb, hash, done?},
         ref,
         start_time
       ) do
    new_hash = if hash, do: digest_update(hash, data), else: nil
    {conn, status, bytes + byte_size(data), ttfb || elapsed_ms(start_time), new_hash, done?}
  end

  defp reduce_download_response(
         {:done, ref},
         {conn, status, bytes, ttfb, hash, _},
         ref,
         _start_time
       ) do
    {conn, status, bytes, ttfb, hash, true}
  end

  defp reduce_download_response(_, acc, _ref, _start_time), do: acc

  defp elapsed_ms(start_time), do: System.monotonic_time(:millisecond) - start_time

  # =============================================================================
  # Payload integrity verification
  # =============================================================================

  # A download is hashed and its `"lt":"res"` marks counted as it streams;
  # which of the two is checked depends on the profile (`download_valid?/2`).
  defp digest_init,
    do: %{sha256: :crypto.hash_init(:sha256), marks: JsonPayload.counter(~s("lt":"res"))}

  defp digest_update(digest, data),
    do: %{
      sha256: :crypto.hash_update(digest.sha256, data),
      marks: JsonPayload.count(digest.marks, data)
    }

  defp digest_final(digest),
    do: %{sha256: :crypto.hash_final(digest.sha256), marks: JsonPayload.total(digest.marks)}

  # =============================================================================
  # Protocol-aware tracker helpers
  # =============================================================================

  # `:http2c` shares the HTTP/2 tracker with `:http2` — the main runner only
  # starts Http2Tracker for h2c, so falling through to Http1Tracker crashes
  # with `no process` (Http1Tracker was never started).
  @h2_protocols [:http2, :http2c]

  defp reset_tracker(p) when p in @h2_protocols, do: Http2Tracker.reset()
  defp reset_tracker(_protocol), do: Http1Tracker.reset()

  defp get_tracker_stats(p) when p in @h2_protocols do
    stats = Http2Tracker.get_stats()
    # Normalize HTTP/2 stats to same format as HTTP/1.1
    %{
      conn_reuse_rate: stats.h2_multiplex_ratio,
      conn_reused: stats.h2_requests,
      conn_new: stats.h2_connections
    }
  end

  defp get_tracker_stats(_protocol), do: Http1Tracker.get_stats()

  # HTTP/2 uses different terminology: connections instead of "new", requests instead of "reused"
  defp increment_new(p) when p in @h2_protocols, do: Http2Tracker.increment_connections()
  defp increment_new(_protocol), do: Http1Tracker.increment_new()

  defp increment_reused(p) when p in @h2_protocols, do: Http2Tracker.increment_requests()
  defp increment_reused(_protocol), do: Http1Tracker.increment_reused()
end
