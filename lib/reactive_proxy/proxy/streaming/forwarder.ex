defmodule ReactiveProxy.Proxy.Streaming.Forwarder do
  @moduledoc """
  Orchestrates request/response flow on the streaming forwarding path.

  Given a `ReactiveProxy.Proxy.Streaming.PathSelector` decision and an
  inbound connection context, dispatches the request to the appropriate
  codec — `H1PoolForwarder` for HTTP/1.1, `H2HolderCodec` for HTTP/2,
  or `WebSocketRelay` for the post-101 byte relay — allocates an
  `InspectionBuffer` when the tenant requires body inspection, and
  hands parsed views to the recorder.

  Spec: feature 023, FR-024..FR-027 (mocks/rules), FR-001..FR-008
  (forwarding fidelity), FR-014/FR-015 (streaming + backpressure).

  Contract: `specs/023-streaming-proxy/contracts/streaming-forwarder.md`.

  ## Status

  Dispatch glue: the byte-level forwarding loops live in the codecs
  (`H1PoolForwarder`, `H2HolderCodec`, `WebSocketRelay`). The Phase 3.4
  integration this module was scaffolded for is complete — protocol
  dispatch is wired (T044), upstream connections run on the streaming
  substrate (`H1ConnectionPool` / `H2ConnectionHolder`; the legacy Mint
  pools were deleted in 024), and recording is wired through the codecs
  with connection-id linkage (T046).

  ## Public API

      handle_connection(inbound_socket, ctx, opts)

  Where `ctx` is a context map carrying:

    * `:decision` — a `PathSelector.decide/1` result of shape
      `{:streaming, %{codec: ..., transport: ..., inspection_buffer: ...}}`.
      A `{:legacy, _}` decision is a programming error here — the caller
      must dispatch legacy decisions to the parse-and-reserialize path.
    * `:tenant_id` — opaque tenant identifier (binary).
    * `:tenant_settings` — settings struct with `body_max_size_bytes`,
      `body_inspect_max_bytes`, etc.
    * `:client_ip` — source IP for recording.
    * `:auth_info` — authenticated proxy-credential / api-key context.
    * `:inbound_connection_id` — connection-row id for recording linkage.
    * `:reverse` — present ONLY on the reverse-proxy ingress (feature 026):
      `%{site_id: uuid, fixed_upstream: %{scheme: :http | :https,
      host: binary, port: 1..65535}, host_header_policy: :preserve | :rewrite,
      forward_headers: boolean, client_ip: binary}`. Codecs use
      `fixed_upstream` as the upstream target instead of the request's
      absolute-form authority, apply the header policies toward the
      upstream, and record exchanges with `direction: :reverse` +
      `reverse_site_id`. Absent on the forward path — codecs must treat
      a missing key as forward-proxy behavior, unchanged.

  Returns `{:ok, summary}` on normal completion, `{:error, reason}`
  otherwise.
  """

  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec
  alias ReactiveProxy.Proxy.Streaming.InspectionBuffer

  @type ctx :: %{
          required(:decision) => {:streaming, map()},
          required(:tenant_id) => binary() | nil,
          optional(:tenant_settings) => map(),
          optional(:client_ip) => String.t(),
          optional(:auth_info) => term(),
          optional(:inbound_connection_id) => term(),
          optional(:upstream_socket) => term(),
          optional(:reverse) => map()
        }

  @doc """
  Dispatch an inbound connection to the appropriate streaming codec.

  The caller (the dispatch wiring in `HttpProxyServer`) is responsible for:

    * Calling `PathSelector.decide/1` to produce the decision.
    * Verifying the decision is `{:streaming, _}` before invoking this
      function. `{:legacy, _}` decisions go to the parse-and-reserialize
      path, not here.
    * Establishing the inbound connection (TLS handshake if applicable,
      protocol detection).
  """
  @spec handle_connection(:gen_tcp.socket() | :ssl.sslsocket(), ctx(), keyword()) ::
          {:ok, term()} | {:error, term()}
  def handle_connection(inbound_socket, %{decision: {:streaming, decision}} = ctx, opts \\ []) do
    start_time = System.monotonic_time(:native)
    emit_connection_start(ctx, decision)
    emit_exchange_start(ctx, decision)

    result =
      case decision.codec do
        :h1 ->
          dispatch_h1(inbound_socket, ctx, decision, opts)

        :h2 ->
          dispatch_h2(inbound_socket, ctx, decision, opts)

        :ws_relay ->
          # WebSocket upgrade is handled inside the H1 codec (101 ->
          # WebSocketRelay handoff). Treat :ws_relay decisions as h1
          # entry points; the relay kicks in post-101.
          dispatch_h1(inbound_socket, ctx, decision, opts)
      end

    emit_exchange_stop(ctx, decision, result)
    emit_connection_stop(ctx, decision, result, System.monotonic_time(:native) - start_time)
    result
  end

  ## Dispatch ---------------------------------------------------------------

  # T107: `ByteFaithfulForward` is retired. The H1 streaming pool path
  # (`H1PoolForwarder`) is the sole H1 forward path — it runs rules / mocks /
  # spies / body-matchers inline (Phase G T101–T103), honors h2c upgrades
  # via `H2cUpgrade.execute_upgrade`, and drives WebSocket upgrades via
  # `Streaming.WebSocketUpgrade` (T104). The former `streaming_h1_via_pool`
  # opt-out (the canary rollback-to-BFF lever) was deleted in the post-T095
  # cleanup pass alongside the dead config default.
  defp dispatch_h1(inbound_socket, ctx, decision, opts) do
    dispatch_h1_via_pool(inbound_socket, ctx, decision, opts)
  end

  # FR-017a path — uses H1ConnectionPool for shared upstream connections
  # across inbound conns. The sole H1 forward path after T107.
  defp dispatch_h1_via_pool(inbound_socket, ctx, _decision, opts) do
    # Scheme parity: TLS inbound (CONNECT-MITM) → TLS upstream; plaintext
    # → plaintext (FR-019b). The dispatcher above us doesn't always set
    # :upstream_scheme in ctx, so derive from the inbound socket type —
    # EXCEPT on the secure-ingress TLS leg (feature 029, ctx.proxy_leg_tls):
    # there the :sslsocket is transport encryption to the PROXY, not a
    # MITM'd HTTPS origin, and absolute-form `http://` requests must dial
    # plain upstreams (contracts/listener_behavior.md §3).
    derived_scheme =
      cond do
        Map.get(ctx, :proxy_leg_tls, false) -> :http
        tls_inbound?(inbound_socket) -> :https
        true -> :http
      end

    pool_opts =
      Keyword.merge(
        [
          tenant_id: Map.get(ctx, :tenant_id),
          client_ip: Map.get(ctx, :client_ip),
          upstream_scheme: Map.get(ctx, :upstream_scheme, derived_scheme),
          # `inbound_connection_id` is the ConnectionRecorder UUID for
          # the inbound TCP connection, captured by the dispatcher so
          # it survives the dispatcher → forwarder → recording chain.
          # Without this the http_exchange row's
          # `inbound_connection_id` is nil and the operator can't join
          # exchanges to inbound TLS metadata / lifetime.
          inbound_connection_id: Map.get(ctx, :inbound_connection_id),
          # Threaded so the recording path (rule_executions etc.) can
          # attribute exchanges to the authenticated proxy user.
          auth_info: Map.get(ctx, :auth_info),
          # Reverse-proxy ingress context (feature 026); nil on the
          # forward path. Carries the site's fixed upstream + header
          # policies + recording attribution.
          reverse: Map.get(ctx, :reverse)
        ],
        opts
      )

    # T104 drives WebSocket upgrades inside the pool path
    # (`WebSocketUpgrade.upgrade_and_relay`), so there is no longer a
    # `{:ws_fallback, _}` return to hand back to a legacy path.
    H1PoolForwarder.handle_connection(inbound_socket, pool_opts)
  end

  defp tls_inbound?(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: true
  defp tls_inbound?(_), do: false

  # H2 inbound always routes through the holder after T076. The legacy
  # 1:1 `Streaming.H2Codec` path is gone; interception (rules / mocks /
  # spies) was ported into `H2HolderCodec` in 024 T009–T011, so H2 never
  # needed the H1 interception → legacy fallback that T106 removed.
  defp dispatch_h2(inbound_socket, ctx, _decision, opts) do
    H2HolderCodec.handle_connection(
      inbound_socket,
      Keyword.merge(
        [
          tenant_id: Map.get(ctx, :tenant_id),
          client_ip: Map.get(ctx, :client_ip),
          # The codec sources upstream `:scheme` from each request's
          # `:scheme` pseudo-header; this is just the default if the
          # request omits it.
          upstream_scheme: Map.get(ctx, :upstream_scheme, :https),
          # Parity with dispatch_h1_via_pool: without this the H2 exchange
          # rows persist with a nil inbound_connection_id and can't be
          # joined to the inbound connection's TLS metadata/lifetime.
          inbound_connection_id: Map.get(ctx, :inbound_connection_id),
          auth_info: Map.get(ctx, :auth_info),
          # Reverse-proxy ingress context (feature 026); nil on the
          # forward path. See dispatch_h1_via_pool.
          reverse: Map.get(ctx, :reverse)
        ],
        opts
      )
    )
  end

  ## Inspection-buffer helpers ---------------------------------------------

  @doc """
  Allocate an inspection buffer if the path-selector decision says to.
  Returns `nil` when no buffer is needed — call sites should treat `nil`
  as "no body inspection on this exchange" and skip feed/complete.

  Encoding is the request's `Content-Encoding` mapped to one of
  `:identity | :gzip | :deflate | :br | :zstd`.
  """
  @spec maybe_allocate_buffer(map(), atom(), keyword()) :: InspectionBuffer.t() | nil
  def maybe_allocate_buffer(
        %{inspection_buffer: :allocate, inspection_cap_bytes: cap},
        encoding,
        opts
      )
      when is_integer(cap) and cap > 0 do
    InspectionBuffer.allocate(cap, encoding, opts)
  end

  def maybe_allocate_buffer(_decision, _encoding, _opts), do: nil

  ## Telemetry --------------------------------------------------------------

  defp emit_connection_start(ctx, decision) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :connection, :start],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        transport: Map.get(decision, :transport),
        inbound_protocol: codec_to_inbound_protocol(decision.codec),
        entry_point: Map.get(decision, :entry_point),
        inbound_connection_id: Map.get(ctx, :inbound_connection_id)
      }
    )
  end

  defp emit_connection_stop(ctx, _decision, result, duration) do
    {reason, status} =
      case result do
        {:ok, _} -> {:normal, :ok}
        {:error, r} -> {:error, r}
        :ok -> {:normal, :ok}
        {:fallback, _} -> {:fallback, :fallback}
        _ -> {:unknown, :unknown}
      end

    :telemetry.execute(
      [:reactive_proxy, :streaming, :connection, :stop],
      %{duration: duration, bytes_in: 0, bytes_out: 0, exchange_count: 0},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        reason: reason,
        status: status
      }
    )
  end

  defp codec_to_inbound_protocol(:h1), do: :http1
  defp codec_to_inbound_protocol(:h2), do: :http2
  defp codec_to_inbound_protocol(:ws_relay), do: :websocket_upgrade

  defp emit_exchange_start(ctx, _decision) do
    :telemetry.execute(
      [:reactive_proxy, :streaming, :exchange, :start],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        forwarding_mode: :streaming,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id)
      }
    )
  end

  defp emit_exchange_stop(ctx, _decision, result) do
    status =
      case result do
        {:ok, _} -> :ok
        {:error, _} -> :error
        :ok -> :ok
        {:fallback, _} -> :fallback
        _ -> :unknown
      end

    :telemetry.execute(
      [:reactive_proxy, :streaming, :exchange, :stop],
      %{system_time: System.system_time()},
      %{
        tenant_id: Map.get(ctx, :tenant_id),
        forwarding_mode: :streaming,
        inbound_connection_id: Map.get(ctx, :inbound_connection_id),
        status: status
      }
    )
  end
end
