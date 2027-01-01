defmodule Alternera.Proxy.SecureIngress do
  @moduledoc """
  TLS + mTLS acceptance on the shared forward-proxy port (feature 029;
  contracts/listener_behavior.md).

  The front door's protocol detector already classifies a TLS ClientHello
  (`ConnectionProtocolDetector`); this module owns everything after that
  classification: pushing the consumed bytes back (`:gen_tcp.unrecv/2`, the
  `Connect.setup_protocol_detection/8` precedent), terminating TLS with the
  installation's endpoint certificate, and resolving a presented client
  certificate to a `client` via `ProxyClientCertStore.match/1`.

  Refusal doctrine (contract §2): every path that does not yield a working
  connection CLOSES the socket and logs why. A presented-but-unmatched
  certificate is NEVER downgraded to anonymous (FR-009) — it is refused
  post-handshake, logged, recorded to `certificate_errors` when a tenant is
  attributable, and counted in telemetry.

  CONNECT inside the TLS leg is intercepted under exactly the conditions the
  plain leg uses (Amendment 5, FR-019) — there is no TLS-leg-specific
  interception policy. Terminating the inner TLS needs a server-side
  handshake OVER an `:sslsocket`, which `:ssl` will not drive directly; the
  handshake therefore runs on a custom `cb_info` transport
  (`SecureIngress.TlsInTls`) that makes the outer socket masquerade as the
  inner one. Where the tenant is not configured for interception, or has no
  CA to forge with, the tunnel stays a blind passthrough — the fallback is
  always passthrough, never a silent TLS strip.

  An intercepted tunnel need not carry TLS at all: `ws://` and plain
  `http://` through a CONNECT open with a request head, so the tunnel's
  first bytes are classified before anything is driven at them (the plain
  leg's `Connect.detect_and_handle_protocol/10` branch), and cleartext is
  handed straight to the H1 front door.
  """

  require Logger
  # Record macros for SAN extraction — the shared module exposes the OTP
  # records and leaves reading them to each caller's policy code.
  require Alternera.SSL.X509

  alias Alternera.EndpointConfig
  alias Alternera.Licensing
  alias Alternera.Proxy.Authenticator
  alias Alternera.Proxy.AuthRateLimiter
  alias Alternera.Proxy.CertificateErrorRecorder
  alias Alternera.Proxy.ClientNetworks
  alias Alternera.Proxy.Connect
  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.DraftCall
  alias Alternera.Proxy.Interceptors.TestHook
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.RelayClientAddressAccess
  alias Alternera.Proxy.SecureIngress.Preamble
  alias Alternera.Proxy.SecureIngress.SessionTickets
  alias Alternera.Proxy.SecureIngress.TlsInTls
  alias Alternera.Proxy.SignInCopy
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.SSL.EndpointCertificateProvisioner
  alias Alternera.SSL.KeyExchangePolicy
  alias Alternera.SSL.ProxyClientCertStore
  alias Alternera.SSL.TLSConfig
  alias Alternera.SSL.UpstreamClientCertificateValidation
  alias Alternera.SSL.X509

  @handshake_timeout_ms 2_000
  @connect_head_cap_bytes 16_384
  @dial_timeout_ms 30_000
  # Bounded so a client that opens a tunnel and then stalls cannot hold the
  # handler (and its tenant connection slot) indefinitely. Matches the plain
  # leg's MITM handshake budget.
  @inner_handshake_timeout_ms 2_000
  # Budget for classifying an intercepted tunnel's opening bytes when the
  # client did not pipeline them behind the CONNECT head. Matches the inner
  # handshake's budget: the alternative is a client that opens a tunnel and
  # says nothing holding the handler for the full idle timeout.
  @tunnel_first_byte_timeout_ms 2_000
  # The methods the plain leg accepts as "this tunnel is cleartext HTTP"
  # (Connect.detect_and_handle_protocol/10) — G/P/D/H/O/C/T covers every
  # standard method's first letter, including the WebSocket upgrade's GET.
  @http_method_first_bytes [?G, ?P, ?D, ?H, ?O, ?C, ?T]
  @default_connect_port 443
  @expiry_warning_days 30
  # subjectAltName
  @san_oid {2, 5, 29, 17}
  # Names that only ever resolve on the box itself, so a certificate claiming
  # nothing else is unusable to a remote client.
  @loopback_names ~w(localhost 127.0.0.1 ::1 ip6-localhost)
  # Both SAN warnings end here: the generated certificate is created once and
  # never regenerated, so changing the env var alone fixes nothing.
  @san_remedy "The generated certificate is never re-issued automatically — " <>
                "either supply SECURE_INGRESS_CERTFILE/KEYFILE (they always win), or " <>
                "deactivate the active SSL.EndpointCertificate row and restart to have " <>
                "a fresh one generated."

  ## ── config ─────────────────────────────────────────────────────────

  @doc "The `:secure_ingress` config block (defaults in config.exs)."
  def config, do: Alternera.ScopedEnv.get(:secure_ingress, [])

  @doc "Plaintext ingress policy: `:allow` (default) or `:deny` (FR-014)."
  def plaintext_policy do
    case Keyword.get(config(), :plaintext, :allow) do
      :deny -> :deny
      _ -> :allow
    end
  end

  @doc """
  Operator-provisioned endpoint cert/key file paths
  (`SECURE_INGRESS_CERTFILE/KEYFILE`), `nil` when not configured. Always
  wins over the in-app generated certificate — this is the real-CA
  production path.
  """
  def configured_cert_paths do
    cfg = config()

    case {Keyword.get(cfg, :certfile), Keyword.get(cfg, :keyfile)} do
      {certfile, keyfile} when is_binary(certfile) and is_binary(keyfile) ->
        %{certfile: certfile, keyfile: keyfile}

      # Exactly one half set is a misconfiguration, not "unconfigured" — a
      # mistyped variable or a secret that mounted only one file. Returning a
      # bare nil made it indistinguishable from the two-unset case: boot then
      # generates a self-signed certificate, logs the reassuring "in-app
      # generated endpoint certificate" line, and every client pinning the
      # operator's CA fails its handshake with nothing in the log to explain
      # it. Every other failure on this path is loud; so is this one now.
      {certfile, keyfile} when is_binary(certfile) or is_binary(keyfile) ->
        warn_throttled(
          :half_configured_cert_paths,
          "[SecureIngress] SECURE_INGRESS_#{missing_cert_path_half(certfile)} is not set while " <>
            "its counterpart is — an operator-provisioned endpoint certificate needs BOTH. " <>
            "IGNORING the configured half and falling back to the in-app generated " <>
            "certificate; clients pinning your CA will fail until both are set."
        )

        nil

      _ ->
        nil
    end
  end

  defp missing_cert_path_half(certfile) when is_binary(certfile), do: "KEYFILE"
  defp missing_cert_path_half(_certfile), do: "CERTFILE"

  @doc """
  The endpoint TLS identity to serve, `nil` when none is available:
  operator-configured paths first, else the in-app generated
  `SSL.EndpointCertificate`'s materialized files (amendment 4).

  Called per TLS connection, so the generated branch is a pure filesystem
  check — no DB. The database-backed half is
  `EndpointCertificateProvisioner.materialized_paths/0`, which rewrites this
  node's files when they are missing or are not the active row's material.
  It runs in the boot provisioning task and then every thirty seconds in
  `SSL.EndpointCertificateReconciler`.

  Consequence on a multi-node installation: `regenerate/1` and the automatic
  renewal write files only on the node they run on. Nodes share a database,
  not a cluster, so nothing announces the rotation; every other node keeps
  serving the previous certificate until its own reconciler notices the
  active row changed, at most one interval later. See the rotation note in
  docs/SECURE_INGRESS.md.
  """
  def cert_paths do
    configured_cert_paths() || EndpointCertificateProvisioner.local_paths_if_materialized()
  end

  @doc """
  Whether the endpoint identity is usable right now: `:ok`, or the
  `{:error, reason}` a TLS connection attempt would be refused with.

  Exactly what `tls_accept/3` gates on (same code path, same memoised
  verdict), exposed so the check is reachable without opening a socket.
  """
  @spec endpoint_cert_status() :: :ok | {:error, atom() | tuple()}
  def endpoint_cert_status do
    case ensure_endpoint_cert() do
      {:ok, _paths} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Boot-time status logging, called once from the listener's init: exactly
  one loud line when TLS is unavailable (missing/unreadable endpoint cert)
  and a warning when the endpoint certificate expires within
  #{@expiry_warning_days} days. Never raises — the plain path must come up
  regardless.
  """
  def log_boot_status do
    log_endpoint_status()
    log_relay_licence_status()
    log_plaintext_policy()

    :ok
  end

  defp log_endpoint_status do
    cond do
      not Licensing.feature_enabled_at_boot?(:secure_ingress) ->
        Logger.info("[SecureIngress] :secure_ingress not licensed — TLS on the proxy port is off")

      cert_paths() == nil ->
        # The in-app provisioning task (application.ex) runs asynchronously
        # after the supervision tree is up, and cert_paths/0 is re-evaluated
        # per connection — so on a first licensed boot TLS activates by
        # itself moments after this line.
        Logger.info(
          "[SecureIngress] no endpoint certificate yet " <>
            "(SECURE_INGRESS_CERTFILE/KEYFILE unset, no generated certificate " <>
            "materialized) — TLS is off until in-app provisioning completes"
        )

      true ->
        source =
          if configured_cert_paths(),
            do: "operator-configured endpoint certificate",
            else: "in-app generated endpoint certificate"

        case validate_cert_files(cert_paths()) do
          :ok ->
            log_endpoint_expiry(cert_paths().certfile)
            if configured_cert_paths() == nil, do: log_san_coverage(cert_paths().certfile)

            Logger.info(
              "[SecureIngress] TLS enabled on the proxy port " <>
                "(#{source}, plaintext: #{plaintext_policy()})"
            )

          {:error, reason} ->
            Logger.error(
              "[SecureIngress] #{source} unusable " <>
                "(#{inspect(reason)}) — TLS connection attempts will be refused"
            )
        end
    end
  end

  defp log_relay_licence_status do
    if Licensing.feature_enabled_at_boot?(:secure_ingress) and
         not Licensing.feature_enabled_at_boot?(:secure_relay) do
      Logger.info(
        "[SecureIngress] :secure_relay not licensed — the rpsr/1 channel-auth token is not " <>
          "offered; a companion relay still connects over http/1.1 but loses channel auth " <>
          "and real-client attribution"
      )
    end
  end

  defp log_plaintext_policy do
    if plaintext_policy() == :deny do
      Logger.info(
        "[SecureIngress] plaintext ingress policy: DENY — unencrypted proxy connections will be refused"
      )
    end
  end

  ## ── TLS accept (contract §2) ───────────────────────────────────────

  @typedoc """
  Successful accept: the TLS socket plus what the handshake (and, on
  `rpsr/1` connections, the channel-auth preamble — feature 030) established.

  `identity` is one of THREE shapes (research D3):

    * cert-authenticated — `%{fingerprint:, entry:}`, optionally extended
      with `password_satisfied: true` (the preamble credential resolved to
      the entry's user) and `preamble_client_ip`
    * password-authenticated — `%{channel_auth: auth_info,
      password_satisfied: true, preamble_client_ip: ip | nil}` (no cert;
      the preamble credential selected the identity, D13)
    * anonymous — `nil` (per-request auth downstream, exactly as before 030)

  `buffered` is the preamble parser's over-read: bytes past the terminator
  that belong to the verbatim client stream (D2). `""` on non-`rpsr/1`
  connections.
  """
  @type accept :: %{
          ssl_socket: :ssl.sslsocket(),
          handshake_duration_us: non_neg_integer(),
          identity: nil | map(),
          buffered: binary()
        }

  @doc """
  Terminate TLS on a freshly-classified connection and resolve the client
  certificate (if presented). `initial_data` is whatever the protocol
  detector consumed — it is pushed back with `:gen_tcp.unrecv/2` so
  `:ssl.handshake/3` sees the untouched stream.

  Returns `{:ok, accept}` or `{:error, reason}`; on error the socket is
  already closed and the refusal logged (and recorded/counted where the
  contract says so). Callers only propagate.
  """
  @spec tls_accept(:gen_tcp.socket(), binary(), String.t()) ::
          {:ok, accept()} | {:error, atom()}
  def tls_accept(socket, initial_data, client_ip) do
    with :ok <- ensure_licensed(),
         {:ok, paths} <- ensure_endpoint_cert(),
         :ok <- unrecv(socket, initial_data) do
      do_handshake(socket, paths, client_ip)
    else
      {:error, reason} ->
        refuse_pre_handshake(socket, reason)
    end
  end

  defp ensure_licensed do
    if Licensing.feature_enabled_at_boot?(:secure_ingress) do
      :ok
    else
      {:error, :not_licensed}
    end
  end

  defp ensure_endpoint_cert do
    case cert_paths() do
      nil ->
        {:error, :no_endpoint_cert}

      paths ->
        case cached_validate_cert_files(paths) do
          :ok -> {:ok, paths}
          {:error, reason} -> {:error, {:endpoint_cert_unreadable, reason}}
        end
    end
  end

  defp unrecv(socket, data) do
    case :gen_tcp.unrecv(socket, data) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.error(
          "[SecureIngress] unrecv of #{byte_size(data)} detection bytes failed: #{inspect(reason)}"
        )

        {:error, :unrecv_failed}
    end
  end

  defp refuse_pre_handshake(socket, reason) do
    log_refusal(reason)

    :telemetry.execute(
      [:alternera, :secure_ingress, :refused],
      %{count: 1},
      %{reason: reason}
    )

    :gen_tcp.close(socket)
    {:error, refusal_reason(reason)}
  end

  defp refusal_reason({:endpoint_cert_unreadable, _detail}), do: :endpoint_cert_unreadable
  defp refusal_reason(reason), do: reason

  # `ensure_endpoint_cert/0` re-validates on EVERY connection, so a cert that
  # becomes unreadable after boot (rotation, permissions, deletion) takes TLS
  # down silently — `log_boot_status/0` only ever ran once. That deserves a
  # warning, not the debug level the routine refusals use; throttled so a
  # connection burst against a dark listener cannot flood the log.
  defp log_refusal(:not_licensed),
    do: Logger.debug("[SecureIngress] refusing TLS connection: not licensed")

  defp log_refusal({:endpoint_cert_unreadable, detail}) do
    warn_throttled(
      :endpoint_cert_unreadable,
      "[SecureIngress] endpoint certificate unusable (#{inspect(detail)}) — " <>
        "REFUSING every TLS connection on the proxy port until it is readable again"
    )
  end

  defp log_refusal(:no_endpoint_cert) do
    warn_throttled(
      :no_endpoint_cert,
      "[SecureIngress] no endpoint certificate available — refusing TLS connections " <>
        "(expected briefly at boot while in-app provisioning runs)"
    )
  end

  defp log_refusal(reason),
    do: Logger.debug("[SecureIngress] refusing TLS connection: #{inspect(reason)}")

  @refusal_warn_interval_ms 60_000

  # Memoised endpoint-cert validation verdict (see cached_validate_cert_files/1).
  @validation_cache_key {__MODULE__, :cert_files_validation}

  defp warn_throttled(key, message) do
    term_key = {__MODULE__, :last_refusal_warn, key}
    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(term_key, nil)

    if is_nil(last) or now - last >= @refusal_warn_interval_ms do
      :persistent_term.put(term_key, now)
      Logger.warning(message)
    end

    :ok
  end

  defp do_handshake(socket, paths, client_ip) do
    # verify_peer + accept-all verify_fun: we WANT the CertificateRequest on
    # the wire (so clients send their cert) but do NOT chain-validate —
    # identity is pinned by fingerprint against the registration store,
    # after the handshake, via :ssl.peercert/1 (research R1).
    #
    # The CertificateRequest must advertise NO certificate authorities, in
    # every TLS version: clients that honor the hint filter their certs_keys
    # by it and would silently send no certificate at all, since registered
    # certs are fingerprint-pinned with arbitrary issuers. `cacerts: []`
    # empties the TLS 1.2 DN list (verified against OTP: an empty anchor set
    # is accepted here because the verify_fun overrides every verification
    # event), and `certificate_authorities: false` suppresses the TLS 1.3
    # extension — that option is TLS 1.3 only, so it cannot cover 1.2 alone.
    ssl_opts = [
      certfile: String.to_charlist(paths.certfile),
      keyfile: String.to_charlist(paths.keyfile),
      # OTP defaults minus static ECDH — see TLSConfig.server_cipher_suites/0.
      ciphers: TLSConfig.server_cipher_suites(),
      # No SHA-1 handshake signature, on either TLS version — F34.
      signature_algs: TLSConfig.server_signature_algs(),
      # …while client certificates keep being judged by OTP's full list: a
      # SHA-1-signed client certificate is not what F34 is about, and this
      # door authenticates them. Before OTP 29.1.1 that had a cost: OTP
      # picked the handshake signature out of this list too, so a client
      # that narrowed its offer far enough was answered with SHA-224 here.
      # OTP 29.1.1 refuses that offer (TLSConfig.server_signature_algs_cert/0).
      # The reverse listener sets it only for a site that asks for client
      # certificates.
      signature_algs_cert: TLSConfig.server_signature_algs_cert(),
      verify: :verify_peer,
      fail_if_no_peer_cert: false,
      cacerts: [],
      certificate_authorities: false,
      verify_fun: {fn _cert, _event, state -> {:valid, state} end, []},
      # Feature 030 (D1): rpsr/1 is the companion relay's channel-auth
      # preamble. Server-preference selection means adding it FIRST changes
      # the outcome only for clients that offer it themselves — every
      # existing client keeps negotiating http/1.1 (or nothing).
      alpn_preferred_protocols: alpn_offer(),
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.3", :"tlsv1.2"],
      reuse_sessions: true,
      # :session_tickets is deliberately absent — SessionTickets owns it.
      # OTP's raw TCP→SSL upgrade cannot issue TLS 1.3 tickets (no
      # session_tickets_tracker; see Connect.perform_ssl_handshake's note),
      # so SessionTickets replicates the upgrade with a per-listener tracker
      # injected (`:stateless_with_cert` — the resumed handshake restores
      # the client cert for the fingerprint path below), falling back to a
      # ticketless handshake when unavailable.
      secure_renegotiate: true,
      sndbuf: 256 * 1024,
      recbuf: 256 * 1024,
      nodelay: true
    ]

    handshake_start = System.monotonic_time(:microsecond)
    result = SessionTickets.handshake(socket, ssl_opts, @handshake_timeout_ms)
    duration_us = System.monotonic_time(:microsecond) - handshake_start

    :telemetry.execute(
      [:alternera, :secure_ingress, :handshake],
      %{duration: duration_us},
      %{success: match?({:ok, _}, result)}
    )

    case result do
      {:ok, ssl_socket} ->
        with {:ok, accept} <- resolve_identity(ssl_socket, duration_us, client_ip) do
          authenticate_channel(accept, client_ip)
        end

      {:error, reason} ->
        # Includes handshake stalls (bounded by @handshake_timeout_ms) and
        # clients aborting. Not an attack signal per se — debug-level, but
        # counted.
        Logger.debug("[SecureIngress] TLS handshake failed: #{inspect(reason)}")

        :telemetry.execute(
          [:alternera, :secure_ingress, :refused],
          %{count: 1},
          %{reason: :handshake_failed}
        )

        :gen_tcp.close(socket)
        {:error, :handshake_failed}
    end
  end

  # The channel-auth relay is licensed separately (`:secure_relay`) from the
  # TLS ingress it rides on (`:secure_ingress`, free). Withholding the token
  # IS the gate, and ALPN is the right layer for it: a relay that offers only
  # rpsr/1 gets a `no_application_protocol` alert — a refusal that names the
  # thing it refused — while one that also offers http/1.1 simply falls back
  # to ordinary per-request auth with no channel identity.
  #
  # Boot snapshot, like every other gate on this path: a license flip must
  # not change what a half-open handshake negotiated.
  defp alpn_offer do
    if Licensing.feature_enabled_at_boot?(:secure_relay) do
      ["rpsr/1", "http/1.1"]
    else
      ["http/1.1"]
    end
  end

  defp resolve_identity(ssl_socket, duration_us, client_ip) do
    case :ssl.peercert(ssl_socket) do
      {:error, :no_peercert} ->
        {:ok, %{ssl_socket: ssl_socket, handshake_duration_us: duration_us, identity: nil}}

      {:ok, peer_der} ->
        fingerprint = X509.fingerprint(peer_der)

        case SignInCopy.certificate(ProxyClientCertStore.match(peer_der)) do
          {:ok, entry} ->
            # Unified auth model: with auth_match :all and :ip among the
            # user's methods, the source IP must ALSO be on the user's
            # allowlist — evaluated here, at handshake time (contract §3).
            # The :password member (if any) is request-scoped and enforced
            # by the dispatcher on the head request.
            # The user's allowed networks (`Proxy.ClientNetworks`) are a
            # second layer over every method, the certificate too.
            networks = ClientNetworks.check(entry.client_id, client_ip)

            cond do
              not ip_extra_satisfied?(entry, client_ip) ->
                refuse_unmatched_cert(ssl_socket, fingerprint, :ip_mismatch, client_ip)

              # A list that could not be read refuses too, under its own
              # reason: the address was not checked, not found outside.
              match?({:unavailable, _}, networks) ->
                {:unavailable, detail} = networks

                Logger.error(
                  "[SecureIngress] allowed networks of client #{entry.client_id} " <>
                    "could not be read: #{detail}"
                )

                refuse_unmatched_cert(ssl_socket, fingerprint, :networks_unavailable, client_ip)

              networks != :ok ->
                refuse_unmatched_cert(ssl_socket, fingerprint, :source_not_allowed, client_ip)

              true ->
                {:ok,
                 %{
                   ssl_socket: ssl_socket,
                   handshake_duration_us: duration_us,
                   identity: %{fingerprint: fingerprint, entry: entry}
                 }}
            end

          {:error, reason} ->
            refuse_unmatched_cert(ssl_socket, fingerprint, reason, client_ip)
        end

      {:error, reason} ->
        Logger.warning("[SecureIngress] peercert read failed: #{inspect(reason)} — closing")
        :ssl.close(ssl_socket)
        {:error, :peercert_unavailable}
    end
  end

  defp ip_extra_satisfied?(entry, client_ip) do
    if entry.auth_match == :all and :ip in entry.auth_methods do
      Authenticator.ip_matches_user?(client_ip, entry.client_id)
    else
      true
    end
  end

  ## ── rpsr/1 channel auth (feature 030, preamble_protocol.md) ────────

  # Post-handshake, post-cert-resolution: when the handshake negotiated the
  # relay's `rpsr/1` token, the first bytes inside TLS are the channel-auth
  # preamble. Every other negotiation outcome is byte-for-byte the 029
  # contract — no sniffing for preamble-shaped bytes is permitted.
  # The negotiated protocol is stamped onto `accept` rather than re-read
  # later: it decides the channel's ALPN recording AND whether the peer is a
  # relay (which must never be written to — see relay_channel?/1).
  defp authenticate_channel(accept, client_ip) do
    protocol =
      case :ssl.negotiated_protocol(accept.ssl_socket) do
        {:ok, protocol} -> protocol
        {:error, _} -> nil
      end

    accept = Map.put(accept, :alpn_protocol, protocol)

    case protocol do
      "rpsr/1" ->
        # Unreachable while alpn_offer/0 withholds the token — negotiation
        # can only select what we offered. Kept as the enforcement point of
        # record: the preamble grants a connection-wide identity, so it must
        # be impossible for a future ALPN change to open that path without
        # the licence coming along.
        if Licensing.feature_enabled_at_boot?(:secure_relay) do
          channel_auth_rpsr(accept, client_ip)
        else
          refuse_unlicensed_relay(accept, client_ip)
        end

      _ ->
        {:ok, Map.put(accept, :buffered, "")}
    end
  end

  # Zero bytes written, same as every other relay-channel refusal (D6): the
  # peer forwards whatever we send to a client speaking some other protocol.
  # Not an auth failure — the credential was never read — so the rate limiter
  # stays out of it; this is a licensing misconfiguration and reads as one.
  defp refuse_unlicensed_relay(%{ssl_socket: ssl_socket}, client_ip) do
    Logger.warning(
      "[SecureIngress] refusing rpsr/1 channel from #{client_ip}: " <>
        ":secure_relay is not licensed on this installation"
    )

    :telemetry.execute(
      [:alternera, :secure_ingress, :preamble],
      %{count: 1},
      %{result: :refused, reason: :relay_not_licensed}
    )

    :ssl.close(ssl_socket)
    {:error, {:preamble_refused, :relay_not_licensed}}
  end

  @doc """
  True when the peer on this TLS leg is the companion relay rather than the
  end client.

  A relay is a verbatim byte relay: anything the proxy writes is forwarded
  onward to a client that is speaking some other protocol entirely (h2c
  preface, TLS ClientHello, …), where an HTTP/1.1 status line can only
  surface as an opaque framing error. Refusals on such a channel close with
  zero bytes — the same rule `refuse_preamble/3` follows.
  """
  @spec relay_channel?(map()) :: boolean()
  def relay_channel?(%{alpn_protocol: "rpsr/1"}), do: true
  def relay_channel?(_accept), do: false

  defp channel_auth_rpsr(%{ssl_socket: ssl_socket} = accept, client_ip) do
    # Same deadline discipline as read_connect_head/2: one budget for the
    # whole preamble, not per recv — a byte-trickling client is bounded.
    :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])
    budget_ms = ProxyHelpers.get_inbound_timeout(:headers_timeout_ms, 30_000)
    deadline = System.monotonic_time(:millisecond) + budget_ms

    with {:ok, fields, rest} <- read_preamble(ssl_socket, <<>>, deadline),
         :ok <- gate_credential_evaluation(fields, client_ip),
         {:ok, identity} <- resolve_channel_state(accept.identity, fields, client_ip) do
      :telemetry.execute(
        [:alternera, :secure_ingress, :preamble],
        %{count: 1},
        %{result: :ok, channel: channel_kind(identity)}
      )

      {:ok, %{accept | identity: identity} |> Map.put(:buffered, rest)}
    else
      {:error, reason} ->
        refuse_preamble(ssl_socket, reason, client_ip)
    end
  end

  # The limiter guards CREDENTIAL EVALUATION only — a blocked peer must not
  # be able to buy another bcrypt round (`authorize_connect/5`'s 429 gate
  # exists for the same reason). A preamble carrying NO credential verifies
  # nothing, so refusing it would buy no protection and cost a great deal:
  # the peer is a relay whose address is shared by every client behind it,
  # so one client's failures elsewhere would blackhole them all — while the
  # identical client negotiating 029's `http/1.1` is admitted with no gate
  # at all.
  defp gate_credential_evaluation(%{auth: nil}, _client_ip), do: :ok

  defp gate_credential_evaluation(_fields, client_ip) do
    if AuthRateLimiter.blocked?(client_ip),
      do: {:error, :rate_limited},
      else: :ok
  end

  defp read_preamble(ssl_socket, buffer, deadline) do
    case Preamble.parse(buffer) do
      {:ok, _fields, _rest} = ok ->
        ok

      {:error, _reason} = error ->
        error

      :incomplete ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :preamble_timeout}
        else
          case :ssl.recv(ssl_socket, 0, remaining) do
            {:ok, more} -> read_preamble(ssl_socket, buffer <> more, deadline)
            {:error, reason} -> {:error, {:preamble_read, reason}}
          end
        end
    end
  end

  # D3's three channel states. A presented-but-unmatched certificate never
  # reaches here — refused at handshake by resolve_identity (029 FR-009).

  # Cert-matched: the credential is an additional factor. When present it
  # MUST be valid and resolve to the SAME client (D5 — a wrong
  # credential is misconfiguration evidence even when nothing is owed);
  # when the entry's :all policy owes :password, it is REQUIRED.
  defp resolve_channel_state(%{entry: entry} = identity, fields, client_ip) do
    case fields.auth do
      nil ->
        if :password in required_extras(entry) do
          {:error, :missing_channel_credential}
        else
          {:ok, put_preamble_attribution(identity, asserted_address(fields, entry))}
        end

      {scheme, credential} ->
        with :ok <- require_basic_scheme(scheme),
             {:ok, user_id} <- resolve_channel_credential(credential, client_ip),
             :ok <- require_same_user(user_id, entry.client_id) do
          {:ok,
           identity
           |> Map.put(:password_satisfied, true)
           |> put_preamble_attribution(asserted_address(fields, entry))}
        end
    end
  end

  # No certificate. With a credential: credential-FIRST evaluation (D13 —
  # deliberately NOT authenticate/2, whose ip-before-basic ordering would
  # let an ambient allowlist hit silently override the explicit
  # credential): the credential names the user, then THAT user's full
  # auth_match policy is enforced with the cert absent and the OBSERVED
  # peer address as the IP evidence. Without a credential: anonymous —
  # exactly the pre-030 no-cert TLS leg, asserted client-ip dropped (D7).
  defp resolve_channel_state(nil, fields, client_ip) do
    case fields.auth do
      nil ->
        if fields.client_ip do
          Logger.debug(
            "[SecureIngress] anonymous rpsr/1 channel from #{client_ip} asserted " <>
              "client-ip #{fields.client_ip} — ignored (attribution requires an " <>
              "authenticated channel)"
          )
        end

        {:ok, nil}

      {scheme, credential} ->
        with :ok <- require_basic_scheme(scheme),
             {:ok, auth_info} <- resolve_password_channel(credential, client_ip) do
          {asserted_ip, _port} = asserted = asserted_address(fields, auth_info)

          {:ok,
           put_preamble_attribution(
             %{
               channel_auth: override_attributed_ip(auth_info, asserted_ip),
               password_satisfied: true
             },
             asserted
           )}
        end
    end
  end

  # Phase 1 defines only `basic`; `bearer` is reserved for Phase 2. An
  # unresolvable scheme is a present-but-invalid credential: refuse (D5).
  defp require_basic_scheme("basic"), do: :ok
  defp require_basic_scheme(_scheme), do: {:error, :unsupported_auth_scheme}

  defp resolve_channel_credential(credential, client_ip) do
    headers = %{"proxy-authorization" => "Basic " <> credential}

    case Authenticator.resolve_password_credentials(headers, client_ip) do
      {:ok, user_id} -> {:ok, user_id}
      {:error, reason} -> {:error, channel_refusal(reason)}
    end
  end

  defp require_same_user(user_id, user_id), do: :ok
  defp require_same_user(_resolved, _entry), do: {:error, :channel_credential_user_mismatch}

  # A password that was not checked is not a wrong one: neither counts
  # against the relay's address (`preamble_auth_refusal?/1`).
  defp channel_refusal(reason) when reason in [:authentication_unavailable, :rate_limited],
    do: reason

  defp channel_refusal(_reason), do: :invalid_channel_credential

  defp resolve_password_channel(credential, client_ip) do
    headers = %{"proxy-authorization" => "Basic " <> credential}

    case Authenticator.resolve_credential_identity(headers, client_ip) do
      {:ok, resolved} ->
        with {:ok, _auth_info} = ok <- enforce_certless_policy(resolved, client_ip),
             :ok <- within_client_networks(resolved.client_id, client_ip) do
          ok
        end

      {:error, reason} ->
        # Never fall back to "the IP matched some other user" — that silent
        # identity switch is exactly the trap D13 closes.
        {:error, channel_refusal(reason)}
    end
  end

  # The named user's auth_match policy with the certificate absent: :any is
  # satisfied by the password alone; :all additionally requires every other
  # selected method — :client_cert can never pass (there is no cert), :ip is
  # checked against the OBSERVED peer address (never the asserted one, Q2).
  defp enforce_certless_policy(resolved, client_ip) do
    unevaluated = unevaluated_methods(resolved.auth_methods)

    cond do
      resolved.auth_match == :any ->
        {:ok, channel_auth_info(resolved, client_ip)}

      # FAIL CLOSED on anything this function does not know how to check.
      # `bearer` is already reserved for Phase 2 (see require_basic_scheme/1),
      # and a permissive fallthrough would admit an `:all` user on the
      # password alone the moment that atom becomes selectable — an auth
      # bypass introduced by widening an enum in another module.
      unevaluated != [] ->
        {:error, {:unsupported_auth_method, hd(unevaluated)}}

      :client_cert in resolved.auth_methods ->
        {:error, :client_cert_required_by_policy}

      :ip in resolved.auth_methods ->
        if Authenticator.ip_matches_user?(client_ip, resolved.client_id) do
          {:ok, channel_auth_info(resolved, client_ip)}
        else
          {:error, :ip_extra_not_satisfied}
        end

      true ->
        # :all over [:password] alone.
        {:ok, channel_auth_info(resolved, client_ip)}
    end
  end

  # The client's allowed networks (`Proxy.ClientNetworks`), the second layer
  # over every sign-in method, checked against the OBSERVED peer address as
  # `Authenticator.authenticate/2` checks a per-request password and
  # `resolve_identity/3` a certificate: a channel credential is a password,
  # and without this a password the admin confined to some networks would
  # open a channel from anywhere. An asserted client-ip never stands in for
  # the observed one (Q2). A list that could not be read refuses under its
  # own reason, not counted against the address.
  defp within_client_networks(client_id, client_ip) do
    case ClientNetworks.check(client_id, client_ip) do
      :ok ->
        :ok

      {:error, detail} ->
        Logger.warning(
          "[SecureIngress] rpsr/1 channel credential of client #{client_id} refused: #{detail}"
        )

        {:error, :source_not_allowed}

      {:unavailable, detail} ->
        Logger.error(
          "[SecureIngress] allowed networks of client #{client_id} could not be read: #{detail}"
        )

        {:error, :networks_unavailable}
    end
  end

  # The methods the `:all` branches above actually evaluate. :password is
  # evaluated by the credential resolution that precedes this function.
  @evaluated_auth_methods [:password, :client_cert, :ip]

  defp unevaluated_methods(methods), do: Enum.reject(methods, &(&1 in @evaluated_auth_methods))

  # The dispatch-shaped auth_info the streaming codecs expect — mirrors what
  # Authenticator.authenticate/2 produces for a basic-authenticated request,
  # made connection-scoped (D4).
  defp channel_auth_info(resolved, client_ip) do
    %{
      method: "basic",
      ip: client_ip,
      tenant_id: resolved.tenant_id,
      display_name: resolved.display_name,
      client_id: resolved.client_id,
      mock_version: resolved.mock_version,
      spy_version: resolved.spy_version
    }
  end

  # D7: the asserted client-ip feeds attribution (auth_info[:ip] and the
  # inbound row) on authenticated channels only, and only for a client
  # that may assert one (`asserted_address/2`).
  defp override_attributed_ip(auth_info, nil), do: auth_info
  defp override_attributed_ip(auth_info, client_ip), do: Map.put(auth_info, :ip, client_ip)

  # The asserted attribution pair rides the identity so the inbound row can
  # record the end client's real address. The port is carried only alongside
  # its ip (the parser already refuses port-without-ip) — recording the
  # asserted ip with the relay's observed ephemeral port would fabricate an
  # ip:port pair that existed on neither side.
  defp put_preamble_attribution(identity, {client_ip, client_port}) do
    identity
    |> Map.put(:preamble_client_ip, client_ip)
    |> Map.put(:preamble_client_port, client_port)
  end

  # The address pair the preamble asserts, when the channel's client may
  # assert one (`relay_client_address`, `RelayClientAddressAccess`), else
  # `{nil, nil}` and the observed address is recorded. Being authenticated is
  # not enough: any client can offer `rpsr/1` and write a preamble, and
  # the address would be whatever it liked, in the tenant's own records. The
  # permission is read once per channel, and only when an address is asserted.
  defp asserted_address(%{client_ip: nil}, _client), do: {nil, nil}

  defp asserted_address(fields, %{client_id: client_id, tenant_id: tenant_id}) do
    if RelayClientAddressAccess.allowed?(client_id, tenant_id) do
      {fields.client_ip, fields.client_port}
    else
      Logger.info(
        "[SecureIngress] rpsr/1 channel of client #{client_id} asserted " <>
          "client-ip #{fields.client_ip} — ignored: the client may not assert a " <>
          "client address (relay_client_address is off)"
      )

      {nil, nil}
    end
  end

  defp channel_kind(%{channel_auth: _}), do: :password
  defp channel_kind(%{entry: _}), do: :cert
  defp channel_kind(nil), do: :anonymous

  # D6: every preamble failure logs the failure class (never the credential
  # bytes), counts an auth failure against the OBSERVED peer IP — the same
  # key the cert-refusal path uses — and closes without writing any bytes
  # (the peer is a relay; anything written would be relayed onward as
  # garbage).
  defp refuse_preamble(ssl_socket, reason, client_ip) do
    # Only auth-shaped refusals feed the limiter. Transport failures (the
    # peer vanished before the preamble arrived) are network weather, not
    # credential evidence — counting them would let ordinary connection
    # resets accumulate into a 60s block of a healthy relay's source IP,
    # the same line the handshake-failure path draws. :rate_limited is the
    # limiter itself refusing; re-recording it would extend the block.
    if preamble_auth_refusal?(reason) do
      Logger.warning(
        "[SecureIngress] refusing rpsr/1 channel from #{client_ip}: #{inspect(reason)}"
      )

      AuthRateLimiter.record_failure(client_ip)
    else
      log_unlimited_refusal(reason, client_ip)
    end

    :telemetry.execute(
      [:alternera, :secure_ingress, :preamble],
      %{count: 1},
      %{result: :refused, reason: refusal_class(reason)}
    )

    :ssl.close(ssl_socket)
    {:error, {:preamble_refused, refusal_class(reason)}}
  end

  # Exempt from the limiter, but not equally interesting: a relay
  # misconfiguration needs an operator's attention, a vanished peer does
  # not.
  defp log_unlimited_refusal(:missing_channel_credential, client_ip) do
    Logger.warning(
      "[SecureIngress] refusing rpsr/1 channel from #{client_ip}: the preamble carried " <>
        "no credential but the certificate's client requires a password " <>
        "(auth_match: :all) — enable channel credentials on the relay"
    )
  end

  defp log_unlimited_refusal({:unsupported_auth_method, method}, client_ip) do
    Logger.error(
      "[SecureIngress] refusing rpsr/1 channel from #{client_ip}: the client's " <>
        "auth_match: :all policy selects #{inspect(method)}, which the channel-auth " <>
        "path cannot evaluate — refusing rather than admitting on the password alone"
    )
  end

  defp log_unlimited_refusal(reason, client_ip) do
    Logger.debug(
      "[SecureIngress] rpsr/1 channel from #{client_ip} refused before credential " <>
        "evaluation: #{inspect(reason)}"
    )
  end

  defp refusal_class({:preamble_read, _detail}), do: :preamble_read
  defp refusal_class({:unsupported_auth_method, _method}), do: :unsupported_auth_method
  defp refusal_class(reason) when is_atom(reason), do: reason
  defp refusal_class(_reason), do: :preamble_error

  defp preamble_auth_refusal?({:preamble_read, _detail}), do: false
  defp preamble_auth_refusal?(:preamble_timeout), do: false
  defp preamble_auth_refusal?(:rate_limited), do: false
  # A preamble that carried NO credential presented nothing to be wrong
  # about: it is a relay CONFIGURATION fault (channel credentials switched
  # off against a user whose policy owes a password), and it repeats on
  # every single connection. Counting it would drive the relay's shared
  # source IP into a block within seconds, and `gate_credential_evaluation/2`
  # would then refuse the credential-bearing channels of every OTHER user
  # behind that relay — the blackhole that gate exists to avoid, entered
  # through the back door. Loud warning, no limiter.
  defp preamble_auth_refusal?(:missing_channel_credential), do: false
  # Same shape of fault: the credential may be perfectly valid, but this
  # node cannot evaluate the user's policy. Refuse, shout, do not punish
  # the relay's address for it.
  defp preamble_auth_refusal?({:unsupported_auth_method, _method}), do: false
  # The database did not answer the password lookup (logged there).
  defp preamble_auth_refusal?(:authentication_unavailable), do: false
  # The client's allowed networks could not be read: nothing was found wrong
  # with the credential or the address (logged in `within_client_networks/2`).
  defp preamble_auth_refusal?(:networks_unavailable), do: false
  defp preamble_auth_refusal?(_reason), do: true

  @doc """
  The non-cert methods a cert-authenticated connection still owes under
  the entry's policy: `[]` for `auth_match: :any`, the selected non-cert
  methods for `:all`. `:ip` is enforced at handshake (`tls_accept/3`),
  `:password` on the head request (dispatcher / CONNECT authorize).
  """
  def required_extras(%{auth_match: :all, auth_methods: methods}),
    do: methods -- [:client_cert]

  def required_extras(_entry), do: []

  @doc """
  The recorded auth-method atom for a cert-authenticated connection:
  `:cert`, or the `:all` combinations `:"cert+basic"` / `:"cert+ip"` /
  `:"cert+basic+ip"` (contract §5).
  """
  def cert_method_atom(entry) do
    extras = required_extras(entry)

    case {:password in extras, :ip in extras} do
      {false, false} -> :cert
      {true, false} -> :"cert+basic"
      {false, true} -> :"cert+ip"
      {true, true} -> :"cert+basic+ip"
    end
  end

  # FR-009: presented-but-unmatched is refused, never anonymous. The
  # fingerprint (never the certificate body) is logged; when the store
  # knows which tenant the registration belongs to, the refusal is also
  # recorded to that tenant's certificate-error surface.
  defp refuse_unmatched_cert(ssl_socket, fingerprint, reason, client_ip) do
    Logger.warning(
      "[SecureIngress] refusing client certificate #{fingerprint} from " <>
        "#{client_ip}: #{reason}"
    )

    :telemetry.execute(
      [:alternera, :secure_ingress, :client_cert_refused],
      %{count: 1},
      %{reason: reason}
    )

    record_cert_refusal(fingerprint, reason, client_ip, ssl_socket)
    :ssl.close(ssl_socket)
    {:error, {:client_cert_refused, reason}}
  end

  # A refused certificate IS an authentication failure, so it feeds the same
  # limiter the credential paths use. That does two things: a client replaying
  # a revoked registration gets throttled at the CONNECT/dispatch layer like
  # any other guesser, and — once blocked — it stops buying a spawned,
  # retrying database write per handshake. Without the second half, a replay
  # loop turns into unbounded unsupervised processes (each holding a DB
  # checkout through ~1.6s of retries) plus a row storm on the victim tenant's
  # certificate-error surface.
  defp record_cert_refusal(fingerprint, reason, client_ip, ssl_socket) do
    # Read the verdict BEFORE recording this attempt, so the handshake that
    # crosses the threshold is still written; only the ones after it are shed.
    already_blocked? = AuthRateLimiter.blocked?(client_ip)
    AuthRateLimiter.record_failure(client_ip)

    if already_blocked? do
      # The throttled warning in refuse_unmatched_cert/4 remains the trail.
      # Nothing is read off the socket here either: a replay flood should buy
      # an attacker as little work as possible, port lookup included.
      :ok
    else
      do_record_cert_refusal(fingerprint, reason, client_ip, peer_port(ssl_socket))
    end
  end

  # The recorded row pairs `host` (the client's IP) with the client's own
  # source port, so both halves come from the same end of the connection —
  # the pairing `record_tls_leg_inbound/3` uses for the accepted leg.
  #
  # Every caller must stay on the synchronous path that runs before
  # `refuse_unmatched_cert/4` closes the socket: the database write is handed
  # to a spawned task that outlives it and could not read the port for itself.
  defp peer_port(ssl_socket) do
    case ProxyHelpers.get_socket_peername_port(ssl_socket) do
      {port, :ok} -> port
      {_, :error} -> nil
    end
  end

  # No peer port means the client is already gone, and `certificate_errors`
  # has no legal value for "no port" (NOT NULL, constrained to 1..65535).
  # Rather than write a row the resource does not permit, fall back to the
  # same trail the unknown-fingerprint branch relies on: the warning logged
  # by refuse_unmatched_cert/4.
  defp do_record_cert_refusal(fingerprint, reason, client_ip, nil) do
    Logger.warning(
      "[SecureIngress] peer port unavailable while recording a refusal for " <>
        "#{inspect(fingerprint)} from #{client_ip} (#{reason}); the refusal is logged but not recorded"
    )

    :ok
  end

  defp do_record_cert_refusal(fingerprint, reason, client_ip, client_port) do
    tenant_id = tenant_for_refusal(fingerprint)

    if tenant_id do
      attrs = %{
        tenant_id: tenant_id,
        host: client_ip,
        port: client_port,
        error_direction: :client_handshake,
        error_type: :proxy_client_cert_rejected,
        error_message:
          "client certificate #{fingerprint} refused at the proxy TLS endpoint: #{reason}",
        occurred_at: DateTime.utc_now()
      }

      # Fire-and-forget: the recorder retries with sleeps totalling ~1.6s
      # worst case, and this runs on the connection process right before the
      # socket closes. Replaying an inactive registration must not buy an
      # attacker a blocking write per refusal (ConnectionRecorder spawns its
      # writers for the same reason). A row that is lost anyway is logged by
      # the recorder itself.
      _ = CertificateErrorRecorder.create_async(attrs)

      :ok
    else
      # Unknown fingerprint: no tenant to attribute the refusal to — the
      # warning log above is the trail.
      :ok
    end
  end

  # For an inactive/expired/user-inactive refusal the registration still
  # exists — a raw ETS read (bypassing evaluate/1) recovers its tenant.
  defp tenant_for_refusal(fingerprint) do
    case :ets.lookup(:proxy_client_cert_store, fingerprint) do
      [{^fingerprint, %{tenant_id: tenant_id}}] -> tenant_id
      _ -> nil
    end
  rescue
    # The table is missing — the store is not up yet or has been restarted.
    ArgumentError ->
      Logger.warning(
        "[SecureIngress] cert store table unavailable while attributing a refusal " <>
          "for #{inspect(fingerprint)}; the refusal is logged but not recorded"
      )

      nil
  end

  ## ── CONNECT over the TLS leg (intercept or passthrough) ────────────

  @doc """
  Serve a CONNECT request that arrived INSIDE the TLS leg: intercepted where
  the tenant is configured for it, blind passthrough otherwise.

  `head_data` is what has been read so far (starts with `"CONNECT "`);
  the rest of the head is read from the TLS socket (bounded). `pre_auth`
  is the connection-scoped identity from `tls_accept/3` — a cert identity
  (`%{entry:, fingerprint:, ...}`), a password-authenticated `rpsr/1`
  channel (`%{channel_auth: auth_info, ...}`, feature 030), or `nil` —
  without one, `Proxy-Authorization` on the CONNECT itself is required,
  exactly like the plain front door.

  `inbound` is the TLS accept path's inbound-record handle: a recorded row
  id (cert matched at handshake), `{:pending, attrs}` (no cert — the insert
  was deferred because no tenant was known), or nil. A pending row is
  inserted here once auth names the tenant; a recorded-but-unattributed row
  (auth_match :all with :password) is stamped once the credentials pass.

  `plain_dispatch` is the front door's H1 entry point, passed in as a
  closure for the same reason `Connect` gets `h1_dispatch` — it keeps this
  module out of a cycle with `HttpProxyServer`. It is called with
  `(ssl_socket, initial_data, dispatch_ctx)` when the intercepted tunnel
  turns out to carry PLAIN HTTP rather than TLS (see
  `detect_tunnel_protocol/2`).

  Owns the socket: always closes (or hands it to the relay which closes).
  Returns `:handled`.
  """
  def handle_connect_over_tls(ssl_socket, head_data, client_ip, pre_auth, inbound, plain_dispatch)
      when is_function(plain_dispatch, 3) do
    # The inbound row that ALREADY exists for this connection — a cert
    # matched at handshake, so `HttpProxyServer.record_tls_leg_inbound/3`
    # inserted it there and then. Every refusal below has to close it: a bare
    # `:ssl.close/1` leaves `disconnected_at` NULL, and the client can repeat
    # the refusal indefinitely, accruing one permanently-"open" row per
    # attempt. nil for a `{:pending, _}`
    # handle: no row exists yet, so there is nothing to close — refusals
    # past `record_or_stamp_inbound/3` (inside dial_and_relay) close the row
    # it materialised instead, via `ctx.inbound_id`.
    recorded_id = settled_inbound_id(inbound)

    with {:ok, head, leftover} <- read_connect_head(ssl_socket, head_data),
         # Stamped AFTER the head read so a recorded failure measures the
         # proxy's own dial, not how long the client took to finish sending
         # its CONNECT — the plain leg's stamp has the same meaning.
         connect_start = System.monotonic_time(:microsecond),
         {:ok, host, port, headers} <- parse_connect_head(head),
         {presented_draft, headers} = DraftCall.take_map(headers),
         {:ok, tenant_id, auth_stamp} <-
           authorize_connect(headers, client_ip, pre_auth, ssl_socket, recorded_id),
         :ok <- claim_tunnel_slot(tenant_id, ssl_socket, client_ip, recorded_id) do
      inbound_id = record_or_stamp_inbound(inbound, tenant_id, auth_stamp)

      dial_and_relay(ssl_socket, host, port, leftover, %{
        tenant_id: tenant_id,
        inbound_id: inbound_id,
        client_ip: client_ip,
        auth_info: connect_auth_info(pre_auth, auth_stamp, client_ip, tenant_id, inbound_id),
        plain_dispatch: plain_dispatch,
        # Carried for failure recording: the plain leg records the CONNECT's
        # own headers (the suite correlates rows by `x-test-id`) and the dial
        # duration, so this leg has to keep both rather than drop the parsed
        # head after authorize_connect.
        headers: headers,
        presented_draft: presented_draft,
        connect_start: connect_start
      })
    else
      # authorize_connect and the error paths below have already answered
      # and closed where appropriate.
      {:error, reason} when reason in [:unauthenticated, :tenant_quota_exceeded] ->
        :handled

      {:error, reason} ->
        Logger.warning("[SecureIngress] CONNECT over TLS refused: #{inspect(reason)}")
        _ = :ssl.send(ssl_socket, "HTTP/1.1 400 Bad Request\r\n\r\n")
        ProxyHelpers.close_connection(ssl_socket, recorded_id, :error)
        :handled
    end
  end

  # A `{:pending, attrs}` handle is transport facts waiting for a tenant —
  # nothing is in the database yet, so there is no close to record.
  defp settled_inbound_id({:pending, _attrs}), do: nil
  defp settled_inbound_id(inbound_id), do: inbound_id

  # Tenant connection quota — the plain leg refuses over-quota CONNECTs with
  # 503 (HttpProxyServer.handle_connect_request), and so must this one: an
  # exceeded claim is rolled back by ConnectionAdmission, so proceeding would
  # both bypass the quota and leave the tunnel uncounted. Cert-authenticated
  # connections already claimed at connection open; that claim is idempotent.
  defp claim_tunnel_slot(tenant_id, ssl_socket, client_ip, recorded_id) do
    case ConnectionAdmission.claim_tenant_slot(tenant_id) do
      :ok ->
        ConnectionTracker.tag_current_tenant(tenant_id)
        :ok

      {:error, reason} ->
        Logger.warning(
          "[SecureIngress] tenant #{tenant_id} connection quota refused CONNECT over TLS " <>
            "from #{client_ip}: #{inspect(reason)}"
        )

        _ = :ssl.send(ssl_socket, "HTTP/1.1 503 Service Unavailable\r\n\r\n")
        ProxyHelpers.close_connection(ssl_socket, recorded_id, :tenant_quota_exceeded)
        {:error, :tenant_quota_exceeded}
    end
  end

  defp read_connect_head(ssl_socket, buffer) do
    # Deadline, not a per-recv budget: a client trickling one byte just under
    # the timeout keeps every individual recv inside its window and holds the
    # connection open indefinitely, bounded only by the byte cap.
    budget_ms = ProxyHelpers.get_inbound_timeout(:headers_timeout_ms, 30_000)
    read_connect_head(ssl_socket, buffer, System.monotonic_time(:millisecond) + budget_ms)
  end

  defp read_connect_head(ssl_socket, buffer, deadline) do
    case :binary.match(buffer, "\r\n\r\n") do
      {pos, 4} ->
        head_end = pos + 4
        <<head::binary-size(^head_end), leftover::binary>> = buffer
        {:ok, head, leftover}

      :nomatch when byte_size(buffer) > @connect_head_cap_bytes ->
        {:error, :head_too_large}

      :nomatch ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :head_timeout}
        else
          case :ssl.recv(ssl_socket, 0, remaining) do
            {:ok, more} -> read_connect_head(ssl_socket, buffer <> more, deadline)
            {:error, reason} -> {:error, {:head_read, reason}}
          end
        end
    end
  end

  defp parse_connect_head(head) do
    [request_line | header_lines] = String.split(head, "\r\n", trim: true)

    with ["CONNECT", authority, _version] <- String.split(request_line, " ", parts: 3),
         {:ok, host, port} <- split_authority(authority),
         # Same refusal as the plain leg's `Connect.handle_connect_request/3`:
         # the host is dialed, resolved and minted a certificate for, and a
         # host that is not valid UTF-8 raises in each of those.
         true <- H1Grammar.connect_host?(host) || {:error, :bad_connect_host} do
      headers =
        Map.new(header_lines, fn line ->
          case String.split(line, ":", parts: 2) do
            [k, v] -> {Alternera.HeaderUtils.entering_name(String.trim(k)), String.trim(v)}
            [k] -> {Alternera.HeaderUtils.entering_name(String.trim(k)), ""}
          end
        end)

      {:ok, host, port, headers}
    else
      {:error, :bad_connect_host} = error -> error
      _ -> {:error, :bad_connect_line}
    end
  end

  # Bracketed IPv6 literal authority, e.g. "[::1]:8443" — splitting on every
  # ":" would shatter the address, so peel the bracketed host first (the
  # plain leg's Connect.parse_host_port_string/1 does the same). A missing
  # port defaults to 443 there too; rejecting it here would refuse a
  # portless CONNECT that the plain leg tunnels.
  defp split_authority("[" <> rest) do
    case String.split(rest, "]", parts: 2) do
      [ipv6, ":" <> port_str] -> with {:ok, port} <- parse_port(port_str), do: {:ok, ipv6, port}
      [ipv6, ""] -> {:ok, ipv6, @default_connect_port}
      _ -> {:error, :bad_authority}
    end
  end

  defp split_authority(authority) do
    case String.split(authority, ":", parts: 2) do
      [host, port_str] ->
        with {:ok, port} <- parse_port(port_str), do: {:ok, host, port}

      [host] when host != "" ->
        {:ok, host, @default_connect_port}

      _ ->
        {:error, :bad_authority}
    end
  end

  defp parse_port(port_str) do
    case Integer.parse(port_str) do
      {port, ""} when port in 1..65_535 -> {:ok, port}
      _ -> {:error, :bad_port}
    end
  end

  defp authorize_connect(headers, client_ip, pre_auth, ssl_socket, recorded_id) do
    # Brute-force ceiling, exactly like the plain front door: a blocked IP
    # gets 429 without a credential check, and every 407 below feeds the
    # limiter. Without this the TLS leg is an unmetered guessing oracle.
    if AuthRateLimiter.blocked?(client_ip) do
      Logger.warning(
        "[SecureIngress] CONNECT over TLS from blocked IP #{client_ip} (rate limited)"
      )

      _ = :ssl.send(ssl_socket, "HTTP/1.1 429 Too Many Requests\r\n\r\n")
      ProxyHelpers.close_connection(ssl_socket, recorded_id, :rate_limited)
      {:error, :unauthenticated}
    else
      do_authorize_connect(headers, client_ip, pre_auth, ssl_socket, recorded_id)
    end
  end

  # Feature 030 (D4): a password-authenticated rpsr/1 channel arrives fully
  # authenticated — the CONNECT needs no credentials of its own, and a
  # `Proxy-Authorization` on the CONNECT line is IGNORED for the same reason
  # the streaming path ignores it (see `dispatch_tls_leg_streaming/5`): the
  # relay authenticates the channel and is the identity for everything it
  # carries. The row was recorded attributed at handshake, so no stamp is
  # owed.
  defp do_authorize_connect(_headers, _client_ip, %{channel_auth: auth_info}, _ssl, _recorded) do
    {:ok, auth_info.tenant_id, nil}
  end

  defp do_authorize_connect(
         headers,
         client_ip,
         %{entry: entry} = pre_auth,
         ssl_socket,
         recorded_id
       ) do
    # Unified auth model: the cert established the connection identity; an
    # auth_match :all policy additionally owes its non-cert methods. The
    # :ip member was already enforced at handshake (tls_accept/3), so only
    # the request-scoped :password member is checked here — the CONNECT's
    # own headers must carry credentials resolving to the SAME user, UNLESS
    # the rpsr/1 channel preamble already satisfied it (feature 030, D4.2).
    # `resolve_password_credentials/2` deliberately skips the full
    # authenticate/2 policy: authenticate/2 cannot see certs, so it would
    # wrongly re-fail the already-satisfied :client_cert method.
    if :password in required_extras(entry) and not Map.get(pre_auth, :password_satisfied, false) do
      case Authenticator.resolve_password_credentials(headers, client_ip) do
        {:ok, user_id} when user_id == entry.client_id ->
          # The row was recorded unattributed at handshake (credentials
          # still owed) — the stamp below completes it, mirroring
          # dispatch_cert_authenticated on the streaming path.
          {:ok, entry.tenant_id, entry_auth_stamp(entry)}

        other ->
          Logger.warning(
            "[SecureIngress] auth_match :all client #{entry.client_id}: CONNECT " <>
              "credentials missing or resolving to a different user — 407 " <>
              "(#{inspect(other)})"
          )

          refuse_unauthenticated_connect(ssl_socket, client_ip, recorded_id, other)
      end
    else
      # Row already recorded fully attributed at handshake — nothing owed.
      {:ok, entry.tenant_id, nil}
    end
  end

  defp do_authorize_connect(headers, client_ip, nil, ssl_socket, recorded_id) do
    case Authenticator.authenticate(headers, client_ip) do
      {:ok, _user_id, %{tenant_id: tenant_id} = auth_info} ->
        {:ok, tenant_id,
         %{
           auth_method: ProxyHelpers.auth_method_to_string(Map.get(auth_info, :method)),
           auth_info: auth_info
         }}

      other ->
        Logger.debug("[SecureIngress] unauthenticated CONNECT over TLS from #{client_ip}")

        refuse_unauthenticated_connect(ssl_socket, client_ip, recorded_id, other)
    end
  end

  defp entry_auth_stamp(entry) do
    %{
      auth_method: ProxyHelpers.auth_method_to_string(cert_method_atom(entry)),
      auth_info: %{
        client_id: entry.client_id,
        display_name: entry.display_name
      }
    }
  end

  # Resolve the inbound handle now that auth has completed (see
  # `handle_connect_over_tls/5` doc): insert a deferred no-cert row,
  # stamp a recorded-but-unattributed one, pass a settled id through.
  defp record_or_stamp_inbound({:pending, _} = pending, tenant_id, %{} = stamp) do
    ConnectionRecorder.materialize_pending_inbound(
      pending,
      tenant_id,
      stamp.auth_method,
      stamp.auth_info
    )
  end

  # Defensive: a pending row with no stamp cannot be inserted (no auth
  # facts) — treat as unrecorded rather than leak the tuple downstream.
  defp record_or_stamp_inbound({:pending, _attrs}, _tenant_id, nil), do: nil

  defp record_or_stamp_inbound(inbound_id, _tenant_id, %{} = stamp)
       when is_binary(inbound_id) do
    ConnectionRecorder.update_inbound_auth(inbound_id, stamp.auth_method, stamp.auth_info)
    inbound_id
  end

  defp record_or_stamp_inbound(inbound_id, _tenant_id, _stamp), do: inbound_id

  # A credential the proxy could not check is not counted against the
  # address (`AuthRateLimiter.record_failure/2`).
  defp refuse_unauthenticated_connect(ssl_socket, client_ip, recorded_id, result) do
    reason = with {:error, reason} <- result, do: reason
    AuthRateLimiter.record_failure(client_ip, reason)

    # `:rate_limited`: the address was blocked while this password waited to
    # be checked (`AuthRateLimiter.check_password/2`).
    {answer, close_reason} =
      if reason == :rate_limited,
        do: {"HTTP/1.1 429 Too Many Requests\r\n\r\n", :rate_limited},
        else: {Authenticator.build_auth_required_response(), :unauthenticated}

    _ = :ssl.send(ssl_socket, answer)
    ProxyHelpers.close_connection(ssl_socket, recorded_id, close_reason)
    {:error, :unauthenticated}
  end

  # The dispatch-shaped auth_info the streaming codecs expect, built from
  # whichever identity established this tunnel. Mirrors
  # `HttpProxyServer.dispatch_cert_authenticated/6` for the cert case so an
  # intercepted request on the TLS leg carries the same pipeline/mock/spy versions
  # as one on the streaming path.
  # Password-authenticated rpsr/1 channel (feature 030): a stamp means the
  # CONNECT carried its own credential, which won over the channel identity
  # (FR-015 parity) — the tunnel runs as the request-authenticated user,
  # attributed to the asserted client-ip (the channel itself is still
  # credential-authenticated, so its attribution stays trustworthy).
  # The channel evaluation already produced the dispatch-shaped auth_info
  # (asserted client-ip included, D7) — just attach the inbound row. A
  # channel-authenticated CONNECT never carries a stamp: its credentials are
  # the relay's, settled at handshake.
  defp connect_auth_info(%{channel_auth: auth_info}, _auth_stamp, _client_ip, _tenant, inbound_id) do
    Map.put(auth_info, :inbound_connection_id, inbound_id)
  end

  defp connect_auth_info(
         %{entry: entry} = pre_auth,
         _auth_stamp,
         client_ip,
         _tenant_id,
         inbound_id
       ) do
    %{
      method: cert_method_atom(entry),
      ip: Map.get(pre_auth, :preamble_client_ip) || client_ip,
      tenant_id: entry.tenant_id,
      display_name: entry.display_name,
      client_id: entry.client_id,
      mock_version: entry.mock_version,
      spy_version: entry.spy_version,
      inbound_connection_id: inbound_id
    }
  end

  # Credential-authenticated (no client cert): reuse the Authenticator's own
  # auth_info, which already carries the versions and tenant.
  defp connect_auth_info(nil, %{auth_info: auth_info}, client_ip, _tenant_id, inbound_id)
       when is_map(auth_info) do
    auth_info
    |> Map.put(:ip, client_ip)
    |> Map.put(:inbound_connection_id, inbound_id)
  end

  defp connect_auth_info(_pre_auth, _auth_stamp, client_ip, tenant_id, inbound_id) do
    %{ip: client_ip, tenant_id: tenant_id, inbound_connection_id: inbound_id}
  end

  # AMENDMENT 5 (FR-019, LB §7): a CONNECT inside the TLS leg is intercepted
  # under exactly the plain leg's conditions, so https:// traffic here is
  # recorded per-request rather than only at connection level. Where the
  # tenant is not configured for interception, or no CA is available to forge
  # with, the tunnel stays blind passthrough — never a silent TLS strip.
  #
  # The tenant connection quota has already run in `handle_connect_over_tls/6`;
  # nothing below may precede it. The SSRF allowlist is NOT checked here: it
  # belongs to the one branch that dials the CONNECT authority blind, and
  # lives inside that dial (`Connect.dial_passthrough/3`, called from
  # `passthrough_relay/5`). The mocked island dials nothing; an intercepted
  # tunnel's real dial is validated against the post-rewrite target by the
  # codecs. Same branch order as the plain leg's
  # `Connect.route_connect_request/7` → `handle_non_test_connect/8`.
  #
  # A CONNECT that names a draft is refused as on the plain leg, before both.
  defp dial_and_relay(ssl_socket, host, port, _leftover, %{presented_draft: presented} = ctx)
       when presented != nil do
    _ = :ssl.send(ssl_socket, Connect.draft_refusal_response())

    Connect.record_refused_connect_exchange(
      connect_request_data(ctx),
      host,
      port,
      {:draft_header, :connect},
      connect_record_ctx(ctx)
    )

    ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :error)
    :handled
  end

  defp dial_and_relay(ssl_socket, host, port, leftover, ctx) do
    # A test-id on the CONNECT line means "serve this test's mock and never
    # dial anything" — the plain leg branches on it in route_connect_request/7
    # before any upstream work, and so must this one. Without the branch the
    # tunnel was established to the REAL host and no mock was ever served.
    case TestHook.check_test_header(Map.get(ctx, :headers, %{})) do
      {:test_id, test_id} ->
        mocked_island(ssl_socket, host, port, leftover, ctx, test_id)

      _other ->
        case interception_certificate(ctx, host, port) do
          {:ok, cert_file, key_file} ->
            intercept_and_dispatch(ssl_socket, host, port, leftover, ctx, cert_file, key_file)

          :passthrough ->
            passthrough_relay(ssl_socket, host, port, leftover, ctx)
        end
    end
  end

  # The mocked SSL island: forge a leaf for the requested host, complete the
  # inner handshake through TlsInTls, then answer every request from the
  # test's stored mock. `mitm_certificate_for/2` is the same minting the
  # intercept path uses, but the tenant's interception SETTINGS are
  # deliberately not consulted — an explicit test-id is the instruction.
  defp mocked_island(ssl_socket, host, port, leftover, ctx, test_id) do
    case Connect.mitm_certificate_for(host, ctx.tenant_id) do
      {:ok, cert_file, key_file} ->
        _ = :ssl.send(ssl_socket, "HTTP/1.1 200 Connection Established\r\n\r\n")

        case TlsInTls.handshake(
               ssl_socket,
               mocked_island_tls_options(cert_file, key_file),
               leftover,
               @inner_handshake_timeout_ms
             ) do
          {:ok, inner, _proxy} ->
            Connect.dispatch_mocked_stream(
              inner,
              host,
              port,
              test_id,
              ctx.client_ip,
              ctx.auth_info
            )

            :handled

          {:error, reason} ->
            Logger.warning(
              "[SecureIngress] inner handshake for the mocked island #{host}:#{port} " <>
                "failed: #{inspect(reason)} — closing"
            )

            ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :handshake_error)
            :handled
        end

      {:error, reason} ->
        # No CA means nothing to forge with, and a mocked island cannot fall
        # back to passthrough: the host may not exist at all. Refuse loudly
        # rather than dial it.
        Logger.warning(
          "[SecureIngress] cannot serve the mocked island for #{host}:#{port} — no MITM " <>
            "certificate (#{inspect(reason)})"
        )

        _ = :ssl.send(ssl_socket, "HTTP/1.1 502 Bad Gateway\r\n\r\n")
        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :error)
        :handled
    end
  end

  # Mocks are answered over HTTP/1.1 only, so the island offers just that
  # rather than the tenant's ALPN list, as the plain leg's does
  # (`Connect`): negotiating `h2` and then serving an HTTP/1.1 response
  # is a protocol violation.
  defp mocked_island_tls_options(cert_file, key_file) do
    [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.3", :"tlsv1.2"],
      reuse_sessions: true,
      session_tickets: :disabled,
      alpn_preferred_protocols: ["http/1.1"]
    ]
  end

  defp interception_certificate(ctx, host, port) do
    if Connect.should_intercept_connect?(ctx.tenant_id, host, ctx.auth_info) do
      case Connect.mitm_certificate_for(host, ctx.tenant_id) do
        {:ok, cert_file, key_file} ->
          {:ok, cert_file, key_file}

        {:error, :no_active_ca} ->
          # Configured behavior, not a fault: the tenant has installed no CA,
          # so there is nothing to forge with.
          Logger.info(
            "[SecureIngress] tenant has no active CA for #{host} — CONNECT over TLS " <>
              "passes through unintercepted"
          )

          :passthrough

        {:error, reason} ->
          Logger.error(
            "[SecureIngress] could not mint a MITM certificate for #{host}: " <>
              "#{inspect(reason)} — falling back to passthrough"
          )

          Connect.count_uninspected(reason, ctx.tenant_id, host, port)
          :passthrough
      end
    else
      :passthrough
    end
  end

  # An intercepted tunnel does NOT have to carry TLS. `ws://` (and plain
  # `http://` through a CONNECT) puts an HTTP request head on the wire, and
  # driving the inner TLS handshake at it answers the client's `GET` with a
  # fatal `unexpected_message` alert ({unsupported_record_type, 71} — the "G")
  # relayed back as tunnel payload, which is not a diagnosable error for
  # anyone. The plain leg has always sniffed the first byte before choosing
  # (`Connect.detect_and_handle_protocol/10`); this is the same branch, with
  # the same fallback — an unrecognised opening is still treated as TLS.
  defp intercept_and_dispatch(ssl_socket, host, port, leftover, ctx, cert_file, key_file) do
    _ = :ssl.send(ssl_socket, "HTTP/1.1 200 Connection Established\r\n\r\n")

    case detect_tunnel_protocol(ssl_socket, leftover) do
      {:ok, :tls, buffered} ->
        mitm_inner_tls(ssl_socket, host, port, buffered, ctx, cert_file, key_file)

      {:ok, :plain_http, buffered} ->
        dispatch_tunnel_plaintext(ssl_socket, host, port, buffered, ctx)

      {:error, reason} ->
        Logger.warning(
          "[SecureIngress] no data on the intercepted tunnel to #{host}:#{port}: " <>
            "#{inspect(reason)} — closing"
        )

        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, tunnel_silence_reason(reason))
        :handled
    end
  end

  # The client was told the tunnel was established and then said nothing.
  # `:closed` is the peer hanging up, anything else is our own first-byte
  # budget expiring — the plain leg draws the same distinction.
  defp tunnel_silence_reason(:closed), do: :client_closed
  defp tunnel_silence_reason(_reason), do: :idle_timeout

  # The tunnel's opening bytes decide. `leftover` is whatever the CONNECT
  # head read consumed past the head — non-empty when the client pipelined,
  # in which case the classification costs no round trip. Everything read
  # here is handed on intact: `:ssl` has no `unrecv/2`, so the bytes travel
  # as the buffer both branches already accept.
  defp detect_tunnel_protocol(ssl_socket, leftover) do
    case tunnel_opening_bytes(ssl_socket, leftover) do
      {:ok, <<0x16, _::binary>> = buffered} ->
        {:ok, :tls, buffered}

      {:ok, <<first, _::binary>> = buffered} when first in @http_method_first_bytes ->
        {:ok, :plain_http, buffered}

      {:ok, <<first, _::binary>> = buffered} ->
        # Same "default to SSL" fallback as the plain leg: an unknown opening
        # is far more likely a TLS record we failed to recognise than a new
        # cleartext protocol, and guessing plaintext would strip nothing but
        # would misparse the ClientHello as a request line.
        Logger.warning(
          "[SecureIngress] unknown tunnel protocol (0x#{Integer.to_string(first, 16)}) — trying TLS"
        )

        {:ok, :tls, buffered}

      {:error, _reason} = error ->
        error
    end
  end

  defp tunnel_opening_bytes(_ssl_socket, leftover) when leftover != "", do: {:ok, leftover}

  defp tunnel_opening_bytes(ssl_socket, _leftover) do
    :ssl.setopts(ssl_socket, [{:packet, :raw}, {:active, false}])
    :ssl.recv(ssl_socket, 0, @tunnel_first_byte_timeout_ms)
  end

  # Plain HTTP (or a WebSocket upgrade) inside the tunnel. The stream is
  # already decrypted — the OUTER `:sslsocket` carries it verbatim — so the
  # front door's H1 entry point takes it as-is, with the tunnel's
  # already-resolved auth, and no inner TLS anywhere.
  #
  # Like the plain leg, the request's own target (origin-form + `Host`)
  # decides the upstream, not the CONNECT authority: the forwarder resolves
  # it exactly as it would for a request sent without a tunnel at all.
  defp dispatch_tunnel_plaintext(ssl_socket, host, port, buffered, ctx) do
    Logger.debug(
      "[SecureIngress] plain HTTP inside the tunnel to #{host}:#{port} — dispatching " <>
        "to the H1 front door (no inner TLS)"
    )

    auth_info = ctx.auth_info || %{}

    ctx.plain_dispatch.(ssl_socket, buffered, %{
      tenant_id: ctx.tenant_id,
      user_id: Map.get(auth_info, :client_id),
      auth_info: auth_info,
      client_ip: ctx.client_ip
    })

    :handled
  end

  # Terminate the inner TLS over the outer `:sslsocket` (no loopback socket —
  # see `SecureIngress.TlsInTls`) and hand the decrypted stream to the shared
  # intercepted-CONNECT path.
  defp mitm_inner_tls(ssl_socket, host, port, leftover, ctx, cert_file, key_file) do
    case TlsInTls.handshake(
           ssl_socket,
           inner_tls_options(ctx.tenant_id, host, cert_file, key_file),
           leftover,
           @inner_handshake_timeout_ms
         ) do
      {:ok, inner, _proxy} ->
        Connect.dispatch_intercepted_stream(
          inner,
          host,
          port,
          ctx.client_ip,
          Map.get(ctx.auth_info || %{}, :client_id),
          ctx.auth_info
        )

        :handled

      {:error, reason} ->
        # Deliberately NOT a passthrough fallback: the client has already been
        # told the tunnel is established and has begun a TLS handshake with
        # us. Relaying its bytes onward now would hand an unverified origin a
        # connection the tenant asked us to inspect.
        Logger.warning(
          "[SecureIngress] inner MITM handshake with the client failed for " <>
            "#{host}:#{port}: #{inspect(reason)} — closing the tunnel"
        )

        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :handshake_error)
        :handled
    end
  end

  # The tenant's key exchange policy for the CONNECT host applies to the
  # inner TLS as to the plain leg's (`Connect.perform_ssl_handshake`).
  defp inner_tls_options(tenant_id, host, cert_file, key_file) do
    base = [
      certfile: cert_file,
      keyfile: key_file,
      verify: :verify_none,
      fail_if_no_peer_cert: false,
      mode: :binary,
      active: false,
      packet: :raw,
      versions: [:"tlsv1.3", :"tlsv1.2"],
      reuse_sessions: true,
      # TLS 1.3 session tickets need a listen socket; there is none here.
      session_tickets: :disabled
    ]

    base =
      KeyExchangePolicy.over_base(
        base,
        KeyExchangePolicy.server_ssl_options(
          KeyExchangePolicy.mode(tenant_id, :client, host),
          KeyExchangePolicy.minimum_tls(tenant_id)
        )
      )

    case Connect.mitm_alpn_protocols(tenant_id) do
      nil -> base
      protocols -> [{:alpn_preferred_protocols, protocols} | base]
    end
  end

  # Blind relay. The SSRF allowlist is enforced inside the dial — the plain
  # leg's `handle_passthrough_connect/6` goes through the same function, so
  # the two legs refuse the same targets with the same 403. Both count the
  # tunnel once (`Connect.count_passthrough_connection/4`) and its bytes
  # when it closes (`Connect.tunnel_data/5`). The TLS leg's passthrough is
  # still thinner than the plain leg's: no ClientHello/ServerHello capture.
  defp passthrough_relay(ssl_socket, host, port, leftover, ctx) do
    case Connect.refuse_in_outage(ctx.tenant_id) do
      {:refuse, response} ->
        _ = :ssl.send(ssl_socket, response)

        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :recording_outage, %{
          target_host: host,
          target_port: port
        })

        :handled

      :ok ->
        dial_passthrough_relay(ssl_socket, host, port, leftover, ctx)
    end
  end

  defp dial_passthrough_relay(ssl_socket, host, port, leftover, ctx) do
    Connect.count_passthrough_connection(ctx.tenant_id, host, port, ctx.client_ip)

    case Connect.dial_passthrough(host, port,
           label: "[SecureIngress]",
           client_ip: ctx.client_ip,
           timeout: @dial_timeout_ms
         ) do
      {:ok, upstream} ->
        if leftover != "", do: :gen_tcp.send(upstream, leftover)
        _ = :ssl.send(ssl_socket, "HTTP/1.1 200 Connection Established\r\n\r\n")

        # The plain leg's single-process tunnel, shared rather than
        # reimplemented: it is transport-generic, honours the operator's
        # tunnel_idle_timeout_ms, records passthrough byte stats, and
        # distinguishes an idle timeout from a clean close.
        _ = Connect.tunnel_data(ssl_socket, upstream, ctx.tenant_id, host, ctx.inbound_id)
        :handled

      {:error, {:ssrf_blocked, _} = reason} ->
        # Refusal already logged by the dialer. Record the same row the plain
        # leg records, then close the inbound row with the plain leg's reason
        # so the monitor shows WHY (a bare :ssl.close would leave
        # disconnected_at NULL — see handle_connect_over_tls/6).
        _ = :ssl.send(ssl_socket, Connect.ssrf_refusal_response())

        Connect.record_refused_connect_exchange(
          connect_request_data(ctx),
          host,
          port,
          reason,
          connect_record_ctx(ctx)
        )

        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :ssrf_blocked, %{
          target_host: host,
          target_port: port
        })

        :handled

      {:error, {:connect_failed, reason}} ->
        Logger.warning(
          "[SecureIngress] CONNECT dial to #{host}:#{port} failed: #{inspect(reason)}"
        )

        _ = :ssl.send(ssl_socket, "HTTP/1.1 502 Bad Gateway\r\n\r\n")

        # Same row the plain leg records for the same failure — without it a
        # tunnel that never reached its target left no trace in the traffic
        # log, so failures behind the companion relay were invisible.
        Connect.record_failed_connect_exchange(
          connect_request_data(ctx),
          host,
          port,
          reason,
          connect_record_ctx(ctx)
        )

        ProxyHelpers.close_connection(ssl_socket, ctx.inbound_id, :upstream_connection_failed, %{
          target_host: host,
          target_port: port
        })

        :handled
    end
  end

  # The CONNECT head `Connect.record_*_connect_exchange/5` records.
  # `broadcast_request/5` reads :method, :headers, :client_ip and :body
  # directly — everything else it defaults. A CONNECT head has no body, but
  # the key must exist.
  defp connect_request_data(ctx) do
    %{
      method: "CONNECT",
      headers: Map.get(ctx, :headers, %{}),
      client_ip: ctx.client_ip,
      client_protocol: "HTTP/1.1",
      body: ""
    }
  end

  defp connect_record_ctx(ctx) do
    %{
      tenant_id: ctx.tenant_id,
      user_id: Map.get(ctx.auth_info, :client_id),
      auth_info: ctx.auth_info,
      connect_start: Map.get(ctx, :connect_start, System.monotonic_time(:microsecond))
    }
  end

  ## ── cert file validation / expiry ──────────────────────────────────

  # `ensure_endpoint_cert/0` runs on EVERY inbound TLS connection, and the
  # validation underneath reads both files and PEM-decodes the certificate.
  # Doing that per connection is pure waste — the files change only on
  # rotation — and it pulls the endpoint private key onto the heap once per
  # connection purely to throw it away. So the verdict is memoised against a
  # stamp of both files.
  #
  # The stamp has to cover every way the files can stop being usable, because
  # anything it misses latches a stale `:ok` and silently disables the
  # "endpoint certificate became unreadable after boot" refusal that
  # `log_refusal/1` exists to surface:
  #
  #   * inode — a rotation done the normal way (write, then atomic rename over
  #     the old file) always changes it, which also closes the gap left by
  #     mtime's one-second granularity on some filesystems
  #   * mtime + size — in-place rewrites, which keep the inode
  #   * mode + uid + gid — a chmod/chown that revokes our read access changes
  #     none of the above, and is exactly the "permissions" case in that
  #     comment
  #
  # A file that cannot be stat'ed is not cached at all: that is the failure
  # path and must keep producing the precise error rather than latching one.
  #
  # One residual blind spot, deliberately accepted: a file REWRITTEN IN PLACE
  # (same inode) whose replacement is byte-identical in size, within the same
  # one-second mtime tick, is indistinguishable from its predecessor. Our own
  # rotation cannot hit it — `EndpointCertificateProvisioner` writes through a
  # rename, which always yields a new inode — so this needs external tooling
  # rotating `SECURE_INGRESS_CERTFILE`/`KEYFILE` with an in-place `cp` (rather
  # than the usual atomic rename) AND a same-size replacement AND sub-second
  # timing. The consequence is bounded and benign: for at most one second we
  # apply the previous verdict to a pre-flight check. `:ssl` reads these files
  # itself and remains the authority on what can actually be served, so the
  # worst case is one second of refusing a pair that just became good, or
  # admitting one that `:ssl` then rejects on its own.
  defp cached_validate_cert_files(paths) do
    case cert_files_stamp(paths) do
      nil ->
        validate_cert_files(paths)

      stamp ->
        case :persistent_term.get(@validation_cache_key, nil) do
          {^stamp, result} ->
            result

          _ ->
            result = validate_cert_files(paths)
            # Written only when the stamp changes, i.e. once per rotation —
            # `:persistent_term.put/2` triggers a global GC scan and must
            # never land on a per-connection path.
            :persistent_term.put(@validation_cache_key, {stamp, result})
            result
        end
    end
  end

  defp cert_files_stamp(%{certfile: certfile, keyfile: keyfile}) do
    with {:ok, cert_stat} <- File.stat(certfile, time: :posix),
         {:ok, key_stat} <- File.stat(keyfile, time: :posix) do
      {certfile, file_identity(cert_stat), keyfile, file_identity(key_stat)}
    else
      _ -> nil
    end
  end

  defp file_identity(%File.Stat{} = stat) do
    {stat.inode, stat.mtime, stat.size, stat.mode, stat.uid, stat.gid}
  end

  defp validate_cert_files(%{certfile: certfile, keyfile: keyfile}) do
    with {:ok, cert_pem} <- read_file(certfile, :certfile),
         {:ok, key_pem} <- read_file(keyfile, :keyfile),
         [leaf_der | _] <- cert_entries(cert_pem),
         :ok <- validate_key_pairing(leaf_der, key_pem) do
      :ok
    else
      [] -> {:error, :certfile_has_no_certificate}
      {:error, reason} -> {:error, reason}
    end
  end

  # Catches the one failure that otherwise boots as "TLS enabled" and then
  # fails every single handshake with nothing above debug level: a keyfile
  # holding the wrong key. Deliberately POSITIVE-PROOF ONLY — a key we cannot
  # decode, or a key/curve type `SSL.X509` does not model, passes. `:ssl` is
  # the authority on what it can actually serve, and refusing here over our
  # own blind spot would take the listener down on a configuration that works.
  defp validate_key_pairing(leaf_der, key_pem) do
    with {:ok, otp_cert} <- X509.decode_otp_certificate(leaf_der),
         {:ok, private_key} <- X509.decode_private_key(key_pem) do
      cond do
        X509.keys_match?(otp_cert, private_key) ->
          :ok

        X509.public_key(otp_cert) == :unsupported or
            X509.derived_public_key(private_key) == :unsupported ->
          :ok

        true ->
          {:error, :key_does_not_match_certificate}
      end
    else
      :error -> :ok
    end
  end

  defp read_file(path, label) do
    case File.read(path) do
      {:ok, content} -> {:ok, content}
      {:error, reason} -> {:error, {label, reason}}
    end
  end

  defp cert_entries(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  rescue
    _ -> []
  end

  @doc """
  When the leaf certificate in `certfile` expires: `{:ok, valid_until}`, or
  `{:error, reason}` when the file cannot be read or holds no certificate
  that decodes.

  Reads the file on every call, so it answers for what the listener serves
  now rather than what it served at boot. Shared by the boot warning and by
  `Workers.CertificateExpiryChecker`, which uses it for an operator-supplied
  certificate — that one has no `SSL.EndpointCertificate` row to ask.
  """
  @spec certificate_expiry(String.t()) :: {:ok, DateTime.t()} | {:error, term()}
  def certificate_expiry(certfile) do
    with {:ok, pem} <- File.read(certfile),
         [der | _] <- cert_entries(pem),
         {:ok, otp_cert} <-
           UpstreamClientCertificateValidation.decode_otp_certificate(der),
         {:ok, _from, valid_until} <-
           UpstreamClientCertificateValidation.validity_window(otp_cert) do
      {:ok, valid_until}
    else
      [] -> {:error, :certfile_has_no_certificate}
      {:error, reason} -> {:error, reason}
    end
  end

  defp log_endpoint_expiry(certfile) do
    case certificate_expiry(certfile) do
      {:ok, valid_until} ->
        days_left = DateTime.diff(valid_until, DateTime.utc_now(), :day)

        if days_left <= @expiry_warning_days do
          # The remedy depends on where the certificate came from. Telling the
          # operator to rotate SECURE_INGRESS_CERTFILE/KEYFILE is wrong for the
          # in-app generated one — those variables are unset in that case, which
          # is precisely how it came to be generated.
          remedy =
            if configured_cert_paths(),
              do: "rotate SECURE_INGRESS_CERTFILE/KEYFILE",
              else:
                "the in-app certificate renews itself (same keypair) within " <>
                  "#{EndpointCertificateProvisioner.renewal_window_days()} day(s) of expiry " <>
                  "(CertificateExpiryChecker); public-key pins keep working across the " <>
                  "renewal, but clients pinning the certificate file (curl --proxy-cacert) " <>
                  "must re-download the endpoint PEM once it renews"

          Logger.warning(
            "[SecureIngress] endpoint certificate expires in #{days_left} day(s) " <>
              "(#{valid_until}) — #{remedy}"
          )
        end

        :ok

      {:error, reason} ->
        Logger.warning(
          "[SecureIngress] could not read the endpoint certificate at #{certfile} to check " <>
            "its expiry: #{inspect(reason)} — no rotation warning will be issued"
        )
    end
  end

  ## ── generated-certificate SAN coverage ─────────────────────────────

  # Only ever called for the IN-APP GENERATED certificate. It is generated
  # once and thereafter only reissued near expiry — `ensure_provisioned/1`
  # no-ops while a CURRENT active row exists — so a `SECURE_INGRESS_HOSTNAMES`
  # set after that first boot does not reach the certificate until the next
  # renewal (up to a year away). The symptom is a client-side hostname-verification
  # failure against a certificate the operator has correctly pinned, which is
  # a miserable way to learn that the SANs are stale. Say it here instead.
  #
  # Silent when the certificate cannot be parsed: this is an advisory, and a
  # decode failure already warns from the expiry check above.
  # The `rescue` is the invariant, not belt-and-braces: this runs inside the
  # listener's `init/1`, where a raise means the proxy's front door never
  # binds. Nothing about an advisory log line is worth that, so any surprise
  # in the certificate or the configuration degrades to "no advisory".
  defp log_san_coverage(certfile) do
    case generated_dns_names(certfile) do
      [] -> :ok
      dns_names -> warn_on_san_gap(dns_names)
    end
  rescue
    error ->
      Logger.warning(
        "[SecureIngress] could not check the generated endpoint certificate's SAN coverage: " <>
          "#{Exception.message(error)} — no hostname advisory will be issued"
      )
  end

  defp warn_on_san_gap(dns_names) do
    case Enum.reject(configured_hostnames(), &(&1 in dns_names)) do
      [] ->
        warn_if_loopback_only(dns_names)

      missing ->
        Logger.warning(
          "[SecureIngress] SECURE_INGRESS_HOSTNAMES lists #{Enum.join(missing, ", ")}, which " <>
            "the active generated endpoint certificate does not cover (it has: " <>
            "#{Enum.join(dns_names, ", ")}) — clients reaching the proxy by those names will " <>
            "fail hostname verification. #{@san_remedy}"
        )
    end
  end

  # No hostnames configured and the certificate only claims loopback, while
  # the installation is plainly reachable elsewhere: the operator never set
  # SECURE_INGRESS_HOSTNAMES and the default `localhost` cert is useless to
  # every remote client. The web host is the best available evidence of "not
  # a laptop" — it is read as a plain app-env key, and in a release
  # runtime.exs has already folded PHX_HOST into it.
  defp warn_if_loopback_only(dns_names) do
    web_host = web_host()

    if Enum.all?(dns_names, &loopback_name?/1) and not loopback_name?(web_host) do
      Logger.warning(
        "[SecureIngress] the generated endpoint certificate only covers " <>
          "#{Enum.join(dns_names, ", ")}, but this installation is served at #{web_host} — " <>
          "remote clients cannot verify it. Set SECURE_INGRESS_HOSTNAMES to the name(s) " <>
          "clients use to reach the proxy. #{@san_remedy}"
      )
    end
  end

  # Same predicate as `EndpointCertificateProvisioner.normalize_hostnames/1`.
  # The two must agree on what counts as a configured hostname or this check
  # reports names the generator dropped. They agree today by luck rather than
  # design — the provisioner only filters when hostnames arrive as explicit
  # opts, and the boot path (`ensure_provisioned/0`) passes the config list
  # through raw — so match the stricter of its two behaviours.
  defp configured_hostnames do
    case Keyword.get(config(), :hostnames, []) do
      list when is_list(list) -> Enum.filter(list, &usable_hostname?/1)
      _other -> []
    end
  end

  defp usable_hostname?(name), do: is_binary(name) and String.trim(name) != ""

  # Shape-guarded rather than trusting the endpoint config: an unexpected
  # shape yields "localhost", which reads as a local installation and simply
  # keeps the advisory quiet. Silence on bad evidence beats a false alarm.
  defp web_host do
    with cfg when is_list(cfg) <-
           EndpointConfig.env([]),
         url when is_list(url) <- Keyword.get(cfg, :url, []),
         host when is_binary(host) <- Keyword.get(url, :host, "localhost") do
      host
    else
      _other -> "localhost"
    end
  end

  defp loopback_name?(name) when is_binary(name), do: name in @loopback_names
  defp loopback_name?(_other), do: false

  # The subjectAltName of an OTP-decoded certificate is already a general-name
  # list, so there is no inner DER to unwrap. dNSName only: the provisioner
  # encodes every configured hostname as one.
  defp generated_dns_names(certfile) do
    with {:ok, pem} <- File.read(certfile),
         [der | _] <- cert_entries(pem),
         {:ok, otp_cert} <-
           UpstreamClientCertificateValidation.decode_otp_certificate(der) do
      otp_cert
      |> X509.otp_certificate(:tbsCertificate)
      |> X509.otp_tbs_certificate(:extensions)
      |> dns_names_from_extensions()
    else
      _other -> []
    end
  rescue
    _ -> []
  end

  defp dns_names_from_extensions(extensions) when is_list(extensions) do
    extensions
    |> Enum.find(&(X509.extension(&1, :extnID) == @san_oid))
    |> case do
      nil ->
        []

      ext ->
        ext
        |> X509.extension(:extnValue)
        |> Enum.flat_map(fn
          {:dNSName, name} -> [to_string(name)]
          _other -> []
        end)
    end
  end

  defp dns_names_from_extensions(_other), do: []
end
