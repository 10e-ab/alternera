defmodule ReactiveProxy.SystemTest.PipelineClient do
  @moduledoc """
  One request through either door of the proxy, for the pipeline system
  tests' door × mode × protocol matrix.

  **Forward door** (the proxy port, 8888): `:http1` sends absolute-form to
  an `http://` upstream; `:h2c` opens HTTP/2 with prior knowledge to the
  proxy (the upstream named by `Host`); `:http2` and `:https1` tunnel with
  CONNECT and negotiate h2 or http/1.1 with an `https://` upstream (the
  proxy intercepts the tunnel). The client is identified as the existing
  helpers do it (`TestIdentity`: source IP in ip mode, Basic credentials in
  basic mode).

  **Reverse door**: `:http1` to the plain listener, `:http2` and `:https1`
  to the TLS listener, with Host, `:authority` and SNI set to the site host
  through Mint's `:hostname` option. The site decides the upstream.

  Bodies may be a binary, `{:gen, bytes, seed, kind}` (`BodyGen`), which
  is streamed and never built in memory, or `{:chunks, [binary]}`, each
  written on its own; `chunked: true` sends an HTTP/1.1 body without a
  length. Responses are read whole (`read: :full`) or only
  hashed (`read: :hash`). `abort_after: n` closes the connection after `n`
  body bytes went out. The result always carries the timing of the head
  and of the first body byte, for the streaming cases.
  """

  alias ReactiveProxy.SystemTest.BodyGen
  alias ReactiveProxy.SystemTest.RequestHeaders
  alias ReactiveProxy.SystemTest.ReverseSite
  alias ReactiveProxy.SystemTest.TestIdentity

  @test_id_header "x-test-request-id"
  @recv_timeout 60_000

  @type result :: %{
          status: non_neg_integer() | nil,
          headers: [{String.t(), String.t()}],
          body: binary() | nil,
          body_bytes: non_neg_integer(),
          body_sha256: binary(),
          test_id: String.t(),
          head_ms: non_neg_integer() | nil,
          first_byte_ms: non_neg_integer() | nil,
          done_ms: non_neg_integer() | nil,
          aborted?: boolean(),
          error: term() | nil
        }

  @doc """
  Sends one request. `target` is `%{door, protocol, upstream, site}` (the
  matrix context): `upstream` is `%{scheme, host, port}` for the forward
  door, `site` is `%{host}` for the reverse door.
  """
  @spec request(map(), keyword()) :: result()
  def request(target, opts) do
    method = opts |> Keyword.get(:method, "GET") |> to_string() |> String.upcase()
    path = Keyword.get(opts, :path, "/")
    test_id = Keyword.get(opts, :test_id, new_test_id())
    started = System.monotonic_time(:millisecond)

    case connect(target, opts) do
      {:ok, conn, host_header} ->
        headers =
          [{@test_id_header, test_id} | RequestHeaders.headers()] ++
            host_header ++ Keyword.get(opts, :headers, [])

        conn
        |> send_request(method, path, headers, opts)
        |> finish(test_id, started, opts)

      {:error, reason} ->
        empty(test_id) |> Map.put(:error, {:connect, reason})
    end
  end

  # ── connect ─────────────────────────────────────────────────────────────

  defp connect(%{door: :forward, protocol: protocol, upstream: upstream}, opts) do
    bind = TestIdentity.bind_opts(:primary)
    proxy_host = System.get_env("PROXY_HOST", "127.0.0.1")
    proxy_port = String.to_integer(System.get_env("PROXY_PORT", "8888"))
    host = {"host", "#{upstream.host}:#{upstream.port}"}

    case protocol do
      :http1 ->
        result =
          Mint.HTTP.connect(:http, upstream.host, upstream.port,
            mode: :passive,
            proxy: {:http, proxy_host, proxy_port, [mode: :passive, transport_opts: bind]}
          )

        with {:ok, conn} <- result, do: {:ok, conn, [host | TestIdentity.proxy_auth_headers()]}

      :h2c ->
        if TestIdentity.mode() == :basic do
          {:error, :h2c_needs_ip_auth}
        else
          result =
            Mint.HTTP2.connect(:http, proxy_host, proxy_port,
              mode: :passive,
              transport_opts: bind,
              client_settings: window_settings(opts)
            )

          with {:ok, conn} <- result, do: {:ok, conn, [host]}
        end

      tls when tls in [:http2, :https1] ->
        result =
          Mint.HTTP.connect(:https, upstream.host, upstream.port,
            mode: :passive,
            protocols: [if(tls == :http2, do: :http2, else: :http1)],
            proxy: {:http, proxy_host, proxy_port, [transport_opts: bind]},
            proxy_headers: TestIdentity.proxy_auth_headers(),
            transport_opts: [verify: :verify_none],
            client_settings: window_settings(opts)
          )

        with {:ok, conn} <- result, do: {:ok, conn, []}
    end
  end

  defp connect(%{door: :reverse, protocol: protocol, site: site}, opts) do
    sni = [verify: :verify_none, server_name_indication: String.to_charlist(site.host)]

    case protocol do
      :http1 ->
        result =
          Mint.HTTP1.connect(:http, {127, 0, 0, 1}, ReverseSite.http_port(),
            mode: :passive,
            hostname: site.host
          )

        with {:ok, conn} <- result, do: {:ok, conn, []}

      :https1 ->
        result =
          Mint.HTTP1.connect(:https, {127, 0, 0, 1}, ReverseSite.tls_port(),
            mode: :passive,
            hostname: site.host,
            transport_opts: sni
          )

        with {:ok, conn} <- result, do: {:ok, conn, []}

      :http2 ->
        result =
          Mint.HTTP2.connect(:https, {127, 0, 0, 1}, ReverseSite.tls_port(),
            mode: :passive,
            hostname: site.host,
            transport_opts: sni,
            client_settings: window_settings(opts)
          )

        with {:ok, conn} <- result, do: {:ok, conn, []}
    end
  end

  defp window_settings(opts) do
    case Keyword.get(opts, :window) do
      nil -> []
      bytes when is_integer(bytes) -> [initial_window_size: bytes]
    end
  end

  # ── send ────────────────────────────────────────────────────────────────

  defp send_request(conn, method, path, headers, opts) do
    case Keyword.get(opts, :body) do
      nil ->
        {Mint.HTTP.request(conn, method, path, headers, nil), 0}

      body when is_binary(body) ->
        headers = put_length(headers, byte_size(body), opts)

        if http2?(conn) and byte_size(body) > 0 do
          stream_body(conn, method, path, headers, [body], opts)
        else
          {Mint.HTTP.request(conn, method, path, headers, body), byte_size(body)}
        end

      {:gen, bytes, seed, kind} ->
        headers = put_length(headers, bytes, opts)
        stream_body(conn, method, path, headers, BodyGen.stream(bytes, seed, kind), opts)

      # Each binary its own write: an HTTP/1.1 chunk (with `chunked: true`)
      # or an HTTP/2 DATA frame, so a test can split a value across frames.
      {:chunks, chunks} ->
        headers = put_length(headers, chunks |> Enum.map(&byte_size/1) |> Enum.sum(), opts)
        stream_body(conn, method, path, headers, chunks, opts)
    end
  end

  # HTTP/2 frames carry no length of their own; HTTP/1.1 goes chunked when
  # asked (Mint chunks a streamed body that has no content-length).
  defp put_length(headers, bytes, opts) do
    if Keyword.get(opts, :chunked, false) or has_header?(headers, "content-length"),
      do: headers,
      else: headers ++ [{"content-length", Integer.to_string(bytes)}]
  end

  defp stream_body(conn, method, path, headers, chunks, opts) do
    case Mint.HTTP.request(conn, method, path, headers, :stream) do
      {:ok, conn, ref} ->
        state = %{conn: conn, ref: ref, sent: 0, early: [], aborted?: false}
        state = send_chunks(state, chunks, Keyword.get(opts, :abort_after))
        end_body(state)

      {:error, conn, reason} ->
        {{:error, conn, reason}, 0}
    end
  end

  defp send_chunks(%{ref: ref} = state, chunks, abort_after) do
    Enum.reduce_while(chunks, state, fn chunk, state ->
      cond do
        abort_after && state.sent >= abort_after -> {:halt, %{state | aborted?: true}}
        early_done?(state.early, ref) -> {:halt, state}
        true -> send_chunk(state, chunk)
      end
    end)
  end

  defp end_body(%{ref: ref} = state) do
    cond do
      state.aborted? ->
        Mint.HTTP.close(state.conn)
        {{:aborted, state.sent}, state.sent}

      early_done?(state.early, ref) ->
        {{:ok, state.conn, ref, Enum.reverse(state.early)}, state.sent}

      true ->
        case Mint.HTTP.stream_request_body(state.conn, ref, :eof) do
          {:ok, conn} -> {{:ok, conn, ref, Enum.reverse(state.early)}, state.sent}
          {:error, conn, reason} -> {{:error, conn, reason}, state.sent}
        end
    end
  end

  defp send_chunk(state, <<>>), do: {:cont, state}

  defp send_chunk(state, chunk) do
    room = room(state)

    cond do
      room <= 0 ->
        # Wait for WINDOW_UPDATE; whatever else arrives (an early answer)
        # is kept for the read.
        case Mint.HTTP.recv(state.conn, 0, @recv_timeout) do
          {:ok, conn, responses} -> send_chunk(%{state | conn: conn, early: Enum.reverse(responses, state.early)}, chunk)
          {:error, conn, _reason, responses} -> {:halt, %{state | conn: conn, early: Enum.reverse(responses, state.early)}}
        end

      byte_size(chunk) > room ->
        <<now::binary-size(^room), later::binary>> = chunk

        case send_chunk(state, now) do
          {:cont, state} -> send_chunk(state, later)
          halt -> halt
        end

      true ->
        case Mint.HTTP.stream_request_body(state.conn, state.ref, chunk) do
          {:ok, conn} -> {:cont, %{state | conn: conn, sent: state.sent + byte_size(chunk)}}
          {:error, conn, _reason} -> {:halt, %{state | conn: conn}}
        end
    end
  end

  defp room(%{conn: %Mint.HTTP2{} = conn, ref: ref}) do
    min(Mint.HTTP2.get_window_size(conn, :connection), Mint.HTTP2.get_window_size(conn, {:request, ref}))
  end

  defp room(_state), do: 1_048_576

  defp early_done?(responses, ref) do
    Enum.any?(responses, fn
      {:done, ^ref} -> true
      {:error, ^ref, _} -> true
      _ -> false
    end)
  end

  # ── read ────────────────────────────────────────────────────────────────

  defp finish({{:aborted, sent}, _}, test_id, _started, _opts),
    do: empty(test_id) |> Map.merge(%{aborted?: true, request_bytes_sent: sent})

  defp finish({{:error, conn, reason}, sent}, test_id, _started, _opts) do
    close(conn)
    empty(test_id) |> Map.merge(%{error: reason, request_bytes_sent: sent})
  end

  defp finish({{:ok, conn, ref}, sent}, test_id, started, opts),
    do: finish({{:ok, conn, ref, []}, sent}, test_id, started, opts)

  defp finish({{:ok, conn, ref, early}, sent}, test_id, started, opts) do
    acc = %{
      empty(test_id)
      | body: if(Keyword.get(opts, :read, :full) == :full, do: [], else: nil)
    }

    acc = Map.merge(acc, %{hash: :crypto.hash_init(:sha256), started: started, request_bytes_sent: sent})
    acc = absorb(early, ref, acc)
    acc = if acc.done?, do: acc, else: read_loop(conn, ref, acc)
    close(conn)

    %{
      acc
      | body: if(is_list(acc.body), do: IO.iodata_to_binary(acc.body), else: nil),
        body_sha256: :crypto.hash_final(acc.hash)
    }
    |> Map.drop([:hash, :started, :done?])
  end

  defp read_loop(conn, ref, acc) do
    case Mint.HTTP.recv(conn, 0, @recv_timeout) do
      {:ok, conn, responses} ->
        acc = absorb(responses, ref, acc)
        if acc.done?, do: acc, else: read_loop(conn, ref, acc)

      {:error, _conn, reason, responses} ->
        acc = absorb(responses, ref, acc)
        if acc.done?, do: acc, else: %{acc | error: reason, done?: true}
    end
  end

  defp absorb(responses, ref, acc) do
    Enum.reduce(responses, acc, fn
      {:status, ^ref, status}, acc ->
        %{acc | status: status, head_ms: elapsed(acc)}

      {:headers, ^ref, headers}, acc ->
        %{acc | headers: acc.headers ++ headers}

      {:data, ^ref, data}, acc ->
        %{
          acc
          | body: if(is_list(acc.body), do: [acc.body, data], else: nil),
            body_bytes: acc.body_bytes + byte_size(data),
            hash: :crypto.hash_update(acc.hash, data),
            first_byte_ms: acc.first_byte_ms || elapsed(acc)
        }

      {:done, ^ref}, acc ->
        %{acc | done?: true, done_ms: elapsed(acc)}

      {:error, ^ref, reason}, acc ->
        %{acc | error: reason, done?: true}

      _other, acc ->
        acc
    end)
  end

  defp elapsed(acc), do: System.monotonic_time(:millisecond) - acc.started

  defp empty(test_id) do
    %{
      status: nil,
      headers: [],
      body: nil,
      body_bytes: 0,
      body_sha256: :crypto.hash(:sha256, ""),
      test_id: test_id,
      head_ms: nil,
      first_byte_ms: nil,
      done_ms: nil,
      aborted?: false,
      error: nil,
      done?: false,
      request_bytes_sent: 0
    }
  end

  defp close(conn) do
    if Mint.HTTP.open?(conn), do: Mint.HTTP.close(conn)
    :ok
  end

  defp http2?(conn), do: match?(%Mint.HTTP2{}, conn)

  defp has_header?(headers, name),
    do: Enum.any?(headers, fn {key, _} -> String.downcase(key) == name end)

  @doc "A fresh test request id, as the existing helpers make them."
  def new_test_id,
    do: "test_" <> (:crypto.strong_rand_bytes(8) |> Base.hex_encode32(case: :lower, padding: false))

  @doc "The value of response header `name` (case-insensitive), or nil."
  def header(%{headers: headers}, name) do
    name = String.downcase(name)
    Enum.find_value(headers, fn {key, value} -> if String.downcase(key) == name, do: value end)
  end
end
