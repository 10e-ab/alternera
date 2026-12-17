defmodule Alternera.Proxy.Streaming.H2Connector do
  @moduledoc """
  Opens a fresh upstream HTTP/2 connection up to the point where it is
  ready to be handed off to an `H2ConnectionHolder` — i.e. the H2
  preface and the initial SETTINGS exchange (peer SETTINGS read, peer
  SETTINGS ACK'd by us, our SETTINGS ACK'd by peer) are complete and
  the socket can be flipped to active mode.

  Used by `H2ConnectionHolder.acquire/5` when no holder exists for the
  upstream key.
  """

  require Logger

  alias Alternera.Proxy.FlowControl.Config, as: FlowControlConfig
  alias Alternera.Proxy.Streaming.H1Connection
  alias Alternera.Proxy.Streaming.H2FrameRouter
  alias Alternera.Proxy.Streaming.H2HpackCodecPair
  alias Alternera.Proxy.Streaming.UpstreamTlsResumption
  alias Alternera.SelfLoopGuard
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SsrfProtection

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @default_connect_timeout 10_000
  @default_handshake_timeout 5_000

  # Bound on a single blocking upstream send. The holder is one GenServer that
  # serializes writes AND inbound-frame processing for every multiplexed stream,
  # so an unbounded `:ssl.send`/`:gen_tcp.send` to an upstream that stops draining
  # would freeze the whole connection (no other stream's frames get processed,
  # and the process can't read the WINDOW_UPDATE that might unblock it).
  # `send_timeout_close: true` tears the socket down on timeout so the holder
  # sees `{:error, :closed}` and cleans up rather than retrying a dead socket.
  @send_timeout 30_000

  # SETTINGS identifiers we advertise (RFC 7540 §6.5.2).
  @settings_enable_push 0x2
  @settings_initial_window_size 0x4
  @settings_max_header_list_size 0x6

  # Cap (and error-path default) for our advertised
  # SETTINGS_INITIAL_WINDOW_SIZE — the per-stream receive window the peer may
  # fill before waiting for our WINDOW_UPDATEs. The RFC default (65,535) caps
  # single-stream download throughput at roughly 65_535/RTT (~3.3 MB/s at
  # 20 ms RTT). 4 MiB matches the holder's connection-window growth target
  # (see `H2ConnectionHolder` — it grows the CONNECTION-level window to the
  # same value at activation) — well below the 16 MiB buffer alarm. The
  # actual advertised value is adaptive: see `initial_stream_recv_window/0`.
  @max_stream_recv_window 4_194_304
  # Floor: never advertise below the RFC default. The lazy WINDOW_UPDATE
  # crediting threshold (a thirty-second of this window, at least half the RFC
  # default, see `H2FlowControl.pace_stream_credit/1`) must stay below the
  # advertised window or the peer's send window can drain to zero before we
  # ever owe a credit (deadlock). MemoryPressure's lowest tier is exactly this
  # value.
  @rfc_default_window 65_535

  @doc """
  The SETTINGS_INITIAL_WINDOW_SIZE we advertise in the initial SETTINGS
  frame. The holder threads this into `H2FlowControl.new/2` as the
  local (our-side) initial stream receive window so recv bookkeeping
  matches what's on the wire.

  Adaptive: sampled from `FlowControlConfig.effective_window_bytes/0` (the
  `MemoryPressure` tier) at CONNECTION ESTABLISHMENT time and clamped to
  `[65_535, 4 MiB]`. Window targets are fixed for a connection's lifetime —
  live connections are never shrunk (retroactive window shrinking is not
  possible in HTTP/2, RFC 7540 §6.9.2); under RAM pressure only NEW
  connections come up with smaller windows. Callers that need the holder's
  bookkeeping to match the advertised value must sample this ONCE and thread
  the same value through `:stream_recv_window` (see
  `H2ConnectionHolder.spawn_new_holder/5`).
  """
  @spec initial_stream_recv_window() :: pos_integer()
  def initial_stream_recv_window do
    effective =
      try do
        FlowControlConfig.effective_window_bytes()
      rescue
        e ->
          Logger.warning(
            "[H2Connector] effective_window_bytes/0 raised #{inspect(e)} — " <>
              "falling back to #{@max_stream_recv_window}"
          )

          @max_stream_recv_window
      end

    cond do
      not is_integer(effective) ->
        Logger.warning(
          "[H2Connector] effective_window_bytes returned non-integer " <>
            "#{inspect(effective)} — using #{@max_stream_recv_window}"
        )

        @max_stream_recv_window

      effective > @max_stream_recv_window ->
        Logger.warning(
          "[H2Connector] effective_window_bytes #{effective} exceeds the " <>
            "#{@max_stream_recv_window} cap — clamping"
        )

        @max_stream_recv_window

      effective < @rfc_default_window ->
        Logger.warning(
          "[H2Connector] effective_window_bytes #{effective} below the RFC " <>
            "default #{@rfc_default_window} — clamping (WINDOW_UPDATE " <>
            "threshold must stay under the advertised window)"
        )

        @rfc_default_window

      true ->
        effective
    end
  end

  @spec open(binary(), pos_integer(), :http | :https, keyword()) ::
          {:ok, :gen_tcp.socket() | :ssl.sslsocket(), keyword(), non_neg_integer(),
           [H2FrameRouter.frame()], binary(), non_neg_integer()}
          | {:error, term()}
  def open(host, port, scheme, opts \\ []) do
    connect_timeout = Keyword.get(opts, :connect_timeout_ms, @default_connect_timeout)
    handshake_timeout = Keyword.get(opts, :handshake_timeout_ms, @default_handshake_timeout)

    # SECURITY (SSRF): the streaming H2 path resolves its upstream from the
    # client-controlled `:authority`, so it must enforce the same SSRF guard the
    # CONNECT tunnel does — otherwise a request to `169.254.169.254` (cloud
    # metadata) or any private/loopback address would be forwarded unchecked.
    #
    # A reverse-proxy holder dials the site's `fixed_upstream`, which a tenant
    # admin typed, not the client. It gets the guard's reverse check
    # (`SsrfProtection.resolve_reverse_upstream/3`): loopback and private
    # upstreams are for the allowlist to admit, and a link-local or metadata
    # address is refused even there. `reverse_trusted?` is part of the H2
    # holder key (see H2ConnectionHolder), so a forward request never reuses a
    # holder that was dialed under the reverse check.
    ssrf_allowlist = SsrfProtection.allowlist()

    #
    # The guard answers with the addresses it checked, and those are what
    # `connect/6` dials; `host` stays the name for SNI, certificate
    # verification and logging.
    ssrf_result =
      ssrf_check(host, port, ssrf_allowlist, Keyword.get(opts, :reverse_trusted?, false))

    # SECURITY (self-loop): refuse a target pointing back at one of the proxy's
    # own listeners. Runs REGARDLESS of reverse_trusted? — a reverse
    # `fixed_upstream` of loopback:8443 must not recurse into the reverse
    # ingress's own H2 listener where the allowlist admits loopback. (H1 has
    # the equivalent guard; the streaming H2 path previously had none.)
    self_loop_result =
      if SelfLoopGuard.points_to_self?(host, port) do
        Logger.warning("[H2Connector] refusing self-loop upstream #{host}:#{port}")
        {:error, {:self_loop, host, port}}
      else
        :ok
      end

    # Adaptive receive window, sampled once per connection (fixed for the
    # connection's lifetime). `H2ConnectionHolder.spawn_new_holder/5` passes
    # the value it sampled so its flow-control bookkeeping matches what we
    # advertise on the wire; direct callers (tests) get a fresh sample.
    stream_recv_window =
      Keyword.get_lazy(opts, :stream_recv_window, &initial_stream_recv_window/0)

    dial_started_us = System.monotonic_time(:microsecond)

    with :ok <- self_loop_result,
         {:ok, targets} <- ssrf_result,
         {:ok, socket, tcp_connect_us} <-
           connect(host, targets, port, scheme, opts, connect_timeout) do
      emit_upstream_handshake(
        scheme,
        System.monotonic_time(:microsecond) - dial_started_us - tcp_connect_us,
        host,
        port,
        opts
      )

      case finish_h2_handshake(socket, scheme, stream_recv_window, handshake_timeout) do
        {:ok, peer_settings, extra_conn_send, trailing_frames, leftover_bytes} ->
          {:ok, socket, peer_settings, extra_conn_send, trailing_frames, leftover_bytes,
           tcp_connect_us}

        {:error, reason} ->
          # Before the close: a bare :closed may hide the alert that caused it.
          reason = harvest_tls_alert(reason, socket, scheme)

          # Close the connected socket on any post-connect handshake failure
          # (preface/SETTINGS exchange) so a failed preface doesn't leak the FD.
          # verify_alpn_h2 also self-closes on its own failures; a second close
          # here is harmless/idempotent.
          _ = close_socket(socket, scheme)

          # Feature 028 (research R3): under TLS 1.3, client-auth rejection
          # arrives AFTER :ssl.connect returns ok — for H2 it surfaces as an
          # alert/close during the preface/SETTINGS exchange. When an
          # identity was presented, classify it so the failure is
          # attributable (FR-012) instead of a generic handshake error.
          classify_settings_error(reason, host, Keyword.get(opts, :client_identity_fp))
      end
    else
      {:error, _} = err -> err
    end
  end

  # Post-connect H2 preface/SETTINGS handshake. Kept separate from `open/4` so a
  # failure in any step returns to a context that still holds the socket and can
  # close it.
  defp finish_h2_handshake(socket, scheme, stream_recv_window, handshake_timeout) do
    with :ok <- verify_alpn_h2(socket, scheme),
         :ok <- send_preface_and_settings(socket, scheme, stream_recv_window),
         {:ok, peer_settings, extra_conn_send, trailing_frames, leftover_bytes} <-
           read_peer_settings(socket, scheme, handshake_timeout),
         :ok <- send_settings_ack(socket, scheme),
         :ok <- await_settings_ack(socket, scheme, handshake_timeout) do
      {:ok, peer_settings, extra_conn_send, trailing_frames, leftover_bytes}
    end
  end

  defp close_socket(socket, :https), do: :ssl.close(socket)
  defp close_socket(socket, :http), do: :gen_tcp.close(socket)

  defp ssrf_check(host, port, allowlist, reverse_trusted?) do
    checked = SsrfProtection.resolve_upstream(host, port, reverse_trusted?, allowlist: allowlist)

    case checked do
      {:ok, targets} ->
        {:ok, targets}

      {:error, reason} ->
        Logger.warning("[H2Connector] SSRF block #{host}:#{port}: #{inspect(reason)}")
        {:error, {:ssrf_blocked, reason}}
    end
  end

  ## ── ALPN check ──────────────────────────────────────────────────────────

  # For TLS upstreams we advertised `h2` in ALPN. If the peer didn't
  # negotiate it (cipher mismatch, server only supports HTTP/1.1, weird
  # CDN configs that fall back), the next bytes after handshake will
  # be HTTP/1.1 — which our H2 frame parser then reads as a giant
  # frame and rejects with `:frame_size_error`. Detecting it here
  # surfaces the real cause to the codec and avoids a misleading
  # parse error. h2c (plaintext prior-knowledge) has no ALPN.
  defp verify_alpn_h2(_socket, :http), do: :ok

  defp verify_alpn_h2(socket, :https) do
    case :ssl.negotiated_protocol(socket) do
      {:ok, "h2"} ->
        :ok

      {:ok, other} ->
        _ = :ssl.close(socket)
        {:error, {:alpn_negotiated_other, other}}

      {:error, :protocol_not_negotiated} ->
        _ = :ssl.close(socket)
        {:error, :alpn_no_h2}

      {:error, reason} ->
        _ = :ssl.close(socket)
        {:error, {:alpn_check_failed, reason}}
    end
  end

  ## ── outbound TLS handshake metric ───────────────────────────────────────

  # Twin of the H1 emit (see h1_connection.ex): the TCP connect is measured
  # separately, so what remains of the dial is the TLS negotiation, which is
  # the quantity the inbound `ssl.client_handshake` event reports.
  defp emit_upstream_handshake(:https, tls_us, host, port, opts) do
    :telemetry.execute(
      [:alternera, :ssl, :upstream_handshake],
      %{duration_us: max(tls_us, 0)},
      %{
        tenant_id: Keyword.get(opts, :tenant_id),
        host: host,
        port: port,
        protocol: :http2
      }
    )

    :ok
  rescue
    _ -> :ok
  end

  defp emit_upstream_handshake(_scheme, _tls_us, _host, _port, _opts), do: :ok

  ## ── connect ─────────────────────────────────────────────────────────────

  defp connect(_host, targets, port, :http, _opts, timeout) do
    started = System.monotonic_time(:microsecond)

    case SsrfProtection.connect_tcp(targets, port, tcp_connect_options(), timeout) do
      {:ok, socket} -> {:ok, socket, System.monotonic_time(:microsecond) - started}
      {:error, _} = err -> err
    end
  end

  defp connect(host, targets, port, :https, opts, timeout) do
    case build_tls_opts(host, opts) do
      {:ok, tls_opts} ->
        # Two-phase connect (TCP, then TLS upgrade) so the TCP connect time
        # is measured separately from TLS negotiation for the outbound row's
        # tcp_connect_duration_us. Equivalent to the one-call
        # :ssl.connect/4 — SNI, verification, and mode are all explicit in
        # tls_opts (see build_tls_opts/2).
        started = System.monotonic_time(:microsecond)

        case SsrfProtection.connect_tcp(targets, port, tcp_connect_options(), timeout) do
          {:ok, tcp_socket} ->
            tcp_us = System.monotonic_time(:microsecond) - started

            # The TCP phase spends part of the single connect budget and the
            # TLS upgrade gets the remainder — the pre-split one-call
            # `:ssl.connect/4` bounded BOTH phases by `timeout`.
            tls_timeout = timeout - div(tcp_us, 1000)

            tls_result =
              if tls_timeout > 0 do
                :ssl.connect(tcp_socket, tls_opts, tls_timeout)
              else
                {:error, :timeout}
              end

            case tls_result do
              {:ok, ssl_socket} ->
                {:ok, ssl_socket, tcp_us}

              {:error, reason} ->
                _ = :gen_tcp.close(tcp_socket)

                reason
                |> CertificateVerifier.scrub_connect_error()
                |> KeyExchangePolicy.explain_dial_error(tls_opts)
                |> classify_connect_error(host, Keyword.get(opts, :client_identity_fp))
            end

          {:error, _} = err ->
            err
        end

      {:error, reason} ->
        # SECURITY (fail-closed TLS): tenant TLS policy unresolved — refuse
        # rather than downgrade to verify_none. See tenant_tls_opts/2.
        Logger.error(
          "[H2Connector] refusing outbound TLS to #{host}: tenant TLS options " <>
            "unavailable (#{inspect(reason)})"
        )

        {:error, {:tls_verification_failed, reason}}
    end
  end

  # When the server's alert and its close race our preface write, the send
  # (or a read) can come back :closed with the alert still unread in the TLS
  # connection — which one wins depends on scheduling, so a loaded node saw a
  # bare :closed where an idle one saw `certificate_required`. Anything but a
  # stored alert leaves the reason as it was.
  defp harvest_tls_alert(reason, socket, :https) when reason in [:closed, :einval] do
    H1Connection.stored_tls_alert(socket) || reason
  end

  defp harvest_tls_alert(reason, _socket, _scheme), do: reason

  # Feature 028: attributable classification of client-certificate
  # rejection (FR-012). TLS 1.2 (and eager 1.3 stacks) reject at
  # :ssl.connect; TLS 1.3 typically rejects during the SETTINGS exchange.
  # Only alerts the SERVER sent us ABOUT A CERTIFICATE are attributable to
  # our client identity — a locally generated alert (e.g. our verification
  # of the upstream's own cert failing with certificate_expired/unknown_ca)
  # shares the same descriptions and must NOT be blamed on the client cert.
  # See `H1Connection.client_cert_rejection_alert?/1`.
  defp classify_connect_error({:tls_alert, _} = reason, host, fp) when not is_nil(fp) do
    if H1Connection.client_cert_rejection_alert?(reason) do
      Logger.warning(
        "[H2Connector] upstream #{host} rejected client certificate #{fp} " <>
          "during handshake (#{inspect(reason)})"
      )

      {:error, {:client_cert_rejected, host, fp}}
    else
      {:error, reason}
    end
  end

  # No identity to present, and the server rejected the handshake with the
  # (TLS 1.3, unambiguous) "you must send a client certificate" alert.
  defp classify_connect_error({:tls_alert, {:certificate_required, _}} = reason, host, nil) do
    log_client_cert_required(host, reason)
    {:error, {:client_cert_required, host}}
  end

  defp classify_connect_error(reason, _host, _fp), do: {:error, reason}

  defp log_client_cert_required(host, reason) do
    Logger.warning(
      "[H2Connector] upstream #{host} demands a client certificate and none " <>
        "is configured for it (#{inspect(reason)}) — upload an upstream client " <>
        "certificate with a matching host pattern"
    )
  end

  defp classify_settings_error(reason, host, fp) when not is_nil(fp) do
    if settings_error_from_rejection?(reason) do
      Logger.warning(
        "[H2Connector] upstream #{host} rejected client certificate #{fp} " <>
          "after handshake (#{inspect(reason)})"
      )

      {:error, {:client_cert_rejected, host, fp}}
    else
      {:error, reason}
    end
  end

  # Identity-less dial whose preface/SETTINGS exchange died on the
  # unambiguous client-auth alert (directly or wrapped by the recv path):
  # the upstream demands a certificate we do not have. Bare :closed stays
  # unclassified here — without the alert it could be anything.
  defp classify_settings_error(reason, host, nil = _fp) do
    case reason do
      {:tls_alert, {:certificate_required, _}} ->
        log_client_cert_required(host, reason)
        {:error, {:client_cert_required, host}}

      {:recv_error, {:tls_alert, {:certificate_required, _}}} ->
        log_client_cert_required(host, reason)
        {:error, {:client_cert_required, host}}

      _other ->
        {:error, reason}
    end
  end

  # Alert/close shapes an mTLS rejection takes during the preface/SETTINGS
  # exchange. Anything else (timeout, protocol errors, ALPN mismatch) is a
  # genuine H2 problem and keeps its own classification.
  #
  # A bare close counts: on a BRAND-NEW connection, before any request, the
  # TLS 1.3 rejection frequently arrives as a close with the alert already
  # consumed. Alerts must additionally be certificate-related AND
  # server-sent — our own verification failure of the upstream's cert
  # shares alert descriptions and is not the client identity's fault.
  defp settings_error_from_rejection?(:closed), do: true
  defp settings_error_from_rejection?({:recv_error, :closed}), do: true

  defp settings_error_from_rejection?({:tls_alert, _} = alert),
    do: H1Connection.client_cert_rejection_alert?(alert)

  defp settings_error_from_rejection?({:recv_error, {:tls_alert, _} = alert}),
    do: H1Connection.client_cert_rejection_alert?(alert)

  defp settings_error_from_rejection?(_), do: false

  # TCP_NODELAY is mandatory for HTTP/2: the protocol relies on prompt
  # delivery of tiny control frames (WINDOW_UPDATE, SETTINGS_ACK, PING).
  # Without it, Nagle's algorithm coalesces these with the next outbound
  # write and waits for delayed-ACK from the peer (~40 ms on Linux),
  # which throttles large-body transfers to ~0.85 MB/s as the
  # WINDOW_UPDATE every ~32 KB stalls upstream from sending more DATA.
  @doc false
  @spec tcp_connect_options() :: list()
  def tcp_connect_options,
    do:
      [
        :binary,
        active: false,
        packet: :raw,
        nodelay: true,
        send_timeout: @send_timeout,
        send_timeout_close: true
      ] ++ read_buffer_option()

  # The size of one read off the upstream socket. The holder reads in active
  # mode, where a delivery is at most the driver's `buffer`: 1,460 bytes by
  # default on Linux and 9,216 on macOS, so a 16 KiB DATA frame woke the
  # holder two to twelve times, and no read ever carried two frames for
  # `H2ConnectionHolder.deliver_data/4` to hand over together. 64 KiB is four
  # frames, the size of one read on the HTTP/1.1 path. It is the driver's
  # user-space buffer only: `recbuf` (SO_RCVBUF) is left alone, so Linux
  # receive autotuning stays on. Set on the TCP dial, which is where a TLS
  # dial takes its transport options from too.
  @read_buffer_bytes 65_536

  defp read_buffer_option do
    if Application.get_env(:alternera, :h2_read_batching, true),
      do: [buffer: @read_buffer_bytes],
      else: []
  end

  # TLS base options for upstream H2. Includes TCP_NODELAY for the same
  # reason as the plaintext path — see tcp_connect_options/0.
  #
  # ALPN advertises BOTH h2 and http/1.1 (like browsers do), even though this
  # connector only ever speaks h2: some TLS frontends (observed on Azure App
  # Service with HTTP/2 disabled) answer an h2-ONLY offer with a fatal
  # `protocol_version` alert instead of RFC 7301's `no_application_protocol`,
  # killing the handshake before the codec's ALPN fallback can engage. With
  # http/1.1 as the second choice the handshake completes, `verify_alpn_h2/2`
  # returns `{:alpn_negotiated_other, "http/1.1"}`, and the H2→H1 bridge
  # fallback serves the request. h2-capable upstreams still pick h2 (ALPN is
  # client-preference-ordered).
  @doc false
  @spec tls_connect_base_options(binary()) :: list()
  def tls_connect_base_options(host) do
    [
      active: false,
      packet: :raw,
      nodelay: true,
      send_timeout: @send_timeout,
      send_timeout_close: true,
      alpn_advertised_protocols: [<<"h2">>, <<"http/1.1">>],
      server_name_indication: String.to_charlist(host),
      versions: [:"tlsv1.3", :"tlsv1.2"]
    ] ++ UpstreamTlsResumption.options()
  end

  defp build_tls_opts(host, opts) do
    # `:binary` is :ssl.connect's shorthand for `mode: :binary`; mixed
    # atom-and-keyword lists are accepted by `:ssl.connect/4` but rejected
    # by `Keyword.merge/2`. Keep `:binary` out of the keyword merge and
    # prepend it once we're done.
    base = tls_connect_base_options(host)
    expected_fp = Keyword.get(opts, :client_identity_fp)

    case tenant_tls_opts(Keyword.get(opts, :tenant_id), host) do
      {:ok, _tenant_opts, actual_fp} when actual_fp != expected_fp ->
        # Feature 028 (FR-010): the identity the store selects NOW differs
        # from the one this holder's key was computed from (config changed
        # between acquire and dial). Connecting would register the holder
        # under the wrong identity key — refuse; the next request
        # re-selects and lands on the right key.
        Logger.warning(
          "[H2Connector] client identity for #{host} changed between acquire " <>
            "and dial (expected #{inspect(expected_fp)}, now #{inspect(actual_fp)}) — " <>
            "refusing dial under a stale holder key"
        )

        {:error, {:client_identity_changed, expected_fp, actual_fp}}

      {:ok, tenant_opts, _actual_fp} ->
        explicit = Keyword.get(opts, :tls_opts, [])

        merged =
          base
          |> Keyword.merge(tenant_opts)
          |> Keyword.merge(explicit)

        # No session is resumed, whatever the merged options say: OTP's
        # ticket store and session cache are shared by every tenant and
        # client identity on the node (see `UpstreamTlsResumption`).
        {:ok, [:binary | UpstreamTlsResumption.enforce(merged)]}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `nil` tenant carries no policy to resolve, so it gets the default one:
  # the peer verified against the system roots and for the hostname
  # (`CertificateVerifier.default_ssl_options/1`). It used to be dialled with
  # verify_none. `get_ssl_options_with_identity/2` already returns
  # {:ok,_,_} | {:error,_} — an {:error,_} (tenant missing / DB error / build
  # failure, NOT the benign no-CA case) fails the connection closed rather
  # than downgrading to verify_none.
  defp tenant_tls_opts(nil, host),
    do: {:ok, CertificateVerifier.default_ssl_options(host), nil}

  defp tenant_tls_opts(tenant_id, host) when is_binary(tenant_id) and is_binary(host) do
    CertificateVerifier.get_ssl_options_with_identity(tenant_id, host)
  end

  ## ── preface + initial SETTINGS ──────────────────────────────────────────

  defp send_preface_and_settings(socket, scheme, stream_recv_window) do
    # Our SETTINGS frame: advertise SETTINGS_INITIAL_WINDOW_SIZE (adaptive,
    # up to 4 MiB — see initial_stream_recv_window/0) so per-stream downloads
    # aren't throttled to 65_535/RTT. The holder's lazy WINDOW_UPDATE
    # crediting (every ~32 KB drained) keeps the window replenished; the
    # larger initial value just stops the window from being the bottleneck.
    # SETTINGS_MAX_HEADER_LIST_SIZE is the limit the holder's decoder puts on
    # a response header list (`H2HpackCodecPair.decode/2`).
    # SETTINGS_ENABLE_PUSH = 0: the holder refuses every PUSH_PROMISE, and at
    # the RFC default of 1 an origin may send them at will, each one costing
    # an HPACK decode and a RST_STREAM.
    settings_payload =
      <<@settings_enable_push::16, 0::32, @settings_initial_window_size::16,
        stream_recv_window::32, @settings_max_header_list_size::16,
        H2HpackCodecPair.max_header_list_size()::32>>

    settings_frame = encode_frame(0x4, 0, 0, settings_payload)

    do_send(socket, scheme, [@h2_preface, settings_frame])
  end

  defp read_peer_settings(socket, scheme, timeout) do
    # Read frames until we see a SETTINGS frame from the peer (RFC 7540
    # §3.5: peer's first frame MUST be a SETTINGS frame, but for
    # robustness we accept anything before it and ignore non-SETTINGS).
    #
    # Bound the TOTAL handshake read, not each recv. `timeout` is the overall
    # handshake budget; passing it straight to every `do_recv` would let a peer
    # that streams non-SETTINGS frames (PING / WINDOW_UPDATE) within each window
    # keep this loop alive forever — the per-recv timeout never fires. Compute
    # one monotonic deadline and clamp each recv to the remaining budget
    # (mirrors `H2ToH1Translator.step_recv_response_head/4`).
    deadline = System.monotonic_time(:millisecond) + timeout
    read_until_settings(socket, scheme, H2FrameRouter.new(), deadline, 0)
  end

  defp read_until_settings(socket, scheme, router, deadline, acc_conn_send) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :settings_timeout}
    else
      do_read_until_settings(socket, scheme, router, deadline, remaining, acc_conn_send)
    end
  end

  defp do_read_until_settings(socket, scheme, router, deadline, remaining, acc_conn_send) do
    case recv_handshake(socket, scheme, router, remaining) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(router, bytes) do
          {:ok, frames, new_router} ->
            {pre, rest} =
              Enum.split_while(frames, &(not match?({:settings, false, _}, &1)))

            case rest do
              [{:settings, false, kw} | trailing] ->
                # W8.5: frames the peer batched WITH its SETTINGS.
                #
                #  * BEFORE the SETTINGS (tolerated per the robustness note
                #    above): recover connection-level WINDOW_UPDATE(0) as a
                #    send-window credit — CloudFront/Cloudflare grow the
                #    client's send window this way.
                #  * AFTER the SETTINGS: return them verbatim as `trailing`
                #    so the holder replays them through its normal frame
                #    handling at init — a PING gets its ACK, a GOAWAY marks
                #    the connection draining, a WINDOW_UPDATE credits the
                #    window (which is why it must NOT also be summed into
                #    `extra_conn_send` — that would double-credit).
                #
                # Plus any buffered partial-frame bytes (`pending`). All of
                # these were previously discarded here and never reached the
                # holder — a missed WINDOW_UPDATE pinned the send window at
                # the 65 535 default and deadlocked large request bodies; a
                # missed GOAWAY left the holder treating a shutting-down
                # connection as healthy.
                # Include credit recovered from earlier SETTINGS-less batches
                # (`acc_conn_send`) — a connection WINDOW_UPDATE(0) that arrived
                # split across reads, before the SETTINGS batch, would otherwise
                # be lost.
                extra_conn_send = acc_conn_send + sum_conn_window_credit(pre)

                # RFC 9113 §6.5.2: the holder stores these values raw (it
                # sizes outgoing frames from peer_max_frame_size), so an
                # out-of-range handshake SETTINGS must fail the connect
                # rather than poison the holder's state.
                case H2FrameRouter.validate_settings(Map.new(kw)) do
                  :ok ->
                    {:ok, kw, extra_conn_send, trailing, H2FrameRouter.pending(new_router)}

                  {:error, code, reason} ->
                    Logger.warning(
                      "[H2Connector] invalid handshake SETTINGS from upstream: #{reason} (code=#{code})"
                    )

                    {:error, {:invalid_peer_settings, reason}}
                end

              [] ->
                # No SETTINGS in this batch (whole batch is pre-SETTINGS frames,
                # e.g. a WINDOW_UPDATE that arrived in its own read). `feed/2`
                # already consumed these frames from the router, so fold their
                # connection-window credit into the accumulator before recursing
                # — otherwise it is discarded and the send window stays pinned.
                read_until_settings(
                  socket,
                  scheme,
                  new_router,
                  deadline,
                  acc_conn_send + sum_conn_window_credit(pre)
                )
            end

          {:error, _} = err ->
            err
        end

      {:error, :timeout} ->
        # The recv was clamped to the remaining handshake budget, so a recv
        # timeout means the overall deadline elapsed — report it as the
        # handshake-level timeout rather than a bare recv timeout.
        {:error, :settings_timeout}

      {:error, _} = err ->
        err
    end
  end

  # F14: a cleartext dial has no ALPN, so the h2c preface is the only way
  # to ask. An HTTP/1.x-only origin reads it as a malformed request and
  # answers with a status line where the server's SETTINGS frame belongs.
  # Name that, rather than letting the frame parser fail on it: the codec
  # bridges the stream to HTTP/1.1 on this reason and `H2AlpnCache`
  # remembers the origin. The check reads the router's buffered bytes with
  # the new ones, so a status line split across reads ("HTT", "P/1.1 400")
  # is still recognised. It is safe at any point: the buffer always starts
  # at a frame boundary, and a frame header starting with "H" declares a
  # length over 4 MiB, past the 16 KiB SETTINGS_MAX_FRAME_SIZE default that
  # holds for the whole connection because `send_preface_and_settings/3`
  # advertises no larger one. Advertise a larger one and this check can
  # misread a real frame. Logged once, by the codec or the H1 door that
  # falls back.
  defp recv_handshake(socket, :http, router, timeout) do
    with {:ok, bytes} <- do_recv(socket, :http, 0, timeout) do
      if String.starts_with?(H2FrameRouter.pending(router) <> bytes, "HTTP/1."),
        do: {:error, :h2c_answered_http1},
        else: {:ok, bytes}
    end
  end

  defp recv_handshake(socket, scheme, _router, timeout), do: do_recv(socket, scheme, 0, timeout)

  # Sum the connection-level (stream 0) WINDOW_UPDATE increments in a batch of
  # pre-SETTINGS frames — recovered as an initial send-window credit for the
  # holder (CloudFront/Cloudflare grow the client's send window this way).
  defp sum_conn_window_credit(frames) do
    Enum.reduce(frames, 0, fn
      {:window_update, 0, inc}, acc -> acc + inc
      _frame, acc -> acc
    end)
  end

  defp send_settings_ack(socket, scheme) do
    do_send(socket, scheme, encode_frame(0x4, 0x1, 0, <<>>))
  end

  # The peer should ACK our SETTINGS. For robustness on this first
  # pass, we do not require the ACK before handoff — the holder will
  # see it as a settings-ack frame and ignore it. We just don't block
  # waiting for it forever.
  defp await_settings_ack(_socket, _scheme, _timeout), do: :ok

  ## ── socket helpers ──────────────────────────────────────────────────────

  defp do_send(socket, :http, data), do: :gen_tcp.send(socket, data)
  defp do_send(socket, :https, data), do: :ssl.send(socket, data)

  defp do_recv(socket, :http, length, timeout), do: :gen_tcp.recv(socket, length, timeout)
  defp do_recv(socket, :https, length, timeout), do: :ssl.recv(socket, length, timeout)

  ## ── frame encoding ──────────────────────────────────────────────────────

  defp encode_frame(type, flags, stream_id, payload) when is_binary(payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end
end
