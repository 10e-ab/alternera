defmodule Alternera.Proxy.Connect do
  @moduledoc """
  CONNECT / HTTPS-MITM ingress and the blind passthrough tunnel.

  Extracted from `HttpProxyServer` (feature 024, Stage 3) as a pure refactor.
  Owns the forward-proxy CONNECT front door: target parsing, passthrough vs.
  intercept routing, TLS-MITM handshake + ALPN, the unified tunnel loop, the
  mock/test SSL island, and dispatch of the decrypted inner request to the
  streaming codecs (`Streaming.Forwarder` / `Http2Handler`).

  Entry point: `handle_connect_request/3`, invoked by `HttpProxyServer` once a
  CONNECT has authenticated. Shared low-level helpers live in `ProxyHelpers`;
  the front-door H1 re-entry (plain HTTP seen inside a tunnel) is carried
  explicitly as `request_data.h1_dispatch` (set by `HttpProxyServer` before
  entry, to avoid a `Connect` -> `HttpProxyServer` module cycle).
  """
  require Logger
  alias Alternera.CallCounts
  alias Alternera.HeaderUtils
  alias Alternera.LogSafe
  alias Alternera.Proxy.BridgePolicy
  alias Alternera.Proxy.CertificateError
  alias Alternera.Proxy.CertificateErrorRecorder
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ExchangeBuffer
  alias Alternera.Proxy.Http2Handler
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.PassthroughStatsCollector
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.RecordingOutage
  alias Alternera.Proxy.Response
  alias Alternera.Proxy.Streaming.Forwarder
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.HeaderFold
  alias Alternera.Proxy.Streaming.PathSelector
  alias Alternera.Proxy.TlsBodyDrain
  alias Alternera.Proxy.TlsHandshakeParser
  alias Alternera.Proxy.TlsInfoExtractor
  alias Alternera.RateLimiting.RateLimitChecker
  alias Alternera.Settings.Defaults
  alias Alternera.SSL.CertificateManager
  alias Alternera.SSL.KeyExchange
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SsrfProtection

  # File streaming chunk size for mocked SSL file responses.
  @file_stream_chunk_size 64 * 1024

  # These defaults match config.exs :proxy_defaults and are only used as
  # last-resort fallbacks when no config is present (e.g. in tests).
  # In production, values come from Defaults which reads :proxy_defaults.
  # A request body at or past this size is drained, not read (see
  # read_ssl_body/2).
  defp streaming_threshold do
    :persistent_term.get(
      {Alternera.Proxy.HttpProxyServer, :streaming_threshold},
      Defaults.body_inline_threshold_bytes()
    )
  end

  defp get_content_length(headers) do
    Enum.find_value(headers, nil, fn {key, value} ->
      if HeaderUtils.lower?(key, "content-length") do
        case Integer.parse(to_string(value)) do
          {length, _} -> length
          :error -> nil
        end
      end
    end)
  end

  def handle_connect_request(socket, request_data, _connection_id) do
    request_start_time = System.monotonic_time(:microsecond)

    user_id = Map.get(request_data, :user_id)
    auth_info = Map.get(request_data, :auth_info, %{})

    # A tunnel serves what goes through it as the client that opened it: a
    # change to that client closes it (`ConnectionTracker.close_client_connections/2`).
    ConnectionTracker.tag_current_client(Map.get(auth_info, :client_id))

    {host, port} = parse_connect_target(request_data.uri)

    # The host is dialed, resolved and minted a certificate for, and each of
    # those converts it with `String.to_charlist/1`, which raises on bytes
    # that are not valid UTF-8. Refuse a target that is not a hostname or an
    # IP literal here, before anything downstream reads it. The TLS leg does
    # the same in `SecureIngress.parse_connect_head/1`.
    if H1Grammar.connect_host?(host) do
      # Combined log line with all relevant info (connection_id comes from Logger metadata)
      auth_method = Map.get(auth_info, :method, "unknown")
      display_name = Map.get(auth_info, :display_name, "-")
      tenant_id = Map.get(auth_info, :tenant_id) || "-"
      user_display = user_id || "-"
      client_ip = request_data.client_ip

      # auth_method flows via auth_info to record_inbound_connection_open

      Logger.debug(
        "[CONNECT] #{host}:#{port} ✓ #{auth_method}/#{display_name} (ip: #{client_ip}, user: #{user_display}, tenant: #{tenant_id})"
      )

      route_connect_request(
        socket,
        request_data,
        host,
        port,
        request_start_time,
        user_id,
        auth_info
      )
    else
      Logger.warning(
        "[CONNECT] refused: target host #{inspect(host)} is not a hostname or an IP literal " <>
          "(from #{request_data.client_ip})"
      )

      ProxyHelpers.send_error_response(socket, 400, "Bad Request")
      ProxyHelpers.close_socket(socket)
    end
  end

  defp parse_connect_target({_scheme, host, port}) when is_integer(port), do: {host, port}

  defp parse_connect_target({_scheme, host, port}) when is_binary(port),
    do: {host, safe_parse_port(port)}

  defp parse_connect_target(host_port) when is_binary(host_port),
    do: parse_host_port_string(host_port)

  defp parse_connect_target(other), do: parse_host_port_string(to_string(other))

  defp parse_host_port_string("[" <> rest = host_port) do
    # Bracketed IPv6 literal authority, e.g. "[::1]:8443" or "[::1]". Splitting
    # on every ":" would shatter the address, so peel the bracketed host first.
    case String.split(rest, "]", parts: 2) do
      [ipv6, ""] -> {ipv6, 443}
      [ipv6, ":" <> port_str] -> {ipv6, safe_parse_port(port_str)}
      _ -> invalid_host_port(host_port)
    end
  end

  defp parse_host_port_string(host_port) do
    case String.split(host_port, ":") do
      [host, port_str] ->
        {host, safe_parse_port(port_str)}

      [host] ->
        {host, 443}

      _ ->
        invalid_host_port(host_port)
    end
  end

  defp invalid_host_port(host_port) do
    Logger.error("Invalid host:port format: #{host_port}")
    {host_port, 443}
  end

  defp safe_parse_port(port_str) do
    case Integer.parse(port_str) do
      {port, _} when port > 0 and port <= 65_535 -> port
      _ -> 443
    end
  end

  # A CONNECT opens a tunnel; a draft is named on the request inside it. One
  # named on the CONNECT itself is refused (`Proxy.DraftCall`), because the
  # requests in the tunnel would run Live.
  defp route_connect_request(
         socket,
         %{presented_draft: _} = request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    ProxyHelpers.send_to_socket(socket, draft_refusal_response())

    record_refused_connect_exchange(request_data, host, port, {:draft_header, :connect}, %{
      tenant_id: Map.get(auth_info, :tenant_id),
      user_id: user_id,
      auth_info: auth_info,
      connect_start: request_start_time
    })

    ProxyHelpers.close_socket(socket)
  end

  defp route_connect_request(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    case TestHook.check_test_header(request_data.headers) do
      {:test_id, test_id} ->
        Logger.debug("[CONNECT] 🎭 TEST CONNECT detected for test ID: #{test_id}")

        handle_mocked_connect(
          socket,
          request_data,
          host,
          port,
          test_id,
          request_start_time,
          user_id,
          auth_info
        )

      action
      when action == :no_header or
             (is_tuple(action) and elem(action, 0) in [:auto_create, :auto_update, :auto_delete]) ->
        # Auto-mock headers on CONNECT are ignored — they're checked per-request
        # inside the SSL tunnel to avoid persisting for the entire tunnel lifetime
        handle_non_test_connect(
          socket,
          request_data,
          host,
          port,
          request_start_time,
          user_id,
          auth_info
        )
    end
  end

  defp handle_non_test_connect(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    if should_intercept_connect?(tenant_id, host, auth_info) do
      Logger.debug("[CONNECT] Intercepting traffic for #{host}:#{port} (host not ignored)")

      handle_connect_with_protocol_detection(
        socket,
        request_data,
        host,
        port,
        request_start_time,
        user_id,
        auth_info
      )
    else
      handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
    end
  end

  @doc """
  Whether a CONNECT to `host` should be intercepted (MITM) or tunneled blind.

  Public because the secure ingress (feature 029 Amendment 5) must make the
  SAME decision for CONNECTs arriving inside its TLS leg — the interception
  policy is a tenant/host property, never a property of which leg the request
  came in on.
  """
  def should_intercept_connect?(tenant_id, host, auth_info) do
    cond do
      # Internal traffic — host-bound probes, token fetches, and replay-via-proxy
      # — is ALWAYS intercepted, regardless of the tenant's ignored_hosts /
      # record_selected config. Two reasons:
      #
      #   1. SECURITY (025): these clients skip inner-TLS verification
      #      (`verify: :verify_none`) on the assumption that the tunnel
      #      terminates at our forged MITM leaf. If such a connection instead
      #      fell through to raw passthrough, that verify_none would apply to the
      #      REAL upstream, letting an on-path attacker present any cert and
      #      capture the OAuth credentials we inject. Forcing interception keeps
      #      that assumption true (fail-safe by construction).
      #   2. Recording: `record_exchange` is only honored on the intercepted
      #      path, so a passthrough'd probe would never be recorded.
      Map.get(auth_info, :method) == "internal" ->
        true

      # No tenant context: nothing to record against, so don't intercept.
      is_nil(tenant_id) ->
        false

      # BREAKING CHANGE (vs previous behavior): Previously, CONNECT tunnels were only
      # intercepted when pipelines existed for the host. Now all non-ignored hosts
      # are intercepted so HTTPS exchanges are recorded for record_all tenants.
      # Tenants wanting transparent passthrough should add hosts to ignored_hosts.
      #
      # Pipelines can still selectively skip recording for specific hosts,
      # but that happens after interception (requires decrypted traffic to evaluate rules).
      true ->
        not ProxyHelpers.should_ignore_host?(host, tenant_id)
    end
  end

  defp handle_connect_with_protocol_detection(
         socket,
         request_data,
         host,
         port,
         request_start_time,
         user_id,
         auth_info
       ) do
    # Intercept traffic to detect protocol (TLS, HTTP, etc.)
    # This allows us to inspect and record both HTTP and HTTPS requests
    Logger.debug("[CONNECT] Intercepting traffic for #{host}:#{port} to detect protocol")

    # Use intercepted mode for protocol detection
    handle_intercepted_connect(
      socket,
      request_data,
      host,
      port,
      request_start_time,
      user_id,
      auth_info
    )
  end

  defp handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data) do
    case refuse_in_outage(Map.get(auth_info, :tenant_id)) do
      {:refuse, response} ->
        ProxyHelpers.send_to_socket(socket, response)
        :gen_tcp.close(socket)
        :error

      :ok ->
        open_passthrough_tunnel(socket, host, port, user_id, auth_info, request_data)
    end
  end

  defp open_passthrough_tunnel(socket, host, port, user_id, auth_info, request_data) do
    tenant_id = Map.get(auth_info, :tenant_id)
    # The address resolved at the door: behind a PROXY protocol front the
    # socket's own is the load balancer's.
    client_ip = request_data.client_ip
    count_passthrough_connection(tenant_id, host, port, client_ip)

    connect_start = System.monotonic_time(:microsecond)

    # SECURITY (SSRF): a blind tunnel dials exactly the CONNECT authority, so
    # the allowlist check and the dial are one step — see dial_passthrough/3.
    case dial_passthrough(host, port, label: "[CONNECT]", client_ip: client_ip) do
      {:ok, upstream_socket} ->
        establish_passthrough_tunnel(
          socket,
          upstream_socket,
          host,
          port,
          client_ip,
          tenant_id,
          auth_info
        )

      {:error, {:ssrf_blocked, _} = reason} ->
        ProxyHelpers.send_to_socket(socket, ssrf_refusal_response())

        # Recorded after the answer, as the failed dial below is: a refused
        # tunnel otherwise left no trace at all in the traffic log.
        record_refused_connect_exchange(request_data, host, port, reason, %{
          tenant_id: tenant_id,
          user_id: user_id,
          auth_info: auth_info,
          connect_start: connect_start
        })

        :gen_tcp.close(socket)
        :error

      {:error, {:connect_failed, reason}} ->
        Logger.error(
          "[CONNECT] Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}"
        )

        # Send error response to client with details
        headers = Map.get(request_data, :headers, [])
        ProxyHelpers.send_error_response(socket, 502, "Bad Gateway", headers, reason)

        # Record the failed CONNECT exchange (after sending response to minimize client latency)
        record_failed_connect_exchange(request_data, host, port, reason, %{
          tenant_id: tenant_id,
          user_id: user_id,
          auth_info: auth_info,
          connect_start: connect_start
        })

        :gen_tcp.close(socket)
    end
  end

  # `nodelay`: the relay forwards each read as one write, so a client whose
  # request head and body reach the proxy as two reads becomes two writes
  # upstream. With Nagle on, the second one waits for the ACK of the first,
  # and a Linux origin that has nothing to send yet delays that ACK ~40 ms.
  # The dial ran without `nodelay` until 2026-09-19. Measured that day in a
  # Linux container with this function and `tunnel_data/5` between a client
  # (head, 1 ms, 100-byte body; 200 keep-alive requests) and an origin that
  # answers once it has the whole request: median 42.3 ms per request
  # without it, 2.0 ms with it. With no gap the two writes arrive as ONE
  # read on loopback and nothing stalls either way (118 vs 102 µs), and
  # macOS ACKs at once, so neither a Mac nor a same-box load test shows it.
  # The client side needs nothing here: accepted sockets inherit `nodelay`
  # from the listener.
  #
  # `buffer` (`read_buffer_bytes/0`): the most one read takes, 1,460 bytes by
  # default on Linux and 9,216 on macOS, and the relay sends each read on as
  # a write of its own. Measured 2026-12-30 on an 18-core Mac, 64 kept-alive
  # tunnels to one origin: 48 KB responses 25k -> 43k requests/s, 256 KB
  # 6.4k -> 11.8k, small ones and uploads unchanged. 256 KB of buffer gave no
  # more than 64 KB, and 900 open tunnels took no more memory. Not measured
  # on Linux. The client's side has a buffer already, from the listener's
  # `recbuf`. `sndbuf` and `recbuf` stay unset here: an explicit receive
  # buffer turns Linux receive autotuning off.
  @passthrough_socket_opts [:binary, active: false, packet: :raw, nodelay: true]

  @default_read_buffer_bytes 65_536

  # Reads a tunnel's socket may deliver before it is armed again
  # (`tunnel_data/5`). While the relay is blocked sending to a client that
  # reads slowly, that many upstream reads queue in its mailbox: 16 of 64 KiB
  # are 1 MiB per tunnel, where 100 would be 6.4 MB. Throughput is the same.
  @client_active_reads 100
  @upstream_active_reads 16

  defp passthrough_socket_opts,
    do: @passthrough_socket_opts ++ [buffer: read_buffer_bytes()]

  # Installation-wide (`ALTERNERA_OUTBOUND_TUNNEL_READ_BUFFER_BYTES`), read at
  # every dial.
  defp read_buffer_bytes do
    :alternera
    |> Application.get_env(:outbound, [])
    |> Keyword.get(:tunnel_read_buffer_bytes, @default_read_buffer_bytes)
  end

  @doc """
  Dial a blind passthrough tunnel's target: the SSRF allowlist check and the
  TCP connect as ONE step, so no passthrough relay can exist without the check.

  A passthrough tunnel dials exactly the authority the client named — nothing
  rewrites it — which makes this the one correct place for the client-SSRF
  guard on that path. (Intercepted tunnels are different: rules run on the
  decrypted request and `rewrite_host` may retarget it, so their dial is
  validated against the post-rewrite host by the streaming codecs.)

  Public because every blind relay must use it: this leg's
  `handle_passthrough_connect/6` and handshake-fallback tunnel, and the TLS
  leg's `SecureIngress.passthrough_relay/5`. The check used to be hand-copied
  next to each dial, and the TLS leg's copy landed on the wrong layer (ahead
  of interception) — one function cannot be misplaced.

  A refusal is logged here (once, at error level, with the client IP); the
  caller owns the wire answer and the inbound-row close. Options:
  `:label` (log prefix), `:client_ip`, `:socket_opts` (default
  `[:binary, active: false, packet: :raw, nodelay: true]` and a `buffer` of
  `ALTERNERA_OUTBOUND_TUNNEL_READ_BUFFER_BYTES`, 65,536 unless set),
  `:timeout` (default 30 s).
  """
  @spec dial_passthrough(String.t(), :inet.port_number(), keyword()) ::
          {:ok, :gen_tcp.socket()}
          | {:error, {:ssrf_blocked, term()}}
          | {:error, {:connect_failed, term()}}
  def dial_passthrough(host, port, opts \\ []) do
    # A blind tunnel to one of this proxy's own listeners is refused like any
    # other dial of them (`SelfLoopGuard`, which the H1, H2 and WebSocket
    # dials already ask). The SSRF guard does not cover it: the node's own
    # routable address is on no deny list, and an allowlist entry for loopback
    # admits `127.0.0.1` on every port. Inside such a tunnel a client
    # reached the forward door again from the node's own address, where ten
    # wrong credentials block that address for every internal call the node
    # makes through itself (introspection, key sets, token fetches).
    #
    # The guard knows the forward port by its number alone, which is right for
    # a dial the proxy makes itself and too wide here: a tunnel is the one way
    # to a real service that happens to listen on that number, so the host has
    # to be this node as well.
    if Alternera.SelfLoopGuard.points_to_self?(host, port) and this_node?(host) do
      Logger.error(
        "#{Keyword.get(opts, :label, "[CONNECT]")} ⛔ refused passthrough to the proxy's own " <>
          "listener #{host}:#{port} from #{inspect(Keyword.get(opts, :client_ip))}"
      )

      {:error, {:ssrf_blocked, :self_loop}}
    else
      dial_checked_passthrough(host, port, opts)
    end
  end

  # Whether `host` is one of this node's own addresses: loopback, or an
  # address of one of its interfaces. A name that does not resolve is not,
  # and its dial fails on its own.
  defp this_node?(host) do
    with {:ok, addresses} <- :inet.getaddrs(String.to_charlist(host), :inet),
         {:ok, interfaces} <- :inet.getifaddrs() do
      own = for {_name, opts} <- interfaces, {:addr, address} <- opts, do: address
      Enum.any?(addresses, &(match?({127, _, _, _}, &1) or &1 in own))
    else
      {:error, _reason} -> false
    end
  end

  defp dial_checked_passthrough(host, port, opts) do
    allowlist = SsrfProtection.allowlist()

    case SsrfProtection.resolve_connection(host, port, allowlist: allowlist) do
      {:ok, targets} ->
        socket_opts = Keyword.get_lazy(opts, :socket_opts, &passthrough_socket_opts/0)
        timeout = Keyword.get(opts, :timeout, 30_000)

        # The addresses the check passed, not the name: a second lookup
        # could answer differently.
        case SsrfProtection.connect_tcp(targets, port, socket_opts, timeout) do
          {:ok, upstream} -> {:ok, upstream}
          {:error, reason} -> {:error, {:connect_failed, reason}}
        end

      {:error, reason} ->
        Logger.error(
          "#{Keyword.get(opts, :label, "[CONNECT]")} ⛔ SSRF protection blocked passthrough " <>
            "to #{host}:#{port} from #{inspect(Keyword.get(opts, :client_ip))} - " <>
            "reason: #{inspect(reason)}"
        )

        {:error, {:ssrf_blocked, reason}}
    end
  end

  @doc """
  Whether a passthrough CONNECT of `tenant_id` is refused because the
  recording database is away (`ExchangeBuffer.refusing?/1`), with the 503 to
  answer. A tunnel's requests are never read, so no codec asks for it: both
  front doors ask here, before the dial. The refusal is counted against the
  tenant, as a refused request is.
  """
  @spec refuse_in_outage(String.t() | nil) :: :ok | {:refuse, String.t()}
  def refuse_in_outage(tenant_id) do
    if ExchangeBuffer.refusing?(tenant_id) do
      RecordingOutage.count_shed(tenant_id, :refused)

      {:refuse,
       "HTTP/1.1 503 Service Unavailable\r\nContent-Type: text/plain\r\nRetry-After: 2\r\n" <>
         "Connection: close\r\n\r\nThe proxy's recording database is unreachable and this " <>
         "tenant refuses traffic until it returns\n"}
    else
      :ok
    end
  end

  @doc """
  The 403 both front doors answer to an SSRF-refused passthrough CONNECT.
  One literal, so the two legs cannot drift on the wire.
  """
  @spec ssrf_refusal_response() :: String.t()
  def ssrf_refusal_response do
    "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nConnection: close\r\n\r\nAccess denied\n"
  end

  @doc """
  The 403 both front doors answer to a CONNECT that carries an
  `Alternera-Draft` header, with the text every refused draft call gets.
  """
  @spec draft_refusal_response() :: String.t()
  def draft_refusal_response do
    {name, value} = DraftCall.no_store()

    "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\n#{name}: #{value}\r\n" <>
      "Connection: close\r\n\r\n" <> DraftCall.refused_text()
  end

  # The passthrough target is dialed: answer 200, forward the TLS handshake
  # for recording, then relay blind.
  # Note: Initially passive for TLS handshake capture, then switched to active mode for tunnel
  defp establish_passthrough_tunnel(
         socket,
         upstream_socket,
         host,
         port,
         client_ip,
         tenant_id,
         auth_info
       ) do
    # Send 200 Connection established to client
    response = "HTTP/1.1 200 Connection established\r\n\r\n"

    case ProxyHelpers.send_to_socket(socket, response) do
      :ok ->
        Logger.debug("[CONNECT] 🔓 Passthrough tunnel established: #{host}:#{port}")
        # Set client socket to raw mode for tunneling
        :inet.setopts(socket, [{:packet, :raw}, {:active, false}])

        # Capture TLS handshake metadata before starting blind tunnel
        case capture_passthrough_tls_handshake(socket, upstream_socket) do
          {:ok, tls_info} ->
            # Record passthrough connection
            inbound_id =
              record_passthrough_connection(
                socket,
                host,
                port,
                client_ip,
                tenant_id,
                tls_info,
                auth_info
              )

            # Start tunnel for remaining traffic
            # tunnel_data handles active mode setup and socket control transfer
            tunnel_data(socket, upstream_socket, tenant_id, host, inbound_id)

          {:error, :fatal} ->
            # Handshake forwarding failed — connection is broken, close both sides
            Logger.error(
              "[CONNECT] Passthrough tunnel aborted due to handshake forwarding failure: #{host}:#{port}"
            )

            :gen_tcp.close(upstream_socket)
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
        :gen_tcp.close(upstream_socket)
        :gen_tcp.close(socket)
    end
  end

  # Capture TLS handshake from passthrough tunnel.
  # Reads ClientHello from client → forwards to upstream → reads ServerHello from upstream → forwards to client.
  # Returns {:ok, tls_info_map} or {:error, :fatal} if the connection is broken.
  #
  # IMPORTANT: Each recv'd packet MUST be forwarded before we do anything else.
  # If forwarding fails after recv, the connection is broken and we must signal the caller
  # to close both sockets (not start the tunnel).
  defp capture_passthrough_tls_handshake(client_socket, upstream_socket) do
    # Step 1: Read ClientHello from client
    case :gen_tcp.recv(client_socket, 0, 5000) do
      {:ok, client_hello_bytes} ->
        # Step 2: Forward ClientHello to upstream — MUST succeed or connection is broken
        case forward_hello(client_socket, upstream_socket, client_hello_bytes, "ClientHello") do
          {:ok, client_hello_bytes} ->
            client_info = parse_client_hello_safe(client_hello_bytes)

            # Step 3: Read ServerHello from upstream
            case :gen_tcp.recv(upstream_socket, 0, 5000) do
              {:ok, server_hello_bytes} ->
                # Step 4: Forward ServerHello to client — MUST succeed or connection is broken.
                # A ServerHello with a post-quantum share is about 1.2 KB and can be
                # split like the ClientHello, so it is collected the same way.
                case forward_hello(
                       upstream_socket,
                       client_socket,
                       server_hello_bytes,
                       "ServerHello"
                     ) do
                  {:ok, server_hello_bytes} ->
                    server_info = parse_server_hello_safe(server_hello_bytes)
                    server_cert_info = extract_passthrough_server_cert(server_hello_bytes)

                    tls_info =
                      %{}
                      |> maybe_put(:sni_hostname, client_info[:sni_hostname])
                      |> maybe_put(:tls_version, server_info[:tls_version])
                      |> maybe_put(:cipher_suite, server_info[:cipher_suite])
                      |> maybe_put(:alpn_protocol, server_info[:alpn_protocol])
                      |> maybe_put(:key_exchange, server_info[:key_exchange])
                      |> maybe_put(
                        :client_offered_post_quantum,
                        KeyExchange.offers_post_quantum?(client_info[:supported_groups])
                      )
                      |> Map.merge(server_cert_info)

                    {:ok, tls_info}

                  {:error, reason} ->
                    Logger.error(
                      "[CONNECT] Failed to forward ServerHello to client: #{inspect(reason)}"
                    )

                    {:error, :fatal}
                end

              {:error, reason} ->
                Logger.error(
                  "[CONNECT] Failed to recv ServerHello from upstream: #{inspect(reason)}"
                )

                {:error, :fatal}
            end

          {:error, reason} ->
            Logger.error(
              "[CONNECT] Failed to forward ClientHello to upstream: #{inspect(reason)}"
            )

            {:error, :fatal}
        end

      {:error, reason} ->
        # Client didn't send anything yet — no bytes consumed, safe to skip
        Logger.warning(
          "[CONNECT] TLS handshake capture: no ClientHello received: #{inspect(reason)} — skipping metadata"
        )

        {:ok, %{}}
    end
  rescue
    error ->
      Logger.error("[CONNECT] TLS handshake capture crashed: #{inspect(error)}")
      {:error, :fatal}
  end

  # Forwards the first read of a hello (`what`: "ClientHello" from the client,
  # "ServerHello" from the upstream), then any further reads until its TLS
  # record is whole, and returns every byte forwarded. A hello that carries a
  # post-quantum key share is over a kilobyte (a ClientHello about 1.8 KB, a
  # ServerHello about 1.2 KB) and often arrives in two TCP segments; parsing
  # the first segment alone loses its SNI, groups, version and key exchange.
  # Every byte read is forwarded before the next read. A later read that
  # fails ends the collecting, not the tunnel: nothing read is held back.
  @hello_max_bytes 16_389

  @doc false
  # Public for its test only: the collecting is the part of the passthrough
  # path a split hello exercises, and it needs no tunnel around it.
  def forward_hello(from_socket, to_socket, bytes, what) do
    case :gen_tcp.send(to_socket, bytes) do
      :ok ->
        if hello_incomplete?(bytes),
          do: forward_rest_of_hello(from_socket, to_socket, bytes, what),
          else: {:ok, bytes}

      {:error, _} = error ->
        error
    end
  end

  defp forward_rest_of_hello(from_socket, to_socket, acc, what) do
    case :gen_tcp.recv(from_socket, 0, 5000) do
      {:ok, more} ->
        case :gen_tcp.send(to_socket, more) do
          :ok ->
            acc = acc <> more

            if hello_incomplete?(acc),
              do: forward_rest_of_hello(from_socket, to_socket, acc, what),
              else: {:ok, acc}

          {:error, _} = error ->
            error
        end

      {:error, reason} ->
        Logger.warning(
          "[CONNECT] TLS handshake capture: #{what} cut short after " <>
            "#{byte_size(acc)} bytes: #{inspect(reason)} — metadata may be missing"
        )

        {:ok, acc}
    end
  end

  # A handshake record whose declared length has not all arrived, within the
  # largest record TLS allows.
  defp hello_incomplete?(<<22, _major, _minor, length::16, rest::binary>> = bytes) do
    byte_size(rest) < length and byte_size(bytes) < @hello_max_bytes
  end

  defp hello_incomplete?(_bytes), do: false

  defp parse_client_hello_safe(data) do
    case TlsHandshakeParser.parse_client_hello(data) do
      {:ok, info} -> info
      :error -> %{}
    end
  end

  defp parse_server_hello_safe(data) do
    case TlsHandshakeParser.parse_server_hello(data) do
      {:ok, info} -> info
      :error -> %{}
    end
  end

  defp extract_passthrough_server_cert(server_bytes) do
    case TlsHandshakeParser.parse_server_certificates(server_bytes) do
      {:ok, [first_cert | _]} ->
        %{
          server_cert_fingerprint: first_cert[:fingerprint_sha256],
          server_cert_subject: first_cert[:subject],
          server_cert_issuer: first_cert[:issuer]
        }

      _ ->
        %{}
    end
  end

  defp record_passthrough_connection(
         socket,
         host,
         port,
         client_ip,
         tenant_id,
         tls_info,
         auth_info
       ) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = ProxyHelpers.get_socket_peername_port(socket)

    inbound_id =
      ConnectionRecorder.record_inbound_open(
        %{
          connection_id: connection_id,
          connection_type: :passthrough,
          client_ip: client_ip,
          client_port: client_port,
          target_host: host,
          target_port: port,
          tenant_id: tenant_id
        }
        |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
        |> Map.merge(tls_info)
        |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
      )

    inbound_id
  end

  defp handle_intercepted_connect(
         socket,
         request_data,
         host,
         port,
         _request_start_time,
         user_id,
         auth_info
       ) do
    Logger.debug("[CONNECT] 🔍 Preparing interception for #{host}:#{port} - will detect protocol")
    Logger.debug("[CONNECT] Getting certificate for #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    cert_result =
      host
      |> CertificateManager.get_certificate_for_domain(tenant_id)
      |> normalize_certificate_result()

    case cert_result do
      {:ok, cert_file, key_file} ->
        Logger.debug("[CONNECT] Got certificate for #{host}, setting up SSL termination")
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.debug("[CONNECT] Sending response: 200 Connection established")

        case ProxyHelpers.send_to_socket(socket, response) do
          :ok ->
            Logger.debug("[CONNECT] Response sent successfully, detecting tunnel protocol")

            setup_protocol_detection(
              socket,
              cert_file,
              key_file,
              host,
              port,
              request_data,
              user_id,
              auth_info
            )

          {:error, reason} ->
            Logger.error("[CONNECT] Failed to send response: #{inspect(reason)}")
        end

      {:error, reason} ->
        # `reason` can be a tuple (e.g. `{:generation_failed, %RuntimeError{}}`),
        # which has no String.Chars impl — `#{reason}` would raise
        # Protocol.UndefinedError and crash the AcceptWorker handler BEFORE the
        # passthrough fallback below ever runs. `inspect/1` renders any term.
        log_cert_failure(reason, host)

        if internal_client?(auth_info) do
          refuse_internal_tunnel(socket, host, port, request_data, reason)
        else
          if tenant_id do
            PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
              type: :https_fallback,
              host: host,
              reason: passthrough_reason(reason)
            })

            count_uninspected(reason, tenant_id, host, port)
          end

          handle_passthrough_connect(socket, host, port, user_id, auth_info, request_data)
        end
    end
  end

  # The proxy's own clients (probes, token fetches, replay through the proxy)
  # do not verify the certificate inside the tunnel: they rely on the tunnel
  # ending at the leaf this node forges, which is why
  # `should_intercept_connect?/3` always intercepts them. A blind tunnel
  # would run that unverified TLS against whatever answers at the upstream's
  # address, with the credentials the client then sends. So where an
  # ordinary client's CONNECT falls back to a blind tunnel, theirs is refused.
  defp internal_client?(auth_info), do: Map.get(auth_info, :method) == "internal"

  defp refuse_internal_tunnel(socket, host, port, request_data, reason) do
    Logger.warning(
      "[CONNECT] refusing an internal client's tunnel to #{host}:#{port}: it cannot be " <>
        "intercepted (#{inspect(reason)}) and is not relayed blind"
    )

    ProxyHelpers.send_error_response(
      socket,
      502,
      "Bad Gateway",
      Map.get(request_data, :headers, []),
      "the tunnel to #{host}:#{port} cannot be intercepted (#{inspect(reason)})"
    )

    ProxyHelpers.close_socket(socket)
  end

  @doc """
  Counts a tunnel passed through because `mitm_certificate_for/2` answered
  `reason`, for the alert "HTTPS could not be inspected"
  (`Alternera.CallCounts`). Not where the tenant has no CA.
  """
  def count_uninspected(:no_active_ca, _tenant_id, _host, _port), do: :ok

  def count_uninspected(_reason, tenant_id, host, port),
    do: CallCounts.count_uninspected(tenant_id, host, port)

  # `:no_active_ca` is the configured CA-removal behavior (tenant hasn't
  # installed/activated a CA yet) — not an error. Log it quietly so it doesn't
  # trip error alerting; any other cert failure stays a genuine error.
  defp log_cert_failure(:no_active_ca, host) do
    Logger.info(
      "[CONNECT] Tenant has no active CA for #{host} — passthrough (no MITM). " <>
        "Activate a tenant CA to intercept this host."
    )
  end

  defp log_cert_failure(reason, host) do
    Logger.error("[CONNECT] Failed to get certificate for #{host}: #{inspect(reason)}")
    Logger.debug("[CONNECT] Falling back to passthrough mode")
  end

  defp passthrough_reason(:no_active_ca), do: :no_active_ca
  defp passthrough_reason(_reason), do: :certificate_generation_failed

  @doc """
  Mint (or fetch from cache) the MITM leaf for `host` under `tenant_id`.

  Returns `{:ok, cert_file, key_file}` or `{:error, reason}` — `:no_active_ca`
  being the ordinary "tenant has installed no CA" case rather than a fault.
  Shared with the secure ingress so both legs forge from the same tenant CA
  and honour the same cache.
  """
  @spec mitm_certificate_for(String.t(), String.t() | nil) ::
          {:ok, String.t(), String.t()} | {:error, term()}
  def mitm_certificate_for(host, tenant_id) do
    host
    |> CertificateManager.get_certificate_for_domain(tenant_id)
    |> normalize_certificate_result()
  end

  @doc """
  ALPN protocols to advertise on a MITM leg for `tenant_id` (inbound ∩
  outbound-serviceable), or `nil` to negotiate none.
  """
  @spec mitm_alpn_protocols(String.t() | nil) :: [String.t()] | nil
  def mitm_alpn_protocols(tenant_id), do: get_alpn_protocols(tenant_id)

  @doc """
  Hand an already-decrypted MITM stream to the HTTPS request loop.

  Entry point for the secure ingress (feature 029 Amendment 5). That leg
  terminates the inner TLS itself — via `SecureIngress.TlsInTls`, because its
  transport is an `:sslsocket` rather than a TCP port — and then joins the
  ordinary intercepted-CONNECT path here, so rules, mocks, spies and
  recording behave identically on both legs.

  Unlike `perform_ssl_handshake/9` this records NO inbound connection row: a
  TLS-leg connection already has one, and `auth_info.inbound_connection_id`
  carries it so exchanges attach to the right connection.
  """
  @spec dispatch_intercepted_stream(
          :ssl.sslsocket(),
          String.t(),
          non_neg_integer(),
          String.t() | nil,
          String.t() | nil,
          map()
        ) :: any()
  def dispatch_intercepted_stream(ssl_socket, host, port, client_ip, user_id, auth_info) do
    update_connection_type(:https)
    set_connection_shutdown_target({:sync_socket, ssl_socket, :ssl})
    :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

    handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, %{
      request_count: 0,
      bytes_sent: 0,
      bytes_received: 0
    })
  end

  @doc """
  Serve a fully-mocked TLS island on an ALREADY-ESTABLISHED inner socket.

  The mocked-island twin of `dispatch_intercepted_stream/6`, and it exists
  for the same reason: on the TLS leg the inner TLS is terminated through
  `SecureIngress.TlsInTls` (a `cb_info` transport over the outer socket)
  rather than `:ssl.handshake/3` on a TCP port, so that leg cannot call
  `handle_mocked_ssl_termination/9` — but everything AFTER the handshake is
  identical and is shared here rather than reimplemented.

  Never dials upstream: every request on this connection is answered from
  the test's stored mock.
  """
  @spec dispatch_mocked_stream(
          :ssl.sslsocket(),
          String.t(),
          non_neg_integer(),
          String.t(),
          String.t() | nil,
          map()
        ) :: any()
  def dispatch_mocked_stream(ssl_socket, host, port, test_id, client_ip, auth_info) do
    update_connection_type(:https)
    set_connection_shutdown_target({:sync_socket, ssl_socket, :ssl})
    :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

    handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)
  end

  # Normalize certificate format to always return {cert_file, key_file}
  defp normalize_certificate_result({:ok, cert_file, key_file}), do: {:ok, cert_file, key_file}

  defp normalize_certificate_result({:ok, {_private_key, _certificate, cert_file, key_file}}),
    do: {:ok, cert_file, key_file}

  defp normalize_certificate_result({:error, reason}), do: {:error, reason}

  # Detect protocol from first byte and handle accordingly
  defp detect_and_handle_protocol(
         socket,
         first_byte,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info,
         alpn_protocols
       ) do
    _tenant_id = Map.get(auth_info, :tenant_id)

    cond do
      # TLS handshake detected (0x16)
      first_byte == 0x16 ->
        Logger.debug("[CONNECT] TLS detected (byte 0x16), starting SSL MITM")

        perform_ssl_handshake(
          socket,
          cert_file,
          key_file,
          host,
          port,
          request_data,
          user_id,
          auth_info,
          alpn_protocols
        )

      # HTTP method detected
      first_byte in [?G, ?P, ?D, ?H, ?O, ?C, ?T] ->
        Logger.debug(
          "[CONNECT] Plain HTTP detected (byte #{<<first_byte>>}), processing HTTP requests"
        )

        :inet.setopts(socket, packet: :http_bin, packet_size: 65_536, active: false)
        # Plain HTTP arrived through a CONNECT tunnel. Dispatch back to the
        # front-door H1 handler carried explicitly in request_data by
        # HttpProxyServer (avoids a Connect -> HttpProxyServer module cycle).
        # W8.14: the dispatch closure now captures the tunnel's connection_id
        # + resolved auth itself (2-arity), so callers pass only the socket +
        # any already-read inner bytes — the old call put `user_id` in the
        # connection_id slot and dropped auth_info, forcing inner requests to
        # re-auth (407 for header-authed tenants).
        dispatch_http1 = request_data.h1_dispatch
        dispatch_http1.(socket, <<>>)

      # Unknown protocol - default to SSL attempt
      true ->
        Logger.warning(
          "[CONNECT] Unknown protocol (0x#{Integer.to_string(first_byte, 16)}), trying SSL"
        )

        # Forward the tenant-derived ALPN list (not nil) so a tenant restricted
        # to http/1.1-only inbound still can't negotiate h2 on this fallback —
        # perform_ssl_handshake only applies :alpn_preferred_protocols when the
        # list is non-nil.
        perform_ssl_handshake(
          socket,
          cert_file,
          key_file,
          host,
          port,
          request_data,
          user_id,
          auth_info,
          alpn_protocols
        )
    end
  end

  # Perform SSL handshake and continue with SSL request handling
  defp perform_ssl_handshake(
         socket,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info,
         alpn_protocols
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)

    # NOTE: TLS 1.3 session tickets are NOT supported for TCP->SSL upgrades in Erlang OTP.
    # The ssl:handshake/3 function only creates session_id_tracker, not session_tickets_tracker.
    # Session ticket workers require a listen socket (created via ssl:listen/2) for lifecycle management.
    # See: https://github.com/erlang/otp/blob/master/lib/ssl/src/tls_socket.erl (upgrade/4 function)
    #
    # Performance optimizations that DO work for TCP->SSL upgrades:
    # - TLS 1.3 preference: 1-RTT handshake vs 2-RTT for TLS 1.2 (~40% faster)
    # - reuse_sessions: TLS 1.2 session resumption (session IDs)
    # - Socket buffer tuning: Reduces syscall overhead
    # - TCP_NODELAY: Eliminates Nagle algorithm delay

    # NOTE: `signature_algs` is deliberately NOT pinned here, unlike the two
    # front doors (SecureIngress, ReverseProxy.Listener, both via
    # TLSConfig.server_signature_algs/0). This is the MITM leaf for whatever
    # application the operator is debugging: refusing a client that offers
    # only SHA-1 signature schemes would break that application instead of
    # telling the operator anything. See CONFORMANCE_FINDINGS.md F34.
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      # TLS 1.3 preferred for faster 1-RTT handshakes (vs 2-RTT for TLS 1.2)
      versions: [:"tlsv1.3", :"tlsv1.2"],
      # TLS 1.2 session resumption via session IDs (works for upgrades)
      reuse_sessions: true,
      # TLS 1.3 session tickets disabled - not supported for TCP->SSL upgrades
      session_tickets: :disabled,
      # Secure renegotiation for TLS 1.2
      secure_renegotiate: true,
      # Socket buffer tuning for faster handshakes
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024,
      nodelay: true
    ]

    ssl_opts =
      if alpn_protocols,
        do: [{:alpn_preferred_protocols, alpn_protocols} | ssl_opts],
        else: ssl_opts

    # The tenant's key exchange policy for this host: under Require the
    # groups narrow to the hybrids, so a client that offers none fails the
    # handshake; a Classical only exception takes them out.
    ssl_opts =
      KeyExchangePolicy.over_base(
        ssl_opts,
        KeyExchangePolicy.server_ssl_options(
          KeyExchangePolicy.mode(tenant_id, :client, host),
          KeyExchangePolicy.minimum_tls(tenant_id)
        )
      )

    handshake_start = System.monotonic_time(:microsecond)

    # Reduced timeout from 5000ms - 2000ms covers even high-latency clients (TLS 1.2 ~500ms worst case)
    result = :ssl.handshake(socket, ssl_opts, 2000)
    handshake_duration = System.monotonic_time(:microsecond) - handshake_start

    :telemetry.execute(
      [:alternera, :ssl, :client_handshake],
      %{duration: handshake_duration},
      %{host: host, port: port, tenant_id: tenant_id, success: match?({:ok, _}, result)}
    )

    case result do
      {:ok, ssl_socket} ->
        Logger.debug(
          "[CONNECT] SSL handshake succeeded for #{host} in #{div(handshake_duration, 1000)}ms"
        )

        # Update connection type to HTTPS after successful SSL handshake
        update_connection_type(:https)
        set_connection_shutdown_target({:sync_socket, ssl_socket, :ssl})

        # Record inbound connection with TLS info
        inbound_id =
          record_inbound_connection_open(
            ssl_socket,
            cert_file,
            host,
            port,
            request_data.client_ip,
            tenant_id,
            handshake_duration,
            auth_info
          )

        # Enrich auth_info so inbound_connection_id flows explicitly to exchange recording
        auth_info = Map.put(auth_info, :inbound_connection_id, inbound_id)

        :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])
        conn_stats = %{request_count: 0, bytes_sent: 0, bytes_received: 0}

        handle_ssl_requests(
          ssl_socket,
          host,
          port,
          request_data.client_ip,
          user_id,
          auth_info,
          conn_stats
        )

      {:error, reason} ->
        Logger.error("[CONNECT] SSL handshake failed: #{inspect(reason)}")

        # A `:certfile`/`:no_certs` handshake error means the MITM leaf cert on
        # disk is broken (e.g. a 0-byte `.pem` left by a failed signing). The
        # cert cache trusts its ETS entry and never re-checks the file, so this
        # host would fail every handshake until restart. Invalidate the cache
        # entry now so the NEXT connection regenerates the cert.
        maybe_invalidate_broken_cert(reason, cert_file)

        inbound_id =
          record_client_handshake_error(
            tenant_id,
            host,
            port,
            reason,
            cert_file,
            socket,
            request_data.client_ip,
            auth_info
          )

        # The tenant asked for this host to be intercepted, and the client
        # has been told the tunnel is established. Relaying its bytes blind
        # from here would give any client that fails the handshake on purpose
        # an unrecorded tunnel past the rules (and would run an internal
        # client's unverified TLS against the real upstream). The tunnel is
        # closed, as `SecureIngress.mitm_inner_tls/7` closes it on the TLS
        # leg. A protocol that is not TLS reaches a host through `CONNECT`
        # only when the host is passed through, not intercepted.
        Logger.warning(
          "[CONNECT] closing the tunnel to #{host}:#{port}: the handshake with the " <>
            "forged leaf failed and an intercepted host is not relayed blind"
        )

        ProxyHelpers.close_connection(socket, inbound_id, :handshake_error)
    end
  end

  # Only a cert-file-level failure (bad/empty leaf cert) is recoverable by
  # regenerating; a normal client handshake failure (unsupported cipher, client
  # aborted, …) must NOT evict a perfectly good cert.
  defp maybe_invalidate_broken_cert({:options, {:certfile, _path, _}}, cert_file),
    do: CertificateManager.invalidate_cert_file(cert_file)

  defp maybe_invalidate_broken_cert(_reason, _cert_file), do: :ok

  # Setup connection for protocol detection after sending 200 response
  defp setup_protocol_detection(
         socket,
         cert_file,
         key_file,
         host,
         port,
         request_data,
         user_id,
         auth_info
       ) do
    tenant_id = Map.get(auth_info, :tenant_id)
    alpn_protocols = get_alpn_protocols(tenant_id)

    :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
    :gen_tcp.controlling_process(socket, self())

    # Wait for first byte of TLS handshake or HTTP/2 preface
    # Note: 1 second timeout. Longer timeouts (5s) allow more connections under
    # high load but cause resource exhaustion and worse overall performance.
    # Under extreme concurrency (1000+), some connections will timeout here.
    case :gen_tcp.recv(socket, 1, 1000) do
      {:ok, <<first_byte>>} ->
        case :gen_tcp.unrecv(socket, <<first_byte>>) do
          :ok ->
            detect_and_handle_protocol(
              socket,
              first_byte,
              cert_file,
              key_file,
              host,
              port,
              request_data,
              user_id,
              auth_info,
              alpn_protocols
            )

          {:error, unrecv_error} ->
            Logger.error("[CONNECT] unrecv failed: #{inspect(unrecv_error)}")
            :gen_tcp.close(socket)
        end

      {:error, :timeout} ->
        Logger.warning("[CONNECT] Timeout waiting for tunnel data")
        :gen_tcp.close(socket)

      {:error, reason} ->
        Logger.error("[CONNECT] Failed to read from tunnel: #{inspect(reason)}")
        :gen_tcp.close(socket)
    end
  end

  defp handle_mocked_connect(
         socket,
         request_data,
         host,
         port,
         mock_id,
         request_start_time,
         user_id,
         auth_info
       ) do
    # Don't record CONNECT requests - they're just tunnel setup
    Logger.info(
      "[CONNECT] 🎭 MOCK mode for #{host}:#{port} (mock_id: #{mock_id}) - will terminate SSL without upstream"
    )

    # Generate certificate for this domain
    Logger.debug("[CONNECT] Getting certificate for mocked #{host}...")
    tenant_id = Map.get(auth_info, :tenant_id)

    # `get_certificate_for_domain/2` returns `{:ok, cert_file, key_file}` (file paths),
    # not `{:ok, {private_key, certificate}}`. Match the real shape — the previous
    # 2-tuple pattern never matched, so this fully-mocked-SSL path always crashed with
    # a CaseClauseError (latent: the path had no test coverage until now).
    case CertificateManager.get_certificate_for_domain(host, tenant_id) do
      {:ok, cert_file, key_file} ->
        Logger.debug(
          "[CONNECT] Got certificate for #{host}, setting up SSL termination for mocked requests"
        )

        # Send 200 Connection established
        response = "HTTP/1.1 200 Connection established\r\n\r\n"
        Logger.debug("[CONNECT] Sending response: 200 Connection established (mock)")

        case ProxyHelpers.send_to_socket(socket, response) do
          :ok ->
            Logger.debug("[CONNECT] Response sent successfully for mocked connection")

            # Set socket to raw mode for SSL
            :inet.setopts(socket, [{:packet, :raw}, {:active, false}])
            :gen_tcp.controlling_process(socket, self())

            # Use the leaf cert paths returned above. These already point at the
            # tenant's own cert dir (cert-<id>/domains/) when the tenant has an
            # active CA — recomputing the system `ssl_certs_dir` here (as before)
            # ignored the tenant and MITM'd mocks with the wrong/absent leaf.
            # Handle SSL termination with mock-only mode
            handle_mocked_ssl_termination(
              socket,
              host,
              port,
              key_file,
              cert_file,
              mock_id,
              user_id,
              auth_info,
              request_data.client_ip
            )

          {:error, reason} ->
            Logger.error("Failed to send CONNECT response for mock: #{inspect(reason)}")
            :gen_tcp.close(socket)
        end

      {:error, reason} ->
        Logger.error("Failed to get certificate for mocked #{host}: #{inspect(reason)}")

        # Send error to client with details
        headers = Map.get(request_data, :headers, [])
        ProxyHelpers.send_error_response(socket, 502, "Bad Gateway", headers, reason)

        # Record the failed mocked CONNECT exchange (after sending response)
        if tenant_id && should_record_exchange(request_data, tenant_id) &&
             should_record_based_on_rate_limit(tenant_id) do
          url = "https://#{host}:#{port}"
          response_time = System.monotonic_time(:microsecond) - request_start_time
          # Normalize headers to lowercase for consistency with other exchange recordings
          normalized_request_data = downcase_request_headers(request_data)

          prepared_request =
            HttpExchangeRecorder.broadcast_request(
              normalized_request_data,
              url,
              user_id,
              auth_info,
              nil
            )

          error_reason = "Certificate generation failed for mocked host: #{inspect(reason)}"

          # Row body carries the concrete failure, matching the detailed
          # body the client received from `send_error_response`.
          HttpExchangeRecorder.record_failed_exchange_async(
            prepared_request,
            error_reason,
            response_time,
            502,
            error_reason,
            "text/plain",
            # Feature 038: WE could not mint the interception cert.
            termination: {:proxy_error, :internal_error},
            termination_phase: :awaiting_response_head
          )
        end

        :gen_tcp.close(socket)
    end
  end

  defp handle_mocked_ssl_termination(
         client_socket,
         host,
         port,
         key_file,
         cert_file,
         mock_mock_id,
         _user_id,
         auth_info,
         real_client_ip
       ) do
    Logger.info(
      "🎭 Starting SSL termination for MOCKED connection to #{host} - NO upstream connection"
    )

    # Use the real client IP from PROXY protocol if available, otherwise get from socket
    client_ip = real_client_ip || ProxyHelpers.get_client_ip(client_socket)
    Logger.info("Using client IP for mocked SSL requests: #{client_ip}")

    # Get tenant_id for error recording
    tenant_id = Map.get(auth_info, :tenant_id)

    # SSL options with certificate files and ALPN support
    ssl_opts = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.2", :"tlsv1.3"],
      # Mocks are answered over HTTP/1.1 only, so the island offers just
      # that, as the TLS leg's does (`SecureIngress`): negotiating `h2`
      # and then answering HTTP/1.1 is a protocol violation.
      alpn_preferred_protocols: ["http/1.1"]
    ]

    Logger.debug("SSL options configured for mocked #{host}, attempting SSL handshake with ALPN")

    try do
      # Ensure socket is in the right state for SSL
      :inet.setopts(client_socket, [{:active, false}, {:mode, :binary}, {:packet, :raw}])

      # Try SSL handshake with client
      case :ssl.handshake(client_socket, ssl_opts, 10_000) do
        {:ok, ssl_socket} ->
          Logger.info("🔓 SSL handshake SUCCESS for MOCKED #{host}")

          # Set up for HTTP packet parsing
          :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])

          # Handle all SSL requests as mocked - never connect to upstream
          handle_fully_mocked_ssl_requests(
            ssl_socket,
            host,
            port,
            client_ip,
            mock_mock_id,
            auth_info
          )

        {:error, reason} ->
          Logger.error("SSL handshake failed for mocked #{host}: #{inspect(reason)}")

          # Record client handshake error (also records inbound connection)
          inbound_id =
            record_client_handshake_error(
              tenant_id,
              host,
              port,
              reason,
              cert_file,
              client_socket,
              client_ip,
              auth_info
            )

          ProxyHelpers.close_connection(client_socket, inbound_id, :handshake_error)
      end
    rescue
      error ->
        Logger.error("Exception in mocked SSL termination for #{host}: #{inspect(error)}")
        :gen_tcp.close(client_socket)
    catch
      # `read_ssl_body/4` throws `{:continue_send_failed, reason}` when the
      # interim "100 Continue" :ssl.send fails (Expect: 100-continue on a mocked
      # HTTPS request + a transient TLS write error). Without this clause the
      # throw escaped uncaught and crashed the connection process instead of the
      # graceful close every other error branch here performs.
      :throw, {:continue_send_failed, reason} ->
        Logger.error(
          "Failed to send 100-Continue during mocked SSL termination for #{host}: " <>
            "#{inspect(reason)}"
        )

        :gen_tcp.close(client_socket)
        :error

      :exit, reason ->
        Logger.error("Process exit during mocked SSL termination for #{host}: #{inspect(reason)}")
        :gen_tcp.close(client_socket)
        :error
    end
  end

  # Get ALPN protocols for the MITM TLS leaf cert.
  #
  # Inbound ALPN is gated on what the proxy can plausibly serve end-to-end.
  # Since the streaming substrate now includes the H2 holder's H2→H1 bridge
  # (auto-engaged when `allowed_outbound_protocols` lacks h2/h2c), inbound
  # `h2` is serviceable so long as the tenant has ANY HTTP outbound
  # (h2/h2c via holder, or h1/https1 via bridge). The previous
  # `min(allowed_inbound, allowed_outbound)` rule predated the bridge and
  # stripped `h2` for h1-only-outbound tenants — that broke the
  # `https2_https1` shape (T099).
  defp get_alpn_protocols(tenant_id) do
    inbound_set = Alternera.Settings.get_allowed_inbound_protocols_set(tenant_id)
    outbound_set = Alternera.Settings.get_allowed_outbound_protocols_set(tenant_id)

    bridging = %{
      h2_to_h1: Alternera.Settings.get_bridge_setting(tenant_id, :h2_to_h1),
      h1_to_h2: Alternera.Settings.get_bridge_setting(tenant_id, :h1_to_h2),
      protocol_bridging: Alternera.Settings.get_protocol_bridging(tenant_id),
      allowed_protocol_bridges: Alternera.Settings.get_allowed_protocol_bridges(tenant_id)
    }

    alpn_protocols = compute_alpn_protocols(inbound_set, outbound_set, bridging)

    Logger.debug(
      "[ALPN] Tenant #{tenant_id} MITM ALPN (inbound ∩ outbound-serviceable, holder bridge included): #{inspect(alpn_protocols)}"
    )

    alpn_protocols
  end

  @doc """
  Compute the MITM ALPN advertise list from a tenant's allowed inbound and
  outbound protocol sets. Pure (no settings lookup) so it is unit-testable
  across the full inbound × outbound matrix.

  Both gates account for the streaming holder bridges: an inbound protocol is
  advertised whenever the tenant has ANY HTTP outbound, because the holder
  transparently bridges across protocols in either direction
  (H2-in→H1-out and H1-in→H2-out).

  Returns `nil` when nothing can be served (so the listener falls back to its
  default ALPN handling).

  ## Bridge regression pins

  - **`h2` gate** (T099): advertise `h2` when inbound allows `:h2` and the
    tenant has any HTTP outbound, even if outbound is h1-only — the H2→H1
    bridge serves it. Stripping `h2` here broke `https2_https1`.
  - **`http/1.1` gate**: advertise `http/1.1` when inbound allows `:https1`
    and the tenant has any HTTP outbound, even if outbound is h2-only — the
    H1→H2 bridge serves it. This gate previously required an h1-capable
    outbound, which broke WebSocket (an h1-inbound TLS upgrade) for
    h2-only-outbound tenants: the handshake failed with `no_application_protocol`
    before any HTTP. Symmetric to the T099 `h2` bug.

  ## Order

  The server picks the first protocol of this list that the client offers
  too, so the order is a preference. `h2` comes first, unless `bridging`
  (the tenant's bridge settings: `h2_to_h1`, `h1_to_h2`,
  `protocol_bridging`, `allowed_protocol_bridges`) says the H2 codec would
  refuse an HTTP/2 request (its policy is checked against `https1` whenever
  `https1` is allowed or the H2→H1 bridge engages, and a disabled bridge
  refuses where it would engage) while an HTTP/1.1 one would be served.
  Then `http/1.1` comes first, so a client offering both reaches the
  version that works. Nothing is dropped from the list: a client that
  offers only `h2` still connects, a mock or rule still answers it, and a
  request that needs the upstream gets the refusal's 502 naming it, rather
  than a TLS handshake that fails with `no_application_protocol`. A
  `bridging` key left out is the permissive default (`:auto`, `:any`).
  """

  @spec compute_alpn_protocols(MapSet.t(), MapSet.t(), map()) :: [String.t()] | nil
  def compute_alpn_protocols(inbound_set, outbound_set, bridging \\ %{}) do
    any_http_outbound? =
      Enum.any?([:h2, :h2c, :https1, :http1], &MapSet.member?(outbound_set, &1))

    offered =
      for {protocol, alpn} <- [h2: "h2", https1: "http/1.1"],
          any_http_outbound? and MapSet.member?(inbound_set, protocol),
          do: alpn

    order_alpn(offered, outbound_set, bridging)
  end

  defp order_alpn([], _outbound_set, _bridging), do: nil

  defp order_alpn(["h2", "http/1.1"] = offered, outbound_set, bridging) do
    if h2_served?(outbound_set, bridging) or not h1_served?(outbound_set, bridging),
      do: offered,
      else: ["http/1.1", "h2"]
  end

  defp order_alpn(offered, _outbound_set, _bridging), do: offered

  # Inside an intercepted tunnel the upstream is TLS: HTTP/2 there is `:h2`,
  # HTTP/1.1 is `:https1`.
  #
  # An HTTP/2 request is served when the H2 codec would not refuse it, so
  # this follows the codec's checks for a TLS stream with no rule override
  # (`H2HolderCodec.resolve_h2_policy_atom/2` and the dispatch after it):
  #
  #   * The H2→H1 bridge auto-engages under `:explicit` naming `h2_https1`,
  #     or when no H2 outbound (`:h2`, `:h2c`) is allowed; a `:disabled`
  #     bridge then refuses every stream, whatever else is allowed.
  #   * The policy is checked against `:https1` whenever the bridge fires or
  #     `:https1` is allowed, even when `:h2` could serve directly: that is
  #     where `:same_only`, `:upgrade_only` and `:explicit` refuse an
  #     HTTP/2 request. Otherwise it is checked against `:h2`.
  #
  # Whether the host's upstream speaks HTTP/2 is not known here; an upstream
  # that answers HTTP/1.1 goes through the same `:https1` gate, or is
  # refused by a `:disabled` bridge, per request.
  defp h2_served?(outbound_set, bridging) do
    h2_to_h1 = Map.get(bridging, :h2_to_h1, :auto)

    auto_engages? =
      explicit_h2_https1?(bridging) or
        not (MapSet.member?(outbound_set, :h2) or MapSet.member?(outbound_set, :h2c))

    bridge_fires? = h2_to_h1 == :force_on or (h2_to_h1 != :disabled and auto_engages?)

    policy_atom =
      if bridge_fires? or MapSet.member?(outbound_set, :https1), do: :https1, else: :h2

    not (h2_to_h1 == :disabled and auto_engages?) and
      MapSet.member?(outbound_set, policy_atom) and
      bridge_permitted?(bridging, "HTTP/2", policy_atom)
  end

  defp explicit_h2_https1?(bridging),
    do:
      Map.get(bridging, :protocol_bridging, :any) == :explicit and
        :h2_https1 in Map.get(bridging, :allowed_protocol_bridges, [])

  defp h1_served?(outbound_set, bridging) do
    MapSet.member?(outbound_set, :https1) or
      (MapSet.member?(outbound_set, :h2) and
         Map.get(bridging, :h1_to_h2, :auto) != :disabled and
         bridge_permitted?(bridging, "HTTP/1.1", :h2))
  end

  defp bridge_permitted?(bridging, inbound, outbound),
    do:
      BridgePolicy.bridge_permitted?(
        Map.get(bridging, :protocol_bridging, :any),
        inbound,
        outbound,
        Map.get(bridging, :allowed_protocol_bridges, [])
      )

  defp handle_ssl_requests(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats) do
    # Update last activity timestamp for this connection
    touch_connection_activity()

    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id), else: nil
    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)

    if ProxyHelpers.shutting_down?() do
      Logger.info(
        "[proxy-shutdown] HTTPS keep-alive loop bailing after completed request (host=#{host} client=#{inspect(client_ip)})"
      )

      ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal, conn_stats)
    else
      do_handle_ssl_requests(
        ssl_socket,
        host,
        port,
        client_ip,
        user_id,
        auth_info,
        conn_stats,
        tenant_id,
        inbound_id
      )
    end
  end

  defp do_handle_ssl_requests(
         ssl_socket,
         host,
         port,
         client_ip,
         user_id,
         auth_info,
         conn_stats,
         tenant_id,
         inbound_id
       ) do
    negotiated_protocol = :ssl.negotiated_protocol(ssl_socket)
    Logger.debug("[SSL] ALPN negotiated: #{inspect(negotiated_protocol)} for #{host}")

    inbound_set =
      if tenant_id,
        do: Alternera.Settings.get_allowed_inbound_protocols_set(tenant_id),
        else: MapSet.new([:http1, :https1, :h2c, :h2, :ws, :wss])

    case negotiated_protocol do
      {:ok, "h2"} ->
        if MapSet.member?(inbound_set, :h2) do
          handle_http2_negotiated(ssl_socket, host, client_ip, user_id, auth_info)
        else
          Logger.warning(
            "Protocol not allowed: tenant=#{tenant_id} protocol=h2 client_ip=#{client_ip}"
          )

          ProxyHelpers.refuse_inbound_protocol(ssl_socket)
          ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal, conn_stats)
        end

      _ ->
        if MapSet.member?(inbound_set, :https1) do
          handle_http1_ssl_request(
            ssl_socket,
            host,
            port,
            client_ip,
            user_id,
            auth_info,
            conn_stats
          )
        else
          Logger.warning(
            "Protocol not allowed: tenant=#{tenant_id} protocol=https1 client_ip=#{client_ip}"
          )

          ProxyHelpers.refuse_inbound_protocol(ssl_socket)
          ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal, conn_stats)
        end
    end
  end

  defp handle_http2_negotiated(ssl_socket, host, client_ip, user_id, auth_info) do
    Logger.debug("[SSL] HTTP/2 negotiated via ALPN for #{host}, validating connection preface")
    :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)
    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id)
    expected_preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

    case :ssl.recv(ssl_socket, 24, 5000) do
      {:ok, ^expected_preface} ->
        Logger.debug("[SSL] HTTP/2 preface validated for #{host}, starting handler")
        connection_id = :erlang.unique_integer([:positive])

        # The `connection_id` above is a fresh id for the dispatcher's
        # logging/recording — NOT the tracker key (that's the outer CONNECT
        # connection's id, in Logger metadata). Upgrade the outer entry's
        # shutdown target from the phase-3 socket nudge to the codec's
        # message-based drain: the streaming codec runs in THIS process and
        # answers `:graceful_shutdown` with GOAWAY(NO_ERROR) + drain, which
        # beats having the socket yanked mid-stream.
        set_connection_shutdown_target({:http2, self()})

        # T044/T046: route through the byte-faithful dispatcher. PathSelector
        # consults the tenant's H2 outbound allowance; if granted, the H2
        # connection is forwarded byte-faithful (entry point :h2_alpn).
        # Otherwise dispatch falls back to the existing GenServer handler.
        _summary =
          Http2Handler.dispatch_streaming_or_handle(
            ssl_socket,
            tenant_id,
            protocol: :tls_alpn_h2,
            remaining_data: <<>>,
            connection_id: connection_id,
            client_ip: client_ip,
            user_id: user_id,
            auth_info: auth_info,
            socket_type: :ssl,
            settings_sent: false
          )

        # The codec records the inbound_connections close itself (with the
        # real close reason and refusal stats, on every terminal path) — just
        # close the socket here. Recording it again would overwrite the
        # codec's close_reason with :normal.
        ProxyHelpers.close_socket(ssl_socket)

      {:ok, invalid_preface} ->
        Logger.error("[SSL] Invalid HTTP/2 preface for #{host}: #{inspect(invalid_preface)}")
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :invalid_h2_preface)

      {:error, :timeout} ->
        # Expected client behavior, not an error: browsers open speculative
        # preconnects (TLS+ALPN done, no request yet) — google.com et al.
        # If nothing needed the socket within the window, reap it quietly.
        # Chrome transparently reopens on demand.
        Logger.warning(
          "[SSL] No HTTP/2 preface from client for #{host} — closing idle connection " <>
            "(likely a browser speculative preconnect)"
        )

        ProxyHelpers.close_connection(ssl_socket, inbound_id, :h2_preface_timeout)

      {:error, :closed} ->
        Logger.warning(
          "[SSL] Client closed connection to #{host} before sending the HTTP/2 preface " <>
            "(likely an abandoned preconnect)"
        )

        ProxyHelpers.close_connection(ssl_socket, inbound_id, :closed_before_preface)

      {:error, reason} ->
        Logger.error("[SSL] Failed to read HTTP/2 preface for #{host}: #{inspect(reason)}")
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :h2_preface_error)
    end
  end

  defp handle_http1_ssl_request(ssl_socket, host, port, client_ip, user_id, auth_info, conn_stats) do
    Logger.debug("[SSL] No HTTP/2 ALPN negotiated for #{host}, parsing as HTTP/1.1")

    tenant_id = if auth_info, do: Map.get(auth_info, :tenant_id), else: nil
    inbound_id = if auth_info, do: Map.get(auth_info, :inbound_connection_id)

    # Legacy parse-reserialize SSL forwarding was removed (feature 024), so
    # `maybe_dispatch_streaming_ssl` always takes ownership: `:handled` (the
    # streaming forwarder ran to its end), `:not_dispatched` (a 502 refusal,
    # or the client never sent a request) or `:hijacked` (a wss upgrade
    # handed the socket to WebSocketRelay). The match asserts that invariant
    # — a regression would crash loudly rather than silently.
    case maybe_dispatch_streaming_ssl(
           ssl_socket,
           client_ip,
           tenant_id,
           user_id,
           auth_info,
           host,
           port
         ) do
      :handled ->
        # The forwarder recorded the inbound_connections close itself (with
        # the real close reason and its per-connection counters) and closed
        # the socket. Recording it again here was a second, independent
        # writer on the same row: it overwrote the forwarder's close_reason
        # with :normal whenever it landed last, and sent the live monitor a
        # second close event carrying zero counters. `close_socket/1` is
        # still needed for the tenant slot it releases.
        ProxyHelpers.close_socket(ssl_socket)

      :not_dispatched ->
        # The forwarder never ran, so nothing has recorded the close.
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal, conn_stats)

      :hijacked ->
        # WebSocketRelay owns the SSL socket now and has already recorded the
        # inbound close with real stats. Closing here (a non-owning process)
        # would tear down the live relay and overwrite its close_reason.
        :ok
    end
  end

  # FR-019a: HTTP/1.1 inside a TLS-terminated CONNECT-MITM tunnel uses the same
  # streaming dispatch rules as plaintext HTTP/1.1. Auth has already happened
  # on the outer CONNECT request, so `auth_info` already carries `tenant_id` and
  # we only need to consult PathSelector. Returns `:handled` when the streaming
  # forwarder ran: it took (and released) ownership of the SSL socket and
  # recorded the inbound close, so the caller must not record another.
  # `:not_dispatched` when the forwarder never ran (a refusal, or no request
  # arrived) and the close is the caller's to record. `:hijacked` when a wss
  # upgrade handed the socket to WebSocketRelay (caller must NOT close it).
  defp maybe_dispatch_streaming_ssl(
         ssl_socket,
         _client_ip,
         nil,
         _user_id,
         _auth_info,
         _host,
         _port
       ) do
    # No tenant context inside the MITM tunnel, so no codec can be chosen.
    # Unreachable under normal auth (the outer CONNECT already resolved the
    # tenant) — refuse.
    send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
    :not_dispatched
  end

  defp maybe_dispatch_streaming_ssl(
         ssl_socket,
         client_ip,
         tenant_id,
         _user_id,
         auth_info,
         connect_host,
         connect_port
       ) do
    case PathSelector.select_streaming(:http1, tenant_id, []) do
      :refuse ->
        # Defensive: PathSelector never returns `:refuse` for `:http1`
        # inbound (h2c rides streaming; protocol_mismatch is bridged).
        send_ssl_error_response(ssl_socket, 502, "Bad Gateway")
        :not_dispatched

      {:streaming, %{codec: :h1} = decision} ->
        Logger.debug(
          "[streaming] dispatching HTTPS HTTP/1.1 inside CONNECT-MITM tunnel from #{client_ip} (tenant=#{tenant_id}, target=#{connect_host}:#{connect_port})"
        )

        :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])

        case :ssl.recv(ssl_socket, 0, 30_000) do
          {:ok, initial_data} ->
            streaming_auth_info =
              Map.take(auth_info, [
                :method,
                :ip,
                :tenant_id,
                :display_name,
                :client_id,
                :inbound_connection_id,
                # See plaintext path: the mock/spy version selection.
                :mock_version,
                :spy_version,
                # Internal-token replays may opt out of being recorded.
                :record_exchange,
                # A credential-carrying internal fetch (auth-profile token).
                :redact_credentials,
                # The trace an internal sender records the request in
                # (`Proxy.TraceContext`).
                :trace_id,
                # The token an auth-profile token fetch is fetching: a
                # pipeline call must not wait for it (`Plugins.Request`).
                :token_fetch,
                # The environment a replay chose (`Proxy.RequestEnvironment`).
                :chosen_environment,
                # A simulation run's login (`Simulated.outside_run?/2`).
                :run_login,
                # Who is told what the request's pipelines redact
                # (`InternalHttpClient`).
                :redaction_to,
                # One of the assistant's own model calls (`Alternera.AssistantTraffic`).
                :assistant_traffic
              ])

            ctx = %{
              decision: {:streaming, %{decision | transport: :tls}},
              tenant_id: tenant_id,
              client_ip: client_ip,
              auth_info: streaming_auth_info,
              inbound_connection_id: Map.get(streaming_auth_info, :inbound_connection_id)
            }

            result =
              Forwarder.handle_connection(
                ssl_socket,
                ctx,
                initial_data: initial_data,
                upstream_authority: {connect_host, connect_port}
              )

            case result do
              :ok ->
                :handled

              :hijacked ->
                # WebSocket (wss) upgrade: the streaming pool path handed the
                # SSL socket to WebSocketRelay (T104). Ownership is gone — the
                # caller must NOT close or re-dispatch it. Propagate `:hijacked`
                # (not `:handled`) so `handle_http1_ssl_request` skips its close;
                # collapsing to `:handled` here closed the live relay's socket
                # from a non-owning process and overwrote the real close_reason.
                :hijacked

              {:error, reason} ->
                Logger.warning(
                  "[streaming] HTTPS forward error (tenant=#{tenant_id}, " <>
                    "CONNECT #{connect_host}:#{connect_port}): #{inspect(reason)}"
                )

                :handled
            end

          {:error, :closed} ->
            :not_dispatched

          {:error, reason} ->
            Logger.warning(
              "[streaming] HTTPS initial recv failed (tenant=#{tenant_id}, " <>
                "CONNECT #{connect_host}:#{connect_port}): #{inspect(reason)}"
            )

            :not_dispatched
        end
    end
  end

  defp handle_fully_mocked_ssl_requests(
         ssl_socket,
         host,
         port,
         client_ip,
         mock_mock_id,
         auth_info
       ) do
    case parse_ssl_request(ssl_socket, client_ip) do
      {:ok, request_data} ->
        # Each request is activity: without the touch
        # `ConnectionTracker.cleanup_stale/0` kills a busy mocked tunnel
        # 300 s after its `CONNECT`.
        touch_connection_activity()

        Logger.info(
          "🎭 MOCKED HTTPS REQUEST: #{request_data.method} #{LogSafe.url(to_string(request_data.uri))} (using mock ID: #{mock_mock_id})"
        )

        # Always use the mock request ID from the CONNECT header
        # The actual request might not have the header, so we use the one from CONNECT.
        # The inner request's headers still matter: serve-time re-compression
        # negotiates on ITS `Accept-Encoding`, so a mock with a remembered
        # coding answers this door the same way it answers the streaming one.
        headers = Map.get(request_data, :headers) || %{}

        case DraftCall.take_map(headers) do
          {nil, headers} ->
            handle_mocked_ssl_request_with_id(
              ssl_socket,
              mock_mock_id,
              host,
              port,
              client_ip,
              auth_info,
              %{headers: headers, method: request_data.method}
            )

          # The mock would answer, and no draft would run.
          {_presented, _headers} ->
            Logger.warning(
              "[CONNECT] draft call refused: a test's mock answers every request of this tunnel " <>
                "(mock=#{mock_mock_id} tenant=#{inspect(Map.get(auth_info, :tenant_id))}) -> 403"
            )

            _ = :ssl.send(ssl_socket, draft_refusal_response())
            inbound_id = Map.get(auth_info, :inbound_connection_id)
            ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)
        end

      {:error, :closed} ->
        Logger.debug("SSL connection closed by client for mocked #{host}")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)

      {:error, :timeout} ->
        # Idle connection timeout - browser connection pooling
        Logger.debug("SSL connection idle timeout for mocked #{host} (browser connection pool)")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :idle_timeout)

      {:error, {:invalid_request, raw_data}} ->
        # Log a sample of the invalid data for debugging
        sample = DraftCall.mask(String.slice(raw_data || "", 0, 200))
        Logger.warning("Invalid request format for mocked #{host}: #{inspect(sample)}")

        # Send a 400 Bad Request response before closing
        send_ssl_error_response(ssl_socket, 400, "Bad Request - Invalid HTTP Format")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)

      {:error, reason} ->
        Logger.error("Failed to parse SSL request for mocked #{host}: #{inspect(reason)}")
        send_ssl_error_response(ssl_socket, 400, "Bad Request")
        inbound_id = Map.get(auth_info, :inbound_connection_id)
        ProxyHelpers.close_connection(ssl_socket, inbound_id, :normal)
    end
  end

  defp handle_mocked_ssl_request_with_id(
         ssl_socket,
         test_id,
         host,
         port,
         client_ip,
         auth_info,
         request
       ) do
    Logger.info("🎭 Retrieving test response for ID: #{test_id}")

    tenant_id = Map.get(auth_info, :tenant_id)

    case TestHook.get_test_response(test_id, tenant_id, request) do
      {:ok, test_response} ->
        # Create a Response from the test data
        response = TestHook.create_response(test_response)

        Logger.info(
          "✅ Returning test HTTPS response: #{response.status} (no upstream connection)"
        )

        # Send the test response through SSL socket
        send_ssl_response_to_client(ssl_socket, response, Map.get(request, :method))

        # Continue handling more requests on this SSL connection
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :test_disabled} ->
        Logger.warning("❌ Test failed - test disabled: #{test_id}")

        error_response =
          TestHook.create_error_response(404, "Test is disabled", test_id)

        send_ssl_response_to_client(ssl_socket, error_response, Map.get(request, :method))

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :not_a_mock} ->
        Logger.warning("❌ Test failed - not a mock test: #{test_id}")

        error_response =
          TestHook.create_error_response(404, "Test is not a mock type", test_id)

        send_ssl_response_to_client(ssl_socket, error_response, Map.get(request, :method))

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)

      {:error, :test_not_found} ->
        Logger.warning("❌ Test not found: #{test_id}")

        error_response =
          TestHook.create_error_response(404, "Test not found", test_id)

        send_ssl_response_to_client(ssl_socket, error_response, Map.get(request, :method))

        # Continue handling more requests
        handle_fully_mocked_ssl_requests(ssl_socket, host, port, client_ip, test_id, auth_info)
    end
  end

  @doc """
  Record the 502 row an unreachable CONNECT target produces.

  Public because BOTH front doors must record the same row for the same
  failure: this leg's `handle_passthrough_connect/6` and the TLS leg's
  `SecureIngress.passthrough_relay/5`. A second copy over there is exactly
  how the two legs drift — the TLS leg answered 502 on the wire while
  recording nothing at all, so tunnel failures behind the companion relay
  left no trace in the traffic log.

  `ctx` carries `:tenant_id`, `:user_id`, `:auth_info` and `:connect_start`
  (a `System.monotonic_time(:microsecond)` stamp taken when the CONNECT
  arrived). Recording is skipped when the tenant is unknown, the exchange is
  filtered out, or the recording rate limit says so.
  """
  @spec record_failed_connect_exchange(map(), String.t(), :inet.port_number(), term(), map()) ::
          :ok
  def record_failed_connect_exchange(request_data, host, port, reason, ctx) do
    error_message = "Failed to connect to upstream #{host}:#{port}: #{inspect(reason)}"

    # Record the same detail the client received on the wire (the
    # caller's error response formats `reason` into the body) — a bare
    # "Connection failed" row hid the concrete dial failure.
    record_connect_exchange(request_data, host, port, reason, ctx, 502, error_message)
  end

  @doc """
  Record the 403 row a CONNECT target the SSRF guard refused produces, with
  the `ssrf_refusal_response/0` body the client received. Both legs call it,
  for the reason `record_failed_connect_exchange/5` gives. The row's
  termination is `{:proxy_refused, :refused_address}`, which is what the
  monitor's note on a blocked address keys on; the target is the row's URL.
  Takes the same `ctx`.
  """
  @spec record_refused_connect_exchange(
          map(),
          String.t(),
          :inet.port_number(),
          {:ssrf_blocked, term()} | {:draft_header, :connect},
          map()
        ) :: :ok
  def record_refused_connect_exchange(request_data, host, port, {:ssrf_blocked, _} = reason, ctx) do
    record_connect_exchange(request_data, host, port, reason, ctx, 403, "Access denied\n")
  end

  def record_refused_connect_exchange(request_data, host, port, {:draft_header, _} = reason, ctx) do
    why = "the header was on the CONNECT; a draft is named on the request inside the tunnel"

    Logger.warning(
      "[CONNECT] draft call refused: #{why} (tenant=#{inspect(ctx.tenant_id)}) -> 403"
    )

    ctx = %{ctx | auth_info: DraftCall.put_refusal(ctx.auth_info, why)}
    text = DraftCall.refused_text()
    record_connect_exchange(request_data, host, port, reason, ctx, 403, text)
  end

  defp record_connect_exchange(request_data, host, port, reason, ctx, status, body) do
    tenant_id = Map.get(ctx, :tenant_id)

    if tenant_id && should_record_exchange(request_data, tenant_id) &&
         should_record_based_on_rate_limit(tenant_id) do
      url = "https://#{host}:#{port}"
      connect_duration = System.monotonic_time(:microsecond) - Map.fetch!(ctx, :connect_start)
      # Normalize headers to lowercase for consistency with other exchange
      # recordings, then drop the client's proxy credentials: this row is
      # persisted and rendered in the monitor, and header redaction is
      # opt-in per tenant, so a tenant that never enabled it would otherwise
      # keep base64 proxy passwords at rest. Every forwarding path already
      # strips these before the bytes leave the proxy; recording is the one
      # place they could still land.
      normalized_request_data =
        request_data
        |> downcase_request_headers()
        |> strip_proxy_credentials()

      prepared_request =
        HttpExchangeRecorder.broadcast_request(
          normalized_request_data,
          url,
          Map.get(ctx, :user_id),
          Map.get(ctx, :auth_info, %{}),
          nil
        )

      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request,
        body,
        connect_duration,
        status,
        body,
        "text/plain",
        # Feature 038: the upstream never answered the dial.
        termination: reason,
        termination_phase: :awaiting_response_head
      )
    end

    :ok
  end

  defp downcase_request_headers(%{headers: headers} = request_data)
       when is_list(headers) or is_map(headers) do
    # Last occurrence wins on case-duplicate keys, matching the legacy
    # normalize_request_headers/1 semantics this replaced.
    normalized =
      Enum.reduce(headers, %{}, fn {k, v}, acc ->
        Map.put(acc, HeaderUtils.entering_name(to_string(k)), v)
      end)

    %{request_data | headers: normalized}
  end

  defp downcase_request_headers(request_data), do: request_data

  # Runs AFTER downcasing, so the keys are already normalized. Only the
  # proxy's OWN credential is dropped — `authorization` belongs to the
  # upstream exchange the user is here to inspect, and is the redactor's
  # business, not this function's.
  @recording_credential_headers ~w(proxy-authorization)

  defp strip_proxy_credentials(%{headers: headers} = request_data) when is_map(headers) do
    %{request_data | headers: Map.drop(headers, @recording_credential_headers)}
  end

  defp strip_proxy_credentials(%{headers: headers} = request_data) when is_list(headers) do
    kept =
      Enum.reject(headers, fn {k, _v} ->
        HeaderUtils.lower_in?(to_string(k), @recording_credential_headers)
      end)

    %{request_data | headers: kept}
  end

  defp strip_proxy_credentials(request_data), do: request_data

  # Update connection type using connection_id from Logger metadata
  defp update_connection_type(conn_type) do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.set_type(conn_id, conn_type)
    end
  end

  # Touch connection activity using connection_id from Logger metadata
  defp touch_connection_activity do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.touch(conn_id)
    end
  end

  # Register a protocol-aware shutdown target for the current connection.
  # See ConnectionTracker.set_shutdown_target/2 for the accepted shapes.
  defp set_connection_shutdown_target(target) do
    case Logger.metadata()[:con_id] do
      nil -> :ok
      conn_id -> ConnectionTracker.set_shutdown_target(conn_id, target)
    end
  end

  # Record inbound connection open + TLS info after successful SSL handshake
  defp record_inbound_connection_open(
         ssl_socket,
         cert_file,
         host,
         port,
         client_ip,
         tenant_id,
         handshake_duration_us,
         auth_info
       ) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = ProxyHelpers.get_socket_peername_port(ssl_socket)
    auth_method = Map.get(auth_info, :method)

    # Extract TLS info inline (fast, ~1-5µs)
    tls_info = TlsInfoExtractor.extract_tls_info(ssl_socket)
    alpn = TlsInfoExtractor.extract_alpn_protocol(ssl_socket)

    # Extract proxy cert info (cached, ~1µs after first call)
    proxy_cert = TlsInfoExtractor.extract_proxy_cert_info(cert_file)

    # Determine connection type based on ALPN
    conn_type = if alpn == "h2", do: :http2, else: :https

    auth_method = ProxyHelpers.auth_method_to_string(auth_method)

    inbound_id =
      ConnectionRecorder.record_inbound_open(
        %{
          connection_id: connection_id,
          connection_type: conn_type,
          client_ip: client_ip,
          client_port: client_port,
          target_host: host,
          target_port: port,
          tenant_id: tenant_id,
          alpn_protocol: alpn,
          handshake_duration_us: handshake_duration_us,
          auth_method: auth_method
        }
        |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
        |> Map.merge(tls_info)
        |> Map.merge(proxy_cert)
        |> Map.merge(ConnectionRecorder.local_addr_attrs(ssl_socket))
      )

    inbound_id
  end

  defp stream_file_chunked(socket, file_path, send_fn) do
    case File.open(file_path, [:read, :binary, :raw]) do
      {:ok, file} ->
        try do
          stream_file_chunks_chunked(file, socket, send_fn)
          # Send final chunk (0-length) to signal end
          send_fn.(socket, "0\r\n\r\n")
        after
          File.close(file)
        end

      {:error, reason} ->
        Logger.error(
          "[HttpProxyServer] Failed to open file for streaming: #{file_path}, reason: #{inspect(reason)}"
        )

        # Send empty terminator on error
        send_fn.(socket, "0\r\n\r\n")
    end
  end

  defp stream_file_chunks_chunked(file, socket, send_fn) do
    case IO.binread(file, @file_stream_chunk_size) do
      :eof ->
        :ok

      {:error, reason} ->
        Logger.error("[HttpProxyServer] Error reading file chunk: #{inspect(reason)}")
        :ok

      data when is_binary(data) ->
        # Send chunk in HTTP chunked format: <size in hex>\r\n<data>\r\n
        chunk_size = byte_size(data)
        chunk = [Integer.to_string(chunk_size, 16), "\r\n", data, "\r\n"]
        send_fn.(socket, chunk)
        stream_file_chunks_chunked(file, socket, send_fn)
    end
  end

  @doc """
  Counts one passthrough tunnel for the tenant's passthrough statistics
  (`PassthroughStatsCollector`, through the
  `[:alternera, :passthrough, :connection]` event). Each door that
  opens a blind tunnel calls it once; `tunnel_data/5` then adds the
  tunnel's bytes when it closes, without counting it again.
  """
  @spec count_passthrough_connection(String.t() | nil, String.t(), term(), term()) :: :ok
  def count_passthrough_connection(nil, _host, _port, _client_ip), do: :ok

  def count_passthrough_connection(tenant_id, host, port, client_ip) do
    :telemetry.execute(
      [:alternera, :passthrough, :connection],
      %{count: 1},
      %{
        tenant_id: tenant_id,
        host: host,
        port: port,
        client_ip: client_ip,
        timestamp: System.system_time(:millisecond)
      }
    )
  end

  @doc """
  Single-process CONNECT tunnel: both sockets owned by the handler process.
  No spawning, no socket transfer, no ETS — just a unified receive loop.
  At 2000 concurrent tunnels: 2000 processes instead of 6000.

  Transport-generic on BOTH sides (`:gen_tcp` port or `:sslsocket`), so the
  TLS leg's CONNECT (`SecureIngress.handle_connect_over_tls/5`) shares it
  rather than growing a second tunnel implementation — that is where the
  operator-tunable idle timeout, passthrough byte stats and idle-vs-clean
  close attribution live.

  Both sockets must already be controlled by the calling process. Closes
  both before returning.
  """
  @spec tunnel_data(
          :gen_tcp.socket() | :ssl.sslsocket(),
          :gen_tcp.socket() | :ssl.sslsocket(),
          String.t() | nil,
          String.t() | nil,
          binary() | nil
        ) :: :ok | :timeout
  def tunnel_data(client_socket, upstream_socket, tenant_id, host, inbound_id) do
    # Both sockets already controlled by self() — no transfer needed.
    tunnel_set_active(client_socket, @client_active_reads)
    tunnel_set_active(upstream_socket, @upstream_active_reads)

    tunnel_timeout = ProxyHelpers.get_inbound_timeout(:tunnel_idle_timeout_ms, 600_000)

    {bytes_sent, bytes_received, reason} =
      unified_tunnel_loop(client_socket, upstream_socket, tunnel_timeout, 0, 0)

    # The tunnel's bytes, once it closes. Its connection was counted when it
    # opened (`handle_passthrough_connect/6`), so this record adds none.
    if tenant_id && host && (bytes_sent > 0 || bytes_received > 0) do
      PassthroughStatsCollector.record_passthrough_request(tenant_id, %{
        type: :https_passthrough,
        host: host,
        connection_count: 0,
        bytes_sent: bytes_sent,
        bytes_received: bytes_received
      })
    end

    # Record inbound connection close with byte stats
    if inbound_id do
      close_reason = if reason == :timeout, do: :idle_timeout, else: :normal

      ConnectionRecorder.record_inbound_close(inbound_id, close_reason, %{
        bytes_sent: bytes_sent,
        bytes_received: bytes_received,
        tenant_id: tenant_id
      })
    end

    # Close both sockets (handles both TCP and SSL)
    close_tunnel_socket(client_socket)
    close_tunnel_socket(upstream_socket)

    if reason == :timeout, do: :timeout, else: :ok
  end

  # Enable active mode on a socket (TCP or SSL) for `reads` messages
  defp tunnel_set_active(socket, reads) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.setopts(s, [{:active, reads}])
      s when is_port(s) -> :inet.setopts(s, [{:active, reads}])
    end
  end

  # Unified tunnel loop: handles messages from both client and upstream sockets
  # in a single process. Byte counts are simple integer accumulators.
  #
  # Every data clause refreshes this connection's ConnectionTracker row.
  # Before that, nothing in the blind tunnel ever touched it, so
  # `cleanup_stale/0` hard-killed a passthrough tunnel 300s after `set_type`
  # regardless of traffic — the tunnel's own (longer) idle timeout was
  # unreachable and the inbound row closed as a kill instead of
  # `:idle_timeout`. `touch/1` skips the ETS write when the row is already
  # stamped with the current second, so per-chunk calls cost one lookup.
  defp unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv) do
    receive do
      # Client → Upstream (TCP)
      {:tcp, ^client, data} ->
        touch_connection_activity()

        case send_to_tunnel_socket(upstream, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent + byte_size(data),
              bytes_recv
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Upstream → Client (TCP)
      {:tcp, ^upstream, data} ->
        touch_connection_activity()

        case send_to_tunnel_socket(client, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent,
              bytes_recv + byte_size(data)
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Re-enable active mode when either socket goes passive (TCP)
      {:tcp_passive, ^client} ->
        :inet.setopts(client, [{:active, @client_active_reads}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      {:tcp_passive, ^upstream} ->
        :inet.setopts(upstream, [{:active, @upstream_active_reads}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      # Connection closed (TCP)
      {:tcp_closed, _} ->
        {bytes_sent, bytes_recv, :normal}

      {:tcp_error, _, reason} ->
        {bytes_sent, bytes_recv, reason}

      # Client → Upstream (SSL)
      {:ssl, ^client, data} ->
        touch_connection_activity()

        case send_to_tunnel_socket(upstream, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent + byte_size(data),
              bytes_recv
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Upstream → Client (SSL)
      {:ssl, ^upstream, data} ->
        touch_connection_activity()

        case send_to_tunnel_socket(client, data) do
          :ok ->
            unified_tunnel_loop(
              client,
              upstream,
              timeout,
              bytes_sent,
              bytes_recv + byte_size(data)
            )

          {:error, reason} ->
            {bytes_sent, bytes_recv, reason}
        end

      # Re-enable active mode when either socket goes passive (SSL)
      {:ssl_passive, ^client} ->
        :ssl.setopts(client, [{:active, @client_active_reads}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      {:ssl_passive, ^upstream} ->
        :ssl.setopts(upstream, [{:active, @upstream_active_reads}])
        unified_tunnel_loop(client, upstream, timeout, bytes_sent, bytes_recv)

      # Connection closed (SSL)
      {:ssl_closed, _} ->
        {bytes_sent, bytes_recv, :normal}

      {:ssl_error, _, reason} ->
        {bytes_sent, bytes_recv, reason}
    after
      timeout ->
        {bytes_sent, bytes_recv, :timeout}
    end
  end

  # Send data to either a TCP or SSL socket
  defp send_to_tunnel_socket(socket, data) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.send(s, data)
      s when is_port(s) -> :gen_tcp.send(s, data)
    end
  end

  # Close either a TCP or SSL socket
  defp close_tunnel_socket(socket) do
    case socket do
      s when is_tuple(s) and elem(s, 0) == :sslsocket -> :ssl.close(s)
      s when is_port(s) -> :gen_tcp.close(s)
    end
  end

  # Parse SSL request from socket
  # IMPORTANT: Socket must be in :http_bin packet mode before calling this function
  # to ensure paths and headers are returned as binaries (not charlists)
  defp parse_ssl_request(ssl_socket, client_ip) do
    initial_timeout = ProxyHelpers.get_inbound_timeout(:initial_request_timeout_ms, 30_000)

    case :ssl.recv(ssl_socket, 0, initial_timeout) do
      {:ok, {:http_request, method, uri, version}} ->
        parse_valid_http_request(ssl_socket, method, uri, version, client_ip)

      {:ok, {:http_header, _, _, _, _}} ->
        handle_header_instead_of_request(ssl_socket, client_ip)

      {:ok, {:http_error, raw_request}} ->
        handle_http_error_response(raw_request, client_ip)

      {:ok, raw_data} when is_binary(raw_data) ->
        Logger.warning("Received raw HTTP data, parsing manually")
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

      {:error, :timeout} = error ->
        Logger.debug("SSL connection idle timeout (browser connection pool)")
        error

      error ->
        Logger.error("Failed to parse SSL request: #{inspect(error)}")
        error
    end
  end

  defp parse_valid_http_request(ssl_socket, method, uri, version, client_ip) do
    :ssl.setopts(ssl_socket, [{:packet, :httph_bin}])

    with {:ok, headers} <- read_ssl_headers(ssl_socket),
         {:ok, body} <- read_ssl_body(ssl_socket, headers) do
      {:ok,
       %{
         method: to_string(method),
         uri: uri,
         version: version,
         headers: headers,
         body: body,
         client_ip: client_ip
       }}
    end
  end

  defp handle_header_instead_of_request(ssl_socket, client_ip) do
    Logger.warning("Received header instead of request line, resetting socket state")
    :ssl.setopts(ssl_socket, [{:packet, :raw}])

    case :ssl.recv(ssl_socket, 0, 1_000) do
      {:ok, raw_data} when is_binary(raw_data) ->
        parse_complete_raw_http_request(raw_data, client_ip)

      {:error, :closed} ->
        {:error, :closed}

      _ ->
        {:error, :invalid_request_state}
    end
  end

  defp handle_http_error_response(raw_request, client_ip) do
    raw_binary =
      if is_list(raw_request), do: :erlang.list_to_binary(raw_request), else: raw_request

    if http2_preface?(raw_binary) do
      Logger.error(
        "Received HTTP/2 preface data in HTTP/1.1 context - client protocol violation. " <>
          "ALPN did not negotiate h2 but client sent HTTP/2 data: #{inspect(DraftCall.mask(raw_binary))}"
      )

      {:error, {:invalid_request, "HTTP/2 preface without ALPN negotiation"}}
    else
      Logger.warning(
        "HTTP parser failed, attempting raw parse: " <> inspect(DraftCall.mask(raw_binary))
      )

      parse_http_error_raw(raw_binary, client_ip)
    end
  end

  defp http2_preface?(data) do
    String.starts_with?(data, "SM") or String.contains?(data, "PRI * HTTP/2")
  end

  defp parse_http_error_raw(raw_binary, client_ip) do
    if String.contains?(raw_binary, "\r\n") do
      parse_complete_raw_http_request(raw_binary, client_ip)
    else
      parse_raw_http_request(raw_binary, client_ip)
    end
  end

  defp parse_raw_http_request(raw_request, client_ip) when is_binary(raw_request) do
    # Extract just the first line for parsing
    first_line =
      case String.split(raw_request, "\r\n", parts: 2) do
        [line | _] -> line
        _ -> raw_request
      end

    # Log suspicious data
    if String.contains?(first_line, "{") or String.contains?(first_line, "[") do
      Logger.error("JSON detected in request line: #{inspect(DraftCall.mask(first_line))}")
      Logger.error("Full raw_request: #{inspect(DraftCall.mask(raw_request))}")
      # If we detect JSON, this is likely not a request line at all
      # Try to find the actual request line earlier in the data
      {:error, {:invalid_request, raw_request}}
    else
      # Try to parse the raw HTTP request line
      case String.split(first_line, " ", parts: 3) do
        [method, path, version] ->
          # Check if version looks like HTTP
          if String.starts_with?(version, "HTTP") do
            # Valid HTTP request line - accept any method string
            request_data = %{
              method: method,
              uri: {:abs_path, path},
              version: {1, 1},
              headers: %{},
              body: "",
              client_ip: client_ip
            }

            {:ok, request_data}
          else
            Logger.warning(
              "Invalid HTTP version: #{inspect(version)} in request: #{inspect(first_line)}"
            )

            {:error, {:invalid_request, raw_request}}
          end

        _ ->
          Logger.warning("Invalid request line format: #{inspect(first_line)}")
          {:error, {:invalid_request, raw_request}}
      end
    end
  end

  defp parse_complete_raw_http_request(raw_data, client_ip) when is_binary(raw_data) do
    # Split the raw data into lines
    lines = String.split(raw_data, "\r\n")

    case lines do
      [request_line | rest] ->
        # Parse the request line
        case String.split(request_line, " ", parts: 3) do
          [method, path, version] ->
            # Check if version looks like HTTP
            if String.starts_with?(version, "HTTP") do
              # Parse headers and body - accept any method as long as version is HTTP
              {headers, body} = parse_headers_and_body(rest)

              # Log if method looks suspicious
              if String.length(method) > 10 or String.contains?(method, "{") do
                Logger.error(
                  "Suspicious method detected: #{inspect(method)} for path: #{inspect(LogSafe.url(path))}"
                )
              end

              # Create request data structure
              request_data = %{
                method: method,
                uri: {:abs_path, path},
                version: parse_http_version(version),
                headers: headers,
                body: body,
                client_ip: client_ip
              }

              {:ok, request_data}
            else
              Logger.error("Invalid HTTP version in request line: #{request_line}")
              {:error, {:invalid_request, raw_data}}
            end

          _ ->
            Logger.error("Invalid request line: #{request_line}")
            {:error, {:invalid_request, raw_data}}
        end

      _ ->
        Logger.error("Empty or invalid HTTP request")
        {:error, {:invalid_request, raw_data}}
    end
  end

  defp parse_headers_and_body(lines) do
    parse_headers_and_body(lines, %{}, false)
  end

  defp parse_headers_and_body([], headers, _), do: {headers, ""}

  defp parse_headers_and_body(["" | rest], headers, false) do
    # Empty line marks end of headers
    body = Enum.join(rest, "\r\n")
    {headers, body}
  end

  defp parse_headers_and_body([line | rest], headers, false) do
    # Parse header line
    case String.split(line, ":", parts: 2) do
      [key, value] ->
        key = String.trim(key)
        value = String.trim(value)

        # HTTP/1.1 allows multiple headers with same name
        # Combine them with comma separator per RFC 7230 Section 3.2.2
        headers =
          case Map.get(headers, key) do
            nil -> Map.put(headers, key, value)
            existing -> Map.put(headers, key, HeaderFold.join(key, existing, value))
          end

        parse_headers_and_body(rest, headers, false)

      _ ->
        # Invalid header, skip it
        parse_headers_and_body(rest, headers, false)
    end
  end

  defp parse_http_version("HTTP/1.1"), do: {1, 1}
  defp parse_http_version("HTTP/1.0"), do: {1, 0}
  defp parse_http_version("HTTP/2"), do: {2, 0}
  defp parse_http_version(_), do: {1, 1}

  defp read_ssl_headers(ssl_socket) do
    read_ssl_headers_acc(ssl_socket, %{})
  end

  defp read_ssl_headers_acc(ssl_socket, headers) do
    headers_timeout = ProxyHelpers.get_inbound_timeout(:headers_timeout_ms, 10_000)

    case :ssl.recv(ssl_socket, 0, headers_timeout) do
      {:ok, {:http_header, _, field, _, value}} ->
        field_str =
          case field do
            atom when is_atom(atom) -> Atom.to_string(atom)
            binary when is_binary(binary) -> binary
            other -> to_string(other)
          end

        value_str = to_string(value)
        read_ssl_headers_acc(ssl_socket, Map.put(headers, field_str, value_str))

      {:ok, :http_eoh} ->
        {:ok, headers}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_ssl_body(ssl_socket, headers) do
    send_continue_if_expected(ssl_socket, headers)
    read_ssl_body_bytes(ssl_socket, headers)
  end

  defp send_continue_if_expected(ssl_socket, headers) do
    # Check if client expects 100-continue
    expects_continue =
      Enum.any?(headers, fn {key, value} ->
        HeaderUtils.lower?(key, "expect") && HeaderUtils.lower?(value, "100-continue")
      end)

    # Send 100 Continue if client expects it
    if expects_continue do
      case :ssl.send(ssl_socket, "HTTP/1.1 100 Continue\r\n\r\n") do
        :ok ->
          Logger.debug("Sent 100 Continue to client (SSL)")

        {:error, reason} ->
          Logger.error("Failed to send 100 Continue (SSL): #{inspect(reason)}")
          throw({:continue_send_failed, reason})
      end
    end
  end

  defp read_ssl_body_bytes(ssl_socket, headers) do
    # Check for chunked transfer encoding
    transfer_encoding =
      Enum.find_value(headers, fn {key, value} ->
        if HeaderUtils.lower?(key, "transfer-encoding") do
          HeaderUtils.lower_value(value)
        end
      end)

    content_length = get_content_length(headers)

    body_timeout = ProxyHelpers.get_inbound_timeout(:body_timeout_ms, 60_000)

    # A mock answers without the request body, so a chunked or large one is
    # drained rather than held in memory.
    cond do
      is_binary(transfer_encoding) and H1Grammar.chunked_final?(transfer_encoding) ->
        with :ok <- TlsBodyDrain.drain_chunked(ssl_socket, body_timeout), do: {:ok, ""}

      is_integer(content_length) and content_length >= streaming_threshold() ->
        with :ok <- TlsBodyDrain.drain_length(ssl_socket, content_length, body_timeout),
             do: {:ok, ""}

      is_integer(content_length) and content_length > 0 ->
        # Buffer small bodies (< streaming threshold) in memory
        :ssl.setopts(ssl_socket, [{:packet, :raw}])
        :ssl.recv(ssl_socket, content_length, body_timeout)

      true ->
        {:ok, ""}
    end
  end

  # A HEAD gets the head its GET would have and no body (RFC 9110 §9.3.2):
  # the connection is kept alive, and a client that sent HEAD reads the
  # bytes after the head as its next response.
  defp send_ssl_response_to_client(ssl_socket, %Response{} = response, method) do
    # Handle nil status (connection closed without response)
    if response.status == nil do
      Logger.error("Received response with nil status from upstream, returning 502 Bad Gateway")

      error_response =
        "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain\r\nContent-Length: 84\r\nConnection: close\r\n\r\nBad Gateway\n\nThe upstream server closed the connection without sending a response.\n"

      :ssl.send(ssl_socket, error_response)
      :ssl.close(ssl_socket)
      {:error, :no_status_from_upstream}
    else
      # Send status line
      status_line =
        "HTTP/1.1 #{response.status} #{ProxyHelpers.get_status_text(response.status)}\r\n"

      :ssl.send(ssl_socket, status_line)

      # Prepare body - handles both inline binary and streaming file indicator
      {body_binary, stream_file_path} = ssl_response_body(response.body, method)
      send_filtered_headers(ssl_socket, response.headers)

      # Status 101 means protocol switch - connection cannot be reused for HTTP
      connection_header =
        if response.status == 101, do: "Connection: close\r\n", else: "Connection: keep-alive\r\n"

      # For streamed files, use chunked transfer encoding
      # For inline bodies, use Content-Length
      case ssl_response_framing(response.status, method, body_binary, stream_file_path) do
        :no_body ->
          :ssl.send(ssl_socket, connection_header)
          :ssl.send(ssl_socket, "\r\n")

        {:length_only, content_length} ->
          :ssl.send(ssl_socket, "Content-Length: #{content_length}\r\n")
          :ssl.send(ssl_socket, connection_header)
          :ssl.send(ssl_socket, "\r\n")

        {:chunked, path} ->
          :ssl.send(ssl_socket, "Transfer-Encoding: chunked\r\n")
          :ssl.send(ssl_socket, connection_header)
          :ssl.send(ssl_socket, "\r\n")
          stream_file_chunked(ssl_socket, path, &:ssl.send/2)

        {:body, body} ->
          :ssl.send(ssl_socket, "Content-Length: #{byte_size(body)}\r\n")
          :ssl.send(ssl_socket, connection_header)
          :ssl.send(ssl_socket, "\r\n")
          if body != "", do: :ssl.send(ssl_socket, body)
      end

      # Reset socket to HTTP packet mode for next request
      :ssl.setopts(ssl_socket, [{:packet, :http_bin}, {:active, false}])
    end
  end

  # How the answer is framed on the kept-alive connection. A 1xx or 204
  # has neither body nor Content-Length (RFC 9110 §8.6); a 304 and the
  # answer to a HEAD state the length the body would have and send none
  # (§9.3.2, §15.4.5); a 205 has no content (§15.3.6) but is framed like
  # any answer (RFC 9112 §6.3), so it says Content-Length 0: a client reads
  # what follows the head as its next response.
  defp ssl_response_framing(status, _method, _body, _file)
       when status in 100..199 or status == 204,
       do: :no_body

  defp ssl_response_framing(205, _method, _body, _file), do: {:length_only, 0}

  defp ssl_response_framing(status, method, body, file) when status == 304 or method == "HEAD" do
    case file do
      {:head_length, size} -> {:length_only, size}
      nil -> {:length_only, byte_size(body)}
      path -> {:length_only, file_size(path)}
    end
  end

  defp ssl_response_framing(_status, _method, _body, path) when is_binary(path),
    do: {:chunked, path}

  defp ssl_response_framing(_status, _method, body, nil), do: {:body, body}

  defp file_size(path) do
    case File.stat(path) do
      {:ok, %File.Stat{size: size}} ->
        size

      {:error, reason} ->
        Logger.warning(
          "Could not read the size of #{path} for a bodiless answer: #{inspect(reason)}"
        )

        0
    end
  end

  # The body to send and, for a file-backed body, the file to stream
  # chunked (or, for a HEAD, `{:head_length, size}`: its length alone).
  defp ssl_response_body(nil, _method), do: {"", nil}
  defp ssl_response_body("", _method), do: {"", nil}
  defp ssl_response_body({:stream_file, _path, size}, "HEAD"), do: {"", {:head_length, size}}
  defp ssl_response_body({:stream_file, path, _size}, _method), do: {"", path}
  defp ssl_response_body(binary, _method) when is_binary(binary), do: {binary, nil}
  defp ssl_response_body(other, _method), do: {Jason.encode!(other), nil}

  # Hop-by-hop headers and the ones this answer sets itself are left out.
  @ssl_response_dropped_headers [
    "transfer-encoding",
    "content-length",
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "upgrade",
    "proxy-connection"
  ]

  defp send_filtered_headers(ssl_socket, headers) do
    headers
    |> Enum.reject(fn {key, _values} ->
      HeaderUtils.lower_in?(key, @ssl_response_dropped_headers)
    end)
    |> Enum.each(fn {key, values} when is_list(values) ->
      Enum.each(values, fn value -> :ssl.send(ssl_socket, "#{key}: #{value}\r\n") end)
    end)
  end

  # Every call site sends a bodyless status line: the detailed-body arities
  # this used to carry were only ever reached with a nil reason, so the
  # formatting branch was dead. Detailed 502 bodies for a failed dial are
  # built by `ProxyHelpers.send_error_response/5` on the plaintext path.
  # Every call site closes the tunnel after it, so the answer says so (F24).
  defp send_ssl_error_response(ssl_socket, status_code, status_text) do
    response =
      "HTTP/1.1 #{status_code} #{status_text}\r\n" <>
        "Content-Length: 0\r\n" <>
        "Connection: close\r\n" <>
        "\r\n"

    :ssl.send(ssl_socket, response)
  end

  def should_record_exchange(_request_data, tenant_id),
    do: PipelineHook.record_exchanges?(tenant_id)

  def should_record_based_on_rate_limit(nil), do: true

  def should_record_based_on_rate_limit(tenant_id) do
    # An admin's manual recording pause must be honored FIRST — check_http_limit/1
    # short-circuits to {:ok, :record} for tenants with rate limiting disabled
    # without consulting the manual-pause mode. Same guard the streaming HTTP
    # (Streaming.Recording) and WebSocket (WebSocketRecorder) paths use.
    not RateLimitChecker.manually_paused?(tenant_id, :http) and
      case RateLimitChecker.check_http_limit(tenant_id) do
        {:ok, :record} -> true
        {:error, :rate_limited, _reason} -> false
      end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp record_client_handshake_error(
         tenant_id,
         host,
         port,
         error_reason,
         cert_file,
         socket,
         client_ip,
         auth_info
       ) do
    {error_type, error_message} = CertificateError.classify_ssl_error(error_reason)

    # Record inbound connection so the cert error can link to it
    inbound_id =
      record_handshake_error_inbound_connection(
        socket,
        host,
        port,
        client_ip,
        tenant_id,
        auth_info
      )

    # Read the certificate PEM if available
    certificate_pem =
      case cert_file do
        nil ->
          nil

        path when is_binary(path) ->
          case File.read(path) do
            {:ok, pem} -> pem
            {:error, _} -> nil
          end

        _ ->
          nil
      end

    attrs = %{
      tenant_id: tenant_id,
      host: host,
      port: port,
      error_direction: :client_handshake,
      error_type: error_type,
      error_message: error_message,
      server_certificate_pem: certificate_pem,
      inbound_connection_id: inbound_id,
      occurred_at: DateTime.utc_now()
    }

    case CertificateErrorRecorder.create(attrs) do
      {:ok, error_id} ->
        Logger.info(
          "[SSL Error] Recorded client handshake error for #{host}:#{port} - #{error_type}"
        )

        # Broadcast to LiveView subscribers via StreamBuffer
        error_map = CertificateErrorRecorder.build_error_map(attrs, error_id)
        tenant_id_str = Alternera.StreamTypes.normalize_tenant_id(tenant_id)
        stream_type = Alternera.StreamTypes.certificate_errors(tenant_id_str)

        Alternera.StreamBuffer.add_message(
          stream_type,
          {:certificate_error_created, error_map},
          %{tenant_id: tenant_id_str}
        )

      {:error, error} ->
        Logger.error("[SSL Error] Failed to record client handshake error: #{inspect(error)}")
    end

    inbound_id
  end

  # Record an inbound connection for a failed client handshake.
  # Returns the inbound_connection_id for the caller to pass to close_connection/3.
  defp record_handshake_error_inbound_connection(
         socket,
         host,
         port,
         client_ip,
         tenant_id,
         auth_info
       ) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    {client_port, _} = ProxyHelpers.get_socket_peername_port(socket)

    ConnectionRecorder.record_inbound_open(
      %{
        connection_id: connection_id,
        connection_type: :https,
        client_ip: client_ip,
        client_port: client_port,
        target_host: host,
        target_port: port,
        tenant_id: tenant_id
      }
      |> Map.merge(ConnectionRecorder.client_attrs(auth_info))
      |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
    )
  end
end
