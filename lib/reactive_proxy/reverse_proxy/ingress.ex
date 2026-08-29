defmodule ReactiveProxy.ReverseProxy.Ingress do
  @moduledoc """
  Reverse-proxy ingress (feature 026, T021): request routing between the
  listeners and the streaming forwarding substrate, per
  `specs/026-reverse-proxy-support/contracts/ingress_behavior.md`.

  ## H1 (plain or TLS)

  Reads the request head off the socket WITHOUT consuming any body bytes it
  didn't already receive — everything read is handed to the codec verbatim
  as `initial_data`, so forwarding stays byte-preserving. Routing:

    * CONNECT → `405`, closed — the reverse listener is never a tunnel.
    * Absolute-form request line → routed by ITS authority; forwarded only
      when that authority resolves to the SAME site as the Host/SNI-pinned
      one, else `421` (not an open proxy).
    * Origin-form → routed by Host. TLS connections additionally require
      the Host-resolved site to equal the SNI-pinned site (FR-003 → `421`).
    * No match → generic `421` (no existence distinction — disabled /
      unlicensed / unknown are indistinguishable via the SiteCache).

  Then: tenant connection quota (`ConnectionAdmission.claim_tenant_slot/1`,
  `503` on exhaustion — FR-020), ONE inbound-connection row per client
  connection (`ConnectionRecorder.record_inbound_open/1` with
  `sni_hostname` / local addr / ALPN), and dispatch through
  `Streaming.Forwarder.handle_connection/3` with the `:reverse` ctx the
  codecs consume (fixed upstream, header policies, site attribution).

  ## H2 (post-ALPN)

  No pre-read: the codec owns the preface. Same admission/recording steps
  (`connection_type: :http2`); the SNI-pinned site rides in `ctx.reverse`
  and per-stream `:authority` checks happen inside `H2HolderCodec`.
  Connection-level refusals that pre-date dispatch (quota) cannot be H1
  responses — the ingress sends SETTINGS + GOAWAY(ENHANCE_YOUR_CALM) and
  closes, logged with context.

  Every refusal this module emits is logged via `Logger.warning/1` with
  client/host context (FR-027).
  """

  require Logger

  alias ReactiveProxy.Proxy.ConnectionAdmission
  alias ReactiveProxy.Proxy.ConnectionRecorder
  alias ReactiveProxy.Proxy.ProxyHelpers
  alias ReactiveProxy.Proxy.Streaming.Forwarder
  alias ReactiveProxy.Proxy.Streaming.Http1RequestParser
  alias ReactiveProxy.Proxy.Streaming.PathSelector
  alias ReactiveProxy.ReverseProxy.SiteCache

  @max_head_bytes 64 * 1024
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

    case ConnectionAdmission.claim_tenant_slot(pinned_entry.tenant_id) do
      :ok ->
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
    case ConnectionAdmission.claim_tenant_slot(entry.tenant_id) do
      :ok ->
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
    end
  end

  # ── Routing (contracts/ingress_behavior.md) ──────────────────────────

  defp resolve_route(parsed, pinned_entry, client_ip) do
    if connect_method?(parsed.method) do
      {:refuse, 405, :connect_refused,
       "CONNECT refused on reverse listener (client=#{client_ip} " <>
         "target=#{inspect(parsed.path)}) — never tunneled"}
    else
      route_by_host(parsed, pinned_entry, client_ip)
    end
  end

  defp route_by_host(parsed, pinned_entry, client_ip) do
    host = strip_port(parsed.host)

    case SiteCache.match(host) do
      {:ok, host_site} ->
        if pinned_entry != nil and host_site.site_id != pinned_entry.site_id do
          {:refuse, 421, :sni_host_mismatch,
           "SNI/Host cross-site mismatch (client=#{client_ip} " <>
             "sni_site=#{pinned_entry.hostname} host=#{host}) — FR-003"}
        else
          check_absolute_form(parsed, host_site, client_ip)
        end

      :no_match ->
        {:refuse, 421, :unknown_host, "unknown Host #{inspect(host)} (client=#{client_ip})"}
    end
  end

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
           "(client=#{client_ip} matched_site=#{host_site.hostname}) — not an open proxy"}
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
    tenant_settings = ReactiveProxy.SettingsCache.get_settings(entry.tenant_id)

    args = %{
      tenant_id: entry.tenant_id,
      tenant_flags: %{
        body_inspection_required: Map.get(tenant_settings, :body_inspection_required, false),
        body_inspect_max_bytes: Map.get(tenant_settings, :body_inspect_max_bytes, 1_048_576)
      },
      # The reverse path always streams: the upstream is fixed by site
      # config, so the tenant's forward-proxy outbound-protocol policy
      # can't produce a :protocol_mismatch legacy fallback here.
      allowed_outbound_protocols: [:http1, :https1, :h2, :h2c],
      inbound_protocol: if(codec == :h2, do: :http2, else: :http1),
      transport: meta.transport
    }

    case PathSelector.decide(args) do
      {:streaming, decision} ->
        ctx = %{
          decision: {:streaming, decision},
          tenant_id: entry.tenant_id,
          tenant_settings: tenant_settings,
          client_ip: client_ip,
          upstream_scheme: entry.upstream.scheme,
          auth_info: %{
            method: :reverse_site,
            ip: client_ip,
            tenant_id: entry.tenant_id,
            inbound_connection_id: inbound_id
          },
          inbound_connection_id: inbound_id,
          reverse: %{
            site_id: entry.site_id,
            fixed_upstream: entry.upstream,
            host_header_policy: entry.host_header_policy,
            forward_headers: entry.forward_headers,
            client_ip: client_ip
          }
        }

        case Forwarder.handle_connection(socket, ctx, dispatch_opts) do
          :hijacked ->
            # WS relay (or h2c holder) owns the socket now — closing it here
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

      {:legacy, reason} ->
        # Unreachable with the allowed_outbound_protocols above — defensive:
        # there is no legacy reverse path, refuse rather than misroute.
        refuse(
          socket,
          500,
          "path selector returned :legacy (#{inspect(reason)}) on the reverse " <>
            "ingress (tenant=#{entry.tenant_id} site=#{entry.site_id})",
          reason: :path_selector_legacy,
          entry: entry
        )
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
        target_host: entry.upstream.host,
        target_port: entry.upstream.port,
        tenant_id: entry.tenant_id,
        auth_method: "reverse_site"
      }
      |> maybe_put(:sni_hostname, meta[:sni_hostname])
      |> maybe_put(:alpn_protocol, meta[:alpn_protocol])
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
          {:complete, parsed, _rest} ->
            {:ok, parsed, buffer}

          {:incomplete, parser} ->
            if byte_size(buffer) > @max_head_bytes do
              {:error, :head_too_large}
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
    ProxyHelpers.close_socket(socket)
  end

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
  # site match (405 on a pinned TLS connection, 503 quota, 500) carry
  # tenant_id + site_id and land in that tenant's `front_door_refusals`;
  # pre-resolution ones (421 unknown Host, a malformed head) carry neither
  # and land in the installation-global snapshot. Claiming a tenant for a
  # request that never resolved to one would be a fabricated attribution.
  defp emit_refused(status, opts) do
    metadata =
      %{status: status, reason: Keyword.get(opts, :reason, :unspecified)}
      |> put_entry_attribution(Keyword.get(opts, :entry))

    :telemetry.execute([:reactive_proxy, :reverse_proxy, :refused], %{count: 1}, metadata)
    :ok
  rescue
    _ -> :ok
  end

  defp put_entry_attribution(metadata, %{tenant_id: tenant_id, site_id: site_id}),
    do: Map.merge(metadata, %{tenant_id: tenant_id, site_id: site_id})

  defp put_entry_attribution(metadata, _), do: metadata

  defp reason_phrase(400), do: "Bad Request"
  defp reason_phrase(405), do: "Method Not Allowed"
  defp reason_phrase(421), do: "Misdirected Request"
  defp reason_phrase(431), do: "Request Header Fields Too Large"
  defp reason_phrase(500), do: "Internal Server Error"
  defp reason_phrase(503), do: "Service Unavailable"
  defp reason_phrase(_), do: "Error"
end
