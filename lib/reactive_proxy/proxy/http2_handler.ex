defmodule ReactiveProxy.Proxy.Http2Handler do
  @moduledoc """
  Handles HTTP/2 cleartext (h2c) connections with prior knowledge.
  Implements HTTP/2 frame processing, stream management, and CONNECT method support.

  Uses GenServer to properly handle both synchronous frame processing and
  asynchronous Task messages, preventing message loss under load.
  """

  use GenServer
  require Logger
  import Bitwise
  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.H2DirectWriter
  alias ReactiveProxy.Proxy.H2StreamWriter
  alias ReactiveProxy.Proxy.HPAXWriterAgent
  alias ReactiveProxy.Proxy.HttpClientAdapter
  alias ReactiveProxy.Proxy.StreamingHttpAdapter
  alias ReactiveProxy.Proxy.HttpExchangeRecorder
  alias ReactiveProxy.Proxy.HttpProxyServer
  alias ReactiveProxy.Proxy.HttpUtils
  alias ReactiveProxy.Proxy.MintHttp2Pool
  alias ReactiveProxy.Proxy.MintPoolHttpClient
  alias ReactiveProxy.Proxy.Response
  alias ReactiveProxy.Proxy.RoutingRuleEngine
  alias ReactiveProxy.Proxy.StreamBudget
  alias ReactiveProxy.Settings
  alias ReactiveProxy.Settings.Defaults
  alias ReactiveProxy.Testing.TestExecutor

  # HTTP/2 Frame Types (RFC 7540)
  # Currently used frame types:
  @frame_type_data 0x00
  @frame_type_headers 0x01
  @frame_type_rst_stream 0x03
  @frame_type_settings 0x04
  @frame_type_ping 0x06
  @frame_type_goaway 0x07
  @frame_type_window_update 0x08

  # Additional frame types - defined for future use
  # @frame_type_priority 0x02
  # @frame_type_push_promise 0x05
  # @frame_type_continuation 0x09

  # Settings parameters
  @settings_header_table_size 0x01
  @settings_enable_push 0x02
  @settings_max_concurrent_streams 0x03
  @settings_initial_window_size 0x04
  @settings_max_frame_size 0x05
  @settings_max_header_list_size 0x06

  # Error codes (RFC 7540 Section 7)
  # Currently used error codes:
  @protocol_error 0x01
  @compression_error 0x09

  # Additional HTTP/2 error codes - defined for future use
  # @no_error 0x00
  # @internal_error 0x02
  # @flow_control_error 0x03
  # @settings_timeout 0x04
  # @stream_closed 0x05
  # @frame_size_error 0x06
  @refused_stream 0x07
  # @cancel 0x08
  # @connect_error 0x0A
  # @enhance_your_calm 0x0B
  # @inadequate_security 0x0C
  # @http_1_1_required 0x0D

  # Number of messages to buffer in active mode before receiving a passive notification.
  # Balances throughput (batching) with memory safety (bounded buffer).
  # When the counter reaches 0, we get tcp_passive/ssl_passive and re-enable.
  defp active_message_count, do: Defaults.http2_handler_active_message_count()

  # Maximum number of HTTP/2 frames to process before yielding to the GenServer mailbox.
  # This prevents head-of-line blocking: without yielding, a burst of inbound frames
  # (e.g. 50+ HEADERS frames from a multiplexed client) blocks the GenServer from
  # processing stream completion messages, WINDOW_UPDATE forwarding, and other critical
  # inter-process messages. Each HEADERS frame involves HPACK decoding + Task spawning,
  # so even a small batch can take several milliseconds.
  defp max_frames_per_yield, do: Defaults.http2_handler_max_frames_per_yield()

  # Maximum pending streams waiting for a concurrent stream slot.
  # When the queue is full, new streams are immediately refused.
  defp max_pending_streams, do: Defaults.http2_handler_max_pending_streams()

  # How long a pending stream waits for a slot before being refused (ms).
  # Must be long enough to survive outbound HTTP/1.1 pool checkout + new
  # connection establishment under peak load (avg ~1.7s for new TLS connections).
  defp pending_stream_timeout_ms, do: Defaults.http2_handler_pending_stream_timeout_ms()

  # Use shared flow control configuration
  alias ReactiveProxy.Proxy.FlowControl.Config, as: FlowControlConfig

  defmodule State do
    @moduledoc false
    defstruct [
      :socket,
      :socket_type,
      # :gen_tcp or :ssl
      :connection_id,
      :client_ip,
      :user_id,
      :auth_info,
      # Initial request from h2c upgrade (treated as stream 1)
      :initial_request,
      # Outbound flow control (for sending response DATA to client)
      # Connection-level window shared by all streams via :atomics
      :outbound_window,
      streams: %{},
      # Server initiated streams use even numbers
      next_stream_id: 2,
      settings: %{
        header_table_size: 4096,
        # Disabled for proxies
        enable_push: false,
        # Default 128, can be overridden by config :reactive_proxy, :inbound, http2_max_concurrent_streams
        max_concurrent_streams: 128,
        initial_window_size: 65_535,
        max_frame_size: 16_384,
        max_header_list_size: 8192
      },
      peer_settings: %{},
      buffer: <<>>,
      goaway_sent: false,
      # Highest stream ID we've received a HEADERS frame for. Used as the
      # last-stream-id field of GOAWAY during graceful shutdown so the client
      # knows in-flight streams will still be processed.
      last_received_stream_id: 0,
      # Set to true when client closes connection but writers are still active
      closing: false,
      # Timer ref for deferred shutdown (prevents duplicate timers)
      shutdown_timer: nil,
      # HPACK compression/decompression tables (RFC 7541)
      send_hpack_state: nil,
      recv_hpack_state: nil,
      # Track streaming responses (stream_id => %{status: ..., headers: ..., bytes_sent: ...})
      streaming_responses: %{},
      # Inbound flow control (for receiving request bodies)
      # Uses same threshold-based approach as outbound (mint_http2_pool.ex)
      inbound_flow_control: %{
        # Bytes received but not yet acknowledged via WINDOW_UPDATE (connection-level)
        pending_connection_ack: 0,
        # Total bytes buffered across all streams (for buffer alarm)
        connection_buffer_size: 0,
        # Emergency backpressure - stop ALL acknowledgments
        connection_alarmed: false
      },
      # Track active H2StreamWriter PIDs for forwarding WINDOW_UPDATEs
      # stream_id => writer_pid
      active_writers: %{},
      # Caller process to send stats to on termination
      caller_pid: nil,
      # Minimum upstream HTTP/2 max_concurrent_streams observed (for dynamic mirroring)
      upstream_max_streams: nil,
      # One-shot flag: skip repeated :auth_established after first tenant resolution
      auth_established_done: false,
      # Whether this handler owns inbound connection close (h2c case where we recorded it)
      owns_inbound_close: false,
      # Inbound connection stats
      request_count: 0,
      bytes_received: 0,
      bytes_sent: 0,
      # Pending streams waiting for a concurrent stream slot (decoded headers stored
      # to maintain HPACK state consistency — HPACK is decoded immediately at queue time)
      pending_streams: :queue.new(),
      pending_stream_count: 0,
      # Cached tuning parameters (read once at init, avoid Application.get_env on hot path)
      active_message_count: nil,
      max_frames_per_yield: nil,
      max_pending_streams: nil,
      pending_stream_timeout_ms: nil,
      max_drain_per_pass: nil
    ]
  end

  defmodule Stream do
    @moduledoc false
    defstruct [
      :id,
      # :idle, :open, :half_closed_local, :half_closed_remote, :closed
      :state,
      :method,
      :path,
      :authority,
      :scheme,
      headers: [],
      # Changed to IOList for O(1) appends instead of O(n²) binary concatenation
      request_body: [],
      # StreamingBodyCollector for efficient request body capture
      request_collector: nil,
      # StreamingBodyCollector for efficient response body capture
      response_collector: nil,
      # HttpExchangeRecorder prepared request for recording
      prepared_request: nil,
      # Timestamp when upstream request started
      request_start_time: nil,
      # Timestamp when request processing started (for request_complete metric)
      process_start_time: nil,
      response_headers: [],
      response_body: <<>>,
      window_size: 65_535,
      # Inbound flow control for this stream (request body)
      # Bytes received but not yet acknowledged via WINDOW_UPDATE
      pending_ack: 0,
      # Total bytes received on this stream (for metrics)
      total_received: 0,
      # Tenant ID at time of budget claim (nil if pre-auth h2c stream)
      budget_tenant_id: nil,
      # Request trailers (trailing HEADERS frame after DATA frames)
      request_trailers: []
    ]
  end

  # Conservative initial max_concurrent_streams for all HTTP/2 connections.
  # The proxy starts low and dynamically increases via SETTINGS update once the
  # upstream's actual capacity is discovered after the first request completes.
  # Configurable via :reactive_proxy, :inbound, :http2_initial_max_concurrent_streams
  @http2_initial_max_concurrent_streams_default 10

  defp initial_max_concurrent_streams do
    inbound_config = Application.get_env(:reactive_proxy, :inbound, [])

    Keyword.get(
      inbound_config,
      :http2_initial_max_concurrent_streams,
      @http2_initial_max_concurrent_streams_default
    )
  end

  # Compute a smarter initial max_concurrent_streams based on tenant's outbound config
  # and stream budget. HTTP/1 outbound tenants start at http1_pool_size (default 20).
  # HTTP/2 or auto outbound tenants start at max_concurrent_streams_fallback (default 100)
  # since we know the upstream supports HTTP/2 multiplexing.
  # If the stream budget is pressured, cap to the budget's per-connection fair share.
  defp compute_smart_initial_max_streams(%{tenant_id: tenant_id}) when is_binary(tenant_id) do
    settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)

    base =
      case Map.get(settings, :outbound_protocol_preference, :http1) do
        :http1 ->
          ReactiveProxy.Settings.get_pool_setting(tenant_id, :http1_pool_size)

        _other ->
          # For HTTP/2 outbound, use the configured fallback as starting point.
          # This avoids the conservative default of 10 which severely limits throughput.
          pool_config = Application.get_env(:reactive_proxy, :proxy_defaults, [])
          Keyword.get(pool_config, :http2_max_concurrent_streams_fallback, 100)
      end

    # Cap to the stream budget's per-connection fair share, then to the tenant's
    # configured inbound limit (hard per-connection ceiling).
    base
    |> min(stream_budget_per_connection(tenant_id))
    |> min(tenant_inbound_max_streams(tenant_id))
  end

  defp compute_smart_initial_max_streams(_auth_info), do: nil

  # Returns the tenant's configured inbound HTTP/2 max concurrent streams.
  # Falls back to the global default if the tenant hasn't set a custom value.
  # Explicit nil guard: in Erlang term ordering nil (atom) > any integer,
  # so min(base, nil) would silently skip the cap.
  # get_pool_setting already falls back to the global default, but guard here
  # in case the default itself is nil (e.g., misconfiguration).
  defp tenant_inbound_max_streams(tenant_id) do
    Settings.get_pool_setting(tenant_id, :inbound_http2_max_concurrent_streams) ||
      Defaults.inbound_http2_max_concurrent_streams()
  end

  # Returns the per-connection stream cap from the stream budget.
  # Always computes the fair share so that auth-time SETTINGS align with the
  # global budget even when no AIMD decrease has occurred yet.
  # Called both at init time (before self() is registered) and at auth time
  # (after registration), so we check whether self() is already in the registry
  # to avoid an off-by-one in the connection count.
  defp stream_budget_per_connection(tenant_id) do
    {_active, budget} = StreamBudget.get_budget(tenant_id)
    min_per_conn = StreamBudget.min_per_connection()

    # Single pass: count entries and check if self() is already registered.
    {count, self_found} =
      Enum.reduce(
        Registry.lookup(ReactiveProxy.Http2HandlerRegistry, tenant_id),
        {0, false},
        fn {pid, _}, {n, found} -> {n + 1, found or pid == self()} end
      )

    connections = max(1, count + if(self_found, do: 0, else: 1))
    max(min_per_conn, div(budget, connections))
  end

  @doc """
  Builds an HTTP/2 SETTINGS frame.

  When `max_concurrent_streams` is nil (default), uses the conservative initial
  value from config. When a value is provided, uses that directly (e.g., smart
  initial based on tenant's outbound protocol preference).

  Dynamic mirroring (via `handle_info({:upstream_max_streams, ...})`) further
  adjusts this once upstream capacity is discovered after the first request.

  Returns the binary frame data that can be sent directly to the client.
  Used by h2c upgrade to send SETTINGS immediately after 101 response.
  """
  def build_settings_frame(max_concurrent_streams \\ nil) do
    settings = %{
      max_concurrent_streams: max_concurrent_streams || initial_max_concurrent_streams(),
      initial_window_size: 65_535,
      max_frame_size: 16_384
    }

    settings_payload =
      [
        # Disable server push (we're a proxy)
        <<@settings_enable_push::16, 0::32>>,
        # Max concurrent streams
        <<@settings_max_concurrent_streams::16, settings.max_concurrent_streams::32>>,
        # Initial window size
        <<@settings_initial_window_size::16, settings.initial_window_size::32>>,
        # Max frame size
        <<@settings_max_frame_size::16, settings.max_frame_size::32>>
      ]
      |> IO.iodata_to_binary()

    build_frame(@frame_type_settings, 0x00, 0, settings_payload)
  end

  @doc """
  Dispatches an HTTP/2 connection between the byte-faithful path and the
  existing parse-and-reserialize handler based on `PathSelector`'s decision
  (feature 022 wiring, T044/T046).

  When `PathSelector` returns `{:byte_faithful, entry_point}`:

    * peeks the first inbound HEADERS frame to extract `:authority`,
    * opens an upstream socket (TLS+ALPN-h2 for `:h2_alpn`, plain TCP for
      `:h2_cleartext`/`:h2_upgrade`),
    * hands both sockets to `Streaming.H2Codec.handle_upgrade_takeover/4`
      with the consumed prefix bytes as replay input.

  When upstream connect fails AFTER inbound bytes were peeked, returns
  `{:fallback_with_replay, ...}` so the legacy handler can resume from the
  exact byte stream (no HPACK corruption).

  Returns the forwarder's stats summary map (or whatever `handle_connection/9`
  returns when path-selector picked parse-reserialize).
  """
  @spec dispatch_byte_faithful_or_handle(
          socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          tenant_id :: Ecto.UUID.t() | nil,
          opts :: keyword()
        ) :: map() | :ok | {:error, term()}
  def dispatch_byte_faithful_or_handle(socket, tenant_id, opts) do
    protocol = Keyword.get(opts, :protocol, :http2_prior_knowledge)
    path_decision = ReactiveProxy.Proxy.Streaming.PathSelector.select(protocol, tenant_id, [])

    case path_decision do
      {:byte_faithful, entry_point} ->
        case attempt_byte_faithful(socket, tenant_id, entry_point, opts) do
          {:ok, summary} ->
            summary

          {:fallback, reason} ->
            Logger.debug(fn ->
              "[ByteFaithfulH2Forward] falling back to parse-reserialize: #{inspect(reason)}"
            end)

            invoke_legacy_handler(socket, opts)

          {:fallback_with_replay, reason, prefix_bytes} ->
            Logger.debug(fn ->
              "[ByteFaithfulH2Forward] falling back to parse-reserialize (replaying #{byte_size(prefix_bytes)} consumed bytes): #{inspect(reason)}"
            end)

            invoke_legacy_handler(socket, Keyword.put(opts, :remaining_data, prefix_bytes))
        end

      :parse_reserialize ->
        invoke_legacy_handler(socket, opts)
    end
  end

  defp invoke_legacy_handler(socket, opts) do
    handle_connection(
      socket,
      Keyword.get(opts, :remaining_data, <<>>),
      Keyword.fetch!(opts, :connection_id),
      Keyword.get(opts, :client_ip),
      Keyword.get(opts, :user_id),
      Keyword.get(opts, :auth_info, %{}),
      Keyword.get(opts, :socket_type, :gen_tcp),
      Keyword.get(opts, :settings_sent, false),
      Keyword.get(opts, :initial_request)
    )
  end

  # ── byte-faithful H2 dispatch (T044) ────────────────────────────────────

  # Read inbound bytes until we see the first HEADERS frame, decode just
  # enough HPACK to extract :authority + :scheme, open the upstream socket,
  # then hand off to Streaming.H2Codec.handle_upgrade_takeover/4 with
  # all the buffered raw bytes as prefix.
  defp attempt_byte_faithful(inbound_sock, tenant_id, entry_point, opts) do
    transport = Keyword.get(opts, :socket_type, :gen_tcp)
    remaining = Keyword.get(opts, :remaining_data, <<>>)
    client_ip = Keyword.get(opts, :client_ip)

    Logger.debug(fn ->
      "[ByteFaithfulH2Forward] attempt: entry_point=#{inspect(entry_point)} " <>
        "tenant=#{inspect(tenant_id)} initial_remaining_bytes=#{byte_size(remaining)}"
    end)

    # Phase 1: consume inbound bytes until the first HEADERS frame so we can
    # peek at :authority. Once bytes are drained, we cannot hand back to the
    # legacy handler unless we replay them via :fallback_with_replay (which
    # passes prefix_bytes through Http2Handler.handle_connection's
    # remaining_data parameter, preserving HPACK decoder state).
    case read_until_first_headers(inbound_sock, transport, remaining) do
      {:ok, prefix_bytes, authority, scheme, path, host_header} ->
        Logger.debug(fn ->
          "[ByteFaithfulH2Forward] peeked HEADERS: scheme=#{inspect(scheme)} " <>
            "authority=#{inspect(authority)} host=#{inspect(host_header)} " <>
            "path=#{inspect(path)} prefix_size=#{byte_size(prefix_bytes)}"
        end)

        # Forward-proxy h2c clients (and absolute-URI HTTP/1.1→h2c upgrades)
        # send `:authority` = proxy's own listening address with the upstream
        # encoded as an absolute URI in `:path`. The byte-faithful path resolves
        # upstream from `:authority` and would connect to the proxy itself,
        # looping. Rewriting the request to relative form would also break
        # byte-faithfulness. Fall back to parse-reserialize, which already
        # handles this case (see http2_handler.ex extract_host_from_path_or_authority/2).
        #
        # Two flavours of this trap:
        #
        #   * Absolute-URI in :path (HTTP/1.1 forward proxy upgraded to h2c).
        #   * `:authority` itself points at the proxy's own listening port —
        #     this is what `Mint.HTTP2.connect(:http, proxy_host, proxy_port)`
        #     produces: Mint sets `:authority` from the connect target, and
        #     the real upstream is in the `host` request header. Without this
        #     check the proxy opens an outbound TCP socket to its own listener
        #     and unbounded recursion follows (each loopback connection lands
        #     on whatever tenant matches 127.0.0.1, which then forwards again
        #     to the same `:authority`).
        cond do
          absolute_uri_path?(path) ->
            Logger.debug(fn ->
              "[ByteFaithfulH2Forward] absolute-URI in :path — falling back to parse-reserialize " <>
                "(path=#{inspect(path)} authority=#{inspect(authority)})"
            end)

            {:fallback_with_replay, :absolute_uri_path, prefix_bytes}

          authority_points_to_self?(authority) ->
            # Mint h2c proxy clients always set `:authority` to their
            # connect target (the proxy). The real upstream is in the
            # `host` request header. Use it instead of falling back to
            # parse-reserialize — same signal the legacy handler uses.
            #
            # We forward `:authority` unchanged on the wire (still
            # byte-faithful); we just override which upstream we
            # CONNECT to. Most upstreams ignore `:authority` and
            # dispatch by Host header anyway.
            case usable_host_override(host_header) do
              nil ->
                Logger.debug(fn ->
                  "[ByteFaithfulH2Forward] :authority resolves to proxy itself and no usable " <>
                    "host header — falling back to parse-reserialize " <>
                    "(authority=#{inspect(authority)} host=#{inspect(host_header)})"
                end)

                {:fallback_with_replay, :authority_self_loop, prefix_bytes}

              override ->
                Logger.debug(fn ->
                  "[ByteFaithfulH2Forward] :authority resolves to proxy itself; using host " <>
                    "header for upstream resolution (host=#{inspect(host_header)})"
                end)

                # Pass override as the EXPLICIT override arg, not as the
                # `authority` slot — the latter is only used by the legacy
                # H2 codec branch. The holder codec needs to know this is a
                # connection-level override (not per-request).
                run_byte_faithful_or_close(
                  inbound_sock,
                  transport,
                  tenant_id,
                  entry_point,
                  authority,
                  scheme,
                  prefix_bytes,
                  client_ip,
                  override
                )
            end

          true ->
            run_byte_faithful_or_close(
              inbound_sock,
              transport,
              tenant_id,
              entry_point,
              authority,
              scheme,
              prefix_bytes,
              client_ip
            )
        end

      {:error, reason} ->
        # Failure BEFORE consuming bytes: safe to fall back to legacy.
        {:fallback, reason}
    end
  end

  defp absolute_uri_path?(path) when is_binary(path) do
    String.starts_with?(path, "http://") or String.starts_with?(path, "https://")
  end

  defp absolute_uri_path?(_), do: false

  # Returns true when the H2 `:authority` pseudo-header's port matches the
  # proxy's own listening port. Mint clients that connect to the proxy via
  # `Mint.HTTP2.connect(:http, host, proxy_port)` set `:authority` to the
  # connect target, so without this check the byte-faithful path would open
  # an upstream socket back to the proxy's own listener and recurse. The real
  # upstream is in the `host` header, which the parse-reserialize handler
  # prefers via `extract_host_from_path_or_authority/2`.
  #
  # Detection is intentionally port-only: there is no legitimate scenario in
  # which a request reaching this proxy would have a real upstream listening
  # on the same port the proxy itself uses (regardless of hostname). If you
  # ever do run the proxy and a real upstream on the same port via different
  # interfaces, treat that as a misconfiguration.
  defp authority_points_to_self?(authority) when is_binary(authority) do
    proxy_port = actual_proxy_port()

    case String.split(authority, ":", parts: 2) do
      [_host, port_str] ->
        case Integer.parse(port_str) do
          {^proxy_port, ""} -> true
          _ -> false
        end

      [_host_only] ->
        # No port in :authority means the URL scheme's default port (80 for
        # http, 443 for https). The proxy's plaintext h2c listener runs on
        # `proxy_port` (default 8888) which is never a default port, so a
        # bare-host :authority cannot collide with it.
        false
    end
  end

  defp authority_points_to_self?(_), do: false

  # The proxy's actual listening port. Mirrors the lookup used at
  # listener startup (http_proxy_server.ex `get_security_config/2`):
  # `:proxy` (runtime env-var overrides) → `:proxy_defaults` (config.exs).
  # The legacy lookup `Application.get_env(:reactive_proxy, :proxy_port, 8888)`
  # read a key that's never set, so it always defaulted to 8888 and
  # self-loop detection silently broke on any non-default port.
  defp actual_proxy_port do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_config, :port, Keyword.get(proxy_defaults, :port, 8888))
  end

  defp run_byte_faithful_or_close(
         inbound_sock,
         transport,
         tenant_id,
         entry_point,
         authority,
         scheme,
         prefix_bytes,
         client_ip,
         upstream_authority_override \\ nil
       ) do
    # FR-017b: when streaming_h2_via_holder is enabled, hand off to
    # the holder-aware H2 codec which manages its own pooled upstream
    # connections via H2ConnectionHolder.acquire/5. The codec extracts
    # the upstream target from each request's :authority pseudo-header
    # — no need for the dispatcher to pre-resolve+connect upstream.
    #
    # `upstream_authority_override` is set ONLY when the caller detected
    # a self-loop on `:authority` and substituted a host-header value
    # (Mint h2c forward-proxy pattern). For the normal case (real
    # per-request :authority), it stays nil and the holder codec uses
    # each request's own :authority — important for H2 connections that
    # serve multiple hosts on one TCP connection.
    cond do
      not h2_via_holder?(tenant_id) ->
        run_legacy_h2_codec(
          inbound_sock,
          transport,
          tenant_id,
          entry_point,
          authority,
          scheme,
          prefix_bytes,
          client_ip
        )

      # Feature 024 T009–T011 ported TestExecutor + RoutingRuleEngine +
      # InspectionBuffer dispatch into `H2HolderCodec`, so the holder path
      # now handles interception tenants directly. The
      # `tenant_has_interception?` fallback that previously routed those
      # tenants to legacy is no longer needed.
      true ->
        run_holder_codec(
          inbound_sock,
          tenant_id,
          entry_point,
          scheme,
          prefix_bytes,
          client_ip,
          upstream_authority_override
        )
    end
  end

  defp run_holder_codec(
         inbound_sock,
         tenant_id,
         entry_point,
         scheme,
         prefix_bytes,
         client_ip,
         upstream_authority_override \\ nil
       ) do
    # T011: thread the PathSelector streaming decision so H2HolderCodec can
    # allocate per-stream InspectionBuffers for tenants with body-matcher
    # mocks/tests and run Phase B body-matcher dispatch.
    streaming_decision =
      case ReactiveProxy.Proxy.Streaming.PathSelector.select_streaming(
             legacy_protocol_for_entry_point(entry_point),
             tenant_id,
             []
           ) do
        {:streaming, decision} -> decision
        :legacy -> nil
      end

    base_opts = [
      tenant_id: tenant_id,
      client_ip: client_ip,
      upstream_scheme: scheme,
      entry_point: entry_point,
      inbound_connection_id: Uniq.UUID.uuid7(),
      prefix_bytes: prefix_bytes,
      streaming_decision: streaming_decision
    ]

    opts =
      if upstream_authority_override do
        Keyword.put(base_opts, :upstream_authority_override, upstream_authority_override)
      else
        base_opts
      end

    case ReactiveProxy.Proxy.Streaming.H2HolderCodec.handle_connection(inbound_sock, opts) do
      {:ok, summary} when is_map(summary) -> {:ok, summary}
      other -> {:ok, %{summary: other}}
    end
  end

  # Feature flag: tenant-level setting takes precedence over Application config.
  defp h2_via_holder?(tenant_id) do
    case tenant_setting(tenant_id, :streaming_h2_via_holder) do
      nil -> Application.get_env(:reactive_proxy, :streaming_h2_via_holder, false)
      value when is_boolean(value) -> value
      _ -> false
    end
  end

  defp tenant_setting(nil, _key), do: nil

  defp tenant_setting(tenant_id, key) when is_binary(tenant_id) do
    if function_exported?(ReactiveProxy.SettingsCache, :get_settings, 1) do
      try do
        ReactiveProxy.SettingsCache.get_settings(tenant_id) |> Map.get(key)
      rescue
        _ -> nil
      end
    else
      nil
    end
  end

  defp run_legacy_h2_codec(
         inbound_sock,
         transport,
         tenant_id,
         entry_point,
         authority,
         scheme,
         prefix_bytes,
         client_ip
       ) do
    with {:ok, host, port} <- resolve_authority(authority, scheme, entry_point),
         _ =
           Logger.debug(fn -> "[ByteFaithfulH2Forward] resolved to #{inspect(host)}:#{port}" end),
         {:ok, upstream_sock} <- open_upstream(host, port, entry_point, tenant_id) do
      Logger.debug(fn ->
        "[ByteFaithfulH2Forward] upstream connected (entry_point=#{inspect(entry_point)})"
      end)

      :ok = send_h2_preface_and_settings(upstream_sock)

      # T044: surface the PathSelector streaming decision so H2Codec can
      # allocate per-stream `InspectionBuffer`s for tenants with
      # body-matcher rules/mocks. `:legacy` shouldn't reach here (the
      # caller already routed legacy decisions away from the byte-faithful
      # path) but we tolerate it by leaving `streaming_decision: nil`.
      streaming_decision =
        case ReactiveProxy.Proxy.Streaming.PathSelector.select_streaming(
               legacy_protocol_for_entry_point(entry_point),
               tenant_id,
               []
             ) do
          {:streaming, decision} -> decision
          :legacy -> nil
        end

      forwarder_opts = [
        tenant_id: tenant_id,
        entry_point: entry_point,
        inbound_connection_id: Uniq.UUID.uuid7(),
        recording_context: %{},
        client_ip: client_ip,
        forwarding_mode: :streaming,
        streaming_decision: streaming_decision
      ]

      # Run the forwarder in this process (the accept_worker / connection
      # handler context). The accept_worker already owns the inbound socket,
      # and we own the upstream socket from `:gen_tcp.connect/4`. No
      # `controlling_process/2` dance needed.
      case ReactiveProxy.Proxy.Streaming.H2Codec.handle_upgrade_takeover(
             inbound_sock,
             upstream_sock,
             prefix_bytes,
             forwarder_opts
           ) do
        {:ok, summary} when is_map(summary) -> {:ok, summary}
        other -> {:ok, %{summary: other}}
      end
    else
      {:error, reason} ->
        Logger.debug(fn ->
          "[ByteFaithfulH2Forward] post-peek failure (#{inspect(reason)}) — " <>
            "falling back with #{byte_size(prefix_bytes)} bytes of consumed prefix replayed"
        end)

        # Hand back via fallback-with-replay so the dispatcher can pass
        # `prefix_bytes` to Http2Handler.handle_connection's `remaining_data`
        # parameter; the legacy GenServer treats it as bytes already read
        # from the socket and resumes parsing without HPACK corruption.
        _unused = transport
        {:fallback_with_replay, reason, prefix_bytes}
    end
  end

  defp read_until_first_headers(sock, transport, already_buffered) do
    do_read_until_first_headers(
      sock,
      transport,
      already_buffered,
      already_buffered,
      ReactiveProxy.Proxy.Streaming.H2FrameRouter.new(),
      ReactiveProxy.Proxy.Streaming.H2HpackCodecPair.new(4096, 4096)
    )
  end

  # `cumulative` — every byte read from inbound, replayed verbatim to the
  # forwarder via `handle_upgrade_takeover`'s prefix argument.
  # `new_bytes` — only the bytes not yet fed to the parser; passed to
  # `H2FrameRouter.feed/2` (which keeps its own internal accumulator).
  defp do_read_until_first_headers(sock, transport, cumulative, new_bytes, router, codec) do
    case ReactiveProxy.Proxy.Streaming.H2FrameRouter.feed(router, new_bytes) do
      {:ok, frames, router_after} ->
        case find_authority(frames, codec) do
          {:ok, authority, scheme, path, host_header, _codec_after} ->
            {:ok, cumulative, authority, scheme, path, host_header}

          :not_found ->
            case do_recv(sock, transport, 5_000) do
              {:ok, more} ->
                do_read_until_first_headers(
                  sock,
                  transport,
                  cumulative <> more,
                  more,
                  router_after,
                  codec
                )

              {:error, reason} ->
                {:error, {:recv_for_headers, reason}}
            end

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} ->
        {:error, {:frame_parse, reason}}
    end
  end

  defp find_authority(frames, codec) do
    Enum.reduce_while(frames, {:not_found, codec}, fn
      {:headers, _stream_id, _end_stream, _end_headers, hbf}, {_, codec} ->
        case ReactiveProxy.Proxy.Streaming.H2HpackCodecPair.decode(codec, hbf) do
          {:ok, headers, codec_after} ->
            authority = pseudo(headers, ":authority")
            scheme = pseudo(headers, ":scheme") || "http"
            path = pseudo(headers, ":path") || "/"
            # Mint h2c proxy clients set `:authority` to their connect
            # target (the proxy itself) and put the real upstream in
            # the `host` request header. We extract host here so the
            # caller can use it as upstream when `:authority` is self.
            host_header = regular_header(headers, "host")

            if authority do
              {:halt, {:ok, authority, scheme, path, host_header, codec_after}}
            else
              {:halt, {:error, :missing_authority}}
            end

          {:error, reason} ->
            {:halt, {:error, {:hpack_decode, reason}}}
        end

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {:ok, _, _, _, _, _} = ok -> ok
      {:error, _} = err -> err
      _ -> :not_found
    end
  end

  defp regular_header(headers, name) do
    Enum.find_value(headers, fn {k, v} ->
      if String.downcase(k) == name, do: v
    end)
  end

  # A host header is usable as an upstream override when it's:
  #   * present and non-empty
  #   * NOT pointing at the proxy itself (otherwise we'd just trade
  #     authority self-loop for host-header self-loop)
  defp usable_host_override(nil), do: nil
  defp usable_host_override(""), do: nil

  defp usable_host_override(host) when is_binary(host) do
    if authority_points_to_self?(host), do: nil, else: host
  end

  defp usable_host_override(_), do: nil

  defp pseudo(headers, key) do
    case List.keyfind(headers, key, 0) do
      {_, v} -> v
      _ -> nil
    end
  end

  # Map H2Codec's entry_point atom to the PathSelector legacy-protocol
  # vocabulary so we can call `PathSelector.select_streaming/3` without
  # restructuring the upstream call chain. T044.
  defp legacy_protocol_for_entry_point(:alpn_h2), do: :tls_alpn_h2
  defp legacy_protocol_for_entry_point(:h2_alpn), do: :tls_alpn_h2
  defp legacy_protocol_for_entry_point(:h2c_prior_knowledge), do: :http2_prior_knowledge
  defp legacy_protocol_for_entry_point(:h2c_upgrade), do: :http1_h2c_upgrade
  defp legacy_protocol_for_entry_point(_), do: :http2_prior_knowledge

  defp resolve_authority(authority, scheme, entry_point) do
    default_port =
      cond do
        scheme == "https" -> 443
        entry_point == :h2_alpn -> 443
        true -> 80
      end

    case String.split(authority, ":", parts: 2) do
      [host] ->
        {:ok, String.to_charlist(host), default_port}

      [host, port_str] ->
        case Integer.parse(port_str) do
          {port, ""} -> {:ok, String.to_charlist(host), port}
          _ -> {:error, {:bad_authority_port, authority}}
        end
    end
  end

  defp open_upstream(host, port, :h2_alpn, tenant_id) do
    # ALPN-h2 inbound: the client expects HTTPS to upstream too. Negotiate
    # h2 on the upstream side; if the upstream accepts only http/1.1 we
    # signal fallback so the dispatcher returns to parse-reserialize
    # (FR-H-016a).
    base_opts = [
      :binary,
      active: false,
      alpn_advertised_protocols: ["h2"],
      versions: [:"tlsv1.2", :"tlsv1.3"]
    ]

    ssl_opts = base_opts ++ tenant_tls_opts(tenant_id, to_string(host))

    case :ssl.connect(host, port, ssl_opts, 5_000) do
      {:ok, sock} ->
        case :ssl.negotiated_protocol(sock) do
          {:ok, "h2"} ->
            {:ok, sock}

          other ->
            :ssl.close(sock)
            {:error, {:upstream_alpn_mismatch, other}}
        end

      {:error, reason} ->
        {:error, {:upstream_tls_connect, host, port, reason}}
    end
  end

  defp open_upstream(host, port, _other_entry_point, _tenant_id) do
    case :gen_tcp.connect(host, port, [:binary, active: false], 5_000) do
      {:ok, sock} -> {:ok, sock}
      {:error, reason} -> {:error, {:upstream_connect, host, port, reason}}
    end
  end

  # Look up tenant-configured outbound TLS options (verify mode, CA
  # bundle, hostname check, skip list). Falls back to `verify_none` only
  # when there's no tenant context (e.g. direct callers in tests) or the
  # verifier itself errors — never silently when settings are present.
  defp tenant_tls_opts(nil, _host), do: [verify: :verify_none]

  defp tenant_tls_opts(tenant_id, host) when is_binary(tenant_id) and is_binary(host) do
    case ReactiveProxy.SSL.CertificateVerifier.get_ssl_options(tenant_id, host) do
      {:ok, opts} ->
        opts

      {:error, reason} ->
        Logger.warning(
          "[Http2Handler] tenant TLS options unavailable for #{tenant_id}/#{host}: " <>
            "#{inspect(reason)} — falling back to verify_none"
        )

        [verify: :verify_none]
    end
  end

  defp send_h2_preface_and_settings(sock) when is_port(sock) do
    preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    empty_settings = <<0::24, 0x4::8, 0::8, 0::1, 0::31>>
    :gen_tcp.send(sock, preface <> empty_settings)
  end

  defp send_h2_preface_and_settings(sock) when is_tuple(sock) and elem(sock, 0) == :sslsocket do
    preface = "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
    empty_settings = <<0::24, 0x4::8, 0::8, 0::1, 0::31>>
    :ssl.send(sock, preface <> empty_settings)
  end

  defp do_recv(sock, :gen_tcp, timeout), do: :gen_tcp.recv(sock, 0, timeout)
  defp do_recv(sock, :ssl, timeout), do: :ssl.recv(sock, 0, timeout)

  @doc """
  Handles an HTTP/2 connection after the preface has been validated.

  Starts a GenServer process to handle the connection asynchronously.

  remaining_data: Any data after the preface that was already read
  socket_type: :gen_tcp (default) or :ssl
  initial_request: Optional request data from h2c upgrade (treated as stream 1)
  """
  def handle_connection(
        socket,
        remaining_data,
        connection_id,
        client_ip,
        user_id,
        auth_info,
        socket_type \\ :gen_tcp,
        settings_sent \\ false,
        initial_request \\ nil
      ) do
    Logger.debug(
      "[HTTP/2] Starting HTTP/2 handler for connection #{connection_id} (socket_type: #{socket_type}, settings_sent: #{settings_sent})"
    )

    # Compute smart initial max_concurrent_streams when tenant is known at connection time
    # (SSL ALPN or h2c upgrade). For h2c prior-knowledge (auth_info == %{}), this returns nil.
    smart_max_streams = compute_smart_initial_max_streams(auth_info)

    # OPTIMIZATION: Send SETTINGS immediately from calling process before starting GenServer
    # This reduces latency for clients waiting for SETTINGS (e.g., Mint's HTTP.connect)
    # The calling process owns the socket at this point, so we can write directly.
    settings_sent =
      if settings_sent do
        true
      else
        settings_frame = build_settings_frame(smart_max_streams)

        result =
          case socket_type do
            :ssl -> :ssl.send(socket, settings_frame)
            :gen_tcp -> :gen_tcp.send(socket, settings_frame)
          end

        case result do
          :ok ->
            Logger.debug("[HTTP/2] Sent SETTINGS frame early for connection #{connection_id}")
            true

          {:error, reason} ->
            Logger.warning(
              "[HTTP/2] Failed to send early SETTINGS for #{connection_id}: #{inspect(reason)}"
            )

            false
        end
      end

    # Initialize HPACK compression/decompression tables (4096 bytes as per RFC 7540)
    initial_table_size = 4096

    initial_state = %{
      socket: socket,
      socket_type: socket_type,
      connection_id: connection_id,
      client_ip: client_ip,
      user_id: user_id,
      auth_info: auth_info,
      smart_max_streams: smart_max_streams,
      buffer: remaining_data,
      send_hpack_state: HPAX.new(initial_table_size),
      recv_hpack_state: HPAX.new(initial_table_size),
      settings_sent: settings_sent,
      initial_request: initial_request,
      caller_pid: self()
    }

    # Start GenServer for this connection
    {:ok, pid} = GenServer.start_link(__MODULE__, initial_state)

    # Register the GenServer pid as the protocol-aware shutdown target so
    # HttpProxyServer.terminate/2 can reach it directly during graceful shutdown.
    # Note: ConnectionTracker still tracks the *calling* process (which monitors
    # this GenServer) so cleanup_by_pid still works after either side dies.
    ConnectionTracker.set_shutdown_target(connection_id, {:http2, pid})

    # Transfer socket control to the GenServer process
    case socket_type do
      :ssl ->
        :ssl.controlling_process(socket, pid)

      :gen_tcp ->
        :gen_tcp.controlling_process(socket, pid)
    end

    # Now that the GenServer owns the socket, tell it to start processing
    GenServer.cast(pid, :start_processing)

    # Keep the calling process alive while the GenServer handles the connection
    ref = Process.monitor(pid)

    # Collect stats sent by terminate/2 before the DOWN message
    stats = receive_h2_stats_and_down(ref, pid, connection_id)
    stats
  end

  defp receive_h2_stats_and_down(ref, pid, connection_id) do
    receive do
      {:h2_connection_stats, stats} ->
        # Got stats, now wait for DOWN
        receive do
          {:DOWN, ^ref, :process, ^pid, reason} ->
            log_h2_close(connection_id, reason)
        end

        stats

      {:DOWN, ^ref, :process, ^pid, reason} ->
        log_h2_close(connection_id, reason)
        # Stats message may have arrived just before DOWN
        receive do
          {:h2_connection_stats, stats} -> stats
        after
          0 -> %{request_count: 0, bytes_received: 0, bytes_sent: 0}
        end
    end
  end

  defp log_h2_close(connection_id, :normal),
    do: Logger.debug("[HTTP/2] Connection #{connection_id} closed normally")

  defp log_h2_close(connection_id, reason),
    do:
      Logger.error("[HTTP/2] Connection #{connection_id} closed with reason: #{inspect(reason)}")

  ## GenServer Callbacks

  @impl GenServer
  def init(initial_state) do
    # Use smart initial if computed by handle_connection, otherwise fall back to config default.
    # Smart initial is set for SSL ALPN and h2c upgrade (tenant known at connection time).
    max_concurrent_streams =
      initial_state[:smart_max_streams] || initial_max_concurrent_streams()

    # Convert initial state map to State struct with configured max_concurrent_streams
    # (smart_max_streams is not a State field, struct/2 ignores unknown keys)
    state = struct(State, initial_state)

    # Update settings with configured max_concurrent_streams
    state = %{
      state
      | settings: %{state.settings | max_concurrent_streams: max_concurrent_streams}
    }

    # Cache tuning parameters once at init (avoids Application.get_env on hot path)
    state = %{
      state
      | active_message_count: active_message_count(),
        max_frames_per_yield: max_frames_per_yield(),
        max_pending_streams: max_pending_streams(),
        pending_stream_timeout_ms: pending_stream_timeout_ms(),
        max_drain_per_pass: max_drain_per_pass()
    }

    # Initialize outbound flow control atomics for connection-level window
    # RFC 7540 Section 6.9.2: initial connection window is 65,535 bytes
    outbound_window = :atomics.new(1, signed: true)
    :atomics.put(outbound_window, 1, 65_535)
    state = %{state | outbound_window: outbound_window, pending_streams: :queue.new()}

    # Register with Http2HandlerRegistry if tenant_id is known at connection time
    # (SSL ALPN case where auth_info has tenant_id before any streams open)
    tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

    if tenant_id do
      Registry.register(ReactiveProxy.Http2HandlerRegistry, tenant_id, :http2_handler)
    end

    # DON'T set socket to active mode yet - we don't own the socket until
    # controlling_process is called. We'll do it in handle_cast(:start_processing)

    # Send SETTINGS frame unless already sent by caller (usually already sent from handle_connection)
    unless initial_state.settings_sent do
      send_settings(state)
    end

    # Don't process buffer yet - wait for :start_processing cast
    {:ok, state}
  end

  @doc """
  Initiates graceful shutdown of an HTTP/2 connection.

  Sends a GOAWAY frame with the current highest received stream id and
  `NO_ERROR`, then defers the actual stop until any in-flight stream writers
  have drained (with the existing 5s deadline). New streams arriving after the
  GOAWAY are refused.
  """
  @spec graceful_shutdown(pid()) :: :ok
  def graceful_shutdown(pid) when is_pid(pid) do
    GenServer.cast(pid, :graceful_shutdown)
  end

  @impl GenServer
  def handle_cast(:graceful_shutdown, %{goaway_sent: true} = state) do
    # Already shutting down — nothing to do.
    {:noreply, state}
  end

  def handle_cast(:graceful_shutdown, state) do
    Logger.info(
      "[proxy-shutdown][HTTP/2 #{state.connection_id}] graceful_shutdown cast received: " <>
        "active_streams=#{map_size(state.streams)} " <>
        "active_writers=#{map_size(state.active_writers)} " <>
        "last_stream_id=#{state.last_received_stream_id}"
    )

    # NO_ERROR (0x00) tells the client this is a clean shutdown. last_stream_id
    # is the highest stream we've accepted so the client knows in-flight streams
    # will still be processed and earlier streams need not be retried.
    send_goaway(state, 0x00, "graceful_shutdown", state.last_received_stream_id)
    new_state = begin_graceful_shutdown(%{state | goaway_sent: true})
    {:noreply, new_state}
  end

  def handle_cast(:start_processing, state) do
    # Set socket to active mode with bounded buffer to prevent unbounded memory growth.
    # When the counter reaches 0, we get tcp_passive/ssl_passive and re-enable.
    # This ensures WINDOW_UPDATE frames are sent promptly.
    case state.socket_type do
      :ssl ->
        :ssl.setopts(state.socket, active: state.active_message_count)

      :gen_tcp ->
        :inet.setopts(state.socket, active: state.active_message_count)
    end

    # Initialize HPAXWriterAgent for direct HEADERS writes
    # This allows per-stream tasks to write HEADERS directly, bypassing GenServer queue
    state = start_hpax_writer_agent(state)

    # Process any data that was already in the buffer (from remaining_data)
    state =
      if byte_size(state.buffer) > 0 do
        Logger.debug("[HTTP/2] Processing #{byte_size(state.buffer)} bytes from initial buffer")
        process_buffered_frames(state)
      else
        state
      end

    # If we have an initial request from h2c upgrade, process it as stream 1
    state =
      if state.initial_request do
        process_h2c_initial_request(state)
      else
        state
      end

    # Socket data will continue to arrive via handle_info
    {:noreply, state}
  end

  # Register connection in HPAXWriterAgent for direct HEADERS writes
  defp start_hpax_writer_agent(state) do
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)

    case HPAXWriterAgent.start_link(
           state.connection_id,
           state.send_hpack_state,
           state.socket,
           state.socket_type,
           max_frame_size
         ) do
      {:ok, _pid} ->
        Logger.debug("[HTTP/2] Registered HPAXWriterAgent for connection #{state.connection_id}")
        state

      {:error, reason} ->
        Logger.warning(
          "[HTTP/2] Failed to start HPAXWriterAgent for #{state.connection_id}: #{inspect(reason)}"
        )

        state
    end
  end

  @impl GenServer
  def handle_info({:ssl, socket, data}, %{socket: socket, socket_type: :ssl} = state) do
    # Got data from SSL socket - append to buffer
    Logger.debug(
      "[HTTP/2 Inbound] SSL data received: #{byte_size(data)} bytes, buffer was #{byte_size(state.buffer)} bytes"
    )

    new_state = %{state | buffer: state.buffer <> data}

    # Update last activity for this connection
    ConnectionTracker.touch(state.connection_id)

    # Process frames in buffer (yields to mailbox after max_frames_per_yield())
    updated_state = process_buffered_frames(new_state)

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:tcp, socket, data}, %{socket: socket, socket_type: :gen_tcp} = state) do
    # Got data from TCP socket - append to buffer
    new_state = %{state | buffer: state.buffer <> data}

    # Update last activity for this connection
    ConnectionTracker.touch(state.connection_id)

    # Process frames in buffer (yields to mailbox after max_frames_per_yield())
    updated_state = process_buffered_frames(new_state)

    {:noreply, updated_state}
  end

  # Continue processing buffered frames after yielding to the mailbox.
  # This allows WINDOW_UPDATE forwarding, stream completions, and other messages
  # to be processed between frame batches, preventing head-of-line blocking.
  @impl GenServer
  def handle_info(:continue_frame_processing, state) do
    updated_state = process_buffered_frames(state)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:ssl_closed, socket}, %{socket: socket} = state) do
    Logger.debug("[HTTP/2] SSL connection closed by client")
    maybe_defer_shutdown(state, :normal)
  end

  @impl GenServer
  def handle_info({:tcp_closed, socket}, %{socket: socket} = state) do
    Logger.debug("[HTTP/2] TCP connection closed by client")
    maybe_defer_shutdown(state, :normal)
  end

  @impl GenServer
  def handle_info({:ssl_error, socket, reason}, %{socket: socket} = state) do
    Logger.error("[HTTP/2] SSL error: #{inspect(reason)}")
    {:stop, reason, state}
  end

  @impl GenServer
  def handle_info({:tcp_error, socket, reason}, %{socket: socket} = state) do
    Logger.error("[HTTP/2] TCP error: #{inspect(reason)}")
    {:stop, reason, state}
  end

  @impl GenServer
  def handle_info({:ssl_passive, socket}, %{socket: socket, socket_type: :ssl} = state) do
    # Active counter reached 0, re-enable for next batch
    :ssl.setopts(socket, active: state.active_message_count)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:tcp_passive, socket}, %{socket: socket, socket_type: :gen_tcp} = state) do
    # Active counter reached 0, re-enable for next batch
    :inet.setopts(socket, active: state.active_message_count)
    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:stream_response, stream_id, result}, state) do
    # Handle async stream response (legacy non-streaming path)
    updated_state = handle_stream_response(state, stream_id, result)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_status, stream_id, status, send_time}, state) do
    # Calculate and emit queue delay telemetry
    receive_time = System.monotonic_time(:microsecond)
    queue_delay = receive_time - send_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :status, protocol: :http2}
    )

    handle_stream_status_impl(stream_id, status, state)
  end

  # Legacy handler without timestamp
  @impl GenServer
  def handle_info({:stream_status, stream_id, status}, state) do
    handle_stream_status_impl(stream_id, status, state)
  end

  @impl GenServer
  def handle_info(
        {:stream_recording_info, stream_id, prepared_request, request_start_time,
         process_start_time},
        state
      ) do
    # Store recording info for later use in handle_stream_complete
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      stream_data
      |> Map.put(:prepared_request, prepared_request)
      |> Map.put(:request_start_time, request_start_time)
      |> Map.put(:process_start_time, process_start_time)

    updated_state = %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }

    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_headers, stream_id, headers, send_time}, state) do
    # Calculate and emit queue delay telemetry
    receive_time = System.monotonic_time(:microsecond)
    queue_delay = receive_time - send_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :headers, protocol: :http2}
    )

    # Handle streaming headers - send HEADERS frame to client immediately
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{length(headers)} headers")
    updated_state = handle_stream_headers(state, stream_id, headers)
    {:noreply, updated_state}
  end

  # Legacy handler without timestamp
  @impl GenServer
  def handle_info({:stream_headers, stream_id, headers}, state) do
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{length(headers)} headers")
    updated_state = handle_stream_headers(state, stream_id, headers)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_data, stream_id, chunk, send_time}, state) do
    # Calculate and emit queue delay telemetry
    receive_time = System.monotonic_time(:microsecond)
    queue_delay = receive_time - send_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_stream_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :data, protocol: :http2}
    )

    # Handle streaming data - send DATA frame to client immediately
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{byte_size(chunk)} bytes")
    updated_state = handle_stream_data(state, stream_id, chunk)
    {:noreply, updated_state}
  end

  # Legacy handler without timestamp
  @impl GenServer
  def handle_info({:stream_data, stream_id, chunk}, state) do
    Logger.debug("[HTTP/2] Stream #{stream_id} received #{byte_size(chunk)} bytes")
    updated_state = handle_stream_data(state, stream_id, chunk)
    {:noreply, updated_state}
  end

  # Handle body chunk for recording only (direct write already sent to socket)
  @impl GenServer
  def handle_info({:stream_body_chunk, stream_id, chunk}, state) do
    # Lightweight handler - only updates body capture, no socket write needed
    updated_state = handle_body_chunk_for_recording(state, stream_id, chunk)
    {:noreply, updated_state}
  end

  @impl GenServer
  def handle_info({:stream_complete, stream_id, result, task_complete_time}, state) do
    # Calculate message queue delay
    handler_receive_time = System.monotonic_time(:microsecond)
    queue_delay = handler_receive_time - task_complete_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_message_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :stream_complete, protocol: :http2}
    )

    # Handle stream completion - send final DATA frame with END_STREAM
    Logger.debug("[HTTP/2] Stream #{stream_id} complete: #{inspect(result)}")
    updated_state = handle_stream_complete(state, stream_id, result)
    {:noreply, updated_state}
  end

  # Legacy handler without timestamp (for backwards compatibility)
  @impl GenServer
  def handle_info({:stream_complete, stream_id, result}, state) do
    Logger.debug("[HTTP/2] Stream #{stream_id} complete: #{inspect(result)}")
    updated_state = handle_stream_complete(state, stream_id, result)
    {:noreply, updated_state}
  end

  # Handler for direct-write completion (HEADERS/DATA/END_STREAM already sent by task)
  # Only recording and cleanup needed - no socket writes required
  @impl GenServer
  def handle_info(
        {:stream_complete_direct, stream_id, result, task_complete_time, task_metadata},
        state
      ) do
    # Calculate message queue delay
    handler_receive_time = System.monotonic_time(:microsecond)
    queue_delay = handler_receive_time - task_complete_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_message_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :stream_complete_direct, protocol: :http2}
    )

    Logger.debug(
      "[HTTP/2] Stream #{stream_id} complete (direct write): #{inspect(result)}, " <>
        "bytes_sent: #{task_metadata.bytes_sent}"
    )

    updated_state =
      handle_stream_complete_direct(
        state,
        stream_id,
        result,
        Map.put(task_metadata, :response_sent_at, task_complete_time)
      )

    # Batch-drain any other pending completions before returning to GenServer loop
    updated_state = drain_pending_completions(updated_state)

    # Fill freed slots from the pending stream queue
    updated_state = maybe_dequeue_pending_streams(updated_state)

    # Check shutdown after all drained completions are processed
    if updated_state.closing && map_size(updated_state.active_writers) == 0 do
      Logger.debug("[HTTP/2] All writers complete during deferred shutdown, stopping")
      if updated_state.shutdown_timer, do: Process.cancel_timer(updated_state.shutdown_timer)
      {:stop, :normal, %{updated_state | shutdown_timer: nil}}
    else
      {:noreply, updated_state}
    end
  end

  # Handler for H2StreamWriter completion (new ETS-free path)
  # Result format matches :stream_complete_direct for compatibility
  @impl GenServer
  def handle_info(
        {:stream_writer_complete, stream_id, result, task_complete_time, writer_result},
        state
      ) do
    # Calculate message queue delay
    handler_receive_time = System.monotonic_time(:microsecond)
    queue_delay = handler_receive_time - task_complete_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_message_queue_delay],
      %{delay: queue_delay},
      %{stream_id: stream_id, message_type: :stream_writer_complete, protocol: :http2}
    )

    Logger.debug(
      "[HTTP/2] Stream #{stream_id} complete (stream writer): #{inspect(elem(result, 0))}, " <>
        "bytes_sent: #{writer_result.bytes_sent}"
    )

    # Reuse the same completion handler - result format is compatible
    updated_state =
      handle_stream_complete_direct(
        state,
        stream_id,
        result,
        Map.put(writer_result, :response_sent_at, task_complete_time)
      )

    # Batch-drain any other pending completions before returning to GenServer loop
    updated_state = drain_pending_completions(updated_state)

    # Fill freed slots from the pending stream queue
    updated_state = maybe_dequeue_pending_streams(updated_state)

    # Check shutdown AFTER all drained completions are processed
    if updated_state.closing && map_size(updated_state.active_writers) == 0 do
      Logger.debug("[HTTP/2] All writers complete during deferred shutdown, stopping")
      if updated_state.shutdown_timer, do: Process.cancel_timer(updated_state.shutdown_timer)
      {:stop, :normal, %{updated_state | shutdown_timer: nil}}
    else
      {:noreply, updated_state}
    end
  end

  # H2DirectWriter async writer messages
  @impl GenServer
  def handle_info({:h2_writer_done, connection_id, stream_id, bytes_written}, state) do
    Logger.debug(
      "[HTTP/2] Async writer done for stream #{connection_id}:#{stream_id}, bytes: #{bytes_written}"
    )

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:h2_writer_error, connection_id, stream_id, reason}, state) do
    Logger.error(
      "[HTTP/2] Async writer error for stream #{connection_id}:#{stream_id}: #{inspect(reason)}"
    )

    {:noreply, state}
  end

  @impl GenServer
  def handle_info({:h2_writer_stopped, connection_id, stream_id, bytes_written}, state) do
    Logger.debug(
      "[HTTP/2] Async writer stopped for stream #{connection_id}:#{stream_id}, bytes: #{bytes_written}"
    )

    {:noreply, state}
  end

  # Pending stream timeout — stream waited too long for a slot, refuse it
  @impl GenServer
  def handle_info({:pending_stream_timeout, stream_id}, state) do
    {timed_out, remaining_queue} =
      queue_remove_by_stream_id(state.pending_streams, stream_id)

    case timed_out do
      nil ->
        # Already dequeued and processed — ignore stale timer
        {:noreply, state}

      entry ->
        wait_time = System.monotonic_time(:millisecond) - entry.queued_at

        Logger.warning(
          "[HTTP/2] Pending stream #{stream_id} timed out after #{wait_time}ms, sending REFUSED_STREAM"
        )

        :telemetry.execute(
          [:reactive_proxy, :inbound, :http2, :stream_refused],
          %{count: 1},
          %{
            stream_id: stream_id,
            active_streams: map_size(state.streams),
            max_streams: state.settings.max_concurrent_streams,
            connection_id: state.connection_id,
            reason: :timeout,
            wait_ms: wait_time
          }
        )

        send_rst_stream(state, stream_id, @refused_stream)

        new_state = %{
          state
          | pending_streams: remaining_queue,
            pending_stream_count: state.pending_stream_count - 1
        }

        # A timed-out stream frees its slot — dequeue the next waiting stream
        # so we don't leave available capacity unused until the next event.
        {:noreply, maybe_dequeue_pending_streams(new_state)}
    end
  end

  # Deferred shutdown timeout - stop the handler, warning only if writers stalled
  @impl GenServer
  def handle_info(:deferred_shutdown_timeout, state) do
    if map_size(state.active_writers) > 0 do
      active_stream_ids = Map.keys(state.active_writers)

      Logger.warning(
        "[HTTP/2] Deferred shutdown timeout - #{map_size(state.active_writers)} writers still active (streams: #{inspect(active_stream_ids)}), forcing stop"
      )
    else
      Logger.debug("[HTTP/2] Deferred shutdown - clean stop (0 writers)")
    end

    {:stop, :normal, state}
  end

  # Mirror upstream HTTP/2 max_concurrent_streams to client
  # When an upstream server advertises a lower limit, we update our SETTINGS
  # to create end-to-end backpressure.
  # The tenant's inbound_http2_max_concurrent_streams acts as a hard ceiling.
  @impl GenServer
  def handle_info({:upstream_max_streams, _host, _port, max_streams}, state) do
    current_advertised = state.settings.max_concurrent_streams
    prev_upstream = state.upstream_max_streams

    # Compute the new minimum across all reported upstream values
    new_upstream_min =
      if prev_upstream, do: min(prev_upstream, max_streams), else: max_streams

    # Apply tenant's hard per-connection cap
    tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

    capped =
      if tenant_id,
        do: min(new_upstream_min, tenant_inbound_max_streams(tenant_id)),
        else: new_upstream_min

    # Send SETTINGS update when the upstream limit differs from currently advertised:
    # - First discovery (prev_upstream nil): always update (may increase from conservative h2c initial)
    # - Subsequent discoveries: only reduce (take minimum across upstreams)
    should_update =
      capped != current_advertised and
        (prev_upstream == nil or capped < current_advertised)

    if should_update do
      Logger.debug(
        "[HTTP/2] Mirroring upstream max_concurrent_streams: #{current_advertised} -> #{capped}"
      )

      send_settings_update(state, capped)

      updated_settings = %{state.settings | max_concurrent_streams: capped}
      # upstream_max_streams tracks the upstream-reported minimum (pre-tenant-cap),
      # while settings.max_concurrent_streams holds the value actually advertised.
      {:noreply, %{state | settings: updated_settings, upstream_max_streams: new_upstream_min}}
    else
      {:noreply, %{state | upstream_max_streams: new_upstream_min}}
    end
  end

  # For h2c prior-knowledge connections (auth_info == %{} at connection start), the first
  # per-stream auth success sends :auth_established so we can compute a smart initial
  # max_concurrent_streams and send a SETTINGS update if it differs from the default.
  @impl GenServer
  def handle_info({:auth_established, _tenant_id}, %{auth_established_done: true} = state) do
    # Already processed auth_established once — skip repeat per-stream messages
    {:noreply, state}
  end

  def handle_info({:auth_established, tenant_id}, state) do
    {inbound_connection_id, owns_close} =
      maybe_record_h2c_inbound_connection(state, tenant_id)

    auth_info =
      (state.auth_info || %{})
      |> Map.put(:tenant_id, tenant_id)
      |> Map.put(:inbound_connection_id, inbound_connection_id)

    state = %{
      state
      | auth_established_done: true,
        auth_info: auth_info,
        owns_inbound_close: owns_close || state.owns_inbound_close
    }

    # Register with Http2HandlerRegistry for stream budget broadcasts (h2c case).
    # Guard against double-registration: if the SSL ALPN path already registered
    # this pid in init/1, registering again would cause broadcast_budget_update to
    # count 2 connections for 1 and halve the per_connection budget incorrectly.
    #
    # Registry.lookup/2 is O(n) in connections but auth_established runs once per
    # connection lifetime, so this is not a hot-path concern.
    already_registered =
      ReactiveProxy.Http2HandlerRegistry
      |> Registry.lookup(tenant_id)
      |> Enum.any?(fn {pid, _} -> pid == self() end)

    unless already_registered do
      Registry.register(ReactiveProxy.Http2HandlerRegistry, tenant_id, :http2_handler)
    end

    case compute_smart_initial_max_streams(%{tenant_id: tenant_id}) do
      nil ->
        {:noreply, state}

      smart_max when smart_max != state.settings.max_concurrent_streams ->
        Logger.info(
          "[HTTP/2] Auth established for tenant #{tenant_id}, updating max_concurrent_streams: #{state.settings.max_concurrent_streams} -> #{smart_max}"
        )

        old_max = state.settings.max_concurrent_streams
        send_settings_update(state, smart_max)
        updated_settings = %{state.settings | max_concurrent_streams: smart_max}
        updated_state = %{state | settings: updated_settings}

        # If limit increased, dequeue pending streams that now have room
        updated_state =
          if smart_max > old_max do
            maybe_dequeue_pending_streams(updated_state)
          else
            updated_state
          end

        {:noreply, updated_state}

      _same ->
        {:noreply, state}
    end
  end

  # Stream budget update - adjust local max_concurrent_streams to match tenant budget.
  # For H1 outbound tenants the StreamBudget (sized for H2 outbound) is not applicable.
  # Instead recompute the H1 pool share so each broadcast triggers a rebalance as
  # the number of active H2 connections changes.
  # The tenant's inbound_http2_max_concurrent_streams acts as a hard ceiling.
  @impl GenServer
  def handle_info({:stream_budget_update, new_max_streams}, state) do
    tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

    capped_max_streams =
      if tenant_id,
        do: min(new_max_streams, tenant_inbound_max_streams(tenant_id)),
        else: new_max_streams

    current = state.settings.max_concurrent_streams

    if capped_max_streams != current do
      Logger.debug(
        "[HTTP/2] Stream budget update: max_concurrent_streams #{current} -> #{capped_max_streams}" <>
          if(capped_max_streams < new_max_streams,
            do: " (capped from #{new_max_streams} by tenant limit)",
            else: ""
          )
      )

      :telemetry.execute(
        [:reactive_proxy, :inbound, :http2, :max_streams_update],
        %{old_value: current, new_value: capped_max_streams},
        %{connection_id: state.connection_id}
      )

      send_settings_update(state, capped_max_streams)
      updated_settings = %{state.settings | max_concurrent_streams: capped_max_streams}
      updated_state = %{state | settings: updated_settings}

      # If limit increased, dequeue pending streams that now have room
      updated_state =
        if capped_max_streams > current do
          maybe_dequeue_pending_streams(updated_state)
        else
          updated_state
        end

      {:noreply, updated_state}
    else
      {:noreply, state}
    end
  end

  # Register H2StreamWriter PID for WINDOW_UPDATE forwarding
  @impl GenServer
  def handle_info({:register_writer, stream_id, writer_pid}, state) do
    {:noreply, %{state | active_writers: Map.put(state.active_writers, stream_id, writer_pid)}}
  end

  @impl GenServer
  def terminate(reason, state) do
    Logger.debug("[HTTP/2] Connection #{state.connection_id} terminating: #{inspect(reason)}")

    # Cancel timers for pending streams — don't bother sending RST_STREAM,
    # the connection is dying and the peer won't receive them.
    if state.pending_stream_count > 0 do
      Logger.debug(
        "[HTTP/2] Cancelling #{state.pending_stream_count} pending stream timers on terminate"
      )

      cancel_pending_stream_timers(state.pending_streams)
    end

    stats = %{
      request_count: state.request_count,
      bytes_received: state.bytes_received,
      bytes_sent: state.bytes_sent
    }

    release_stream_budgets(state.streams)
    maybe_notify_caller_stats(state.caller_pid, stats)
    maybe_record_inbound_close(reason, state, stats)

    # Clean up HPAXWriterAgent
    HPAXWriterAgent.stop(state.connection_id)

    socket_close(state)
    :ok
  end

  # Release stream budget slots for all active streams.
  # Pre-auth h2c streams have budget_tenant_id=nil and are skipped.
  # Double-release is harmless — ETS counter floors at 0.
  defp release_stream_budgets(streams) do
    Enum.each(streams, fn {_stream_id, stream} ->
      if stream.budget_tenant_id != nil do
        StreamBudget.release_stream(stream.budget_tenant_id)
      end
    end)
  end

  defp maybe_notify_caller_stats(caller_pid, stats) do
    if caller_pid && Process.alive?(caller_pid) do
      send(caller_pid, {:h2_connection_stats, stats})
    end
  end

  # Close inbound connection recorded by this handler (h2c prior-knowledge case).
  # For SSL ALPN, the caller process handles closing via close_connection.
  defp maybe_record_inbound_close(reason, state, stats) do
    if state.owns_inbound_close do
      inbound_id = get_in(state.auth_info || %{}, [:inbound_connection_id])

      if inbound_id do
        close_reason = classify_close_reason(reason)
        tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

        ConnectionRecorder.record_inbound_close(
          inbound_id,
          close_reason,
          Map.put(stats, :tenant_id, tenant_id)
        )
      end
    end
  end

  ## Private Functions

  defp handle_stream_status_impl(stream_id, status, state) do
    # Handle streaming status - start response collector and prepare for recording
    Logger.debug("[HTTP/2] Stream #{stream_id} received status: #{status}")

    # Get the stream to access request info for recording
    stream = Map.get(state.streams, stream_id)

    # Get existing stream_data (may already have prepared_request from recording_info message)
    existing_stream_data = Map.get(state.streaming_responses, stream_id, %{})

    # Initialize response collector and recording if we have stream info
    new_data =
      if stream do
        # Generate record ID for this exchange
        record_id = Uniq.UUID.uuid7()

        # Get tenant_id from prepared_request if available (recording_info arrives first)
        tenant_id = get_in(existing_stream_data, [:prepared_request, :tenant_id]) || "unknown"

        # Get decompression setting for tenant
        decompression_enabled =
          ReactiveProxy.Settings.get_enable_response_decompression(tenant_id)

        # Start response body collector
        response_collector =
          ReactiveProxy.StreamingBodyCollector.start_collection(record_id,
            # Will be updated when headers arrive
            content_type: "application/octet-stream",
            tenant_id: tenant_id,
            request_host: stream.authority,
            decompression_enabled: decompression_enabled
          )

        %{
          status: status,
          response_collector: response_collector,
          record_id: record_id
        }
      else
        %{status: status}
      end

    # IMPORTANT: Merge with existing data to preserve prepared_request if already set
    updated_stream_data = Map.merge(existing_stream_data, new_data)

    updated_state = %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }

    {:noreply, updated_state}
  end

  defp send_settings(state) do
    settings_payload =
      [
        # Disable server push (we're a proxy)
        <<@settings_enable_push::16, 0::32>>,
        # Max concurrent streams
        <<@settings_max_concurrent_streams::16, state.settings.max_concurrent_streams::32>>,
        # Initial window size
        <<@settings_initial_window_size::16, state.settings.initial_window_size::32>>,
        # Max frame size
        <<@settings_max_frame_size::16, state.settings.max_frame_size::32>>
      ]
      |> IO.iodata_to_binary()

    frame = build_frame(@frame_type_settings, 0x00, 0, settings_payload)
    socket_send(state, frame)

    Logger.debug("[HTTP/2] Sent initial SETTINGS frame")
  end

  # Send a SETTINGS update with only MAX_CONCURRENT_STREAMS (RFC 7540 Section 6.5)
  defp send_settings_update(state, max_concurrent_streams) do
    payload = <<@settings_max_concurrent_streams::16, max_concurrent_streams::32>>
    frame = build_frame(@frame_type_settings, 0x00, 0, payload)
    socket_send(state, frame)
  end

  # Process complete frames from buffer, yielding to the mailbox after max_frames_per_yield().
  # This prevents head-of-line blocking under high concurrency: without yielding, a burst of
  # inbound frames monopolizes the GenServer and delays WINDOW_UPDATE forwarding, stream
  # completion handling, and other messages that are critical for throughput.
  defp process_buffered_frames(state, frames_processed \\ 0)

  defp process_buffered_frames(state, frames_processed) do
    if frames_processed >= state.max_frames_per_yield do
      if byte_size(state.buffer) >= 9 do
        # More frames likely available - yield to mailbox then continue
        send(self(), :continue_frame_processing)
      end

      state
    else
      case try_parse_frame(state.buffer) do
        {:ok, frame, remaining} ->
          # Got a complete frame - update buffer and handle it
          new_state = %{state | buffer: remaining}

          # Handle the frame
          case handle_frame(frame, new_state) do
            {:continue, updated_state} ->
              # Continue processing, tracking frame count for yield
              process_buffered_frames(updated_state, frames_processed + 1)

            {:stop, reason} ->
              # Connection should be closed
              Logger.debug("[HTTP/2] Connection closing: #{inspect(reason)}")
              send_goaway(new_state, 0x00, "")
              begin_graceful_shutdown(new_state)

            {:error, error_code, debug_data} ->
              # Protocol error - send GOAWAY. debug_data is always a binary string here;
              # HTTP/1.1 client detection happens at the TCP layer before this handler
              # runs, so :http1_fallback is never returned from handle_frame.
              Logger.error("[HTTP/2] Protocol error: #{inspect(debug_data)}")

              send_goaway(new_state, error_code, debug_data)
              new_state
          end

        :need_more_data ->
          # Not enough data for a complete frame - wait for more
          state
      end
    end
  end

  # Initiates graceful shutdown, deferring if writers are still active.
  defp begin_graceful_shutdown(state) do
    cond do
      not is_nil(state.shutdown_timer) ->
        # Already shutting down
        %{state | closing: true}

      map_size(state.active_writers) > 0 ->
        # Writers still active — defer so they can finish recording exchanges.
        timer = Process.send_after(self(), :deferred_shutdown_timeout, 5_000)

        Logger.debug(
          "[HTTP/2] Deferring shutdown from GOAWAY - #{map_size(state.active_writers)} writers still active"
        )

        %{state | closing: true, shutdown_timer: timer}

      true ->
        # No writers active — trigger immediate stop via message so the
        # GenServer loop processes any already-queued messages first.
        send(self(), :deferred_shutdown_timeout)
        %{state | closing: true}
    end
  end

  # Try to parse a frame from the buffer without blocking
  defp try_parse_frame(buffer) when byte_size(buffer) < 9 do
    # Need at least 9 bytes for frame header
    :need_more_data
  end

  defp try_parse_frame(buffer) do
    <<length::24, type::8, flags::8, stream_id::32, rest::binary>> = buffer

    if byte_size(rest) >= length do
      # We have the complete frame
      payload = binary_part(rest, 0, length)
      remaining = binary_part(rest, length, byte_size(rest) - length)

      frame = %{
        length: length,
        type: type,
        flags: flags,
        # Clear reserved bit
        stream_id: stream_id &&& 0x7FFFFFFF,
        payload: payload
      }

      {:ok, frame, remaining}
    else
      # Need more data for the payload
      :need_more_data
    end
  end

  defp handle_frame(%{type: @frame_type_settings} = frame, state) do
    handle_settings_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_headers} = frame, state) do
    handle_headers_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_data} = frame, state) do
    handle_data_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_ping} = frame, state) do
    handle_ping_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_window_update} = frame, state) do
    handle_window_update_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_rst_stream} = frame, state) do
    handle_rst_stream_frame(frame, state)
  end

  defp handle_frame(%{type: @frame_type_goaway} = frame, state) do
    handle_goaway_frame(frame, state)
  end

  defp handle_frame(%{type: type}, state) do
    Logger.warning("[HTTP/2] Ignoring frame type #{type}")
    {:continue, state}
  end

  defp handle_settings_frame(%{flags: flags, stream_id: 0, payload: payload}, state) do
    if (flags &&& 0x01) == 0x01 do
      # ACK flag set, this is acknowledgment of our settings
      Logger.debug("[HTTP/2] Received SETTINGS ACK")
      {:continue, state}
    else
      # Parse settings
      settings = parse_settings(payload)
      Logger.debug("[HTTP/2] Received SETTINGS: #{inspect(settings)}")

      # Send ACK
      ack_frame = build_frame(@frame_type_settings, 0x01, 0, <<>>)
      socket_send(state, ack_frame)

      # Update HPACK table size if header_table_size setting changed
      new_state =
        case Map.get(settings, :header_table_size) do
          nil ->
            %{state | peer_settings: Map.merge(state.peer_settings, settings)}

          new_table_size ->
            Logger.debug(
              "[HTTP/2] Resizing HPACK send table from #{state.settings.header_table_size} to #{new_table_size}"
            )

            send_hpack_state = HPAX.resize(state.send_hpack_state, new_table_size)

            %{
              state
              | peer_settings: Map.merge(state.peer_settings, settings),
                send_hpack_state: send_hpack_state
            }
        end

      # Handle initial_window_size change (RFC 7540 Section 6.9.2)
      # When the client changes initial_window_size, adjust all active stream windows
      # Use state.peer_settings (before merge) to compute the delta
      new_state =
        case Map.get(settings, :initial_window_size) do
          nil ->
            new_state

          new_initial_window_size ->
            old_initial_window_size =
              Map.get(state.peer_settings, :initial_window_size, 65_535)

            delta = new_initial_window_size - old_initial_window_size

            if delta != 0 do
              Logger.debug(
                "[HTTP/2] initial_window_size changed by #{delta} (#{old_initial_window_size} -> #{new_initial_window_size}), adjusting active writer windows"
              )

              for {_sid, writer_pid} <- new_state.active_writers do
                send(writer_pid, {:stream_window_update, delta})
              end
            end

            new_state
        end

      {:continue, new_state}
    end
  end

  defp handle_settings_frame(%{stream_id: stream_id}, _state) when stream_id != 0 do
    # SETTINGS must be on stream 0
    {:error, @protocol_error, "SETTINGS frame on non-zero stream"}
  end

  defp handle_headers_frame(
         %{stream_id: stream_id, payload: _payload, flags: _flags} = _frame,
         %{goaway_sent: true} = state
       ) do
    # After GOAWAY we must not accept new streams (RFC 7540 §6.8). Well-behaved
    # clients won't send new HEADERS after receiving GOAWAY, but we enforce it
    # server-side to prevent misbehaving clients from extending the drain.
    #
    # Per RFC 7540 §5.1.2, REFUSED_STREAM tells the client the stream was not
    # processed at all and is safe to retry on a fresh connection.
    Logger.debug(
      "[HTTP/2 #{state.connection_id}] Refusing HEADERS stream=#{stream_id} — GOAWAY already sent"
    )

    send_rst_stream(state, stream_id, @refused_stream)
    {:continue, state}
  end

  defp handle_headers_frame(
         %{stream_id: stream_id, payload: payload, flags: flags} = _frame,
         state
       ) do
    Logger.debug(
      "[HTTP/2 Inbound] HEADERS stream=#{stream_id} flags=#{flags} active_streams=#{map_size(state.streams)}"
    )

    # Track the highest client-initiated stream id we've ever seen, so that a
    # GOAWAY emitted during graceful shutdown can advertise the correct
    # last-stream-id (RFC 7540 §6.8) and clients know which streams to retry.
    state = %{state | last_received_stream_id: max(state.last_received_stream_id, stream_id)}

    # Drain any pending stream completion messages before checking the limit.
    # The H2StreamWriter sends END_STREAM to the socket, then sends
    # {:stream_writer_complete} to us. On low-latency connections (localhost),
    # the client receives END_STREAM and fires new HEADERS before the completion
    # message is processed, causing a spurious (20/20) refusal. Draining here
    # ensures completed streams are removed from state.streams before we check.
    state = drain_pending_completions(state)

    # Trailing HEADERS (RFC 7540 §8.1) arrive on an already-open stream and
    # do NOT open a new stream — they carry request trailers after the body.
    # Skip both the max_concurrent_streams check and the StreamBudget claim
    # here: the stream was already counted and a slot was already claimed
    # at initial HEADERS, and there is no second release path for a second
    # claim. handle_headers_frame_impl/4 routes the trailer to
    # handle_request_trailer_headers/6 internally.
    if Map.has_key?(state.streams, stream_id) do
      case handle_headers_frame_impl(stream_id, payload, flags, state) do
        {:error, _, _} = error -> error
        {:continue, _} = ok -> ok
      end
    else
      handle_initial_headers_frame(stream_id, payload, flags, state)
    end
  end

  defp handle_initial_headers_frame(stream_id, payload, flags, state) do
    # Enforce max_concurrent_streams limit (RFC 7540 Section 5.1.2)
    # Streams are deleted from state.streams on completion (never set to :closed),
    # so map_size is an accurate O(1) count of active streams.
    active_stream_count = map_size(state.streams)
    max_streams = state.settings.max_concurrent_streams

    if active_stream_count >= max_streams do
      # At capacity — try to queue instead of immediately refusing.
      # HPACK must be decoded NOW to keep the dynamic table consistent.
      maybe_queue_pending_stream(stream_id, payload, flags, state)
    else
      # Check per-tenant stream budget (cross-connection limit)
      # Skip for pre-auth h2c connections (tenant_id nil) - rely on per-connection limit
      tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

      case StreamBudget.claim_stream(tenant_id) do
        :ok ->
          case handle_headers_frame_impl(stream_id, payload, flags, state) do
            {:error, _, _} = error ->
              # HPACK decode failure — stream was never added to state.streams,
              # so terminate/2 won't release it. Release the budget slot here.
              StreamBudget.release_stream(tenant_id)
              error

            {:continue, new_state} ->
              # Stamp the tenant_id that was used for claim onto the stream,
              # so release paths use the correct tenant (important for h2c where
              # auth_info starts empty and streams opened pre-auth have nil tenant).
              new_state =
                case new_state.streams[stream_id] do
                  nil ->
                    # Stream may have been removed by a concurrent RST_STREAM or error
                    new_state

                  stream ->
                    put_in(new_state.streams[stream_id], %{stream | budget_tenant_id: tenant_id})
                end

              {:continue, new_state}
          end

        {:error, :budget_exhausted} ->
          Logger.warning("[HTTP/2] Rejecting stream #{stream_id}: tenant stream budget exhausted")

          send_rst_stream(state, stream_id, @refused_stream)
          {:continue, state}
      end
    end
  end

  # Try to queue a stream when at max_concurrent_streams.
  # HPACK is decoded immediately to keep the dynamic table consistent.
  # Only END_STREAM requests (no body) are queued; requests with bodies get immediate REFUSED_STREAM.
  defp maybe_queue_pending_stream(stream_id, payload, flags, state) do
    # Decode HPACK NOW regardless of whether we queue or refuse
    fragment = extract_header_fragment(flags, payload)

    case HPAX.decode(fragment, state.recv_hpack_state) do
      {:ok, headers, new_recv_hpack_state} ->
        state = %{state | recv_hpack_state: new_recv_hpack_state}
        end_stream = (flags &&& 0x01) == 0x01
        queue_or_refuse(state, stream_id, headers, end_stream)

      {:error, reason} ->
        Logger.error("[HTTP/2] HPACK decode error while queueing: #{inspect(reason)}")
        {:error, @compression_error, "HPACK decompression failed"}
    end
  end

  defp queue_or_refuse(state, stream_id, headers, end_stream) do
    tenant_id = get_in(state.auth_info || %{}, [:tenant_id])
    {active, budget} = if tenant_id, do: StreamBudget.get_budget(tenant_id), else: {0, 1}
    budget_available = active < budget

    cond do
      !end_stream ->
        refuse_pending_stream(state, stream_id, :has_body)

      !budget_available ->
        refuse_pending_stream(state, stream_id, :budget_exhausted)

      state.pending_stream_count >= state.max_pending_streams ->
        refuse_pending_stream(state, stream_id, :queue_full)

      true ->
        {:continue, enqueue_pending_stream(state, stream_id, headers)}
    end
  end

  defp enqueue_pending_stream(state, stream_id, headers) do
    {pseudo_headers, regular_headers} = parse_http2_headers(headers)

    timer_ref =
      Process.send_after(
        self(),
        {:pending_stream_timeout, stream_id},
        state.pending_stream_timeout_ms
      )

    pending_entry = %{
      stream_id: stream_id,
      pseudo_headers: pseudo_headers,
      regular_headers: regular_headers,
      queued_at: System.monotonic_time(:millisecond),
      timer_ref: timer_ref
    }

    Logger.debug(
      "[HTTP/2] Queuing stream #{stream_id} (pending: #{state.pending_stream_count + 1}/#{state.max_pending_streams})"
    )

    :telemetry.execute(
      [:reactive_proxy, :inbound, :http2, :stream_queued],
      %{count: 1, pending: state.pending_stream_count + 1},
      %{
        stream_id: stream_id,
        active_streams: map_size(state.streams),
        max_streams: state.settings.max_concurrent_streams,
        connection_id: state.connection_id
      }
    )

    %{
      state
      | pending_streams: :queue.in(pending_entry, state.pending_streams),
        pending_stream_count: state.pending_stream_count + 1
    }
  end

  defp refuse_pending_stream(state, stream_id, reason) do
    Logger.warning(
      "[HTTP/2] Rejecting stream #{stream_id}: at max_concurrent_streams limit " <>
        "(#{map_size(state.streams)}/#{state.settings.max_concurrent_streams}), #{reason}"
    )

    :telemetry.execute(
      [:reactive_proxy, :inbound, :http2, :stream_refused],
      %{count: 1},
      %{
        stream_id: stream_id,
        active_streams: map_size(state.streams),
        max_streams: state.settings.max_concurrent_streams,
        connection_id: state.connection_id,
        reason: reason
      }
    )

    send_rst_stream(state, stream_id, @refused_stream)
    {:continue, state}
  end

  # Dequeue pending streams when slots become available.
  # Called after stream completion to fill freed capacity.
  # Skip during shutdown — don't spawn new work when closing.
  defp maybe_dequeue_pending_streams(%{closing: true} = state), do: state

  defp maybe_dequeue_pending_streams(state) do
    active_stream_count = map_size(state.streams)
    max_streams = state.settings.max_concurrent_streams
    available_slots = max_streams - active_stream_count

    if available_slots > 0 && state.pending_stream_count > 0 do
      dequeue_pending_streams(state, available_slots)
    else
      state
    end
  end

  defp dequeue_pending_streams(state, 0), do: state
  defp dequeue_pending_streams(%{pending_stream_count: 0} = state, _remaining), do: state

  defp dequeue_pending_streams(state, remaining) do
    case :queue.out(state.pending_streams) do
      {:empty, _} ->
        if state.pending_stream_count != 0 do
          Logger.warning(
            "[HTTP/2] pending_stream_count desync: queue empty but count=#{state.pending_stream_count}, resetting"
          )
        end

        %{state | pending_stream_count: 0}

      {{:value, pending_entry}, new_queue} ->
        # Cancel the timeout timer
        Process.cancel_timer(pending_entry.timer_ref)

        state = %{
          state
          | pending_streams: new_queue,
            pending_stream_count: state.pending_stream_count - 1
        }

        stream_id = pending_entry.stream_id
        wait_time = System.monotonic_time(:millisecond) - pending_entry.queued_at

        Logger.debug("[HTTP/2] Dequeuing pending stream #{stream_id} after #{wait_time}ms wait")

        :telemetry.execute(
          [:reactive_proxy, :inbound, :http2, :stream_dequeued],
          %{count: 1, wait_ms: wait_time},
          %{
            stream_id: stream_id,
            connection_id: state.connection_id
          }
        )

        # Process the queued stream — create Stream struct and dispatch
        state = process_pending_stream(state, pending_entry)

        dequeue_pending_streams(state, remaining - 1)
    end
  end

  # Process a pending stream entry that was queued when at capacity.
  # Similar to handle_headers_frame_impl but uses pre-parsed headers.
  defp process_pending_stream(state, pending_entry) do
    %{
      stream_id: stream_id,
      pseudo_headers: pseudo_headers,
      regular_headers: regular_headers
    } = pending_entry

    method = Map.get(pseudo_headers, ":method")
    path = Map.get(pseudo_headers, ":path")
    raw_authority = Map.get(pseudo_headers, ":authority")
    scheme = Map.get(pseudo_headers, ":scheme")
    authority = resolve_forward_proxy_authority(raw_authority, regular_headers, state)

    # Claim per-tenant stream budget.
    # tenant_id may be nil for pre-auth h2c streams — StreamBudget.claim_stream(nil)
    # unconditionally returns :ok, so nil-tenant streams bypass budget enforcement.
    # This mirrors the same nil-safe pattern in handle_headers_frame_impl.
    tenant_id = get_in(state.auth_info || %{}, [:tenant_id])

    case StreamBudget.claim_stream(tenant_id) do
      :ok ->
        process_start_time = System.monotonic_time(:microsecond)

        stream = %Stream{
          id: stream_id,
          state: :half_closed_remote,
          method: method,
          path: path,
          authority: authority,
          scheme: scheme,
          headers: regular_headers,
          request_collector: nil,
          process_start_time: process_start_time,
          budget_tenant_id: tenant_id
        }

        new_state = %{state | streams: Map.put(state.streams, stream_id, stream)}

        Logger.debug(
          "[HTTP/2] Pending stream #{stream_id}: #{method} #{scheme}://#{authority}#{path}"
        )

        # Process as complete request (these are always END_STREAM)
        process_http2_request_async(new_state, stream)

      {:error, :budget_exhausted} ->
        Logger.warning(
          "[HTTP/2] Rejecting dequeued stream #{stream_id}: tenant stream budget exhausted"
        )

        send_rst_stream(state, stream_id, @refused_stream)
        state
    end
  end

  # Implementation of HEADERS frame handling after limit check
  defp handle_headers_frame_impl(stream_id, payload, flags, state) do
    # Check for trailing HEADERS on an existing open stream before HPACK decode.
    # HPACK must still be decoded in order to keep the dynamic table consistent.
    existing_stream = Map.get(state.streams, stream_id)
    fragment = extract_header_fragment(flags, payload)

    Logger.debug(
      "[HTTP/2] Extracted header fragment: #{byte_size(fragment)} bytes (from #{byte_size(payload)} total)"
    )

    # Decode HPACK-compressed headers
    hpax_decode_start = System.monotonic_time(:microsecond)

    case HPAX.decode(fragment, state.recv_hpack_state) do
      {:ok, headers, new_recv_hpack_state} ->
        hpax_decode_duration = System.monotonic_time(:microsecond) - hpax_decode_start

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :hpax_decode],
          %{duration: hpax_decode_duration},
          %{
            stream_id: stream_id,
            header_count: length(headers),
            tenant_id: get_in(state.auth_info || %{}, [:tenant_id])
          }
        )

        Logger.debug("[HTTP/2] Decoded headers: #{inspect(headers)}")

        # If this HEADERS frame arrives on an existing open stream, it is a
        # trailing HEADERS frame (request trailers). RFC 7540 §8.1: a sender
        # may send trailing headers after DATA frames with END_STREAM set.
        if existing_stream != nil do
          handle_request_trailer_headers(
            stream_id,
            headers,
            flags,
            state,
            new_recv_hpack_state,
            existing_stream
          )
        else
          # Parse pseudo-headers and regular headers
          {pseudo_headers, regular_headers} = parse_http2_headers(headers)

          # Extract pseudo-headers
          method = Map.get(pseudo_headers, ":method")
          path = Map.get(pseudo_headers, ":path")
          raw_authority = Map.get(pseudo_headers, ":authority")
          scheme = Map.get(pseudo_headers, ":scheme")

          # For h2c forward proxy: if :authority points to the proxy itself,
          # check the Host header for the actual target
          authority = resolve_forward_proxy_authority(raw_authority, regular_headers, state)

          # Check if END_STREAM flag is set (0x01)
          end_stream = (flags &&& 0x01) == 0x01

          # Extract content-type from headers for collector
          content_type =
            regular_headers
            |> Enum.find(fn {key, _value} -> String.downcase(key) == "content-type" end)
            |> case do
              {_key, value} -> value
              nil -> "application/octet-stream"
            end

          # Start StreamingBodyCollector for request body capture (only when body expected)
          # For GET/HEAD/DELETE (end_stream=true), skip collector setup entirely.
          request_collector =
            if end_stream do
              nil
            else
              record_id = Uniq.UUID.uuid7()

              collector_opts = [
                content_type: content_type,
                tenant_id: "unknown",
                request_host: authority
              ]

              ReactiveProxy.StreamingBodyCollector.start_collection(record_id, collector_opts)
            end

          # Create or update stream
          # Capture process_start_time early for request_complete metric
          process_start_time = System.monotonic_time(:microsecond)

          stream = %Stream{
            id: stream_id,
            state: if(end_stream, do: :half_closed_remote, else: :open),
            method: method,
            path: path,
            authority: authority,
            scheme: scheme,
            headers: regular_headers,
            request_collector: request_collector,
            process_start_time: process_start_time
          }

          new_state = %{
            state
            | streams: Map.put(state.streams, stream_id, stream),
              recv_hpack_state: new_recv_hpack_state
          }

          Logger.debug(
            "[HTTP/2] Stream #{stream_id}: #{method} #{scheme}://#{authority}#{path} (end_stream: #{end_stream})"
          )

          # If we have a complete request (END_STREAM), process it
          final_state =
            if end_stream do
              # Process HTTP/2 request asynchronously through existing proxy logic
              process_http2_request_async(new_state, stream)
            else
              # More DATA frames expected, keep the stream open
              new_state
            end

          {:continue, final_state}
        end

      {:error, reason} ->
        Logger.error("[HTTP/2] HPACK decode error: #{inspect(reason)}")
        {:error, @compression_error, "HPACK decompression failed"}
    end
  end

  # Handle a trailing HEADERS frame on an existing open stream (request trailers).
  # RFC 7540 §8.1: a client may send HEADERS with END_STREAM after DATA frames
  # to send trailing headers (e.g. gRPC status, checksums).
  defp handle_request_trailer_headers(
         stream_id,
         headers,
         flags,
         state,
         new_recv_hpack_state,
         existing_stream
       ) do
    Logger.debug("[HTTP/2] Stream #{stream_id}: received request trailers #{inspect(headers)}")

    # RFC 7540 §8.1: trailing HEADERS MUST have END_STREAM set (bit 0x01).
    # A HEADERS frame without END_STREAM on an existing open stream is a PROTOCOL_ERROR;
    # ignore the frame and advance only the HPACK state.
    if (flags &&& 0x01) == 0x01 do
      # Filter out any pseudo-headers (should not appear in trailers per RFC)
      {_pseudo, trailer_headers} = parse_http2_headers(headers)

      updated_stream = %{
        existing_stream
        | request_trailers: existing_stream.request_trailers ++ trailer_headers,
          state: :half_closed_remote
      }

      new_state = %{
        state
        | streams: Map.put(state.streams, stream_id, updated_stream),
          recv_hpack_state: new_recv_hpack_state
      }

      final_state = process_http2_request_async(new_state, updated_stream)
      {:continue, final_state}
    else
      Logger.warning(
        "[HTTP/2] Stream #{stream_id}: trailing HEADERS received without END_STREAM flag — PROTOCOL_ERROR, ignoring frame"
      )

      {:continue, %{state | recv_hpack_state: new_recv_hpack_state}}
    end
  end

  # Resolve forward proxy authority: if :authority points to the proxy itself,
  # use the Host header to determine the actual target
  defp resolve_forward_proxy_authority(authority, headers, _state) do
    proxy_port = actual_proxy_port()

    proxy_authorities = [
      "127.0.0.1:#{proxy_port}",
      "localhost:#{proxy_port}",
      "127.0.0.1",
      "localhost"
    ]

    # Check if authority points to the proxy itself
    is_proxy_authority =
      Enum.any?(proxy_authorities, fn proxy_auth ->
        authority == proxy_auth or String.starts_with?(authority || "", proxy_auth)
      end)

    if is_proxy_authority do
      # Look for Host header to get actual target
      host_header =
        Enum.find_value(headers, fn
          {"host", value} ->
            value

          {"Host", value} ->
            value

          {key, value} when is_binary(key) ->
            if String.downcase(key) == "host", do: value, else: nil

          _ ->
            nil
        end)

      if host_header && host_header != "" && host_header != authority do
        Logger.debug(
          "[HTTP/2] Forward proxy detected: :authority=#{authority}, Host=#{host_header}, using Host as target"
        )

        host_header
      else
        authority
      end
    else
      authority
    end
  end

  # Parse HTTP/2 headers into pseudo-headers and regular headers
  defp parse_http2_headers(headers) do
    Enum.reduce(headers, {%{}, []}, fn {name, value}, {pseudo, regular} ->
      if String.starts_with?(name, ":") do
        {Map.put(pseudo, name, value), regular}
      else
        # Keep as list of tuples for compatibility with rest of proxy code
        {pseudo, [{name, value} | regular]}
      end
    end)
  end

  defp handle_ping_frame(%{flags: flags, payload: payload}, state) do
    if (flags &&& 0x01) == 0x01 do
      # ACK flag set, this is a response to our ping
      Logger.debug("[HTTP/2] Received PING ACK")
      {:continue, state}
    else
      # Send PING response with ACK flag
      pong_frame = build_frame(@frame_type_ping, 0x01, 0, payload)
      socket_send(state, pong_frame)
      {:continue, state}
    end
  end

  defp handle_data_frame(%{stream_id: stream_id, payload: data, flags: flags} = _frame, state) do
    data_size = byte_size(data)
    Logger.debug("[HTTP/2] Received DATA frame on stream #{stream_id}, size: #{data_size}")

    case Map.get(state.streams, stream_id) do
      nil ->
        Logger.warning("[HTTP/2] Received DATA for unknown stream #{stream_id}")
        {:continue, state}

      stream ->
        # Append data to stream's request body using IOList (O(1) instead of O(n²))
        # Also update flow control tracking
        updated_stream = %{
          stream
          | request_body: [stream.request_body, data],
            pending_ack: stream.pending_ack + data_size,
            total_received: stream.total_received + data_size
        }

        # Add chunk to request collector if present
        updated_stream =
          if stream.request_collector do
            case ReactiveProxy.StreamingBodyCollector.add_chunk(stream.request_collector, data) do
              {:ok, updated_collector} ->
                %{updated_stream | request_collector: updated_collector}

              {:stop_collecting, _reason, collector_with_partial} ->
                Logger.debug("[HTTP/2] Request collector stopped for stream #{stream_id}")
                %{updated_stream | request_collector: collector_with_partial}
            end
          else
            updated_stream
          end

        # Check if END_STREAM flag is set (0x01)
        end_stream = (flags &&& 0x01) == 0x01

        # Update state with stream and flow control tracking
        new_state = %{state | streams: Map.put(state.streams, stream_id, updated_stream)}
        new_state = update_inbound_flow_control(new_state, data_size)

        # Apply threshold-based flow control (like outbound in mint_http2_pool.ex)
        new_state = maybe_send_inbound_window_update(new_state, stream_id, updated_stream)

        # If we have a complete request (END_STREAM), process it
        final_state =
          if end_stream do
            # Flush any remaining pending acks before processing
            # This prevents deadlock if body was smaller than threshold
            final_state = flush_inbound_pending_ack(new_state, stream_id)

            # Get the updated stream from state
            stream_with_state =
              Map.get(final_state.streams, stream_id)
              |> Map.put(:state, :half_closed_remote)

            state_with_stream = %{
              final_state
              | streams: Map.put(final_state.streams, stream_id, stream_with_state)
            }

            # Process the request asynchronously
            process_http2_request_async(state_with_stream, stream_with_state)
          else
            new_state
          end

        {:continue, final_state}
    end
  end

  # ============================================================================
  # Inbound Flow Control Helpers (threshold-based WINDOW_UPDATE for request bodies)
  # Same approach as outbound flow control in mint_http2_pool.ex
  # ============================================================================

  # Update connection-level flow control tracking after receiving data
  defp update_inbound_flow_control(state, chunk_size) do
    fc = state.inbound_flow_control

    updated_fc = %{
      fc
      | pending_connection_ack: fc.pending_connection_ack + chunk_size,
        connection_buffer_size: fc.connection_buffer_size + chunk_size
    }

    state = %{state | inbound_flow_control: updated_fc}

    # Check buffer alarm - emergency protection when total buffer exceeds limit
    check_inbound_buffer_alarm(state)
  end

  # Check if buffer alarm should be triggered or cleared
  defp check_inbound_buffer_alarm(state) do
    fc = state.inbound_flow_control
    max_buffer = FlowControlConfig.get(:max_connection_buffer_size_bytes)

    cond do
      # Trigger alarm when buffer exceeds limit
      fc.connection_buffer_size >= max_buffer and not fc.connection_alarmed ->
        Logger.warning(
          "[HTTP/2 Inbound] Buffer alarm TRIGGERED: #{fc.connection_buffer_size} bytes >= #{max_buffer} limit"
        )

        :telemetry.execute(
          [:reactive_proxy, :inbound_flow_control, :buffer_alarm],
          %{buffer_size: fc.connection_buffer_size, limit: max_buffer},
          %{status: :triggered, connection_id: state.connection_id}
        )

        %{state | inbound_flow_control: %{fc | connection_alarmed: true}}

      # Clear alarm when buffer drops below 75% (hysteresis to prevent oscillation)
      fc.connection_alarmed and
          fc.connection_buffer_size < FlowControlConfig.alarm_clear_threshold() ->
        Logger.info(
          "[HTTP/2 Inbound] Buffer alarm CLEARED: #{fc.connection_buffer_size} bytes < threshold"
        )

        :telemetry.execute(
          [:reactive_proxy, :inbound_flow_control, :buffer_alarm],
          %{
            buffer_size: fc.connection_buffer_size,
            threshold: FlowControlConfig.alarm_clear_threshold()
          },
          %{status: :cleared, connection_id: state.connection_id}
        )

        %{state | inbound_flow_control: %{fc | connection_alarmed: false}}

      true ->
        state
    end
  end

  # Maybe send WINDOW_UPDATE based on thresholds
  defp maybe_send_inbound_window_update(state, stream_id, stream) do
    fc = state.inbound_flow_control

    # If buffer alarm is active, withhold ALL acknowledgments for backpressure
    if fc.connection_alarmed do
      state
    else
      # Check connection-level threshold first
      state = maybe_send_connection_window_update(state)

      # Then check stream-level threshold
      maybe_send_stream_window_update(state, stream_id, stream)
    end
  end

  # Send connection-level WINDOW_UPDATE if threshold reached
  defp maybe_send_connection_window_update(state) do
    fc = state.inbound_flow_control
    pending = fc.pending_connection_ack

    if FlowControlConfig.should_acknowledge_connection?(pending) do
      send_window_update(state, 0, pending)

      :telemetry.execute(
        [:reactive_proxy, :inbound_flow_control, :window_update],
        %{bytes: pending},
        %{level: :connection, connection_id: state.connection_id}
      )

      %{state | inbound_flow_control: %{fc | pending_connection_ack: 0}}
    else
      state
    end
  end

  # Send stream-level WINDOW_UPDATE if threshold reached
  defp maybe_send_stream_window_update(state, stream_id, stream) do
    pending = stream.pending_ack

    if FlowControlConfig.should_acknowledge_stream?(pending) do
      send_window_update(state, stream_id, pending)

      :telemetry.execute(
        [:reactive_proxy, :inbound_flow_control, :window_update],
        %{bytes: pending},
        %{level: :stream, connection_id: state.connection_id, stream_id: stream_id}
      )

      # Update stream's pending_ack to 0
      updated_stream = %{stream | pending_ack: 0}
      %{state | streams: Map.put(state.streams, stream_id, updated_stream)}
    else
      state
    end
  end

  # Flush any remaining pending acks when stream ends (prevents deadlock for small bodies)
  defp flush_inbound_pending_ack(state, stream_id) do
    stream = Map.get(state.streams, stream_id)

    if stream && stream.pending_ack > 0 do
      # Send stream-level WINDOW_UPDATE for remaining bytes
      send_window_update(state, stream_id, stream.pending_ack)

      :telemetry.execute(
        [:reactive_proxy, :inbound_flow_control, :window_update],
        %{bytes: stream.pending_ack},
        %{level: :stream_flush, connection_id: state.connection_id, stream_id: stream_id}
      )

      updated_stream = %{stream | pending_ack: 0}
      state = %{state | streams: Map.put(state.streams, stream_id, updated_stream)}

      # Also flush connection-level if there's pending
      fc = state.inbound_flow_control

      if fc.pending_connection_ack > 0 do
        send_window_update(state, 0, fc.pending_connection_ack)

        :telemetry.execute(
          [:reactive_proxy, :inbound_flow_control, :window_update],
          %{bytes: fc.pending_connection_ack},
          %{level: :connection_flush, connection_id: state.connection_id}
        )

        # Also reduce buffer size since data is about to be processed
        updated_fc = %{
          fc
          | pending_connection_ack: 0,
            connection_buffer_size: max(0, fc.connection_buffer_size - stream.total_received)
        }

        %{state | inbound_flow_control: updated_fc}
      else
        state
      end
    else
      state
    end
  end

  defp handle_window_update_frame(
         %{stream_id: stream_id, payload: <<_r::1, increment::31>>},
         state
       )
       when increment > 0 do
    if stream_id == 0 do
      # Connection-level WINDOW_UPDATE
      old_window = :atomics.add_get(state.outbound_window, 1, increment)

      Logger.debug(
        "[HTTP/2] Connection WINDOW_UPDATE +#{increment} (was #{old_window - increment}, now #{old_window}), #{map_size(state.active_writers)} writers"
      )

      # Notify all active writers that connection window increased
      for {_sid, writer_pid} <- state.active_writers do
        send(writer_pid, {:connection_window_update, increment})
      end

      {:continue, state}
    else
      # Stream-level WINDOW_UPDATE
      case Map.get(state.active_writers, stream_id) do
        nil ->
          # No active writer for this stream (may have already completed)
          {:continue, state}

        writer_pid ->
          send(writer_pid, {:stream_window_update, increment})
          {:continue, state}
      end
    end
  end

  defp handle_window_update_frame(%{stream_id: _stream_id, payload: <<_r::1, 0::31>>}, _state) do
    # RFC 7540 Section 6.9: increment of 0 is a PROTOCOL_ERROR
    {:error, @protocol_error, "WINDOW_UPDATE with zero increment"}
  end

  defp handle_window_update_frame(_frame, state) do
    # Malformed WINDOW_UPDATE (wrong payload size) - just ignore
    Logger.warning("[HTTP/2] Received malformed WINDOW_UPDATE frame")
    {:continue, state}
  end

  defp handle_rst_stream_frame(%{stream_id: stream_id}, state) do
    Logger.debug("[HTTP/2] Stream #{stream_id} reset by client")

    # Release stream budget slot using the tenant_id from claim time
    case state.streams[stream_id] do
      %{budget_tenant_id: tid} when tid != nil -> StreamBudget.release_stream(tid)
      _ -> :ok
    end

    updated_state = %{
      state
      | streams: Map.delete(state.streams, stream_id),
        active_writers: Map.delete(state.active_writers, stream_id)
    }

    # Fill freed slot from the pending stream queue
    updated_state = maybe_dequeue_pending_streams(updated_state)

    {:continue, updated_state}
  end

  # Extract header fragment from HEADERS frame payload based on flags
  # HEADERS frame format (RFC 7540 Section 6.2):
  # - If PADDED (0x08): first byte is pad length
  # - If PRIORITY (0x20): next 5 bytes are stream dependency + weight
  defp extract_header_fragment(flags, payload) do
    padded = (flags &&& 0x08) == 0x08
    priority = (flags &&& 0x20) == 0x20
    extract_fragment_by_flags(padded, priority, payload)
  end

  defp extract_fragment_by_flags(
         true,
         true,
         <<pad_len::8, _e_and_dep::32, _weight::8, rest::binary>>
       ) do
    fragment_len = byte_size(rest) - pad_len
    <<frag::binary-size(fragment_len), _padding::binary>> = rest
    frag
  end

  defp extract_fragment_by_flags(true, false, <<pad_len::8, rest::binary>>) do
    fragment_len = byte_size(rest) - pad_len
    <<frag::binary-size(fragment_len), _padding::binary>> = rest
    frag
  end

  defp extract_fragment_by_flags(false, true, <<_e_and_dep::32, _weight::8, rest::binary>>) do
    rest
  end

  defp extract_fragment_by_flags(false, false, data), do: data

  defp handle_goaway_frame(_frame, _state) do
    Logger.debug("[HTTP/2] Received GOAWAY frame")
    {:stop, :goaway_received}
  end

  defp parse_settings(<<>>), do: %{}

  defp parse_settings(<<id::16, value::32, rest::binary>>) do
    setting =
      case id do
        @settings_header_table_size -> {:header_table_size, value}
        @settings_enable_push -> {:enable_push, value == 1}
        @settings_max_concurrent_streams -> {:max_concurrent_streams, value}
        @settings_initial_window_size -> {:initial_window_size, value}
        @settings_max_frame_size -> {:max_frame_size, value}
        @settings_max_header_list_size -> {:max_header_list_size, value}
        _ -> {:"unknown_#{id}", value}
      end

    {key, val} = setting
    Map.put(parse_settings(rest), key, val)
  end

  defp build_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, stream_id::32, payload::binary>>
  end

  # Handle async stream responses from spawned tasks
  defp handle_stream_response(state, stream_id, result) do
    case result do
      {:ok, %Response{} = response} ->
        # Success - encode and send HTTP/2 response
        # Return the updated state with new HPACK state
        send_http2_response(state, stream_id, response)

      {:error, {status_code, message}} ->
        # Error - send simple error response
        updated_hpack_state = send_simple_error_response(state, stream_id, status_code, message)
        %{state | send_hpack_state: updated_hpack_state}
    end
  end

  # Handle streaming headers - send HEADERS frame immediately
  defp handle_stream_headers(state, stream_id, headers) do
    headers_start = System.monotonic_time(:microsecond)

    # Get status from streaming_responses state
    status = get_in(state.streaming_responses, [stream_id, :status]) || 200

    # Build response headers (including pseudo-headers)
    # Use :no_store to keep HPACK dynamic table empty on the GenServer path.
    # The HPAXWriterAgent (used by H2StreamWriter) also uses :no_store, so both
    # paths produce frames decodable without shared dynamic table state.
    response_headers = [
      {:no_store, ":status", to_string(status)}
    ]

    # Filter and add regular headers
    filtered_headers =
      headers
      |> Enum.reject(fn {key, _value} ->
        String.downcase(key) in [
          "transfer-encoding",
          "connection",
          "keep-alive",
          "proxy-authenticate",
          "proxy-authorization",
          "trailer",
          "upgrade",
          "proxy-connection"
        ]
      end)
      |> Enum.map(fn {key, value} -> {:no_store, String.downcase(key), value} end)

    response_headers = response_headers ++ filtered_headers

    # Encode headers using HPACK
    encode_start = System.monotonic_time(:microsecond)

    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    encode_duration = System.monotonic_time(:microsecond) - encode_start

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    # No END_STREAM yet - data will follow
    send_start = System.monotonic_time(:microsecond)

    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)
    send_duration = System.monotonic_time(:microsecond) - send_start

    total_duration = System.monotonic_time(:microsecond) - headers_start

    # Emit streaming headers telemetry
    :telemetry.execute(
      [:reactive_proxy, :hot_path, :streaming_headers_send],
      %{total: total_duration, encode: encode_duration, send: send_duration},
      %{stream_id: stream_id, status: status, protocol: :http2}
    )

    Logger.debug("[HTTP/2] Sent HEADERS frame for stream #{stream_id} (status: #{status})")

    # Enable direct DATA streaming to bypass GenServer mailbox bottleneck
    # DATA frames will be written directly to socket from the upstream callback
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)

    H2DirectWriter.enable_direct_streaming(
      state.connection_id,
      stream_id,
      state.socket,
      state.socket_type,
      max_frame_size
    )

    # Update state with new HPACK state and mark headers sent
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    # Extract content-encoding for streaming decompression
    content_encoding = get_content_encoding_from_headers(headers)

    # Update response collector with content-encoding for streaming decompression
    updated_stream_data =
      stream_data
      |> Map.put(:headers_sent, true)
      |> Map.put(:bytes_sent, 0)
      |> maybe_update_collector_encoding(content_encoding)

    state
    |> Map.put(:send_hpack_state, new_send_hpack_state)
    |> Map.put(
      :streaming_responses,
      Map.put(state.streaming_responses, stream_id, updated_stream_data)
    )
  end

  defp get_content_encoding_from_headers(headers) do
    Enum.find_value(headers, nil, fn {key, value} ->
      if String.downcase(key) == "content-encoding" do
        String.downcase(to_string(value))
      end
    end)
  end

  defp maybe_update_collector_encoding(stream_data, nil), do: stream_data

  defp maybe_update_collector_encoding(stream_data, content_encoding) do
    case Map.get(stream_data, :response_collector) do
      nil ->
        stream_data

      collector ->
        updated_collector =
          ReactiveProxy.StreamingBodyCollector.set_content_encoding(collector, content_encoding)

        Map.put(stream_data, :response_collector, updated_collector)
    end
  end

  # Handle body chunk for recording only (socket write already done via direct write)
  # This is a lightweight handler that bypasses socket operations
  defp handle_body_chunk_for_recording(state, stream_id, chunk) do
    chunk_size = byte_size(chunk)

    # Add chunk to response collector if present
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      if Map.has_key?(stream_data, :response_collector) do
        case ReactiveProxy.StreamingBodyCollector.add_chunk(stream_data.response_collector, chunk) do
          {:ok, updated_collector} ->
            Map.put(stream_data, :response_collector, updated_collector)

          {:stop_collecting, _reason, collector_with_partial} ->
            Logger.debug("[HTTP/2] Response collector stopped for stream #{stream_id}")
            Map.put(stream_data, :response_collector, collector_with_partial)
        end
      else
        stream_data
      end

    # Update bytes sent counter
    current_bytes = Map.get(updated_stream_data, :bytes_sent, 0)
    updated_stream_data = Map.put(updated_stream_data, :bytes_sent, current_bytes + chunk_size)

    %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }
  end

  # Handle streaming data - send DATA frame immediately and capture body
  defp handle_stream_data(state, stream_id, chunk) do
    send_start = System.monotonic_time(:microsecond)
    chunk_size = byte_size(chunk)

    # Send DATA frame without END_STREAM flag (more data may follow)
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)

    # If chunk is larger than max_frame_size, need to split it
    if chunk_size <= max_frame_size do
      # Fits in one frame
      data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
      socket_send(state, data_frame)
    else
      # Need to split into multiple frames
      send_data_chunks_no_end_stream(state, stream_id, chunk, max_frame_size, 0)
    end

    send_duration = System.monotonic_time(:microsecond) - send_start

    # Emit streaming data telemetry
    :telemetry.execute(
      [:reactive_proxy, :hot_path, :streaming_data_send],
      %{duration: send_duration, chunk_size: chunk_size},
      %{stream_id: stream_id, protocol: :http2}
    )

    # Add chunk to response collector if present
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    updated_stream_data =
      if Map.has_key?(stream_data, :response_collector) do
        case ReactiveProxy.StreamingBodyCollector.add_chunk(stream_data.response_collector, chunk) do
          {:ok, updated_collector} ->
            Map.put(stream_data, :response_collector, updated_collector)

          {:stop_collecting, _reason, collector_with_partial} ->
            Logger.debug("[HTTP/2] Response collector stopped for stream #{stream_id}")
            Map.put(stream_data, :response_collector, collector_with_partial)
        end
      else
        stream_data
      end

    # Update bytes sent counter
    current_bytes = Map.get(updated_stream_data, :bytes_sent, 0)

    updated_stream_data =
      Map.put(updated_stream_data, :bytes_sent, current_bytes + byte_size(chunk))

    %{
      state
      | streaming_responses: Map.put(state.streaming_responses, stream_id, updated_stream_data)
    }
  end

  # Send DATA chunks without END_STREAM flag
  defp send_data_chunks_no_end_stream(state, stream_id, data, max_frame_size, offset)
       when offset + max_frame_size >= byte_size(data) do
    # Last chunk, but still no END_STREAM (will be sent in handle_stream_complete)
    remaining = byte_size(data) - offset
    chunk = binary_part(data, offset, remaining)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)
  end

  defp send_data_chunks_no_end_stream(state, stream_id, data, max_frame_size, offset) do
    # Send one chunk and continue
    chunk = binary_part(data, offset, max_frame_size)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)

    send_data_chunks_no_end_stream(
      state,
      stream_id,
      data,
      max_frame_size,
      offset + max_frame_size
    )
  end

  # Handle stream completion - send final DATA frame with END_STREAM
  defp handle_stream_complete(state, stream_id, result) do
    # IMPORTANT: Get stream_data and immediately delete it from state to prevent
    # race condition where stream ID gets reused before we finish recording
    stream_data = Map.get(state.streaming_responses, stream_id, %{})

    # Clean up direct streaming ETS entry
    H2DirectWriter.disable_direct_streaming(state.connection_id, stream_id)

    # Get stream info before deletion for stats tracking
    stream = Map.get(state.streams, stream_id)

    # Release stream budget slot — guard against double-release if RST_STREAM already fired
    case stream do
      %{budget_tenant_id: tid} when tid != nil -> StreamBudget.release_stream(tid)
      _ -> :ok
    end

    # Update inbound connection stats
    response_bytes = Map.get(stream_data, :bytes_sent, 0)
    request_bytes = if stream, do: stream.total_received, else: 0

    # Clean up streams, streaming_responses, and active_writers to free the stream slot
    # This is essential for max_concurrent_streams enforcement
    state_with_deleted_stream = %{
      state
      | streams: Map.delete(state.streams, stream_id),
        streaming_responses: Map.delete(state.streaming_responses, stream_id),
        active_writers: Map.delete(state.active_writers, stream_id),
        request_count: state.request_count + 1,
        bytes_sent: state.bytes_sent + response_bytes,
        bytes_received: state.bytes_received + request_bytes
    }

    case result do
      {:ok, response} ->
        handle_successful_stream_complete(
          state_with_deleted_stream,
          stream_id,
          stream_data,
          response
        )

      {:error, {status_code, message}} ->
        handle_failed_stream_complete(
          state_with_deleted_stream,
          stream_id,
          stream_data,
          status_code,
          message
        )
    end
  end

  # Batch-drain pending completion messages from the mailbox.
  # After processing one completion, immediately process any others that arrived
  # rather than re-entering the GenServer loop for each. This reduces queue delay
  # under burst load (e.g., 10-20 completions processed in one pass).
  # Capped at max_drain_per_pass() to leave room for PING, WINDOW_UPDATE, etc.
  # At 64 there is a narrow margin for scenarios beyond ~60 concurrent streams;
  # revisit alongside max_concurrent_streams if concurrency grows significantly.
  defp max_drain_per_pass, do: Defaults.http2_handler_max_drain_per_pass()

  defp drain_pending_completions(state),
    do: drain_pending_completions(state, state.max_drain_per_pass)

  defp drain_pending_completions(state, 0), do: state

  defp drain_pending_completions(state, remaining) do
    receive do
      {:stream_writer_complete, stream_id, result, task_complete_time, writer_result} ->
        handler_receive_time = System.monotonic_time(:microsecond)
        queue_delay = handler_receive_time - task_complete_time

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :h2_message_queue_delay],
          %{delay: queue_delay},
          %{
            stream_id: stream_id,
            message_type: :stream_writer_complete_drained,
            protocol: :http2
          }
        )

        state =
          handle_stream_complete_direct(
            state,
            stream_id,
            result,
            Map.put(writer_result, :response_sent_at, task_complete_time)
          )

        drain_pending_completions(state, remaining - 1)

      {:stream_complete_direct, stream_id, result, task_complete_time, task_metadata} ->
        handler_receive_time = System.monotonic_time(:microsecond)
        queue_delay = handler_receive_time - task_complete_time

        :telemetry.execute(
          [:reactive_proxy, :hot_path, :h2_message_queue_delay],
          %{delay: queue_delay},
          %{
            stream_id: stream_id,
            message_type: :stream_complete_direct_drained,
            protocol: :http2
          }
        )

        state =
          handle_stream_complete_direct(
            state,
            stream_id,
            result,
            Map.put(task_metadata, :response_sent_at, task_complete_time)
          )

        drain_pending_completions(state, remaining - 1)
    after
      0 -> state
    end
  end

  # Handle direct-write stream completion (END_STREAM already sent by task)
  # Only does cleanup and recording - no socket writes needed
  defp handle_stream_complete_direct(state, stream_id, result, task_metadata) do
    complete_start = System.monotonic_time(:microsecond)

    # Get stream info for authority (for telemetry)
    stream = Map.get(state.streams, stream_id)

    # Pass raw collector to the recording Task (finalize runs there, not in GenServer)
    # Build stream_data from task_metadata (since we didn't track it in GenServer)
    stream_data = %{
      prepared_request: task_metadata.prepared_request,
      request_start_time: task_metadata.request_start_time,
      process_start_time: task_metadata.process_start_time,
      response_sent_at: task_metadata[:response_sent_at],
      bytes_sent: task_metadata.bytes_sent,
      authority: if(stream, do: stream.authority, else: "unknown"),
      tenant_id: task_metadata[:tenant_id],
      response_collector: task_metadata[:response_collector],
      response_headers: task_metadata[:response_headers]
    }

    # Update inbound connection stats (bytes_sent = response bytes to client)
    response_bytes = task_metadata[:bytes_sent] || 0
    # bytes_received = request body bytes from client (tracked per-stream via DATA frames)
    request_bytes = if stream, do: stream.total_received, else: 0

    # Release stream budget slot — guard against double-release if RST_STREAM already fired
    case state.streams[stream_id] do
      %{budget_tenant_id: tid} when tid != nil -> StreamBudget.release_stream(tid)
      _ -> :ok
    end

    # Clean up stream state (ETS entry already cleaned by H2DirectWriter.write_end_stream)
    state_with_deleted_stream = %{
      state
      | streams: Map.delete(state.streams, stream_id),
        streaming_responses: Map.delete(state.streaming_responses, stream_id),
        active_writers: Map.delete(state.active_writers, stream_id),
        request_count: state.request_count + 1,
        bytes_sent: state.bytes_sent + response_bytes,
        bytes_received: state.bytes_received + request_bytes
    }

    # Extract tenant_id for telemetry
    tenant_id = task_metadata[:tenant_id]
    authority = stream_data.authority

    case result do
      {:ok, response} ->
        # Emit request_complete telemetry
        emit_request_complete_telemetry(stream_data, response.status)

        Logger.debug(
          "[HTTP/2] Stream #{stream_id} completed (direct), #{task_metadata.bytes_sent} bytes sent"
        )

        # Record exchange (async) with body capture result
        record_start = System.monotonic_time(:microsecond)
        maybe_record_direct_exchange(stream_data, response, stream_id)
        record_duration = System.monotonic_time(:microsecond) - record_start

        total_duration = System.monotonic_time(:microsecond) - complete_start

        # Emit response_send telemetry for direct writes (for metrics consistency)
        :telemetry.execute(
          [:reactive_proxy, :hot_path, :response_send],
          %{duration: total_duration, body_size: task_metadata.bytes_sent},
          %{
            host: authority,
            port: 443,
            status: response.status,
            protocol: :http2,
            tenant_id: tenant_id
          }
        )

        # Emit response_processing telemetry for direct writes
        :telemetry.execute(
          [:reactive_proxy, :hot_path, :response_processing],
          %{total: total_duration, body_capture: 0, spy_eval: 0, record_async: record_duration},
          %{protocol: :http2, status: response.status, tenant_id: tenant_id}
        )

        # Emit stream completion telemetry
        :telemetry.execute(
          [:reactive_proxy, :hot_path, :streaming_complete],
          %{
            total: total_duration,
            send: 0,
            record: record_duration,
            bytes_sent: task_metadata.bytes_sent
          },
          %{
            stream_id: stream_id,
            status: response.status,
            protocol: :http2,
            success: true,
            direct_write: true,
            tenant_id: tenant_id
          }
        )

        state_with_deleted_stream

      {:error, {status_code, message}} ->
        # For direct-write errors, we may need to send an error response
        # if headers weren't written yet
        if task_metadata.headers_written do
          # Headers already sent (either because we streamed real upstream
          # data and the upstream errored mid-stream, or because the writer
          # synthesized a 5xx response via write_error_response). Either way
          # we should NOT send another error response — but we still need to
          # record the exchange so the client's request is observable.
          Logger.warning(
            "[HTTP/2] Stream #{stream_id} failed after headers sent: #{status_code} - #{message}"
          )

          maybe_record_failed_exchange(stream_data, status_code, message, stream_id)
          emit_request_complete_telemetry(stream_data, status_code)
          state_with_deleted_stream
        else
          # Headers not sent - can still send error response via GenServer
          handle_failed_stream_complete(
            state_with_deleted_stream,
            stream_id,
            stream_data,
            status_code,
            message
          )

          total_duration = System.monotonic_time(:microsecond) - complete_start

          # Emit response_send telemetry for error cases
          :telemetry.execute(
            [:reactive_proxy, :hot_path, :response_send],
            %{duration: total_duration, body_size: task_metadata.bytes_sent},
            %{
              host: authority,
              port: 443,
              status: status_code,
              protocol: :http2,
              tenant_id: tenant_id
            }
          )

          # Emit response_processing telemetry for error cases
          :telemetry.execute(
            [:reactive_proxy, :hot_path, :response_processing],
            %{total: total_duration, body_capture: 0, spy_eval: 0, record_async: 0},
            %{protocol: :http2, status: status_code, tenant_id: tenant_id}
          )

          emit_request_complete_telemetry(stream_data, status_code)
          state_with_deleted_stream
        end
    end
  end

  # Record exchange for direct-write path with body capture support
  defp maybe_record_direct_exchange(
         %{prepared_request: prepared_request} = stream_data,
         response,
         stream_id
       )
       when not is_nil(prepared_request) do
    outbound_time = calculate_stream_response_time(stream_data)
    full_response_time = compute_response_time_us(stream_data)
    proxy_overhead_us = compute_proxy_overhead_us(full_response_time, outbound_time)

    prepared_request_with_timing =
      prepared_request
      |> Map.put(:proxy_overhead_us, proxy_overhead_us)
      |> Map.put(:response_time_us, full_response_time)

    # Add raw collector to response (finalize happens in the async recording Task)
    response_with_body =
      case stream_data[:response_collector] do
        nil ->
          response

        collector ->
          Map.put(response, :response_collector, collector)
      end

    HttpExchangeRecorder.record_exchange_async(
      prepared_request_with_timing,
      response_with_body,
      outbound_time,
      0
    )

    emit_proxy_overhead_telemetry(stream_data, proxy_overhead_us)
    Logger.debug("[HTTP/2] Stream #{stream_id} exchange recorded (direct)")
  end

  defp maybe_record_direct_exchange(_stream_data, _response, _stream_id), do: :ok

  defp handle_successful_stream_complete(state, stream_id, stream_data, response) do
    complete_start = System.monotonic_time(:microsecond)

    # Send final empty DATA frame with END_STREAM
    send_start = System.monotonic_time(:microsecond)
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, "")
    socket_send(state, data_frame)
    send_duration = System.monotonic_time(:microsecond) - send_start

    # Emit request_complete telemetry after response is fully sent
    emit_request_complete_telemetry(stream_data, response.status)

    total_bytes = Map.get(stream_data, :bytes_sent, 0)
    Logger.debug("[HTTP/2] Stream #{stream_id} completed successfully, #{total_bytes} bytes sent")

    # Record exchange (async)
    record_start = System.monotonic_time(:microsecond)
    maybe_record_successful_exchange(stream_data, response, stream_id)
    record_duration = System.monotonic_time(:microsecond) - record_start

    total_duration = System.monotonic_time(:microsecond) - complete_start

    # Emit stream completion telemetry
    :telemetry.execute(
      [:reactive_proxy, :hot_path, :streaming_complete],
      %{
        total: total_duration,
        send: send_duration,
        record: record_duration,
        bytes_sent: total_bytes
      },
      %{stream_id: stream_id, status: response.status, protocol: :http2, success: true}
    )

    state
  end

  defp maybe_record_successful_exchange(
         %{prepared_request: prepared_request} = stream_data,
         response,
         stream_id
       ) do
    outbound_time = calculate_stream_response_time(stream_data)
    full_response_time = compute_response_time_us(stream_data)
    proxy_overhead_us = compute_proxy_overhead_us(full_response_time, outbound_time)

    prepared_request_with_timing =
      prepared_request
      |> Map.put(:proxy_overhead_us, proxy_overhead_us)
      |> Map.put(:response_time_us, full_response_time)

    # Pass raw collector to the async recording Task (finalize happens there, not in GenServer)
    response_with_collector =
      case Map.get(stream_data, :response_collector) do
        nil -> response
        collector -> Map.put(response, :response_collector, collector)
      end

    HttpExchangeRecorder.record_exchange_async(
      prepared_request_with_timing,
      response_with_collector,
      outbound_time,
      0
    )

    emit_proxy_overhead_telemetry(stream_data, proxy_overhead_us)
    Logger.debug("[HTTP/2] Stream #{stream_id} exchange recorded")
  end

  defp maybe_record_successful_exchange(_stream_data, _response, _stream_id), do: :ok

  defp calculate_stream_response_time(%{request_start_time: start_time})
       when not is_nil(start_time) do
    System.monotonic_time(:microsecond) - start_time
  end

  defp calculate_stream_response_time(_stream_data), do: nil

  # Compute full proxy time in microseconds.
  # Uses response_sent_at (writer completion time) to avoid GenServer mailbox delay.
  defp compute_response_time_us(stream_data) do
    case Map.get(stream_data, :process_start_time) do
      nil ->
        nil

      process_start_time_us ->
        end_time_us =
          Map.get(stream_data, :response_sent_at) || System.monotonic_time(:microsecond)

        end_time_us - process_start_time_us
    end
  end

  # Compute proxy overhead in microseconds.
  defp compute_proxy_overhead_us(response_time_us, outbound_time_us)
       when is_integer(response_time_us) and is_integer(outbound_time_us) do
    max(response_time_us - outbound_time_us, 0)
  end

  defp compute_proxy_overhead_us(_, _), do: nil

  defp emit_proxy_overhead_telemetry(_stream_data, nil), do: :ok

  defp emit_proxy_overhead_telemetry(stream_data, proxy_overhead_us) do
    tenant_id = Map.get(stream_data, :tenant_id)

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :proxy_overhead],
      %{duration: proxy_overhead_us},
      %{tenant_id: tenant_id, protocol: :http2}
    )
  end

  # Emit request_complete telemetry for HTTP/2 streams (measures from process_start_time)
  defp emit_request_complete_telemetry(%{process_start_time: start_time} = stream_data, status)
       when not is_nil(start_time) do
    complete_duration = System.monotonic_time(:microsecond) - start_time
    authority = Map.get(stream_data, :authority, "unknown")

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :request_complete],
      %{duration: complete_duration},
      %{host: authority, port: 443, status: status, protocol: :http2}
    )
  end

  defp emit_request_complete_telemetry(_stream_data, _status), do: :ok

  defp handle_failed_stream_complete(state, stream_id, stream_data, status_code, message) do
    headers_sent? = Map.get(stream_data, :headers_sent)

    if headers_sent? do
      Logger.error("[HTTP/2] Stream #{stream_id} failed after headers sent: #{message}")
      send_rst_stream(state, stream_id, 0x02)
      # Emit telemetry after RST_STREAM sent
      emit_request_complete_telemetry(stream_data, status_code)
      state
    else
      handle_failed_stream_before_headers(state, stream_id, stream_data, status_code, message)
    end
  end

  defp handle_failed_stream_before_headers(state, stream_id, stream_data, status_code, message) do
    # Use warning for timeouts since they're expected under high load
    log_level = if message == "pool_checkout_timeout", do: :warning, else: :error
    Logger.log(log_level, "[HTTP/2] Stream #{stream_id} failed before headers sent: #{message}")
    updated_hpack_state = send_simple_error_response(state, stream_id, status_code, message)
    # Emit telemetry after error response sent
    emit_request_complete_telemetry(stream_data, status_code)
    maybe_record_failed_exchange(stream_data, status_code, message, stream_id)
    %{state | send_hpack_state: updated_hpack_state}
  end

  defp maybe_record_failed_exchange(
         %{prepared_request: prepared_request} = stream_data,
         status_code,
         message,
         stream_id
       ) do
    response_time = calculate_stream_response_time(stream_data)

    HttpExchangeRecorder.record_failed_exchange_async(
      prepared_request,
      message,
      response_time,
      status_code,
      message,
      "text/plain"
    )

    Logger.debug("[HTTP/2] Stream #{stream_id} failed exchange recorded")
  end

  defp maybe_record_failed_exchange(_stream_data, _status_code, _message, _stream_id), do: :ok

  # Send RST_STREAM frame
  defp send_rst_stream(state, stream_id, error_code) do
    payload = <<error_code::32>>
    frame = build_frame(@frame_type_rst_stream, 0x00, stream_id, payload)
    socket_send(state, frame)
    Logger.debug("[HTTP/2] Sent RST_STREAM for stream #{stream_id}, error: #{error_code}")
  end

  # Send WINDOW_UPDATE frame to replenish flow control window
  # RFC 7540 Section 6.9: The payload is 4 bytes containing the window size increment
  defp send_window_update(state, stream_id, window_increment) when window_increment > 0 do
    payload = <<window_increment::32>>
    frame = build_frame(@frame_type_window_update, 0x00, stream_id, payload)
    socket_send(state, frame)

    if stream_id == 0 do
      Logger.debug("[HTTP/2] Sent connection WINDOW_UPDATE: +#{window_increment} bytes")
    else
      Logger.debug("[HTTP/2] Sent stream #{stream_id} WINDOW_UPDATE: +#{window_increment} bytes")
    end
  end

  defp send_window_update(_state, _stream_id, _window_increment), do: :ok

  # Defer shutdown if there are active writers that need to finish recording exchanges.
  # Without this, closing the connection would drop pending :stream_writer_complete messages,
  # causing exchanges to not be recorded in the database.
  defp maybe_defer_shutdown(%{shutdown_timer: timer} = state, _reason)
       when not is_nil(timer) do
    # Already deferred, ignore duplicate close notification
    {:noreply, state}
  end

  defp maybe_defer_shutdown(state, reason) do
    if map_size(state.active_writers) > 0 do
      Logger.debug(
        "[HTTP/2] Deferring shutdown - #{map_size(state.active_writers)} writers still active"
      )

      timer = Process.send_after(self(), :deferred_shutdown_timeout, 5_000)
      {:noreply, %{state | closing: true, shutdown_timer: timer}}
    else
      {:stop, reason, state}
    end
  end

  defp send_goaway(state, error_code, debug_data) when is_binary(debug_data) do
    # Default behaviour for protocol errors / connection close: last_stream_id=0
    # tells the client we may not have processed anything.
    send_goaway(state, error_code, debug_data, 0)
  end

  defp send_goaway(state, error_code, debug_data, last_stream_id)
       when is_binary(debug_data) and is_integer(last_stream_id) do
    payload = <<last_stream_id::32, error_code::32, debug_data::binary>>
    frame = build_frame(@frame_type_goaway, 0x00, 0, payload)
    socket_send(state, frame)

    Logger.debug(
      "[HTTP/2] Sent GOAWAY with error #{error_code}, last_stream_id #{last_stream_id}: #{debug_data}"
    )
  end

  # Process the initial request from h2c upgrade as stream 1
  # Per RFC 7540 Section 3.2, the HTTP/1.1 request becomes stream 1
  defp process_h2c_initial_request(state) do
    request = state.initial_request
    Logger.info("[h2c] Processing initial request as stream 1")

    # Extract request details from HTTP/1.1 format
    method = Map.get(request, :method, "GET")
    headers = Map.get(request, :headers, [])
    body = Map.get(request, :body, "")

    # Get host and path from request
    {authority, path, scheme} = extract_h2c_request_info(request, headers)

    # Convert headers to list format if needed
    headers_list =
      case headers do
        h when is_list(h) -> h
        h when is_map(h) -> Map.to_list(h)
      end

    # Keep original headers for recording (including h2c upgrade headers)
    # The hop-by-hop headers will be filtered when making the upstream request
    # This preserves Upgrade: h2c, Connection, HTTP2-Settings in the recorded exchange

    # Create stream 1 with the request data (keep all headers for recording)
    stream = %Stream{
      id: 1,
      state: :half_closed_remote,
      method: method,
      path: path,
      authority: authority,
      scheme: scheme,
      headers: headers_list,
      request_body: if(body != "", do: [body], else: [])
    }

    # Add stream to state and process
    new_state = %{
      state
      | streams: Map.put(state.streams, 1, stream),
        initial_request: nil
    }

    Logger.info("[h2c] Stream 1: #{method} #{scheme}://#{authority}#{path}")

    # Process the request asynchronously
    process_http2_request_async(new_state, stream)
  end

  # Extract authority, path, and scheme from h2c upgrade request
  defp extract_h2c_request_info(request, headers) do
    # Get Host header
    host =
      case headers do
        h when is_list(h) ->
          Enum.find_value(h, "localhost", fn {k, v} ->
            if String.downcase(to_string(k)) == "host", do: v
          end)

        h when is_map(h) ->
          Map.get(h, "host") || Map.get(h, "Host") || "localhost"
      end

    # Get path from URI
    path =
      case Map.get(request, :uri) do
        {:abs_path, p} -> p
        {:absoluteURI, _scheme, _host, _port, p} -> p
        p when is_binary(p) -> p
        _ -> "/"
      end

    # h2c is cleartext HTTP/2, so scheme is http
    {"#{host}", path, "http"}
  end

  # Spawn an async task to process the HTTP/2 request
  # This allows multiple streams to be processed concurrently
  #
  # Uses H2StreamWriter for direct socket writes - no ETS, simple message passing.
  # The writer handles the complete response lifecycle: HEADERS, DATA frames, END_STREAM.
  # Only a single :stream_writer_complete message goes to GenServer for cleanup/recording.
  defp process_http2_request_async(state, stream) do
    parent_pid = self()
    client_ip = state.client_ip
    connection_id = state.connection_id
    socket = state.socket
    socket_type = state.socket_type
    user_id = state.user_id
    auth_info = state.auth_info
    use_stream_writer = HPAXWriterAgent.exists?(connection_id)
    tenant_id = Map.get(auth_info, :tenant_id)

    if use_stream_writer do
      process_http2_request_with_writer(
        parent_pid,
        client_ip,
        connection_id,
        socket,
        socket_type,
        user_id,
        auth_info,
        tenant_id,
        stream,
        state
      )
    else
      # Fallback to GenServer path (when HPAXWriterAgent not available)
      process_http2_request_with_genserver(
        parent_pid,
        client_ip,
        connection_id,
        socket,
        socket_type,
        user_id,
        auth_info,
        stream
      )

      state
    end
  end

  # Writer handles all socket writes; Task just forwards messages.
  # Creates the writer synchronously in the handler's process to ensure it's
  # registered in active_writers BEFORE any WINDOW_UPDATE frames can arrive.
  defp process_http2_request_with_writer(
         parent_pid,
         client_ip,
         connection_id,
         socket,
         socket_type,
         user_id,
         auth_info,
         tenant_id,
         stream,
         state
       ) do
    # Get tenant's decompression setting and file storage domains
    decompression_enabled =
      ReactiveProxy.Settings.get_enable_response_decompression(tenant_id)

    save_large_payload_domains =
      ReactiveProxy.Settings.get_save_large_payload_to_file_domains(tenant_id)

    outbound_window = state.outbound_window
    peer_initial_window_size = Map.get(state.peer_settings, :initial_window_size, 65_535)

    # Create writer synchronously so it's registered BEFORE any data flows.
    # This prevents the race where WINDOW_UPDATEs arrive before registration.
    {:ok, writer_pid} =
      H2StreamWriter.start_link(
        parent_pid: parent_pid,
        connection_id: connection_id,
        stream_id: stream.id,
        socket: socket,
        socket_type: socket_type,
        tenant_id: tenant_id,
        decompression_enabled: decompression_enabled,
        process_start_time: stream.process_start_time,
        request_host: stream.authority,
        save_large_payload_domains: save_large_payload_domains,
        outbound_window: outbound_window,
        stream_window: peer_initial_window_size
      )

    # Register writer immediately in handler state (synchronous, no race)
    state = %{state | active_writers: Map.put(state.active_writers, stream.id, writer_pid)}

    Task.start(fn ->
      Logger.debug(
        "[HTTP/2 Task] Started task for stream #{stream.id} to #{stream.authority} (stream writer)"
      )

      # Wrap entire task body in try/catch to guarantee the writer is ALWAYS notified.
      # Without this, a crash (e.g., pool supervisor dead) orphans the writer and the
      # HTTP/2 stream hangs until the client's 60s deadline expires.
      result =
        try do
          # Simple callback - just forward to writer
          stream_callback = H2StreamWriter.build_callback(writer_pid)

          # Make upstream request - callback handles all writes for HTTP/2 streaming
          # Pass handler PID for h2c connections (auth_info empty) so auth_established is sent early
          h2c_handler = if auth_info == %{}, do: parent_pid

          result =
            process_http2_request_sync(
              client_ip,
              stream,
              stream_callback,
              user_id,
              auth_info,
              h2c_handler
            )

          Logger.debug(
            "[HTTP/2 Task] Completed task for stream #{stream.id}, result: #{elem(result, 0)}"
          )

          result
        rescue
          e ->
            Logger.error(
              "[HTTP/2 Task] Task crashed for stream #{stream.id}: #{Exception.format(:error, e, __STACKTRACE__)}"
            )

            {:error, Exception.message(e)}
        catch
          :exit, reason ->
            Logger.error("[HTTP/2 Task] Task exited for stream #{stream.id}: #{inspect(reason)}")

            {:error, reason}
        end

      # Best-effort: notify handler of upstream's max_concurrent_streams.
      # Outside try block so a failure here doesn't mask a successful request.
      # For h2c (cleartext HTTP/2), tenant_id may be nil at connection init —
      # resolve from client_ip since per-stream auth has already happened.
      if match?({:ok, _}, result) do
        effective_tenant_id = tenant_id || resolve_tenant_id(client_ip)

        notify_upstream_max_streams(
          parent_pid,
          effective_tenant_id,
          stream.authority,
          stream.scheme
        )
      end

      # Signal writer to finish — ALWAYS executes, even after crash
      send(writer_pid, {:upstream, {:done, result}})
    end)

    state
  end

  # Fallback GenServer path (when HPAXWriterAgent not available)
  # This path is rarely used - mainly for edge cases during connection init
  defp process_http2_request_with_genserver(
         parent_pid,
         client_ip,
         connection_id,
         _socket,
         _socket_type,
         user_id,
         auth_info,
         stream
       ) do
    callback_ctx = %{
      parent_pid: parent_pid,
      connection_id: connection_id,
      stream_id: stream.id,
      process_start_time: stream.process_start_time
    }

    tenant_id = Map.get(auth_info, :tenant_id)

    Task.start(fn ->
      Logger.debug(
        "[HTTP/2 Task] Started task for stream #{stream.id} to #{stream.authority} (genserver)"
      )

      stream_callback = build_genserver_callback(callback_ctx)
      # Pass handler PID for h2c connections (auth_info empty) so auth_established is sent early
      h2c_handler = if auth_info == %{}, do: parent_pid

      result =
        process_http2_request_sync(
          client_ip,
          stream,
          stream_callback,
          user_id,
          auth_info,
          h2c_handler
        )

      task_complete_time = System.monotonic_time(:microsecond)

      Logger.debug(
        "[HTTP/2 Task] Completed task for stream #{stream.id}, result: #{elem(result, 0)}"
      )

      # After successful request, notify handler of upstream's max_concurrent_streams.
      # For h2c (cleartext HTTP/2), tenant_id may be nil — resolve from client_ip.
      if match?({:ok, _}, result) do
        effective_tenant_id = tenant_id || resolve_tenant_id(client_ip)

        notify_upstream_max_streams(
          parent_pid,
          effective_tenant_id,
          stream.authority,
          stream.scheme
        )
      end

      handle_task_completion(:genserver, callback_ctx, result, task_complete_time, stream)
    end)
  end

  # Fallback callback for GenServer path - sends messages through GenServer mailbox
  defp build_genserver_callback(ctx) do
    fn
      {:status, status} ->
        send_time = System.monotonic_time(:microsecond)
        send(ctx.parent_pid, {:stream_status, ctx.stream_id, status, send_time})

      {:headers, headers} ->
        send_time = System.monotonic_time(:microsecond)
        send(ctx.parent_pid, {:stream_headers, ctx.stream_id, headers, send_time})

      {:data, chunk} ->
        handle_genserver_data_write(ctx, chunk)

      {:recording_info, prepared_request, request_start_time} ->
        send(
          ctx.parent_pid,
          {:stream_recording_info, ctx.stream_id, prepared_request, request_start_time,
           ctx.process_start_time}
        )
    end
  end

  defp handle_genserver_data_write(ctx, chunk) do
    current = H2DirectWriter.get_task_state(ctx.connection_id, ctx.stream_id) || %{}

    # Skip writing if we already know the connection is closed/errored
    if current[:direct_write_error] do
      :ok
    else
      # Try direct write to socket
      case H2DirectWriter.try_direct_write(ctx.connection_id, ctx.stream_id, chunk) do
        {:ok, :direct} ->
          # Written directly to socket
          send(ctx.parent_pid, {:stream_body_chunk, ctx.stream_id, chunk})

        {:ok, :queued} ->
          # Direct streaming not enabled, send through GenServer
          send_time = System.monotonic_time(:microsecond)
          send(ctx.parent_pid, {:stream_data, ctx.stream_id, chunk, send_time})

        {:error, reason} ->
          Logger.error(
            "[HTTP/2] Direct write failed for stream #{ctx.stream_id}: #{inspect(reason)}"
          )

          # Store the error to prevent future write attempts from logging
          H2DirectWriter.update_task_state(ctx.connection_id, ctx.stream_id, %{
            direct_write_error: reason
          })
      end
    end
  end

  # Only GenServer path remains - H2StreamWriter handles the direct write path
  defp handle_task_completion(:genserver, ctx, result, task_complete_time, _stream) do
    send(ctx.parent_pid, {:stream_complete, ctx.stream_id, result, task_complete_time})
  end

  # Resolve tenant_id from client_ip via IP-based authentication (fast ETS lookup).
  # Used for h2c flows where tenant_id is nil at connection init but per-stream auth succeeds.
  defp resolve_tenant_id(client_ip) when is_binary(client_ip) or is_tuple(client_ip) do
    case Authenticator.authenticate([], client_ip) do
      {:ok, _user_id, %{tenant_id: tenant_id}} -> tenant_id
      _ -> nil
    end
  end

  defp resolve_tenant_id(_), do: nil

  # Query upstream capacity and notify the handler for dynamic max_concurrent_streams mirroring.
  # For HTTP/2 outbound: reads the minimum max_streams across all pool indices from ETS.
  # For HTTP/1 outbound: uses the tenant's http1_pool_size as the effective stream limit.
  defp notify_upstream_max_streams(handler_pid, tenant_id, authority, scheme)
       when is_binary(authority) do
    {host, port} = parse_authority(authority, scheme)

    case min_upstream_max_streams(tenant_id, host, port) do
      {:ok, max_streams} ->
        send(handler_pid, {:upstream_max_streams, host, port, max_streams})

      :not_found ->
        # No HTTP/2 pool — check if outbound is HTTP/1 and mirror pool size
        notify_http1_pool_limit(handler_pid, tenant_id, host, port)
    end
  end

  defp notify_upstream_max_streams(_handler_pid, _tenant_id, _authority, _scheme), do: :ok

  # Find the minimum max_streams across all HTTP/2 pool indices for a tenant/host/port.
  # Scans registered pools from ETS to handle sparse indices (pools 0,2,5 etc).
  # Returns {:ok, min_max_streams} or :not_found if no pools have capacity data.
  @pool_registry :mint_tenant_pool_registry

  defp min_upstream_max_streams(tenant_id, host, port) do
    pool_entries = :ets.match_object(@pool_registry, {{tenant_id, host, port, :http2, :_}, :_})

    pool_entries
    |> Enum.reduce(:not_found, fn {_key, pool_name}, acc ->
      case MintHttp2Pool.get_capacity_cached(pool_name) do
        {:ok, _open, max_streams} when is_integer(max_streams) and max_streams > 0 ->
          case acc do
            :not_found -> {:ok, max_streams}
            {:ok, current_min} -> {:ok, min(current_min, max_streams)}
          end

        _ ->
          acc
      end
    end)
  end

  # For HTTP/1 outbound, the effective concurrency per host is the pool size.
  # Mirror this back to the inbound HTTP/2 client as max_concurrent_streams.
  defp notify_http1_pool_limit(handler_pid, tenant_id, host, port) do
    settings = ReactiveProxy.SettingsCache.get_settings(tenant_id)

    if Map.get(settings, :outbound_protocol_preference) == :http1 do
      pool_size = ReactiveProxy.Settings.get_pool_setting(tenant_id, :http1_pool_size)
      send(handler_pid, {:upstream_max_streams, host, port, pool_size})
    end
  end

  # Parse "host:port" authority into {host, port}, using scheme-based default port.
  # Handles IPv6 bracket notation (e.g., "[::1]:8080").
  defp parse_authority("[" <> rest, scheme) do
    # IPv6 bracket notation: [::1]:port or [::1]
    case String.split(rest, "]", parts: 2) do
      [ipv6, ":" <> port_str] -> {ipv6, parse_port(port_str, scheme)}
      [ipv6, _] -> {ipv6, default_port_for_scheme(scheme)}
      _ -> {"[" <> rest, default_port_for_scheme(scheme)}
    end
  end

  defp parse_authority(authority, scheme) do
    case String.split(authority, ":", parts: 2) do
      [host, port_str] -> {host, parse_port(port_str, scheme)}
      [host] -> {host, default_port_for_scheme(scheme)}
    end
  end

  defp parse_port(port_str, scheme) do
    case Integer.parse(port_str) do
      {port, ""} -> port
      _ -> default_port_for_scheme(scheme)
    end
  end

  defp default_port_for_scheme("https"), do: 443
  defp default_port_for_scheme(_), do: 80

  # Helper functions for process_http2_request_sync complexity reduction

  # Build full URL from stream data
  defp build_full_url(stream) do
    if String.starts_with?(stream.path, "http://") || String.starts_with?(stream.path, "https://") do
      stream.path
    else
      "#{stream.scheme}://#{stream.authority}#{stream.path}"
    end
  end

  # Extract URI path from stream (handling full URLs)
  defp extract_uri_path(stream) do
    if String.starts_with?(stream.path, "http://") || String.starts_with?(stream.path, "https://") do
      case URI.parse(stream.path) do
        %URI{path: path, query: query} when is_binary(path) ->
          if query, do: "#{path}?#{query}", else: path

        _ ->
          "/"
      end
    else
      stream.path
    end
  end

  # Convert HTTP/2 headers to map, merging cookies and adding Host
  defp build_headers_map(stream) do
    headers_map =
      stream.headers
      |> Enum.reduce(%{}, fn {key, value}, acc ->
        lower_key = String.downcase(key)

        cond do
          lower_key == "cookie" ->
            Map.update(acc, key, value, fn existing -> "#{existing}; #{value}" end)

          lower_key == "host" ->
            # Skip host header - we'll add it below with correct value
            acc

          true ->
            Map.put(acc, key, value)
        end
      end)

    # For h2c forward proxy, the :authority is the proxy address, not the target
    # Extract the actual host from the URL if path is a full URL
    host = extract_host_from_path_or_authority(stream.path, stream.authority)
    Map.put(headers_map, "Host", host)
  end

  # Extract host from URL path (for forward proxy) or fall back to authority
  defp extract_host_from_path_or_authority(path, authority) do
    if String.starts_with?(path, "http://") || String.starts_with?(path, "https://") do
      case URI.parse(path) do
        %URI{host: host, port: port} when is_binary(host) ->
          if port && port not in [80, 443] do
            "#{host}:#{port}"
          else
            host
          end

        _ ->
          authority
      end
    else
      authority
    end
  end

  # Check if HTTP/2 cleartext (h2c) is allowed for tenant (inbound connections)
  defp http2_allowed_for_tenant?(tenant_id) do
    allowed_inbound = ReactiveProxy.Settings.get_allowed_inbound_protocols_set(tenant_id)
    MapSet.member?(allowed_inbound, :h2c)
  end

  # Apply routing rules to request data
  defp apply_routing_rules_to_request(request_data, stream, tenant_id) do
    if tenant_id do
      # Build complete request for routing engine, matching HTTP/1.1's format
      # HTTP/2 stores path in :uri, but routing rules expect :path
      alias ReactiveProxy.Proxy.HttpUtils

      path = request_data[:uri] || "/"
      scheme = stream.scheme || "http"
      host = stream.authority

      # Build URL from stream data
      url = build_full_url(stream)

      # Build complete request for routing engine (matching HTTP/1.1's apply_routing_rules)
      request_for_rules = %{
        method: request_data.method,
        url: url,
        headers: HttpUtils.normalize_headers(request_data.headers),
        host: host,
        path: path,
        query_string: extract_query_string_from_path(path),
        scheme: scheme,
        client_ip: request_data.client_ip,
        request_id: request_data[:request_id] || HttpUtils.generate_request_id(),
        tenant_id: tenant_id,
        body: request_data.body
      }

      # Add port with proper default based on scheme
      port = HttpUtils.extract_port_from_request(request_for_rules)
      request_for_rules = Map.put(request_for_rules, :port, port)

      # Apply routing rules (with per-user version override if set)
      rule_version_override = get_in(request_data, [:auth_info, :rule_version])

      rule_opts =
        if rule_version_override, do: [rule_version_override: rule_version_override], else: []

      {:ok, transformed, matching_rules} =
        RoutingRuleEngine.apply_rules(request_for_rules, tenant_id, rule_opts)

      rule_overrides = extract_rule_overrides(matching_rules)

      # Update request_data with transformations (matching HTTP/1.1's format)
      request_data
      |> Map.merge(%{
        headers: transformed.headers,
        path: transformed.path,
        transformed_url: transformed.url,
        original_url: url,
        routing_rules_applied: matching_rules != [],
        matching_rules: matching_rules,
        request_id: request_for_rules.request_id,
        rule_overrides: rule_overrides,
        compiled_rules_version: transformed[:compiled_rules_version],
        rule_evaluation_time_us: transformed[:rule_evaluation_time_us],
        rule_evaluation_mode: transformed[:rule_evaluation_mode],
        record_execution: transformed[:record_execution],
        # Also store host and scheme for test matching
        host: host,
        scheme: scheme
      })
    else
      request_data
    end
  end

  # Extract query string from path if it contains ?
  defp extract_query_string_from_path(path) do
    case String.split(path, "?", parts: 2) do
      [_path, query] -> query
      _ -> ""
    end
  end

  # Determine if exchange should be recorded
  defp should_record_http2_exchange?(authority, request_data_with_rules, tenant_id) do
    is_host_ignored = HttpProxyServer.should_ignore_host?(authority, tenant_id)

    not is_host_ignored &&
      HttpProxyServer.should_record_exchange(request_data_with_rules, tenant_id) &&
      HttpProxyServer.should_record_based_on_rate_limit(tenant_id)
  end

  # Reject HTTP/2 request when not allowed for tenant
  defp reject_http2_not_allowed(request_data, url, user_id, auth_info, _stream) do
    tenant_id = Map.get(auth_info, :tenant_id)

    Logger.warning(
      "Protocol not allowed: tenant=#{tenant_id} protocol=h2c client_ip=#{inspect(Map.get(request_data, :client_ip))}"
    )

    prepared_request =
      HttpExchangeRecorder.broadcast_request(request_data, url, user_id, auth_info)

    HttpExchangeRecorder.record_failed_exchange_async(
      prepared_request,
      "HTTP/2 not allowed",
      0,
      421,
      "Misdirected Request - HTTP/2 not allowed for this tenant",
      "text/plain"
    )

    {:error, {421, "Misdirected Request - HTTP/2 not allowed for this tenant"}}
  end

  # Process authenticated HTTP/2 request
  defp process_authenticated_http2_request(
         request_data,
         url,
         stream,
         user_id,
         auth_info,
         stream_callback
       ) do
    prep_start = System.monotonic_time(:microsecond)
    tenant_id = Map.get(auth_info, :tenant_id)
    Logger.debug("[HTTP/2] Stream #{stream.id} tenant allows HTTP/2")

    t1 = System.monotonic_time(:microsecond)
    request_data_with_rules = apply_routing_rules_to_request(request_data, stream, tenant_id)
    t2 = System.monotonic_time(:microsecond)
    final_url = request_data_with_rules[:transformed_url] || url

    t3 = System.monotonic_time(:microsecond)

    should_record =
      should_record_http2_exchange?(stream.authority, request_data_with_rules, tenant_id)

    t4 = System.monotonic_time(:microsecond)

    prepared_request =
      if should_record do
        HttpExchangeRecorder.broadcast_request(
          request_data_with_rules,
          final_url,
          user_id,
          auth_info
        )
      else
        %{request_data: request_data_with_rules, url: final_url, user_id: user_id}
      end

    t5 = System.monotonic_time(:microsecond)

    # Emit detailed prep breakdown telemetry
    :telemetry.execute(
      [:reactive_proxy, :hot_path, :request_prep_breakdown],
      %{
        routing_rules: t2 - t1,
        should_record: t4 - t3,
        broadcast: t5 - t4,
        total: t5 - prep_start
      },
      %{tenant_id: tenant_id, protocol: :http2, recording: should_record}
    )

    # Emit request_prep telemetry (routing rules, recording prep, etc.)
    prep_duration = System.monotonic_time(:microsecond) - prep_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :request_prep],
      %{duration: prep_duration},
      %{
        host: stream.authority,
        port: 443,
        recording: should_record,
        protocol: :http2,
        tenant_id: tenant_id
      }
    )

    request_start_time = System.monotonic_time(:microsecond)

    if stream_callback,
      do: stream_callback.({:recording_info, prepared_request, request_start_time})

    # Check for mock/test matches before making upstream request
    # This is the HTTP/2 equivalent of the mock checking in HTTP/1.1 handler
    case match_test(stream.authority, request_data_with_rules, tenant_id) do
      {:ok, mock_response} ->
        # Found a matching mock - return mock response
        response_time_us = System.monotonic_time(:microsecond) - request_start_time
        response = TestExecutor.create_response(mock_response)

        Logger.info(
          "[HTTP/2] ✅ Mock matched! Returning mocked response: #{response.status} for stream #{stream.id}"
        )

        # Record the mocked exchange inline only when no stream_callback is set.
        # When stream_callback is present (H2StreamWriter/GenServer path), the writer
        # already has prepared_request and will record via the completion handler.
        # Recording here too would cause a duplicate key violation.
        if should_record && stream_callback == nil do
          mock_stream = %{stream | request_start_time: request_start_time}
          full_response_time = compute_response_time_us(mock_stream)
          proxy_overhead_us = compute_proxy_overhead_us(full_response_time, response_time_us)

          prepared_request_with_timing =
            prepared_request
            |> Map.put(:proxy_overhead_us, proxy_overhead_us)
            |> Map.put(:response_time_us, full_response_time)

          HttpExchangeRecorder.record_exchange_async(
            prepared_request_with_timing,
            response,
            response_time_us,
            0
          )

          emit_proxy_overhead_telemetry(%{tenant_id: tenant_id}, proxy_overhead_us)
        end

        {:ok, response}

      {:spy_and_continue, assert_info} ->
        # Found a matching spy - proceed with upstream but track assertions
        Logger.info(
          "[HTTP/2] 🔍 Spy test matched for stream #{stream.id}: #{assert_info.test_name}"
        )

        # Store spy info in request_data for later assertion evaluation
        request_data_with_spy =
          Map.put(request_data_with_rules, :spy_assert_info, assert_info)

        # For spy requests, don't use streaming callback so we can modify
        # response headers before they're sent to the client
        # Pass nil for stream_callback to collect full response
        execute_upstream_http2_request(
          request_data_with_spy,
          final_url,
          tenant_id,
          stream,
          url,
          should_record,
          prepared_request,
          request_start_time,
          nil
        )

      _ ->
        # No mock/spy match - proceed normally to upstream
        # Check if we need to buffer response for transformations
        # If response transformations are present, don't use streaming callback
        effective_callback =
          if has_response_transformations?(request_data_with_rules) do
            Logger.debug(
              "[HTTP/2] Response transformations present, disabling streaming for stream #{stream.id}"
            )

            nil
          else
            stream_callback
          end

        execute_upstream_http2_request(
          request_data_with_rules,
          final_url,
          tenant_id,
          stream,
          url,
          should_record,
          prepared_request,
          request_start_time,
          effective_callback
        )
    end
  end

  defp match_test(authority, request_data_with_rules, tenant_id) do
    if HttpProxyServer.should_ignore_host?(authority, tenant_id) do
      {:error, :bypassed}
    else
      TestExecutor.execute(request_data_with_rules, tenant_id)
    end
  end

  # Check if any matching rules have response transformations
  defp has_response_transformations?(request_data_with_rules) do
    matching_rules = request_data_with_rules[:matching_rules] || []

    Enum.any?(matching_rules, fn rule ->
      transformations = Map.get(rule, :response_transformations) || []
      is_list(transformations) && transformations != []
    end)
  end

  # Execute upstream request and handle response
  defp execute_upstream_http2_request(
         request_data_with_rules,
         final_url,
         tenant_id,
         stream,
         url,
         should_record,
         prepared_request,
         request_start_time,
         stream_callback
       ) do
    case make_upstream_request(request_data_with_rules, final_url, tenant_id, stream_callback) do
      {:ok, response} ->
        response_time = System.monotonic_time(:microsecond) - request_start_time

        handle_upstream_http2_success(
          response,
          response_time,
          %{stream | request_start_time: request_start_time},
          url,
          tenant_id,
          request_data_with_rules,
          prepared_request,
          should_record,
          stream_callback
        )

      {:error, reason} ->
        response_time = System.monotonic_time(:microsecond) - request_start_time

        handle_upstream_http2_error(
          reason,
          response_time,
          stream,
          tenant_id,
          prepared_request,
          should_record,
          stream_callback
        )
    end
  end

  defp handle_upstream_http2_success(
         response,
         response_time,
         stream,
         url,
         tenant_id,
         request_data_with_rules,
         prepared_request,
         should_record,
         stream_callback
       ) do
    Logger.debug(
      "[HTTP/2] Stream #{stream.id} got response: #{response.status} from #{url} (#{div(response_time, 1000)}ms)"
    )

    transformed_response =
      maybe_apply_h2_response_transformations(response, tenant_id, request_data_with_rules)

    {final_response, assertion_result} =
      maybe_evaluate_spy_assertions(
        transformed_response,
        request_data_with_rules,
        prepared_request,
        response_time,
        tenant_id
      )

    full_response_time = compute_response_time_us(stream)
    proxy_overhead_us = compute_proxy_overhead_us(full_response_time, response_time)

    # Emit total_request telemetry with full proxy time
    if full_response_time do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :total_request],
        %{duration: full_response_time},
        %{
          host: stream.authority,
          port: 443,
          status: response.status,
          protocol: :http2,
          tenant_id: tenant_id
        }
      )
    end

    emit_proxy_overhead_telemetry(%{tenant_id: tenant_id}, proxy_overhead_us)

    if should_record && stream_callback == nil do
      prepared_request_with_assertion =
        add_assertion_to_prepared_request_h2(
          prepared_request,
          assertion_result,
          final_response,
          response_time
        )
        |> Map.put(:proxy_overhead_us, proxy_overhead_us)
        |> Map.put(:response_time_us, full_response_time)

      HttpExchangeRecorder.record_exchange_async(
        prepared_request_with_assertion,
        final_response,
        response_time,
        0
      )
    end

    {:ok, final_response}
  end

  defp handle_upstream_http2_error(
         reason,
         response_time,
         stream,
         tenant_id,
         prepared_request,
         should_record,
         stream_callback
       ) do
    error_status = upstream_error_status(reason)
    full_response_time = compute_response_time_us(stream)

    if full_response_time do
      :telemetry.execute(
        [:reactive_proxy, :hot_path, :total_request],
        %{duration: full_response_time},
        %{
          host: stream.authority,
          port: 443,
          status: error_status,
          protocol: :http2,
          tenant_id: tenant_id
        }
      )
    end

    report_stream_budget_pressure(reason, tenant_id)

    log_level = upstream_error_log_level(reason)

    Logger.log(
      log_level,
      "[HTTP/2] Stream #{stream.id} upstream request failed: #{inspect(reason)} (#{response_time}ms)"
    )

    error_message = upstream_error_message(reason)

    if should_record && stream_callback == nil do
      HttpExchangeRecorder.record_failed_exchange_async(
        prepared_request,
        reason,
        response_time,
        error_status,
        error_message,
        "text/plain"
      )
    end

    {:error, {error_status, error_message}}
  end

  # Determine status code — protocol restriction errors get 403, others get 502
  defp upstream_error_status(:protocol_not_allowed), do: 403
  defp upstream_error_status(:bridge_not_allowed), do: 403
  defp upstream_error_status(_), do: 502

  defp upstream_error_message(:protocol_not_allowed),
    do: "Outbound protocol not allowed for this tenant"

  defp upstream_error_message(:bridge_not_allowed),
    do: "Protocol bridge not allowed for this tenant"

  defp upstream_error_message(reason), do: format_transport_error(reason)

  # Use warning for timeouts since they're expected under high load
  defp upstream_error_log_level(%ReactiveProxy.Proxy.TransportError{
         reason: :pool_checkout_timeout
       }),
       do: :warning

  defp upstream_error_log_level(_), do: :error

  # Report pressure to stream budget for AIMD adjustment.
  # Timeouts indicate outbound overload → aggressive halving via report_timeout.
  # Capacity exhaustion means the inbound budget is working correctly (rejecting
  # excess streams) → gentle 20% nudge via report_outbound_pressure is sufficient.
  defp report_stream_budget_pressure(
         %ReactiveProxy.Proxy.TransportError{reason: :pool_checkout_timeout},
         tenant_id
       ) do
    StreamBudget.report_timeout(tenant_id)
  end

  defp report_stream_budget_pressure(
         %ReactiveProxy.Proxy.TransportError{reason: :timeout},
         tenant_id
       ) do
    StreamBudget.report_timeout(tenant_id)
  end

  defp report_stream_budget_pressure(:http2_capacity_exhausted, tenant_id) do
    StreamBudget.report_outbound_pressure(tenant_id)
  end

  defp report_stream_budget_pressure(_reason, _tenant_id), do: :ok

  # Synchronous version for processing within a task
  # Uses connection-level auth if available, otherwise authenticates per-stream (for h2c)
  # handler_pid is used to notify the GenServer when auth is established for h2c connections
  defp process_http2_request_sync(
         client_ip,
         stream,
         stream_callback,
         user_id,
         auth_info,
         handler_pid
       ) do
    # Calculate delay from headers received to task processing start
    task_start_time = System.monotonic_time(:microsecond)

    if stream.process_start_time do
      task_schedule_delay = task_start_time - stream.process_start_time

      :telemetry.execute(
        [:reactive_proxy, :hot_path, :h2_task_schedule_delay],
        %{delay: task_schedule_delay},
        %{stream_id: stream.id, protocol: :http2}
      )
    end

    url = build_full_url(stream)
    uri_path = extract_uri_path(stream)
    headers_with_host = build_headers_map(stream)
    request_body_binary = IO.iodata_to_binary(stream.request_body)

    request_data = %{
      method: stream.method,
      uri: uri_path,
      headers: headers_with_host,
      body: request_body_binary,
      request_trailers: stream.request_trailers,
      client_ip: client_ip,
      client_protocol: "HTTP/2"
    }

    # For h2c (HTTP/2 cleartext with prior knowledge), auth_info may be empty
    # In this case, authenticate per-stream based on client_ip and headers
    {user_id, auth_info} =
      ensure_authenticated(user_id, auth_info, headers_with_host, client_ip, stream.id)

    # Notify handler when per-stream auth establishes the tenant for h2c connections.
    # This allows the handler to send a SETTINGS update with smart max_concurrent_streams
    # before the first request completes (reducing cold-start penalty).
    if handler_pid && auth_info != %{} do
      tenant_id = Map.get(auth_info, :tenant_id)
      if tenant_id, do: send(handler_pid, {:auth_established, tenant_id})
    end

    # Measure request building time (URL, headers, auth)
    tenant_id = Map.get(auth_info, :tenant_id)
    request_build_duration = System.monotonic_time(:microsecond) - task_start_time

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :h2_request_build],
      %{duration: request_build_duration},
      %{stream_id: stream.id, protocol: :http2, tenant_id: tenant_id}
    )

    Logger.debug(
      "[HTTP/2] Processing stream #{stream.id} - method: #{stream.method}, url: #{url}, tenant: #{Map.get(auth_info, :tenant_id)}"
    )

    tenant_id = Map.get(auth_info, :tenant_id)

    if http2_allowed_for_tenant?(tenant_id) do
      process_authenticated_http2_request(
        request_data,
        url,
        stream,
        user_id,
        auth_info,
        stream_callback
      )
    else
      reject_http2_not_allowed(request_data, url, user_id, auth_info, stream)
    end
  end

  # Ensure we have authentication info; if not, authenticate per-stream (for h2c connections)
  defp ensure_authenticated(user_id, auth_info, headers, client_ip, stream_id)
       when is_nil(user_id) and auth_info == %{} do
    Logger.debug(
      "[HTTP/2] Stream #{stream_id} - No connection-level auth, authenticating per-stream"
    )

    case Authenticator.authenticate(headers, client_ip) do
      {:ok, authenticated_user_id, authenticated_auth_info} ->
        Logger.debug(
          "[HTTP/2] Stream #{stream_id} authenticated via #{Map.get(authenticated_auth_info, :method)} " <>
            "for tenant #{Map.get(authenticated_auth_info, :tenant_id)}"
        )

        {authenticated_user_id, authenticated_auth_info}

      {:error, reason} ->
        Logger.warning("[HTTP/2] Stream #{stream_id} authentication failed: #{inspect(reason)}")
        {nil, %{}}
    end
  end

  defp ensure_authenticated(user_id, auth_info, _headers, _client_ip, _stream_id) do
    # Already have connection-level auth
    {user_id, auth_info}
  end

  # Unused function - kept for potential future use
  # defp convert_headers_to_map(headers) do
  #   headers
  #   |> Enum.into(%{})
  # end

  defp make_upstream_request(request_data, url, tenant_id, response_callback) do
    {headers, method, opts} =
      build_upstream_request_params(request_data, tenant_id, response_callback)

    method_atom = MintPoolHttpClient.method_to_atom(method)
    upstream_start = System.monotonic_time(:microsecond)

    result =
      normalize_upstream_result(
        outbound_adapter().request(method_atom, url, headers, request_data.body, opts)
      )

    emit_upstream_telemetry(result, upstream_start, method, tenant_id)
    result
  end

  # Feature 024 / T067: pick the upstream HTTP adapter at runtime.
  # When `:streaming_outbound_adapter` is true, requests dispatch
  # through `StreamingHttpAdapter` (H1ConnectionPool / H2ConnectionHolder);
  # when false (default), through the legacy `HttpClientAdapter`
  # (MintPoolHttpClient). The flag is per-application-env so it can be
  # toggled via RPC during canary validation without a restart.
  defp outbound_adapter do
    if Application.get_env(:reactive_proxy, :streaming_outbound_adapter, false) do
      StreamingHttpAdapter
    else
      HttpClientAdapter
    end
  end

  defp build_upstream_request_params(request_data, tenant_id, response_callback) do
    headers =
      request_data.headers
      |> Map.to_list()
      |> Enum.reject(fn {key, _value} ->
        String.downcase(key) in [
          "connection",
          "proxy-connection",
          "upgrade",
          "te",
          "transfer-encoding",
          "content-length",
          "accept-encoding"
        ]
      end)
      |> maybe_add_content_length(request_data.body)

    method = String.downcase(request_data.method)
    effective_tenant_id = tenant_id || "default"
    tenant_timeout = ReactiveProxy.Settings.get_pool_config(effective_tenant_id).read_timeout_ms
    tenant_timeout = StreamBudget.get_effective_timeout(tenant_id, tenant_timeout)

    opts = [
      tenant_id: effective_tenant_id,
      timeout: tenant_timeout,
      follow_redirects: false,
      decode_body: false,
      inbound_protocol: Map.get(request_data, :client_protocol, "HTTP/2")
    ]

    opts =
      if response_callback,
        do: Keyword.put(opts, :response_callback, response_callback),
        else: opts

    {headers, method, opts}
  end

  defp maybe_add_content_length(headers, body) when is_binary(body) and body != "" do
    [{"content-length", Integer.to_string(byte_size(body))} | headers]
  end

  defp maybe_add_content_length(headers, _body), do: headers

  defp normalize_upstream_result({:ok, %Response{} = response}), do: {:ok, response}

  defp normalize_upstream_result({:http1_fallback_final, {:ok, %Response{} = response}}),
    do: {:ok, response}

  defp normalize_upstream_result({:http1_fallback_final, {:error, reason}}), do: {:error, reason}
  defp normalize_upstream_result({:error, reason}), do: {:error, reason}

  defp emit_upstream_telemetry(result, upstream_start, method, tenant_id) do
    upstream_duration = System.monotonic_time(:microsecond) - upstream_start

    status =
      case result do
        {:ok, %Response{status: s}} -> s
        _ -> nil
      end

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :upstream_call],
      %{duration: upstream_duration},
      %{method: method, status: status, tenant_id: tenant_id}
    )
  end

  defp send_http2_response(state, stream_id, %Response{} = response) do
    resp_proc_start = System.monotonic_time(:microsecond)

    # Prepare response body
    body_binary =
      if response.body do
        case response.body do
          binary when is_binary(binary) -> binary
          other -> Jason.encode!(other)
        end
      else
        ""
      end

    # Build response headers (including pseudo-headers)
    # Use :no_store to match HPAXWriterAgent path (avoids HPACK dynamic table divergence)
    response_headers = [
      {:no_store, ":status", to_string(response.status)}
    ]

    # Filter and add regular headers
    # Note: We keep content-encoding since we're forwarding the original compressed response
    filtered_headers =
      response.headers
      |> Enum.reject(fn {key, _values} ->
        String.downcase(key) in [
          "transfer-encoding",
          "connection",
          "keep-alive",
          "proxy-authenticate",
          "proxy-authorization",
          "trailer",
          "upgrade",
          "proxy-connection"
        ]
      end)
      |> Enum.flat_map(fn
        {key, values} when is_list(values) ->
          Enum.map(values, fn value -> {:no_store, String.downcase(key), value} end)

        {key, value} when is_binary(value) ->
          [{:no_store, String.downcase(key), value}]
      end)

    # In HTTP/2, content-length is optional and length is determined by DATA frames
    # Don't add it as it can cause issues with some clients
    response_headers = response_headers ++ filtered_headers

    # Encode headers using HPACK
    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    # Get stream info for telemetry (including tenant_id)
    stream = Map.get(state.streams, stream_id)
    authority = if stream, do: stream.authority, else: "unknown"
    tenant_id = get_in(stream, [:prepared_request, :tenant_id])

    # Emit response_processing telemetry
    resp_proc_duration = System.monotonic_time(:microsecond) - resp_proc_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_processing],
      %{total: resp_proc_duration, body_capture: 0, spy_eval: 0, record_async: 0},
      %{protocol: :http2, status: response.status, tenant_id: tenant_id}
    )

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    send_start = System.monotonic_time(:microsecond)

    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)

    # Send DATA frames, respecting peer's max_frame_size
    # Split body into chunks if needed
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)
    send_data_frames(state, stream_id, body_binary, max_frame_size)

    # Emit response_send telemetry
    send_duration = System.monotonic_time(:microsecond) - send_start
    body_size = byte_size(body_binary)

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_send],
      %{duration: send_duration, body_size: body_size},
      %{
        host: authority,
        port: 443,
        status: response.status,
        protocol: :http2,
        tenant_id: tenant_id
      }
    )

    Logger.debug(
      "[HTTP/2] Sent response #{response.status} on stream #{stream_id} with body size: #{byte_size(body_binary)} bytes, content-encoding: #{inspect(response.headers["content-encoding"])}"
    )

    # Return updated state with new HPACK state
    %{state | send_hpack_state: new_send_hpack_state}
  end

  # Send DATA frames, chunking body if it exceeds max_frame_size
  # Only the last frame gets END_STREAM flag
  defp send_data_frames(state, stream_id, body, max_frame_size)
       when byte_size(body) <= max_frame_size do
    # Body fits in a single frame, send with END_STREAM
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, body)
    socket_send(state, data_frame)
  end

  defp send_data_frames(state, stream_id, body, max_frame_size) do
    # Body is too large, need to chunk it
    body_size = byte_size(body)

    # Send all chunks except the last without END_STREAM flag
    send_data_chunks(state, stream_id, body, max_frame_size, 0, body_size)
  end

  defp send_data_chunks(state, stream_id, body, max_frame_size, offset, total_size)
       when offset + max_frame_size >= total_size do
    # Last chunk, send with END_STREAM flag
    remaining = total_size - offset
    chunk = binary_part(body, offset, remaining)
    data_frame = build_frame(@frame_type_data, 0x01, stream_id, chunk)
    socket_send(state, data_frame)

    Logger.debug("[HTTP/2] Sent final DATA chunk: #{remaining} bytes (END_STREAM)")
  end

  defp send_data_chunks(state, stream_id, body, max_frame_size, offset, total_size) do
    # Not the last chunk, send without END_STREAM flag
    chunk = binary_part(body, offset, max_frame_size)
    data_frame = build_frame(@frame_type_data, 0x00, stream_id, chunk)
    socket_send(state, data_frame)

    Logger.debug("[HTTP/2] Sent DATA chunk: #{max_frame_size} bytes")

    # Continue with next chunk
    send_data_chunks(state, stream_id, body, max_frame_size, offset + max_frame_size, total_size)
  end

  defp send_simple_error_response(state, stream_id, status_code, message) do
    resp_proc_start = System.monotonic_time(:microsecond)

    # Get Accept header from the original request stream
    stream = Map.get(state.streams, stream_id)
    accept_header = get_accept_header(stream)
    {content_type, body} = format_error_for_accept(status_code, message, accept_header)
    authority = if stream, do: stream.authority, else: "unknown"
    tenant_id = get_in(stream, [:prepared_request, :tenant_id])

    # Encode response headers using HPACK
    # Use :no_store to match HPAXWriterAgent path (avoids HPACK dynamic table divergence)
    response_headers = [
      {:no_store, ":status", to_string(status_code)},
      {:no_store, "content-type", content_type},
      {:no_store, "content-length", to_string(byte_size(body))}
    ]

    # HPAX.encode returns {encoded_headers, new_state} tuple
    {encoded_headers, new_send_hpack_state} =
      HPAX.encode(response_headers, state.send_hpack_state)

    # Emit response_processing telemetry
    resp_proc_duration = System.monotonic_time(:microsecond) - resp_proc_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_processing],
      %{total: resp_proc_duration, body_capture: 0, spy_eval: 0, record_async: 0},
      %{protocol: :http2, status: status_code, tenant_id: tenant_id}
    )

    # Send HEADERS frame with END_HEADERS flag only (0x04)
    # Do NOT set END_STREAM here since we're sending a DATA frame after
    send_start = System.monotonic_time(:microsecond)

    headers_frame =
      build_frame(@frame_type_headers, 0x04, stream_id, IO.iodata_to_binary(encoded_headers))

    socket_send(state, headers_frame)

    # Send DATA frames, respecting peer's max_frame_size
    max_frame_size = Map.get(state.peer_settings, :max_frame_size, 16_384)
    send_data_frames(state, stream_id, body, max_frame_size)

    # Emit response_send telemetry
    send_duration = System.monotonic_time(:microsecond) - send_start

    :telemetry.execute(
      [:reactive_proxy, :hot_path, :response_send],
      %{duration: send_duration, body_size: byte_size(body)},
      %{host: authority, port: 443, status: status_code, protocol: :http2, tenant_id: tenant_id}
    )

    Logger.debug("[HTTP/2] Sent HPACK-encoded response #{status_code} on stream #{stream_id}")

    # Return updated HPACK state
    new_send_hpack_state
  end

  defp get_accept_header(nil), do: nil

  defp get_accept_header(stream) do
    case stream.headers do
      headers when is_map(headers) ->
        Map.get(headers, "accept")

      headers when is_list(headers) ->
        Enum.find_value(headers, fn {k, v} -> k == "accept" && v end)

      _ ->
        nil
    end
  end

  defp format_error_for_accept(status_code, message, accept_header) do
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601()
    status_text = get_status_text(status_code)

    cond do
      accept_header && String.contains?(accept_header, "application/json") ->
        body =
          Jason.encode!(%{
            error: status_text,
            message: message,
            status: status_code,
            timestamp: timestamp
          })

        {"application/json", body}

      accept_header &&
          (String.contains?(accept_header, "application/xml") ||
             String.contains?(accept_header, "text/xml")) ->
        body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <error>
          <title>#{escape_xml(status_text)}</title>
          <message>#{escape_xml(message)}</message>
          <status>#{status_code}</status>
          <timestamp>#{timestamp}</timestamp>
        </error>
        """

        {"application/xml", body}

      true ->
        {"text/plain", "#{status_text}: #{message}"}
    end
  end

  defp escape_xml(nil), do: ""

  defp escape_xml(text) when is_binary(text) do
    text
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&apos;")
  end

  defp escape_xml(text), do: escape_xml(to_string(text))

  defp get_status_text(200), do: "OK"
  defp get_status_text(400), do: "Bad Request"
  defp get_status_text(404), do: "Not Found"
  defp get_status_text(500), do: "Internal Server Error"
  defp get_status_text(502), do: "Bad Gateway"
  defp get_status_text(503), do: "Service Unavailable"
  defp get_status_text(504), do: "Gateway Timeout"
  defp get_status_text(_), do: "Error"

  # Remove a specific stream_id from the pending streams queue.
  # Returns {entry_or_nil, updated_queue}.
  # O(n) linear scan — acceptable since max_pending_streams is small (default 100).
  defp queue_remove_by_stream_id(queue, target_stream_id) do
    queue_remove_by_stream_id(queue, target_stream_id, :queue.new())
  end

  defp queue_remove_by_stream_id(queue, target_stream_id, acc) do
    case :queue.out(queue) do
      {:empty, _} ->
        {nil, acc}

      {{:value, %{stream_id: ^target_stream_id} = entry}, rest} ->
        # Found it — join accumulated prefix with remaining suffix (O(1))
        {entry, :queue.join(acc, rest)}

      {{:value, other}, rest} ->
        queue_remove_by_stream_id(rest, target_stream_id, :queue.in(other, acc))
    end
  end

  # Cancel all pending stream timers (used during terminate — no RST_STREAM sent)
  defp cancel_pending_stream_timers(queue) do
    case :queue.out(queue) do
      {:empty, _} ->
        :ok

      {{:value, entry}, rest} ->
        Process.cancel_timer(entry.timer_ref)
        cancel_pending_stream_timers(rest)
    end
  end

  defp classify_close_reason(:normal), do: :normal
  defp classify_close_reason(:shutdown), do: :shutdown
  defp classify_close_reason({:shutdown, _}), do: :shutdown
  defp classify_close_reason(_), do: :error

  # Socket abstraction helpers to support both TCP and SSL sockets

  defp socket_send(%State{socket: socket, socket_type: :ssl}, data) do
    :ssl.send(socket, data)
  end

  defp socket_send(%State{socket: socket, socket_type: :gen_tcp}, data) do
    :gen_tcp.send(socket, data)
  end

  defp socket_close(%State{socket: socket, socket_type: :ssl}) do
    :ssl.close(socket)
  end

  defp socket_close(%State{socket: socket, socket_type: :gen_tcp}) do
    :gen_tcp.close(socket)
  end

  # Record inbound connection for h2c prior-knowledge case (no SSL ALPN).
  # For SSL ALPN connections, inbound_connection_id is already set in auth_info.
  # Returns {connection_id, owns_close} — if already recorded (e.g. duplicate
  # :auth_established), returns existing id without re-recording.
  defp maybe_record_h2c_inbound_connection(state, tenant_id) do
    if Map.get(state.auth_info || %{}, :inbound_connection_id) do
      # Already recorded on a previous :auth_established — return existing id
      {state.auth_info[:inbound_connection_id], false}
    else
      client_port = get_client_port(state.socket, state.socket_type)
      auth_method = get_in(state.auth_info || %{}, [:method])

      id =
        ConnectionRecorder.record_inbound_open(%{
          connection_id: to_string(state.connection_id),
          connection_type: :http2,
          client_ip: state.client_ip,
          client_port: client_port,
          target_host: nil,
          target_port: nil,
          tenant_id: tenant_id,
          auth_method:
            if(is_atom(auth_method) and not is_nil(auth_method),
              do: Atom.to_string(auth_method),
              else: auth_method
            )
        })

      {id, true}
    end
  end

  defp get_client_port(socket, :ssl) do
    case :ssl.peername(socket) do
      {:ok, {_ip, port}} -> port
      _ -> nil
    end
  end

  defp get_client_port(socket, :gen_tcp) do
    case :inet.peername(socket) do
      {:ok, {_ip, port}} -> port
      _ -> nil
    end
  end

  # Helper functions for routing rules

  # Apply response transformations from routing rules (matching HTTP/1.1 behavior)
  defp maybe_apply_h2_response_transformations(response, tenant_id, request_data_with_rules) do
    if tenant_id && request_data_with_rules[:routing_rules_applied] do
      request_id =
        request_data_with_rules[:request_id] ||
          HttpUtils.generate_request_id()

      {:ok, transformed_response} =
        RoutingRuleEngine.apply_response_transformations(response, request_id, tenant_id)

      Logger.debug("[HTTP/2] Applied response transformations for request #{request_id}")
      transformed_response
    else
      response
    end
  end

  # Evaluate spy assertions and add result headers to response
  defp maybe_evaluate_spy_assertions(
         response,
         request_data_with_rules,
         prepared_request,
         response_time,
         tenant_id
       ) do
    case request_data_with_rules[:spy_assert_info] do
      nil ->
        {response, nil}

      spy_assert_info ->
        assertion_result =
          evaluate_spy_assertions(
            spy_assert_info,
            prepared_request,
            response,
            response_time,
            tenant_id
          )

        response_with_headers = add_spy_result_headers(response, assertion_result)
        {response_with_headers, assertion_result}
    end
  end

  defp evaluate_spy_assertions(
         spy_test_info,
         prepared_request,
         response,
         response_time,
         tenant_id
       ) do
    alias ReactiveProxy.Testing.Test
    alias ReactiveProxy.Testing.TestExecutor

    case Ash.get(Test, spy_test_info.test_id,
           actor: ReactiveProxy.SystemActor.new(),
           tenant: tenant_id
         ) do
      {:ok, test} ->
        {status, assertion_results, _evaluation_duration, _test, _request, _response, _tenant_id} =
          TestExecutor.evaluate_assertions_post_response(
            test,
            prepared_request,
            response,
            response_time,
            tenant_id
          )

        headers =
          prepared_request[:headers] ||
            (prepared_request[:request_data] && prepared_request[:request_data][:headers])

        seq_value = get_header_case_insensitive(headers, "reactive-proxy-test-seq")
        request_test_id = get_header_case_insensitive(headers, "reactive-proxy-test-id")

        %{
          status: status,
          test_id: spy_test_info.test_id,
          assertion_results: assertion_results,
          test_seq: seq_value,
          request_test_id: request_test_id
        }

      {:error, error} ->
        Logger.error("[HTTP/2] Failed to load test for assertion evaluation: #{inspect(error)}")
        nil
    end
  end

  # Add spy test result headers to the response (matching HTTP/1.1 behavior)
  defp add_spy_result_headers(response, nil), do: response

  defp add_spy_result_headers(response, assertion_result) do
    Logger.info(
      "[HTTP/2] Adding spy result headers for test_id: #{assertion_result.test_id}, status: #{assertion_result.status}"
    )

    base_headers = %{
      "reactive-proxy-test-executed" => "true",
      "reactive-proxy-test-type" => "spy",
      "reactive-proxy-test-id" => to_string(assertion_result.test_id),
      "reactive-proxy-test-definition-id" => to_string(assertion_result.test_id),
      "reactive-proxy-test-result" => to_string(assertion_result.status)
    }

    # Add failure reasons if there are any
    headers_with_failures =
      if assertion_result.status == :failure && assertion_result.assertion_results do
        failure_reasons =
          assertion_result.assertion_results
          |> Map.get(:assertions, [])
          |> Enum.filter(fn assertion -> !Map.get(assertion, :passed) end)
          |> Enum.map(fn assertion -> Map.get(assertion, :reason) end)
          |> Enum.reject(&is_nil/1)
          |> Enum.join("; ")

        if failure_reasons != "" do
          Map.put(base_headers, "reactive-proxy-test-failure-reason", failure_reasons)
        else
          base_headers
        end
      else
        base_headers
      end

    # Add seq header if present in the original request
    headers_with_seq =
      if assertion_result[:test_seq] do
        Map.put(headers_with_failures, "reactive-proxy-test-seq", assertion_result.test_seq)
      else
        headers_with_failures
      end

    # Merge with existing response headers
    new_headers = Map.merge(response.headers || %{}, headers_with_seq)
    %{response | headers: new_headers}
  end

  # Add assertion info to prepared request for recording
  defp add_assertion_to_prepared_request_h2(prepared_request, nil, _response, _response_time),
    do: prepared_request

  defp add_assertion_to_prepared_request_h2(
         prepared_request,
         assertion_result,
         response,
         response_time
       ) do
    response_snapshot = %{
      status_code: response.status,
      headers: response.headers,
      body_size: byte_size(response.body || ""),
      response_time_us: response_time
    }

    spy_test_info = %{
      test_id: assertion_result.test_id,
      status: assertion_result.status,
      assertion_results: assertion_result.assertion_results,
      response_snapshot: response_snapshot
    }

    Map.put(prepared_request, :spy_test_info, spy_test_info)
  end

  defp extract_rule_overrides([]), do: %{}

  defp extract_rule_overrides(matching_rules) do
    # First matching rule wins for configuration overrides
    case List.first(matching_rules) do
      nil ->
        %{}

      rule ->
        metadata = Map.get(rule, :metadata, %{})

        %{}
        |> maybe_put(:retry_policy, parse_retry_policy(metadata["retry_policy"]))
        |> maybe_put(:timeout_ms, parse_timeout(metadata["timeout_ms"]))
        |> maybe_put(:protocol_preference, parse_protocol(metadata["protocol_preference"]))
        |> maybe_put(:websocket_enabled, parse_boolean(metadata["websocket_enabled"]))
    end
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp parse_retry_policy(nil), do: nil
  defp parse_retry_policy(value) when is_binary(value), do: String.to_existing_atom(value)
  defp parse_retry_policy(value) when is_atom(value), do: value

  defp parse_timeout(nil), do: nil
  defp parse_timeout(value) when is_binary(value), do: String.to_integer(value)
  defp parse_timeout(value) when is_integer(value), do: value

  defp parse_protocol(nil), do: nil
  defp parse_protocol(value) when is_binary(value), do: String.to_existing_atom(value)
  defp parse_protocol(value) when is_atom(value), do: value

  defp parse_boolean(nil), do: nil
  defp parse_boolean("true"), do: true
  defp parse_boolean("false"), do: false
  defp parse_boolean(value) when is_boolean(value), do: value

  # Format transport errors for user-friendly messages
  defp format_transport_error(%ReactiveProxy.Proxy.TransportError{} = error) do
    Exception.message(error)
  end

  defp format_transport_error(reason), do: inspect(reason)

  defdelegate get_header_case_insensitive(headers, name),
    to: ReactiveProxy.Proxy.HeaderUtils
end
