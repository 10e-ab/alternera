# HTTP/1.1 client for load testing (HTTP and HTTPS)
# Uses Mint library directly for connection control
# This file is loaded via Code.require_file from the main load_test.exs

defmodule LoadTest.Http1Client do
  @moduledoc """
  HTTP/1.1 client for load testing HTTP and HTTPS endpoints.
  Uses Mint directly for explicit connection control and cleanup.
  """

  alias LoadTest.Common
  alias LoadTest.ConnectionTracker.Http1, as: Tracker

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))

  def run_scenario(
        protocol,
        concurrency,
        requests_per_iteration,
        num_ports,
        iterations,
        mode,
        ports,
        delay_ms \\ 0,
        http_methods \\ [:get],
        payload_mode \\ :small
      ) do
    # Reset telemetry counters before this scenario
    Tracker.reset()

    start_time = System.monotonic_time(:millisecond)

    # Calculate available ports for this scenario
    active_ports = Enum.take(ports, num_ports)

    # Calculate requests per worker per iteration
    requests_per_task = div(requests_per_iteration, concurrency)
    actual_total = concurrency * requests_per_task * iterations

    IO.puts("      Running #{iterations} iteration(s) of #{requests_per_task} requests/worker...")

    # Every worker keeps its connection for all iterations. Starting the workers
    # again for each one closed every connection, waited for the slowest and let
    # the proxy catch up in between, which a longer run is there to prevent.
    tasks =
      for i <- 1..concurrency do
        # Assign worker to a specific port (round-robin)
        assigned_port = Enum.at(active_ports, rem(i - 1, length(active_ports)))

        Task.async(fn ->
          Process.sleep(connect_wait_ms(i))

          run_requests(
            protocol,
            requests_per_task * iterations,
            i,
            assigned_port,
            mode,
            delay_ms,
            http_methods,
            payload_mode
          )
        end)
      end

    # A delayed run lasts at least a delay per request
    timeout = (120_000 + requests_per_task * delay_ms) * iterations
    all_results = Enum.flat_map(tasks, &Task.await(&1, timeout))

    end_time = System.monotonic_time(:millisecond)
    duration = end_time - start_time

    # Get telemetry-based connection reuse counts
    conn_stats = Tracker.get_stats()

    IO.puts("      Completed #{length(all_results)} requests in #{iterations} iteration(s)")

    Common.analyze_results([all_results], duration, actual_total, conn_stats)
  end

  # Connections open 250 at a time, 20 ms apart. A kernel queues a limited number
  # until the server accepts them (1,024 on macOS) and resets the rest.
  defp connect_wait_ms(worker_id), do: div(worker_id - 1, 250) * 20

  defp run_requests(
         protocol,
         count,
         worker_id,
         assigned_port,
         mode,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    # Establish connection once and reuse for all requests
    case connect(protocol, assigned_port, mode) do
      {:ok, conn} ->
        {results, conn} =
          run_requests_on_conn(
            conn,
            protocol,
            count,
            worker_id,
            assigned_port,
            mode,
            delay_ms,
            http_methods,
            payload_mode
          )

        # Close connection when done
        if conn && Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
        results

      {:error, reason} ->
        # Return error results for all requests
        for i <- 1..count do
          %{
            status: :error,
            response_time: 0,
            error: inspect(reason),
            error_type: :connect_failed,
            bytes_received: 0,
            endpoint: "#{protocol}://localhost:#{assigned_port}",
            worker_id: worker_id,
            request_id: i,
            mode: mode
          }
        end
    end
  end

  defp run_requests_on_conn(
         conn,
         protocol,
         count,
         worker_id,
         assigned_port,
         mode,
         delay_ms,
         http_methods,
         payload_mode
       ) do
    ctx = %{
      protocol: protocol,
      worker_id: worker_id,
      assigned_port: assigned_port,
      mode: mode,
      delay_ms: delay_ms,
      http_methods: http_methods,
      payload_mode: payload_mode
    }

    Enum.reduce(1..count, {[], conn}, fn i, {results, conn} ->
      run_one_request(i, conn, ctx, results)
    end)
    |> then(fn {results, conn} -> {Enum.reverse(results), conn} end)
  end

  defp run_one_request(i, conn, ctx, results) do
    if ctx.delay_ms > 0 and i > 1, do: Process.sleep(ctx.delay_ms)

    {method, path, body} = pick_request(i, ctx.http_methods, ctx.payload_mode)
    start_time = System.monotonic_time(:millisecond)

    case make_request(conn, path, method, body, ctx) do
      {:ok, conn, status_code, bytes_received} ->
        result =
          build_response_result(i, method, path, status_code, bytes_received, start_time, ctx)

        Tracker.increment_reused()
        {[result | results], conn}

      {:error, conn, reason} ->
        result = build_error_result(i, method, path, reason, start_time, ctx)
        conn = ensure_conn(conn, ctx.protocol, ctx.assigned_port, ctx.mode)
        {[result | results], conn}
    end
  end

  defp build_response_result(i, method, path, status_code, bytes_received, start_time, ctx) do
    end_time = System.monotonic_time(:millisecond)
    success? = is_integer(status_code) and status_code >= 200 and status_code < 300
    endpoint = "#{method} #{ctx.protocol}://localhost:#{ctx.assigned_port}#{path}"

    if success? do
      %{
        status: :success,
        ended_at: end_time,
        response_time: end_time - start_time,
        status_code: status_code,
        bytes_received: bytes_received,
        endpoint: endpoint,
        worker_id: ctx.worker_id,
        request_id: i
      }
    else
      %{
        status: :error,
        response_time: end_time - start_time,
        error: "HTTP #{status_code}",
        error_type: :http_error,
        status_code: status_code,
        bytes_received: bytes_received,
        endpoint: endpoint,
        worker_id: ctx.worker_id,
        request_id: i,
        mode: ctx.mode
      }
    end
  end

  defp build_error_result(i, method, path, reason, start_time, ctx) do
    end_time = System.monotonic_time(:millisecond)
    port_count = length(:erlang.ports())

    if System.get_env("LOAD_TEST_VERBOSE") == "1" do
      IO.puts(
        "      ⚠ Worker #{ctx.worker_id} req #{i}: #{inspect(reason)} (#{port_count} ports open)"
      )
    end

    %{
      status: :error,
      response_time: end_time - start_time,
      error: inspect(reason),
      error_type: :request_failed,
      bytes_received: 0,
      endpoint: "#{method} #{ctx.protocol}://localhost:#{ctx.assigned_port}#{path}",
      worker_id: ctx.worker_id,
      request_id: i,
      mode: ctx.mode,
      port_count_at_error: port_count
    }
  end

  defp ensure_conn(conn, protocol, assigned_port, mode) do
    if conn && Mint.HTTP.open?(conn) do
      conn
    else
      case connect(protocol, assigned_port, mode) do
        {:ok, new_conn} ->
          Tracker.increment_new()
          new_conn

        {:error, _} ->
          nil
      end
    end
  end

  defp connect(:http, port, :direct) do
    Tracker.increment_new()

    Mint.HTTP.connect(:http, "localhost", port,
      mode: :passive,
      transport_opts: LoadTest.Setup.bind_opts()
    )
  end

  defp connect(protocol, port, :proxy) when protocol in [:http, :https] do
    case LoadTest.Setup.reverse_site() do
      nil -> connect_forward(protocol, port)
      site -> connect_reverse(protocol, site)
    end
  end

  defp connect(:https, port, :direct) do
    Tracker.increment_new()

    # Force HTTP/1.1 to avoid HTTP/2 negotiation (we have a separate HTTP/2 client)
    Mint.HTTP.connect(:https, "localhost", port,
      mode: :passive,
      protocols: [:http1],
      transport_opts: LoadTest.Setup.bind_opts() ++ [verify: :verify_none]
    )
  end

  defp connect_forward(:http, port) do
    Tracker.increment_new()

    # Absolute-form requests through the proxy: in basic-auth identity mode
    # the proxy-authorization header is added per request (see make_request/5).
    # Under TLS/mTLS ingress (029) the same call dials the proxy over TLS —
    # Mint's UnsafeProxy path carries it, and the client certificate rides in
    # the proxy tuple's transport opts.
    Mint.HTTP.connect(:http, Common.target_host(), port,
      mode: :passive,
      proxy:
        {LoadTest.Setup.proxy_scheme(), @proxy_host, @proxy_port,
         LoadTest.Setup.proxy_conn_opts()}
    )
  end

  defp connect_forward(:https, port) do
    Tracker.increment_new()

    # CONNECT + inner TLS through a TLS proxy is TLS-in-TLS, which Mint
    # refuses outright ("nested SSL sessions are not supported"), so the
    # tunnel is driven by hand and Mint adopts the resulting socket.
    if LoadTest.Setup.proxy_ingress() != :none do
      LoadTest.SecureTunnelClient.connect(Common.target_host(), port,
        protocols: [:http1],
        mode: :passive
      )
    else
      connect_https_via_plain_proxy(port)
    end
  end

  # The reverse door (047): the listener is the site's, the request target
  # relative, and Host and SNI the site host. No proxy credentials: the site
  # decides the tenant.
  defp connect_reverse(protocol, site) do
    Tracker.increment_new()

    {scheme, port, tls} =
      if protocol == :https,
        do:
          {:https, site.tls_port,
           [verify: :verify_none, server_name_indication: String.to_charlist(site.host)]},
        else: {:http, site.http_port, []}

    Mint.HTTP.connect(scheme, {127, 0, 0, 1}, port,
      mode: :passive,
      hostname: site.host,
      protocols: [:http1],
      transport_opts: LoadTest.Setup.bind_opts() ++ tls
    )
  end

  defp connect_https_via_plain_proxy(port) do
    # Force HTTP/1.1 to avoid HTTP/2 negotiation (we have a separate HTTP/2 client)
    # Need explicit verify_fun to accept proxy's generated certificates
    # In basic-auth identity mode the proxy-authorization header rides the
    # CONNECT via Mint's proxy_headers (one auth covers the whole tunnel).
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

  defp make_request(nil, _path, _method, _body, _ctx), do: {:error, nil, :no_connection}

  defp make_request(conn, path, method, body, ctx) do
    # Phase 2: Include test headers for remote testing
    headers =
      proxy_auth_headers(ctx) ++ Common.get_test_headers() ++ [{"connection", "keep-alive"}]

    headers =
      if body do
        [{"content-type", "application/json"} | headers]
      else
        headers
      end

    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        receive_response(conn, ref, nil)

      {:error, conn, reason} ->
        {:error, conn, reason}
    end
  end

  # Plain-HTTP-through-proxy sends absolute-form requests, so proxy auth
  # (basic-auth identity mode) must ride each request. HTTPS-through-proxy
  # authenticates once on the CONNECT (see connect/3); direct connections
  # never carry proxy auth.
  defp proxy_auth_headers(%{mode: :proxy, protocol: :http}) do
    if LoadTest.Setup.reverse_site(), do: [], else: LoadTest.Setup.proxy_auth_headers()
  end

  defp proxy_auth_headers(_ctx), do: []

  defp receive_response(conn, ref, status, retries \\ 0, bytes_acc \\ 0)

  defp receive_response(conn, _ref, _status, retries, _bytes_acc) when retries > 100 do
    {:error, conn, :timeout}
  end

  defp receive_response(conn, ref, status, retries, bytes_acc) do
    case Mint.HTTP.recv(conn, 0, 5_000) do
      {:ok, conn, []} ->
        # No data yet, retry
        receive_response(conn, ref, status, retries + 1, bytes_acc)

      {:ok, conn, responses} ->
        {conn, status, done?, bytes} =
          Enum.reduce(responses, {conn, status, false, 0}, fn
            {:status, ^ref, new_status}, {conn, _, done?, bytes} ->
              {conn, new_status, done?, bytes}

            {:data, ^ref, data}, {conn, status, done?, bytes} ->
              {conn, status, done?, bytes + byte_size(data)}

            {:done, ^ref}, {conn, status, _, bytes} ->
              {conn, status, true, bytes}

            _, acc ->
              acc
          end)

        total_bytes = bytes_acc + bytes

        if done? do
          {:ok, conn, status || 200, total_bytes}
        else
          receive_response(conn, ref, status, 0, total_bytes)
        end

      {:error, conn, reason, _responses} ->
        {:error, conn, reason}
    end
  end

  # Pick endpoint path, method, and optional body
  # Returns {method, path, body} tuple
  defp pick_request(request_index, http_methods, payload_mode) do
    # Build endpoint configs based on allowed methods and payload mode
    endpoint_configs = build_endpoint_configs(http_methods, request_index, payload_mode)

    Enum.at(endpoint_configs, rem(request_index - 1, length(endpoint_configs)))
  end

  # Build endpoint configurations based on allowed HTTP methods and payload mode
  # :small = fast endpoints with small responses (~100 bytes)
  # :medium = medium payloads (~73KB request/response bodies)
  defp build_endpoint_configs(http_methods, request_index, payload_mode) do
    configs =
      Enum.flat_map([:get, :post, :put, :patch, :delete], fn method ->
        if method in http_methods,
          do: configs_for_method(method, request_index, payload_mode),
          else: []
      end)

    if configs == [], do: [{"GET", "/fast", nil}], else: configs
  end

  defp configs_for_method(:get, _idx, :small) do
    [
      {"GET", "/fast", nil},
      {"GET", "/json", nil},
      {"GET", "/list", nil}
    ]
  end

  defp configs_for_method(:get, _idx, :medium) do
    [
      {"GET", "/medium", nil},
      {"GET", "/medium", nil},
      {"GET", "/json", nil}
    ]
  end

  defp configs_for_method(:post, _idx, :small) do
    [
      {"POST", "/small", small_json_body()},
      {"POST", "/small", small_json_body()}
    ]
  end

  defp configs_for_method(:post, _idx, :medium) do
    [
      {"POST", "/medium", medium_json_body()},
      {"POST", "/medium", medium_json_body()}
    ]
  end

  defp configs_for_method(:put, idx, :small) do
    [{"PUT", "/small/#{idx}", update_json_body(idx)}]
  end

  defp configs_for_method(:put, idx, :medium) do
    [{"PUT", "/medium/#{idx}", medium_json_body()}]
  end

  defp configs_for_method(:patch, idx, :small) do
    [{"PATCH", "/small/#{idx}", patch_json_body()}]
  end

  defp configs_for_method(:patch, idx, :medium) do
    [{"PATCH", "/medium/#{idx}", medium_json_body()}]
  end

  defp configs_for_method(:delete, idx, _payload_mode) do
    [{"DELETE", "/small/#{idx}", nil}]
  end

  # Every body is a JSON array (spec 047): the pipeline profiles' body
  # steps stream over a root array.

  # Small JSON body for POST requests (two records, ~150 bytes)
  defp small_json_body do
    now = System.system_time(:millisecond)

    Jason.encode!([
      %{id: 1, name: "Test User", email: "test@example.com", timestamp: now},
      %{id: 2, name: "Other User", email: "other@example.com", timestamp: now}
    ])
  end

  # Medium JSON body for POST/PUT/PATCH requests (~73KB)
  defp medium_json_body do
    Jason.encode!(Enum.map(1..100, &%{id: &1, content: String.duplicate("x", 700)}))
  end

  # Update body for PUT requests
  defp update_json_body(id) do
    Jason.encode!([
      %{
        id: id,
        name: "Updated User #{id}",
        email: "updated#{id}@example.com",
        updated_at: System.system_time(:millisecond)
      }
    ])
  end

  # Partial update body for PATCH requests
  defp patch_json_body do
    Jason.encode!([%{id: 1, status: "active", modified: true}])
  end

  # =============================================================================
  # Display functions for HTTP/1.1 specific metrics
  # =============================================================================

  def display_connection_stats(direct, proxy) do
    IO.puts(String.duplicate("-", 80))

    IO.puts(
      Common.format_row([
        "Conn reuse rate",
        "#{direct.conn_reuse_rate}%",
        "#{proxy.conn_reuse_rate}%",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "Reused conns",
        "#{direct.conn_reused}",
        "#{proxy.conn_reused}",
        "-"
      ])
    )

    IO.puts(
      Common.format_row([
        "New conns",
        "#{direct.conn_new}",
        "#{proxy.conn_new}",
        "-"
      ])
    )
  end

  def display_no_proxy_connection_stats(direct) do
    IO.puts(String.duplicate("-", 80))
    IO.puts(Common.format_row(["Conn reuse rate", "#{direct.conn_reuse_rate}%", "N/A", "N/A"]))
    IO.puts(Common.format_row(["Reused conns", "#{direct.conn_reused}", "N/A", "N/A"]))
    IO.puts(Common.format_row(["New conns", "#{direct.conn_new}", "N/A", "N/A"]))
  end

  def display_summary(protocol) do
    IO.puts("\n💡 SUMMARY:")

    case protocol do
      :http ->
        IO.puts("   HTTP through proxy includes processing overhead:")
        IO.puts("   - Request parsing and routing")
        IO.puts("   - Database recording (async)")
        IO.puts("   - Rule matching and transformations")

      :https ->
        IO.puts("   HTTPS through proxy includes SSL termination overhead:")
        IO.puts("   - Client -> Proxy: SSL handshake + encryption")
        IO.puts("   - Proxy -> Upstream: SSL handshake + encryption")
        IO.puts("   - Certificate generation for intercepted domains")
    end

    IO.puts("")
    IO.puts("   📌 Payload modes (-P option):")
    IO.puts("   - small: /fast, /json, /list (JSON arrays, ~100B-700B)")
    IO.puts("   - medium: /medium endpoints (~73KB request/response bodies)")
    IO.puts("   - large: /payload/:size_mb (1-100MB file transfers)")
    IO.puts("")
    IO.puts("   📌 HTTP method endpoints:")
    IO.puts("   - GET: endpoints vary by payload mode")
    IO.puts("   - POST: /small or /medium depending on -P option")
    IO.puts("   - PUT/PATCH: /small/:id or /medium/:id depending on -P option")
    IO.puts("   - DELETE: /small/:id (delete operations)")
    IO.puts("   Use --methods to select which methods to test (default: get)")
    IO.puts("")
    IO.puts("   📌 Connection reuse optimization:")
    IO.puts("   - Each worker is assigned to a specific port (round-robin)")
    IO.puts("   - All requests from a worker go to the same port")

    keep_alive_type = if protocol == :http, do: "HTTP", else: "HTTPS"
    IO.puts("   - This maximizes #{keep_alive_type} keep-alive connection reuse")
    IO.puts("   - Using Mint directly for explicit connection control")
  end
end
