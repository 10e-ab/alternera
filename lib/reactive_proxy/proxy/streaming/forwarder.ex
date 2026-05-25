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

  This is the public-API skeleton plus dispatch glue. The byte-level
  forwarding loops live in the codecs (`H1PoolForwarder`,
  `H2HolderCodec`, `WebSocketRelay`). Outstanding integration is in
  Phase 3.4:

    * **T044** — wire `handle_connection/3` into `HttpProxyServer`'s
      protocol dispatch, replacing the current `:byte_faithful` /
      `:parse_reserialize` branch with a `PathSelector` call followed by
      either this module (`:streaming`) or the existing legacy path
      (`:legacy`).

    * **T045** — verify `MintPoolHttpClient` checkout/return is invoked
      correctly for upstream connections opened by the streaming codecs.

    * **T046** — verify the recorder receives parsed views with
      `forwarding_mode: :streaming` and connection ids linked.

    * **T044/T046** — wire the InspectionBuffer feeder into the H1 and
      H2 body-tee paths (TODO sites left by T040 / T041).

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

  Returns `{:ok, summary}` on normal completion, `{:error, reason}`
  otherwise.
  """

  require Logger

  alias ReactiveProxy.Proxy.ByteFaithfulForward
  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder
  alias ReactiveProxy.Proxy.Streaming.H2cUpgrade
  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec
  alias ReactiveProxy.Proxy.Streaming.Http1RequestParser
  alias ReactiveProxy.Proxy.Streaming.InspectionBuffer

  @type ctx :: %{
          required(:decision) => {:streaming, map()},
          required(:tenant_id) => binary() | nil,
          optional(:tenant_settings) => map(),
          optional(:client_ip) => String.t(),
          optional(:auth_info) => term(),
          optional(:inbound_connection_id) => term(),
          optional(:upstream_socket) => term()
        }

  @doc """
  Dispatch an inbound connection to the appropriate streaming codec.

  The caller (T044's wiring in `HttpProxyServer`) is responsible for:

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

  defp dispatch_h1(inbound_socket, ctx, decision, opts) do
    tenant_id = Map.get(ctx, :tenant_id)

    cond do
      not h1_via_pool?(tenant_id) ->
        dispatch_h1_legacy(inbound_socket, ctx, decision, opts)

      # h2c upgrade (RFC 7540 §3.2) is a connection-level switch. The
      # pool path's `H1PoolForwarder.loop` honors it via
      # `H2cUpgrade.execute_upgrade`, handing the socket to
      # `H2HolderCodec` for the H2 phase — which has its own interception
      # support (T009–T011), so routing the upgrade itself through the
      # pool doesn't lose any rule/mock/spy semantics. Without this
      # bypass, tenants with active interception fall to
      # `ByteFaithfulForward` which forwards bytes verbatim; the upstream
      # never honors the h2c Upgrade header and the client sees a plain
      # HTTP/1.1 response instead of a 101. Gated on the tenant actually
      # allowing h2c inbound; otherwise the rule/mock/spy path is more
      # important than the upgrade and interception wins.
      h2c_upgrade_in_initial?(opts) and tenant_allows_h2c_inbound?(tenant_id) ->
        dispatch_h1_via_pool(inbound_socket, ctx, decision, opts)

      # Cut #1 of FR-017a doesn't run rules / mocks / spies in the pool
      # path. Per-tenant flag is computed by `TenantFlags`; when set,
      # dispatch to the legacy `ByteFaithfulForward` which has the
      # runtime per-request rule/mock/spy detection.
      #
      # T100 (Phase G) scaffolding: `:force_streaming_pool_for_interception`
      # bypasses this fallback so the new pool-resident interception path
      # (T101–T103) can be exercised by system_test without flipping
      # tenant flags. Removed by T106 along with `tenant_has_interception?/1`
      # once BFF is retired.
      tenant_has_interception?(tenant_id) and not force_pool_for_interception?() ->
        dispatch_h1_legacy(inbound_socket, ctx, decision, opts)

      true ->
        dispatch_h1_via_pool(inbound_socket, ctx, decision, opts)
    end
  end

  # Peek the connection's first request head and return true iff it's a
  # valid h2c upgrade triplet (`Upgrade: h2c`, `Connection: upgrade`,
  # `HTTP2-Settings: …`). Returns false for any parser shortfall —
  # `initial_data` missing, head not yet complete, or upgrade headers
  # absent — so a parse miss leaves the original dispatch decision
  # unchanged.
  defp tenant_allows_h2c_inbound?(nil), do: false

  defp tenant_allows_h2c_inbound?(tenant_id) when is_binary(tenant_id) do
    MapSet.member?(ReactiveProxy.Settings.get_allowed_inbound_protocols_set(tenant_id), :h2c)
  rescue
    _ -> false
  end

  defp h2c_upgrade_in_initial?(opts) do
    case Keyword.get(opts, :initial_data) do
      nil ->
        false

      <<>> ->
        false

      data when is_binary(data) ->
        parser = Http1RequestParser.new()

        case Http1RequestParser.feed(parser, data) do
          {:complete, %{headers: headers}, _rest} ->
            H2cUpgrade.detect_upgrade?(headers)

          _ ->
            false
        end
    end
  end

  @doc """
  Whether the given tenant has active interception (rules / mocks /
  spies). Public so non-streaming dispatchers (e.g. `Http2Handler` for
  the H2 holder path) can apply the same interception → legacy fallback
  policy that the streaming Forwarder uses.
  """
  @spec tenant_has_interception?(binary() | nil) :: boolean()
  def tenant_has_interception?(nil), do: false

  def tenant_has_interception?(tenant_id) do
    # `has_active_interception` lives in the in-memory `TenantFlags` ETS
    # cache (it's derived from rules / mocks / tests, not stored on the
    # tenant row). Cache miss → compute lazily so the very first request
    # for a tenant after server start still falls back correctly.
    case ReactiveProxy.Settings.TenantFlags.lookup(tenant_id) do
      {:ok, %{has_active_interception: true}} ->
        true

      {:ok, _} ->
        false

      :error ->
        try do
          flags = ReactiveProxy.Settings.TenantFlags.compute(tenant_id)
          ReactiveProxy.Settings.TenantFlags.put(tenant_id, flags)
          Map.get(flags, :has_active_interception, false)
        rescue
          _ -> true
        end
    end
  end

  # FR-017a path — uses H1ConnectionPool for shared upstream connections
  # across inbound conns. Behind a feature flag for canary rollout.
  # Default: off (legacy 1:1 path runs unchanged).
  #
  # Enable globally:
  #     config :reactive_proxy, :streaming_h1_via_pool, true
  # Or per tenant:
  #     # tenant_settings.streaming_h1_via_pool = true
  defp dispatch_h1_via_pool(inbound_socket, ctx, decision, opts) do
    # Scheme parity: TLS inbound (CONNECT-MITM) → TLS upstream; plaintext
    # → plaintext (FR-019b). The dispatcher above us doesn't always set
    # :upstream_scheme in ctx, so derive from the inbound socket type.
    derived_scheme = if tls_inbound?(inbound_socket), do: :https, else: :http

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
          auth_info: Map.get(ctx, :auth_info)
        ],
        opts
      )

    case H1PoolForwarder.handle_connection(inbound_socket, pool_opts) do
      {:ws_fallback, initial_data} ->
        # WebSocket upgrades aren't serviced by the pool path; the
        # pool forwarder returned the bytes it had already read so the
        # legacy byte-faithful path can re-parse the request from byte
        # zero and run the 101 → WebSocketRelay handoff.
        dispatch_h1_legacy(
          inbound_socket,
          ctx,
          decision,
          Keyword.put(opts, :initial_data, initial_data)
        )

      other ->
        other
    end
  end

  defp tls_inbound?(socket) when is_tuple(socket) and elem(socket, 0) == :sslsocket, do: true
  defp tls_inbound?(_), do: false

  # The existing byte-faithful H1 forward path is the streaming H1 path
  # for feature 023 — it parses headers, tees body bytes, opens an
  # upstream connection, and forwards verbatim.
  #
  # `streaming_decision` is threaded through so BFF can allocate an
  # `InspectionBuffer` per-request when the path-selector says
  # `inspection_buffer: :allocate`. T044.
  defp dispatch_h1_legacy(inbound_socket, ctx, decision, opts) do
    ByteFaithfulForward.handle_connection(
      inbound_socket,
      Map.get(ctx, :client_ip, "0.0.0.0"),
      Map.get(ctx, :tenant_id),
      Map.get(ctx, :auth_info),
      Keyword.merge([forwarding_mode: :streaming, streaming_decision: decision], opts)
    )
  end

  # H2 inbound always routes through the holder after T076. The legacy
  # 1:1 `Streaming.H2Codec` path is gone; interception (rules / mocks /
  # spies) was ported into `H2HolderCodec` in 024 T009–T011 so the
  # `tenant_has_interception?` fallback no longer applies here.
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
          upstream_scheme: Map.get(ctx, :upstream_scheme, :https)
        ],
        opts
      )
    )
  end

  # T100 (Phase G) scaffolding: a global Application env that forces the
  # H1 streaming pool path even when the tenant has active interception
  # (rules / mocks / spies). Used by the Phase G port-validation tests
  # in `system_test/h1_pool_interception_port_test.exs` to exercise the
  # pool-resident URL/header mock / rule / body-matcher / spy paths
  # without flipping the tenant's `has_active_interception` flag in the
  # cache. Removed by T106 along with `tenant_has_interception?/1` once
  # `ByteFaithfulForward` is retired.
  defp force_pool_for_interception? do
    Application.get_env(:reactive_proxy, :force_streaming_pool_for_interception, false) == true
  end

  # Feature-flag lookup. Tenant-level setting takes precedence; falls
  # back to the global Application config.
  defp h1_via_pool?(tenant_id) do
    case tenant_setting(tenant_id, :streaming_h1_via_pool) do
      nil -> Application.get_env(:reactive_proxy, :streaming_h1_via_pool, false)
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
