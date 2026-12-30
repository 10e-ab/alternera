defmodule Alternera.Proxy.Streaming.WebSocketUpgrade do
  @moduledoc """
  WebSocket 101 upgrade handshake for the streaming H1 codec path.

  Feature 024 Phase G T104: ports the WS upgrade flow out of
  `ByteFaithfulForward` so the streaming `H1PoolForwarder` no longer
  has to bail to BFF on `Connection: upgrade`. The post-101 bidirectional
  byte relay was already implemented in `Streaming.WebSocketRelay`; this
  module owns the handshake (open upstream, forward request bytes, read
  upstream's 101, write to inbound, hand sockets to the relay).

  ## Design — why a fresh raw socket, not the H1 pool

  A successful WS upgrade hijacks the upstream socket for the rest of
  the relay's lifetime. The `H1ConnectionPool` worker contract requires
  the worker socket to be returned to the pool drained and reusable —
  we have neither property after a 101. So we open a dedicated raw
  upstream connection per WS session (matching what BFF did for
  feature 021's byte-faithful path). One outbound TCP/TLS per active
  WS session is the inherent shape of WebSocket forwarding.

  ## Byte fidelity

  The client's request bytes (parsed.raw — request line + headers +
  blank line) are forwarded verbatim, preserving `Sec-WebSocket-Key`,
  `Sec-WebSocket-Version`, `Sec-WebSocket-Protocol`,
  `Sec-WebSocket-Extensions`, and any subprotocol-specific headers.
  The upstream's response head is forwarded to the inbound verbatim
  too, including its `Sec-WebSocket-Accept` (computed by the upstream
  from the client's key — we don't validate or recompute it; that's
  the client's contract with the upstream, mirroring BFF behavior).

  ## Validation

  Before contacting upstream we revalidate the four RFC 6455 §4.2.1
  upgrade preconditions on the parsed request:

    * `Connection` contains `upgrade` (case-insensitive)
    * `Upgrade` equals `websocket` (case-insensitive)
    * `Sec-WebSocket-Key` present
    * `Sec-WebSocket-Version` present

  H1PoolForwarder's `upgrade_from/2` (parse-time) already gates on the
  first two; the latter two are validated here so we can reject
  malformed upgrades with `400 Bad Request` without bothering upstream.

  Tenant WS-protocol allow-listing (`:ws` / `:wss`) is checked at the
  HttpProxyServer dispatcher layer (the inbound listener accepts the
  connection only if the tenant allows that protocol); we do not
  re-check here, matching the streaming path's existing assumption.
  """

  require Logger

  alias Alternera.DataRedactor
  alias Alternera.HeaderUtils
  alias Alternera.HttpUtils
  alias Alternera.Proxy.AuthRenewal
  alias Alternera.Proxy.BridgePolicy
  alias Alternera.Proxy.CertificateErrorRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.CorrelationHeader
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.ExchangeMetadata
  alias Alternera.Proxy.Hops
  alias Alternera.Proxy.HttpExchangeRecorder
  alias Alternera.Proxy.Interceptors.PipelineHook
  alias Alternera.Proxy.Interceptors.SimulationHook
  alias Alternera.Proxy.RecordedClient
  alias Alternera.Proxy.RequestEnvironment
  alias Alternera.Proxy.Response
  alias Alternera.Proxy.ReverseHeaders
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.Streaming.H1ChunkedDecoder
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.HeaderFold
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.Proxy.Streaming.SpyInjection
  alias Alternera.Proxy.Streaming.Termination
  alias Alternera.Proxy.Streaming.UpstreamTlsResumption
  alias Alternera.Proxy.Streaming.WebSocketRelay
  alias Alternera.Proxy.UpstreamFailure
  alias Alternera.Proxy.WebSocketFrameRecorder
  alias Alternera.Proxy.WebSocketRecorder
  alias Alternera.SelfLoopGuard
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SsrfProtection

  @upstream_handshake_recv_timeout_ms 10_000
  @max_response_head_bytes 64 * 1024

  @type state :: %{
          required(:inbound_socket) => :gen_tcp.socket() | :ssl.sslsocket(),
          required(:inbound_transport) => :tcp | :tls,
          required(:tenant_id) => binary() | nil,
          required(:upstream_scheme) => :http | :https,
          optional(any) => any
        }

  @type parsed :: %{
          required(:headers) => [{binary(), binary()}],
          required(:host) => binary(),
          required(:port) => pos_integer(),
          optional(any) => any
        }

  @doc """
  Drive a WebSocket upgrade end-to-end from a parsed inbound request.

  Returns `:ok` (post-relay; both sockets closed by the relay) or
  `{:error, reason}` on handshake failure. On error, the inbound socket
  has already received a `4xx`/`5xx` response; the caller should close
  inbound and exit its loop.
  """
  @spec upgrade_and_relay(state(), parsed()) :: :ok | {:error, term()}
  def upgrade_and_relay(state, parsed) do
    # The session signs in here and is not asked again: a change to its
    # client closes it (`ConnectionTracker.close_client_connections/2`).
    # Tagged before the upstream is dialed, so a change made while the
    # handshake is in flight reaches it too.
    ConnectionTracker.tag_current_client(auth_info_field(state, :client_id))

    # Capture timing up-front so every terminal arm can emit an
    # http_exchange row for the upgrade attempt (FR-019k contract:
    # every WS upgrade — success OR failure — leaves an http_exchange
    # row with status 101 / 4xx / 5xx as appropriate).
    requested_at = DateTime.utc_now()
    started_us = System.monotonic_time(:microsecond)

    # Feature 026 (T026): reverse-proxy mode. `state.reverse` (nil on the
    # forward path) carries the matched site's config — see the T022/T023
    # twin in `H1PoolForwarder`: `%{site_id:, fixed_upstream: %{scheme:,
    # host:, port:}, host_header_policy:, forward_headers:, client_ip:}`.
    # The site's FIXED upstream is the dial target, never the client's
    # Host/target derivation. `H1PoolForwarder.apply_reverse_baseline/2`
    # normally already stamped `parsed.host/port` (and `init_state/2` the
    # scheme) before handing off here, so this re-application is an
    # idempotent no-op on that path — but re-deriving from `state.reverse`
    # keeps the invariant local: a reverse WS upgrade can NEVER dial a
    # client-chosen origin, regardless of caller ordering.
    case reverse_dial_override(state) do
      :forward ->
        do_upgrade_and_relay(state, parsed, requested_at, started_us)

      {:ok, scheme, host, port} ->
        state = Map.put(state, :upstream_scheme, scheme)
        parsed = %{parsed | host: host, port: port}
        do_upgrade_and_relay(state, parsed, requested_at, started_us)

      :no_upstream ->
        Logger.info(
          "[WebSocketUpgrade] no pipeline answered the handshake for " <>
            "#{recording_path_and_query(parsed) |> elem(0)}#{reverse_log_suffix(state)}, " <>
            "an answer-only site: 404"
        )

        send_error(state, 404)

        safe_record_upgrade_exchange(
          state,
          parsed,
          404,
          %{},
          requested_at,
          started_us,
          "Not Found",
          termination: {:proxy_refused, :no_upstream}
        )

        emit_ws_upgrade_failed(state, :no_upstream, 404, started_us)
        {:error, :no_upstream}

      {:error, bad} ->
        # Reverse mode with a malformed fixed_upstream: fail CLOSED. Falling
        # through to the Host-derived target would turn the reverse listener
        # into an open proxy for exactly the misconfigured site.
        Logger.error(
          "[WebSocketUpgrade] reverse mode with invalid fixed_upstream " <>
            "#{inspect(bad)}#{reverse_log_suffix(state)} — refusing upgrade"
        )

        failure_body = "Reverse proxy site upstream configuration is invalid"
        send_error(state, 502, failure_body)

        safe_record_upgrade_exchange(
          state,
          parsed,
          502,
          %{},
          requested_at,
          started_us,
          failure_body,
          termination: {:proxy_error, :internal_error}
        )

        emit_ws_upgrade_failed(state, :invalid_reverse_config, 502, started_us)
        {:error, :invalid_reverse_config}
    end
  end

  defp do_upgrade_and_relay(state, parsed, requested_at, started_us) do
    with :ok <- validate_request(parsed),
         :ok <- check_ws_inbound_allowed(state),
         :ok <- check_ws_outbound_allowed(state),
         {:ok, upstream, transport} <- open_upstream(state, parsed),
         {:ok, request_bytes} <- upstream_request_bytes(state, parsed, upstream, transport),
         :ok <- send_request_to_upstream(upstream, transport, request_bytes),
         {:ok, head_bytes, rest, status} <- recv_upstream_response_head(upstream, transport),
         :ok <- expect_status_101(status, head_bytes, rest, upstream, transport),
         :ok <- expect_websocket_answer(parsed, head_bytes, upstream, transport) do
      # Past the 101 the upstream socket is open and ours to close on any
      # inbound-side failure — the outer `else` arms never bind `upstream`.
      # Forward the 101 head + carryover inside a nested `with` so a failed
      # inbound send closes the upstream instead of leaking the FD.
      client_carryover = Map.get(state, :recv_buffer, <<>>)

      head_bytes = with_answer_fields(state, head_bytes)

      with :ok <- send_to_inbound(state, head_bytes),
           :ok <- maybe_send_carryover(state, rest),
           :ok <- maybe_send_client_carryover(upstream, transport, client_carryover) do
        # T104 follow-up: WS-session recording. Build the session row + the
        # two per-direction frame recorders before handing the sockets to
        # the relay. On relay completion, finalize stats + close reason.
        response_headers = parse_response_headers(head_bytes)

        relay_opts =
          state
          |> build_relay_recorders(parsed, response_headers)
          |> seed_u2c_carryover(rest)
          |> seed_c2u_carryover(client_carryover)
          |> maybe_put_drain_timeout(state)
          |> put_close_on_recording_stop(state)

        # Record the 101 handshake exchange BEFORE the relay starts so the
        # row lands even if the relay process crashes mid-session.
        safe_record_upgrade_exchange(
          state,
          parsed,
          101,
          response_headers,
          requested_at,
          started_us
        )

        # Feature 033 (contract C1): the handshake is done — everything after
        # this point is session time, so the upgrade span closes here.
        emit_ws_upgrade_stop(state, started_us)

        # `session_id` is nil when `build_relay_recorders/3` bailed (WS
        # recording unavailable). Sessions and bytes stay measurable
        # regardless, so telemetry gets a synthetic id rather than dropping
        # the session — only per-message counts depend on the recorder.
        session_id = Keyword.get(relay_opts, :session_id)
        telemetry_session_id = session_id || untracked_session_id()
        emit_ws_session_start(state, telemetry_session_id)

        simulated = state |> Map.get(:auth_info) |> Simulated.of()
        if simulated, do: SimulationHook.watch_end(simulated, self())

        relayed =
          WebSocketRelay.relay(
            state.inbound_socket,
            normalize_upstream(upstream, transport),
            relay_opts
          )

        if simulated, do: SimulationHook.unwatch_end(simulated, self())

        case relayed do
          {:ok, summary} ->
            finalize_session_recording(session_id, summary)
            emit_ws_session_stop(state, telemetry_session_id, summary)
            # Relay has closed both sockets. Signal `:ok` so the caller
            # (H1PoolForwarder.loop) exits cleanly without trying to
            # close the inbound a second time.
            :ok

          {:error, reason} = err ->
            # Relay setup failed before it armed/took ownership of the sockets
            # (its docstring: errors return without launching sub-processes and
            # without closing). The upstream socket is still ours — close it so
            # the FD isn't leaked under rapid WS upgrade-then-fail bursts. The
            # inbound socket is closed by the caller (H1PoolForwarder) on `err`.
            close_upstream(upstream, transport)

            failed_summary = %{
              bytes_client_to_upstream: 0,
              bytes_upstream_to_client: 0,
              close_reason: :error
            }

            finalize_session_recording(session_id, failed_summary)
            emit_ws_session_stop(state, telemetry_session_id, failed_summary)

            Logger.warning("[WebSocketUpgrade] relay setup failed: #{inspect(reason)}")
            err
        end
      else
        {:error, reason} = err ->
          # A post-101 send failed (101/carryover to inbound, or client
          # carryover to upstream) — close the upstream socket we own so it
          # isn't leaked. `close_upstream/2` on an already-closed socket is
          # harmless, so the upstream-send helper having closed it first is
          # fine.
          close_upstream(upstream, transport)
          Logger.warning("[WebSocketUpgrade] post-101 send failed: #{inspect(reason)}")

          safe_record_upgrade_exchange(state, parsed, 502, %{}, requested_at, started_us, <<>>,
            termination: {:inbound_send_failed, reason}
          )

          emit_ws_upgrade_failed(state, :post_101_send_failed, 502, started_us)
          err
      end
    else
      # A 401 to an Authorize step's token: renewed, the handshake is made
      # once more on a new upstream connection; not, the client gets the
      # 401 as below.
      {:error, {:upstream_status, 401, _head, _rest}} = error ->
        case renew_token(state, parsed) do
          {:renewed, parsed} ->
            do_upgrade_and_relay(state, parsed, requested_at, started_us)

          {:passed, parsed} ->
            handle_upgrade_error(error, state, parsed, requested_at, started_us)
        end

      {:error, _} = error ->
        handle_upgrade_error(error, state, parsed, requested_at, started_us)
    end
  end

  # The handshake carries the token an Authorize step wrote and the
  # upstream rejected it (`Proxy.AuthRenewal`): the token is renewed and
  # written into the head, once per handshake. The upgrade request has no
  # body, so it can always go again.
  defp renew_token(state, parsed) do
    directives =
      case Map.get(parsed, :metadata) do
        %ExchangeMetadata{directives: directives} -> directives
        _none -> %{}
      end

    with nil <- Map.get(parsed, :auth_renewal),
         {:ok, entry, _rejected} <- AuthRenewal.renewable(directives, parsed.headers, 401) do
      trace_id = Map.get(parsed, :trace_id) || Map.get(parsed, :exchange_record_id)

      with {:ok, headers, directive} <-
             AuthRenewal.renew(state.tenant_id, entry, parsed.headers, trace_id: trace_id),
           {:ok, block} <-
             AuthRenewal.replace_in_block(
               parsed.headers_block,
               AuthRenewal.authorization(headers)
             ) do
        AuthRenewal.resent(state.tenant_id, entry)
        {:renewed, renewed_parsed(parsed, headers, block, directive)}
      else
        # The renewed token cannot go in the head the handshake is sent from.
        :not_found ->
          AuthRenewal.not_resent(
            state.tenant_id,
            entry,
            "the handshake head has no Authorization line to renew; the client gets the 401"
          )

          {:passed, put_renewal(parsed, :failed)}

        {:error, _detail} ->
          {:passed, put_renewal(parsed, :failed)}
      end
    else
      _not_renewed -> {:passed, parsed}
    end
  end

  # The renewal hands back the list an Authorize step wrote, which may spell
  # a name its own way: `parsed.headers` holds the names lower case, as
  # every reader of it expects, and the block keeps the client's spelling.
  defp renewed_parsed(parsed, headers, block, directive) do
    lower =
      Enum.map(headers, fn {name, value} ->
        {HeaderUtils.entering_name(to_string(name)), value}
      end)

    parsed
    |> Map.merge(%{headers: lower, headers_block: block})
    |> put_renewal(:renewed)
    |> Map.update!(:metadata, fn meta ->
      %{meta | directives: Map.merge(meta.directives, directive)}
    end)
  end

  defp put_renewal(parsed, outcome) do
    parsed = Map.put(parsed, :auth_renewal, outcome)

    case Map.get(parsed, :metadata) do
      %ExchangeMetadata{} = meta ->
        Map.put(parsed, :metadata, ExchangeMetadata.put(meta, :auth_renewal, outcome))

      _none ->
        parsed
    end
  end

  # Terminal error handling for a failed upgrade: each clause maps a step-specific
  # error tag to the client response + recorded http_exchange status (FR-019k) and
  # returns the original {:error, _}. Extracted so `upgrade_and_relay/2`'s `with`
  # keeps a single-arm `else` instead of a 7-clause error map inline.
  # Feature 033: every terminal arm is also a failed upgrade for the metrics
  # aggregator. Emitting once here — rather than once per clause — keeps the
  # event and the wire status derived from the SAME mapping
  # (`ws_failure_class/1`), so the two can't drift apart.
  defp handle_upgrade_error(error, state, parsed, requested_at, started_us) do
    {reason, status} = ws_failure_class(error)
    emit_ws_upgrade_failed(state, reason, status, started_us)
    do_handle_upgrade_error(error, state, parsed, requested_at, started_us)
  end

  # Wire status + reason tag per terminal arm. MUST stay in lockstep with the
  # `do_handle_upgrade_error/5` clauses below.
  defp ws_failure_class({:error, :invalid_ws_request}), do: {:invalid_ws_request, 400}
  defp ws_failure_class({:error, :ws_not_allowed}), do: {:ws_not_allowed, 403}
  defp ws_failure_class({:error, {:upstream_connect, _}}), do: {:upstream_connect, 502}
  defp ws_failure_class({:error, {:upstream_send, _}}), do: {:upstream_send, 502}
  defp ws_failure_class({:error, {:upstream_recv, _}}), do: {:upstream_recv, 500}

  defp ws_failure_class({:error, {:upstream_status, status, _head, _rest}}),
    do: {:upstream_status, status}

  defp ws_failure_class({:error, reason}) when is_atom(reason), do: {reason, 502}

  defp ws_failure_class({:error, reason}) when is_tuple(reason) and tuple_size(reason) > 0 do
    case elem(reason, 0) do
      tag when is_atom(tag) -> {tag, 502}
      _ -> {:unknown, 502}
    end
  end

  defp ws_failure_class(_), do: {:unknown, 502}

  defp do_handle_upgrade_error(
         {:error, :invalid_ws_request},
         state,
         parsed,
         requested_at,
         started_us
       ) do
    # Malformed handshake — RFC 6455 §4.2.2 says respond with 400.
    send_error(state, 400)

    safe_record_upgrade_exchange(state, parsed, 400, %{}, requested_at, started_us, <<>>,
      termination: {:proxy_refused, :request_framing}
    )

    {:error, :invalid_ws_request}
  end

  defp do_handle_upgrade_error({:error, :ws_not_allowed}, state, parsed, requested_at, started_us) do
    # Tenant's `allowed_inbound_protocols` excludes ws/wss: a 403 naming
    # the refusal in the words every door uses for it, recorded as sent.
    body = BridgePolicy.refusal_body(:inbound_protocol_not_allowed)
    send_error(state, 403, body)

    safe_record_upgrade_exchange(state, parsed, 403, %{}, requested_at, started_us, body,
      termination: {:proxy_refused, :refused_policy}
    )

    {:error, :ws_not_allowed}
  end

  defp do_handle_upgrade_error(
         {:error, {:upstream_connect, reason}},
         state,
         parsed,
         requested_at,
         started_us
       ) do
    Logger.warning(
      "[WebSocketUpgrade] upstream connect failed #{parsed.host}:#{parsed.port}" <>
        "#{reverse_log_suffix(state)} #{inspect(reason)}"
    )

    # Parity with the HTTP paths (H1PoolForwarder.handle_tls_failure,
    # H2HolderCodec.maybe_record_upstream_tls_error): a certificate failure
    # on a WSS upstream lands in the Certificate Errors monitor, and both
    # the wire and the recorded row carry the concrete reason instead of a
    # bare "Bad Gateway".
    maybe_record_ws_tls_error(state, parsed, reason)
    failure_body = UpstreamFailure.dial_failure_body(parsed.host, parsed.port, reason)
    send_error(state, 502, failure_body)

    safe_record_upgrade_exchange(state, parsed, 502, %{}, requested_at, started_us, failure_body,
      termination: reason
    )

    {:error, {:upstream_connect, reason}}
  end

  defp do_handle_upgrade_error(
         {:error, {:upstream_send, reason}},
         state,
         parsed,
         requested_at,
         started_us
       ) do
    Logger.warning("[WebSocketUpgrade] upstream send failed: #{inspect(reason)}")

    failure_body =
      "WebSocket upgrade failed for #{parsed.host}:#{parsed.port} - " <>
        "could not send the upgrade request (#{UpstreamFailure.describe(reason)})"

    send_error(state, 502, failure_body)

    safe_record_upgrade_exchange(state, parsed, 502, %{}, requested_at, started_us, failure_body,
      termination: {:upstream_send_failed, reason}
    )

    {:error, {:upstream_send, reason}}
  end

  defp do_handle_upgrade_error(
         {:error, {:upstream_recv, reason}},
         state,
         parsed,
         requested_at,
         started_us
       ) do
    # We connected (TLS handshake succeeded) and sent the upgrade, but
    # the upstream closed / timed out before sending a response head.
    # That's an upgrade-handshake failure at the application layer, NOT
    # a transport/connect failure — surface it as 500, reserving 502 for
    # "couldn't reach upstream". The distinction lets a client (and the
    # WSS-verification tests) tell a TLS/connect failure apart from a
    # reachable-but-uncooperative upstream.
    Logger.warning("[WebSocketUpgrade] upstream recv failed: #{inspect(reason)}")

    failure_body =
      "WebSocket upgrade failed for #{parsed.host}:#{parsed.port} - upstream " <>
        "accepted the connection but sent no upgrade response " <>
        "(#{UpstreamFailure.describe(reason)})"

    send_error(state, 500, failure_body)

    safe_record_upgrade_exchange(state, parsed, 500, %{}, requested_at, started_us, failure_body,
      termination: reason
    )

    {:error, {:upstream_recv, reason}}
  end

  # The upstream was reached and answered, but not with a 101.
  #
  # With no pipeline on the request, its answer is the client's as it is:
  # the head and the bytes that came with it go out as received, so the
  # client sees a 401 with its `WWW-Authenticate`, a 403, a 429, a redirect.
  #
  # With a pipeline on the request it is not. The response steps do not run
  # on a handshake, and any client can dress a plain GET as one (four
  # headers), so relayed as received the answer would reach the client
  # around the steps that remove a header or rewrite a body on the way out:
  #
  #   * A 2xx is no answer to a handshake at all: the upstream served the
  #     request as the plain one it is. The client gets a 502.
  #   * Any other status goes out with the fields a WebSocket client acts on
  #     (`@declined_fields`) and no body.
  #
  # The exchange is recorded as the client got it, then the connection
  # closes.
  defp do_handle_upgrade_error(
         {:error, {:upstream_status, status, head_bytes, rest}},
         state,
         parsed,
         requested_at,
         started_us
       ) do
    case declined_answer(parsed, status) do
      :as_received ->
        Logger.info(
          "[WebSocketUpgrade] upstream returned #{status}, not 101 — forwarding response, refusing upgrade"
        )

        head_bytes = with_answer_fields(state, head_bytes)
        _ = send_to_inbound(state, head_bytes)
        _ = maybe_send_carryover(state, rest)

        response_headers = parse_response_headers(head_bytes)

        # What the client received is recorded with it. Any client can dress a
        # plain request as an upgrade, and an upstream that does not speak
        # WebSocket answers it in full: without the body the exchange row says a
        # 200 came back and not what was in it.
        safe_record_upgrade_exchange(
          state,
          parsed,
          status,
          response_headers,
          requested_at,
          started_us,
          declined_body(response_headers, rest)
        )

      :head_only ->
        Logger.info(
          "[WebSocketUpgrade] upstream returned #{status}, not 101 — forwarding its status " <>
            "without the body (the request has pipelines), refusing upgrade"
        )

        head = with_answer_fields(state, declined_head(head_bytes))
        _ = send_to_inbound(state, head)

        safe_record_upgrade_exchange(
          state,
          parsed,
          status,
          parse_response_headers(head),
          requested_at,
          started_us,
          <<>>
        )

      :refused ->
        Logger.warning(
          "[WebSocketUpgrade] upstream answered the handshake with #{status}, as a plain " <>
            "request#{reverse_log_suffix(state)}: answering 502"
        )

        failure_body =
          "WebSocket upgrade failed for #{parsed.host}:#{parsed.port} - the upstream " <>
            "answered #{status}, not as a WebSocket server"

        send_error(state, 502, failure_body)

        safe_record_upgrade_exchange(
          state,
          parsed,
          502,
          %{},
          requested_at,
          started_us,
          failure_body,
          termination: {:upstream_aborted, :upstream_protocol_error}
        )
    end

    {:error, {:upstream_status, status}}
  end

  # The upstream answered 101 but not as a WebSocket server
  # (`expect_websocket_answer/4`); it was closed and logged there.
  defp do_handle_upgrade_error(
         {:error, {:invalid_switch, _reason}} = err,
         state,
         parsed,
         requested_at,
         started_us
       ) do
    failure_body =
      "WebSocket upgrade failed for #{parsed.host}:#{parsed.port} - the upstream " <>
        "switched protocols without a valid WebSocket answer"

    send_error(state, 502, failure_body)

    safe_record_upgrade_exchange(state, parsed, 502, %{}, requested_at, started_us, failure_body,
      termination: {:upstream_aborted, :upstream_protocol_error}
    )

    err
  end

  defp do_handle_upgrade_error({:error, reason} = err, state, parsed, requested_at, started_us) do
    Logger.warning(
      "[WebSocketUpgrade] handshake failed#{reverse_log_suffix(state)}: #{inspect(reason)}"
    )

    failure_body =
      "WebSocket upgrade failed for #{parsed.host}:#{parsed.port} - " <>
        UpstreamFailure.describe(reason)

    send_error(state, 502, failure_body)

    safe_record_upgrade_exchange(state, parsed, 502, %{}, requested_at, started_us, failure_body,
      termination: reason
    )

    err
  end

  # The upstream's head as it wrote it, but for a draft call's fields
  # (`DraftCall.answer_fields/1`), which take the place of its own, and for a
  # field that names what ran, which only the proxy may write.
  defp with_answer_fields(state, head_bytes) do
    fields = state |> Map.get(:auth_info) |> DraftCall.answer_fields()
    [status_line | lines] = :binary.split(head_bytes, HeaderUtils.crlf(), [:global])
    lines = Enum.reduce(DraftCall.replaced(fields), lines, &drop_header_lines(&2, &1))
    added = Enum.map(fields, fn {name, value} -> "#{name}: #{value}" end)
    Enum.join([status_line | added ++ lines], "\r\n")
  end

  defp declined_answer(parsed, status) do
    case Map.get(parsed, :metadata) do
      %ExchangeMetadata{pipelines: [_ | _]} when status in 200..299 -> :refused
      %ExchangeMetadata{pipelines: [_ | _]} -> :head_only
      _no_pipeline -> :as_received
    end
  end

  # What a declined upgrade's head keeps for the client when the request
  # has pipelines: how to sign in, where to go, when to come back, which
  # version to speak.
  @declined_fields ~w(www-authenticate location retry-after sec-websocket-version date)

  # The upstream's status line and its `@declined_fields` lines as it wrote
  # them (a folded line stays with its field), then a body of no length on
  # a connection that closes.
  defp declined_head(head_bytes) do
    [status_line | lines] = :binary.split(head_bytes, HeaderUtils.crlf(), [:global])

    {kept, _keeping?} =
      Enum.reduce(lines, {[], false}, fn
        "", {acc, _keeping?} ->
          {acc, false}

        <<c, _::binary>> = line, {acc, keeping?} when c in [?\s, ?\t] ->
          if keeping?, do: {[line | acc], true}, else: {acc, false}

        line, {acc, _keeping?} ->
          if declined_field?(line), do: {[line | acc], true}, else: {acc, false}
      end)

    Enum.join(
      [status_line | Enum.reverse(kept)] ++ ["Content-Length: 0", "Connection: close", "", ""],
      "\r\n"
    )
  end

  defp declined_field?(line) do
    case :binary.split(line, HeaderUtils.colon()) do
      [name, _value] -> HeaderUtils.lower_in?(HeaderUtils.trim(name), @declined_fields)
      _ -> false
    end
  end

  # ── metrics telemetry (feature 033, contract C1) ──────────────────────
  #
  # The WebSocket path was the largest uninstrumented surface in the proxy:
  # a relay carrying thousands of messages produced no metrics at all.
  # Emission is fire-and-forget and wrapped so a telemetry handler can
  # never break an upgrade or a live relay (FR-012).

  defp emit_ws_upgrade_stop(state, started_us) do
    :telemetry.execute(
      [:alternera, :streaming, :websocket, :upgrade, :stop],
      %{duration_us: System.monotonic_time(:microsecond) - started_us},
      %{tenant_id: Map.get(state, :tenant_id), direction_mode: direction_mode(state)}
    )

    :ok
  rescue
    _ -> :ok
  end

  defp emit_ws_upgrade_failed(state, reason, status, started_us) do
    :telemetry.execute(
      [:alternera, :streaming, :websocket, :upgrade, :failed],
      %{duration_us: System.monotonic_time(:microsecond) - started_us},
      %{
        tenant_id: Map.get(state, :tenant_id),
        reason: reason,
        status: status,
        direction_mode: direction_mode(state)
      }
    )

    :ok
  rescue
    _ -> :ok
  end

  defp emit_ws_session_start(state, session_id) do
    :telemetry.execute(
      [:alternera, :streaming, :websocket, :session, :start],
      %{system_time: System.system_time()},
      %{tenant_id: Map.get(state, :tenant_id), session_id: session_id}
    )

    :ok
  rescue
    _ -> :ok
  end

  # Byte totals come straight off the relay summary — `direction_loop/6`
  # already counts them, so this adds no work to the hot loop.
  defp emit_ws_session_stop(state, session_id, summary) do
    :telemetry.execute(
      [:alternera, :streaming, :websocket, :session, :stop],
      %{
        duration_us: Map.get(summary, :duration_us, 0),
        bytes_c2u: Map.get(summary, :bytes_client_to_upstream, 0),
        bytes_u2c: Map.get(summary, :bytes_upstream_to_client, 0)
      },
      %{
        tenant_id: Map.get(state, :tenant_id),
        session_id: session_id,
        close_reason: Map.get(summary, :close_reason, :half_close)
      }
    )

    :ok
  rescue
    _ -> :ok
  end

  defp direction_mode(state) do
    case Map.get(state, :reverse) do
      nil -> :forward
      _ -> :reverse
    end
  end

  defp untracked_session_id do
    "untracked-" <> Integer.to_string(System.unique_integer([:positive]))
  end

  # WSS-upstream certificate failures were a Certificate Errors monitor
  # blind spot — both HTTP paths record them; this is the WS twin.
  defp maybe_record_ws_tls_error(
         %{tenant_id: tenant_id} = state,
         parsed,
         {:tls_alert, _} = reason
       )
       when is_binary(tenant_id) do
    {error_type, error_message} = UpstreamFailure.classify_tls_error(reason)

    # Async: this runs on the WS connection process, and the retry ladder
    # must not delay the failure the client is waiting for.
    _ =
      CertificateErrorRecorder.create_async(%{
        tenant_id: tenant_id,
        host: parsed.host,
        port: parsed.port,
        error_direction: :upstream,
        error_type: error_type,
        error_message: error_message,
        inbound_connection_id: inbound_connection_id_from(state),
        occurred_at: DateTime.utc_now()
      })

    :ok
  end

  defp maybe_record_ws_tls_error(_state, _parsed, _reason), do: :ok

  # ── validation ────────────────────────────────────────────────────────

  defp validate_request(%{headers: headers} = parsed) do
    with :ok <- validate_ws_method(parsed),
         :ok <- validate_ws_no_body(headers),
         :ok <- validate_ws_upgrade_header(headers),
         :ok <- validate_ws_connection_header(headers),
         :ok <- validate_ws_key_header(headers) do
      validate_ws_version_header(headers)
    end
  end

  # A real WS handshake is a bodyless GET. We forward only the request
  # line + headers to the upstream and never drain a declared body, so an
  # upgrade carrying Transfer-Encoding or a non-zero Content-Length would
  # leave undrained body bytes that then get relayed as WS frame payload
  # while the upstream still expects an HTTP body — a proxy↔upstream
  # desync. Refuse it as the malformed handshake it is, with the 400 the
  # other checks answer (not triggerable by conforming browsers).
  defp validate_ws_no_body(headers) do
    content_length = find_header(headers, "content-length")
    transfer_encoding = find_header(headers, "transfer-encoding")

    if not is_nil(transfer_encoding) or
         (not is_nil(content_length) and HeaderUtils.trim(content_length) != "0") do
      {:error, :invalid_ws_request}
    else
      :ok
    end
  end

  # RFC 6455 §4.1: the handshake is a GET. `H1PoolForwarder` hands only a
  # GET here; checked again so no caller can send another method upstream
  # through a socket that is relayed raw once a 101 comes back.
  defp validate_ws_method(%{method: "GET"}), do: :ok
  defp validate_ws_method(_parsed), do: {:error, :invalid_ws_request}

  # One `Upgrade` line, naming `websocket` and nothing else. A second line,
  # or a list (`websocket, h2c`), offers the upstream another protocol, and
  # the head goes to it as it is: the shared head check refuses a repeated
  # line at both doors (`H1PoolForwarder.validate_upgrade_framing/1`), this
  # one holds for any caller.
  defp validate_ws_upgrade_header(headers) do
    case for({name, value} <- headers, HeaderUtils.lower?(name, "upgrade"), do: value) do
      [upgrade] ->
        if HeaderUtils.lower?(HeaderUtils.trim(upgrade), "websocket"),
          do: :ok,
          else: {:error, :invalid_ws_request}

      _none_or_more ->
        {:error, :invalid_ws_request}
    end
  end

  defp validate_ws_connection_header(headers) do
    connection = find_header(headers, "connection")

    if is_nil(connection) or not String.contains?(HeaderUtils.lower_value(connection), "upgrade") do
      {:error, :invalid_ws_request}
    else
      :ok
    end
  end

  defp validate_ws_key_header(headers) do
    key = find_header(headers, "sec-websocket-key")

    if is_nil(key) or byte_size(key) == 0 do
      {:error, :invalid_ws_request}
    else
      :ok
    end
  end

  # W6.8: require the header but do NOT pin its value to 13. Version
  # negotiation is the upstream's job (RFC 6455 §4.4): it answers an
  # unsupported version with `426 Upgrade Required` + a
  # `Sec-WebSocket-Version` listing what it accepts, and that response
  # is now forwarded to the client verbatim (W6.4) so the client can
  # retry with a supported version. A local 400-pin broke exactly that
  # flow.
  defp validate_ws_version_header(headers) do
    version = find_header(headers, "sec-websocket-version")

    if is_nil(version) or HeaderUtils.trim(version) == "" do
      {:error, :invalid_ws_request}
    else
      :ok
    end
  end

  defp check_ws_inbound_allowed(%{tenant_id: nil}), do: :ok

  defp check_ws_inbound_allowed(%{tenant_id: tenant_id, inbound_transport: transport}) do
    needed = if transport == :tls, do: :wss, else: :ws

    # `get_allowed_inbound_protocols_set/1` always returns a MapSet (it falls
    # back to the tenant defaults), so the only way `allowed` is not a MapSet
    # is a settings-cache crash. Fail CLOSED there: a security policy check that
    # silently turns into "allow everything" when the settings system hiccups is
    # worse than refusing the upgrade. Log so a persistently failing cache
    # surfaces rather than silently disabling protocol enforcement.
    allowed =
      try do
        Alternera.Settings.get_allowed_inbound_protocols_set(tenant_id)
      rescue
        e ->
          Logger.warning(
            "[WebSocketUpgrade] inbound-protocol settings lookup failed for " <>
              "tenant #{tenant_id}: #{Exception.message(e)} — denying upgrade"
          )

          :error
      end

    cond do
      allowed == :error -> {:error, :ws_not_allowed}
      MapSet.member?(allowed, needed) -> :ok
      true -> {:error, :ws_not_allowed}
    end
  end

  # W8.13: enforce the tenant's `allowed_outbound_protocols` on WS upgrades.
  # `PathSelector`'s `:websocket_upgrade` gate is unreachable on this path —
  # `select_streaming(:http1, …)` runs once per connection, before any
  # request (let alone an Upgrade) is read — so without this check a WS
  # upgrade tunnels an H1 upstream connection past the outbound policy.
  # Same compatibility rule as `PathSelector.protocol_compatible?/2` (a WS
  # upstream is HTTP/1.1 over tcp/tls) and the same fail-closed posture as
  # the inbound check above.
  defp check_ws_outbound_allowed(%{tenant_id: nil}), do: :ok

  defp check_ws_outbound_allowed(%{tenant_id: tenant_id}) do
    allowed =
      try do
        Alternera.Settings.get_allowed_outbound_protocols(tenant_id)
      rescue
        e ->
          Logger.warning(
            "[WebSocketUpgrade] outbound-protocol settings lookup failed for " <>
              "tenant #{tenant_id}: #{Exception.message(e)} — denying upgrade"
          )

          :error
      end

    cond do
      allowed == :error -> {:error, :ws_not_allowed}
      is_list(allowed) and Enum.any?(allowed, &(&1 in [:http1, :https1])) -> :ok
      true -> {:error, :ws_not_allowed}
    end
  end

  defp find_header(headers, name) do
    HeaderUtils.get_header_case_insensitive(headers, name)
  end

  # Rebuild the request head with an ORIGIN-form request line before
  # forwarding to the upstream origin server. The inbound client speaks
  # proxy-style and may send an absolute-form target
  # (`GET https://host:port/path`); RFC 7230 §5.3.2 requires a proxy to
  # convert that to origin-form (`GET /path`) when forwarding to the origin
  # — a strict origin server (Bandit) closes the connection on absolute-form,
  # which surfaced as a spurious 502 on the WS upgrade. Headers (incl. Host)
  # are forwarded unchanged; WS upgrades carry no body.
  #
  # The request leaves the proxy here: the secret references a pipeline
  # step stamped into the head with the exchange's token (`parsed`, from
  # the H1 door) are resolved now, after the recording took the
  # head as the steps left it (`Pipelines.WireSecrets`). One that cannot
  # be resolved closes the upstream and fails the upgrade as a 502.
  defp upstream_request_bytes(state, parsed, upstream, transport) do
    origin_target = origin_form_target(parsed.target)
    request_line = "#{parsed.method} #{origin_target} #{parsed.version}\r\n"
    headers_block = state |> reverse_upgrade_headers_block(parsed) |> handshake_hop_lines()

    case PipelineHook.resolve_head(
           request_line,
           headers_block,
           PipelineHook.secret_owner(state.tenant_id, Map.get(state, :auth_info)),
           Map.get(parsed, :secret_token)
         ) do
      {:ok, request_line, headers_block} ->
        {:ok, request_line <> headers_block}

      {:error, reason} ->
        Logger.error("[WebSocketUpgrade] secret reference in the upgrade request: #{reason}")
        close_upstream(upstream, transport)
        {:error, {:upstream_send, {:secret_reference, reason}}}
    end
  end

  # The handshake's own hop-by-hop fields, as the upstream gets them: one
  # `Connection: Upgrade` (the value of the first line replaced, its name as
  # the client spelled it, later lines dropped), and no `HTTP2-Settings`,
  # `Keep-Alive` or `TE`. The plain path strips these at its send
  # (`H1PoolForwarder.strip_hop_lines/1`); this one must keep `Upgrade`,
  # and sent the rest as the client wrote them, so `Connection: Upgrade,
  # HTTP2-Settings` with an `HTTP2-Settings` line went to the upstream as an
  # h2c offer beside the WebSocket one. The fields the client's `Connection`
  # names left at parse (`strip_connection_nominated/3` there).
  @handshake_dropped_fields ~w(http2-settings keep-alive te)

  defp handshake_hop_lines(headers_block) do
    {lines, tail} =
      headers_block
      |> :binary.split(HeaderUtils.crlf(), [:global])
      |> Enum.split_while(&(&1 != ""))

    {kept, _connection_seen?} =
      Enum.flat_map_reduce(lines, false, fn line, connection_seen? ->
        case handshake_line_name(line) do
          nil ->
            {[line], connection_seen?}

          name ->
            cond do
              HeaderUtils.lower?(name, "connection") and connection_seen? ->
                {[], true}

              HeaderUtils.lower?(name, "connection") ->
                {[name <> ": Upgrade"], true}

              HeaderUtils.lower_in?(name, @handshake_dropped_fields) ->
                {[], connection_seen?}

              true ->
                {[line], connection_seen?}
            end
        end
      end)

    Enum.join(kept ++ tail, "\r\n")
  end

  defp handshake_line_name(<<c, _::binary>> = line) when c != ?\s and c != ?\t do
    case :binary.split(line, HeaderUtils.colon()) do
      [raw_key, _raw_value] -> HeaderUtils.trim(raw_key)
      _ -> nil
    end
  end

  defp handshake_line_name(_line), do: nil

  # ── Feature 026 (T026): reverse-mode upgrade-request headers ─────────
  #
  # Byte-level twin of `H1PoolForwarder.reverse_upstream_headers_block/2`
  # (T023) for the WS upgrade request: Host policy + X-Forwarded-* applied
  # to the raw wire lines. Identity when `state.reverse` is nil — the
  # forward path keeps forwarding `parsed.headers_block` verbatim. Every
  # untouched line keeps its exact original bytes; values are only ever
  # replaced under the EXISTING key (project rule: never manipulate header
  # case). Obs-fold continuation lines (leading SP/HT) never start a
  # header and pass through untouched.
  defp reverse_upgrade_headers_block(state, parsed) do
    case Map.get(state, :reverse) do
      %{fixed_upstream: fixed} = reverse ->
        # `headers_block` is `Name: value\r\n` lines plus the terminating
        # blank line. Split header lines from the tail (first empty split
        # element onward) so appended lines land before the terminator.
        {header_lines, tail} =
          parsed.headers_block
          |> :binary.split(HeaderUtils.crlf(), [:global])
          |> Enum.split_while(&(&1 != ""))

        header_lines
        |> reverse_drop_shadowing_twins(parsed)
        |> reverse_apply_host_policy(reverse, fixed)
        |> reverse_apply_forwarded_headers(state, parsed, reverse)
        |> reverse_put_traceparent(parsed, reverse)
        |> reverse_put_correlation_id(state, parsed, reverse)
        |> reverse_put_request_start(parsed, reverse)
        # The round count, as `H1PoolForwarder` writes it (`Proxy.Hops`).
        |> drop_header_lines(Hops.header())
        |> Kernel.++(["Alternera-Hops: " <> Hops.outbound(Map.get(parsed, :alternera_hops, 0))])
        |> Kernel.++(tail)
        |> Enum.join("\r\n")

      _ ->
        parsed.headers_block
    end
  end

  # `:rewrite` — replace the Host VALUE under the existing key (original
  # key bytes kept). `:preserve` (and any unknown value, fail-safe) —
  # verbatim. Port appended only when it isn't the scheme default,
  # mirroring what clients themselves send.
  defp reverse_apply_host_policy(lines, %{host_header_policy: :rewrite}, fixed) do
    new_value = reverse_host_value(fixed)

    case replace_header_line_value(lines, "host", fn _old -> new_value end) do
      {:replaced, lines} ->
        lines

      :not_found ->
        # No Host header on the wire (HTTP/1.0-style request routed by
        # SNI/default). The rewrite policy asks for the upstream's
        # identity — inject it.
        lines ++ ["Host: " <> new_value]
    end
  end

  defp reverse_apply_host_policy(lines, _reverse, _fixed), do: lines

  defp reverse_host_value(%{scheme: scheme, host: host, port: port}) do
    if port == reverse_default_port(scheme), do: host, else: "#{host}:#{port}"
  end

  defp reverse_default_port(:https), do: 443
  defp reverse_default_port(_), do: 80

  # `forward_headers: true` — the proxy states the standard X-Forwarded-*
  # trio itself on the upgrade request (contract `ingress_behavior.md`
  # "Forwarding" applies to WS upgrades too). What the client sent under
  # those names is unauthenticated and never reaches the upstream (recording
  # uses `reverse.client_ip`):
  #
  #   * X-Forwarded-For   — the address the proxy saw, alone; the client's
  #     chain is not kept (see `H1PoolForwarder`'s copy for why).
  #   * X-Forwarded-Proto — the LISTENER transport ("https"/"http" from the
  #     inbound socket type, NOT the upstream scheme).
  #   * X-Forwarded-Host  — the ORIGINAL client Host value (captured at
  #     parse time, before any Host rewrite).
  #
  # Each takes the first existing line of its name, key bytes kept, and
  # drops the later ones, else is appended. `Forwarded` and `X-Real-IP` are
  # dropped: the proxy writes neither.
  defp reverse_apply_forwarded_headers(lines, state, parsed, %{forward_headers: true} = reverse) do
    client_ip = Map.get(reverse, :client_ip) || Map.get(state, :client_ip)
    proto = if state.inbound_transport == :tls, do: "https", else: "http"

    # `original_host_header` is stamped at parse time by H1PoolForwarder;
    # fall back to the (untouched) parsed header list — same value, since
    # this module never mutates `parsed.headers`.
    original_host =
      Map.get(parsed, :original_host_header) || find_header(parsed.headers, "host")

    lines
    |> reverse_set_xff(client_ip)
    |> reverse_replace_or_append("x-forwarded-proto", "X-Forwarded-Proto", proto)
    |> reverse_replace_or_append("x-forwarded-host", "X-Forwarded-Host", original_host)
    |> drop_header_lines("forwarded")
    |> drop_header_lines("x-real-ip")
    |> Enum.reject(&forwarded_twin_line?/1)
  end

  defp reverse_apply_forwarded_headers(lines, _state, _parsed, _reverse), do: lines

  # A line that starts a header whose name is a `_` or `.` twin of a
  # forwarded header (`ReverseHeaders.forwarded_twin?/1`), dropped as
  # `H1PoolForwarder` drops it.
  defp forwarded_twin_line?(<<c, _::binary>> = line) when c != ?\s and c != ?\t do
    case :binary.split(line, HeaderUtils.colon()) do
      [raw_key, _raw_value] -> ReverseHeaders.forwarded_twin?(HeaderUtils.trim(raw_key))
      _ -> false
    end
  end

  defp forwarded_twin_line?(_line), do: false

  # The site's trace headers toward the upstream (`Proxy.ReverseHeaders`),
  # as `H1PoolForwarder` writes them: `traceparent` only when no line of
  # that name is left, `X-Request-Start` in place of the client's.
  defp reverse_put_traceparent(lines, parsed, %{send_traceparent: true}) do
    with id when is_binary(id) <- Map.get(parsed, :exchange_record_id),
         false <- Enum.any?(lines, &reverse_header_line_parts(&1, "traceparent")),
         {:ok, value} <- ReverseHeaders.traceparent(Map.get(parsed, :trace_id), id) do
      lines ++ ["traceparent: " <> value]
    else
      _ -> lines
    end
  end

  defp reverse_put_traceparent(lines, _parsed, _reverse), do: lines

  # The tenant's correlation header holding the exchange's id
  # (`Proxy.CorrelationHeader`), for a site that adds it, only when no line
  # of that name is left. A client's `_` or `.` twin of it goes, as in
  # `reverse_drop_shadowing_twins/2`.
  defp reverse_put_correlation_id(lines, state, parsed, reverse) do
    with {name, value} <-
           CorrelationHeader.added(reverse, state.tenant_id, Map.get(parsed, :exchange_record_id)),
         false <- Enum.any?(lines, &reverse_header_line_parts(&1, name)) do
      twins = ReverseHeaders.twins_of(parsed.headers, name)

      Enum.reject(lines, fn line -> Enum.any?(twins, &reverse_header_line_parts(line, &1)) end) ++
        [name <> ": " <> value]
    else
      _ -> lines
    end
  end

  defp reverse_put_request_start(lines, %{arrived_at: %DateTime{} = at}, %{
         send_request_start: true
       }),
       do:
         reverse_replace_or_append(
           lines,
           "x-request-start",
           "X-Request-Start",
           ReverseHeaders.request_start(at)
         )

  defp reverse_put_request_start(lines, _parsed, _reverse), do: lines

  defp reverse_set_xff(lines, client_ip) when is_binary(client_ip) and client_ip != "",
    do: reverse_replace_or_append(lines, "x-forwarded-for", "X-Forwarded-For", client_ip)

  # No address to state: the client's chain is dropped all the same.
  defp reverse_set_xff(lines, _client_ip), do: drop_header_lines(lines, "x-forwarded-for")

  defp drop_header_lines(lines, lname),
    do: Enum.reject(lines, &reverse_header_line_parts(&1, lname))

  # A header's `_` or `.` twin does not reach the upstream beside the
  # header (`ReverseHeaders.shadowing_twins/1`), as `H1PoolForwarder` drops
  # it from a plain request.
  defp reverse_drop_shadowing_twins(lines, parsed) do
    case ReverseHeaders.shadowing_twins(parsed.headers) do
      [] ->
        lines

      twins ->
        Enum.reject(lines, fn line -> Enum.any?(twins, &reverse_header_line_parts(line, &1)) end)
    end
  end

  defp reverse_replace_or_append(lines, _lname, _canonical, value)
       when not is_binary(value) or value == "" do
    lines
  end

  # The first line of that name keeps its key bytes and takes the value;
  # every later line of that name is dropped. A client's copies are
  # unauthenticated, and one left behind reaches the upstream beside ours.
  defp reverse_replace_or_append(lines, lname, canonical, value) do
    case replace_header_line_value(lines, lname, fn _old -> value end) do
      {:replaced, lines} -> drop_later_header_lines(lines, lname)
      :not_found -> lines ++ [canonical <> ": " <> value]
    end
  end

  defp drop_later_header_lines(lines, lname) do
    {kept, _seen?} =
      Enum.reduce(lines, {[], false}, fn line, {acc, seen?} ->
        case {reverse_header_line_parts(line, lname), seen?} do
          {nil, _} -> {[line | acc], seen?}
          {_parts, false} -> {[line | acc], true}
          {_parts, true} -> {acc, true}
        end
      end)

    Enum.reverse(kept)
  end

  # Replace the VALUE of the first line whose header name matches `lname`
  # (case-insensitive), keeping the original key bytes exactly as sent.
  # Returns `{:replaced, lines}` or `:not_found`.
  defp replace_header_line_value(lines, lname, value_fun) do
    do_replace_header_line_value(lines, lname, value_fun, [])
  end

  defp do_replace_header_line_value([], _lname, _value_fun, _acc), do: :not_found

  defp do_replace_header_line_value([line | rest], lname, value_fun, acc) do
    case reverse_header_line_parts(line, lname) do
      {raw_key, old_value} ->
        {:replaced, Enum.reverse(acc, [raw_key <> ": " <> value_fun.(old_value) | rest])}

      nil ->
        do_replace_header_line_value(rest, lname, value_fun, [line | acc])
    end
  end

  # `{raw_key_bytes, trimmed_value}` when `line` starts a header named
  # `lname` (case-insensitive); nil otherwise. Lines starting with SP/HT
  # are obs-fold continuations, never a header start.
  defp reverse_header_line_parts(<<c, _::binary>> = line, lname) when c != ?\s and c != ?\t do
    case :binary.split(line, HeaderUtils.colon()) do
      [raw_key, raw_value] ->
        if HeaderUtils.lower?(HeaderUtils.trim(raw_key), lname) do
          {raw_key, HeaderUtils.trim(raw_value)}
        end

      _ ->
        nil
    end
  end

  defp reverse_header_line_parts(_line, _lname), do: nil

  # {:ok, scheme, host, port} when reverse mode carries a well-formed
  # fixed upstream; :forward when not in reverse mode; :no_upstream for an
  # answer-only site (no upstream); {:error, bad}
  # when reverse is set but the fixed upstream is malformed (fail closed
  # — see upgrade_and_relay/2).
  defp reverse_dial_override(state) do
    case Map.get(state, :reverse) do
      nil ->
        :forward

      %{fixed_upstream: %{scheme: scheme, host: host, port: port}}
      when scheme in [:http, :https] and is_binary(host) and host != "" and
             is_integer(port) and port > 0 ->
        {:ok, scheme, host, port}

      # An answer-only site: nothing to dial. A WebSocket on a reverse site
      # never follows a rule, so a handshake no pipeline or mock answered
      # gets the proxy's 404.
      %{fixed_upstream: nil} ->
        :no_upstream

      bad ->
        {:error, bad}
    end
  end

  defp reverse_log_suffix(state) do
    case Map.get(state, :reverse) do
      %{site_id: site_id} -> " (reverse site #{site_id})"
      _ -> ""
    end
  end

  # Absolute-form targets reach us from forward-proxy clients: `http(s)://`
  # from HTTP-style clients and `ws(s)://` from clients (e.g. curl) that put
  # the WebSocket URI straight on the request line. Scheme match is
  # case-insensitive (RFC 3986 §3.1). Anything else (origin-form `/path`,
  # authority-form, `*`) passes through untouched.
  @absolute_form_schemes ~w(http https ws wss)

  defp origin_form_target(target) when is_binary(target) do
    case String.split(target, "://", parts: 2) do
      [scheme, _rest] ->
        if HeaderUtils.lower_in?(scheme, @absolute_form_schemes),
          do: uri_path_and_query(target),
          else: target

      _ ->
        target
    end
  end

  defp origin_form_target(target), do: target

  defp uri_path_and_query(target) do
    %URI{path: path, query: query} = URI.parse(target)
    path = if is_binary(path) and path != "", do: path, else: "/"

    case query do
      nil -> path
      q -> path <> "?" <> q
    end
  end

  # ── upstream socket ───────────────────────────────────────────────────

  defp open_upstream(%{upstream_scheme: :https, tenant_id: tenant_id} = state, parsed) do
    with :ok <- self_loop_check(parsed.host, parsed.port),
         {:ok, targets} <- ssrf_check(state, parsed.host, parsed.port) do
      connect_tls(
        parsed.host,
        targets,
        parsed.port,
        tenant_id,
        ws_connect_timeout(tenant_id),
        # Tests only (a listener with a certificate of its own); production
        # state never sets this key. Parity with the `:tls_opts` option of
        # `H1Connection` and `H2Connector`.
        Map.get(state, :upstream_tls_opts, [])
      )
    end
  end

  defp open_upstream(%{tenant_id: tenant_id} = state, parsed) do
    with :ok <- self_loop_check(parsed.host, parsed.port),
         {:ok, targets} <- ssrf_check(state, parsed.host, parsed.port) do
      connect_tcp(targets, parsed.port, ws_connect_timeout(tenant_id))
    end
  end

  # SECURITY (self-loop): refuse a target pointing back at one of the proxy's
  # own listeners — runs on BOTH the forward and reverse-trusted paths, so a
  # reverse `fixed_upstream` of loopback:8443, which the allowlist may admit,
  # can't recurse into the ingress via a WS upgrade. Parity with
  # H1Connection / H2Connector.
  defp self_loop_check(host, port) do
    if SelfLoopGuard.points_to_self?(host, port) do
      Logger.warning("[WebSocketUpgrade] refusing self-loop upstream #{host}:#{port}")
      {:error, {:self_loop, host, port}}
    else
      :ok
    end
  end

  # SECURITY (SSRF): on the FORWARD path the upstream host/port come from
  # the client-controlled WebSocket upgrade target, so apply the same SSRF
  # guard as the CONNECT tunnel. In REVERSE mode (Feature 026) the dial
  # target is the site's fixed upstream — enforced by
  # `reverse_dial_override/1` before any client input can influence it —
  # which a tenant admin typed. It gets the guard's reverse check
  # (`SsrfProtection.resolve_reverse_upstream/3`): loopback and private
  # upstreams are for the allowlist to admit, and a link-local or metadata
  # address is refused even there. The reverse H1/H2 paths do the same via
  # a `reverse_trusted?` flag that is part of their pool/holder key
  # (H1ConnectionPool / H2ConnectionHolder).
  #
  # Answers with what to dial: the addresses the guard checked. The dial
  # never looks the name up a second time; `host` stays the name for SNI
  # and certificate verification.
  defp ssrf_check(state, host, port) do
    ssrf_allowlist = SsrfProtection.allowlist()

    checked =
      case Map.get(state, :reverse) do
        %{fixed_upstream: _} ->
          SsrfProtection.resolve_reverse_upstream(host, port, allowlist: ssrf_allowlist)

        _ ->
          SsrfProtection.resolve_connection(host, port, allowlist: ssrf_allowlist)
      end

    case checked do
      {:ok, targets} ->
        {:ok, targets}

      {:error, reason} ->
        Logger.warning("[WebSocketUpgrade] SSRF block #{host}:#{port}: #{inspect(reason)}")
        {:error, {:ssrf_blocked, reason}}
    end
  end

  # Per-tenant upstream connect timeout (TCP/TLS handshake), default 10s.
  defp ws_connect_timeout(tenant_id) do
    Alternera.Settings.get_pool_setting(tenant_id, :upstream_connect_timeout_ms)
  end

  # Socket options of the upstream dial, plain and TLS alike. They ride on
  # the TCP connect: `:ssl.connect/3` on a connected socket ignores transport
  # options (see `H1Connection`'s `@tcp_connect_opts`).
  @tcp_connect_opts [
    :binary,
    {:active, false},
    {:packet, :raw},
    {:linger, {true, 0}},
    {:nodelay, true}
  ]

  defp connect_tcp(targets, port, connect_timeout) do
    case SsrfProtection.connect_tcp(targets, port, @tcp_connect_opts, connect_timeout) do
      {:ok, sock} -> {:ok, sock, :tcp}
      {:error, reason} -> {:error, {:upstream_connect, reason}}
    end
  end

  defp connect_tls(host, targets, port, tenant_id, connect_timeout, explicit_tls_opts) do
    base_opts = [
      :binary,
      {:active, false},
      {:packet, :raw},
      {:alpn_advertised_protocols, ["http/1.1"]},
      {:server_name_indication, String.to_charlist(host)},
      {:versions, [:"tlsv1.3", :"tlsv1.2"]}
    ]

    case tenant_tls_opts(tenant_id, host) do
      {:ok, tenant_opts} ->
        # TCP to a checked address, then the TLS upgrade on that socket, the
        # shape `H1Connection` and `H2Connector` dial in. One budget covers
        # both phases, as the one-call `:ssl.connect/4` it replaces did.
        started = System.monotonic_time(:millisecond)

        case SsrfProtection.connect_tcp(targets, port, @tcp_connect_opts, connect_timeout) do
          {:ok, tcp_sock} ->
            tls_timeout = connect_timeout - (System.monotonic_time(:millisecond) - started)
            # No session is resumed, whatever the options say: OTP's
            # ticket store and session cache are shared by every tenant and
            # client identity on the node (see `UpstreamTlsResumption`).
            tls_opts =
              UpstreamTlsResumption.enforce(
                KeyExchangePolicy.over_base(
                  base_opts,
                  Keyword.merge(tenant_opts, explicit_tls_opts)
                )
              )

            upgrade_to_tls(tcp_sock, tls_opts, tls_timeout)

          {:error, reason} ->
            {:error, {:upstream_connect, reason}}
        end

      {:error, reason} ->
        {:error, {:upstream_connect, reason}}
    end
  end

  defp upgrade_to_tls(tcp_sock, _opts, tls_timeout) when tls_timeout <= 0 do
    _ = :gen_tcp.close(tcp_sock)
    {:error, {:upstream_connect, :timeout}}
  end

  defp upgrade_to_tls(tcp_sock, opts, tls_timeout) do
    case :ssl.connect(tcp_sock, opts, tls_timeout) do
      {:ok, sock} ->
        {:ok, sock, :tls}

      {:error, reason} ->
        _ = :gen_tcp.close(tcp_sock)

        reason =
          reason
          |> CertificateVerifier.scrub_connect_error()
          |> KeyExchangePolicy.explain_dial_error(opts)

        {:error, {:upstream_connect, reason}}
    end
  end

  # nil tenant carries no per-tenant policy to read, so it gets the default
  # one: the peer verified against the system roots and for the hostname. It
  # used to be dialled with verify_none.
  defp tenant_tls_opts(nil, host), do: {:ok, CertificateVerifier.default_ssl_options(host)}

  defp tenant_tls_opts(tenant_id, host) do
    case CertificateVerifier.get_ssl_options(tenant_id, host) do
      {:ok, opts} ->
        {:ok, opts}

      {:error, reason} ->
        # Fail CLOSED: a persistently failing verifier must not silently drop to
        # verify_none (the old behavior), which disabled upstream cert
        # verification for all WS traffic — the opposite of the inbound
        # fail-closed posture. Refuse the upgrade (→ 502) instead.
        Logger.error(
          "[WebSocketUpgrade] tenant TLS opts unavailable #{tenant_id}/#{host}: " <>
            "#{inspect(reason)} — failing closed (refusing upgrade)"
        )

        {:error, {:tls_opts_unavailable, reason}}
    end
  end

  # ── send / recv on upstream ───────────────────────────────────────────

  # On send/recv failure the upstream socket must be closed HERE: the
  # `with`/`else` in `upgrade_and_relay/2` can't see the `upstream`/`transport`
  # bindings, so a leak would otherwise accumulate file descriptors under
  # rapid upgrade failures.
  defp send_request_to_upstream(sock, :tcp, bytes) do
    case :gen_tcp.send(sock, bytes) do
      :ok ->
        :ok

      {:error, reason} ->
        close_upstream(sock, :tcp)
        {:error, {:upstream_send, reason}}
    end
  end

  defp send_request_to_upstream(sock, :tls, bytes) do
    case :ssl.send(sock, bytes) do
      :ok ->
        :ok

      {:error, reason} ->
        close_upstream(sock, :tls)
        {:error, {:upstream_send, reason}}
    end
  end

  defp recv_upstream_response_head(sock, transport) do
    case do_recv_head(sock, transport, <<>>) do
      {:ok, _head, _rest, _status} = ok ->
        ok

      {:error, _reason} = err ->
        close_upstream(sock, transport)
        err
    end
  end

  defp do_recv_head(sock, transport, acc) do
    case do_recv(sock, transport, 0, @upstream_handshake_recv_timeout_ms) do
      {:ok, chunk} ->
        acc = acc <> chunk

        case :binary.match(acc, "\r\n\r\n") do
          {pos, 4} ->
            head = binary_part(acc, 0, pos + 4)
            rest = binary_part(acc, pos + 4, byte_size(acc) - pos - 4)
            with {:ok, status} <- parse_status(head), do: {:ok, head, rest, status}

          :nomatch ->
            if byte_size(acc) > @max_response_head_bytes do
              {:error, {:upstream_recv, :response_head_too_large}}
            else
              do_recv_head(sock, transport, acc)
            end
        end

      {:error, reason} ->
        {:error, {:upstream_recv, reason}}
    end
  end

  defp do_recv(sock, :tcp, len, timeout), do: :gen_tcp.recv(sock, len, timeout)
  defp do_recv(sock, :tls, len, timeout), do: :ssl.recv(sock, len, timeout)

  # The head goes to the client as it was received, so one it could read
  # another way is refused, as on the H1 path. Folded field lines are
  # taken here (`parse_response_headers/1`), so of a field line only the
  # control characters are checked.
  defp parse_status(head_bytes) do
    [status_line | lines] = :binary.split(head_bytes, HeaderUtils.crlf(), [:global])

    with {:ok, status, _version} <- H1Grammar.status_line(status_line),
         false <- Enum.any?(lines, &H1Grammar.control_char?/1) do
      {:ok, status}
    else
      _refused -> {:error, {:upstream_recv, :invalid_response_head}}
    end
  end

  defp expect_status_101(101, _head, _rest, _sock, _transport), do: :ok

  defp expect_status_101(status, head_bytes, rest, sock, transport) do
    close_upstream(sock, transport)
    # Carry the actual response head + carryover so the error handler can
    # forward the upstream's real response to the client verbatim (W6.4).
    {:error, {:upstream_status, status, head_bytes, rest}}
  end

  # A 101 is taken only as the WebSocket answer to this handshake (RFC 6455
  # §4.2.2): `Upgrade: websocket` and the `Sec-WebSocket-Accept` the key
  # that was sent calls for. Past the 101 the two sockets are relayed raw,
  # so a 101 to another protocol (an `h2c` the upstream read in the offer,
  # an `Upgrade: tcp` hijack endpoint) gave the client a connection to the
  # upstream that no rule, usage plan or recording sees. Anything else is
  # closed and answered 502.
  @websocket_guid "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

  defp expect_websocket_answer(parsed, head_bytes, sock, transport) do
    headers = parse_response_headers(head_bytes)
    key = find_header(parsed.headers, "sec-websocket-key")
    upgrade = header_value_ci(headers, "upgrade")
    accept = header_value_ci(headers, "sec-websocket-accept")

    cond do
      not (is_binary(upgrade) and HeaderUtils.lower?(upgrade, "websocket")) ->
        reject_switch(sock, transport, {:not_websocket, upgrade})

      not (is_binary(key) and accept == expected_accept(key)) ->
        reject_switch(sock, transport, {:accept_mismatch, accept})

      true ->
        :ok
    end
  end

  defp expected_accept(key),
    do: Base.encode64(:crypto.hash(:sha, HeaderUtils.trim(key) <> @websocket_guid))

  defp reject_switch(sock, transport, reason) do
    Logger.warning(
      "[WebSocketUpgrade] upstream switched protocols without a WebSocket answer " <>
        "(#{inspect(reason)}): upstream closed, 502"
    )

    close_upstream(sock, transport)
    {:error, {:invalid_switch, reason}}
  end

  defp normalize_upstream(sock, _transport), do: sock

  defp close_upstream(sock, :tcp) do
    :gen_tcp.close(sock)
  catch
    _, _ -> :ok
  end

  defp close_upstream(sock, :tls) do
    :ssl.close(sock)
  catch
    _, _ -> :ok
  end

  # ── send on inbound ───────────────────────────────────────────────────

  defp send_to_inbound(%{inbound_socket: s, inbound_transport: :tcp}, bytes) do
    case :gen_tcp.send(s, bytes) do
      :ok -> :ok
      {:error, reason} -> {:error, {:inbound_send, reason}}
    end
  end

  defp send_to_inbound(%{inbound_socket: s, inbound_transport: :tls}, bytes) do
    case :ssl.send(s, bytes) do
      :ok -> :ok
      {:error, reason} -> {:error, {:inbound_send, reason}}
    end
  end

  # The upstream may coalesce its 101 head with the first server-pushed
  # frame on the same recv. Forward any such carryover bytes to the
  # inbound before active mode takes over in the relay — matches BFF's
  # `body_carryover` handling.
  defp maybe_send_carryover(_state, <<>>), do: :ok
  defp maybe_send_carryover(state, rest), do: send_to_inbound(state, rest)

  # Mirror of maybe_send_carryover/2 for the client→upstream direction: bytes
  # the client pipelined in the same TCP read as the upgrade head (RFC 6455
  # says wait for the 101, but a non-conforming client may not) sit in the
  # forwarder's recv_buffer, which the relay never sees — it reads the socket
  # only. Forward them after the 101 or they are silently dropped and the
  # relay picks up mid-frame.
  defp maybe_send_client_carryover(_upstream, _transport, <<>>), do: :ok

  defp maybe_send_client_carryover(upstream, transport, bytes),
    do: send_request_to_upstream(upstream, transport, bytes)

  defp send_error(state, code, body_override \\ nil) do
    # `send_error` is called with 400 / 403 / 404 / 500 / 502; without explicit
    # phrases the catch-all emitted `HTTP/1.1 403 Error` (wrong RFC 7231
    # reason phrase) for the policy-refusal (403) and upstream-failure (500)
    # paths. Body mirrors the reason phrase unless the caller supplies the
    # concrete failure (TLS classification / connect reason) — callers then
    # record the same string so the monitor mirrors the wire.
    reason =
      case code do
        400 -> "Bad Request"
        403 -> "Forbidden"
        404 -> "Not Found"
        500 -> "Internal Server Error"
        502 -> "Bad Gateway"
        _ -> "Error"
      end

    body = body_override || reason

    payload =
      "HTTP/1.1 #{code} #{reason}\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Content-Type: text/plain; charset=utf-8\r\n" <>
        "Connection: close\r\n\r\n"

    payload = with_answer_fields(state, payload) <> body

    _ =
      case state.inbound_transport do
        :tcp -> safe_send(:gen_tcp, :send, [state.inbound_socket, payload])
        :tls -> safe_send(:ssl, :send, [state.inbound_socket, payload])
      end

    :ok
  end

  defp safe_send(mod, fun, args) do
    apply(mod, fun, args)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  # ── WS session recording (parity with ByteFaithfulForward) ────────────

  # Create the WebSocketSession row + per-direction frame recorders so
  # the relay can attribute messages to a session_id. On any failure,
  # return [] and let the relay run without recording — forwarding must
  # not break because recording is unhealthy. Mirrors BFF's
  # `build_relay_recorders/3` + `safe_record_ws_session/3` pair.
  defp build_relay_recorders(state, parsed, response_headers_map) do
    pmd? = response_pmd_negotiated?(response_headers_map)
    scope = redaction_scope(state, parsed)
    {path, request_headers_map, query_params} = recorded_request_head(parsed, scope)
    session_id = Uniq.UUID.uuid7()

    # Feature 026: in reverse mode `parsed.host/port` are the site's fixed
    # upstream (stamped by `reverse_dial_override/1` at entry — the actual
    # dial target), so `upstream_host/upstream_port/upstream_url` record the
    # origin that was really dialed, not the client's Host. Tenant
    # attribution stays `state.tenant_id` (the site's tenant, threaded by
    # the reverse ingress). `client_ip` prefers the reverse ctx's
    # attribution IP over any header-derived value.
    attrs = %{
      session_id: session_id,
      tenant_id: state.tenant_id,
      client_ip: effective_client_ip(state),
      client_port: 0,
      upstream_url: build_websocket_url(state, parsed, path),
      query_params: query_params,
      upstream_host: parsed.host,
      upstream_port: parsed.port,
      protocol: ws_protocol(state),
      headers: request_headers_map,
      metadata: ws_session_metadata(state),
      inbound_connection_id: inbound_connection_id_from(state)
    }

    case WebSocketRecorder.record_session_buffered(attrs) do
      {:ok, %{id: db_id}} ->
        WebSocketRecorder.record_connection(
          session_id,
          DataRedactor.redact_headers(response_headers_map, scope)
        )

        # Carried on every record_message cast so messages record even when
        # the session is untracked in the recorder's in-memory map (L1.1,
        # docs/design/WS_RECORDER_DROP_RETHINK.md).
        session_ctx = %{
          session_id: session_id,
          db_id: db_id,
          tenant_id: state.tenant_id,
          upstream_url: attrs.upstream_url,
          # The messages' body patterns; the handshake's own copies are
          # redacted above.
          redaction:
            parsed
            |> redaction_directives()
            |> Map.take([:redact_request_body, :redact_response_body])
        }

        recorder_opts = [pmd: pmd?, session_ctx: session_ctx]

        [
          session_id: session_id,
          c2u_recorder: WebSocketFrameRecorder.new(session_id, :client_to_server, recorder_opts),
          u2c_recorder: WebSocketFrameRecorder.new(session_id, :server_to_client, recorder_opts)
        ]
    end
  rescue
    e ->
      Logger.error(
        "[WebSocketUpgrade] build_relay_recorders failed: #{inspect(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      []
  end

  # W6.5: the upstream may coalesce its 101 head with the first server-pushed
  # frame bytes in one recv. Those carryover bytes are written to the inbound
  # by `maybe_send_carryover/2` but bypass the relay's `feed_recorder` — so
  # without handing them to the recorder the u2c frame recorder starts
  # MID-FRAME and either dies on a bogus boundary or records garbage.
  #
  # They are handed over as BYTES, not fed here: a recorder opens its
  # permessage-deflate zlib stream on the first compressed frame it sees, and
  # a zlib stream belongs to the process that opened it. This function runs in
  # the connection process, while the recorder is fed by `WebSocketRelay`'s
  # per-direction processes — feeding it here would open the stream in the
  # wrong process and every later inflate would fail with
  # `:not_on_controlling_process`, killing recording for the session. The
  # relay feeds these bytes as the direction's first input, in the process
  # that owns the recorder from then on.
  #
  # Public (`@doc false`) for the unit test; the recorder pipeline needs DB
  # session infra the unit harness doesn't have.
  @doc false
  @spec seed_u2c_carryover(keyword(), binary()) :: keyword()
  def seed_u2c_carryover(relay_opts, carryover),
    do: seed_carryover(relay_opts, :u2c_recorder, :u2c_seed_bytes, carryover)

  # c2u mirror of seed_u2c_carryover/2: client bytes forwarded from the
  # forwarder's recv_buffer by `maybe_send_client_carryover/3` bypass the
  # relay's feed_recorder the same way the upstream's 101-coalesced bytes do.
  @doc false
  @spec seed_c2u_carryover(keyword(), binary()) :: keyword()
  def seed_c2u_carryover(relay_opts, carryover),
    do: seed_carryover(relay_opts, :c2u_recorder, :c2u_seed_bytes, carryover)

  defp seed_carryover(relay_opts, _recorder_key, _seed_key, <<>>), do: relay_opts

  defp seed_carryover(relay_opts, recorder_key, seed_key, carryover) do
    case Keyword.get(relay_opts, recorder_key) do
      nil -> relay_opts
      _recorder -> Keyword.put(relay_opts, seed_key, carryover)
    end
  end

  # Forward an optional `:ws_drain_timeout_ms` from the inbound state through
  # to `WebSocketRelay.relay/3`'s `:drain_timeout_ms`. Production state never
  # sets this key, so the relay keeps its 2000ms half-close grace; tests pin a
  # tiny value so teardown doesn't eat the full grace on every case.
  defp maybe_put_drain_timeout(relay_opts, state) do
    case Map.get(state, :ws_drain_timeout_ms) do
      ms when is_integer(ms) -> Keyword.put(relay_opts, :drain_timeout_ms, ms)
      _ -> relay_opts
    end
  end

  # The tenant's `websocket_close_on_recording_stop`. Only a session that is
  # recorded has a recorder that can stop, so the setting is read for those.
  defp put_close_on_recording_stop(relay_opts, state) do
    recorded? =
      Keyword.has_key?(relay_opts, :c2u_recorder) or Keyword.has_key?(relay_opts, :u2c_recorder)

    if recorded? and
         Alternera.Settings.get_websocket_close_on_recording_stop(Map.get(state, :tenant_id)),
       do: Keyword.put(relay_opts, :close_on_recording_stop, true),
       else: relay_opts
  end

  defp finalize_session_recording(nil, _summary), do: :ok

  defp finalize_session_recording(session_id, summary) when is_binary(session_id) do
    bytes_c2u = Map.get(summary, :bytes_client_to_upstream, 0)
    bytes_u2c = Map.get(summary, :bytes_upstream_to_client, 0)
    close_reason = Map.get(summary, :close_reason, :half_close)

    # update_stats/3 writes arg 2 -> bytes_sent, arg 3 -> bytes_received, and by
    # this system's convention server->client is "sent", client->server is
    # "received" (see WebSocketRecorder.bump_counters/4).
    WebSocketRecorder.update_stats(session_id, bytes_u2c, bytes_c2u)
    WebSocketRecorder.record_close(session_id, nil, Atom.to_string(close_reason))
    :ok
  rescue
    e ->
      Logger.error(
        "[WebSocketUpgrade] finalize_session_recording failed: #{inspect(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      :ok
  end

  # The body bytes of a declined upgrade that were relayed: `rest` is what
  # arrived with the response head, and the connection is closed after it, so
  # a long body is cut for the client and here alike. The recorder stores a
  # decoded body, never wire framing, so a chunked body is unwrapped and a
  # declared length is honoured.
  defp declined_body(_response_headers, <<>>), do: <<>>

  defp declined_body(response_headers, rest) do
    cond do
      chunked?(response_headers) ->
        unchunk(rest)

      length = declared_length(response_headers) ->
        binary_part(rest, 0, min(length, byte_size(rest)))

      true ->
        rest
    end
  end

  defp chunked?(response_headers) do
    case header_value_ci(response_headers, "transfer-encoding") do
      value when is_binary(value) -> String.contains?(HeaderUtils.lower_value(value), "chunked")
      _ -> false
    end
  end

  defp declared_length(response_headers) do
    with value when is_binary(value) <- header_value_ci(response_headers, "content-length"),
         {length, ""} when length >= 0 <- Integer.parse(HeaderUtils.trim(value)) do
      length
    else
      _ -> nil
    end
  end

  defp unchunk(bytes) do
    case H1ChunkedDecoder.feed(H1ChunkedDecoder.new(unwrap: true), bytes) do
      {:done, decoded, _leftover, _trailers} -> decoded
      {:more, decoded, _decoder} -> decoded
      {:error, _reason} -> <<>>
    end
  end

  defp parse_response_headers(head_bytes) do
    case :binary.split(head_bytes, HeaderUtils.crlf()) do
      [_status_line, rest] ->
        rest
        |> :binary.split(HeaderUtils.crlf(), [:global, :trim_all])
        |> Enum.reduce({%{}, nil}, fn line, {acc, last_key} ->
          # RFC 7230 §3.2.4 obs-fold: a line beginning with SP/HTAB is a
          # continuation of the previous header's value. Append it (rather
          # than dropping it via the fallback) so multi-line values like a
          # folded Sec-WebSocket-Extensions aren't silently truncated.
          if last_key != nil and String.match?(line, ~r/^[ \t]/) do
            {fold_into_last(acc, last_key, HeaderUtils.trim(line)), last_key}
          else
            case :binary.split(line, HeaderUtils.colon()) do
              [k, v] ->
                # Preserve original key casing (first-seen casing wins),
                # matching `headers_list_to_map/1` on the request side.
                key = HeaderUtils.trim(k)
                stored_key = ci_existing_key(acc, HeaderUtils.entering_name(key)) || key
                {put_response_header(acc, stored_key, HeaderUtils.trim(v)), stored_key}

              _ ->
                {acc, last_key}
            end
          end
        end)
        |> elem(0)

      _ ->
        %{}
    end
  end

  # Duplicate headers combine per RFC 7230 §3.2.2 instead of last-wins —
  # except Set-Cookie, which stays a list (cookies may contain commas;
  # `HttpExchangeRecorder.normalize_response_headers/1` keeps list values
  # intact for set-cookie and joins them for everything else).
  defp put_response_header(acc, stored_key, value) do
    set_cookie? = HeaderUtils.lower?(stored_key, "set-cookie")

    case {Map.fetch(acc, stored_key), set_cookie?} do
      {:error, true} ->
        Map.put(acc, stored_key, [value])

      {:error, false} ->
        Map.put(acc, stored_key, value)

      {{:ok, existing}, true} when is_list(existing) ->
        Map.put(acc, stored_key, existing ++ [value])

      {{:ok, existing}, false} ->
        Map.put(acc, stored_key, existing <> ", " <> value)
    end
  end

  # Append an obs-fold continuation fragment to the most recent value of
  # `last_key` (the tail element when the value is a Set-Cookie list).
  defp fold_into_last(acc, last_key, fragment) do
    Map.update!(acc, last_key, fn
      values when is_list(values) -> List.update_at(values, -1, &(&1 <> " " <> fragment))
      value when is_binary(value) -> value <> " " <> fragment
    end)
  end

  defp response_pmd_negotiated?(headers_map) do
    case header_value_ci(headers_map, "sec-websocket-extensions") do
      v when is_binary(v) -> String.contains?(HeaderUtils.lower_value(v), "permessage-deflate")
      _ -> false
    end
  end

  # The stored request header map, keyed by the names of `parsed.headers`
  # as they are (lower case already); a repeated name's values are joined.
  defp headers_list_to_map(headers) do
    Enum.reduce(headers, %{}, fn {k, v}, acc ->
      k = to_string(k)

      case acc do
        %{^k => existing} -> Map.put(acc, k, HeaderFold.join(k, existing, v))
        _ -> Map.put(acc, k, v)
      end
    end)
  end

  defp ci_existing_key(map, lower_key) do
    Enum.find(Map.keys(map), fn k -> HeaderUtils.lower?(k, lower_key) end)
  end

  defp header_value_ci(map, name) do
    HeaderUtils.get_header_case_insensitive(map, name)
  end

  defp split_path_and_query(target) do
    case String.split(target, "?", parts: 2) do
      [p] ->
        {p, %{}}

      [p, q] ->
        {p, HttpUtils.parse_query_string(q)}
    end
  end

  # Path + query for the recorded session / upgrade-exchange rows. The
  # target is normalized to origin-form first: a forward-proxy client may
  # send `GET ws://host:port/path`, and prefixing that absolute URI with
  # `scheme://host:port` recorded `ws://host:portws://host:port/path`.
  defp recording_path_and_query(parsed) do
    parsed
    |> Map.get(:target, "/")
    |> origin_form_target()
    |> split_path_and_query()
  end

  # What is redacted for this handshake: the tenant's lists, plus what its
  # matched Configuration steps add, as for any exchange
  # (`Streaming.Recording`).
  defp redaction_scope(state, parsed) do
    DataRedactor.scope(state.tenant_id, redaction_directives(parsed))
  end

  defp redaction_directives(parsed) do
    case Map.get(parsed, :metadata) do
      %ExchangeMetadata{directives: directives} -> directives
      _none -> %{}
    end
  end

  # The request head as both rows store it, `{path, headers, query_params}`.
  # `HttpExchangeRecorder` takes a request's headers and query as already
  # redacted (it redacts only the response's), so they are redacted here:
  # neither row may be built from `parsed.headers` directly.
  defp recorded_request_head(parsed, scope) do
    {path, query_params} = recording_path_and_query(parsed)

    {path, parsed.headers |> headers_list_to_map() |> DataRedactor.redact_headers(scope),
     DataRedactor.redact_query_params(query_params, scope)}
  end

  # URL recorded as `websocket_sessions.upstream_url`.
  # Public (`@doc false`) for the unit test; the recorder pipeline needs DB
  # session infra the unit harness doesn't have.
  @doc false
  @spec websocket_session_url(map(), map()) :: String.t()
  def websocket_session_url(state, parsed) do
    {path, _query_params} = recording_path_and_query(parsed)
    build_websocket_url(state, parsed, path)
  end

  # URL recorded on the upgrade's `http_exchanges` row. Public (`@doc false`)
  # for the same reason as `websocket_session_url/2`.
  @doc false
  @spec upgrade_exchange_url(map(), map()) :: String.t()
  def upgrade_exchange_url(state, parsed) do
    {path, _query_params} = recording_path_and_query(parsed)
    build_request_url(state, parsed, path)
  end

  defp build_websocket_url(state, parsed, path) do
    scheme = ws_protocol(state)
    "#{scheme}://#{parsed.host}:#{parsed.port}#{path}"
  end

  defp ws_protocol(%{upstream_scheme: :https}), do: "wss"
  defp ws_protocol(_state), do: "ws"

  defp inbound_connection_id_from(%{auth_info: %{inbound_connection_id: id}}), do: id
  defp inbound_connection_id_from(%{inbound_connection_id: id}), do: id
  defp inbound_connection_id_from(_), do: nil

  # Feature 026: recording attribution IP. The reverse ingress captures the
  # real peer IP into `reverse.client_ip`; client-supplied headers are never
  # trusted for attribution (contract `ingress_behavior.md` "Forwarding").
  # Forward path unchanged: `state.client_ip`.
  defp effective_client_ip(state) do
    case Map.get(state, :reverse) do
      %{client_ip: ip} when is_binary(ip) and ip != "" -> ip
      _ -> Map.get(state, :client_ip)
    end
  end

  # websocket_sessions has no dedicated direction/site columns (unlike
  # http_exchanges) — carry the reverse provenance in the session's
  # free-form metadata so operators can tell reverse sessions apart.
  defp ws_session_metadata(state) do
    base = %{forwarding_mode: "streaming"}

    case Map.get(state, :reverse) do
      %{site_id: site_id} ->
        Map.merge(base, %{direction: "reverse", reverse_site_id: site_id})

      _ ->
        base
    end
  end

  # Twin of `H1PoolForwarder.put_reverse_recording_ctx/3` for the WS 101 /
  # 4xx / 5xx upgrade exchange rows: `HttpExchangeRecorder` reads
  # `:direction` (default :forward) and `:reverse_site_id` straight off
  # `prepared_request`, so reverse upgrade rows land with
  # `direction: "reverse"` + the site id (FR-024..026). Identity on the
  # forward path.
  # The environment the handshake ran in (`Proxy.RequestEnvironment`), once
  # the door set it; the recorder resolves it otherwise.
  defp put_request_environment(record, auth_info) do
    case RequestEnvironment.fetch(auth_info) do
      {:ok, environment_id} -> Map.put(record, :environment_id, environment_id)
      :error -> record
    end
  end

  defp put_reverse_exchange_fields(prepared_request, state) do
    case Map.get(state, :reverse) do
      %{site_id: site_id} ->
        prepared_request
        |> Map.put(:direction, :reverse)
        |> Map.put(:reverse_site_id, site_id)

      _ ->
        prepared_request
    end
  end

  # ── http_exchange recording for the WS upgrade itself ────────────────
  #
  # Contract pinned by `system_test/websocket_session_recording_test`
  # (despite the name, the test asserts the contract is path-agnostic —
  # any forwarding mode that completes a WS upgrade emits an
  # http_exchange row for the 101 + a WebSocketSession row for the
  # session). Failure terminal arms emit 4xx/5xx rows so operators see
  # rejected upgrade attempts in the monitor.

  # Feature 038: the five termination keys the recorder reads off
  # `Response.private`. An upgrade never streams a body to the client before
  # its head, so a non-delivered one always ended awaiting the head.
  defp termination_private(nil) do
    %{termination: nil, termination_phase: nil, termination_reason: nil}
  end

  defp termination_private(termination) do
    {termination, reason} = Termination.classify(termination)

    %{
      termination: termination,
      termination_phase: :awaiting_response_head,
      termination_reason: reason
    }
  end

  # `opts` (feature 038): `termination:` — how a NON-delivered upgrade
  # exchange ended. Absent ⇒ delivered: the 101, and any upstream response
  # forwarded verbatim (a 4xx/5xx the upstream really sent is a delivered
  # exchange, not an aborted one).
  defp safe_record_upgrade_exchange(
         state,
         parsed,
         status,
         resp_headers,
         req_at,
         start_us,
         body \\ <<>>,
         opts \\ []
       )

  defp safe_record_upgrade_exchange(
         %{tenant_id: nil},
         _parsed,
         _status,
         _resp_headers,
         _req_at,
         _start_us,
         _body,
         _opts
       ),
       do: :ok

  defp safe_record_upgrade_exchange(
         state,
         parsed,
         status,
         response_headers_list,
         requested_at,
         started_us,
         body,
         opts
       ) do
    response_time_us = System.monotonic_time(:microsecond) - started_us
    scope = redaction_scope(state, parsed)
    {clean_path, request_headers_map, query_params} = recorded_request_head(parsed, scope)

    prepared_request =
      %{
        # The id the door minted for the request: a `traceparent` the site
        # sent upstream names it (`reverse_put_traceparent/3`).
        record_id: Map.get(parsed, :exchange_record_id) || Uniq.UUID.uuid7(),
        method: parsed.method,
        url: build_request_url(state, parsed, clean_path),
        headers: request_headers_map,
        query_params: query_params,
        body: <<>>,
        client_ip: effective_client_ip(state),
        user_agent: header_value_ci(request_headers_map, "user-agent"),
        requested_at: requested_at,
        user_id: auth_info_field(state, :client_id),
        client_id: auth_info_field(state, :client_id),
        tenant_id: state.tenant_id,
        auth_method: auth_info_field(state, :method),
        auth_ip: effective_client_ip(state),
        client_protocol: "HTTP/1.1",
        original_body_size: 0,
        inbound_connection_id: inbound_connection_id_from(state),
        request_trailing_headers: [],
        # The handshake's trace when it is not its own id: the client's valid
        # `traceparent`, read by the HTTP/1.1 door (`Proxy.TraceContext`).
        trace_id: Map.get(parsed, :trace_id),
        # The tenant's correlation header's value (`Proxy.CorrelationHeader`):
        # the handshake's, else the exchange's id where the site adds it.
        correlation_id:
          CorrelationHeader.for_recording(parsed.headers, state.tenant_id, scope,
            exchange_id: Map.get(parsed, :exchange_record_id),
            sends?: get_in(state, [:reverse, :send_correlation_id]) == true
          ),
        # The forwarding headers the reverse site dropped from the handshake
        # (`H1PoolForwarder`'s `parsed.dropped_forwarding`); nil when none.
        dropped_request_headers:
          Recording.dropped_headers_for_storage(Map.get(parsed, :dropped_forwarding), scope),
        # The scope the recorder applies to the response's headers and body
        # and to the pipeline executions.
        redaction: scope
      }
      |> Map.merge(RecordedClient.fields(Map.get(state, :auth_info)))
      |> put_request_environment(Map.get(state, :auth_info))
      |> put_reverse_exchange_fields(state)
      |> put_pipeline_fields(parsed, Map.get(state, :auth_info))
      |> put_spy_test_info(parsed, status, response_headers_list, response_time_us, body)

    response_struct = %Response{
      status: status,
      headers: response_headers_list,
      # The synthesized error body the client received (empty for
      # forwarded upstream responses) — an empty 502 body in the monitor
      # is indistinguishable from a successful empty response.
      body: body,
      trailers: [],
      private: termination_private(Keyword.get(opts, :termination))
    }

    count_simulated(state, prepared_request, status, response_time_us, opts)

    HttpExchangeRecorder.record_exchange_async(
      prepared_request,
      response_struct,
      response_time_us
    )

    emit_upgrade_request_telemetry(state, status, response_time_us)

    :ok
  rescue
    e ->
      Logger.error(
        "[WebSocketUpgrade] safe_record_upgrade_exchange failed: #{inspect(e)}\n" <>
          Exception.format_stacktrace(__STACKTRACE__)
      )

      :ok
  end

  # The pipelines ran on the handshake before it got here, and what they did
  # belongs on its row as on any request's: the fields every recording takes
  # from the exchange's metadata (`Recording.exchange_fields/1`), from which
  # the recorder also writes the pipeline executions when the pipelines ask
  # for them. Without them a pipeline could change a handshake and leave no
  # trace.
  # A simulated handshake in its run's result, as `Recording.emit/2` counts
  # the exchanges it records.
  defp count_simulated(state, request, status, response_time_us, opts) do
    case state |> Map.get(:auth_info) |> Simulated.of() do
      nil ->
        :ok

      simulated ->
        SimulationHook.count(simulated, %{
          method: request.method,
          host: URI.parse(request.url).host || "",
          status: status,
          duration_us: response_time_us,
          refused: nil,
          completed?: Keyword.get(opts, :termination) == nil
        })
    end
  end

  defp put_pipeline_fields(prepared_request, parsed, auth_info) do
    case Map.get(parsed, :metadata) do
      %ExchangeMetadata{} = meta ->
        simulated = Simulated.of(auth_info)

        meta =
          meta
          |> ExchangeMetadata.put(:draft, DraftCall.recorded(auth_info))
          |> ExchangeMetadata.put(:simulation, Simulated.recorded(simulated))

        prepared_request =
          Map.put(prepared_request, :simulation_run_id, Simulated.run_id(simulated))

        Map.merge(prepared_request, Recording.exchange_fields(meta))

      _none ->
        prepared_request
    end
  end

  # A spy the handshake matched is evaluated against the answer the client
  # got: the 101, or a declined upgrade's status, headers and relayed body.
  # The result goes to the recorder, which writes the test execution. The
  # spy's result headers are NOT added to the response, as they are on a
  # plain request: a 101 head goes to the client as the upstream wrote it.
  defp put_spy_test_info(prepared_request, parsed, status, response_headers, time_us, body) do
    case Map.get(parsed, :spy_info) do
      %{} = spy_info when map_size(spy_info) > 0 ->
        {spy_status, results} =
          SpyInjection.evaluate(
            spy_info,
            [{":status", Integer.to_string(status)} | header_pairs(response_headers)],
            time_us,
            body
          )

        duration = if is_map(results), do: Map.get(results, :evaluation_duration_us, 0), else: 0

        spy_test_info =
          H1PoolForwarder.build_spy_test_info(%{
            spy_result: %{
              spy_info: spy_info,
              status: spy_status,
              assertion_results: results,
              evaluation_duration_us: duration
            }
          })

        Map.put(prepared_request, :spy_test_info, spy_test_info)

      _ ->
        prepared_request
    end
  end

  # This path keeps response headers as a map of name to value or values;
  # `SpyInjection` reads a list of pairs, one per value.
  defp header_pairs(headers) when is_map(headers) do
    Enum.flat_map(headers, fn {name, value} ->
      for v <- List.wrap(value), do: {name, v}
    end)
  end

  defp header_pairs(headers) when is_list(headers), do: headers

  # An upgrade attempt IS a request the proxy served, and it already leaves an
  # http_exchange row — but this path records directly rather than through
  # `Streaming.Recording.emit/2`, so it used to reach none of the request
  # metrics. Req/sec, response time and the status counters therefore
  # under-reported by exactly the number of upgrades, which on a
  # WebSocket-heavy tenant is most of its traffic.
  #
  # Emitted from the one chokepoint every terminal arm goes through, so a
  # refused upgrade counts as the 4xx/5xx it actually was rather than
  # vanishing. The relay's own session time is NOT in here: `started_us`
  # closes at the handshake, which is what makes this comparable to any
  # other request's latency.
  defp emit_upgrade_request_telemetry(state, status, response_time_us) do
    :telemetry.execute(
      [:alternera, :hot_path, :total_request],
      %{duration: response_time_us},
      %{
        tenant_id: state.tenant_id,
        # The upgrade handshake is HTTP/1.1 by definition — RFC 6455 has no
        # HTTP/2 form, and this codec only ever sees the h1 shape.
        protocol: :http1,
        status_class: Recording.status_class(status)
      }
    )

    :ok
  rescue
    _ -> :ok
  end

  defp auth_info_field(%{auth_info: ai}, key) when is_map(ai), do: Map.get(ai, key)
  defp auth_info_field(_, _), do: nil

  defp build_request_url(state, parsed, path) do
    scheme = if state.upstream_scheme == :https, do: "https", else: "http"
    "#{scheme}://#{parsed.host}:#{parsed.port}#{path}"
  end
end
