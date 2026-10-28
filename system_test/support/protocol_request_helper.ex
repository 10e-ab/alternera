# Test files `Code.require_file` this helper directly, often before the
# bootstrap has loaded the identity modules it calls into. Requiring them
# here keeps the compile order independent of the caller (require_file is
# idempotent, so the bootstrap's own require of the same path is a no-op).
Code.require_file(Path.join(__DIR__, "test_request_headers.ex"))
Code.require_file(Path.join(__DIR__, "test_identity.ex"))

defmodule AlterneraProxy.SystemTest.ProtocolRequestHelper do
  @moduledoc """
  Protocol-agnostic request helper for system tests.

  Provides a unified interface for making HTTP requests through the proxy
  regardless of the underlying protocol (HTTP/1.1 or HTTP/2).

  ## Usage

      # Make a request using specified protocol
      {:ok, response, test_id} = make_request(
        protocol: :http1,
        method: :get,
        url: "http://localhost:4001/test"
      )

      # HTTP/2 request
      {:ok, response, test_id} = make_request(
        protocol: :http2,
        method: :post,
        url: "https://localhost:4001/test",
        body: "hello"
      )

  ## Protocol Options

    - `:http1` - Force HTTP/1.1 connection
    - `:http2` - Force HTTP/2 connection (requires HTTPS upstream or h2c support)
    - `:h2c` - HTTP/2 over cleartext (prior knowledge mode)
  """

  alias AlterneraProxy.SystemTest.RequestHeaders
  alias AlterneraProxy.SystemTest.TestIdentity

  # Bodies larger than this are sent via streaming to handle HTTP/2 flow control
  @large_body_streaming_threshold 50_000

  # Environment variable support for remote testing
  @proxy_host System.get_env("PROXY_HOST", "127.0.0.1")
  @proxy_port String.to_integer(System.get_env("PROXY_PORT", "8888"))
  @test_request_id_header "x-test-request-id"

  # Identity-aware source bind (feature 027): [ip: tuple] in ip mode, [] in
  # basic mode (proxy-authorization is injected instead).
  defp client_bind_opts(nil), do: []
  defp client_bind_opts(client_ip), do: [ip: client_ip]

  # Delegates to the shared module so both protocol_request_helper and
  # system_test_helper produce the same header set.
  # See RequestHeaders for the full list.
  defp get_test_headers, do: RequestHeaders.headers()

  @doc """
  Make a request through the proxy with the specified protocol.

  ## Options

    - `:protocol` - `:http1` or `:http2` (required)
    - `:method` - HTTP method as atom (default: `:get`)
    - `:url` - Target URL (required)
    - `:headers` - Additional headers as keyword list (default: [])
    - `:body` - Request body (default: nil)
    - `:timeout` - Request timeout in ms (default: 10_000)
    - `:client_ip` - Source IP for proxy auth (default: TestIdentity.client_ip/1 —
      {127, 0, 0, 3} in ip mode, no bind in basic mode)

  ## Returns

    - `{:ok, response, test_id}` where response has `:status`, `:headers`, `:body`, `:protocol`
    - `{:error, reason}`
  """
  def make_request(opts) do
    protocol = Keyword.fetch!(opts, :protocol)
    url = Keyword.fetch!(opts, :url)
    method = Keyword.get(opts, :method, :get)
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body)
    timeout = Keyword.get(opts, :timeout, 10_000)
    client_ip = Keyword.get(opts, :client_ip, TestIdentity.client_ip(:primary))

    # Generate test ID for tracking
    test_id = Keyword.get(opts, :test_id, generate_test_id())

    # Add test ID header and Phase 2 test tenant ID header
    headers = [{@test_request_id_header, test_id} | get_test_headers() ++ headers]

    uri = URI.parse(url)

    result =
      case protocol do
        :http1 ->
          make_http1_request(uri, method, headers, body, timeout, client_ip)

        :http2 ->
          make_http2_request(uri, method, headers, body, timeout, client_ip)

        :h2c ->
          # HTTP/2 over cleartext with prior knowledge
          make_h2c_request(
            uri.host,
            uri.port || 80,
            build_path(uri),
            method |> to_string() |> String.upcase(),
            headers,
            body,
            timeout,
            client_ip
          )

      end

    case result do
      {:ok, response} -> {:ok, response, test_id}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Protocol configurations for parameterized tests.

  Returns a list of protocol configurations suitable for use with
  ExUnit's `parameterize` option.

  ## Example

      use ExUnit.Case,
        async: false,
        parameterize: ProtocolRequestHelper.protocol_configs()

      test "handles GET requests", %{protocol: protocol, protocol_name: name} do
        # Test runs once per protocol
      end
  """
  def protocol_configs do
    [
      %{protocol: :http1, protocol_name: "HTTP/1.1", requires_https: false},
      %{protocol: :http2, protocol_name: "HTTP/2", requires_https: true}
    ]
  end

  @doc """
  Get protocol configurations that work with HTTP (non-TLS) upstream.

  HTTP/2 over cleartext (h2c) requires prior knowledge mode.

  In basic identity mode (TEST_AUTH_MODE=basic) the h2c entry is dropped:
  h2c prior-knowledge has no credential path (see identity-inventory.md),
  and parameterized modules can't tag a single parameter `requires_ip_auth`.
  """
  def http_protocol_configs do
    reject_h2c_inbound_in_basic_mode([
      %{protocol: :http1, protocol_name: "HTTP/1.1", requires_https: false},
      %{protocol: :h2c, protocol_name: "HTTP/2 (h2c)", requires_https: false}
    ])
  end

  # h2c prior-knowledge inbound has no credential path — in basic identity
  # mode drop those parameterize entries (the per-test equivalent of tagging
  # them requires_ip_auth, which `parameterize:` cannot express per entry).
  defp reject_h2c_inbound_in_basic_mode(configs) do
    if TestIdentity.mode() == :basic do
      Enum.reject(configs, fn config ->
        config[:protocol] in [:h2c, :http2_http1] or
          (config[:inbound_protocol] == :http2 and config[:upstream_scheme] == :http)
      end)
    else
      configs
    end
  end

  @doc """
  Get protocol configurations for HTTPS upstream testing.

  These test the proxy's ability to connect to TLS-secured upstreams.
  """
  def https_protocol_configs do
    [
      %{
        protocol: :http1_https,
        protocol_name: "HTTP/1.1 → HTTPS",
        inbound: :http1,
        outbound: :https,
        expected_client_protocol: "HTTP/1.1"
      },
      %{
        protocol: :http2_https,
        protocol_name: "HTTP/2 → HTTPS",
        inbound: :http2,
        outbound: :https,
        expected_client_protocol: "HTTP/2"
      }
    ]
  end

  @doc """
  Comprehensive protocol matrix for thorough testing.

  Tests combinations of inbound (client→proxy) and outbound (proxy→upstream).

  Protocol combinations:
  - http1_http1: HTTP/1.1 inbound, HTTP/1.1 outbound (standard proxy)
  - http2_http1: HTTP/2 inbound, HTTP/1.1 outbound (h2c client)
  - http1_http2: HTTP/1.1 inbound, HTTP/2 outbound (h2c to upstream)
  - http1_https: HTTP/1.1 CONNECT tunnel to HTTPS upstream
  - https2_https1: HTTPS/2 client via CONNECT, HTTPS/1.1 to upstream

  Note: For HTTPS upstream, we use HTTP/1.1 CONNECT tunneling. The client_protocol
  recorded is the protocol used for the initial proxy connection (HTTP/1.1 for CONNECT).
  """
  def full_protocol_matrix do
    # In basic identity mode the h2c-inbound combination (:http2_http1) is
    # dropped — h2c prior-knowledge has no credential path (identity-inventory.md).
    reject_h2c_inbound_in_basic_mode([
      # HTTP/1.1 inbound, HTTP/1.1 upstream (standard cleartext proxy)
      %{
        protocol: :http1_http1,
        protocol_name: "HTTP/1.1 → HTTP/1.1",
        inbound_protocol: :http1,
        outbound_protocol: :http1,
        upstream_scheme: :http,
        expected_client_protocol: "HTTP/1.1",
        expected_protocol_version: "HTTP/1.1"
      },
      # HTTP/2 inbound, HTTP/1.1 outbound (h2c client → HTTP/1.1 upstream)
      # Tests: h2c inbound support + HTTP/1.1 outbound
      %{
        protocol: :http2_http1,
        protocol_name: "HTTP/2 → HTTP/1.1",
        inbound_protocol: :http2,
        outbound_protocol: :http1,
        upstream_scheme: :http,
        expected_client_protocol: "HTTP/2",
        expected_protocol_version: "HTTP/1.1"
      },
      # HTTP/1.1 inbound, HTTP/2 outbound (HTTP/1.1 client → h2c upstream)
      # Tests: HTTP/1.1 inbound + h2c outbound support
      # Note: Must use :http2 explicitly to enable h2c (HTTP/2 over cleartext)
      %{
        protocol: :http1_http2,
        protocol_name: "HTTP/1.1 → HTTP/2",
        inbound_protocol: :http1,
        outbound_protocol: :http2,
        upstream_scheme: :h2c,
        expected_client_protocol: "HTTP/1.1",
        expected_protocol_version: "HTTP/2"
      },
      # HTTP/1.1 CONNECT tunnel to HTTPS upstream with HTTP/1.1 outbound
      # Tests: HTTPS tunneling with TLS, forced HTTP/1.1 to upstream
      %{
        protocol: :http1_https,
        protocol_name: "HTTP/1.1 CONNECT → HTTPS/1.1",
        inbound_protocol: :http1,
        outbound_protocol: :http1,
        upstream_scheme: :https,
        expected_client_protocol: "HTTP/1.1",
        expected_protocol_version: "HTTP/1.1"
      },
      # HTTPS/2 inbound → HTTPS/1.1 outbound
      # Client sends HTTPS/2 to proxy via CONNECT, proxy uses HTTPS/1.1 to upstream
      %{
        protocol: :https2_https1,
        protocol_name: "HTTPS/2 → HTTPS/1.1",
        inbound_protocol: :http2,
        outbound_protocol: :http1,
        upstream_scheme: :https,
        # CONNECT is always HTTP/1.1
        expected_client_protocol: "HTTP/1.1",
        expected_protocol_version: "HTTP/1.1"
      }
    ])
  end

  @doc """
  Cleartext-only protocol configurations (HTTP upstream).

  Use this when you don't need to test HTTPS upstream.
  """
  def cleartext_protocol_matrix do
    # In basic identity mode the h2c-inbound combination (:http2_http1) is
    # dropped — h2c prior-knowledge has no credential path (identity-inventory.md).
    reject_h2c_inbound_in_basic_mode([
      %{
        protocol: :http1_http1,
        protocol_name: "HTTP/1.1 → HTTP/1.1",
        inbound_protocol: :http1,
        outbound_protocol: :http1,
        upstream_scheme: :http,
        expected_client_protocol: "HTTP/1.1",
        expected_protocol_version: "HTTP/1.1"
      },
      %{
        protocol: :http2_http1,
        protocol_name: "HTTP/2 → HTTP/1.1",
        inbound_protocol: :http2,
        outbound_protocol: :http1,
        upstream_scheme: :http,
        expected_client_protocol: "HTTP/2",
        expected_protocol_version: "HTTP/1.1"
      }
    ])
  end

  # HTTP/1.1 request implementation
  defp make_http1_request(uri, method, headers, body, timeout, client_ip) do
    host = uri.host
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)
    path = build_path(uri)
    method_str = method |> to_string() |> String.upcase()
    scheme = if uri.scheme == "https", do: :https, else: :http

    headers = build_http1_headers(host, port, headers, body)

    # Cleartext forward-proxy requests carry proxy-authorization inline;
    # for HTTPS it rides the CONNECT via :proxy_headers (see connect opts).
    headers = if scheme == :http, do: add_default_proxy_auth(headers), else: headers

    connect_opts = build_http1_connect_opts(scheme, client_ip)

    case Mint.HTTP.connect(scheme, host, port, connect_opts) do
      {:ok, conn} ->
        result = do_mint_request(conn, method_str, path, headers, body, timeout)
        Mint.HTTP.close(conn)

        case result do
          {:ok, response} -> {:ok, Map.put(response, :protocol, :http1)}
          error -> error
        end

      {:error, reason} ->
        {:error, {:connect_failed, reason}}
    end
  end

  defp build_http1_headers(host, port, headers, body) do
    headers = [{"host", "#{host}:#{port}"} | headers]

    if body && byte_size(body) > 0 do
      [{"content-length", to_string(byte_size(body))} | headers]
    else
      headers
    end
  end

  defp build_http1_connect_opts(:https, client_ip) do
    proxy_opts = [transport_opts: client_bind_opts(client_ip)]

    [
      mode: :passive,
      proxy: {:http, @proxy_host, @proxy_port, proxy_opts},
      proxy_headers: TestIdentity.proxy_auth_headers(:primary),
      transport_opts: [verify: :verify_none],
      protocols: [:http1]
    ]
  end

  defp build_http1_connect_opts(:http, client_ip) do
    # Mint 1.10 hands the plain-HTTP proxy connection only these options, so
    # the passive mode `recv/3` needs must be set here as well. Not on the
    # HTTPS branch above: the tunnel reads the CONNECT reply from active-mode
    # messages and applies the host options after the upgrade.
    proxy_opts = [mode: :passive, transport_opts: client_bind_opts(client_ip)]

    [
      mode: :passive,
      proxy: {:http, @proxy_host, @proxy_port, proxy_opts}
    ]
  end

  # Inject the identity-mode default proxy-authorization header unless the
  # caller supplied one (nil auth means ip mode — nothing to add).
  defp add_default_proxy_auth(headers) do
    has_proxy_auth? =
      Enum.any?(headers, fn {k, _v} -> String.downcase(to_string(k)) == "proxy-authorization" end)

    case {has_proxy_auth?, TestIdentity.auth_header(:primary)} do
      {false, auth} when is_binary(auth) -> [{"proxy-authorization", auth} | headers]
      _ -> headers
    end
  end

  # HTTP/2 request implementation
  defp make_http2_request(uri, method, headers, body, timeout, client_ip) do
    host = uri.host
    port = uri.port || if(uri.scheme == "https", do: 443, else: 80)
    path = build_path(uri)
    method_str = method |> to_string() |> String.upcase()

    # For HTTP scheme, use h2c (HTTP/2 over cleartext with prior knowledge)
    if uri.scheme == "http" do
      make_h2c_request(host, port, path, method_str, headers, body, timeout, client_ip)
    else
      # HTTPS with ALPN negotiation - use Http2Client if available
      # For now, fall back to h2c approach with TLS
      make_https_h2_request(host, port, path, method_str, headers, body, timeout, client_ip)
    end
  end

  # HTTP/2 over HTTPS with ALPN
  defp make_https_h2_request(host, port, path, method, headers, body, timeout, client_ip) do
    # Add host header
    headers = [{"host", "#{host}:#{port}"} | headers]

    # Add content-length for bodies
    headers =
      if body && is_binary(body) && byte_size(body) > 0 do
        [{"content-length", to_string(byte_size(body))} | headers]
      else
        headers
      end

    # Connect through CONNECT tunnel with HTTP/2 ALPN
    proxy = {:http, @proxy_host, @proxy_port, [transport_opts: client_bind_opts(client_ip)]}

    connect_opts = [
      proxy: proxy,
      proxy_headers: TestIdentity.proxy_auth_headers(:primary),
      protocols: [:http2, :http1],
      transport_opts: [
        verify: :verify_none,
        verify_fun: {fn _, _, state -> {:valid, state} end, []},
        alpn_advertised_protocols: ["h2", "http/1.1"]
      ],
      mode: :passive
    ]

    case Mint.HTTP.connect(:https, host, port, connect_opts) do
      {:ok, conn} ->
        protocol = if conn.__struct__ == Mint.HTTP2, do: :http2, else: :http1

        result = do_mint_request(conn, method, path, headers, body, timeout)
        Mint.HTTP.close(conn)

        case result do
          {:ok, response} ->
            {:ok, Map.put(response, :protocol, protocol)}

          error ->
            error
        end

      {:error, reason} ->
        {:error, {:https_h2_connect_failed, reason}}
    end
  end

  # HTTP/2 over cleartext (h2c) with prior knowledge.
  #
  # T074 retired the legacy parse-and-reserialize H2 path that used to
  # service forward-proxy h2c clients (absolute-URI in `:path`). The
  # streaming holder can still serve h2c by way of the self-loop +
  # host-header override branch: send a relative `:path` and put the
  # real upstream in the `host` header. `Http2Handler.attempt_byte_faithful`
  # detects `:authority` pointing at the proxy itself and substitutes
  # the host header as the upstream target.
  defp make_h2c_request(host, port, path, method, headers, body, timeout, client_ip) do
    # h2c prior-knowledge inbound has NO credential path: the proxy
    # authenticates it by source IP only (identity-inventory.md, server-side
    # facts). Fail loudly instead of sending an unauthenticatable request.
    if TestIdentity.mode() == :basic do
      raise "h2c prior-knowledge has no credential path — tag callers requires_ip_auth " <>
              "(see specs/027-observatory-compiled-mode/identity-inventory.md)"
    end

    # Add host header (the upstream — the holder uses this as override
    # because `:authority` resolves to the proxy's own listening port).
    headers = [{"host", "#{host}:#{port}"} | headers]

    # Add content-length for bodies
    headers =
      if body && is_binary(body) && byte_size(body) > 0 do
        [{"content-length", to_string(byte_size(body))} | headers]
      else
        headers
      end

    # `client_bind_opts/1`, never a bare `[ip: client_ip]`: outside ip mode
    # there is no source bind (`TestIdentity.client_ip/1` → nil) and
    # `:gen_tcp.connect` answers `ip: nil` with :badarg — which surfaces as an
    # unexplained `** (exit) :badarg` in every h2c-parameterised test rather
    # than as a connection error.
    case Mint.HTTP2.connect(:http, @proxy_host, @proxy_port,
           transport_opts: client_bind_opts(client_ip),
           mode: :passive
         ) do
      {:ok, conn} ->
        result = do_mint_request(conn, method, path, headers, body, timeout)
        Mint.HTTP2.close(conn)

        case result do
          {:ok, response} ->
            {:ok, Map.put(response, :protocol, :http2)}

          error ->
            error
        end

      {:error, reason} ->
        {:error, {:h2c_connect_failed, reason}}
    end
  end

  # Perform request using Mint
  defp do_mint_request(conn, method, path, headers, body, timeout) do
    body = normalize_body(body)
    request_result = issue_mint_request(conn, method, path, headers, body)

    case request_result do
      {:ok, conn, ref} -> collect_response(conn, ref, timeout)
      {:error, _conn, reason} -> {:error, reason}
    end
  end

  defp normalize_body(nil), do: nil
  defp normalize_body(""), do: nil
  defp normalize_body(b), do: b

  defp issue_mint_request(conn, method, path, headers, body) do
    if streaming_required?(conn, body) do
      stream_body_request(conn, method, path, headers, body)
    else
      Mint.HTTP.request(conn, method, path, headers, body)
    end
  end

  defp streaming_required?(conn, body) do
    is_binary(body) and byte_size(body) > @large_body_streaming_threshold and
      Mint.HTTP.protocol(conn) == :http2
  end

  defp stream_body_request(conn, method, path, headers, body) do
    # Large HTTP/2 body — process pending WINDOW_UPDATE frames first, then stream
    # in 2KB chunks (stays safely under minimum possible window sizes).
    conn = drain_window_updates(conn)

    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} -> send_body_streaming(conn, ref, body, 2_048)
      error -> error
    end
  end

  # Stream body data in chunks to handle flow control
  #
  # WHY THIS IS NEEDED:
  # - Mint in passive mode (receive_mode: :passive) requires manual WINDOW_UPDATE processing
  # - Without manual recv() calls, the connection window exhausts and sends block
  # - Chunking + periodic recv() (see below) allows WINDOW_UPDATE frames to be processed
  # - This prevents "exceeds_window_size" errors and TestServer timeouts
  #
  # ALTERNATIVE: Use active mode (:once or :passive) which auto-processes WINDOW_UPDATEs,
  # but passive mode gives us more control over timing and is better for tests.
  # Process pending frames (WINDOW_UPDATE, SETTINGS ACK) in passive mode.
  # Without this, the connection window depletes across sequential requests.
  defp drain_window_updates(conn) do
    case Mint.HTTP.recv(conn, 0, 100) do
      {:ok, conn, _responses} -> drain_window_updates(conn)
      _ -> conn
    end
  end

  defp send_body_streaming(conn, ref, body, chunk_size) do
    # Use small chunks to avoid HTTP/2 flow control issues in passive mode
    # 512 bytes is very conservative and should always work
    send_body_chunks(conn, ref, body, 0, byte_size(body), chunk_size, 0)
  end

  @max_window_retries 100

  defp send_body_chunks(conn, ref, _body, offset, total, _chunk_size, _retries) when offset >= total do
    # All data sent - send final EOF to signal end of stream
    case Mint.HTTP.stream_request_body(conn, ref, :eof) do
      {:ok, conn} -> {:ok, conn, ref}
      error -> error
    end
  end

  defp send_body_chunks(_conn, _ref, _body, _offset, _total, _chunk_size, retries)
       when retries >= @max_window_retries do
    {:error, :window_size_retries_exhausted}
  end

  defp send_body_chunks(conn, ref, body, offset, total, chunk_size, retries) do
    # Calculate how much to send (last chunk may be smaller)
    remaining = total - offset
    current_chunk_size = min(chunk_size, remaining)

    # Extract and send chunk
    chunk = binary_part(body, offset, current_chunk_size)

    case Mint.HTTP.stream_request_body(conn, ref, chunk) do
      {:ok, conn} ->
        new_offset = offset + current_chunk_size
        # Drain WINDOW_UPDATEs periodically (every 8 chunks) to avoid blocking on every send
        chunk_number = div(new_offset, chunk_size)
        conn = if rem(chunk_number, 8) == 0, do: drain_window_updates(conn), else: conn

        send_body_chunks(conn, ref, body, new_offset, total, chunk_size, 0)

      {:error, _conn, %{reason: {:exceeds_window_size, _, _}}} ->
        # Window exhausted — wait for WINDOW_UPDATE from server
        conn = case Mint.HTTP.recv(conn, 0, 5000) do
          {:ok, new_conn, _} -> new_conn
          _ -> conn
        end
        # Retry the chunk with incremented counter
        send_body_chunks(conn, ref, body, offset, total, chunk_size, retries + 1)

      error ->
        error
    end
  end

  # Collect response with timeout
  defp collect_response(conn, ref, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_collect_response(conn, ref, deadline, %{status: nil, headers: [], body: []})
  end

  defp do_collect_response(conn, ref, deadline, acc) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 0)

    if remaining <= 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, remaining) do
        {:ok, conn, responses} ->
          {done, acc} = process_responses(responses, ref, acc)

          if done do
            {:ok, finalize_response(acc)}
          else
            do_collect_response(conn, ref, deadline, acc)
          end

        {:error, _conn, reason, _responses} ->
          {:error, reason}
      end
    end
  end

  defp process_responses(responses, ref, acc) do
    Enum.reduce(responses, {false, acc}, fn
      {:status, ^ref, status}, {done, acc} ->
        {done, %{acc | status: status}}

      {:headers, ^ref, headers}, {done, acc} ->
        {done, %{acc | headers: acc.headers ++ headers}}

      {:data, ^ref, data}, {done, acc} ->
        {done, %{acc | body: [data | acc.body]}}

      {:done, ^ref}, {_done, acc} ->
        {true, acc}

      _, {done, acc} ->
        {done, acc}
    end)
  end

  defp finalize_response(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: acc.body |> Enum.reverse() |> IO.iodata_to_binary()
    }
  end

  defp build_path(uri) do
    path = uri.path || "/"
    if uri.query, do: "#{path}?#{uri.query}", else: path
  end

  defp generate_test_id do
    "test-#{System.unique_integer([:positive])}-#{:rand.uniform(999_999)}"
  end
end
