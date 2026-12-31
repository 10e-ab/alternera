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
  alias Alternera.Testing.Simulator.Kept
  alias Alternera.Testing.Simulator.Limits
  alias Alternera.Testing.Simulator.Links
  alias Alternera.Testing.Simulator.Registry, as: Runs

  # The transport writes these, and the run its own trace.
  @dropped ~w(content-length transfer-encoding connection proxy-connection
              proxy-authorization keep-alive upgrade expect traceparent tracestate)

  # A socket idle for longer is opened anew rather than met as the proxy
  # closes it, which would lose the request.
  @reuse_ms 5_000
  # The most of an answer a pipeline's After is given to read. A larger one
  # is not read, and remembers nothing.
  @max_answer_bytes 1_048_576
  # A recorded answer's body is given to a script as JSON up to this size.
  @max_recorded_json_bytes 262_144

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
    link = link(row, at, state.context)
    declare(link, row, state.context)
    prepared = prepared(row, state.context, link)
    recalled(link, state.context)

    with {:ok, request, secret_token} <- prepared,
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
        {row, link, request},
        at,
        uri,
        headers(request, secret_token, trace_id),
        %{request | body: body},
        state
      )
    else
      # The request it depends on failed: one failure, not two.
      {:error, :skipped} ->
        finish(link, state.context, false)
        count(state, row, [{:skipped, 1}])
        state

      {:error, problem} ->
        finish(link, state.context, false)
        count(state, row, [{{:problem, problem}, 1} | not_sent()])
        state
    end
  end

  # -- requests that depend on each other (`Simulator.Links`) ------------------

  # A request a pipeline prepares has a place in the run: its copy, its kept
  # row and when it is due. One of a recorded window whose pipeline runs on
  # the answer is expected by the run's node (`Sender`) until `finish/3`.
  defp link(%{compiled: nil}, _at, _context), do: nil

  defp link(%{compiled: compiled} = row, at, context) do
    source = row[:source]
    after? = compiled.answered != nil

    %{
      # Without the separator of a place (`Links.place/6`).
      row: String.replace(row.id, "|", " "),
      copy: row[:copy] || "0.0",
      due: at - context.start,
      source: source,
      after?: after?,
      expected?: after? and is_binary(source)
    }
  end

  defp place(link, context, mode),
    do: Links.place(context.run_id, link.copy, link.source, link.due, mode, link.row)

  # The first time a kept row is sent, its pipeline's After runs on the
  # recorded answer, as a dry run in which `remember` only says what it would
  # remember: a later request then waits for this one and for no other, and
  # is skipped when this one fails without an answer.
  defp declare(%{expected?: true} = link, row, context) do
    if at_owner(context, :claim, [context.run_id, link.source]) == true do
      with %{"res" => res} = recorded <- recorded(row),
           {:error, refusal} <-
             PreparedRequest.answered(
               row.request,
               %{
                 status: res["status"],
                 headers: header_list(res["headers"]),
                 body: res["body"] || ""
               },
               row.compiled,
               tenant_id: context.tenant_id,
               environment_id: context.environment_id,
               dry_run: true,
               vars: %{"simulation" => place(link, context, "declare"), "recorded" => recorded}
             ) do
        # The recorded answer may be one the steps do not take, such as a
        # failure: what they said before they stopped stands.
        Logger.debug(
          "[Simulator] run #{context.run_id}: on a recorded answer: #{inspect(refusal[:message])}"
        )
      end

      at_owner(context, :declared, [context.run_id, link.source])
    end

    :ok
  end

  defp declare(_link, _row, _context), do: :ok

  defp header_list(headers) when is_map(headers) do
    for {name, value} <- headers, value <- List.wrap(value), is_binary(value), do: {name, value}
  end

  defp header_list(_none), do: []

  defp finish(%{expected?: true} = link, context, ok?) do
    at_owner(context, :finish, [context.run_id, link.copy, link.source, ok?])
    :ok
  end

  defp finish(_link, _context, _ok?), do: :ok

  # Counts what the request's pipeline recalled (`Links.settle/2`), once its
  # Before has run for the last time and again after its After. Nothing waits
  # for it.
  defp recalled(nil, _context), do: :ok

  defp recalled(link, %{owner: owner, run_id: run_id}) do
    args = [run_id, {link.row, link.copy, link.due}]

    if owner == node(),
      do: apply(Links, :settle, args),
      else: :erpc.cast(owner, Links, :settle, args)

    :ok
  end

  # The values are kept on the run's node.
  defp at_owner(%{owner: owner}, function, args) when owner == node(),
    do: apply(Links, function, args)

  defp at_owner(%{owner: owner, run_id: run_id}, function, args) do
    :erpc.call(owner, Links, function, args, Limits.request_timeout_ms())
  catch
    kind, reason ->
      Logger.warning(
        "[Simulator] run #{run_id}: #{owner} did not answer for a link: #{inspect({kind, reason})}"
      )

      :error
  end

  # The pipeline's After on the answer, where it remembers what the requests
  # that follow recall. `:ok` when it ran to its end, `:unread` for no answer
  # or one too large to read.
  defp answered(row, request, {:ok, status, headers, body}, link, context)
       when is_binary(body) do
    with {:ok, body} <- plain(body, headers),
         {:ok, trace_id} <- led_to_trace(row, context),
         :ok <-
           PreparedRequest.answered(
             request,
             %{status: status, headers: headers, body: body},
             row.compiled,
             tenant_id: context.tenant_id,
             environment_id: context.environment_id,
             trace_id: trace_id,
             simulated: simulated(row, context),
             vars: %{"simulation" => place(link, context, "run"), "recorded" => recorded(row)}
           ) do
      :ok
    else
      {:error, %{message: message}} -> {:error, "On the answer: #{message}"}
      {:error, message} when is_binary(message) -> {:error, "On the answer: #{message}"}
      {:error, _reason} -> {:error, "The answer could not be read."}
    end
  end

  defp answered(_row, _request, _result, _link, _context), do: :unread

  defp plain(body, headers) do
    encoding =
      headers
      |> HeaderUtils.get_header_case_insensitive("content-encoding")
      |> Compression.normalize_encoding()

    if encoding == "identity",
      do: {:ok, body},
      else: Compression.decompress_capped(body, encoding, @max_answer_bytes)
  end

  # What was recorded for the request: its answer, for a script to read the
  # recorded value a new one stands for.
  defp recorded(%{source: source}) when is_binary(source) do
    case Kept.response(source) do
      %{} = response ->
        body = if is_binary(response.body) and String.valid?(response.body), do: response.body

        %{
          "res" => %{
            "status" => response.status,
            "headers" => response.headers || %{},
            "body" => body,
            "json" => json(body)
          }
        }

      nil ->
        nil
    end
  end

  defp recorded(_row), do: nil

  defp json(body) when is_binary(body) and byte_size(body) <= @max_recorded_json_bytes do
    case Jason.decode(body) do
      {:ok, json} -> json
      {:error, _not_json} -> nil
    end
  end

  defp json(_body), do: nil

  defp simulated(row, context) do
    %Simulated{
      run_id: context.run_id,
      row: row.id,
      environment_id: context.environment_id,
      own?: true
    }
  end

  # -- the request -----------------------------------------------------------

  # A request waits for the one that makes a value it recalls at most this
  # many times, once for each such value, before it goes without.
  @waits 3

  defp prepared(row, context, link), do: prepared(row, context, link, @waits)

  defp prepared(%{compiled: nil, request: request}, _context, _link, _waits),
    do: {:ok, request, nil}

  # The pipeline runs before the request exists, in a trace of its own: its
  # calls are calls of the run, and its steps are held to what the simulation
  # lets through.
  defp prepared(%{compiled: compiled, request: request} = row, context, link, waits) do
    mode = if waits > 0, do: "run", else: "nowait"

    with {:ok, trace_id} <- led_to_trace(row, context),
         {:ok, prepared} <-
           PreparedRequest.run(request, compiled,
             tenant_id: context.tenant_id,
             environment_id: context.environment_id,
             trace_id: trace_id,
             simulated: simulated(row, context),
             vars: %{"simulation" => place(link, context, mode)}
           ) do
      {:ok, prepared.request, prepared.secret_token}
    else
      # A script's `recall` of a value whose request failed.
      {:error, %{error_type: "simulation_skipped"}} ->
        {:error, :skipped}

      # A script's `recall` of a value whose request is on its way: the
      # pipeline runs again, from its start, when that request is over.
      {:error, %{error_type: "simulation_wait"}} when waits > 0 ->
        max_ms = max(Limits.request_timeout_ms() - 5_000, 0)

        case at_owner(context, :wait, [context.run_id, link.source, link.copy, max_ms]) do
          :ok -> prepared(row, context, link, waits - 1)
          _timeout_or_no_answer -> prepared(row, context, link, 0)
        end

      {:error, %{message: message}} ->
        {:error, message}

      {:error, message} ->
        {:error, message}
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

  defp transmit({row, link, prepared}, at, uri, headers, request, state) do
    timeout = Limits.request_timeout_ms()
    reads? = match?(%{after?: true}, link)

    case connected(row.direction, uri, timeout, state) do
      {:ok, state} ->
        started = System.monotonic_time(:microsecond)
        left_in = second(state)
        late = Counts.bucket(max(started - at, 0))
        count(state, row, [{:sent, 1}, {{:late, late}, 1}])

        {result, conn} = exchange(state.conn, request, path(uri), headers, {timeout, reads?})
        took = System.monotonic_time(:microsecond) - started
        outcome = outcome(result)
        count(state, row, [{{:us, Counts.bucket(took)}, 1} | outcome])

        # Over time a failure belongs to the second its request left in, so
        # that no second shows a request that failed as one that did not.
        if List.keymember?(outcome, :failed, 0),
          do: count(state, row, [{:failed_of, 1}], left_in)

        if reads?, do: after_answer(row, link, prepared, result, state)

        %{state | conn: conn, used_at: System.monotonic_time(:millisecond)}

      {:error, problem, state} ->
        finish(link, state.context, false)
        count(state, row, [{{:problem, problem}, 1} | not_sent()])
        state
    end
  end

  # A failing After is counted beside the answers, not as a failed request:
  # the request was answered. Those of the window that recall what this one
  # makes are skipped, and the run page says why.
  defp after_answer(row, link, prepared, result, state) do
    became = answered(row, prepared, result, link, state.context)
    # What After recalled, beside what was counted before the request left.
    recalled(link, state.context)

    case became do
      :ok ->
        finish(link, state.context, true)

      :unread ->
        finish(link, state.context, false)

      {:error, problem} ->
        count(state, row, [{:after_failed, 1}, {{:after_problem, problem}, 1}])
        finish(link, state.context, false)
    end
  end

  defp outcome({:ok, status, _headers, _body}), do: outcome({:ok, status})
  defp outcome({:ok, status}) when status >= 400, do: [{:failed, 1}, {{:status, status}, 1}]
  defp outcome({:ok, status}), do: [{:answered, 1}, {{:status, status}, 1}]
  defp outcome({:error, problem}), do: [{:failed, 1}, {{:problem, problem}, 1}]

  # It failed before it left: one request, not a failed one and an unsent one.
  defp not_sent, do: [{:not_sent, 1}, {:failed, 1}, {:failed_of, 1}, {:failed_unsent, 1}]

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

  # `reads?`: the answer's head and body are kept, for the pipeline's After.
  defp exchange(conn, request, path, headers, {timeout, reads?}) do
    case Mint.HTTP.request(conn, request.method, path, headers, request.body) do
      {:ok, conn, ref} ->
        answer = if reads?, do: %{status: nil, headers: [], body: []}, else: %{status: nil}
        receive_answer(conn, ref, System.monotonic_time(:millisecond) + timeout, answer)

      {:error, conn, reason} ->
        close(conn)
        {{:error, problem(reason)}, nil}
    end
  end

  defp receive_answer(conn, ref, deadline, answer) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    case Mint.HTTP.recv(conn, 0, left) do
      {:ok, conn, responses} ->
        answer = Enum.reduce(responses, answer, &part(&1, ref, &2))

        cond do
          {:done, ref} in responses ->
            {done(answer), conn}

          error = List.keyfind(responses, :error, 0) ->
            close(conn)
            {{:error, problem(elem(error, 2))}, nil}

          true ->
            receive_answer(conn, ref, deadline, answer)
        end

      {:error, conn, reason, _responses} ->
        close(conn)
        {{:error, problem(reason)}, nil}
    end
  end

  # An interim response's status is followed by the answer's own.
  defp part({:status, ref, status}, ref, answer) when status >= 200,
    do: %{answer | status: status}

  defp part({:headers, ref, headers}, ref, %{headers: kept} = answer),
    do: %{answer | headers: kept ++ headers}

  # A body over the limit is let go of: nothing reads it.
  defp part({:data, ref, data}, ref, %{body: body} = answer) when is_list(body) do
    if IO.iodata_length(body) + byte_size(data) > @max_answer_bytes,
      do: %{answer | body: :too_large},
      else: %{answer | body: [body, data]}
  end

  defp part(_response, _ref, answer), do: answer

  defp done(%{status: status, headers: headers, body: body}) when is_list(body),
    do: {:ok, status, headers, IO.iodata_to_binary(body)}

  defp done(%{status: status, headers: headers, body: body}), do: {:ok, status, headers, body}
  defp done(%{status: status}), do: {:ok, status}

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

  defp count(state, row, fields), do: count(state, row, fields, second(state))

  # The run is gone: nobody takes its counts.
  defp count(_state, _row, _fields, nil), do: :ok

  defp count(%{context: %{run_id: run_id}}, row, fields, second),
    do: Counts.add(run_id, second, :sent, row.id, fields)

  defp second(%{context: %{run_id: run_id}}) do
    with %{} = head <- Runs.part(run_id, :head), do: Runs.second(head)
  end
end
