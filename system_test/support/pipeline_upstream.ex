defmodule AlterneraProxy.SystemTest.PipelineUpstream do
  @moduledoc """
  The upstream the pipeline matrix tests talk to: one plain and one TLS
  Bandit listener for the whole test file, on ports that stay put, because
  a reverse site's upstream is fixed when the site is created.

  It answers by the end of the path, so a test's pipeline prefix can come
  first (`/lim-b4/gen/6291456/1/binary`):

    * `…/gen/<bytes>/<seed>/<kind>` — a `BodyGen` body (`?length=1` sends a
      content-length, otherwise chunked; `?gzip=1` sends it gzipped, with a
      length); `?status=N` sets the status.
    * `…/status/<code>` — that status with a short body.
    * anything else — an echo: JSON with the method, path, query string,
      request headers (lower-case names, list values), the request body's
      size and SHA-256 (hex), whether it came chunked, and the body itself
      when it is 64 KiB or less. The response carries
      `x-pipeline-upstream: 1` so a test can tell an upstream answer from a
      pipeline's own.

  The request body is read in 64 KiB pieces and hashed as it arrives, so a
  large upload never sits in memory here either.

  Query options for the failure and timing cases:

    * `reset_after=N` — on `gen`, the connection is dropped after `N` body
      bytes went out; on the echo, after `N` request body bytes came in.
      The handler process owns the socket and is killed, so the proxy sees
      the connection go mid-message.
    * `stall_after=N&stall_ms=M` — on `gen`, a pause of `M` ms after `N`
      bytes, so a test can tell a streamed body from a held one.
    * `truncate=N` — on a chunked `gen`, only the first `N` bytes, ended
      properly: a JSON body cut off mid-document.
    * `token=V` — on the echo, the request body is read and a request
      whose `Authorization` is not `V` is answered `401` with the body
      `expired`, as a service that rejects a revoked token does.

  And a token endpoint, for an auth profile's `token_url`:

    * `…/tokens/<key>` — `{"access_token": "tok-<n>"}`, `n` counting the
      fetches for `key` from 1;
    * `…/tokens-down/<key>/<n>` — the same for the first `n` fetches, a
      `500` after.

  `seen/2` lists the requests by test id with the peer port (a new port is
  a new connection) and the HTTP version they came in; `timing/2` gives when the request body's first and last
  bytes arrived and when a generated body finished, in
  `System.monotonic_time(:millisecond)` of this VM, which is the test's.
  """

  alias AlterneraProxy.SystemTest.BodyGen
  alias X509.Certificate.Extension

  @echo_body_limit 65_536

  defmodule Router do
    @moduledoc false
    @behaviour Plug

    alias AlterneraProxy.SystemTest.PipelineUpstream

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, log), do: PipelineUpstream.handle(conn, log)
  end

  @doc """
  Starts both listeners, detached from the calling process (a `setup_all`
  process exits before the tests run). Returns
  `%{plain: %{scheme: "http", host, port}, tls: %{scheme: "https", host, port}, pids}`.
  """
  def start! do
    {:ok, _} = Application.ensure_all_started(:bandit)
    parent = self()

    holder =
      spawn(fn ->
        log = :ets.new(:pipeline_upstream_log, [:bag, :public])

        {:ok, plain} =
          Bandit.start_link(plug: {Router, log}, port: 0, ip: {127, 0, 0, 1}, startup_log: false)

        {:ok, {_, plain_port}} = ThousandIsland.listener_info(plain)

        %{cert: cert, key: key} = self_signed()

        {:ok, tls} =
          Bandit.start_link(
            plug: {Router, log},
            port: 0,
            ip: {127, 0, 0, 1},
            scheme: :https,
            startup_log: false,
            thousand_island_options: [transport_options: [certs_keys: [%{cert: cert, key: key}]]]
          )

        {:ok, {_, tls_port}} = ThousandIsland.listener_info(tls)
        send(parent, {:upstream_up, self(), plain_port, tls_port, log})

        receive do
          :stop -> :ok
        end
      end)

    receive do
      {:upstream_up, ^holder, plain_port, tls_port, log} ->
        %{
          plain: %{scheme: "http", host: "localhost", port: plain_port},
          tls: %{scheme: "https", host: "localhost", port: tls_port},
          holder: holder,
          log: log
        }
    after
      10_000 -> raise "pipeline upstream did not start"
    end
  end

  @doc "Stops both listeners."
  def stop(%{holder: holder}), do: send(holder, :stop)

  @doc """
  The requests that reached either listener carrying `x-test-request-id:
  test_id`, as `%{method, path, headers}` maps, oldest first. `[]` proves
  a request never got past the proxy.
  """
  def seen(%{log: log}, test_id) do
    log |> :ets.lookup(test_id) |> Enum.map(&elem(&1, 1))
  end

  @doc """
  When the request of `test_id` reached the upstream: `%{body_first_at,
  body_done_at, sent_done_at}` (monotonic ms; a key is absent when it did
  not happen). The last request with that id wins.
  """
  def timing(%{log: log}, test_id) do
    log
    |> :ets.lookup({:timing, test_id})
    |> Enum.reduce(%{}, fn {_key, entry}, acc -> Map.merge(acc, entry) end)
  end

  defp mark(log, conn, key) do
    case Plug.Conn.get_req_header(conn, "x-test-request-id") do
      [test_id | _] -> :ets.insert(log, {{:timing, test_id}, %{key => now()}})
      [] -> :ok
    end
  end

  defp now, do: System.monotonic_time(:millisecond)

  @doc false
  def handle(conn, log) do
    conn = Plug.Conn.fetch_query_params(conn)

    case Plug.Conn.get_req_header(conn, "x-test-request-id") do
      [test_id | _] ->
        entry = %{
          method: conn.method,
          path: conn.request_path,
          headers: conn.req_headers,
          peer_port: Plug.Conn.get_peer_data(conn).port,
          protocol: Plug.Conn.get_http_protocol(conn),
          at: now()
        }

        :ets.insert(log, {test_id, entry})

      [] ->
        :ok
    end

    case {Enum.take(conn.path_info, -4), Enum.take(conn.path_info, -2)} do
      {["gen", bytes, seed, kind], _} ->
        generated(conn, log, bytes, seed, kind)

      {_, ["tokens", key]} ->
        token(conn, log, key, nil)

      {[_, "tokens-down", key, up_to], _} ->
        token(conn, log, key, String.to_integer(up_to))

      {_, ["status", code]} ->
        Plug.Conn.send_resp(conn, String.to_integer(code), "status #{code}")

      _ ->
        echo(conn, log)
    end
  end

  # Each fetch leaves an entry under `{:token, key}`; their count numbers
  # the token.
  defp token(conn, log, key, up_to) do
    {:ok, _form, conn} = Plug.Conn.read_body(conn)
    :ets.insert(log, {{:token, key}, make_ref()})
    n = log |> :ets.lookup({:token, key}) |> length()

    if up_to && n > up_to do
      Plug.Conn.send_resp(conn, 500, "token endpoint down")
    else
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(
        200,
        Jason.encode!(%{access_token: "tok-#{n}", token_type: "Bearer", expires_in: 3600})
      )
    end
  end

  defp echo(conn, log) do
    reset_after = int_param(conn, "reset_after")

    {conn, size, hash, kept} =
      read_body(conn, log, reset_after, 0, :crypto.hash_init(:sha256), [])

    case conn.query_params["token"] do
      nil -> echo_reply(conn, log, size, hash, kept)
      token -> token_reply(conn, log, token, size, hash, kept)
    end
  end

  defp token_reply(conn, log, token, size, hash, kept) do
    if Plug.Conn.get_req_header(conn, "authorization") == [token],
      do: echo_reply(conn, log, size, hash, kept),
      else: Plug.Conn.send_resp(conn, 401, "expired")
  end

  defp echo_reply(conn, log, size, hash, kept) do
    mark(log, conn, :body_done_at)

    reply = %{
      method: conn.method,
      path: conn.request_path,
      query: conn.query_string,
      headers: Enum.group_by(conn.req_headers, &elem(&1, 0), &elem(&1, 1)),
      body_bytes: size,
      body_sha256: hash |> :crypto.hash_final() |> Base.encode16(case: :lower),
      chunked: Plug.Conn.get_req_header(conn, "transfer-encoding") != [],
      content_length: List.first(Plug.Conn.get_req_header(conn, "content-length")),
      body: if(size <= @echo_body_limit, do: IO.iodata_to_binary(kept), else: nil)
    }

    conn
    |> Plug.Conn.put_resp_header("x-pipeline-upstream", "1")
    |> Plug.Conn.put_resp_content_type("application/json")
    |> Plug.Conn.send_resp(
      String.to_integer(conn.query_params["status"] || "200"),
      Jason.encode!(reply)
    )
  end

  defp read_body(conn, log, reset_after, size, hash, kept) do
    # 64 KiB at a time: an HTTP/2 read waits for the whole `length`, which
    # would put `body_first_at` a megabyte late.
    result = Plug.Conn.read_body(conn, length: 65_536, read_length: 65_536)
    {_, data, conn} = result
    if size == 0 and data != "", do: mark(log, conn, :body_first_at)
    size = size + byte_size(data)
    if reset_after && size >= reset_after, do: reset!(conn)

    case result do
      {:ok, _data, conn} ->
        {conn, size, :crypto.hash_update(hash, data), keep(kept, size - byte_size(data), data)}

      {:more, _data, conn} ->
        hash = :crypto.hash_update(hash, data)
        read_body(conn, log, reset_after, size, hash, keep(kept, size - byte_size(data), data))
    end
  end

  # HTTP/1.1: the handler process owns the connection's socket, so killing
  # it drops the connection with no response, mid-message. HTTP/2: the
  # stream is reset (RST_STREAM INTERNAL_ERROR) through its connection
  # process, since a stream process that dies resets nothing.
  defp reset!(%Plug.Conn{adapter: {_, %{transport: %Bandit.HTTP2.Stream{} = stream}}}) do
    send(stream.connection_pid, {{:send_rst_stream, 2}, stream.stream_id})
    Process.exit(self(), :kill)
  end

  defp reset!(_conn), do: Process.exit(self(), :kill)

  defp int_param(conn, name) do
    case conn.query_params[name] do
      nil -> nil
      value -> String.to_integer(value)
    end
  end

  defp keep(kept, size, data) when size + byte_size(data) <= @echo_body_limit, do: [kept, data]
  defp keep(_kept, _size, _data), do: []

  defp generated(conn, log, bytes, seed, kind) do
    # A request body is read (and dropped) first: an unread upload makes
    # the server close the connection under the proxy still sending it.
    {conn, _size, _hash, _kept} = read_body(conn, log, nil, 0, :crypto.hash_init(:sha256), [])
    bytes = String.to_integer(bytes)
    seed = String.to_integer(seed)
    kind = String.to_existing_atom(kind)
    status = String.to_integer(conn.query_params["status"] || "200")
    content_type = if kind == :binary, do: "text/plain", else: "application/json"

    conn =
      conn
      |> Plug.Conn.put_resp_header("x-pipeline-upstream", "1")
      |> Plug.Conn.put_resp_content_type(content_type, nil)

    cond do
      conn.query_params["gzip"] == "1" ->
        body = bytes |> BodyGen.stream(seed, kind) |> Enum.to_list() |> IO.iodata_to_binary()

        conn =
          conn
          |> Plug.Conn.put_resp_header("content-encoding", "gzip")
          |> Plug.Conn.send_resp(status, :zlib.gzip(body))

        mark(log, conn, :sent_done_at)
        conn

      conn.query_params["length"] == "1" ->
        # A content-length answer is built whole: Plug has no streamed body
        # with a length. Fine up to the sizes the tests ask for with a length.
        body = bytes |> BodyGen.stream(seed, kind) |> Enum.to_list() |> IO.iodata_to_binary()
        conn = Plug.Conn.send_resp(conn, status, body)
        mark(log, conn, :sent_done_at)
        conn

      true ->
        conn = send_chunked_body(conn, status, bytes, seed, kind)
        mark(log, conn, :sent_done_at)
        conn
    end
  end

  # A chunked answer, reset, stalled or truncated where the query asks.
  defp send_chunked_body(conn, status, bytes, seed, kind) do
    conn = Plug.Conn.send_chunked(conn, status)
    reset_after = int_param(conn, "reset_after")
    stall = {int_param(conn, "stall_after"), int_param(conn, "stall_ms") || 0}

    body = bytes |> BodyGen.stream(seed, kind) |> truncate(int_param(conn, "truncate"))

    {conn, _sent} =
      Enum.reduce_while(body, {conn, 0}, fn chunk, {conn, sent} ->
        if reset_after && sent >= reset_after, do: reset!(conn)
        stall(stall, sent, byte_size(chunk))

        case Plug.Conn.chunk(conn, chunk) do
          {:ok, conn} -> {:cont, {conn, sent + byte_size(chunk)}}
          {:error, _closed} -> {:halt, {conn, sent}}
        end
      end)

    conn
  end

  defp truncate(stream, nil), do: stream

  defp truncate(stream, limit) do
    Stream.transform(stream, limit, fn
      _chunk, 0 -> {:halt, 0}
      chunk, left when byte_size(chunk) <= left -> {[chunk], left - byte_size(chunk)}
      chunk, left -> {[binary_part(chunk, 0, left)], 0}
    end)
  end

  # Pauses once, before the chunk that takes the body past `after_bytes`.
  defp stall({nil, _ms}, _sent, _size), do: :ok

  defp stall({after_bytes, ms}, sent, size) do
    if sent < after_bytes and sent + size >= after_bytes, do: Process.sleep(ms)
    :ok
  end

  defp self_signed do
    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=localhost",
        template: :server,
        extensions: [
          subject_alt_name: Extension.subject_alt_name(["localhost", "127.0.0.1"])
        ]
      )

    %{cert: X509.Certificate.to_der(cert), key: {:ECPrivateKey, X509.PrivateKey.to_der(key)}}
  end
end
