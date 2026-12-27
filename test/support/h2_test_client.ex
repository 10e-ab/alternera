defmodule Alternera.H2TestClient do
  @moduledoc """
  Hand-rolled HTTP/2 client for driving `H2HolderCodec` (and friends) over a
  loopback socket pair in tests.

  Every H2 codec test used to carry its own copy of these helpers — seven
  byte-identical `loopback_pair/0`s, a dozen `encode_frame/4`s in two
  variants, and `recv_content_frame/2` whose control-frame skipping had to
  be rediscovered per file after the same flake. This is the one place to
  fix them. New H2 tests should start here; existing ones can adopt it
  mechanically.

  The shape is a plain `conn` map threaded through every call:

      conn = H2TestClient.connect(tenant_id, codec_opts)
      conn = H2TestClient.send_request(conn, 1, headers, body)
      {conn, status, body, decoded} = H2TestClient.read_response(conn, 1)

  `connect/2` spawns the codec on the server end of the pair, hands it the
  socket, and completes the SETTINGS exchange. One HPACK pair lives on the
  `conn` for the connection's lifetime: both sides' dynamic tables are
  connection-scoped, so a fresh codec per request would desync them the
  moment either side used incremental indexing.
  """

  # Test support reaches across the boundaries, so it is a boundary of its
  # own that is not checked (see `Alternera.MaskingFixtures`).
  use Boundary, top_level?: true, check: [in: false, out: false]

  import Bitwise, only: [|||: 2]
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias Alternera.Proxy.Streaming.{H2FrameRouter, H2HolderCodec, H2HpackCodecPair}

  @type conn :: %{
          sock: port(),
          router: H2FrameRouter.t(),
          pending: [term()],
          hpack: H2HpackCodecPair.t()
        }

  # Long: only a failing test waits it out, and a busy CI runner has taken
  # over 5 s to an answer that takes milliseconds.
  @recv_timeout_ms 15_000

  @doc """
  A connected `{client, server}` TCP socket pair on loopback, both owned by
  the caller, both passive binary mode.
  """
  def loopback_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    spawn(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 1_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    {client, server}
  end

  @doc """
  Starts a port-0 Bandit upstream and returns its port. Stopped on exit.

  `plug` is anything `Bandit.start_link/1` accepts — a module, or
  `{module, opts}` for plugs that want to report back to the test process.
  """
  def start_bandit(plug) do
    {:ok, sup} =
      Bandit.start_link(
        plug: plug,
        scheme: :http,
        port: 0,
        ip: {127, 0, 0, 1},
        thousand_island_options: [num_acceptors: 1]
      )

    on_exit(fn ->
      if Process.alive?(sup) do
        try do
          Supervisor.stop(sup, :normal, 1_000)
        catch
          :exit, _ -> :ok
        end
      end
    end)

    listener =
      sup
      |> Supervisor.which_children()
      |> Enum.find_value(fn
        {:listener, p, _, _} -> p
        _ -> nil
      end) || raise "listener not found"

    {_ip, port} = ThousandIsland.Listener.listener_info(listener)
    port
  end

  @doc """
  Starts a cleartext HTTP/2 upstream on a port-0 loopback listener that
  frames its answers exactly as the test says, and returns its
  `"127.0.0.1:port"` authority. Closed on exit.

  For framing Bandit will not produce: it ends a bodiless response on its
  HEADERS (and always does for a HEAD), so it cannot send a head and then an
  empty END_STREAM DATA frame. `respond` gets each request's decoded headers
  and returns the frames to answer with, in order: `{:headers, headers,
  end_stream?}`, `{:data, bytes, end_stream?}`, `{:rst_stream, code}` or
  `:close` (the connection, as an upstream that goes away). The upstream ACKs
  SETTINGS and PING and ignores every other frame.
  """
  def start_raw_upstream(respond) when is_function(respond, 1) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    acceptor = spawn(fn -> receive(do: (:go -> accept_raw(listener, respond))) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)
    send(acceptor, :go)
    on_exit(fn -> :gen_tcp.close(listener) end)
    "127.0.0.1:#{port}"
  end

  defp accept_raw(listener, respond) do
    case :gen_tcp.accept(listener) do
      {:ok, sock} ->
        pid = spawn(fn -> receive(do: (:go -> serve_raw(sock, respond))) end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept_raw(listener, respond)

      {:error, _closed} ->
        :ok
    end
  end

  @h2_preface "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n"

  defp serve_raw(sock, respond) do
    case :gen_tcp.recv(sock, byte_size(@h2_preface), @recv_timeout_ms) do
      {:ok, @h2_preface} ->
        :gen_tcp.send(sock, encode_frame(0x4, 0, 0, <<>>))
        raw_loop(sock, respond, H2FrameRouter.new(), H2HpackCodecPair.new(4096, 4096))

      other ->
        raise "raw upstream: no HTTP/2 preface: #{inspect(other)}"
    end
  end

  defp raw_loop(sock, respond, router, hpack) do
    case :gen_tcp.recv(sock, 0) do
      {:ok, bytes} ->
        {:ok, frames, router} = H2FrameRouter.feed(router, bytes)
        hpack = Enum.reduce(frames, hpack, &raw_frame(sock, respond, &1, &2))
        raw_loop(sock, respond, router, hpack)

      {:error, _closed} ->
        :gen_tcp.close(sock)
    end
  end

  defp raw_frame(sock, _respond, {:settings, false, _}, hpack) do
    :gen_tcp.send(sock, encode_frame(0x4, 0x1, 0, <<>>))
    hpack
  end

  defp raw_frame(sock, _respond, {:ping, false, payload}, hpack) do
    :gen_tcp.send(sock, encode_frame(0x6, 0x1, 0, payload))
    hpack
  end

  defp raw_frame(sock, respond, {:headers, sid, _end_stream?, true, block}, hpack) do
    {:ok, request, hpack} = H2HpackCodecPair.decode(hpack, block)

    Enum.reduce(respond.(request), hpack, fn
      {:headers, headers, end_stream?}, hpack ->
        {:ok, out, hpack} = H2HpackCodecPair.encode(hpack, headers)
        flags = if end_stream?, do: 0x5, else: 0x4
        :gen_tcp.send(sock, encode_frame(0x1, flags, sid, out))
        hpack

      {:data, bytes, end_stream?}, hpack ->
        flags = if end_stream?, do: 0x1, else: 0x0
        :gen_tcp.send(sock, encode_frame(0x0, flags, sid, bytes))
        hpack

      {:rst_stream, code}, hpack ->
        :gen_tcp.send(sock, encode_frame(0x3, 0, sid, <<code::32>>))
        hpack

      :close, hpack ->
        :gen_tcp.close(sock)
        hpack
    end)
  end

  defp raw_frame(_sock, _respond, _frame, hpack), do: hpack

  @doc """
  Spawns `H2HolderCodec.handle_connection/2` on the server end of a fresh
  loopback pair, transfers socket ownership to it, and completes the
  SETTINGS exchange. Returns the client `conn`; `conn.codec` is the codec's
  pid, for a test that hands it a message of its own.

  `opts` are merged over the defaults (`tenant_id`, loopback `client_ip`,
  `upstream_scheme: :http`, a 10s idle timeout, and `auth_info:
  %{record_exchange: false}` — recording is off unless a test asks for it).
  `recv_timeout_ms` is the client's own: how long `recv_frame/1` waits
  for a frame (default #{@recv_timeout_ms}), for a test that moves enough
  bytes to outlast it on a loaded machine.
  The codec's `{:codec_done, result}` is sent to the calling process.
  """
  def connect(tenant_id, opts \\ []) do
    {recv_timeout_ms, opts} = Keyword.pop(opts, :recv_timeout_ms, @recv_timeout_ms)
    {test_sock, codec_sock} = loopback_pair()
    parent = self()

    codec_opts =
      Keyword.merge(
        [
          tenant_id: tenant_id,
          client_ip: "127.0.0.1",
          upstream_scheme: :http,
          idle_timeout_ms: 10_000,
          auth_info: %{record_exchange: false}
        ],
        opts
      )

    # The codec reads tenant settings in its own process, which would resolve
    # to the global cache: point it at the test's isolated instance.
    settings_cache = Alternera.SettingsCache.instance_pdict_entries()

    # With the test's `$callers`, so an async test's private sandbox
    # connection reaches the codec (and what it starts).
    codec_pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        Enum.each(settings_cache, fn {key, value} -> Process.put(key, value) end)

        receive do
          :start ->
            send(parent, {:codec_done, H2HolderCodec.handle_connection(codec_sock, codec_opts)})
        end
      end)

    # Ownership must transfer BEFORE the codec starts, or its `set_active`
    # would deliver inbound frames to the test process instead.
    :ok = :gen_tcp.controlling_process(codec_sock, codec_pid)
    send(codec_pid, :start)

    conn = %{
      sock: test_sock,
      codec: codec_pid,
      router: H2FrameRouter.new(),
      pending: [],
      hpack: H2HpackCodecPair.new(4096, 4096),
      recv_timeout_ms: recv_timeout_ms
    }

    {{:settings, false, _}, conn} = recv_frame(conn)
    {{:window_update, 0, _}, conn} = recv_frame(conn)
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0, 0, <<>>))
    :ok = :gen_tcp.send(test_sock, encode_frame(0x4, 0x1, 0, <<>>))
    {{:settings, true, _}, conn} = recv_frame(conn)

    on_exit(fn -> :gen_tcp.close(test_sock) end)

    conn
  end

  @doc """
  Sends a request on `sid`. With `body: nil` the HEADERS frame carries
  END_STREAM; otherwise `content-length` is appended and the body follows in
  one DATA frame with END_STREAM — the shape that makes the stream eligible
  for inspection-buffer deferral.
  """
  def send_request(conn, sid, headers, body \\ nil) do
    headers =
      if body,
        do: headers ++ [{"content-length", Integer.to_string(byte_size(body))}],
        else: headers

    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    conn = %{conn | hpack: hpack}

    end_stream = if body, do: 0x0, else: 0x1
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, end_stream ||| 0x4, sid, block))
    if body, do: :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, 0x1, sid, body))

    conn
  end

  @doc """
  Sends a request on `sid` whose body goes in DATA frames of at most
  `:frame_size` bytes (default 16,384), within the stream and connection
  windows the codec gave (`:window`, 4 MiB: its SETTINGS and the stream-0
  WINDOW_UPDATE `connect/2` read). When a window is spent it waits for a
  WINDOW_UPDATE, so an upload stalls here, and the test times out, when the
  codec holds bytes without crediting them. Any other frame that arrives
  meanwhile is kept for `read_response/2`, and the upload stops there: the
  codec answered early. `content_length: false` sends no `content-length`.
  """
  def send_request_streamed(conn, sid, headers, body, opts \\ []) do
    headers =
      if Keyword.get(opts, :content_length, true),
        do: headers ++ [{"content-length", Integer.to_string(byte_size(body))}],
        else: headers

    {:ok, block, hpack} = H2HpackCodecPair.encode(conn.hpack, headers)
    conn = %{conn | hpack: hpack}
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x1, 0x4, sid, block))

    window = Keyword.get(opts, :window, 4_194_304)
    frame_size = Keyword.get(opts, :frame_size, 16_384)
    send_windowed(conn, sid, body, frame_size, %{stream: window, conn: window})
  end

  defp send_windowed(conn, sid, body, frame_size, windows) do
    room = min(windows.stream, windows.conn)

    if room == 0 do
      await_window(conn, sid, body, frame_size, windows)
    else
      size = Enum.min([frame_size, room, byte_size(body)])
      <<chunk::binary-size(^size), rest::binary>> = body
      flags = if rest == <<>>, do: 0x1, else: 0x0
      :ok = :gen_tcp.send(conn.sock, encode_frame(0x0, flags, sid, chunk))
      windows = %{stream: windows.stream - size, conn: windows.conn - size}

      if rest == <<>>,
        do: conn,
        else: send_windowed(conn, sid, rest, frame_size, windows)
    end
  end

  defp await_window(conn, sid, body, frame_size, windows) do
    case recv_frame(conn) do
      {{:window_update, 0, increment}, conn} ->
        send_windowed(conn, sid, body, frame_size, %{windows | conn: windows.conn + increment})

      {{:window_update, ^sid, increment}, conn} ->
        send_windowed(conn, sid, body, frame_size, %{windows | stream: windows.stream + increment})

      {other, conn} ->
        %{conn | pending: conn.pending ++ [other]}
    end
  end

  @doc """
  Grants the codec `bytes` more to send on `sid` and on the connection
  (WINDOW_UPDATE on both), so a response larger than the 65,535-byte
  default window this client advertises can arrive. Call it once the
  stream is open.
  """
  def open_receive_windows(conn, sid, bytes) do
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x8, 0, 0, <<0::1, bytes::31>>))
    :ok = :gen_tcp.send(conn.sock, encode_frame(0x8, 0, sid, <<0::1, bytes::31>>))
    conn
  end

  @doc """
  Reads the response HEADERS (and DATA until END_STREAM) for `sid`.
  Returns `{conn, status, body, decoded_headers}`.
  """
  def read_response(conn, sid) do
    {{:headers, ^sid, end_stream?, true, block}, conn} = recv_content_frame(conn)
    {:ok, decoded, hpack} = H2HpackCodecPair.decode(conn.hpack, block)
    conn = %{conn | hpack: hpack}

    status = Enum.find_value(decoded, fn {k, v} -> if k == ":status", do: v end)
    {body, conn} = if end_stream?, do: {"", conn}, else: drain_body(conn, sid, "")

    {conn, status, body, decoded}
  end

  @doc "Reads DATA frames on `sid` until END_STREAM. Returns `{body, conn}`."
  def drain_body(conn, sid, acc \\ "") do
    case recv_frame(conn) do
      {{:data, ^sid, true, payload, _}, conn} -> {acc <> payload, conn}
      {{:data, ^sid, false, payload, _}, conn} -> drain_body(conn, sid, acc <> payload)
      {_other, conn} -> drain_body(conn, sid, acc)
    end
  end

  @doc """
  The next *content* frame (HEADERS / DATA / RST_STREAM / GOAWAY …),
  transparently skipping the connection-management frames a compliant peer
  may interleave at any time: SETTINGS (the codec re-advertises
  MAX_CONCURRENT_STREAMS whenever the shared StreamBudget changes — which
  happens under full-suite load), WINDOW_UPDATE, and PING. Matching strictly
  on `recv_frame/1` instead flakes when one of those lands between request
  and response.
  """
  def recv_content_frame(conn) do
    case recv_frame(conn) do
      {{:settings, _ack, _}, conn} -> recv_content_frame(conn)
      {{:window_update, _sid, _}, conn} -> recv_content_frame(conn)
      {{:ping, _ack, _}, conn} -> recv_content_frame(conn)
      other -> other
    end
  end

  @doc "The next frame of any kind. Returns `{frame, conn}`."
  def recv_frame(%{pending: [frame | rest]} = conn), do: {frame, %{conn | pending: rest}}

  def recv_frame(%{pending: []} = conn) do
    case :gen_tcp.recv(conn.sock, 0, Map.get(conn, :recv_timeout_ms, @recv_timeout_ms)) do
      {:ok, bytes} ->
        case H2FrameRouter.feed(conn.router, bytes) do
          {:ok, [f | rest], router} -> {f, %{conn | router: router, pending: rest}}
          {:ok, [], router} -> recv_frame(%{conn | router: router})
          err -> raise "frame parse failed: #{inspect(err)}"
        end

      err ->
        raise "frame recv failed: #{inspect(err)}"
    end
  end

  @doc "Raw frame bytes: 9-byte header + payload."
  def encode_frame(type, flags, stream_id, payload) do
    <<byte_size(payload)::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  @doc "Pseudo-headers for a GET."
  def get_headers(authority, path) do
    [{":method", "GET"}, {":scheme", "http"}, {":authority", authority}, {":path", path}]
  end

  @doc "Pseudo-headers for a JSON POST (body is sent separately)."
  def post_headers(authority, path) do
    [
      {":method", "POST"},
      {":scheme", "http"},
      {":authority", authority},
      {":path", path},
      {"content-type", "application/json"}
    ]
  end
end
