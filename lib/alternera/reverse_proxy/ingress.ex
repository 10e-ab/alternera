defmodule Alternera.ReverseProxy.Ingress do
  @moduledoc """
  Reverse-proxy ingress (feature 026, T021): request routing between the
  listeners and the streaming forwarding substrate, per
  `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`.

  ## H1 (plain or TLS)

  Reads the request head off the socket WITHOUT consuming any body bytes it
  didn't already receive — everything read is handed to the codec verbatim
  as `initial_data`, so forwarding stays byte-preserving. Routing:

    * CONNECT → `405`, closed — the reverse listener is never a tunnel.
    * Absolute-form request line → routed by Host like origin-form;
      forwarded only when its authority resolves to the SAME site as the
      Host-matched one, else `421` (not an open proxy).
    * Origin-form → routed by Host. TLS connections additionally require
      the Host-resolved site to equal the SNI-pinned site (FR-003 → `421`).
    * No match → generic `421` (no existence distinction — a disabled
      site, a disabled tenant and an unknown host are indistinguishable via
      the SiteCache).

  Then: tenant connection quota (`ConnectionAdmission.claim_tenant_slot/1`,
  `503` on exhaustion — FR-020), ONE inbound-connection row per client
  connection (`ConnectionRecorder.record_inbound_open/1` with
  `sni_hostname` / local addr / ALPN), and dispatch through
  `Streaming.Forwarder.handle_connection/3` with the `:reverse` ctx the
  codecs consume (fixed upstream, header policies, site attribution).

  ## H2 (post-ALPN)

  Reads and verifies the 24-byte client connection preface itself (the
  codec expects it consumed; a connection without a valid one is closed)
  and hands any surplus bytes on as `:prefix_bytes`. Same admission/recording steps
  (`connection_type: :http2`); the SNI-pinned site rides in `ctx.reverse`
  and per-stream `:authority` checks happen inside `H2HolderCodec`.
  Connection-level refusals that pre-date dispatch (quota) cannot be H1
  responses — the ingress sends SETTINGS + GOAWAY(ENHANCE_YOUR_CALM) and
  closes, logged with context.

  Every refusal this module emits is logged via `Logger.warning/1` with
  client/host context (FR-027).
  """

  require Logger

  alias Alternera.Proxy.ConnectionAdmission
  alias Alternera.Proxy.ConnectionRecorder
  alias Alternera.Proxy.ConnectionTracker
  alias Alternera.Proxy.ProxyHelpers
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.Forwarder
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.Http1Head
  alias Alternera.Proxy.Streaming.Http1RequestParser
  alias Alternera.Proxy.Streaming.PathSelector

  # One source for the cap, shared with the forward door — see
  # `Http1Head.max_head_bytes/0`.
  @max_head_bytes Http1Head.max_head_bytes()
  @head_timeout_ms 15_000
  # Overall wall-clock budget for receiving the complete request head / H2
  # preface, across the whole recursive read loop. The per-recv timeout alone
  # (@head_timeout_ms) lets a client trickling a byte every <15s hold the
  # handler + socket open indefinitely (bounded only by @max_head_bytes); this
  # caps the total time a client can spend before the head is complete.
  @head_deadline_ms 30_000

  # RFC 7540 §7: ENHANCE_YOUR_CALM — connection-level "over capacity".
  @h2_enhance_your_calm 0x0B

  # ── Entry points (called from Listener handler processes) ────────────

  @doc "Plain-HTTP connection: read the head, route by Host, dispatch H1."
  def handle_plain(socket) do
    handle_h1(socket, nil, %{transport: :tcp, sni_hostname: nil, alpn_protocol: nil})
  end

  @doc "TLS connection negotiated to HTTP/1.1, pinned to the SNI-matched site."
  def handle_h1_tls(socket, pinned_entry, tls_meta) do
    handle_h1(socket, pinned_entry, Map.put(tls_meta, :transport, :tls))
  end

  @doc "TLS connection negotiated to h2, pinned to the SNI-matched site."
  def handle_h2(socket, pinned_entry, tls_meta) do
    meta = Map.put(tls_meta, :transport, :tls)
    client_ip = ProxyHelpers.get_client_ip(socket)

    case claim_slots(pinned_entry) do
      :ok ->
        ConnectionTracker.tag_current_tenant(pinned_entry.tenant_id)

        ConnectionTracker.tag_current_site(
          pinned_entry.site_id,
          Map.get(pinned_entry, :security_policy)
        )

        # `H2HolderCodec` (like every H2 dispatch site) expects the 24-byte
        # client connection preface to have been consumed by its caller —
        # its frame router treats leftover preface bytes as a parse error
        # (GOAWAY PROTOCOL_ERROR). Read + verify it here; any surplus bytes
        # that arrived with it ride into the codec as `:prefix_bytes`.
        case read_h2_preface(socket) do
          {:ok, surplus} ->
            inbound_id = record_inbound(socket, pinned_entry, meta, :http2)

            dispatch(
              socket,
              pinned_entry,
              meta,
              :h2,
              client_ip,
              inbound_id,
              prefix_bytes: surplus
            )

          {:error, reason} ->
            Logger.warning(
              "[ReverseProxy.Ingress] h2-negotiated connection from #{client_ip} " <>
                "did not present a valid HTTP/2 preface: #{inspect(reason)} — closing"
            )

            ProxyHelpers.close_socket(socket)
        end

      {:error, :tenant_quota_exceeded} ->
        Logger.warning(
          "[ReverseProxy.Ingress] tenant connection quota exceeded " <>
            "(tenant=#{pinned_entry.tenant_id} site=#{pinned_entry.site_id} " <>
            "client=#{client_ip} protocol=h2) — refusing with GOAWAY"
        )

        refuse_h2(socket, reason: :tenant_quota_exceeded, entry: pinned_entry)

      {:error, :site_quota_exceeded} ->
        Logger.warning(
          "[ReverseProxy.Ingress] site connection cap reached " <>
            "(tenant=#{pinned_entry.tenant_id} site=#{pinned_entry.site_id} " <>
            "client=#{client_ip} protocol=h2) — refusing with GOAWAY"
        )

        refuse_h2(socket, reason: :site_quota_exceeded, entry: pinned_entry)
    end
  end

  # ── H1 ingress ───────────────────────────────────────────────────────

  defp handle_h1(socket, pinned_entry, meta) do
    client_ip = ProxyHelpers.get_client_ip(socket)

    case read_request_head(socket, meta.transport) do
      {:ok, parsed, initial_data} ->
        case resolve_route(parsed, pinned_entry, client_ip) do
          {:ok, entry} ->
            admit_h1(socket, entry, meta, client_ip, initial_data)

          {:refuse, status, reason, log_msg} ->
            refuse(socket, status, log_msg, reason: reason, entry: pinned_entry)

          {:refuse, status, reason, log_msg, matched_site} ->
            # A refusal issued AFTER the Host matched a site: attributed to
            # that site so the owning tenant sees it (on the plaintext
            # listener `pinned_entry` is always nil, and these used to land
            # in the installation-global unattributed bucket).
            refuse(socket, status, log_msg, reason: reason, entry: matched_site)
        end

      {:error, :head_too_large} ->
        refuse(
          socket,
          431,
          "request head exceeded #{@max_head_bytes} bytes (client=#{client_ip})",
          reason: :head_too_large,
          entry: pinned_entry
        )

      {:error, {:malformed, reason}} ->
        refuse(socket, 400, "malformed request head (client=#{client_ip}): #{inspect(reason)}",
          reason: :malformed_head,
          entry: pinned_entry
        )

      {:error, :head_deadline_exceeded} ->
        refuse(
          socket,
          408,
          "request head not completed within #{@head_deadline_ms}ms " <>
            "(client=#{client_ip}) — closing (slow-loris guard)",
          reason: :head_deadline_exceeded,
          entry: pinned_entry
        )

      {:error, reason} ->
        # Client closed / timed out before completing the head — nothing to
        # answer, close quietly (still logged for diagnosability).
        Logger.debug(
          "[ReverseProxy.Ingress] connection from #{client_ip} closed before a " <>
            "complete request head: #{inspect(reason)}"
        )

        ProxyHelpers.close_socket(socket)
    end
  end

  defp admit_h1(socket, entry, meta, client_ip, initial_data) do
    case claim_slots(entry) do
      :ok ->
        ConnectionTracker.tag_current_tenant(entry.tenant_id)
        ConnectionTracker.tag_current_site(entry.site_id, Map.get(entry, :security_policy))
        connection_type = if meta.transport == :tls, do: :https, else: :http
        inbound_id = record_inbound(socket, entry, meta, connection_type)
        dispatch(socket, entry, meta, :h1, client_ip, inbound_id, initial_data: initial_data)

      {:error, :tenant_quota_exceeded} ->
        refuse(
          socket,
          503,
          "tenant connection quota exceeded (tenant=#{entry.tenant_id} " <>
            "site=#{entry.site_id} client=#{client_ip})",
          reason: :tenant_quota_exceeded,
          entry: entry
        )

      {:error, :site_quota_exceeded} ->
        refuse(
          socket,
          503,
          "site connection cap reached (tenant=#{entry.tenant_id} " <>
            "site=#{entry.site_id} client=#{client_ip})",
          reason: :site_quota_exceeded,
          entry: entry
        )
    end
  end

  # The tenant's quota first, then the site's own cap. Both doors share the
  # tenant's quota, so a site that anonymous clients can fill would refuse
  # the tenant's forward-clients; a cap on the site below that quota
  # leaves them room. A connection the site refuses gives its tenant slot
  # back at once rather than when its process ends.
  defp claim_slots(entry) do
    with :ok <- ConnectionAdmission.claim_tenant_slot(entry.tenant_id) do
      case ConnectionAdmission.claim_site_slot(
             entry.site_id,
             Map.get(entry, :max_concurrent_connections)
           ) do
        :ok ->
          :ok

        {:error, :site_quota_exceeded} = refused ->
          ConnectionAdmission.release_tenant_slot(entry.tenant_id)
          refused
      end
    end
  end

  # ── Routing (contracts/ingress_behavior.md) ──────────────────────────

  defp resolve_route(parsed, pinned_entry, client_ip) do
    if connect_method?(parsed.method) do
      {:refuse, 405, :connect_refused,
       "CONNECT refused on reverse listener (client=#{client_ip} " <>
         "target=#{inspect(parsed.path)}) — never tunneled"}
    else
      case validate_request_syntax(parsed, client_ip) do
        :ok -> route_by_host(parsed, pinned_entry, client_ip)
        {:refuse, _, _, _} = refusal -> refusal
      end
    end
  end

  # F3/F4/F5: request-line and field syntax, refused at the reverse door.
  #
  # **Why here and not in the forwarder.** The H1 path forwards the client's
  # header bytes to the upstream VERBATIM, so anything we accept we also hand
  # on unchanged — and a bare CR in a field value is a response-splitting
  # primitive against any hop that treats it as a line break. There are only
  # two safe answers: re-emit canonically, or refuse. This refuses.
  #
  # **Why only the reverse door.** The reverse listener is an origin's front
  # door facing internet clients; every reference proxy (haproxy, nginx)
  # answers 400 here. The FORWARD proxy is an interception/debugging tool
  # whose value is showing exactly what a client sent, so it is deliberately
  # left alone — the forward door's leniency is its own open finding (F7/F12,
  # candidate #14 "forward-door parity"), and a decision to make separately
  # rather than a side effect of this one.
  defp validate_request_syntax(parsed, client_ip) do
    cond do
      not ascii_request_target?(parsed.path) ->
        {:refuse, 400, :invalid_request_target,
         "non-ASCII or control byte in request target #{inspect(parsed.path)} " <>
           "(client=#{client_ip}) — RFC 9112 §3.1"}

      bad_field = Enum.find(parsed.headers, &invalid_field?/1) ->
        {:refuse, 400, :invalid_field,
         "invalid header field #{inspect(bad_field)} (client=#{client_ip}) — RFC 9110 §5"}

      refusal = invalid_version(parsed, client_ip) ->
        refusal

      asterisk_form_misuse?(parsed) ->
        {:refuse, 400, :asterisk_form_misuse,
         "asterisk-form request target with method #{inspect(parsed.method)} " <>
           "(client=#{client_ip}) — RFC 9112 §3.2.4 admits `*` only for OPTIONS"}

      # The foreign-authority check in `check_absolute_form/3` sees the
      # authority of an `http(s)://` target only. Every other non-origin
      # form would pass it unread and go upstream as written.
      not H1Grammar.served_request_target?(H1Grammar.request_target(parsed.raw_request_line)) ->
        {:refuse, 400, :invalid_request_target,
         "request target in a form this door does not serve " <>
           "(#{inspect(H1Grammar.request_target(parsed.raw_request_line))} client=#{client_ip}) — " <>
           "origin-form, `*` or http(s) absolute-form only"}

      # F9: see `H1Grammar.ambiguous_path?/1`, which the forwarder runs too,
      # after `H1Grammar.normalize_target/1` (so `%2E%2E` is judged here as
      # the dot segment it becomes there).
      H1Grammar.ambiguous_path?(H1Grammar.request_target(parsed.raw_request_line)) ->
        {:refuse, 400, :invalid_request_target,
         "request target with a path an upstream may read as another " <>
           "(#{inspect(H1Grammar.request_target(parsed.raw_request_line))} client=#{client_ip}) — " <>
           "a dot segment, a fragment, a backslash, %5C or %00"}

      true ->
        :ok
    end
  end

  # F5. RFC 9112 §2.3: `HTTP-version = "HTTP/" DIGIT "." DIGIT` — ONE digit
  # each. `HTTP/01.01` and `HTTP/1.32` are not versions, and we forwarded both
  # onward unchanged, which made us the only proxy in the differential run
  # emitting a version nobody implements (haproxy and pound answer 400; nginx
  # accepts but rewrites to `HTTP/1.1`).
  #
  # This has to read the RAW token: `:erlang.decode_packet` hands back
  # `HTTP/01.01` and `HTTP/1.1` as the same `{1, 1}` tuple, so the parsed view
  # cannot tell them apart. `nil` means the line had no version component at
  # all (an HTTP/0.9-shaped `GET /`), which never completes a head here.
  #
  # A well-formed version whose MAJOR is not 1 gets `505`, which is what it
  # means — we speak HTTP/1.x on this listener and cannot process the message
  # — rather than `400`, which would claim the client's syntax was broken.
  defp invalid_version(parsed, client_ip) do
    case H1Grammar.version_token(parsed.raw_request_line) do
      nil ->
        nil

      <<"HTTP/", major, ?., minor>> when major in ?0..?9 and minor in ?0..?9 ->
        if major == ?1 do
          nil
        else
          {:refuse, 505, :unsupported_http_version,
           "unsupported HTTP major version #{<<major>>} (client=#{client_ip}) — RFC 9112 §2.3"}
        end

      token ->
        {:refuse, 400, :malformed_http_version,
         "malformed HTTP-version #{inspect(token)} (client=#{client_ip}) — " <>
           "RFC 9112 §2.3 is one digit either side of the dot"}
    end
  end

  # RFC 9112 §3.2.4: asterisk-form is a request for the server itself, and the
  # only method it is defined for is OPTIONS. `GET *` is a target we route on
  # and the next hop reads as a path — refuse it rather than pass the
  # disagreement along.
  defp asterisk_form_misuse?(%{path: path, method: method}),
    do: Http1Head.asterisk_form_misuse?(method, path)

  defp asterisk_form_misuse?(_), do: false

  # RFC 9112 §3.1: the request-target is US-ASCII. Anything outside visible
  # ASCII — a raw UTF-8 byte, a control character, a space — makes the target
  # we route on differ from the target the next hop parses.
  defp ascii_request_target?(target) when is_binary(target) do
    for(<<c <- target>>, c < 0x21 or c > 0x7E, do: c) == []
  end

  defp ascii_request_target?(_), do: false

  # RFC 9110 §5.1 field-name is a token, and §5.5 field-value admits VCHAR,
  # SP, HTAB and obs-text (0x80-0xFF) but NO other control characters. CR and
  # LF are the dangerous ones (header injection); NUL and the rest are refused
  # with them because a value carrying them cannot survive a hop intact — and,
  # locally, cannot even be recorded (Postgres text rejects NUL, which is what
  # quarantined those exchanges as poison rows).
  #
  # An obs-fold continuation is caught by the same rule: `Http1RequestParser`
  # hands the folded value back with its CRLF embedded (`"1\r\n 2"`), so it
  # fails the value check. RFC 9112 §5.2 lets a proxy reject or replace the
  # fold with SP; forwarding it unchanged — what we did — is the one option
  # not on the list.
  defp invalid_field?({name, value}) do
    not H1Grammar.token?(name) or control_char_in_value?(value)
  end

  # HTAB (0x09) is legal inside a field value; every other C0 control, and
  # DEL, is not. obs-text (0x80-0xFF) is legal — this is not an ASCII check.
  defp control_char_in_value?(value) when is_binary(value) do
    for(<<c <- value>>, (c < 0x20 and c != 0x09) or c == 0x7F, do: c) != []
  end

  defp control_char_in_value?(_), do: false

  defp route_by_host(parsed, pinned_entry, client_ip) do
    host = strip_port(parsed.host)

    # RFC 9112 §3.2: a request with no `Host`, or one whose field value is
    # invalid, MUST be answered `400`. Before this guard every such head
    # reached `SiteCache.match/1` as "a host that matches no site" and got the
    # `:no_match` answer — `421 Misdirected Request`, which means something
    # else entirely ("this connection reached a server that cannot produce a
    # response for this authority") and which RFC 9110 §15.5.22 invites the
    # client to RETRY on a fresh connection. Retrying a request with no Host
    # fails identically, forever. `421` stays exactly where it belongs: a
    # well-formed authority that names a site we do not serve (feature 026's
    # ingress contract, amended in
    # `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`).
    # NB the RAW field value is validated, not `host`: `strip_port/1` splits at
    # the first `:`, so `Host: probe:8080/path` reaches it as a clean `probe`
    # and the path is already gone. That case (`COMP-HOST-WITH-PATH`) was
    # forwarded with a `200` before this.
    if valid_host_field?(parsed.host) do
      case SiteCache.match(host) do
        {:ok, host_site} ->
          cond do
            pinned_entry != nil and host_site.site_id != pinned_entry.site_id ->
              {:refuse, 421, :sni_host_mismatch,
               "SNI/Host cross-site mismatch (client=#{client_ip} " <>
                 "sni_site=#{pinned_entry.hostname} host=#{host}) — FR-003"}

            pinned_entry == nil and client_certificate_required?(host_site) ->
              # The plain listener has no handshake to ask for a certificate
              # in, so a site that requires one is not served on it at all:
              # the same 421 an unknown Host gets, attributed to the site.
              {:refuse, 421, :client_certificate_required,
               "site #{host_site.hostname} requires a client certificate and is " <>
                 "served only over TLS (client=#{client_ip}) — refused on the plain listener",
               host_site}

            true ->
              check_absolute_form(parsed, host_site, client_ip)
          end

        :no_match ->
          {:refuse, 421, :unknown_host, "unknown Host #{inspect(host)} (client=#{client_ip})"}
      end
    else
      {:refuse, 400, :invalid_host_field,
       "invalid or absent Host field #{inspect(parsed.host)} (client=#{client_ip}) — " <>
         "RFC 9112 §3.2"}
    end
  end

  # A `Host` field value is `uri-host [":" port]` (RFC 9112 §3.2). It is NOT a
  # full authority: userinfo is not allowed, and neither is anything from the
  # path/query/fragment that follows an authority in a URI. A comma is
  # rejected for a different reason: `Host: a, b` is how a multi-Host request
  # survives a hop that folds duplicate fields into one value, and different
  # hops disagree about which half wins.
  #
  # `:` (the port separator) and `[`/`]` (IPv6 literals) must stay legal —
  # this runs on the raw field value, before `strip_port/1`.
  defdelegate valid_host_field?(host), to: H1Grammar

  defp client_certificate_required?(entry),
    do: Map.get(entry, :client_certificate) == :required

  # Absolute-form request lines are routed by THEIR authority: forwarded
  # only when it names the already-matched site, else 421 — the reverse
  # listener is not an open proxy.
  defp check_absolute_form(%{request_target_authority: nil}, host_site, _client_ip) do
    {:ok, host_site}
  end

  defp check_absolute_form(
         %{request_target_authority: {authority_host, _port}},
         host_site,
         client_ip
       ) do
    case SiteCache.match(strip_port(authority_host)) do
      {:ok, %{site_id: site_id}} when site_id == host_site.site_id ->
        {:ok, host_site}

      _ ->
        {:refuse, 421, :foreign_authority,
         "absolute-form request naming foreign authority #{inspect(authority_host)} " <>
           "(client=#{client_ip} matched_site=#{host_site.hostname}) — not an open proxy",
         host_site}
    end
  end

  defp connect_method?(:CONNECT), do: true
  defp connect_method?("CONNECT"), do: true
  defp connect_method?(_), do: false

  # Host / authority values may carry a port ("host:8080"); vhost matching
  # is on the hostname alone. Bracketed IPv6 literals keep their brackets.
  defp strip_port("[" <> _ = host) do
    case :binary.split(host, "]") do
      [ipv6, _port_part] -> ipv6 <> "]"
      _ -> host
    end
  end

  defp strip_port(host) when is_binary(host) do
    case :binary.split(host, ":") do
      [bare_host, _port] -> bare_host
      _ -> host
    end
  end

  defp strip_port(other), do: other

  # ── Dispatch to the streaming substrate ──────────────────────────────

  defp dispatch(socket, entry, meta, codec, client_ip, inbound_id, dispatch_opts) do
    tenant_settings = Alternera.SettingsCache.get_settings(entry.tenant_id)

    args = %{
      tenant_id: entry.tenant_id,
      # The reverse path always streams: the upstream is fixed by site
      # config, so the tenant's forward-proxy outbound-protocol policy
      # can't produce a :protocol_mismatch refusal here.
      allowed_outbound_protocols: [:http1, :https1, :h2, :h2c],
      inbound_protocol: if(codec == :h2, do: :http2, else: :http1),
      transport: meta.transport
    }

    case PathSelector.decide(args) do
      {:streaming, decision} ->
        classify_tracked_connection(socket, meta.transport, codec)

        ctx = %{
          decision: {:streaming, decision},
          tenant_id: entry.tenant_id,
          tenant_settings: tenant_settings,
          client_ip: client_ip,
          auth_info: %{
            method: :reverse_site,
            ip: client_ip,
            tenant_id: entry.tenant_id,
            inbound_connection_id: inbound_id,
            # The verified client certificate's identity, nil without one
            # (`SSL.ClientIdentity`): the pipelines read it as `client_cert`.
            client_cert: Map.get(meta, :client_cert)
          },
          inbound_connection_id: inbound_id,
          # `fixed_upstream` is nil for an answer-only site: a request no
          # pipeline answered or moved is answered 404 by the codec, never
          # dialed (`no_upstream`).
          reverse: %{
            site_id: entry.site_id,
            fixed_upstream: entry.upstream,
            host_header_policy: entry.host_header_policy,
            forward_headers: entry.forward_headers,
            send_traceparent: entry.send_traceparent,
            send_correlation_id: Map.get(entry, :send_correlation_id, false),
            send_request_start: entry.send_request_start,
            send_server_timing: entry.send_server_timing,
            sign_in: Map.get(entry, :sign_in, :open),
            sign_in_methods: Map.get(entry, :sign_in_methods, [:api_key]),
            api_key_header: Map.get(entry, :api_key_header),
            trusted_issuer_ids: Map.get(entry, :trusted_issuer_ids, []),
            pass_token_upstream: Map.get(entry, :pass_token_upstream, false),
            # Whether a response carries the client's RateLimit fields.
            rate_limit_fields: Map.get(entry, :rate_limit_fields, false),
            # The certificate the client presented in the TLS handshake, DER,
            # asked for only at a site that accepts one (`Listener`).
            client_certificate_der: Map.get(meta, :client_certificate_der),
            client_ip: client_ip
          }
        }

        # Left out for an answer-only site, so the forwarder derives the
        # scheme from the transport: the one a pipeline-moved target is
        # dialed with when its rule names none.
        ctx = maybe_put(ctx, :upstream_scheme, entry.upstream && entry.upstream.scheme)

        case Forwarder.handle_connection(socket, ctx, dispatch_opts) do
          :hijacked ->
            # The WS relay owns the socket now — closing it here
            # would tear down the live relay. Tenant slot is released by
            # ConnectionAdmission's monitor when this handler exits.
            :hijacked

          other ->
            # The codec has closed/flushed the inbound; close_socket is
            # idempotent and releases this handler's tenant slot. An error-shaped
            # return (e.g. an upstream connect failure the codec surfaced as
            # 502/503) is logged so reverse-ingress upstream failures are visible
            # in logs/error.log without reproducing them live.
            case other do
              {:error, reason} ->
                Logger.warning(
                  "[ReverseProxy.Ingress] forwarder returned error " <>
                    "(tenant=#{entry.tenant_id} site=#{entry.site_id}): #{inspect(reason)}"
                )

              _ ->
                :ok
            end

            ProxyHelpers.close_socket(socket)
            :ok
        end

      {:refuse, reason} ->
        # Unreachable with the allowed_outbound_protocols above — defensive:
        # refuse rather than misroute.
        refuse(
          socket,
          500,
          "path selector returned :refuse (#{inspect(reason)}) on the reverse " <>
            "ingress (tenant=#{entry.tenant_id} site=#{entry.site_id})",
          reason: :path_selector_refused,
          entry: entry
        )
    end
  end

  # Promote this handler's ConnectionTracker row from `:pending` to its real
  # protocol and register how to drain it at shutdown, mirroring the forward
  # door (`HttpProxyServer` for H1/HTTPS, `Http2Handler` for H2). The Listener
  # registers the row before the handshake; without this step every reverse
  # connection stayed `:pending` with a nil target, so `shutdown_all/1`
  # force-killed it in phase 1 — an in-flight reverse response was dropped
  # and an h2 connection never saw GOAWAY despite the full drain budget being
  # available — and `/up`, the monitor and `cleanup_stale/0` all saw a
  # protocol-less connection. Both codecs run in THIS process, so the H2
  # target is `self()` (it answers `:graceful_shutdown` with GOAWAY) and the
  # H1 target is the socket the codec blocks on. The con_id lives in Logger
  # metadata, stamped by the Listener's handler spawn.
  defp classify_tracked_connection(socket, transport, codec) do
    case Logger.metadata()[:con_id] do
      nil ->
        :ok

      conn_id ->
        {conn_type, target} =
          case {codec, transport} do
            {:h2, _} -> {:http2, {:http2, self()}}
            {:h1, :tls} -> {:https, {:sync_socket, socket, :ssl}}
            {:h1, _} -> {:http, {:sync_socket, socket, :gen_tcp}}
          end

        # One write: a shutdown snapshot taken between two would see a
        # negotiated protocol with no target and force-kill the connection.
        ConnectionTracker.set_type_and_target(conn_id, conn_type, target)
        :ok
    end
  end

  # ── Inbound-connection recording (FR-024..026) ───────────────────────

  defp record_inbound(socket, entry, meta, connection_type) do
    connection_id = to_string(Logger.metadata()[:con_id] || "unknown")
    client_ip = ProxyHelpers.get_client_ip(socket)
    {client_port, _} = ProxyHelpers.get_socket_peername_port(socket)

    ConnectionRecorder.record_inbound_open(
      %{
        connection_id: connection_id,
        connection_type: connection_type,
        client_ip: client_ip,
        client_port: client_port,
        target_host: entry.upstream && entry.upstream.host,
        target_port: entry.upstream && entry.upstream.port,
        tenant_id: entry.tenant_id,
        auth_method: "reverse_site"
      }
      |> Map.merge(Map.get(meta, :tls_info, %{}))
      |> maybe_put(:sni_hostname, meta[:sni_hostname])
      |> maybe_put(:alpn_protocol, meta[:alpn_protocol])
      |> maybe_put(:client_offered_post_quantum, meta[:client_offered_post_quantum])
      |> maybe_put(:key_exchange_mode, meta[:key_exchange_mode])
      |> Map.merge(ConnectionRecorder.local_addr_attrs(socket))
    )
  rescue
    e ->
      Logger.error("[ReverseProxy.Ingress] failed to record inbound connection: #{inspect(e)}")

      nil
  end

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  # ── Request-head reader ──────────────────────────────────────────────

  # Reads until the H1 request head is complete, returning the parsed head
  # AND every byte read so far (head + any body bytes that arrived with it)
  # so the codec replays them verbatim as `initial_data`.
  defp read_request_head(socket, transport) do
    deadline = System.monotonic_time(:millisecond) + @head_deadline_ms
    do_read_head(socket, transport, Http1RequestParser.new(), <<>>, deadline)
  end

  defp do_read_head(socket, transport, parser, buffer, deadline) do
    case transport_recv(socket, transport, deadline) do
      {:ok, data} ->
        buffer = buffer <> data

        case Http1RequestParser.feed(parser, data) do
          {:complete, parsed, rest} ->
            # F12. The cap below used to be checked ONLY on the `:incomplete`
            # branch, so it measured a head that was still arriving and never
            # one that had arrived — a head that completed inside a single
            # `recv` skipped it entirely. Same defect on the forward door,
            # same fix: measure the assembled head.
            #
            # Measure the HEAD, not the buffer. `buffer` also holds whatever
            # body bytes arrived in the same recv, and counting those answered
            # `431 Request Header Fields Too Large` to ordinary uploads whose
            # header fields were a few hundred bytes. `rest` is exactly the
            # post-head remainder, so the head is the buffer minus it — the
            # forward door measures the same way (`pos + 4`).
            head_size = byte_size(buffer) - byte_size(rest)

            if head_size > @max_head_bytes do
              {:error, head_too_large_reason(binary_part(buffer, 0, head_size))}
            else
              {:ok, parsed, buffer}
            end

          {:incomplete, parser} ->
            if byte_size(buffer) > @max_head_bytes do
              {:error, head_too_large_reason(buffer)}
            else
              do_read_head(socket, transport, parser, buffer, deadline)
            end

          {:error, reason} ->
            {:error, {:malformed, reason}}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # `431 Request Header Fields Too Large` is the right answer when the HEADER
  # FIELDS are what blew the cap. If the request line never finished — no CRLF
  # anywhere in the buffer — there are no header fields yet and the
  # method/target is simply malformed, which RFC 9112 §3 answers with `400`.
  defp head_too_large_reason(buffer) do
    case Http1Head.head_too_large_kind(buffer) do
      :header_fields -> :head_too_large
      :request_line -> {:malformed, :request_line_too_large}
    end
  end

  # Caps each recv at the smaller of the per-recv timeout and the time left in
  # the overall head deadline, and refuses once the deadline passes.
  defp transport_recv(socket, transport, deadline) do
    remaining = deadline - System.monotonic_time(:millisecond)

    if remaining <= 0 do
      {:error, :head_deadline_exceeded}
    else
      timeout = min(@head_timeout_ms, remaining)

      case transport do
        :tcp -> :gen_tcp.recv(socket, 0, timeout)
        :tls -> :ssl.recv(socket, 0, timeout)
      end
    end
  end

  # ── H2 preface reader ────────────────────────────────────────────────

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"
  @h2_preface_size byte_size(@h2_preface)

  # Reads exactly the 24-byte HTTP/2 client connection preface off an
  # h2-negotiated TLS socket, returning any surplus bytes that arrived with
  # it (they belong to the codec as `:prefix_bytes`).
  defp read_h2_preface(socket) do
    deadline = System.monotonic_time(:millisecond) + @head_deadline_ms
    do_read_h2_preface(socket, deadline, <<>>)
  end

  defp do_read_h2_preface(socket, deadline, buffer) do
    case buffer do
      <<@h2_preface, surplus::binary>> ->
        {:ok, surplus}

      _ when byte_size(buffer) >= @h2_preface_size ->
        {:error, :invalid_preface}

      _ ->
        remaining = deadline - System.monotonic_time(:millisecond)

        if remaining <= 0 do
          {:error, :head_deadline_exceeded}
        else
          case :ssl.recv(socket, 0, min(@head_timeout_ms, remaining)) do
            {:ok, data} -> do_read_h2_preface(socket, deadline, buffer <> data)
            {:error, reason} -> {:error, reason}
          end
        end
    end
  end

  # ── Refusal responses (FR-027: always logged) ────────────────────────

  defp refuse(socket, status, log_msg, opts) do
    Logger.warning("[ReverseProxy.Ingress] #{log_msg} -> #{status}")
    emit_refused(status, opts)

    response =
      "HTTP/1.1 #{status} #{reason_phrase(status)}\r\n" <>
        "Content-Length: 0\r\n" <>
        "Connection: close\r\n\r\n"

    ProxyHelpers.send_to_socket(socket, response)
    close_refused(socket, status)
  end

  # A refusal at the head leaves any request body unread; linger so the client
  # still sending it reads the status instead of a reset. Not after a 408: the
  # slow-loris guard drops a client that is too slow, and lingering would hand
  # it the time back.
  defp close_refused(socket, 408), do: ProxyHelpers.close_socket(socket)
  defp close_refused(socket, _status), do: ProxyHelpers.lingering_close_socket(socket)

  # H2-negotiated connections can't carry an H1 refusal: send the server
  # SETTINGS the client is waiting on, then GOAWAY(ENHANCE_YOUR_CALM), then
  # close. Mirrors `HttpProxyServer.send_h2_goaway_close/1`.
  defp refuse_h2(socket, opts) do
    emit_refused(503, opts)
    settings_frame = <<0::24, 0x4::8, 0x0::8, 0::1, 0::31>>
    goaway_payload = <<0::1, 0::31, @h2_enhance_your_calm::32>>

    goaway_frame =
      <<byte_size(goaway_payload)::24, 0x7::8, 0::8, 0::1, 0::31, goaway_payload::binary>>

    _ = ProxyHelpers.send_to_socket(socket, settings_frame <> goaway_frame)
    ProxyHelpers.close_socket(socket)
  end

  # Feature 033 (contract C2): every ingress refusal, counted where the wire
  # response is written — one chokepoint, so a new refusal path cannot be
  # added without also being measured.
  #
  # Tenant attribution follows what was actually resolved: refusals AFTER a
  # site match (405 on a pinned TLS connection, 503 quota, 500, and the 421
  # `foreign_authority` a Host-matched site refuses — `resolve_route/3`
  # returns the matched site alongside that one so the plaintext listener,
  # which has no SNI-pinned entry, can attribute it) carry tenant_id +
  # site_id and land in that tenant's `front_door_refusals`; pre-resolution
  # ones (421 unknown Host, a malformed head) carry neither and land in the
  # installation-global snapshot. Claiming a tenant for a request that never
  # resolved to one would be a fabricated attribution.
  defp emit_refused(status, opts) do
    metadata =
      %{status: status, reason: Keyword.get(opts, :reason, :unspecified)}
      |> put_entry_attribution(Keyword.get(opts, :entry))

    :telemetry.execute([:alternera, :reverse_proxy, :refused], %{count: 1}, metadata)
    :ok
  rescue
    _ -> :ok
  end

  defp put_entry_attribution(metadata, %{tenant_id: tenant_id, site_id: site_id}),
    do: Map.merge(metadata, %{tenant_id: tenant_id, site_id: site_id})

  defp put_entry_attribution(metadata, _), do: metadata

  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(408), do: "Request Timeout"
  defp reason_phrase(421), do: "Misdirected Request"
  defp reason_phrase(431), do: "Request Header Fields Too Large"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(505), do: "HTTP Version Not Supported"
  defp reason_phrase(_), do: "Error"
end
