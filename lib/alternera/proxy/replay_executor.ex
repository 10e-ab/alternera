defmodule Alternera.Proxy.ReplayExecutor do
  @moduledoc """
  Sends a (possibly edited) copy of a recorded HTTP exchange, in one of two
  modes:

    * `:proxy` (default) — loops the request back through the local proxy, so
      it is authenticated, pipeline/mock/spy-processed, and (optionally) recorded
      like any other client request. Tenant attribution and the
      record-or-not decision ride in a single-use `Proxy-Authorization:
      Internal <token>` minted by `Alternera.Proxy.InternalAuth` — NOT in
      loopback IP auth (which would attribute to whatever tenant owns
      `127.0.0.1`, not the exchange's tenant). The token is presented via
      Mint's `:proxy_headers` so it rides the `CONNECT` for https and is
      merged into the absolute-form request for http; the proxy consumes it
      and never forwards it upstream.

    * `:direct` — sends straight to the target upstream, bypassing the proxy
      entirely (no rules, mocks, spies, or recording). A Postman-style raw
      send for comparing the proxied path against the origin. A reverse
      site's exchange records the public URL, and that name leads back to the
      proxy, so it goes to the site's own upstream (`site_origin/3`).

  A replay of a reverse site's exchange (`:direction` `:reverse`) in `:proxy`
  mode goes back in by that door: it dials the reverse listener on loopback
  for the URL's scheme (`:reverse`, the route), an ordinary client of the
  site, with the URL's host as SNI and `Host`. Through the forward door the
  site's pipelines would run as forward traffic, and its public name need not
  resolve from here. That door takes no `InternalAuth` token: the tenant is
  the site's, the trace rides a `traceparent`, and the tenant's recording
  decides, so `:record_exchange` does not apply. The URL's host, and any
  `Host` row, must therefore name a site of the replaying tenant
  (`site_origin/3`): another
  tenant's site, or any other name, is refused.

  Uses Mint directly (not Req) so the request is as faithful as the recording
  allows:

    * `case_sensitive_headers: true` preserves header-name casing exactly
      (Req force-lowercases — unacceptable here).
    * Recorded `Host`/`User-Agent` ride through untouched (Mint only fills
      them when absent); `Content-Length` is recomputed from the actual body.
    * The replay matches the original inbound protocol — an HTTP/1.1 exchange
      replays over HTTP/1.1, an HTTP/2 exchange over HTTP/2 (HPACK lowercases
      header names by spec, so casing preservation is an HTTP/1 concern).

  TLS verification: `:proxy` mode uses `verify_none` (the proxy presents a
  forged MITM leaf that can never verify). `:direct` mode verifies via the
  tenant's `Alternera.SSL.CertificateVerifier.get_ssl_options/2`
  (default `:verify_peer`), falling back to `verify_none` — with a logged
  warning — only when those options are unavailable, and runs
  `SsrfProtection.resolve_connection/3` and dials the addresses it checked.
  """

  require Logger

  alias Alternera.HeaderUtils
  alias Alternera.Plugin.Body
  alias Alternera.Proxy.ForwardCall
  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.Proxy.InternalAuth
  alias Alternera.Proxy.ResponseBodyLimit
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.TraceContext
  alias Alternera.SSL.CertificateVerifier
  alias Alternera.SsrfProtection

  @proxy_host "127.0.0.1"
  # Generous default — replays can hit slow upstreams, and the user can abort
  # from the modal at any time (the LiveComponent cancels the async task).
  @default_timeout 120_000
  # As many as the HTTP/2 client takes ahead of the final head.
  @max_interim_responses 8

  # Known HTTP methods (RFC 9110 + RFC 5789).
  @known_methods ~w(GET HEAD POST PUT DELETE OPTIONS TRACE PATCH)

  # Headers Mint/the transport must own: framing and proxy-control headers.
  # `host` and `user-agent` are intentionally NOT here — recorded values are
  # preserved. `content-length` is dropped so Mint recomputes it for the
  # (possibly edited) body. `proxy-authorization` is stripped so an edited
  # header can't collide with the internal token Mint sends via proxy_headers.
  @stripped_headers ~w(content-length transfer-encoding connection proxy-connection proxy-authorization keep-alive upgrade)

  @doc "HTTP methods selectable in the Replay form."
  def known_methods, do: @known_methods

  @doc """
  Replays a request.

  `attrs` is a map with:
  - `:method` - HTTP method string ("GET", "POST", ...)
  - `:url` - absolute URL (http or https)
  - `:headers` - list of `{name, value}` tuples (casing + order preserved)
  - `:body` - binary or nil
  - `:client_protocol` - original inbound protocol ("HTTP/1.1", "HTTP/2", ...)
  - `:mode` - `:proxy` (default) or `:direct`
  - `:direction` - the exchange's: `:reverse` in `:proxy` mode goes in by the
    reverse door, anything else by the forward door; `:reverse` in `:direct`
    mode goes to the upstream of the tenant's site for the URL's host, if any
  - `:tenant_id` - REQUIRED in `:proxy` mode; the tenant the replay is
    attributed to (and whose rules/mocks apply)
  - `:trace_id` - `:proxy` mode only; the trace the replay is recorded in
    (`Proxy.TraceContext`), shared with a token fetch it needed.
  - `:environment` - `:proxy` mode only; `{:chosen, id | nil}`, the
    environment the replay runs in (none for nil), whatever sign-in would
    resolve. Through the reverse door the site's environment decides.
  - `:request_draft` (a request's id), `:open_draft` (a `Pipeline` with its
    unsaved edits, `Editing.UnsavedPipeline`), `:draft_call` (what a token's
    call ran, `DraftCall.again/1`) or `:in_app` - `:proxy` mode only; the request is served in this process's app (`Proxy.ForwardCall`),
    with the drafts in place of their pipelines, and needs no listener. Any
    door then takes `:environment`.
  - `:secret_token` - with one of those three only; the token the request's
    secret references are stamped with (`Pipelines.PreparedRequest`), so
    they resolve where the proxy writes the request upstream
  - `:record_exchange` - `:proxy` mode only; persist the replay as a new
    exchange (default `true`)

  Returns `{:ok, %{status: integer, headers: [{name, value}], body: binary,
  time_us: integer}}` or `{:error, message}`.
  """
  def replay(attrs, opts \\ [])

  def replay(%{request_draft: request_id} = attrs, opts) when is_binary(request_id),
    do: in_process(attrs, request_id, opts)

  def replay(%{open_draft: %{id: _}} = attrs, opts), do: in_process(attrs, nil, opts)
  def replay(%{draft_call: %{}} = attrs, opts), do: in_process(attrs, nil, opts)
  def replay(%{in_app: true} = attrs, opts), do: in_process(attrs, nil, opts)

  def replay(attrs, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    # The response body is read up to this size (`ResponseBodyLimit`).
    max_body_bytes = Keyword.get(opts, :max_body_bytes, ResponseBodyLimit.max_bytes())
    mode = route(attrs)
    uri = URI.parse(attrs.url || "")

    with :ok <- printable_target(uri),
         {:ok, site} <- site_origin(mode, attrs, uri),
         uri = dial_uri(uri, site),
         {:ok, scheme} <- scheme_atom(uri.scheme),
         {:ok, host} <- require_host(uri.host),
         {:ok, proxy_headers} <- proxy_headers_for(mode, attrs),
         {:ok, port} <- dial_port(mode, scheme, uri) do
      path = path_with_query(uri)
      protocols = protocols_for(client_protocol(attrs, site), scheme)

      headers =
        attrs.headers
        |> List.wrap()
        |> sanitize_headers(:http2 in protocols)
        |> site_host_header(site)

      headers = trace_headers(mode, headers, Map.get(attrs, :trace_id))
      body = normalize_body(attrs.body)

      start_time = System.monotonic_time(:microsecond)

      case run(
             mode,
             scheme,
             host,
             port,
             protocols,
             attrs.method,
             path,
             headers,
             body,
             proxy_headers,
             timeout,
             Map.get(attrs, :tenant_id),
             max_body_bytes
           ) do
        {:ok, result} ->
          {:ok, Map.put(result, :time_us, System.monotonic_time(:microsecond) - start_time)}

        {:error, message} ->
          {:error, message}
      end
    end
  end

  # Served in process (`ForwardCall`): which draft runs is an argument here,
  # never a header or token a client could send, and no listener is needed.
  defp in_process(attrs, request_id, opts) do
    uri = URI.parse(attrs.url || "")
    start_time = System.monotonic_time(:microsecond)

    with :ok <- draft_mode(attrs),
         {:ok, _scheme} <- scheme_atom(uri.scheme),
         {:ok, host} <- require_host(uri.host),
         {:ok, door} <- draft_door(attrs, host) do
      %{
        method: normalize_method(attrs.method),
        url: attrs.url,
        tenant_id: attrs.tenant_id,
        headers: attrs.headers |> List.wrap() |> sanitize_headers(true),
        body: normalize_body(attrs.body) || "",
        timeout_ms: Keyword.get(opts, :timeout, @default_timeout),
        trace_id: Map.get(attrs, :trace_id),
        record_exchange: Map.get(attrs, :record_exchange, true),
        environment: Map.get(attrs, :environment),
        secret_token: Map.get(attrs, :secret_token),
        depth: 0,
        in_app: true,
        door: door,
        request_draft: request_id,
        open_draft: Map.get(attrs, :open_draft),
        draft_call: Map.get(attrs, :draft_call)
      }
      |> ForwardCall.request(
        cap: Keyword.get(opts, :max_body_bytes, ResponseBodyLimit.max_bytes())
      )
      |> draft_result(start_time)
    end
  end

  defp draft_mode(attrs) do
    if Map.get(attrs, :mode, :proxy) == :proxy,
      do: :ok,
      else: {:error, "Direct to upstream runs no pipeline, so no draft either"}
  end

  defp draft_door(attrs, host) do
    tenant_id = attrs.tenant_id

    case {to_string(Map.get(attrs, :direction)), SiteCache.match(host)} do
      {"reverse", {:ok, %{tenant_id: ^tenant_id} = site}} ->
        {:ok, {:site, site}}

      {"reverse", :no_match} ->
        if reverse_listener?(),
          do: {:error, "#{host} is not a reverse site of this tenant"},
          else: {:ok, :no_site}

      {"reverse", {:ok, _another_tenants}} ->
        Logger.warning("[ReplayExecutor] refused a draft's request to #{host}: not the tenant's")
        {:error, "#{host} is not a reverse site of this tenant"}

      _forward ->
        {:ok, :forward}
    end
  end

  @doc "Whether this node listens at the door requests of `direction` come in by."
  @spec listening?(:forward | :reverse | nil) :: boolean()
  def listening?(:reverse), do: reverse_listener?()
  def listening?(_forward), do: Process.whereis(HttpProxyServer) != nil

  defp reverse_listener?,
    do: :alternera |> Application.get_env(:reverse_proxy, []) |> Keyword.get(:enabled, false)

  defp draft_result({:ok, response}, start_time) do
    body = Body.wrap(response.body)
    bytes = Body.read(body)
    Body.release(body)

    {:ok,
     %{
       status: response.status,
       headers: response.headers,
       body: bytes,
       time_us: System.monotonic_time(:microsecond) - start_time
     }}
  end

  defp draft_result({:error, type, message}, _start_time), do: {:error, "#{message} (#{type})"}

  defp draft_result({:error, type, message, _details}, _start_time),
    do: {:error, "#{message} (#{type})"}

  # The way in: what the caller asked for, and for `:proxy` the door the
  # exchange came through.
  defp route(attrs) do
    case {Map.get(attrs, :mode, :proxy), to_string(Map.get(attrs, :direction))} do
      {:proxy, "reverse"} -> :reverse
      {mode, _direction} -> mode
    end
  end

  # Direct to upstream for a reverse site's exchange. Its URL is the public
  # one, whose name leads back to the proxy, so the origin is the one the site
  # names. A host that is no site of this tenant's was edited to something
  # else, and is dialled as typed. The SSRF guard and TLS verification apply
  # to the upstream as to any direct send.
  defp site_origin(:direct, %{direction: direction} = attrs, uri)
       when direction in [:reverse, "reverse"] do
    tenant_id = Map.get(attrs, :tenant_id)

    case SiteCache.match(uri.host) do
      {:ok, %{tenant_id: ^tenant_id, upstream: nil}} ->
        Logger.warning("[ReplayExecutor] direct replay to answer-only site #{uri.host}")
        {:error, "This reverse site answers by itself: it has no upstream to send to"}

      {:ok, %{tenant_id: ^tenant_id} = site} ->
        # The dial takes the upstream's scheme: the URL's is checked here.
        with {:ok, scheme} <- scheme_atom(uri.scheme) do
          {:ok, Map.put(site, :public, %{scheme: scheme, host: uri.host, port: uri.port})}
        end

      _no_site_of_this_tenant ->
        {:ok, nil}
    end
  end

  # Through the reverse door the host picks the site, and with it the tenant
  # the request runs and is recorded in, from the loopback address. Only a
  # site of the replaying tenant's may be reached that way: any other host
  # (another tenant's site, an edited name, none) is refused rather than
  # sent where no SSRF guard, `InternalAuth` token or self-loop guard
  # stands in for the forward door's. The plain listener routes by the
  # `Host` row, which the user's headers keep, so every `Host` row must name
  # a site of the tenant's too.
  defp site_origin(:reverse, attrs, uri) do
    tenant_id = Map.get(attrs, :tenant_id)

    host_rows =
      for {name, value} <- List.wrap(Map.get(attrs, :headers)),
          HeaderUtils.lower?(to_string(name), "host"),
          do: URI.parse("//" <> String.trim(to_string(value))).host

    case Enum.find([uri.host | host_rows], :none, &(not tenant_site?(&1, tenant_id))) do
      :none ->
        {:ok, nil}

      foreign ->
        Logger.warning(
          "[ReplayExecutor] refused a reverse-door replay to #{inspect(foreign)}: " <>
            "no reverse site of tenant #{inspect(tenant_id)} has that name"
        )

        {:error,
         "#{foreign || "This URL"} is not a reverse site of this tenant, so it cannot be " <>
           "replayed at the reverse door"}
    end
  end

  defp site_origin(_mode, _attrs, _uri), do: {:ok, nil}

  defp tenant_site?(host, tenant_id) when is_binary(host) and is_binary(tenant_id) do
    match?({:ok, %{tenant_id: ^tenant_id}}, SiteCache.match(host))
  end

  defp tenant_site?(_host, _tenant_id), do: false

  defp dial_uri(uri, nil), do: uri

  defp dial_uri(uri, %{upstream: upstream}) do
    %{uri | scheme: Atom.to_string(upstream.scheme), host: upstream.host, port: upstream.port}
  end

  # What the client spoke to the proxy says nothing of what the upstream
  # speaks, and over HTTP/2 `Host` would be lost to the dialled `:authority`.
  defp client_protocol(attrs, nil), do: Map.get(attrs, :client_protocol)
  defp client_protocol(_attrs, _site), do: "HTTP/1.1"

  # The site's policy, as `H1PoolForwarder` applies it to live traffic:
  # `:rewrite` names the upstream, `:preserve` keeps the row the user sent,
  # the public name when they sent none.
  defp site_host_header(headers, nil), do: headers

  defp site_host_header(headers, %{host_header_policy: :rewrite} = site) do
    kept = Enum.reject(headers, &host_header?/1)
    [{"Host", H1PoolForwarder.reverse_host_value(site.upstream)} | kept]
  end

  defp site_host_header(headers, %{public: public}) do
    if Enum.any?(headers, &host_header?/1) do
      headers
    else
      [{"Host", H1PoolForwarder.reverse_host_value(public)} | headers]
    end
  end

  defp host_header?({name, _value}), do: HeaderUtils.lower?(name, "host")

  defp dial_port(:reverse, scheme, _uri) do
    config = Application.get_env(:alternera, :reverse_proxy, [])

    cond do
      not Keyword.get(config, :enabled, false) ->
        {:error, "Could not replay at the reverse site: its listener is off"}

      scheme == :https ->
        {:ok, Keyword.fetch!(config, :tls_port)}

      true ->
        {:ok, Keyword.fetch!(config, :http_port)}
    end
  end

  defp dial_port(_mode, _scheme, uri), do: {:ok, uri.port || URI.default_port(uri.scheme)}

  # The reverse door has no token to carry the trace, and takes the client's
  # `traceparent` instead.
  defp trace_headers(:reverse, headers, trace_id) when is_binary(trace_id) do
    case TraceContext.traceparent(trace_id, Uniq.UUID.uuid7(), 1) do
      {:ok, value} ->
        kept = Enum.reject(headers, fn {name, _} -> HeaderUtils.lower?(name, "traceparent") end)
        [{"traceparent", value} | kept]

      :error ->
        Logger.warning("[ReplayExecutor] replay trace #{trace_id} has no valid traceparent")
        headers
    end
  end

  defp trace_headers(_mode, headers, _trace_id), do: headers

  # `:proxy` mode mints a single-use token bound to the tenant + record
  # preference, sent to the proxy via Mint's `:proxy_headers`. `:direct` mode
  # talks to the upstream with no token.
  defp proxy_headers_for(:direct, _attrs), do: {:ok, []}
  defp proxy_headers_for(:reverse, _attrs), do: {:ok, []}

  defp proxy_headers_for(:proxy, attrs) do
    case Map.get(attrs, :tenant_id) do
      tenant_id when is_binary(tenant_id) and tenant_id != "" ->
        token =
          InternalAuth.issue(
            tenant_id,
            [
              record_exchange: Map.get(attrs, :record_exchange, true),
              # The trace the replay is recorded in, shared with the token
              # fetch it needed (`Proxy.TraceContext`).
              trace_id: Map.get(attrs, :trace_id)
            ] ++ chosen_environment(attrs)
          )

        {:ok, [{"proxy-authorization", "Internal " <> token}]}

      _ ->
        {:error, "Replaying through the proxy needs a tenant"}
    end
  end

  defp chosen_environment(%{environment: {:chosen, id}}), do: [environment: id]
  defp chosen_environment(_attrs), do: []

  defp run(
         mode,
         scheme,
         host,
         port,
         protocols,
         method,
         path,
         headers,
         body,
         proxy_headers,
         timeout,
         tenant_id,
         max_body_bytes
       ) do
    with {:ok, targets} <- direct_dial_targets(mode, host, port),
         {:ok, connect_opts} <-
           connect_opts(mode, scheme, protocols, proxy_headers, timeout, tenant_id, host) do
      do_connect_and_run(
        mode,
        scheme,
        targets,
        port,
        connect_opts,
        method,
        path,
        headers,
        body,
        timeout,
        max_body_bytes
      )
    end
  end

  # SECURITY (SSRF): `:direct` replay dials the user-supplied URL straight from
  # the Phoenix host, with no rules/mocks/recording. Unlike every other outbound
  # path it skipped `SsrfProtection`, so any monitor user could point it at an
  # internal/link-local/metadata address. Validate before connecting, and
  # connect to the addresses that were validated: Mint looking the name up
  # again could get a different answer. `:proxy` mode rides the proxy, which
  # runs its own SSRF checks, so the name goes to Mint as it is.
  defp direct_dial_targets(:proxy, host, _port), do: {:ok, [host]}
  defp direct_dial_targets(:reverse, _host, _port), do: {:ok, [@proxy_host]}

  defp direct_dial_targets(:direct, host, port) do
    ssrf_allowlist = SsrfProtection.allowlist()

    case SsrfProtection.resolve_connection(host, port, allowlist: ssrf_allowlist) do
      {:ok, targets} ->
        {:ok, targets}

      {:error, reason} ->
        Logger.warning(
          "[ReplayExecutor] SSRF-blocked direct replay to #{host}:#{port}: #{inspect(reason)}"
        )

        {:error, "Destination not permitted"}
    end
  end

  defp do_connect_and_run(
         mode,
         scheme,
         targets,
         port,
         connect_opts,
         method,
         path,
         headers,
         body,
         timeout,
         max_body_bytes
       ) do
    # Mint bounds each connect itself, so the walk over the addresses
    # carries no budget of its own.
    connect = fn target, _left ->
      Mint.HTTP.connect(scheme, mint_address(target), port, connect_opts)
    end

    case SsrfProtection.dial(targets, :infinity, connect) do
      {:ok, conn} ->
        try do
          send_and_receive(
            conn,
            normalize_method(method),
            path,
            headers,
            body,
            timeout,
            max_body_bytes
          )
        after
          # best-effort close; ignore result
          safe_close(conn)
        end

      {:error, reason} ->
        {:error, unreachable_message(mode, format_reason(reason))}
    end
  end

  # An allowlisted host comes back from the guard as the charlist
  # `:gen_tcp` takes; Mint takes a string or an address.
  defp mint_address(target) when is_list(target), do: List.to_string(target)
  defp mint_address(target), do: target

  defp unreachable_message(:proxy, reason), do: "Could not reach proxy: #{reason}"
  defp unreachable_message(:reverse, reason), do: "Could not reach the reverse site: #{reason}"
  defp unreachable_message(:direct, reason), do: "Could not reach upstream: #{reason}"

  defp connect_opts(mode, scheme, protocols, proxy_headers, timeout, tenant_id, host) do
    base = [
      case_sensitive_headers: true,
      skip_target_validation: true,
      protocols: protocols,
      mode: :passive
    ]

    base =
      case mode do
        :proxy ->
          base ++
            [
              proxy: {:http, @proxy_host, HttpProxyServer.bound_port(), [timeout: timeout]},
              proxy_headers: proxy_headers
            ]

        # The dial goes to an address; the name is what Mint uses for SNI,
        # certificate verification and the `Host` header.
        _direct_or_reverse ->
          base ++ [hostname: host]
      end

    # `transport_opts` here apply to the inner/target connection. For http the
    # transport is plain TCP and passing TLS-only options to :gen_tcp would
    # error — so add them only for https.
    if scheme == :https do
      case tls_transport_opts(mode, tenant_id, host) do
        {:ok, tls_opts} -> {:ok, Keyword.put(base, :transport_opts, tls_opts)}
        {:error, _} = err -> err
      end
    else
      {:ok, base}
    end
  end

  # `:proxy` mode terminates the inner TLS at the proxy's forged leaf, so peer
  # verification can't succeed — skip it. `:direct` mode hits the REAL origin, so
  # match the proxy's normal upstream posture (per-tenant verification via
  # `CertificateVerifier`, defaulting to `:verify_peer`) instead of blindly
  # accepting any certificate, which would make a direct-vs-proxy comparison
  # meaningless and mask a bad/forged origin cert.
  defp tls_transport_opts(:proxy, _tenant_id, _host), do: {:ok, [verify: :verify_none]}

  # The reverse door on loopback: a site's certificate names its public host.
  defp tls_transport_opts(:reverse, _tenant_id, _host), do: {:ok, [verify: :verify_none]}

  # SECURITY (fail-closed TLS): an unresolvable TLS policy must REFUSE the
  # replay, never silently downgrade to `verify_none` — that would disable
  # peer verification of the real origin for the whole replay, not just
  # client-certificate presentation. Same doctrine as
  # `WebSocketUpgrade.tenant_tls_opts/2` and `H1Connection.connect_tls/6`;
  # this path is reachable with `{:client_identity_unavailable, _}` since
  # feature 028 (a poisoned/undecryptable client identity).
  defp tls_transport_opts(:direct, tenant_id, host) do
    case CertificateVerifier.get_ssl_options(tenant_id, host) do
      {:ok, ssl_opts} ->
        {:ok, ssl_opts}

      {:error, reason} ->
        Logger.error(
          "[ReplayExecutor] refusing direct replay to #{host}: TLS verification " <>
            "options unavailable (#{inspect(reason)}) — refusing rather than " <>
            "downgrading to verify_none"
        )

        {:error, "Upstream TLS verification options unavailable; replay refused"}
    end
  end

  defp send_and_receive(conn, method, path, headers, body, timeout, max_body_bytes) do
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        deadline = System.monotonic_time(:millisecond) + timeout
        acc = ResponseBodyLimit.new(%{status: nil, headers: [], interim: 0}, max_body_bytes)
        recv_loop(conn, ref, deadline, acc)

      {:error, _conn, reason} ->
        {:error, "Request rejected: #{format_reason(reason)}"}
    end
  end

  defp recv_loop(conn, ref, deadline, acc) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    if timeout == 0 do
      {:error, "Request timed out"}
    else
      case Mint.HTTP.recv(conn, 0, timeout) do
        {:ok, conn, responses} ->
          case apply_responses(responses, ref, acc) do
            {:done, acc} -> {:ok, finalize(acc)}
            {:cont, acc} -> recv_loop(conn, ref, deadline, acc)
            {:error, message} -> {:error, message}
          end

        {:error, _conn, %Mint.TransportError{reason: :timeout}, _responses} ->
          {:error, "Request timed out"}

        {:error, _conn, reason, _responses} ->
          {:error, "Connection error: #{format_reason(reason)}"}
      end
    end
  end

  defp apply_responses([], _ref, acc), do: {:cont, acc}

  defp apply_responses([resp | rest], ref, acc) do
    case resp do
      {:status, ^ref, status} ->
        apply_responses(rest, ref, %{acc | status: status})

      # An interim response (100, 103) is not the answer: its headers are
      # dropped, and only so many are read, since each may be as large as a
      # head can be and nothing else bounds their number.
      {:headers, ^ref, _headers} when acc.status in 100..199 ->
        with {:ok, acc} <- interim(acc), do: apply_responses(rest, ref, acc)

      {:headers, ^ref, headers} ->
        apply_responses(rest, ref, %{acc | headers: acc.headers ++ headers})

      {:data, ^ref, data} ->
        # A body past the limit ends the replay here; `do_connect_and_run/11`
        # closes the connection, so the rest is never read.
        case ResponseBodyLimit.append(acc, data) do
          {:ok, acc} ->
            apply_responses(rest, ref, acc)

          {:error, too_large} ->
            {:error, "Upstream error: #{ResponseBodyLimit.format(too_large)}"}
        end

      {:done, ^ref} ->
        {:done, acc}

      {:error, ^ref, reason} ->
        {:error, "Upstream error: #{format_reason(reason)}"}

      _other ->
        # responses for other refs (shouldn't happen on a fresh conn)
        apply_responses(rest, ref, acc)
    end
  end

  defp interim(%{interim: read} = acc) when read < @max_interim_responses,
    do: {:ok, %{acc | interim: read + 1}}

  defp interim(_acc), do: {:error, "Upstream error: too many interim responses"}

  defp finalize(acc) do
    %{
      status: acc.status,
      headers: acc.headers,
      body: IO.iodata_to_binary(acc.body)
    }
  end

  defp safe_close(conn) do
    Mint.HTTP.close(conn)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp scheme_atom("http"), do: {:ok, :http}
  defp scheme_atom("https"), do: {:ok, :https}
  defp scheme_atom(_), do: {:error, "URL must start with http:// or https://"}

  defp require_host(host) when is_binary(host) and host != "", do: {:ok, host}
  defp require_host(_), do: {:error, "URL is missing a host"}

  # A line break in the path would end the request line, and what follows be
  # read as headers, a `Host` of another tenant's site among them. The HTTP
  # client refuses one too; this does not rest on it.
  defp printable_target(%URI{path: path, query: query}) do
    if "#{path}#{query}" =~ ~r/[\x00-\x1f\x7f]/ do
      Logger.warning("Replay refused: the URL's path or query holds a control character")
      {:error, "The URL's path or query holds a line break or another control character."}
    else
      :ok
    end
  end

  defp path_with_query(%URI{path: path, query: query}) do
    base = path || "/"
    if query, do: base <> "?" <> query, else: base
  end

  defp normalize_method(method) do
    upcased = String.upcase(method || "GET")
    if upcased in @known_methods, do: upcased, else: "GET"
  end

  # Pick the ALPN offer to match the ORIGINAL inbound protocol as closely as
  # possible:
  #
  #   * H1 original → `[:http1]` only. We must NOT also offer h2: the proxy's
  #     MITM ALPN (or a direct origin) may *prefer* h2 and upgrade the replay
  #     onto the HTTP/2 path, which is a different code path than the one that
  #     served the original (e.g. it can hit rewrite_host `:missing_authority`
  #     that the H1 path doesn't). `[:http1]` never raises
  #     `:protocol_not_negotiated` — h1 is Mint's fallback when ALPN agrees on
  #     nothing.
  #   * H2 original → `[:http2, :http1]`. Prefer h2 (first in ALPN) but allow
  #     fallback to h1, so a peer that won't ALPN-select h2 doesn't raise
  #     `:protocol_not_negotiated` (offering h2-only did).
  #
  # Cleartext http is HTTP/1.1 only (no ALPN; the proxy absolute-form path and
  # typical origins don't do h2c here).
  defp protocols_for(client_protocol, :https) do
    if h2?(client_protocol), do: [:http2, :http1], else: [:http1]
  end

  defp protocols_for(_client_protocol, _scheme), do: [:http1]

  defp h2?(protocol) when is_binary(protocol) do
    String.contains?(protocol, "2")
  end

  defp h2?(_), do: false

  defp sanitize_headers(headers, http2?) do
    headers
    |> Enum.reject(fn {name, _value} -> stripped_header?(name, http2?) end)
    |> Enum.map(fn {name, value} -> {to_string(name), to_string(value)} end)
  end

  defp stripped_header?(name, http2?) do
    downcased = HeaderUtils.entering_name(to_string(name))

    # In HTTP/2 the host is carried by the :authority pseudo-header (Mint
    # sets it from the connection); a redundant "host" header is dropped.
    downcased in @stripped_headers or (http2? and downcased == "host")
  end

  defp normalize_body(nil), do: nil
  defp normalize_body(""), do: nil
  defp normalize_body(body) when is_binary(body), do: body

  defp format_reason(%{__struct__: mod} = error) do
    if function_exported?(mod, :message, 1) do
      Exception.message(error)
    else
      inspect(error)
    end
  rescue
    _ -> inspect(error)
  end

  defp format_reason(reason), do: inspect(reason)
end
