defmodule Alternera.Testing.Simulator.Connection do
  @moduledoc """
  One connection of a run to the proxy, one request on it at a time.

  A request goes in by the door its saved request came in by: the forward
  proxy, signed in with the run's own loopback login (`Proxy.InternalAuth`),
  or the reverse listener, for a site of the tenant's alone. It is sent over
  HTTP/1.1. The answer is read to its end and thrown away; the exchange the
  proxy records holds it.

  The process belongs to its sender and ends with it, and the socket with
  the process.
  """

  use GenServer

  require Logger

  alias Alternera.Compression
  alias Alternera.HeaderUtils
  alias Alternera.Pipelines.PreparedRequest
  alias Alternera.Proxy.InternalHttpClient
  alias Alternera.Proxy.Simulated
  alias Alternera.Proxy.SiteCache
  alias Alternera.Proxy.TraceContext
  alias Alternera.Testing.AuthHostMatcher
  alias Alternera.Testing.AuthTokenCache
  alias Alternera.Testing.Simulator.Counts
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Registry, as: Runs

  # The transport writes these, and the run its own trace.
  @dropped ~w(content-length transfer-encoding connection proxy-connection
              proxy-authorization keep-alive upgrade expect traceparent tracestate)

  # A socket idle for longer is opened anew rather than met as the proxy
  # closes it, which would lose the request.
  @reuse_ms 5_000

  @type target :: {:forward | :reverse, String.t() | nil, String.t() | nil, integer() | nil}

  @spec start_link(pid(), map()) :: GenServer.on_start()
  def start_link(sender, context), do: GenServer.start_link(__MODULE__, {sender, context})

  @doc "Sends one request of `row` at `at` (monotonic µs), then says `{:idle, pid, target}`."
  @spec send_request(pid(), map(), integer()) :: :ok
  def send_request(pid, row, at), do: GenServer.cast(pid, {:send, row, at})

  @doc "Where a row's requests go, before a pipeline moves them."
  @spec target(map()) :: target()
  def target(%{direction: direction, request: %{url: url}}), do: target(direction, URI.parse(url))

  defp target(direction, uri), do: {direction, uri.scheme, uri.host, uri.port}

  @impl true
  def init({sender, context}),
    do: {:ok, %{sender: sender, context: context, conn: nil, target: nil, used_at: 0}}

  @impl true
  def handle_cast({:send, row, at}, state) do
    state = run(row, at, state)
    send(state.sender, {:idle, self(), state.target || target(row)})
    {:noreply, state}
  end

  # A passive socket sends nothing by itself; a TLS one may say it closed.
  @impl true
  def handle_info(_message, state), do: {:noreply, state}

  defp run(row, at, state) do
    with {:ok, request, secret_token} <- prepared(row, state.context),
         {:ok, uri} <- uri(request.url),
         :ok <- own_site(row.direction, uri, request.headers, state.context.tenant_id),
         {:ok, request} <- authorized(row, request, state.context),
         {:ok, body} <- wire_body(request, secret_token),
         trace_id = Ecto.UUID.generate(),
         :ok <-
           Runs.expect(state.context.run_id, %{
             trace_id: trace_id,
             row: row.id,
             source: row[:source],
             secret_token: secret_token,
             door: state.context.door.node
           }) do
      sleep_until(at)

      transmit(
        row,
        at,
        uri,
        headers(request, secret_token, trace_id),
        %{request | body: body},
        state
      )
    else
      {:error, problem} ->
        count(state, row, [{:not_sent, 1}, {:failed, 1}, {{:problem, problem}, 1}])
        state
    end
  end

  # -- the request -----------------------------------------------------------

  defp prepared(%{compiled: nil, request: request}, _context), do: {:ok, request, nil}

  # The pipeline runs before the request exists, in a trace of its own: its
  # calls are calls of the run, and its steps are held to what the simulation
  # lets through.
  defp prepared(%{compiled: compiled, request: request} = row, context) do
    simulated = %Simulated{
      run_id: context.run_id,
      row: row.id,
      environment_id: context.environment_id
    }

    with {:ok, trace_id} <- led_to_trace(row, context),
         {:ok, prepared} <-
           PreparedRequest.run(request, compiled,
             tenant_id: context.tenant_id,
             environment_id: context.environment_id,
             trace_id: trace_id,
             simulated: simulated
           ) do
      {:ok, prepared.request, prepared.secret_token}
    else
      {:error, %{message: message}} -> {:error, message}
      {:error, message} -> {:error, message}
    end
  end

  # A trace of the run's for calls made for a request, not by it.
  defp led_to_trace(row, %{run_id: run_id}) do
    trace_id = Ecto.UUID.generate()

    with :ok <-
           Runs.expect(run_id, %{
             trace_id: trace_id,
             row: row.id,
             source: row[:source],
             led_to?: true
           }),
         do: {:ok, trace_id}
  end

  defp uri(url) do
    case URI.new(url) do
      {:ok, %URI{scheme: scheme, host: host} = uri}
      when scheme in ["http", "https"] and is_binary(host) and host != "" ->
        {:ok, uri}

      _other ->
        {:error, "The URL is not one a request can go to."}
    end
  end

  # The host picks the site, and with it the tenant, so another tenant's
  # site is out of reach, by the URL as by a Host header.
  defp own_site(:forward, _uri, _headers, _tenant_id), do: :ok

  defp own_site(:reverse, uri, headers, tenant_id) do
    hosts =
      for {name, value} <- headers,
          HeaderUtils.lower?(name, "host"),
          do: URI.parse("//" <> String.trim(value)).host

    if Enum.all?([uri.host | hosts], &own_site?(&1, tenant_id)),
      do: :ok,
      else: {:error, "The request's host is not a reverse site of this tenant."}
  end

  defp own_site?(host, tenant_id) when is_binary(host),
    do: match?({:ok, %{tenant_id: ^tenant_id}}, SiteCache.match(host))

  defp own_site?(_host, _tenant_id), do: false

  # A fresh token as Replay's Re-authorize takes one, fetched in a trace of
  # the run's own, so the run's rules answer the token service's call too.
  defp authorized(%{reauthorize?: false}, request, _context), do: {:ok, request}

  defp authorized(row, request, %{tenant_id: tenant_id, run_id: run_id} = context) do
    with {:ok, profile} <- AuthHostMatcher.match_url(tenant_id, request.url),
         {:ok, trace_id} <- led_to_trace(row, context),
         {:ok, headers} <-
           at_door(context, AuthTokenCache, :authorize, [
             request.headers,
             tenant_id,
             profile,
             context.environment_id,
             [trace_id: trace_id, scope: run_id]
           ]) do
      {:ok, %{request | headers: headers}}
    else
      :nomatch -> {:ok, request}
      {:error, detail} -> {:error, "No token: #{detail}"}
    end
  end

  # A token is fetched through the forward door, and kept for the run, on
  # the node that has one: a load node asks the run's node for it.
  defp at_door(%{door: %{node: door}}, module, function, args) when door == node(),
    do: apply(module, function, args)

  defp at_door(%{door: %{node: door}}, module, function, args) do
    :erpc.call(door, module, function, args, Limits.request_timeout_ms())
  catch
    kind, reason ->
      Logger.warning("[Simulator] #{door} did not answer: #{inspect({kind, reason})}")
      {:error, "the proxy node #{door} did not answer"}
  end

  # The body is kept decompressed; one that holds a secret's reference goes
  # out plain, for the proxy to fill in.
  defp wire_body(%{body: body}, secret_token) when body in [nil, ""] or is_binary(secret_token),
    do: {:ok, body}

  defp wire_body(%{body: body, headers: headers}, nil) do
    headers
    |> HeaderUtils.get_header_case_insensitive("content-encoding")
    |> Compression.normalize_encoding()
    |> case do
      "identity" ->
        {:ok, body}

      encoding ->
        with {:error, reason} <- Compression.compress(body, encoding) do
          Logger.warning("[Simulator] a body was not #{encoding}-compressed: #{inspect(reason)}")
          {:error, "The body cannot be compressed as #{encoding}."}
        end
    end
  end

  defp headers(%{headers: headers}, secret_token, trace_id) do
    dropped = if secret_token, do: ["content-encoding" | @dropped], else: @dropped
    {:ok, traceparent} = TraceContext.traceparent(trace_id, Ecto.UUID.generate(), 1)

    [
      {"traceparent", traceparent}
      | Enum.reject(headers, fn {name, _value} -> HeaderUtils.lower_in?(name, dropped) end)
    ]
  end

  # -- the wire --------------------------------------------------------------

  defp sleep_until(at) do
    ahead = at - System.monotonic_time(:microsecond)
    if ahead > 1000, do: Process.sleep(div(ahead, 1000))
  end

  defp transmit(row, at, uri, headers, request, state) do
    timeout = Limits.request_timeout_ms()

    case connected(row.direction, uri, timeout, state) do
      {:ok, state} ->
        started = System.monotonic_time(:microsecond)
        late = Counts.bucket(max(started - at, 0))
        count(state, row, [{:sent, 1}, {{:late, late}, 1}])

        {result, conn} = exchange(state.conn, request, path(uri), headers, timeout)
        took = System.monotonic_time(:microsecond) - started
        count(state, row, [{{:us, Counts.bucket(took)}, 1} | outcome(result)])
        %{state | conn: conn, used_at: System.monotonic_time(:millisecond)}

      {:error, problem, state} ->
        count(state, row, [{:not_sent, 1}, {:failed, 1}, {{:problem, problem}, 1}])
        state
    end
  end

  defp outcome({:ok, status}) when status >= 400, do: [{:failed, 1}, {{:status, status}, 1}]
  defp outcome({:ok, status}), do: [{:answered, 1}, {{:status, status}, 1}]
  defp outcome({:error, problem}), do: [{:failed, 1}, {{:problem, problem}, 1}]

  defp path(%URI{path: path, query: nil}), do: path || "/"
  defp path(%URI{path: path, query: query}), do: "#{path || "/"}?#{query}"

  defp connected(direction, uri, timeout, state) do
    target = target(direction, uri)
    fresh? = System.monotonic_time(:millisecond) - state.used_at < @reuse_ms

    if state.conn && state.target == target && fresh? && Mint.HTTP.open?(state.conn) do
      {:ok, state}
    else
      close(state.conn)
      state = %{state | conn: nil, target: target}

      with {:ok, conn} <- connect(target, timeout, state.context),
           {:ok, conn} <- Mint.HTTP.set_mode(conn, :passive) do
        {:ok, %{state | conn: conn}}
      else
        {:error, reason} ->
          Logger.warning("[Simulator] no connection to the proxy: #{inspect(reason)}")
          {:error, unconnected(reason), state}
      end
    end
  end

  defp connect({:forward, scheme, host, port}, timeout, %{token: token, door: door}) do
    login = [{"proxy-authorization", "Internal " <> token}]
    scheme = scheme(scheme)

    Mint.HTTP.connect(
      scheme,
      host,
      port,
      InternalHttpClient.connect_opts(scheme, login, timeout, door.forward_port, door.host)
    )
  end

  # The certificate names the site's public host, and the listener is the
  # run's node's own (`Simulator.Door`).
  # sobelow_skip ["Config.TLSVerify"]
  defp connect({:reverse, scheme, host, _port}, timeout, %{door: door}) do
    {scheme, port, tls} =
      if scheme == "https",
        do: {:https, door.reverse_tls_port, [verify: :verify_none]},
        else: {:http, door.reverse_http_port, []}

    Mint.HTTP.connect(scheme, door.host, port,
      protocols: [:http1],
      mode: :passive,
      hostname: host,
      transport_opts: [timeout: timeout] ++ tls
    )
  end

  defp scheme("https"), do: :https
  defp scheme("http"), do: :http

  defp exchange(conn, request, path, headers, timeout) do
    case Mint.HTTP.request(conn, request.method, path, headers, request.body) do
      {:ok, conn, ref} ->
        receive_answer(conn, ref, System.monotonic_time(:millisecond) + timeout, nil)

      {:error, conn, reason} ->
        close(conn)
        {{:error, problem(reason)}, nil}
    end
  end

  defp receive_answer(conn, ref, deadline, status) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Mint.HTTP.recv(conn, 0, left) do
      {:ok, conn, responses} ->
        status = Enum.find_value(responses, status, &status(&1, ref))

        cond do
          {:done, ref} in responses ->
            {{:ok, status}, conn}

          error = List.keyfind(responses, :error, 0) ->
            close(conn)
            {{:error, problem(elem(error, 2))}, nil}

          true ->
            receive_answer(conn, ref, deadline, status)
        end

      {:error, conn, reason, _responses} ->
        close(conn)
        {{:error, problem(reason)}, nil}
    end
  end

  # An interim response's status is followed by the answer's own.
  defp status({:status, ref, status}, ref) when status >= 200, do: status
  defp status(_response, _ref), do: nil

  # A fixed set of words: a reason may quote the request.
  defp problem(%Mint.TransportError{reason: :timeout}), do: "No answer in time."
  defp problem(%Mint.TransportError{}), do: "The connection was closed before the answer."
  defp problem(_reason), do: "The request or its answer was not valid HTTP."

  # The forward door opens an https tunnel for the run only where it sees the
  # requests in it, since the rules answer those (`Proxy.Connect`).
  defp unconnected(%Mint.HTTPError{reason: {:proxy, {:unexpected_status, _status}}}) do
    "The proxy cannot see into https requests to this host: " <>
      "that needs an active certificate authority in the tenant."
  end

  defp unconnected(_reason), do: "No connection to the proxy."

  defp close(nil), do: :ok

  defp close(conn) do
    _ = Mint.HTTP.close(conn)
    :ok
  end

  defp count(%{context: %{run_id: run_id}}, row, fields) do
    with %{} = head <- Runs.part(run_id, :head),
         do: Counts.add(run_id, Runs.second(head), :sent, row.id, fields)
  end
end
