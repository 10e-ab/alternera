defmodule ReactiveProxy.Proxy.Http2Handler do
  @moduledoc """
  Dispatcher for inbound HTTP/2 connections.

  Peeks the first HEADERS frame, detects self-loop / absolute-URI traps,
  and hands the inbound socket off to `Streaming.H2HolderCodec`. There is
  no other forwarding path: connections that can't be served through the
  holder are closed with `refuse_connection/3`.
  """

  alias ReactiveProxy.Proxy.Authenticator
  alias ReactiveProxy.Proxy.AuthRateLimiter
  alias ReactiveProxy.Proxy.ConnectionAdmission
  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.ConnectionTracker
  alias ReactiveProxy.Proxy.ProxyHelpers
  alias ReactiveProxy.Proxy.Streaming.H2FrameRouter
  alias ReactiveProxy.Proxy.Streaming.H2HolderCodec
  alias ReactiveProxy.Proxy.Streaming.H2HpackCodecPair
  alias ReactiveProxy.Proxy.Streaming.PathSelector
  alias ReactiveProxy.Settings

  require Logger

  # Upper bound on bytes buffered while peeking for the first HEADERS frame.
  # Guards against a client that streams endless non-HEADERS frames without ever
  # opening a stream (the per-read recv timeout doesn't bound total growth).
  @peek_max_bytes 262_144

  # RFC 9113 §6.9.2: every connection's flow-control window starts at 65,535,
  # and §6.9.1 caps it at 2^31-1. The peek tracks the connection window only to
  # CHECK a WINDOW_UPDATE against it — the codec re-derives its own window from
  # the replayed prefix, so nothing here is state the codec inherits.
  @rfc_default_connection_window 65_535
  @h2_max_window 2_147_483_647

  @doc """
  Dispatches an HTTP/2 connection through the streaming holder path
  (`H2HolderCodec` + `H2ConnectionHolder`).

  Peeks the first inbound HEADERS frame to extract `:authority` and detect
  self-loop / absolute-URI traps, then hands the inbound socket and the
  consumed prefix bytes to the holder codec, which checks out a pooled
  upstream stream and runs the connection to its natural close.

  Connections that cannot be served through the holder (the path selector
  answered `:refuse`, an absolute-URI request from an h2c forward-proxy
  client, or a `:authority` self-loop with no usable host header) are
  refused: the inbound socket is closed and `{:error, reason}` returned.
  """
  @spec dispatch_streaming_or_handle(
          socket :: :gen_tcp.socket() | :ssl.sslsocket(),
          tenant_id :: Ecto.UUID.t() | nil,
          opts :: keyword()
        ) :: map() | :ok | {:error, term()}
  def dispatch_streaming_or_handle(socket, tenant_id, opts) do
    protocol = Keyword.get(opts, :protocol, :http2_prior_knowledge)
    path_decision = PathSelector.select(protocol, tenant_id, [])

    case path_decision do
      {:streaming_forward, entry_point} ->
        case claim_and_attempt_streaming_forward(socket, tenant_id, entry_point, opts) do
          {:ok, summary} ->
            summary

          {:error, _reason} = err ->
            # Codec-level failure: H2HolderCodec already logged, sent GOAWAY
            # where applicable, and cleaned up — just propagate.
            err

          {:fallback, reason} ->
            refuse_connection(socket, opts, reason)

          {:fallback_with_replay, reason, _prefix_bytes} ->
            refuse_connection(socket, opts, reason)
        end

      :refuse ->
        refuse_connection(socket, opts, :path_selector_refused)
    end
  end

  # When the holder cannot serve a connection (absolute-URI from an h2c
  # forward-proxy client, `:authority` self-loop with no usable host
  # override, an early read failure before any bytes were consumed, or a
  # tenant whose outbound protocols cannot serve HTTP/2 inbound) the only
  # correct outcome is to close the inbound socket.
  defp refuse_connection(socket, opts, reason) do
    # Level split: `:path_selector_refused` is an operator signal (the
    # tenant's outbound protocols cannot serve HTTP/2 inbound — every H2
    # connection for that tenant is refused until the setting is fixed), so
    # it warrants `warning`. The rest is untrusted-client noise (malformed
    # frames, HPACK garbage, probes); per-connection `warning` there would
    # hand a hostile peer a log-spam amplifier, so it stays `info`.
    level =
      if reason in [
           :path_selector_refused,
           :password_credentials_required,
           :tenant_quota_exceeded,
           :h2c_not_allowed
         ],
         do: :warning,
         else: :info

    Logger.log(level, fn ->
      "[Http2Handler] refusing H2 connection: #{inspect(reason)}" <> refusal_hint(reason)
    end)

    transport = Keyword.get(opts, :socket_type, :gen_tcp)

    # RFC 7540 §6.8: send a GOAWAY before closing so the peer can tell a
    # deliberate policy refusal from a bare TCP/TLS reset (which H2 clients
    # treat as transient and retry indefinitely). A leading empty SETTINGS
    # satisfies §3.5 frame ordering for the pre-handshake refusal paths.
    settings_frame = H2FrameRouter.encode_frame(0x4, 0x0, 0, <<>>)
    goaway_payload = <<0::1, 0::31, goaway_error_code(reason)::32>>
    goaway_frame = H2FrameRouter.encode_frame(0x7, 0x0, 0, goaway_payload)

    _ = do_send(socket, transport, settings_frame <> goaway_frame)

    case transport do
      :ssl -> :ssl.close(socket)
      :gen_tcp -> :gen_tcp.close(socket)
    end

    {:error, reason}
  end

  # ── streaming H2 dispatch (T044) ─────────────────────────────────────────

  # Tenant connection quota for every H2 connection: plain-port and TLS-leg
  # h2c, ALPN h2 inside a CONNECT tunnel, reverse-ingress h2. `tenant_id` is
  # the connection-scoped tenant (IP auth, cert, channel, the tunnel's or the
  # site's), final for the life of the connection — the codec never
  # re-authenticates per stream. Paths that already claimed (CONNECT, a cert
  # or channel identity, Ingress) claim again from the same handler pid,
  # which `claim_tenant_slot/1` treats as a no-op; a nil tenant claims
  # nothing. The codec runs in this process, so the slot lives as long as
  # the connection and is released by ConnectionAdmission's DOWN monitor.
  # Claimed before the inbound row and the server SETTINGS, so a refused
  # connection leaves no row behind.
  defp claim_and_attempt_streaming_forward(inbound_sock, tenant_id, entry_point, opts) do
    case ConnectionAdmission.claim_tenant_slot(tenant_id) do
      :ok ->
        attempt_streaming_forward(inbound_sock, tenant_id, entry_point, opts)

      {:error, :tenant_quota_exceeded} ->
        {:fallback, :tenant_quota_exceeded}
    end
  end

  # Read inbound bytes until we see the first HEADERS frame, decode just
  # enough HPACK to extract :authority + :scheme, then hand off to
  # `H2HolderCodec.handle_connection/2` with all the buffered raw bytes
  # as `:prefix_bytes`.
  defp attempt_streaming_forward(inbound_sock, tenant_id, entry_point, opts) do
    transport = Keyword.get(opts, :socket_type, :gen_tcp)
    remaining = Keyword.get(opts, :remaining_data, <<>>)
    client_ip = Keyword.get(opts, :client_ip)
    auth_info = Keyword.get(opts, :auth_info, %{})
    connection_id = Keyword.get(opts, :connection_id)

    # Register a message-based drain target: the streaming codec runs in THIS
    # process, and ConnectionTracker's phase-1 graceful shutdown sends it
    # `:graceful_shutdown` (codec answers with GOAWAY(NO_ERROR) + drain).
    # Without a target, streaming H2 connections fell through to the
    # tracker's force-kill catch-all — whose `:shutdown` exit the codec's
    # trap_exit loop swallowed, leaving them undrainable AND unkillable.
    if connection_id do
      ConnectionTracker.set_shutdown_target(
        connection_id,
        {:http2, self()}
      )

      # Every forward h2 entry (ALPN h2, h2c prior knowledge, h2c upgrade,
      # h2 inside CONNECT) arrives here with its tenant resolved, and not all
      # of them pass a quota claim — so the tag that lets disabling the
      # tenant close this connection is set here, once for all of them.
      ConnectionTracker.set_tenant(connection_id, tenant_id)
    end

    Logger.debug(fn ->
      "[StreamingH2Forward] attempt: entry_point=#{inspect(entry_point)} " <>
        "tenant=#{inspect(tenant_id)} initial_remaining_bytes=#{byte_size(remaining)}"
    end)

    # Inbound-connection recording. HTTPS+ALPN paths record the row during
    # the TLS handshake / auth and carry the id through `auth_info`; h2c
    # prior-knowledge has `auth_info: %{}`, so record now for that case and
    # keep `inbound_connections` ahead of anything that links to it. May
    # still be nil (tenant-less / insert failure) — nil is threaded through
    # unchanged rather than substituted, see `dispatch_peeked_headers`.
    inbound_connection_id =
      case Map.get(auth_info, :inbound_connection_id) do
        id when is_binary(id) ->
          id

        _ ->
          record_inbound_h2_connection(
            inbound_sock,
            transport,
            tenant_id,
            client_ip,
            connection_id,
            Keyword.get(opts, :ip_auth_info, %{})
          )
      end

    # Send server SETTINGS up-front so the peek loop can answer PINGs
    # inline (RFC 7540 §3.5 forbids non-SETTINGS frames before the
    # server's SETTINGS during the handshake — Mint enforces this on the
    # client side). The holder codec is signalled via
    # `initial_settings_sent: true` so it doesn't re-send.
    _ =
      do_send(
        inbound_sock,
        transport,
        H2HolderCodec.initial_server_settings_iodata(tenant_id)
      )

    # Phase 1: consume inbound bytes until the first HEADERS frame so we can
    # peek at :authority.
    case read_until_first_headers(inbound_sock, transport, remaining) do
      {:ok, prefix_bytes, authority, scheme, path, host_header, proxy_auth} ->
        Logger.debug(fn ->
          "[StreamingH2Forward] peeked HEADERS: scheme=#{inspect(scheme)} " <>
            "authority=#{inspect(authority)} host=#{inspect(host_header)} " <>
            "path=#{inspect(path)} prefix_size=#{byte_size(prefix_bytes)}"
        end)

        cond do
          password_owed_and_unmet?(opts, proxy_auth) ->
            # The connection's cert established identity but its registration is
            # `auth_match: :all` with `:password` still owed. `refuse_connection/3`
            # answers with SETTINGS + GOAWAY(HTTP_1_1_REQUIRED) on the right
            # transport and closes — H2's nearest equivalent of the H1 leg's 407.
            {:fallback, :password_credentials_required}

          Keyword.get(opts, :authenticate_first_headers, false) ->
            with {:ok, tenant_id, entry_point, inbound_connection_id, auth_info} <-
                   authenticate_first_headers(inbound_sock, transport, proxy_auth, opts) do
              dispatch_peeked_headers(
                inbound_sock,
                transport,
                tenant_id,
                entry_point,
                prefix_bytes,
                authority,
                scheme,
                path,
                host_header,
                client_ip,
                inbound_connection_id,
                auth_info
              )
            end

          true ->
            dispatch_peeked_headers(
              inbound_sock,
              transport,
              tenant_id,
              entry_point,
              prefix_bytes,
              authority,
              scheme,
              path,
              host_header,
              client_ip,
              inbound_connection_id,
              auth_info
            )
        end

      {:error, reason} ->
        # Failure BEFORE consuming bytes: socket gets closed by refuse_connection.
        {:fallback, reason}
    end
  end

  # An h2c connection whose source address resolved no proxy user and that
  # has no other identity — on the plain port, or on the TLS leg without a
  # client certificate or relay channel (`HttpProxyServer` sets
  # `authenticate_first_headers: true` on both). A preface carries no
  # headers, so the first HEADERS frame is the earliest point a credential
  # exists; it authenticates the connection, and later streams ride on it
  # (as a certificate does on the TLS leg). Nothing has gone upstream yet,
  # so every check the front door would have run for an IP-authenticated
  # tenant runs here, in the same order: inbound protocol, codec path,
  # quota, then the inbound row. A failure is refused with
  # GOAWAY(HTTP_1_1_REQUIRED): a compliant client retries over HTTP/1.1 and
  # gets the 407 (or 429) that carries the actual answer.
  defp authenticate_first_headers(inbound_sock, transport, proxy_auth, opts) do
    client_ip = Keyword.get(opts, :client_ip)
    headers = if proxy_auth, do: %{"proxy-authorization" => proxy_auth}, else: %{}

    # A blocked source is turned away before its credential is checked, the
    # same order the H1 front door uses — otherwise h2c would be an unmetered
    # password oracle beside a rate-limited HTTP/1.1.
    if AuthRateLimiter.blocked?(client_ip) do
      {:fallback, :h2c_auth_rate_limited}
    else
      case Authenticator.authenticate(headers, client_ip) do
        {:ok, _user_id, %{tenant_id: tenant_id} = auth_info} when is_binary(tenant_id) ->
          admit_authenticated_h2c(inbound_sock, transport, tenant_id, auth_info, opts)

        _ ->
          AuthRateLimiter.record_failure(client_ip)
          {:fallback, :h2c_unauthenticated}
      end
    end
  end

  defp admit_authenticated_h2c(inbound_sock, transport, tenant_id, auth_info, opts) do
    protocol = Keyword.get(opts, :protocol, :http2_prior_knowledge)

    with :ok <- check_h2c_inbound_allowed(tenant_id, opts),
         {:streaming_forward, entry_point} <- PathSelector.select(protocol, tenant_id, []),
         :ok <- ConnectionAdmission.claim_tenant_slot(tenant_id) do
      correct_advertised_max_streams(inbound_sock, transport, tenant_id)

      inbound_connection_id =
        record_authenticated_inbound(inbound_sock, transport, tenant_id, auth_info, opts)

      auth_info = Map.put(auth_info, :inbound_connection_id, inbound_connection_id)
      {:ok, tenant_id, entry_point, inbound_connection_id, auth_info}
    else
      :refuse -> {:fallback, :path_selector_refused}
      {:error, :tenant_quota_exceeded} -> {:fallback, :tenant_quota_exceeded}
      {:fallback, _reason} = refused -> refused
    end
  end

  # The TLS leg recorded its row's transport facts (TLS version, cipher, the
  # endpoint certificate) at handshake and holds them as `{:pending, attrs}`
  # until a tenant is known; materialize that row rather than record a second,
  # bare one. The plain port has no pending row and records here.
  defp record_authenticated_inbound(inbound_sock, transport, tenant_id, auth_info, opts) do
    case Keyword.get(opts, :pending_inbound) do
      {:pending, _attrs} = pending ->
        ConnectionRecorder.materialize_pending_inbound(
          pending,
          tenant_id,
          ProxyHelpers.auth_method_to_string(Map.get(auth_info, :method)),
          auth_info
        )

      nil ->
        record_inbound_h2_connection(
          inbound_sock,
          transport,
          tenant_id,
          Keyword.get(opts, :client_ip),
          Keyword.get(opts, :connection_id),
          auth_info
        )
    end
  end

  defp check_h2c_inbound_allowed(tenant_id, opts) do
    if MapSet.member?(Settings.get_allowed_inbound_protocols_set(tenant_id), :h2c) do
      :ok
    else
      Logger.warning(
        "Protocol not allowed: tenant=#{tenant_id} protocol=h2c " <>
          "client_ip=#{Keyword.get(opts, :client_ip)}"
      )

      {:fallback, :h2c_not_allowed}
    end
  end

  # The server SETTINGS went out before the peek, sized for no tenant. The
  # codec starts from the tenant's value and only ever re-advertises a CHANGE,
  # so if the two differ, tell the client now — otherwise a tenant whose
  # `inbound_http2_max_concurrent_streams` is below the default would never
  # have it advertised.
  defp correct_advertised_max_streams(inbound_sock, transport, tenant_id) do
    sent = H2HolderCodec.initial_max_concurrent_streams(nil)
    wanted = H2HolderCodec.initial_max_concurrent_streams(tenant_id)

    if wanted != sent do
      frame = H2FrameRouter.encode_frame(0x4, 0x0, 0, <<0x3::16, wanted::32>>)

      case do_send(inbound_sock, transport, frame) do
        :ok ->
          :ok

        {:error, reason} ->
          # The codec's first write will hit the same dead socket and close
          # the connection; nothing more to do here than say so.
          Logger.info("[Http2Handler] SETTINGS correction not sent: #{inspect(reason)}")
      end
    end

    :ok
  end

  # `auth_match: :all` with `:password`: the request must carry credentials
  # resolving to the SAME proxy user the certificate identified (029 contract
  # §8). Uses `resolve_password_credentials/1`, NOT `authenticate/2` — the
  # full policy evaluation cannot see the certificate and would wrongly
  # re-fail the already-satisfied `:client_cert` method.
  defp password_owed_and_unmet?(opts, proxy_auth) do
    case Keyword.get(opts, :require_password_user_id) do
      nil ->
        false

      user_id ->
        case Authenticator.resolve_password_credentials(%{
               "proxy-authorization" => proxy_auth
             }) do
          {:ok, ^user_id} -> false
          _other -> true
        end
    end
  end

  defp dispatch_peeked_headers(
         inbound_sock,
         transport,
         tenant_id,
         entry_point,
         prefix_bytes,
         authority,
         scheme,
         path,
         host_header,
         client_ip,
         inbound_connection_id,
         auth_info
       ) do
    # Forward-proxy h2c clients (and absolute-URI HTTP/1.1→h2c upgrades)
    # send `:authority` = proxy's own listening address with the upstream
    # encoded as an absolute URI in `:path`. The byte-faithful path
    # normally resolves upstream from `:authority`, which here points at
    # the proxy itself; routing through that would loop. For these
    # requests we hand off to the holder unchanged and let
    # `H2HolderCodec.do_open_upstream_stream/5` rewrite `:path` /
    # `:authority` / `:scheme` per-request from the absolute URI before
    # HPACK re-encoding upstream. Byte-faithfulness of the request target
    # is lost (same trade-off the retired parse-reserialize path made);
    # body and other headers are preserved.
    #
    # `:authority` self-loop WITHOUT an absolute-URI `:path` is also
    # recoverable when a usable host header is present: we override the
    # upstream target with the host header and the holder forwards the
    # request byte-faithfully.
    cond do
      absolute_uri_path?(path) ->
        Logger.debug(fn ->
          "[StreamingH2Forward] absolute-URI in :path — deferring to " <>
            "holder for per-request rewrite " <>
            "(path=#{inspect(path)} authority=#{inspect(authority)})"
        end)

        run_streaming_or_close(
          inbound_sock,
          transport,
          tenant_id,
          entry_point,
          authority,
          scheme,
          prefix_bytes,
          client_ip,
          inbound_connection_id,
          auth_info
        )

      authority_points_to_self?(authority) ->
        dispatch_self_loop_authority(
          usable_host_override(host_header),
          inbound_sock,
          transport,
          tenant_id,
          entry_point,
          authority,
          scheme,
          prefix_bytes,
          client_ip,
          inbound_connection_id,
          auth_info,
          host_header
        )

      true ->
        run_streaming_or_close(
          inbound_sock,
          transport,
          tenant_id,
          entry_point,
          authority,
          scheme,
          prefix_bytes,
          client_ip,
          inbound_connection_id,
          auth_info,
          forward_proxy_host_override(entry_point, authority, host_header)
        )
    end
  end

  # `:authority` self-loop handling: forward via the host-header override when
  # one is usable, otherwise refuse with a replay-able fallback.
  defp dispatch_self_loop_authority(
         nil,
         _inbound_sock,
         _transport,
         _tenant_id,
         _entry_point,
         authority,
         _scheme,
         prefix_bytes,
         _client_ip,
         _inbound_connection_id,
         _auth_info,
         host_header
       ) do
    Logger.debug(fn ->
      "[StreamingH2Forward] :authority resolves to proxy itself and no usable " <>
        "host header — refusing " <>
        "(authority=#{inspect(authority)} host=#{inspect(host_header)})"
    end)

    {:fallback_with_replay, :authority_self_loop, prefix_bytes}
  end

  defp dispatch_self_loop_authority(
         override,
         inbound_sock,
         transport,
         tenant_id,
         entry_point,
         authority,
         scheme,
         prefix_bytes,
         client_ip,
         inbound_connection_id,
         auth_info,
         host_header
       ) do
    Logger.debug(fn ->
      "[StreamingH2Forward] :authority resolves to proxy itself; using host " <>
        "header for upstream resolution (host=#{inspect(host_header)})"
    end)

    run_streaming_or_close(
      inbound_sock,
      transport,
      tenant_id,
      entry_point,
      authority,
      scheme,
      prefix_bytes,
      client_ip,
      inbound_connection_id,
      auth_info,
      override
    )
  end

  # The reason alone is not actionable for the refusals an operator can
  # actually cause by configuration. `:password_credentials_required` in
  # particular is reachable with everything working exactly as designed, so
  # the line has to say what to change.
  # A SETTINGS frame the peek loop refused carries its own §6.5.2 error code
  # (PROTOCOL_ERROR / FLOW_CONTROL_ERROR) — answering that with
  # HTTP_1_1_REQUIRED would tell the client to retry over HTTP/1.1 when the
  # problem is its own settings.
  defp goaway_error_code({:invalid_settings, code, _reason}), do: code

  # A framing or compression error the peek's router caught is exactly that —
  # not "this connection cannot be served as H2". Answering it with
  # HTTP_1_1_REQUIRED told the peer to retry over HTTP/1.1 for a mistake that
  # HTTP/1.1 will not fix, and left the two doors disagreeing about the same
  # bytes: the codec answers PROTOCOL_ERROR / COMPRESSION_ERROR on the reverse
  # listener while the forward door said 0x0D (candidate #21).
  #
  # `:header_block_too_large` maps to PROTOCOL_ERROR rather than
  # ENHANCE_YOUR_CALM deliberately: that is what `H2HolderCodec.feed_inbound/2`
  # answers for it, and lockstep is the point of this map. (`feed_inbound/2`
  # used to answer PROTOCOL_ERROR for EVERY router error, including
  # `:frame_size_error`; it now splits that one out to 0x06 to match the line
  # below, per RFC 9113 §4.2.)
  # Over the tenant's connection quota: ENHANCE_YOUR_CALM (0x0B), the code
  # `ReverseProxy.Ingress` refuses an over-quota h2 connection with, so the two
  # doors answer the same quota the same way. HTTP_1_1_REQUIRED would send the
  # client to HTTP/1.1, which answers 503 for the same quota.
  defp goaway_error_code(:tenant_quota_exceeded), do: 0x0B

  defp goaway_error_code({:frame_parse, :frame_size_error}), do: 0x06
  defp goaway_error_code({:frame_parse, _reason}), do: 0x01
  defp goaway_error_code({:hpack_decode, reason}), do: H2HpackCodecPair.error_code(reason)

  # The connection-level errors the peek answers itself (F15). Same codes the
  # codec would have produced had it been the one to see the frame — the two
  # H2 endpoints on our side of a forward-door connection must not disagree.
  defp goaway_error_code(:client_push_promise), do: 0x01
  defp goaway_error_code(:window_update_zero_increment), do: 0x01
  defp goaway_error_code(:connection_window_overflow), do: 0x03
  defp goaway_error_code({:idle_stream, _frame_kind}), do: 0x01
  defp goaway_error_code({:idle_priority_error, :frame_size}), do: 0x06
  defp goaway_error_code({:idle_priority_error, _reason}), do: 0x01

  # Everything else genuinely means "we cannot serve this connection as
  # streaming H2" — no codec for it, credentials owed, no `:authority`, a peek
  # that never found a request, a dead socket. HTTP_1_1_REQUIRED (0x0D) is the
  # honest answer there, matching `send_h2_goaway_close/1` and the holder
  # codec's `@h2_http1_1_required`.
  defp goaway_error_code(_reason), do: 0x0D

  defp refusal_hint(:path_selector_refused),
    do: " (the tenant's outbound protocols cannot serve HTTP/2 inbound)"

  defp refusal_hint(:password_credentials_required) do
    " — the client certificate identified a proxy user whose `auth_match: :all` " <>
      "still owes `:password`, and the first HEADERS frame carried no matching " <>
      "`proxy-authorization`. HTTP/2 has no head for a byte-relay tunnel to inject " <>
      "credentials into (HPACK cannot be spliced), so this combination is not " <>
      "satisfiable over h2c behind a verbatim relay: give the h2c traffic a proxy " <>
      "user whose methods are cert-only (or `auth_match: :any`), or have the client " <>
      "itself send `proxy-authorization` in its request headers"
  end

  defp refusal_hint(:tenant_quota_exceeded),
    do: " (the tenant is at its max_concurrent_connections)"

  defp refusal_hint(_reason), do: ""

  defp absolute_uri_path?(path) when is_binary(path) do
    String.starts_with?(path, "http://") or String.starts_with?(path, "https://")
  end

  defp absolute_uri_path?(_), do: false

  # A forward-proxy h2c client's `:authority` is whatever address it dialed
  # the PROXY at — which equals the proxy's own address only when it connected
  # to us directly. Behind the companion byte relay it is the relay's address,
  # so `authority_points_to_self?/1` (port-only, against OUR port) cannot see
  # the loop, and dialing the authority sends the request back into the relay
  # and round again. `host` is where the client actually wants to go — the
  # convention this proxy already honours on the self-loop branch — so on the
  # forward-proxy entry points a DIFFERING host header decides the upstream.
  #
  # This cannot capture a well-formed origin request: HTTP/2 forbids a `host`
  # that disagrees with `:authority` (RFC 9113 §8.3.1). The MITM/ALPN entry
  # point is excluded outright — there `:authority` IS the origin.
  defp forward_proxy_host_override(entry_point, authority, host_header)
       when entry_point in [:h2_cleartext, :h2_upgrade] do
    case usable_host_override(host_header) do
      nil -> nil
      ^authority -> nil
      override -> override
    end
  end

  defp forward_proxy_host_override(_entry_point, _authority, _host_header), do: nil

  # Returns true when the H2 `:authority` pseudo-header's port matches the
  # proxy's own listening port. Mint clients that connect to the proxy via
  # `Mint.HTTP2.connect(:http, host, proxy_port)` set `:authority` to the
  # connect target, so without this check the byte-faithful path would open
  # an upstream socket back to the proxy's own listener and recurse.
  #
  # Detection is intentionally port-only: there is no legitimate scenario in
  # which a request reaching this proxy would have a real upstream listening
  # on the same port the proxy itself uses (regardless of hostname).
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
        # http, 443 for https). The proxy's plaintext h2c listener never
        # binds to a default port, so a bare-host :authority cannot collide.
        false
    end
  end

  defp authority_points_to_self?(_), do: false

  # The proxy's actual listening port. Mirrors the lookup used at listener
  # startup (http_proxy_server.ex `get_security_config/2`):
  # `:proxy` (runtime env-var overrides) → `:proxy_defaults` (config.exs).
  defp actual_proxy_port do
    proxy_config = Application.get_env(:reactive_proxy, :proxy, [])
    proxy_defaults = Application.get_env(:reactive_proxy, :proxy_defaults, [])
    Keyword.get(proxy_config, :port, Keyword.get(proxy_defaults, :port, 8888))
  end

  defp run_streaming_or_close(
         inbound_sock,
         _transport,
         tenant_id,
         entry_point,
         _authority,
         scheme,
         prefix_bytes,
         client_ip,
         inbound_connection_id,
         auth_info,
         upstream_authority_override \\ nil
       ) do
    # T076: H2 inbound always goes through the holder. The holder codec
    # manages its own pooled upstream connections via
    # `H2ConnectionHolder.acquire/5` and extracts the upstream target from
    # each request's `:authority` pseudo-header — no need for the dispatcher
    # to pre-resolve + connect upstream.
    #
    # `upstream_authority_override` is set ONLY when the caller detected a
    # self-loop on `:authority` and substituted a host-header value (Mint
    # h2c forward-proxy pattern). For the normal case it stays nil and the
    # holder uses each request's own :authority — important for H2
    # connections that serve multiple hosts on one TCP connection.
    run_holder_codec(
      inbound_sock,
      tenant_id,
      entry_point,
      scheme,
      prefix_bytes,
      client_ip,
      inbound_connection_id,
      auth_info,
      upstream_authority_override
    )
  end

  defp run_holder_codec(
         inbound_sock,
         tenant_id,
         entry_point,
         scheme,
         prefix_bytes,
         client_ip,
         inbound_connection_id,
         auth_info,
         upstream_authority_override
       ) do
    base_opts = [
      tenant_id: tenant_id,
      client_ip: client_ip,
      upstream_scheme: scheme,
      entry_point: entry_point,
      # nil when no `inbound_connections` row exists (tenant-less or a failed
      # insert). Pass it through as nil: the codec's `is_binary/1` guards then
      # correctly skip the settings / refusal / close writes, and the
      # http_exchange rows record an honest nil instead of a dangling id.
      inbound_connection_id: inbound_connection_id,
      prefix_bytes: prefix_bytes,
      # Per-proxy-user auth context — the codec reads it for mock/spy version
      # pinning, record opt-out, and auth_method / proxy_user_id on recordings.
      # Without threading it here every H2 exchange saw `auth_info: nil`.
      auth_info: auth_info,
      # SETTINGS was sent up-front in `attempt_streaming_forward` so the
      # HEADERS-peek loop could answer inline PINGs (RFC 7540 §3.5).
      initial_settings_sent: true,
      # ...and the peek loop answered every control frame inside the prefix
      # (SETTINGS + PING ACKs) — apply them on replay, answer none twice.
      prefix_control_answered: true
    ]

    opts =
      if upstream_authority_override do
        Keyword.put(base_opts, :upstream_authority_override, upstream_authority_override)
      else
        base_opts
      end

    case H2HolderCodec.handle_connection(inbound_sock, opts) do
      {:ok, summary} when is_map(summary) -> {:ok, summary}
      # The codec logged and cleaned up before returning — forward the error
      # faithfully instead of burying it inside a success tuple.
      {:error, _} = err -> err
    end
  end

  # Record the inbound TCP connection on the byte-faithful H2 path. Called
  # only when the caller's `auth_info` doesn't already carry an
  # `inbound_connection_id` — i.e. h2c prior-knowledge (HTTPS+ALPN records
  # during the TLS auth flow). Returns the new id or nil on tenant-less /
  # error paths so the holder can still run without linking exchanges.
  defp record_inbound_h2_connection(
         _sock,
         _transport,
         nil,
         _client_ip,
         _connection_id,
         _auth_info
       ),
       do: nil

  defp record_inbound_h2_connection(
         socket,
         transport,
         tenant_id,
         client_ip,
         connection_id,
         auth_info
       ) do
    client_port = h2_peer_port(socket, transport)

    ConnectionRecorder.record_inbound_open(
      %{
        connection_id: to_string(connection_id || "unknown"),
        connection_type: :http2,
        client_ip: client_ip,
        client_port: client_port,
        target_host: nil,
        target_port: nil,
        tenant_id: tenant_id
      }
      |> Map.merge(ConnectionRecorder.proxy_user_attrs(auth_info))
      |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
    )
  rescue
    e ->
      Logger.error("[Http2Handler] failed to record inbound H2 connection: #{inspect(e)}")
      nil
  end

  defp h2_peer_port(socket, :ssl) do
    case :ssl.peername(socket) do
      {:ok, {_, port}} -> port
      _ -> nil
    end
  end

  defp h2_peer_port(socket, :gen_tcp) do
    case :inet.peername(socket) do
      {:ok, {_, port}} -> port
      _ -> nil
    end
  end

  # Returns `{:ok, prefix_bytes, authority, scheme, path, host_header,
  # proxy_auth}` — every byte read, replayed verbatim to the codec as
  # `:prefix_bytes`. The codec is told `prefix_control_answered: true`
  # because this loop answered the control frames inside them (see
  # `answer_control_frames_inline/3`).
  defp read_until_first_headers(sock, transport, already_buffered) do
    do_read_until_first_headers(
      sock,
      transport,
      already_buffered,
      already_buffered,
      H2FrameRouter.new(),
      H2HpackCodecPair.new(4096, 4096),
      @rfc_default_connection_window
    )
  end

  # `cumulative` — every byte read from inbound, replayed verbatim to the
  # forwarder via `handle_upgrade_takeover`'s prefix argument.
  # `new_bytes` — only the bytes not yet fed to the parser; passed to
  # `H2FrameRouter.feed/2` (which keeps its own internal accumulator).
  defp do_read_until_first_headers(sock, transport, cumulative, new_bytes, router, codec, window) do
    case H2FrameRouter.feed(router, new_bytes) do
      {:ok, frames, router_after} ->
        with {:ok, window} <- answer_control_frames_inline(sock, transport, frames, window) do
          case find_authority(frames, codec) do
            {:ok, authority, scheme, path, host_header, proxy_auth, _codec_after} ->
              {:ok, cumulative, authority, scheme, path, host_header, proxy_auth}

            :not_found when byte_size(cumulative) > @peek_max_bytes ->
              # Bound the pre-HEADERS accumulator: a client that streams an endless
              # run of valid non-HEADERS frames (PING/SETTINGS/WINDOW_UPDATE) while
              # never opening a stream would otherwise grow `cumulative` without
              # limit (the 5s recv timeout is per-read and resets each chunk),
              # exhausting BEAM memory. Initial control frames before HEADERS are
              # tiny, so this cap is generous.
              {:error, :peek_limit_exceeded}

            :not_found ->
              case do_recv(sock, transport, 5_000) do
                {:ok, more} ->
                  do_read_until_first_headers(
                    sock,
                    transport,
                    cumulative <> more,
                    more,
                    router_after,
                    codec,
                    window
                  )

                {:error, reason} ->
                  {:error, {:recv_for_headers, reason}}
              end

            {:error, reason} ->
              {:error, reason}
          end
        end

      {:error, reason} ->
        {:error, {:frame_parse, reason}}
    end
  end

  # Until the first HEADERS this loop IS the H2 endpoint, so the two control
  # frames a client may legitimately wait on are answered here, in wire order:
  #
  #   * RFC 7540 §6.7: a non-ACK PING MUST be answered with PING+ACK. A
  #     client (e.g. `Mint.HTTP2`) that pings before opening a stream would
  #     otherwise sit in our `do_recv` until timeout.
  #   * RFC 9113 §6.5.3: SETTINGS MUST be ACKed immediately. A client that
  #     completes the handshake before opening a stream (h2spec, strict
  #     nghttp2-based tooling) waits for this ACK before sending any request —
  #     while we waited for the request. Deadlock, F13.
  #
  # The values are NOT applied here — the codec applies them when it replays
  # `cumulative`, and is told not to answer them a second time. But they ARE
  # validated here: an ACK asserts the settings were applied (§6.5.3), so
  # ACKing values §6.5.2 requires us to reject would tell the peer two
  # contradictory things, and the reverse door — which has no peek — answers
  # such a frame with GOAWAY alone. Returns `{:error, {:invalid_settings,
  # code, reason}}` so `refuse_connection/3` sends GOAWAY with the
  # validator's own error code.
  # The peek is a second, minimal H2 endpoint standing in front of the codec
  # until the first HEADERS names an `:authority`. It answers PING and SETTINGS
  # in wire order (F13) and validates SETTINGS before ACKing them — and, since
  # F15, it also ANSWERS the connection-level errors it used to pass through
  # and ignore. Ignoring them is not harmless deferral: the frames that trigger
  # these cases are never followed by a HEADERS, so the codec that would have
  # caught them never starts and the peer waits out its timeout.
  #
  # The accumulator carries the connection-level send window (a CHECK only —
  # the codec re-derives its own from the replayed prefix) and whether a HEADERS
  # has been seen, which is what turns the idle-stream rules off: everything
  # after the first HEADERS belongs to the codec, but control frames in the same
  # batch must still be answered here, because the codec is told the whole
  # prefix was already answered (`prefix_control_answered: true`).
  defp answer_control_frames_inline(sock, transport, frames, window) do
    frames
    |> Enum.reduce_while({:ok, window, false}, &answer_one_control_frame(sock, transport, &1, &2))
    |> case do
      {:ok, window, _headers_seen?} -> {:ok, window}
      {:error, _reason} = err -> err
    end
  end

  defp answer_one_control_frame(sock, transport, frame, {:ok, _window, _headers_seen?} = acc) do
    answer_frame(frame, sock, transport, acc)
  end

  defp answer_frame({:ping, false, payload}, sock, transport, acc) do
    # PING frame: length=8, type=0x6, flags=0x1 (ACK), stream_id=0.
    _ = do_send(sock, transport, H2FrameRouter.encode_frame(0x6, 0x1, 0, payload))
    {:cont, acc}
  end

  defp answer_frame({:settings, false, settings}, sock, transport, acc) do
    case H2FrameRouter.validate_settings(Map.new(settings)) do
      :ok ->
        # SETTINGS frame: length=0, type=0x4, flags=0x1 (ACK), stream_id=0.
        _ = do_send(sock, transport, H2FrameRouter.encode_frame(0x4, 0x1, 0, <<>>))
        {:cont, acc}

      {:error, code, reason} ->
        {:halt, {:error, {:invalid_settings, code, reason}}}
    end
  end

  # RFC 9113 §8.2: a client MUST NOT send PUSH_PROMISE (h2spec `8.2/1`).
  defp answer_frame({:push_promise, _sid, _promised_id, _block}, _sock, _transport, _acc) do
    {:halt, {:error, :client_push_promise}}
  end

  # §6.9: an increment of 0 is a PROTOCOL_ERROR — at the connection level a
  # connection error (h2spec `6.9/1`).
  defp answer_frame({:window_update, 0, 0}, _sock, _transport, _acc) do
    {:halt, {:error, :window_update_zero_increment}}
  end

  # §6.9.1: a connection window pushed above 2^31-1 is a FLOW_CONTROL_ERROR
  # (h2spec `6.9.1/2`, which needs two frames to get there — hence a running
  # total rather than a per-frame check).
  defp answer_frame(
         {:window_update, 0, increment},
         _sock,
         _transport,
         {:ok, window, headers_seen?}
       ) do
    if window + increment > @h2_max_window do
      {:halt, {:error, :connection_window_overflow}}
    else
      {:cont, {:ok, window + increment, headers_seen?}}
    end
  end

  # The first HEADERS ends the idle period; `find_authority/2` takes it from
  # here. Keep answering control frames after it, but stop applying the
  # idle-stream rules — a POST arrives as HEADERS + DATA in one batch, and
  # that DATA is perfectly legal.
  defp answer_frame(
         {:headers, _sid, _end_stream?, _end_headers?, _block},
         _sock,
         _transport,
         {:ok, window, _headers_seen?}
       ) do
    {:cont, {:ok, window, true}}
  end

  # A HEADERS whose priority field depends on itself (§5.3.1) still ends the
  # idle period — the codec answers the per-stream RST once dispatched; here
  # it only must not be mistaken for an idle-stream violation.
  defp answer_frame(
         {:headers_priority_error, _sid, _block},
         _sock,
         _transport,
         {:ok, window, _headers_seen?}
       ) do
    {:cont, {:ok, window, true}}
  end

  # §5.1: before any HEADERS, every stream on this connection is idle, and a
  # DATA / RST_STREAM / stream-level WINDOW_UPDATE on an idle stream is a
  # connection PROTOCOL_ERROR. The codec holds the same rule (F23) but only
  # starts once a HEADERS has named an upstream — and these cases never send
  # one (h2spec `5.1/{1,2,3}`, `6.4/2`).
  defp answer_frame({:data, _sid, _es?, _payload, _flow}, _sock, _transport, {:ok, _w, false}) do
    {:halt, {:error, {:idle_stream, :data}}}
  end

  defp answer_frame({:rst_stream, _sid, _code}, _sock, _transport, {:ok, _w, false}) do
    {:halt, {:error, {:idle_stream, :rst_stream}}}
  end

  defp answer_frame({:window_update, _sid, _increment}, _sock, _transport, {:ok, _w, false}) do
    {:halt, {:error, {:idle_stream, :window_update}}}
  end

  # §5.3.1 (a stream that depends on itself) and §6.3 (a length other than 5
  # octets) are STREAM errors the codec answers with RST_STREAM — but before
  # the first HEADERS every stream on this connection is idle, and §6.4
  # forbids RST_STREAM on an idle stream. `H2HolderCodec` escalates exactly
  # this case to the connection error it has to be; the peek must too, and for
  # the same reason as the idle-stream rules above: these frames are never
  # followed by a HEADERS, so the codec that would have answered them never
  # starts and the peer waits out its own timeout (h2spec `5.3.1/2`).
  defp answer_frame({:priority_error, _sid, reason}, _sock, _transport, {:ok, _w, false}) do
    {:halt, {:error, {:idle_priority_error, reason}}}
  end

  defp answer_frame(_other, _sock, _transport, acc), do: {:cont, acc}

  defp do_send(sock, :gen_tcp, data), do: :gen_tcp.send(sock, data)
  defp do_send(sock, :ssl, data), do: :ssl.send(sock, data)

  defp find_authority(frames, codec) do
    # A HEADERS with a self-dependent priority field (§5.3.1 stream error)
    # still carries the request head — peek the authority from it like any
    # HEADERS so the codec gets dispatched and answers the per-stream RST
    # itself, instead of the peek loop waiting for a frame that never comes.
    frames =
      Enum.map(frames, fn
        {:headers_priority_error, sid, hbf} -> {:headers, sid, false, true, hbf}
        other -> other
      end)

    result =
      Enum.reduce_while(frames, {:not_found, codec}, fn
        {:headers, _stream_id, _end_stream, _end_headers, hbf}, {_, codec} ->
          case H2HpackCodecPair.decode(codec, hbf) do
            {:ok, headers, codec_after} ->
              authority = pseudo(headers, ":authority")
              scheme = pseudo(headers, ":scheme") || "http"
              path = pseudo(headers, ":path") || "/"
              # Mint h2c proxy clients set `:authority` to their connect
              # target (the proxy itself) and put the real upstream in
              # the `host` request header. We extract host here so the
              # caller can use it as upstream when `:authority` is self.
              host_header = regular_header(headers, "host")
              # The TLS leg's `auth_match: :all` password extra is checked
              # against this — H2's equivalent of the H1 head's
              # `Proxy-Authorization` (029 contract §8).
              proxy_auth = regular_header(headers, "proxy-authorization")

              # `H2HpackCodecPair` normalizes an INDEXED empty value (HPACK
              # static index 1 is an empty `:authority`) from `nil` to `""`,
              # so a bare truthiness check would admit an empty authority and
              # dispatch it as a dial to host "" — a malformed request blamed
              # on the upstream. Absent and empty are both refused here.
              if authority in [nil, ""] do
                {:halt, {:error, :missing_authority}}
              else
                {:halt, {:ok, authority, scheme, path, host_header, proxy_auth, codec_after}}
              end

            {:error, reason} ->
              {:halt, {:error, {:hpack_decode, reason}}}
          end

        _other, acc ->
          {:cont, acc}
      end)

    case result do
      {:ok, _, _, _, _, _, _} = ok -> ok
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

  defp do_recv(sock, :gen_tcp, timeout), do: :gen_tcp.recv(sock, 0, timeout)
  defp do_recv(sock, :ssl, timeout), do: :ssl.recv(sock, 0, timeout)
end
