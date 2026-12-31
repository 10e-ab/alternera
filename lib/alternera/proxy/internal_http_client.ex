defmodule Alternera.Proxy.InternalHttpClient do
  @moduledoc """
  Sends an HTTP request from this node back through the local proxy, attributed
  to a tenant by a single-use `Proxy-Authorization: Internal <token>` minted by
  `Alternera.Proxy.InternalAuth`.

  Loopback IP auth would attribute the request to whoever owns `127.0.0.1`
  rather than the calling tenant, so the token is the only attribution
  mechanism. It rides Mint's `:proxy_headers`, which puts it on the `CONNECT`
  for https and merges it into the absolute-form request line for http; the
  proxy consumes it and never forwards it upstream.

  ## Why Mint and not Req

  `mode: :passive`. Mint 1.10.0 fixed a bug where target options leaked into
  the proxy connection in forward-proxy mode — and Finch had been relying on
  that leak to make its forward-proxy connections passive. Since 1.10.0 a
  plain-`http://` request through a proxy leaves the inner `Mint.HTTP1`
  connection in `:active` mode, and Finch's first `recv/3` raises

      ** (ArgumentError) can't use recv/3 to synchronously receive data when
         the mode is :active

  `Finch.HTTP1.Pool.handle_checkout/4` only calls `set_mode(:passive)` on a
  *reused* connection, so every freshly-dialed proxy connection fails. Dialing
  with Mint directly and setting the mode ourselves sidesteps it entirely.

  ## TLS

  The inner TLS of an https request terminates at the proxy's forged MITM leaf,
  which can never verify against public roots, so `verify: :verify_none` is set
  for the inner connection. That is only safe because the proxy FORCES
  interception of internal traffic (`Connect.should_intercept_connect?/3`
  returns true for `method: "internal"` regardless of the tenant's
  `ignored_hosts`/`record_selected` config), so such a request can never fall
  through to a raw passthrough tunnel where `verify_none` would apply to the
  real upstream and expose injected credentials. The real upstream certificate
  is verified on the proxy→upstream leg per the tenant's
  `ssl_verification_mode`. TLS-only options would error on a plain-TCP
  transport, so they are added only for https.
  """

  alias Alternera.Proxy.HttpProxyServer
  alias Alternera.Proxy.InternalAuth
  alias Alternera.Proxy.ResponseBodyLimit

  @proxy_host "127.0.0.1"
  @default_timeout 30_000

  @type header :: {String.t(), String.t()}
  # How long an answer waits for what its exchange was redacted with.
  @redaction_timeout_ms 5_000

  @type response :: %{
          required(:status) => pos_integer(),
          required(:headers) => [header()],
          required(:body) => binary(),
          optional(:redaction) => {:ok, map()} | :unknown
        }
  @type error ::
          {:unreachable, term()}
          | {:request_rejected, term()}
          | {:response_failed, term()}
          | :timeout

  @doc """
  Sends `method` `url` through the local proxy.

  Options:

    * `:tenant_id` - REQUIRED. The tenant the request is attributed to.
    * `:record_exchange` - persist the request as an exchange (default `true`).
    * `:redact_credentials` - the request carries credentials; the recorded
      exchange has them redacted (default `false`). See
      `Alternera.Proxy.CredentialRedaction`.
    * `:trace_id` - the trace the recorded exchange joins
      (`Alternera.Proxy.TraceContext`); nil leaves it its own.
    * `:token_fetch` - the request is an auth profile's token fetch,
      `%{profile_id: _, environment_id: _}`; it rides the exchange's
      `auth_info` (see `Alternera.Proxy.InternalAuth`).
    * `:assistant_traffic` - the request is one of the assistant's own model
      calls (`Alternera.AssistantTraffic`), said by its token (default
      `false`).
    * `:timeout` - total deadline in ms for connect + response (default
      #{@default_timeout}).
    * `:max_body_bytes` - the response body is read up to this size; a longer
      one ends the request with `{:response_failed, {:body_too_large, _}}`
      (default `ResponseBodyLimit.max_bytes/0`).

    * `:redaction` - with true the answer also has `:redaction`: `{:ok,
      directives}`, what the pipelines of the request set, from which
      `DataRedactor.scope/2` makes the scope its exchange was recorded with,
      or `:unknown` when the proxy recorded none within
      #{@redaction_timeout_ms} ms.

  Returns `{:ok, %{status:, headers:, body:}}` or `{:error, reason}`. Use
  `format_error/1` for a human-readable, secret-free description.
  """
  @callback request(String.t(), String.t(), [header()], binary() | nil, keyword()) ::
              {:ok, response()} | {:error, error()}

  @doc "Sends a request and streams its answer: see `stream/7`."
  @callback stream(
              String.t(),
              String.t(),
              [header()],
              binary() | nil,
              acc,
              (pos_integer(), binary(), acc -> acc | {:halt, term()}),
              keyword()
            ) :: {:ok, pos_integer(), [header()], acc} | {:error, error()}
            when acc: term()

  @doc """
  Sends `method` `url` through the local proxy.

  Unit tests that care about request *shape* rather than transport may set
  `config :alternera, :internal_http_client, SomeModule` to substitute an
  implementation of this module's behaviour. The setting is global (not
  process-scoped) on purpose: `AuthTokenCache` refreshes run in a task under
  its GenServer, so a process-dictionary seam would be invisible there. It is
  unset in every non-test environment, so the real proxy dial below is always
  what runs in production. The proxy path itself is covered end-to-end by
  `system_test/probe_host_auth_test.exs`.
  """
  @spec request(String.t(), String.t(), [header()], binary() | nil, keyword()) ::
          {:ok, response()} | {:error, error()}
  def request(method, url, headers, body, opts \\ []) do
    case Application.get_env(:alternera, :internal_http_client) do
      nil -> send_through_proxy(method, url, headers, body, opts)
      module -> module.request(method, url, headers, body, opts)
    end
  end

  defp send_through_proxy(method, url, headers, body, opts) do
    if Keyword.get(opts, :redaction, false),
      do: send_and_ask(method, url, headers, body, opts),
      else: do_send_through_proxy(method, url, headers, body, opts)
  end

  # The exchange is recorded after its answer went out, so what its pipelines
  # redact comes a moment later, from the door's process. An alias, so that
  # one that comes too late reaches nobody.
  defp send_and_ask(method, url, headers, body, opts) do
    alias_ref = :erlang.alias()

    try do
      opts = Keyword.put(opts, :redaction_to, alias_ref)

      with {:ok, response} <- do_send_through_proxy(method, url, headers, body, opts),
           do: {:ok, Map.put(response, :redaction, await_redaction(alias_ref))}
    after
      :erlang.unalias(alias_ref)
      flush_redaction(alias_ref)
    end
  end

  defp await_redaction(alias_ref) do
    receive do
      {^alias_ref, directives} -> {:ok, directives}
    after
      @redaction_timeout_ms -> :unknown
    end
  end

  defp flush_redaction(alias_ref) do
    receive do
      {^alias_ref, _directives} -> flush_redaction(alias_ref)
    after
      0 -> :ok
    end
  end

  defp do_send_through_proxy(method, url, headers, body, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    max_body_bytes = Keyword.get(opts, :max_body_bytes, ResponseBodyLimit.max_bytes())
    uri = URI.parse(url)

    with {:ok, scheme} <- scheme_atom(uri.scheme),
         {:ok, host} <- require_host(uri.host),
         {:ok, proxy_headers} <- proxy_headers(opts) do
      port = uri.port || URI.default_port(uri.scheme)
      path = path_with_query(uri)
      connect_opts = connect_opts(scheme, proxy_headers, timeout)

      connect_and_run(
        scheme,
        host,
        port,
        connect_opts,
        normalize_method(method),
        path,
        headers,
        normalize_body(body),
        timeout,
        max_body_bytes
      )
    end
  end

  @doc """
  Sends `method` `url` through the local proxy as `request/5` does, and
  hands the response body to `handle` chunk by chunk as it arrives instead
  of collecting it: `handle.(status, chunk, acc)` returns the new `acc`.
  For a streamed answer, such as the assistant's model calls
  (`Alternera.Assistant.Agent.Sse`).

  Options: `:tenant_id` (required), `:record_exchange`,
  `:redact_credentials` and `:assistant_traffic` as for `request/5`;
  `:timeout`, the deadline in ms for the connection (default
  #{@default_timeout}); `:receive_timeout`, the longest wait in ms for the
  response head and for each next chunk of the body (default the
  `:timeout`).

  `handle` ends the call with `{:halt, reason}` in place of an accumulator:
  `{:error, {:response_failed, reason}}`.

  Returns `{:ok, status, headers, acc}` once the response ends, or
  `{:error, reason}` (see `format_error/1`).
  """
  @spec stream(
          String.t(),
          String.t(),
          [header()],
          binary() | nil,
          acc,
          (pos_integer(), binary(), acc -> acc | {:halt, term()}),
          keyword()
        ) :: {:ok, pos_integer(), [header()], acc} | {:error, error()}
        when acc: term()
  def stream(method, url, headers, body, acc, handle, opts \\ []) do
    # The same test seam as `request/5`.
    case Application.get_env(:alternera, :internal_http_client) do
      nil -> stream_through_proxy(method, url, headers, body, acc, handle, opts)
      module -> module.stream(method, url, headers, body, acc, handle, opts)
    end
  end

  defp stream_through_proxy(method, url, headers, body, acc, handle, opts) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)
    receive_timeout = Keyword.get(opts, :receive_timeout, timeout)
    uri = URI.parse(url)

    with {:ok, scheme} <- scheme_atom(uri.scheme),
         {:ok, host} <- require_host(uri.host),
         {:ok, proxy_headers} <- proxy_headers(opts) do
      port = uri.port || URI.default_port(uri.scheme)
      connect_opts = connect_opts(scheme, proxy_headers, timeout)

      case Mint.HTTP.connect(scheme, host, port, connect_opts) do
        {:ok, conn} ->
          try do
            with {:ok, conn} <- passive(conn),
                 {:ok, conn, ref} <-
                   send_request(
                     conn,
                     normalize_method(method),
                     path_with_query(uri),
                     headers,
                     normalize_body(body)
                   ) do
              state = %{status: nil, headers: [], acc: acc}
              stream_loop(conn, ref, receive_timeout, handle, state)
            end
          after
            safe_close(conn)
          end

        {:error, reason} ->
          {:error, {:unreachable, reason}}
      end
    end
  end

  defp passive(conn) do
    case Mint.HTTP.set_mode(conn, :passive) do
      {:ok, conn} -> {:ok, conn}
      {:error, reason} -> {:error, {:unreachable, reason}}
    end
  end

  defp send_request(conn, method, path, headers, body) do
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} -> {:ok, conn, ref}
      {:error, _conn, reason} -> {:error, {:request_rejected, reason}}
    end
  end

  defp stream_loop(conn, ref, receive_timeout, handle, state) do
    case Mint.HTTP.recv(conn, 0, receive_timeout) do
      {:ok, conn, responses} ->
        case stream_responses(responses, ref, handle, state) do
          {:done, state} -> {:ok, state.status, state.headers, state.acc}
          {:cont, state} -> stream_loop(conn, ref, receive_timeout, handle, state)
          {:error, reason} -> {:error, {:response_failed, reason}}
        end

      {:error, _conn, %Mint.TransportError{reason: :timeout}, _responses} ->
        {:error, :timeout}

      {:error, _conn, reason, _responses} ->
        {:error, {:response_failed, reason}}
    end
  end

  defp stream_responses([], _ref, _handle, state), do: {:cont, state}

  defp stream_responses([response | rest], ref, handle, state) do
    case response do
      {:status, ^ref, status} ->
        stream_responses(rest, ref, handle, %{state | status: status})

      # An interim response's headers are not the answer's.
      {:headers, ^ref, _headers} when state.status in 100..199 ->
        stream_responses(rest, ref, handle, state)

      {:headers, ^ref, headers} ->
        stream_responses(rest, ref, handle, %{state | headers: state.headers ++ headers})

      {:data, ^ref, data} ->
        case handle.(state.status, data, state.acc) do
          {:halt, reason} -> {:error, reason}
          acc -> stream_responses(rest, ref, handle, %{state | acc: acc})
        end

      {:done, ^ref} ->
        {:done, state}

      {:error, ^ref, reason} ->
        {:error, reason}

      _other ->
        stream_responses(rest, ref, handle, state)
    end
  end

  @doc """
  Renders an error from `request/5` as a human-readable string.

  Never contains secret or token material: only the transport-level reason is
  interpolated, never the request body or headers.
  """
  @spec format_error(error()) :: String.t()
  def format_error(:timeout), do: "Request timed out"
  def format_error({:unreachable, reason}), do: "Could not reach proxy: #{reason_text(reason)}"

  def format_error({:request_rejected, reason}),
    do: "Request rejected: #{reason_text(reason)}"

  def format_error({:response_failed, {:body_too_large, _max} = reason}),
    do: "Response refused: #{ResponseBodyLimit.format(reason)}"

  def format_error({:response_failed, reason}),
    do: "Connection error: #{reason_text(reason)}"

  def format_error(other), do: reason_text(other)

  ## ── connection ───────────────────────────────────────────────────────────

  # A single-use token bound to the tenant + record preference. Minted here so
  # every caller gets the same attribution semantics.
  defp proxy_headers(opts) do
    case Keyword.get(opts, :tenant_id) do
      tenant_id when is_binary(tenant_id) and tenant_id != "" ->
        token =
          InternalAuth.issue(tenant_id,
            record_exchange: Keyword.get(opts, :record_exchange, true),
            redact_credentials: Keyword.get(opts, :redact_credentials, false),
            trace_id: Keyword.get(opts, :trace_id),
            token_fetch: Keyword.get(opts, :token_fetch),
            redaction_to: Keyword.get(opts, :redaction_to),
            assistant_traffic: Keyword.get(opts, :assistant_traffic, false)
          )

        {:ok, [{"proxy-authorization", "Internal " <> token}]}

      _ ->
        {:error, {:request_rejected, :missing_tenant_id}}
    end
  end

  # `protocols: [:http1]` matches what this path has always negotiated (Finch
  # forced HTTP/1 too). Keeping it pinned means the proxy sees the same request
  # framing it saw before the move off Req.
  # `mode: :passive` MUST live in the proxy tuple's opts, not the top-level
  # ones. `Mint.HTTP.connect/4` splits them (`http.ex:485`) and
  # `UnsafeProxy.connect/2` builds the only real socket from `proxy_opts`
  # alone, discarding the target opts (`unsafe_proxy.ex:28`) — which is the
  # "target options leaked into the proxy connection" bug Mint 1.10.0 fixed.
  # `Mint.HTTP1` defaults mode to `:active` (`http1.ex:216`), so putting it in
  # the wrong bag silently yields an active conn and `recv/3` raises.
  #
  # An https target goes the other way: `Mint.TunnelProxy` reads the CONNECT
  # response with `receive` (`tunnel_proxy.ex`, `receive_response/3`), so the
  # proxy connection must stay active until the tunnel is up; a passive one
  # never delivers the `200` and every https request ends in
  # `{:proxy, :tunnel_timeout}`. There the target's own opts, which
  # `Negotiate.upgrade` builds the tunnelled connection from, carry
  # `mode: :passive`. Its wait for the `200` is `tunnel_timeout` (30 s unless
  # given), so the caller's timeout bounds it too.
  #
  # Public for its test only (`proxy_port` there is a stand-in proxy).
  @doc false
  @spec connect_opts(
          :http | :https,
          [{String.t(), String.t()}],
          pos_integer(),
          :inet.port_number(),
          String.t()
        ) ::
          keyword()
  def connect_opts(
        scheme,
        proxy_headers,
        timeout,
        proxy_port \\ HttpProxyServer.bound_port(),
        proxy_host \\ @proxy_host
      )

  # sobelow_skip ["Config.TLSVerify"]
  def connect_opts(:https, proxy_headers, timeout, proxy_port, proxy_host) do
    [
      protocols: [:http1],
      mode: :passive,
      # Deliberate: the tunnelled TLS leg ends at the proxy's forced
      # interception, never at the service (see "TLS" in the moduledoc).
      transport_opts: [verify: :verify_none],
      proxy: {:http, proxy_host, proxy_port, [timeout: timeout, tunnel_timeout: timeout]},
      proxy_headers: proxy_headers
    ]
  end

  def connect_opts(_scheme, proxy_headers, timeout, proxy_port, proxy_host) do
    [
      protocols: [:http1],
      proxy: {:http, proxy_host, proxy_port, [timeout: timeout, mode: :passive]},
      proxy_headers: proxy_headers
    ]
  end

  defp connect_and_run(
         scheme,
         host,
         port,
         connect_opts,
         method,
         path,
         headers,
         body,
         timeout,
         max_body_bytes
       ) do
    case Mint.HTTP.connect(scheme, host, port, connect_opts) do
      {:ok, conn} ->
        try do
          # Belt and braces: the connect opts above should already have made
          # this passive, but `set_mode/2` delegates through `UnsafeProxy` to
          # the inner conn (`unsafe_proxy.ex:138`) and is the only guarantee
          # that does not depend on which option bag Mint reads.
          case Mint.HTTP.set_mode(conn, :passive) do
            {:ok, conn} ->
              send_and_receive(conn, method, path, headers, body, timeout, max_body_bytes)

            {:error, reason} ->
              {:error, {:unreachable, reason}}
          end
        after
          safe_close(conn)
        end

      {:error, reason} ->
        {:error, {:unreachable, reason}}
    end
  end

  defp send_and_receive(conn, method, path, headers, body, timeout, max_body_bytes) do
    case Mint.HTTP.request(conn, method, path, headers, body) do
      {:ok, conn, ref} ->
        deadline = System.monotonic_time(:millisecond) + timeout
        acc = ResponseBodyLimit.new(%{status: nil, headers: []}, max_body_bytes)
        recv_loop(conn, ref, deadline, acc)

      {:error, _conn, reason} ->
        {:error, {:request_rejected, reason}}
    end
  end

  defp recv_loop(conn, ref, deadline, acc) do
    timeout = max(deadline - System.monotonic_time(:millisecond), 0)

    if timeout == 0 do
      {:error, :timeout}
    else
      case Mint.HTTP.recv(conn, 0, timeout) do
        {:ok, conn, responses} ->
          case apply_responses(responses, ref, acc) do
            {:done, acc} -> {:ok, finalize(acc)}
            {:cont, acc} -> recv_loop(conn, ref, deadline, acc)
            {:error, reason} -> {:error, {:response_failed, reason}}
          end

        {:error, _conn, %Mint.TransportError{reason: :timeout}, _responses} ->
          {:error, :timeout}

        {:error, _conn, reason, _responses} ->
          {:error, {:response_failed, reason}}
      end
    end
  end

  defp apply_responses([], _ref, acc), do: {:cont, acc}

  defp apply_responses([resp | rest], ref, acc) do
    case resp do
      {:status, ^ref, status} ->
        apply_responses(rest, ref, %{acc | status: status})

      {:headers, ^ref, headers} ->
        apply_responses(rest, ref, %{acc | headers: acc.headers ++ headers})

      {:data, ^ref, data} ->
        # A body past the limit ends the request here; `connect_and_run/10`
        # closes the connection, so the rest is never read.
        case ResponseBodyLimit.append(acc, data) do
          {:ok, acc} -> apply_responses(rest, ref, acc)
          {:error, _too_large} = error -> error
        end

      {:done, ^ref} ->
        {:done, acc}

      {:error, ^ref, reason} ->
        {:error, reason}

      _other ->
        # Responses for another ref: impossible on a fresh single-request conn.
        apply_responses(rest, ref, acc)
    end
  end

  defp finalize(acc) do
    %{status: acc.status, headers: acc.headers, body: IO.iodata_to_binary(acc.body)}
  end

  defp safe_close(conn) do
    Mint.HTTP.close(conn)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  ## ── request shaping ──────────────────────────────────────────────────────

  defp scheme_atom("http"), do: {:ok, :http}
  defp scheme_atom("https"), do: {:ok, :https}
  defp scheme_atom(_), do: {:error, {:request_rejected, :unsupported_scheme}}

  defp require_host(host) when is_binary(host) and host != "", do: {:ok, host}
  defp require_host(_), do: {:error, {:request_rejected, :missing_host}}

  defp path_with_query(%URI{path: path, query: nil}), do: path || "/"
  defp path_with_query(%URI{path: path, query: query}), do: "#{path || "/"}?#{query}"

  defp normalize_method(method) when is_atom(method),
    do: method |> Atom.to_string() |> String.upcase()

  defp normalize_method(method) when is_binary(method), do: String.upcase(method)

  defp normalize_body(nil), do: nil

  # NOT nil. Mint adds Content-Length for any binary body, including "", but
  # adds no framing at all for nil (http1.ex add_content_length_or_transfer_encoding/2).
  # Collapsing "" to nil sent a POST with neither Content-Length nor
  # Transfer-Encoding, which strict origins answer with 411 — Req had sent
  # Content-Length: 0 here.
  defp normalize_body(""), do: ""
  defp normalize_body(body) when is_binary(body), do: body

  defp reason_text(%{__struct__: mod} = error) do
    if function_exported?(mod, :message, 1) do
      Exception.message(error)
    else
      inspect(error)
    end
  rescue
    _ -> inspect(error)
  end

  defp reason_text(reason), do: inspect(reason)
end
