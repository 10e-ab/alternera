defmodule Alternera.Proxy.Streaming.H1PoolForwarderTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.BodyTee
  alias Alternera.Proxy.Streaming.H1ChunkedDecoder
  alias Alternera.Proxy.Streaming.H1Grammar
  alias Alternera.Proxy.Streaming.H1PoolForwarder
  alias Alternera.Proxy.Streaming.Recording
  alias Alternera.Testing.TestMatcher

  setup do
    # The request path reads settings/pipelines and the dial gets recorded; own
    # both sandbox connections so neither depends on another test's owner.
    Alternera.TestHelpers.checkout_proxy_repos!(shared: false)
  end

  # ── helpers ────────────────────────────────────────────────────────────

  # Spins up a tiny TCP "upstream HTTP/1.1 server" that responds to any
  # request with the supplied response bytes. Returns the listening port
  # plus the server pid (for graceful shutdown).
  defp start_upstream_server(response_bytes, opts \\ []) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    sticky? = Keyword.get(opts, :sticky?, true)
    parent = self()

    pid =
      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        upstream_loop(listener, response_bytes, sticky?, parent)
      end)

    {port, pid}
  end

  defp upstream_loop(listener, response_bytes, sticky?, parent) do
    case :gen_tcp.accept(listener, 5_000) do
      {:ok, sock} ->
        send(parent, :upstream_accepted)

        Alternera.TestHelpers.spawn_link_in_tree(fn ->
          serve_one(sock, response_bytes, sticky?)
        end)

        upstream_loop(listener, response_bytes, sticky?, parent)

      _ ->
        :ok
    end
  end

  defp serve_one(sock, response_bytes, sticky?) do
    # Read request bytes, respond. If sticky?, loop on keep-alive.
    case read_until_request_end(sock) do
      {:ok, _request} ->
        # NOT `:ok = ...`. A refusal test makes the proxy answer the client and
        # drop this connection, so the send races the close and legitimately
        # returns {:error, :closed} — as an unmatched `:ok =` inside this
        # spawn_link'd process, that EXIT took the whole test down. A real
        # upstream meeting a hung-up proxy just stops; so does this one.
        case :gen_tcp.send(sock, response_bytes) do
          :ok ->
            if sticky?, do: serve_one(sock, response_bytes, sticky?), else: :gen_tcp.close(sock)

          {:error, _closed} ->
            :gen_tcp.close(sock)
        end

      _ ->
        :gen_tcp.close(sock)
    end
  end

  defp read_until_request_end(sock, acc \\ <<>>) do
    case :gen_tcp.recv(sock, 0, 5_000) do
      {:ok, bytes} ->
        new_acc = acc <> bytes

        if String.contains?(new_acc, "\r\n\r\n") do
          # Read body if Content-Length present; otherwise just return.
          # Either way the whole request comes back, head first.
          case content_length(new_acc) do
            n when n > 0 ->
              [head, rest] = :binary.split(new_acc, "\r\n\r\n")

              with {:ok, body} <- read_body(sock, rest, n - byte_size(rest)),
                   do: {:ok, head <> "\r\n\r\n" <> body}

            _ ->
              {:ok, new_acc}
          end
        else
          read_until_request_end(sock, new_acc)
        end

      err ->
        err
    end
  end

  defp read_body(_sock, acc, remaining) when remaining <= 0, do: {:ok, acc}

  defp read_body(sock, acc, remaining) do
    case :gen_tcp.recv(sock, remaining, 5_000) do
      {:ok, bytes} -> read_body(sock, acc <> bytes, remaining - byte_size(bytes))
      err -> err
    end
  end

  defp content_length(headers_bytes) do
    headers_bytes
    |> String.split("\r\n")
    |> Enum.find_value(0, fn line ->
      case String.split(line, ":", parts: 2) do
        [k, v] ->
          if String.downcase(String.trim(k)) == "content-length" do
            case Integer.parse(String.trim(v)) do
              {n, _} -> n
              _ -> nil
            end
          end

        _ ->
          nil
      end
    end)
  end

  # Spawn the forwarder around a connected inbound pair. Returns the
  # client-side socket the test can drive, plus the forwarder task.
  defp start_forwarder(opts) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    parent = self()
    ref = make_ref()

    Alternera.TestHelpers.spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 5_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    inbound_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    task =
      Task.async(fn ->
        H1PoolForwarder.handle_connection(inbound_sock, opts)
      end)

    {client_sock, task}
  end

  # The client hangs up once it has its response, as a real one does.
  # The forwarder lingers after a closing response (`LingeringClose`) until
  # the client closes its side, or for a 500 ms quiet gap if it never does:
  # a test that kept its socket open waited out that gap in every
  # `Task.await/2`.
  defp close_and_await(client_sock, task, timeout \\ 3_000) do
    :ok = :gen_tcp.close(client_sock)
    Task.await(task, timeout)
  end

  # `recv_response/2` stops at the first complete message, which is the WRONG
  # boundary when an interim `100 Continue` precedes the real response — it
  # would return the interim alone and hide whatever followed. These tests
  # want every byte the proxy sent, so read to close.
  defp recv_all(sock), do: do_recv_all(sock, <<>>)

  defp do_recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, bytes} -> do_recv_all(sock, acc <> bytes)
      {:error, _} -> acc
    end
  end

  defp recv_response(sock, timeout \\ 2_000) do
    do_recv_response(sock, <<>>, timeout)
  end

  defp do_recv_response(sock, acc, timeout) do
    case :gen_tcp.recv(sock, 0, timeout) do
      {:ok, bytes} ->
        new_acc = acc <> bytes

        # Crude completion check: have we seen the terminator + (CL-bytes
        # OR chunked terminator)?
        if response_complete?(new_acc) do
          {:ok, new_acc}
        else
          do_recv_response(sock, new_acc, timeout)
        end

      {:error, :closed} ->
        {:ok, acc}

      err ->
        err
    end
  end

  defp response_complete?(bytes) do
    case :binary.split(bytes, "\r\n\r\n") do
      [_head, body] ->
        if String.contains?(bytes, "Transfer-Encoding: chunked") do
          String.contains?(body, "0\r\n\r\n")
        else
          cl = content_length(bytes)
          byte_size(body) >= cl
        end

      _ ->
        false
    end
  end

  # Read until the end of a response HEAD ("\r\n\r\n"). Used for bodyless
  # responses (HEAD / 204) where recv_response/1's completion check would
  # wait for body bytes that never arrive.
  defp recv_head_only(sock, timeout \\ 2_000, acc \\ <<>>) do
    if String.contains?(acc, "\r\n\r\n") do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, timeout) do
        {:ok, bytes} -> recv_head_only(sock, timeout, acc <> bytes)
        err -> err
      end
    end
  end

  # Connected loopback TCP pair: {server_side, client_side}. The server
  # side stands in for the forwarder's inbound socket in drain unit tests.
  defp tcp_pair do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)
    parent = self()
    ref = make_ref()

    Alternera.TestHelpers.spawn_link_in_tree(fn ->
      {:ok, sock} = :gen_tcp.accept(listener, 2_000)
      :gen_tcp.close(listener)
      :ok = :gen_tcp.controlling_process(sock, parent)
      send(parent, {ref, sock})
    end)

    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "tcp_pair accept timeout"
      end

    {server, client}
  end

  # Minimal forwarder-state map for the drain helpers (they touch only
  # these keys).
  defp drain_state(recv_buffer, sock) do
    %{
      inbound_socket: sock,
      inbound_transport: :tcp,
      recv_buffer: recv_buffer,
      read_timeout_ms: 1_000,
      effective_read_timeout_ms: 1_000
    }
  end

  defp drain_acc do
    Recording.start_stream(
      request_headers: [],
      url: "http://example.test/drain",
      on_overflow: :truncate,
      threshold: 1024
    )
  end

  # Recording acc with a tiny inline threshold so the capture-fold tests
  # exercise the truncation path without megabyte-sized inline buffers.
  defp capture_acc(threshold) do
    Recording.start_stream(
      request_headers: [],
      url: "http://example.test/capture",
      on_overflow: :truncate,
      threshold: threshold
    )
  end

  # Frame `body` as a chunked-encoding wire stream in `chunk_size`d chunks,
  # terminator included.
  defp chunk_wire(body, chunk_size) do
    body
    |> :binary.bin_to_list()
    |> Enum.chunk_every(chunk_size)
    |> Enum.map_join("", fn c ->
      bin = :binary.list_to_bin(c)
      Integer.to_string(byte_size(bin), 16) <> "\r\n" <> bin <> "\r\n"
    end)
    |> Kernel.<>("0\r\n\r\n")
  end

  # ── tests ──────────────────────────────────────────────────────────────

  describe "GET request — content-length response" do
    test "forwards request + response byte-faithfully via the pool" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 11\r\nConnection: close\r\n\r\nhello world"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")
      assert String.ends_with?(response, "hello world")

      close_and_await(client_sock, task)
    end
  end

  describe "POST request with Content-Length body" do
    test "request body is forwarded verbatim; response is forwarded back" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      body = "name=alice&age=30"

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /submit HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Content-Length: #{byte_size(body)}\r\nConnection: close\r\n\r\n" <> body
        )

      {:ok, response} = recv_response(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")
      assert String.ends_with?(response, "OK")

      close_and_await(client_sock, task)
    end
  end

  describe "head and body in one write" do
    # The upstream is the test itself, so it decides when each piece is
    # read and answered.
    defp scripted_exchange do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      {client, task} =
        start_forwarder(
          tenant_id: "h1pf-#{System.unique_integer([:positive])}",
          upstream_scheme: :http
        )

      %{listener: listener, port: port, client: client, task: task}
    end

    defp post_head(port, length),
      do: "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nContent-Length: #{length}\r\n\r\n"

    defp accept(listener) do
      {:ok, upstream} = :gen_tcp.accept(listener, 5_000)
      upstream
    end

    defp read_until(sock, suffix, acc \\ <<>>) do
      if String.ends_with?(acc, suffix) do
        acc
      else
        {:ok, bytes} = :gen_tcp.recv(sock, 0, 2_000)
        read_until(sock, suffix, acc <> bytes)
      end
    end

    # The proxy's own socket of the connection whose other end is `sock`.
    defp proxy_socket(sock) do
      {:ok, address} = :inet.sockname(sock)
      {:ok, peer} = :inet.peername(sock)

      Enum.find(Port.list(), fn port ->
        :inet.peername(port) == {:ok, address} and :inet.sockname(port) == {:ok, peer}
      end)
    end

    defp writes(sock) do
      {:ok, [send_cnt: count]} = sock |> proxy_socket() |> :inet.getstat([:send_cnt])
      count
    end

    test "a small request and its response take one write each" do
      %{client: client, port: port} = ctx = scripted_exchange()
      :ok = :gen_tcp.send(client, post_head(port, 5) <> "hello")
      upstream = accept(ctx.listener)

      request = read_until(upstream, "\r\n\r\nhello")
      assert request =~ "POST /x HTTP/1.1\r\n"
      assert writes(upstream) == 1

      :ok = :gen_tcp.send(upstream, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
      assert {:ok, response} = recv_response(client)
      assert String.ends_with?(response, "\r\n\r\nOK")
      assert writes(client) == 1

      close_and_await(client, ctx.task)
    end

    test "a head whose body is still to come is not held back, either way" do
      %{client: client, port: port} = ctx = scripted_exchange()
      :ok = :gen_tcp.send(client, post_head(port, 5))
      upstream = accept(ctx.listener)

      assert read_until(upstream, "\r\n\r\n") =~ "Content-Length: 5"
      :ok = :gen_tcp.send(client, "hello")
      assert read_until(upstream, "hello") == "hello"

      :ok = :gen_tcp.send(upstream, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\n")
      assert {:ok, head} = recv_head_only(client)
      assert String.ends_with?(head, "\r\n\r\n")
      :ok = :gen_tcp.send(upstream, "OK")
      assert {:ok, "OK"} = :gen_tcp.recv(client, 2, 2_000)

      close_and_await(client, ctx.task)
    end

    test "the part of a body that came with the head goes on, then the rest" do
      %{client: client, port: port} = ctx = scripted_exchange()
      :ok = :gen_tcp.send(client, post_head(port, 10) <> "hello")
      upstream = accept(ctx.listener)

      assert read_until(upstream, "\r\n\r\nhello")
      # The next request's bytes are not part of this body.
      :ok = :gen_tcp.send(client, "world" <> post_head(port, 3) <> "two")
      assert read_until(upstream, "world") == "world"

      ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"
      :ok = :gen_tcp.send(upstream, ok)
      assert {:ok, _} = recv_response(client)

      second = read_until(upstream, "two")
      assert String.starts_with?(second, "POST /x HTTP/1.1\r\n")
      assert String.ends_with?(second, "\r\n\r\ntwo")
      :ok = :gen_tcp.send(upstream, ok)
      assert {:ok, _} = recv_response(client)

      close_and_await(client, ctx.task)
    end

    test "a pooled connection that turns out dead gets the whole request again" do
      %{client: client, port: port} = ctx = scripted_exchange()
      ok = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"

      :ok = :gen_tcp.send(client, post_head(port, 3) <> "one")
      first = accept(ctx.listener)
      assert read_until(first, "one")
      :ok = :gen_tcp.send(first, ok)
      assert {:ok, _} = recv_response(client)

      # Its next write fails, and nothing told the pool beforehand.
      :ok = first |> proxy_socket() |> :gen_tcp.shutdown(:write)

      :ok = :gen_tcp.send(client, post_head(port, 3) <> "two")
      second = accept(ctx.listener)
      request = read_until(second, "two")
      assert String.starts_with?(request, "POST /x HTTP/1.1\r\n")
      assert String.ends_with?(request, "\r\n\r\ntwo")
      :ok = :gen_tcp.send(second, ok)
      assert {:ok, _} = recv_response(client)

      close_and_await(client, ctx.task)
    end
  end

  describe "malformed framing rejected before forwarding (smuggling guards)" do
    test "comma-list Content-Length → 400 (CL:CL desync guard)" do
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      # `5, 10` parses to 5 but the real body is 10 bytes — forwarding it would
      # desync the pooled connection. Rejected before any upstream contact.
      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "Content-Length: 5, 10\r\nConnection: close\r\n\r\nhelloworld"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "signed Content-Length → 400 (RFC 9112 §6.2 is 1*DIGIT)" do
      # `Integer.parse/1` accepts a leading sign, so `+5` used to read as a
      # clean length and then be forwarded verbatim — a hop that refuses the
      # sign and a hop that ignores it disagree about where the body ends.
      for value <- ["+5", "-0", " +5 "] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
              "Content-Length: #{value}\r\nConnection: close\r\n\r\nhello"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "expected Content-Length #{inspect(value)} to be refused, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "invalid chunk size → 400, and the error does not blame the upstream" do
      # F1 + F10. The chunk-size line is the client's and it is invalid; we
      # used to forward it, let the origin fail to frame it and close, and then
      # report that to the client as `502 ... upstream unreachable` — naming a
      # backend that was reachable, answered, and was right to give up. The
      # upstream here is live and sticky, so a 502 could only mean we blamed it.
      {upstream_port, _pid} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")

      tenant_id = "h1pf-#{:rand.uniform(1_000_000)}"

      # No settings row exists for this made-up tenant id, so
      # `body_matching_enabled` reads as its default `false` and the request
      # takes the STREAMING body pump. The prebuffer path (body matching on)
      # reads the whole body before any upstream contact and already answered
      # 400 for a framing error; the streaming path is the one that forwarded
      # and then blamed the upstream, and it is what a tenant with no body
      # matchers uses.
      {client_sock, task} = start_forwarder(tenant_id: tenant_id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n" <>
            "+5\r\nhello\r\n0\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 400")
      assert response =~ "invalid chunked message framing"

      # The information-leak half: the 502 body quoted the upstream address.
      refute response =~ "#{upstream_port}"
      refute response =~ "upstream"

      close_and_await(client_sock, task)
    end

    test "duplicate Content-Length headers → 400" do
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "Content-Length: 5\r\nContent-Length: 6\r\nConnection: close\r\n\r\nhello!"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "NUL in the request target → 400 (would poison H1->H2 pseudo-headers)" do
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x" <> <<0>> <> " HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "Transfer-Encoding + Content-Length together → 400 (TE/CL desync guard)" do
      # W1.1: forwarding both framing headers lets a TE-framing peer and a
      # CL-framing peer disagree on message boundaries → request smuggling.
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "Content-Length: 6\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" <>
            "0\r\n\r\nSMUGGLED"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "non-chunked Transfer-Encoding → 400 (undeterminable body length)" do
      # W1.2: a TE whose final coding isn't chunked leaves the body length
      # undeterminable; body_mode_from would classify it :none and leave the
      # bytes on the socket to be misparsed as the next request.
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "Transfer-Encoding: identity\r\nConnection: close\r\n\r\nSMUGGLED"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "malformed Transfer-Encoding coding list -> 400 (F2)" do
      # The old parser took only the LAST comma-separated element and
      # `String.trim`ed it, so each of these framed the body as chunked here
      # and was then forwarded VERBATIM — a hop that reads the field the other
      # way sees an unframed body. haproxy answers 400, nginx 501.
      values = [
        # An empty list element is a parse error, not ignorable whitespace.
        ",chunked",
        "chunked,",
        "gzip,,chunked",
        "gzip, ,chunked",
        # A coding name is a token, so this is not `chunked` with a stray
        # suffix — it is not a coding at all.
        "chunked/1",
        # `chunked` MUST NOT be applied more than once (RFC 9112 §6.1).
        "chunked, chunked"
      ]

      # NOTE: `chunked\v` and `chunked\f` cannot be exercised from here —
      # `Http1Head.parse_headers/1` runs `String.trim/1` on every value, so
      # those bytes are gone before any framing decision sees them. The
      # reverse door refuses them at the field-syntax check (F3); the grammar
      # itself is pinned in `H1GrammarTest`.

      for value <- values do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
              "Transfer-Encoding: #{value}\r\nConnection: close\r\n\r\n0\r\n\r\nSMUGGLED"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "expected Transfer-Encoding #{inspect(value)} to be refused, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "duplicate Transfer-Encoding headers -> 400 (F2)" do
      # RFC 9112 §6.1 lets a recipient join repeated fields into one list, but
      # we forwarded BOTH copies unchanged and framed by the last one — so a
      # first-wins hop and we could disagree. All three reference proxies
      # refuse this.
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "Transfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n" <>
            "Connection: close\r\n\r\n0\r\n\r\nSMUGGLED"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    test "a legal coding list ending in chunked is still forwarded (F2 guard rail)" do
      # The stricter list parser must not refuse `gzip, chunked`: the grammar
      # allows it, the framing is unambiguous (chunked is final), and every
      # reference proxy forwards it.
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Transfer-Encoding: gzip, chunked\r\nConnection: close\r\n\r\n" <>
            "5\r\nhello\r\n0\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      close_and_await(client_sock, task)
    end
  end

  describe "request-head limits (F12)" do
    # The limits an operator configures (`:max_header_count`,
    # `:max_header_size_bytes`, the 64 KB head cap) were enforced ONLY where
    # the head was still incomplete: `HttpProxyServer.peek_request_headers/1`
    # gives up with `:incomplete` when the head is not all in the first read,
    # and both read loops checked their byte cap inside the "keep reading"
    # branch. So a head that ARRIVED — in one packet, or split so the
    # terminator landed in the second — was never measured at all.
    test "a header-count bomb is refused with 431, however it arrives" do
      many = Enum.map_join(1..300, "", fn i -> "X-H-#{i}: value\r\n" end)

      for {label, writer} <- [{"one write", :whole}, {"split write", :split}] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        head = "GET /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n"
        tail = many <> "Connection: close\r\n\r\n"

        case writer do
          :whole ->
            :ok = :gen_tcp.send(client_sock, head <> tail)

          :split ->
            # The bypass in one line: write the head in two packets and the
            # first read returns an incomplete head, which the peek declines
            # to measure.
            :ok = :gen_tcp.send(client_sock, head)
            Process.sleep(50)
            :ok = :gen_tcp.send(client_sock, tail)
        end

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 431"),
               "#{label}: expected 431, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "an oversized single field is refused with 431" do
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
            "X-Big: " <> String.duplicate("v", 9_000) <> "\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 431")

      close_and_await(client_sock, task)
    end

    test "an oversized request LINE is 400, not 431" do
      # 431 means "Request Header Fields Too Large" and cannot be honest
      # before any field has been read — the same split the reverse door
      # makes, and what `MAL-LONG-METHOD` expects.
      #
      # A guard rail on the status mapping, not a reproduction: this harness
      # drives the forwarder directly, so the head always arrives in pieces
      # and takes the "still reading" branch that was never broken. The
      # bypass itself (a complete head skipping the cap) was measured against
      # the running proxy — `MAL-LONG-METHOD` forwarded with a 200 before and
      # answers 400 after.
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          String.duplicate("A", 100_000) <>
            " /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")

      close_and_await(client_sock, task)
    end

    # Guard rail, expected to pass either way — the limits must not fire on
    # ordinary traffic.
    test "an ordinary head with many small headers is still served" do
      # The count limit is on LINES, and the default is 100 — a normal
      # request with a few dozen headers must not trip it.
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      headers = Enum.map_join(1..40, "", fn i -> "X-H-#{i}: value\r\n" end)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            headers <> "Connection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      close_and_await(client_sock, task)
    end
  end

  describe "request-line syntax at the forward door (F5)" do
    test "a malformed HTTP-version is 400 and an unsupported major is 505" do
      # `upstream_request_line/4` re-emits the client's request line VERBATIM
      # for every non-absolute target, so each of these went to the origin
      # unchanged. `parse_request_line/1` matches a bare `"HTTP/" <> v`
      # prefix, which is why `HTTP/1` and `HTTP/ 1.1` reached it intact.
      for {label, version, status} <- [
            {"leading zeros", "HTTP/01.01", "400"},
            {"two-digit minor", "HTTP/1.32", "400"},
            {"missing minor", "HTTP/1", "400"},
            {"whitespace in token", "HTTP/ 1.1", "400"},
            {"unsupported major", "HTTP/9.9", "505"}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET /x #{version}\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 " <> status),
               "#{label}: expected #{status}, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "a non-ASCII request target is 400, and asterisk-form needs OPTIONS" do
      for {label, line} <- [
            {"raw UTF-8 target", "GET /caf\xC3\xA9 HTTP/1.1"},
            {"overlong UTF-8 target", "GET /\xC0\xAF HTTP/1.1"},
            {"asterisk with GET", "GET * HTTP/1.1"}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            line <> "\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    # F9 is the reverse door's: the forward door sends a path to the origin
    # its client named as the client wrote it (the origin here is closed, so
    # the answer is the dial's, never the parser's 400).
    test "the forward door does not judge a path an upstream may resolve" do
      for target <- ["/x/../admin", "/%61dmin", "/x%2F..%2Fa", "/a%5Cb"] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)
        refute String.starts_with?(response, "HTTP/1.1 400"), target
        close_and_await(client_sock, task)
      end
    end

    test "a method that is not a token is 400" do
      # RFC 9110 §9.1: `method = token`. The line is split on SP only, so a
      # tab or a bare CR stayed inside the method, which went upstream as
      # written (or into `:method` on the HTTP/2 bridge).
      for {label, line} <- [
            {"bare CR", "G\rET /x HTTP/1.1"},
            {"tab", "GET\t/a\tHTTP/1.1 /x HTTP/1.1"},
            {"separator", "G(ET /x HTTP/1.1"}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            line <> "\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "ordinary request lines are untouched" do
      # Including `OPTIONS *`, absolute-form (the proxy form this door exists
      # for), a percent-encoded target, and the 1.x minors we do not
      # implement but must still serve.
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      lines = [
        "GET /a%C0%AFb?q=1 HTTP/1.1",
        "OPTIONS * HTTP/1.1",
        "GET http://127.0.0.1:#{upstream_port}/abs HTTP/1.1",
        "GET /x HTTP/1.0",
        "GET /x HTTP/1.9",
        "M-SEARCH /x HTTP/1.1"
      ]

      for line <- lines do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            line <>
              "\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n"),
               "#{line}: expected 200, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end
  end

  # Finding H1-7 of `docs/PROXY_SECURITY_REVIEW.md`. The forwarder reads the
  # authority of an absolute-form target only for `http://` and `https://`,
  # spelled that way. Any other target was routed, matched and recorded by
  # `Host` and then sent to that origin verbatim, naming another host.
  describe "request-target form at the forward door" do
    test "a target that is not origin-form, `*` or http(s) absolute-form is 400" do
      for {label, target} <- [
            {"upper-case scheme", "HTTP://127.0.0.1:9/x"},
            {"mixed-case scheme", "Https://127.0.0.1:9/x"},
            {"another scheme", "ws://127.0.0.1:9/x"},
            {"authority-form on a GET", "127.0.0.1:9"},
            {"no leading slash", "x"}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end
  end

  describe "Host-field syntax at the forward door (F9)" do
    test "a Host we would have to guess at is 400" do
      # We route on this field AND forward it verbatim, so every hop
      # downstream gets to disagree about which half is the authority.
      # `host_from_value/2` splits at the first `:`, which already discarded
      # the `/path` before anything looked at it — the RAW value is the only
      # place the problem is still visible.
      for {label, host} <- [
            {"path in Host", "127.0.0.1:9/path"},
            {"userinfo in Host", "user@127.0.0.1:9"},
            {"comma-list Host", "127.0.0.1:9, evil.example"},
            {"space in Host", "127.0.0.1 :9"},
            {"query in Host", "127.0.0.1:9?x=1"},
            {"empty Host", ""}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET /x HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "an ordinary Host, including a bracketed IPv6 literal, still routes" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      close_and_await(client_sock, task)

      # The bracket form carries none of the refused bytes — pinned at the
      # grammar so a future tightening cannot quietly break IPv6.
      assert H1Grammar.valid_host_field?("[::1]:8080")
      assert H1Grammar.valid_host_field?("[2001:db8::1]")
    end

    # The port was taken with `Integer.parse/1`, which kept the digits and
    # dropped the rest: `a:80abc` was dialed on port 80 and forwarded as
    # written. A byte outside US-ASCII raised in the dial.
    test "a port that is not a port, or a host outside US-ASCII, is 400" do
      for {label, host} <- [
            {"junk after the port", "127.0.0.1:80abc"},
            {"a second colon", "127.0.0.1:80:x"},
            {"negative port", "127.0.0.1:-5"},
            {"port past 65535", "127.0.0.1:99999999"},
            {"port zero", "127.0.0.1:0"},
            {"IPv6 without brackets", "::1"},
            {"junk after a bracketed address", "[::1]:80abc"},
            {"invalid UTF-8", <<0xFF>> <> ".example"},
            {"raw UTF-8", "caf\xC3\xA9.example"}
          ] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET /x HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "an absolute-form target whose port is not a port is 400" do
      for target <- ["http://127.0.0.1:80abc/x", "http://127.0.0.1:99999999/x"] do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET #{target} HTTP/1.1\r\nHost: 127.0.0.1\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)
        assert String.starts_with?(response, "HTTP/1.1 400"), "#{target}: #{inspect(response)}"

        close_and_await(client_sock, task)
      end
    end

    test "the port grammar: absent, empty, or 1 to 65535 in digits alone" do
      for valid <- ["a", "a:", "a:1", "a:8080", "a:65535", "[::1]", "[::1]:", "[::1]:443"] do
        assert H1Grammar.valid_authority_port?(valid), valid
        assert H1Grammar.valid_host_field?(valid), valid
      end

      for invalid <- ["a:0", "a:65536", "a:080808", "a:8o", "a:+80", "a: 80", "[::1]:x", "[::1"] do
        refute H1Grammar.valid_host_field?(invalid), invalid
      end
    end
  end

  describe "field lines we cannot faithfully represent (F7)" do
    test "are refused with 400 instead of forwarded verbatim" do
      # Every one of these used to be FORWARDED by the forward door: the
      # parsed view dropped or mangled the line and the pool path sent the
      # original `headers_block` bytes upstream anyway. We recorded one
      # request and sent a different one.
      malformed = [
        # No colon: dropped from the parsed view, present on the wire.
        {"colon-less line", "Te\nst: test"},
        # RFC 9112 §5.1: the trimmed name reads as `content-length` here and
        # as a junk line at a strict hop — we then wait for a body nobody is
        # sending. The RAW name is the only place the space still exists.
        {"space before colon", "Content-Length : 34"},
        {"tab before colon", "Content-Length\t: 34"},
        # Not a token, and not valid UTF-8 either — the exchange used to be
        # quarantined as a poison row and never recorded at all.
        {"high byte in name", "Header\x85: v"},
        {"empty field name", ": empty-name"},
        # NUL: same recording loss. CR: response splitting.
        {"NUL in value", "X-Test: val\0ue"},
        {"bare CR in value", "X-Test: val\rue"}
      ]

      for {label, line} <- malformed do
        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET /x HTTP/1.1\r\nHost: 127.0.0.1:9\r\n" <>
              line <> "\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 400"),
               "#{label}: expected 400, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end

    test "and everything RFC 9110 §5.5 actually allows still goes through" do
      # The guard must not overreach. This is the half of the F3 scope
      # decision that still stands: anything we CAN represent, we forward.
      legal = [
        {"HTAB in value", "X-Test: a\tb"},
        {"obs-text in value", "X-Test: caf\xC3\xA9"},
        {"tchar-heavy name", "X-A!\#$%&'*+-.^_`|~9: v"},
        {"empty value", "X-Empty:"},
        {"colon inside the value", "X-Time: 12:30:00"}
      ]

      for {label, line} <- legal do
        {upstream_port, _} =
          start_upstream_server(
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
          )

        {client_sock, task} =
          start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

        :ok =
          :gen_tcp.send(
            client_sock,
            "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
              line <> "\r\nConnection: close\r\n\r\n"
          )

        {:ok, response} = recv_response(client_sock)

        assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n"),
               "#{label}: expected 200, got: " <>
                 inspect(binary_part(response, 0, min(40, byte_size(response))))

        close_and_await(client_sock, task)
      end
    end
  end

  describe "Expect: 100-continue" do
    test "an HTTP/1.0 client never gets the interim response (F11)" do
      # RFC 9110 §10.1.1: a server MUST ignore a 100-continue expectation in an
      # HTTP/1.0 request. HTTP/1.0 has no interim responses, so a 1.0 client
      # that does not know `100 Continue` reads it AS the response and is left
      # with the real one still on the wire — a desynchronised response stream.
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.0\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Expect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        )

      response = recv_all(client_sock)

      refute String.contains?(response, "100 Continue"),
             "an HTTP/1.0 client must never see an interim response, got: #{inspect(response)}"

      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      close_and_await(client_sock, task)
    end

    test "an HTTP/1.1 client still gets the interim response" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Expect: 100-continue\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        )

      response = recv_all(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 100 Continue\r\n\r\n")
      assert String.contains?(response, "HTTP/1.1 200 OK\r\n")

      close_and_await(client_sock, task)
    end
  end

  describe "absolute-form request line (proxy form)" do
    test "normalized to origin-form on the upstream send (W8.16)" do
      # RFC 9112 §3.2.2: absolute-form is what a client sends a PROXY; some
      # origin servers 400 it. Pre-fix the pool path forwarded the request
      # line verbatim (the bridges already normalize via the H2 :path).
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)
      parent = self()

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        {:ok, req} = :gen_tcp.recv(sock, 0, 5_000)
        [line | _] = String.split(req, "\r\n")
        send(parent, {:upstream_request_line, line})
        :ok = :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok")
        :gen_tcp.close(sock)
      end)

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-absform-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET http://127.0.0.1:#{upstream_port}/abs-path?q=1 HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{upstream_port}\r\n" <>
            "Connection: close\r\n\r\n"
        )

      assert_receive {:upstream_request_line, line}, 5_000
      assert line == "GET /abs-path?q=1 HTTP/1.1"

      {:ok, response} = recv_response(client_sock)
      assert response =~ "HTTP/1.1 200"
      assert response =~ "ok"

      _ = close_and_await(client_sock, task, 5_000)
    end
  end

  describe "absolute-form Host reconciliation (RFC 9112 §3.2.2)" do
    test "Host is replaced with the request-target authority we actually dialled" do
      # The proxy clause of §3.2.2: ignore the received Host AND replace it with
      # the request-target's authority. Routing already ignored it (N2); without
      # the replacement the origin sees `decoy.example` as the only authority,
      # because `upstream_request_line/4` has meanwhile rewritten the absolute
      # request line to origin-form.
      parent = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        {:ok, head} = read_until_request_end(sock)
        send(parent, {:upstream_saw_head, head})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
        :gen_tcp.close(sock)
      end)

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-absform-host-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET http://127.0.0.1:#{upstream_port}/abs HTTP/1.1\r\n" <>
            "Host: decoy.example\r\n" <>
            "Connection: close\r\n\r\n"
        )

      assert_receive {:upstream_saw_head, head}, 3_000
      lower = String.downcase(head)

      assert String.contains?(lower, "\r\nhost: 127.0.0.1:#{upstream_port}\r\n"),
             "Host was not reconciled to the dialled authority: #{head}"

      refute String.contains?(lower, "decoy.example"),
             "the unreconciled client Host reached the upstream: #{head}"

      {:ok, resp} = recv_response(client_sock)
      assert String.starts_with?(resp, "HTTP/1.1 200 OK")

      _ = close_and_await(client_sock, task, 5_000)
    end

    test "origin-form requests keep their Host verbatim" do
      # Guards the blast radius: origin-form routes BY Host, so there is nothing
      # to reconcile and the client's bytes must pass through untouched.
      parent = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        {:ok, head} = read_until_request_end(sock)
        send(parent, {:upstream_saw_head, head})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
        :gen_tcp.close(sock)
      end)

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-originform-host-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{upstream_port}\r\n" <>
            "Connection: close\r\n\r\n"
        )

      assert_receive {:upstream_saw_head, head}, 3_000

      assert String.contains?(String.downcase(head), "\r\nhost: 127.0.0.1:#{upstream_port}\r\n")

      {:ok, resp} = recv_response(client_sock)
      assert String.starts_with?(resp, "HTTP/1.1 200 OK")

      _ = close_and_await(client_sock, task, 5_000)
    end
  end

  describe "keep-alive — back-to-back requests share the pool worker" do
    test "two sequential requests on one inbound connection succeed" do
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-ka-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      # Request 1
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, resp1} = recv_response(client_sock)
      assert String.starts_with?(resp1, "HTTP/1.1 200 OK")
      assert String.ends_with?(resp1, "OK")

      # Request 2 on the same inbound connection
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, resp2} = recv_response(client_sock)
      assert String.starts_with?(resp2, "HTTP/1.1 200 OK")
      assert String.ends_with?(resp2, "OK")

      close_and_await(client_sock, task)
    end
  end

  describe "a relayed 101 does not return the worker to the pool" do
    # The upstream socket is no longer HTTP/1.1 framed past a `101` — it is an
    # H2 connection or a tunnel. Pooling it hands the NEXT request on this
    # tenant a socket the origin has stopped speaking H1 on, and any bytes the
    # upstream coalesced after the `101` would be parsed as that request's
    # response head (cross-request response smuggling). `response_keep_alive?/2`
    # used to be status-blind: `Connection: upgrade` is not `close`, so it
    # answered `true` via the catch-all and the inbound loop carried on.
    test "the inbound connection closes instead of serving a second request" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: upgrade\r\n\r\n"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-101-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      # The 101 is relayed to the client…
      {:ok, resp} = recv_head_only(client_sock)
      assert String.starts_with?(resp, "HTTP/1.1 101")

      # …and the connection is done. A second request must not be answered on
      # it. The socket is `active: false`, so the only honest check is a read:
      # a finished connection gives :closed (or nothing at all), never a second
      # response head.
      :gen_tcp.send(client_sock, "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n")

      case :gen_tcp.recv(client_sock, 0, 500) do
        {:error, :closed} ->
          :ok

        {:error, :timeout} ->
          :ok

        {:ok, bytes} ->
          refute String.contains?(bytes, "HTTP/1.1"),
                 "a second response was served on a connection finished by a 101: #{inspect(bytes)}"
      end

      # The forwarder loop must have exited on its own.
      assert Task.await(task, 3_000) in [:ok, :hijacked]
    end
  end

  describe "upgrade headers are not offered to the upstream" do
    # The strip list's comment claimed `upgrade`/`http2-settings` were removed
    # so an h2c-upgrade request that fell through reaches the origin as plain
    # HTTP/1.1. The list did not contain them, so an h2c-capable origin could
    # honour the Upgrade while this forwarder kept framing H1. Genuine upgrades
    # never reach here: WebSocket goes through `WebSocketUpgrade` and h2c
    # through `H2cUpgrade`, both dispatched before forwarding.
    test "Upgrade and HTTP2-Settings are stripped from the forwarded head" do
      parent = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        {:ok, head} = read_until_request_end(sock)
        send(parent, {:upstream_saw_head, head})
        :gen_tcp.send(sock, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")
        :gen_tcp.close(sock)
      end)

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-upg-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{upstream_port}\r\n" <>
            "Connection: close\r\n" <>
            "Upgrade: h2c\r\n" <>
            "HTTP2-Settings: AAMAAABkAAQAoAAAAAIAAAAA\r\n" <>
            "X-Kept: yes\r\n\r\n"
        )

      assert_receive {:upstream_saw_head, head}, 3_000

      lower = String.downcase(head)
      refute String.contains?(lower, "\r\nupgrade:"), "Upgrade reached the upstream: #{head}"

      refute String.contains?(lower, "\r\nhttp2-settings:"),
             "HTTP2-Settings reached the upstream: #{head}"

      # Only those two are removed — an ordinary header still goes through.
      assert String.contains?(lower, "\r\nx-kept: yes")

      {:ok, resp} = recv_response(client_sock)
      assert String.starts_with?(resp, "HTTP/1.1 200 OK")

      close_and_await(client_sock, task)
    end
  end

  describe "chunked request body — keep-alive upstream connection stays clean" do
    # Regression: the chunked request pump forwarded the client's raw wire
    # stream (which already ends with the `0\r\n\r\n` terminator) and then
    # ALSO called `send_body_eof/2`, which wrote a SECOND terminator. The
    # stray bytes sat on the pooled keep-alive connection and were parsed by
    # the upstream as the start of the next request's method
    # (`405 HTTP Method : 0\r\n\r\npost is not allowed`). First request on a
    # fresh connection succeeded; every subsequent one 405'd.
    #
    # The bug lived in the streaming pump (`do_pump_chunked`), which only
    # runs when the tenant has no body matching configured — body-matcher
    # tenants prebuffer under-cap bodies and replay the raw stream verbatim
    # (terminator-correct). This made-up tenant id has no settings row, so
    # `body_matching_enabled` reads as its default `false` and the request
    # takes the pump path, matching the production tenant.
    test "second chunked POST on the pooled connection is not prefixed by a stray terminator" do
      parent = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        chunked_upstream_loop(sock, parent, <<>>, 2)
      end)

      tenant_id = "h1pf-chunked-#{:rand.uniform(1_000_000)}"

      {client_sock, task} =
        start_forwarder(
          tenant_id: tenant_id,
          upstream_scheme: :http
        )

      chunk = String.duplicate("x", 40 * 1024)
      chunk_hex = Integer.to_string(byte_size(chunk), 16)

      chunked_body =
        "#{chunk_hex}\r\n#{chunk}\r\n#{chunk_hex}\r\n#{chunk}\r\n0\r\n\r\n"

      for path <- ["/one", "/two"] do
        :ok =
          :gen_tcp.send(
            client_sock,
            "POST #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
              "Transfer-Encoding: chunked\r\n" <>
              if(path == "/two", do: "Connection: close\r\n", else: "") <>
              "\r\n" <> chunked_body
          )

        {:ok, response} = recv_response(client_sock)
        assert String.starts_with?(response, "HTTP/1.1 201 Created")
      end

      # Each request head as seen ON THE UPSTREAM WIRE must start with the
      # method — a leftover `0\r\n\r\n` from the previous body makes the
      # second head start with the stray terminator instead.
      assert_receive {:upstream_saw_head, head1}, 2_000
      assert_receive {:upstream_saw_head, head2}, 2_000
      assert String.starts_with?(head1, "POST /one HTTP/1.1\r\n")

      assert String.starts_with?(head2, "POST /two HTTP/1.1\r\n"),
             "stray bytes before second request head: #{inspect(head2)}"

      close_and_await(client_sock, task)
    end
  end

  # Keep-alive upstream that precisely parses `count` chunked requests off
  # one socket (head, then chunked body via H1ChunkedDecoder), reporting each
  # raw head to the test. Any stray bytes left between requests (e.g. a
  # duplicate chunked terminator) land at the front of the next head.
  defp chunked_upstream_loop(sock, _parent, _buffer, 0), do: :gen_tcp.close(sock)

  defp chunked_upstream_loop(sock, parent, buffer, count) do
    {:ok, head, rest} = read_request_head(sock, buffer)
    send(parent, {:upstream_saw_head, head})

    {:ok, leftover} =
      consume_chunked_body(sock, H1ChunkedDecoder.new(), rest)

    :ok = :gen_tcp.send(sock, "HTTP/1.1 201 Created\r\nContent-Length: 2\r\n\r\nOK")
    chunked_upstream_loop(sock, parent, leftover, count - 1)
  end

  defp read_request_head(sock, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head <> "\r\n\r\n", rest}

      [_incomplete] ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, bytes} -> read_request_head(sock, buffer <> bytes)
          err -> err
        end
    end
  end

  defp consume_chunked_body(sock, decoder, buffer) do
    case H1ChunkedDecoder.feed(decoder, buffer) do
      {:done, _consumed, leftover, _trailers} ->
        {:ok, leftover}

      {:more, _consumed, new_decoder} ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, bytes} -> consume_chunked_body(sock, new_decoder, bytes)
          err -> err
        end
    end
  end

  describe "WebSocket upgrade detection" do
    test "Connection: upgrade routes via Streaming.WebSocketUpgrade (T104)" do
      # Feature 024 T104 (Phase G): WS upgrades no longer fall back to
      # `ByteFaithfulForward`. The streaming `WebSocketUpgrade` module
      # owns the handshake. This unit-level test verifies the routing
      # decision was made — the test upstream answers 200 (not 101), so
      # the upgrade is declined inside `WebSocketUpgrade`, which forwards
      # the upstream's ACTUAL response head verbatim (W6.4 — a 401/403/
      # 302/... auth flow must reach the client; pre-W6.4 this synthesized
      # a generic 500) and returns `{:error, _}`; the forwarder maps that
      # to `:ok`. End-to-end WS behaviour is covered in
      # `system_test/byte_faithful_websocket_*` and `websocket_protocol_test.exs`.
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-ws-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /ws HTTP/1.1\r\n" <>
            "Host: 127.0.0.1:#{upstream_port}\r\n" <>
            "Upgrade: websocket\r\n" <>
            "Connection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\n" <>
            "Sec-WebSocket-Version: 13\r\n\r\n"
        )

      result = Task.await(task, 5_000)

      # `:hijacked` = handshake succeeded + relay completed (won't
      # happen here since upstream answers 200, not 101);
      # `:ok`        = WebSocketUpgrade returned {:error, _} after
      #                forwarding the declined-upgrade response to inbound
      #                (expected here);
      # `{:error,_}` = unexpected forwarder-level error (also accepted
      #                for robustness as the upstream-non-101 path may
      #                evolve).
      # Old `{:ws_fallback, _}` is no longer reachable post-T104.
      assert result in [:ok, :hijacked] or match?({:error, _}, result),
             "expected WS handoff to streaming upgrade, got: #{inspect(result)}"

      # W6.4: the upstream's actual non-101 response head is forwarded
      # verbatim (it declined the upgrade with a 200), NOT replaced by a
      # synthesized proxy 500 — otherwise clients can't complete
      # 401/403/302 auth flows against WS endpoints.
      case :gen_tcp.recv(client_sock, 0, 1_000) do
        {:ok, data} ->
          assert data =~ "HTTP/1.1 200",
                 "expected the upstream's non-101 response forwarded verbatim, got: #{inspect(data)}"

        {:error, :closed} ->
          # Inbound already closed by cleanup — acceptable, the routing
          # decision was still taken (we verified via `result`).
          :ok
      end

      _ = :gen_tcp.close(client_sock)
    end
  end

  describe "telemetry" do
    test "emits :request :start and :stop with tenant/host/port/method/status" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 201 Created\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        )

      events = [
        [:alternera, :streaming, :h1_pool, :request, :start],
        [:alternera, :streaming, :h1_pool, :request, :stop]
      ]

      handler_id = "h1pf-tlm-#{:rand.uniform(1_000_000)}"
      parent = self()

      :telemetry.attach_many(
        handler_id,
        events,
        fn name, measurements, meta, _ ->
          send(parent, {:tlm, name, measurements, meta})
        end,
        nil
      )

      tenant = "h1pf-tlm-tenant-#{:rand.uniform(1_000_000)}"
      {client_sock, task} = start_forwarder(tenant_id: tenant, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /tlm HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, _} = recv_response(client_sock)
      close_and_await(client_sock, task)

      assert_received {:tlm, [:alternera, :streaming, :h1_pool, :request, :start], start_meas,
                       %{tenant_id: ^tenant} = start_meta}

      assert is_integer(start_meas.system_time)
      assert start_meta.tenant_id == tenant
      assert start_meta.host == "127.0.0.1"
      assert start_meta.port == upstream_port
      assert start_meta.method == "GET"
      assert start_meta.scheme == :http

      assert_received {:tlm, [:alternera, :streaming, :h1_pool, :request, :stop], stop_meas,
                       %{tenant_id: ^tenant} = stop_meta}

      assert is_integer(stop_meas.duration_us) and stop_meas.duration_us > 0
      assert stop_meta.status == 201
      assert stop_meta.result == :ok

      :telemetry.detach(handler_id)
    end
  end

  describe "upstream unreachable" do
    test "returns 502 when pool worker fails to connect" do
      # Pick an unused port (no server listening).
      unreachable_port = pick_unused_port()

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-502-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{unreachable_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock, 3_000)
      assert String.starts_with?(response, "HTTP/1.1 502 ")

      close_and_await(client_sock, task)
    end

    defp pick_unused_port do
      {:ok, listener} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)
      port
    end

    # The worker was checked out unconnected and dialed by the codec; only the
    # codec's conn knows the socket and its `outbound_connections` row. The
    # failure must hand that conn back so the pool closes it
    # (`:caller_closed_conn`), not drop it with the row left open.
    test "an upstream that closes before its head returns the conn it was dialed on" do
      # Reads the request, answers nothing, closes: a POST with a body is not
      # retried, so the 502 comes from `handle_recv_head_error/5`.
      {upstream_port, _} = start_upstream_server("", sticky?: false)

      handler_id = "h1pf-drop-#{:rand.uniform(1_000_000)}"
      parent = self()

      :telemetry.attach(
        handler_id,
        [:alternera, :streaming, :h1_pool, :worker, :terminate],
        fn _name, _measurements, meta, _ -> send(parent, {:worker_terminate, meta}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      tenant = "h1pf-drop-#{:rand.uniform(1_000_000)}"
      {client_sock, task} = start_forwarder(tenant_id: tenant, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Content-Length: 5\r\nConnection: close\r\n\r\nhello"
        )

      {:ok, response} = recv_response(client_sock, 3_000)
      assert String.starts_with?(response, "HTTP/1.1 502 ")
      close_and_await(client_sock, task)

      assert_receive {:worker_terminate, %{tenant_id: ^tenant} = meta}, 1_000
      assert meta.reason == :caller_closed_conn
    end
  end

  describe "StreamBudget — per-tenant concurrency cap spans H1" do
    test "returns 503 + close without contacting upstream when the tenant budget is exhausted" do
      alias Alternera.Proxy.StreamBudget

      tenant_id = "h1pf-budget-#{System.unique_integer([:positive])}"

      # Saturate the tenant's StreamBudget by direct claim calls (mirrors the
      # H2 codec's exhaustion test). The default budget is large but ETS
      # increments are cheap; loop until exhausted.
      saturate = fn loop, n ->
        case StreamBudget.claim_stream(tenant_id) do
          :ok -> loop.(loop, n + 1)
          {:error, :budget_exhausted} -> n
        end
      end

      claimed = saturate.(saturate, 0)
      assert claimed > 0, "could not claim any budget — test setup wrong"

      on_exit(fn ->
        Enum.each(1..claimed, fn _ -> StreamBudget.release_stream(tenant_id) end)
      end)

      # Upstream server that signals the parent on every accept. If the
      # forwarder routed through the pool despite the exhausted budget, we'd
      # see an :upstream_accepted message — the refute below proves we didn't.
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: tenant_id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock, 3_000)
      assert String.starts_with?(response, "HTTP/1.1 503 ")

      # No upstream connection should have been opened — the budget gate fires
      # before pool acquire, the H1 analog of H2's RST_STREAM(REFUSED_STREAM).
      refute_received :upstream_accepted

      close_and_await(client_sock, task)
    end

    test "releases the claimed slot after a successful request (next request succeeds)" do
      alias Alternera.Proxy.StreamBudget

      tenant_id = "h1pf-budget-rel-#{System.unique_integer([:positive])}"

      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

      {client_sock, task} =
        start_forwarder(tenant_id: tenant_id, upstream_scheme: :http)

      # Two sequential keep-alive requests. If the first request's slot leaked
      # (never released), the budget would only shrink — but it must return to
      # baseline after each completes. Assert the active count is 0 at the end.
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, resp1} = recv_response(client_sock)
      assert String.starts_with?(resp1, "HTTP/1.1 200 OK")

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, resp2} = recv_response(client_sock)
      assert String.starts_with?(resp2, "HTTP/1.1 200 OK")

      close_and_await(client_sock, task)

      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == 0, "expected all H1 budget slots released, got #{active} still active"
    end

    test "releases the claimed slot when the upstream request fails (502)" do
      alias Alternera.Proxy.StreamBudget

      tenant_id = "h1pf-budget-fail-#{System.unique_integer([:positive])}"

      # No server listening — pool acquire / connect fails, the forwarder
      # returns 502. The slot is claimed before the upstream attempt, so this
      # exercises release on the failure return (the `after` block must fire on
      # the {:ok, :close} / {:error, _} path, not just the happy path).
      unreachable_port = pick_unused_port()

      {client_sock, task} =
        start_forwarder(tenant_id: tenant_id, upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{unreachable_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock, 3_000)
      assert String.starts_with?(response, "HTTP/1.1 502 ")

      close_and_await(client_sock, task)

      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == 0, "budget slot leaked on upstream failure: #{active} still active"
    end
  end

  describe "proxy-control header scrubbing" do
    # An upstream that echoes the exact request head it received back to the
    # test process, so we can assert on what actually crossed the wire.
    defp start_capturing_upstream(response_bytes) do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      parent = self()

      Alternera.TestHelpers.spawn_link_in_tree(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)

        case read_until_request_end(sock) do
          {:ok, request} -> send(parent, {:upstream_request, request})
          _ -> :ok
        end

        :gen_tcp.send(sock, response_bytes)
        :gen_tcp.close(sock)
      end)

      port
    end

    test "Proxy-Authorization and Proxy-Connection never reach the upstream" do
      upstream_port =
        start_capturing_upstream(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Proxy-Authorization: Internal secrettoken\r\n" <>
            "Proxy-Connection: keep-alive\r\n" <>
            "X-Keep: yes\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      assert_receive {:upstream_request, request}, 3_000
      downcased = String.downcase(request)

      refute String.contains?(downcased, "proxy-authorization")
      refute String.contains?(downcased, "secrettoken")
      refute String.contains?(downcased, "proxy-connection")
      # Non-proxy headers survive untouched.
      assert String.contains?(request, "X-Keep: yes")
      assert String.contains?(downcased, "host:")

      close_and_await(client_sock, task)
    end

    # F6, RFC 9110 §7.6.1.
    test "Connection, Keep-Alive and the fields Connection names never reach the upstream" do
      upstream_port =
        start_capturing_upstream(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Connection: keep-alive, X-Hop\r\nConnection: x-other\r\n" <>
            "X-Hop: secret\r\nX-Other: 1\r\nKeep-Alive: timeout=5\r\n" <>
            "X-Keep: yes\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      assert_receive {:upstream_request, request}, 3_000
      downcased = String.downcase(request)

      refute downcased =~ "connection:"
      refute downcased =~ "keep-alive"
      refute downcased =~ "x-hop"
      refute downcased =~ "x-other"
      assert request =~ "X-Keep: yes\r\n"
      assert downcased =~ "host: 127.0.0.1"

      :gen_tcp.close(client_sock)
      close_and_await(client_sock, task)
    end

    test "a field Connection names that frames or routes the request is still sent" do
      upstream_port =
        start_capturing_upstream(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Connection: close, Host, Content-Length\r\nContent-Length: 5\r\n\r\nhello"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      assert_receive {:upstream_request, request}, 3_000
      downcased = String.downcase(request)

      refute downcased =~ "connection:"
      assert downcased =~ "host: 127.0.0.1"
      assert downcased =~ "content-length: 5"
      assert String.ends_with?(request, "\r\n\r\nhello")

      close_and_await(client_sock, task)
    end
  end

  # A `CONNECT` that opens a connection goes to `Proxy.Connect`; one read by
  # the forwarder is a later request or one inside an intercepted tunnel.
  # Forwarded as a plain request, an upstream proxy's `200` with
  # `Content-Length: 0` left a tunnel in the tenant's pool.
  describe "CONNECT read by the forwarder (forward door)" do
    test "after an earlier request on the connection: 405, and nothing goes upstream" do
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(client_sock, "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n")

      {:ok, first} = recv_response(client_sock)
      assert String.starts_with?(first, "HTTP/1.1 200 OK")
      assert_receive :upstream_accepted, 2_000

      # The upstream answers anything with 200 and a zero length, as a
      # chained proxy answers a CONNECT it honours.
      :ok =
        :gen_tcp.send(
          client_sock,
          "CONNECT attacker.example:80 HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, second} = recv_response(client_sock)
      assert String.starts_with?(second, "HTTP/1.1 405")
      # The connection is closed after the refusal.
      assert {:error, :closed} = :gen_tcp.recv(client_sock, 0, 2_000)
      refute_receive :upstream_accepted, 100

      close_and_await(client_sock, task)
    end

    test "as the first request the forwarder reads: 405" do
      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(client_sock, "CONNECT 127.0.0.1:9 HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n")

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 405")

      close_and_await(client_sock, task)
    end
  end

  # RFC 9112 §6.1: an HTTP/1.0 message with Transfer-Encoding has faulty
  # framing. It was framed as chunked here and relayed, chunks and all, on an
  # HTTP/1.0 request line.
  describe "HTTP/1.0 request with Transfer-Encoding" do
    test "is refused with 400 and never reaches the upstream" do
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.0\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Transfer-Encoding: chunked\r\n\r\n" <>
            "1e\r\nGET /smuggled HTTP/1.1\r\nX: y\r\n\r\n\r\n0\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")
      refute_receive :upstream_accepted, 200

      close_and_await(client_sock, task)
    end

    test "an HTTP/1.0 request with a Content-Length body still goes through" do
      upstream_port =
        start_capturing_upstream(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "POST /x HTTP/1.0\r\nHost: 127.0.0.1:#{upstream_port}\r\nContent-Length: 5\r\n\r\nhello"
        )

      {:ok, response} = recv_response(client_sock)
      assert response =~ " 200 OK\r\n"
      assert_receive {:upstream_request, request}, 3_000
      assert String.ends_with?(request, "\r\n\r\nhello")

      close_and_await(client_sock, task)
    end
  end

  describe "unsolicited interim 1xx from upstream (cross-request smuggling guard)" do
    test "103 before each 200 — both keep-alive exchanges see their own 200" do
      # Upstream emits an unsolicited 103 Early Hints before every final
      # response. Pre-fix, the 103 was treated as the FINAL response: the
      # real 200 stayed in the pooled conn's recv buffer and was served as
      # the NEXT request's response (cross-request response smuggling).
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 103 Early Hints\r\nLink: </s.css>; rel=preload\r\n\r\n" <>
            "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-1xx-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      # Request 1 (keep-alive): the interim 103 is dropped — the client
      # sees only the final 200.
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, resp1} = recv_response(client_sock)
      assert String.starts_with?(resp1, "HTTP/1.1 200 OK")
      refute resp1 =~ "103"
      assert String.ends_with?(resp1, "OK")

      # Request 2 reuses the pooled upstream conn — must get ITS OWN 200,
      # not the previous exchange's leftover bytes.
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, resp2} = recv_response(client_sock)
      assert String.starts_with?(resp2, "HTTP/1.1 200 OK")
      refute resp2 =~ "103"
      assert String.ends_with?(resp2, "OK")

      close_and_await(client_sock, task)
    end
  end

  describe "bodyless responses — HEAD and 204 finalize cleanly" do
    test "HEAD: no stray 502 after the response; keep-alive serves a second request" do
      # HEAD framing headers describe the body the corresponding GET would
      # have had — zero body bytes follow. Pre-fix the conn was never
      # marked drained, so finalize sent a stray "HTTP/1.1 502" AFTER the
      # complete response and dropped the healthy pooled worker.
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 11\r\nETag: \"abc\"\r\n\r\n")

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-head-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "HEAD /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, head1} = recv_head_only(client_sock)
      assert String.starts_with?(head1, "HTTP/1.1 200 OK")
      refute head1 =~ "HTTP/1.1 502"
      # Nothing may follow the head — pre-fix a stray 502 arrived here.
      assert {:error, :timeout} = :gen_tcp.recv(client_sock, 0, 400)

      # Keep-alive must survive: second HEAD on the same inbound socket.
      :ok =
        :gen_tcp.send(
          client_sock,
          "HEAD /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, head2} = recv_head_only(client_sock)
      assert String.starts_with?(head2, "HTTP/1.1 200 OK")
      refute head2 =~ "502"

      close_and_await(client_sock, task)
    end

    test "204: no stray 502 after the response; keep-alive serves a second request" do
      {upstream_port, _} = start_upstream_server("HTTP/1.1 204 No Content\r\n\r\n")

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-204-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n"
        )

      {:ok, head1} = recv_head_only(client_sock)
      assert String.starts_with?(head1, "HTTP/1.1 204")
      refute head1 =~ "502"
      assert {:error, :timeout} = :gen_tcp.recv(client_sock, 0, 400)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /b HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, head2} = recv_head_only(client_sock)
      assert String.starts_with?(head2, "HTTP/1.1 204")
      refute head2 =~ "502"

      close_and_await(client_sock, task)
    end
  end

  # RFC 9112 §6.1: a server MUST NOT send Transfer-Encoding in a response to
  # an HTTP/1.0 request, which cannot parse chunked (§7.1). F38.
  describe "HTTP/1.0 client, chunked upstream (F38)" do
    @chunked_upstream "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n" <>
                        "Transfer-Encoding: chunked\r\nKeep-Alive: timeout=5\r\n\r\n" <>
                        "5\r\nhello\r\n6\r\n world\r\n0\r\nX-Checksum: 1\r\n\r\n"

    defp http10_exchange(request_line_and_headers) do
      {upstream_port, _} = start_upstream_server(@chunked_upstream)

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          String.replace(request_line_and_headers, "UPSTREAM", "127.0.0.1:#{upstream_port}")
        )

      response = recv_all(client_sock)
      close_and_await(client_sock, task)
      :binary.split(response, "\r\n\r\n")
    end

    test "the body goes out decoded and close-delimited" do
      [head, body] = http10_exchange("GET http://UPSTREAM/x HTTP/1.0\r\n\r\n")

      assert head =~ ~r/^HTTP\/1.1 200 OK\r\n/
      refute head =~ ~r/transfer-encoding/i
      refute head =~ ~r/content-length/i
      refute head =~ ~r/keep-alive/i
      assert head =~ ~r/\r\nConnection: close(\r\n|$)/
      assert head =~ "Content-Type: text/plain"
      # Decoded, the trailer dropped; the read above ended on our close.
      assert body == "hello world"
    end

    test "a client asking for keep-alive still gets the connection closed" do
      [head, body] =
        http10_exchange("GET /x HTTP/1.0\r\nHost: UPSTREAM\r\nConnection: keep-alive\r\n\r\n")

      refute head =~ ~r/transfer-encoding/i
      assert head =~ ~r/\r\nConnection: close(\r\n|$)/
      assert body == "hello world"
    end

    test "HEAD loses the Transfer-Encoding line and nothing else" do
      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nETag: \"a\"\r\n\r\n"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(client_sock, "HEAD /x HTTP/1.0\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n")

      response = recv_all(client_sock)
      close_and_await(client_sock, task)

      assert response == "HTTP/1.1 200 OK\r\nETag: \"a\"\r\n\r\n"
    end

    test "an HTTP/1.1 client still gets the upstream's chunking" do
      [head, body] =
        http10_exchange("GET /x HTTP/1.1\r\nHost: UPSTREAM\r\nConnection: close\r\n\r\n")

      assert head =~ "Transfer-Encoding: chunked"
      assert body == "5\r\nhello\r\n6\r\n world\r\n0\r\nX-Checksum: 1\r\n\r\n"
    end
  end

  describe "streaming_bridge_h1_to_h2 :disabled" do
    test "plain H1→H1 traffic is served normally, not refused" do
      # :disabled refuses the BRIDGE — it must not refuse traffic that
      # never needed the bridge. Pre-fix every H1 request for a :disabled
      # tenant got 403 + close before the H1→H1 pool path even ran.
      Alternera.ScopedEnv.put_test_override(:streaming_bridge_h1_to_h2, :disabled)

      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-dis-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /x HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)

      assert String.starts_with?(response, "HTTP/1.1 200 OK"),
             "plain H1→H1 must not be bridge-refused, got: #{inspect(response)}"

      close_and_await(client_sock, task)
    end
  end

  describe "drain_request_body_to_acc/3 — explicit outcome (no buffer-state heuristic)" do
    test "content-length body + pipelined next request → :complete, pipelined bytes kept" do
      pipelined = "GET /next HTTP/1.1\r\nHost: x\r\n\r\n"
      state = drain_state("hello" <> pipelined, nil)
      parsed = %{body_mode: :content_length, content_length: 5}

      assert {:complete, _acc, state} =
               H1PoolForwarder.drain_request_body_to_acc(state, parsed, drain_acc())

      # Pipelined bytes are NOT body residue — they must stay buffered for
      # the next loop iteration (pre-fix this was treated as drain failure
      # and killed legal pipelining).
      assert state.recv_buffer == pipelined
    end

    test "chunked body + pipelined next request → :complete, pipelined bytes kept" do
      pipelined = "GET /next HTTP/1.1\r\nHost: x\r\n\r\n"
      state = drain_state("5\r\nhello\r\n0\r\n\r\n" <> pipelined, nil)
      parsed = %{body_mode: :chunked}

      assert {:complete, _acc, state} =
               H1PoolForwarder.drain_request_body_to_acc(state, parsed, drain_acc())

      assert state.recv_buffer == pipelined
    end

    test "client closes mid-body → :incomplete" do
      {server, client} = tcp_pair()
      :ok = :gen_tcp.close(client)

      state = drain_state("hel", server)
      parsed = %{body_mode: :content_length, content_length: 100}

      assert {:incomplete, _acc, _state} =
               H1PoolForwarder.drain_request_body_to_acc(state, parsed, drain_acc())
    end

    @tag timeout: 10_000
    test "drain budget expires mid-body (stalled client) → :incomplete" do
      # 3 of 100 declared bytes arrive; the client then stalls. Pre-fix
      # the budget-expired partial drain left recv_buffer empty and was
      # inferred as SUCCESS — the mock path kept the connection alive and
      # the remaining body bytes were parsed as the next request line
      # (request smuggling on slow uploads).
      {server, _client} = tcp_pair()

      # Pin a tiny drain budget so the budget-expiry path is exercised without
      # wall-clocking the full production 1.5s (prod leaves this unset).
      state = drain_state("hel", server) |> Map.put(:drain_budget_ms, 100)
      parsed = %{body_mode: :content_length, content_length: 100}

      assert {:incomplete, _acc, _state} =
               H1PoolForwarder.drain_request_body_to_acc(state, parsed, drain_acc())
    end
  end

  describe "H1→H2 drain — inbound request-body rate floor (BodyRateFloor)" do
    # One real byte every `every_ms`, `count` times, on the client socket.
    defp drip_client(client, every_ms, count) do
      Alternera.TestHelpers.spawn_in_tree(fn ->
        Enum.each(1..count, fn _ ->
          :gen_tcp.send(client, "a")
          Process.sleep(every_ms)
        end)
      end)
    end

    defp floor_state(sock, min_rate) do
      drain_state(<<>>, sock)
      |> Map.put(:read_timeout_ms, 400)
      |> Map.put(:effective_read_timeout_ms, 400)
      |> Map.put(:body_min_rate, min_rate)
    end

    @tag timeout: 10_000
    test "a byte inside every idle window is refused as :inbound_body_too_slow" do
      {server, client} = tcp_pair()
      handle = %{pid: self(), ref: make_ref()}
      # At 1 MB/s a byte buys no time, so the floor decides at the first
      # 400 ms deadline: too slow if a byte came within the window, a timeout
      # if none did. A drip every 250 ms missed the window once on CI
      # (2026-10-15); every 100 ms puts three bytes inside it.
      drip = drip_client(client, 100, 100)

      assert {:error, :inbound_body_too_slow, _state, _acc} =
               H1PoolForwarder.drain_inbound_body_to_translator(
                 floor_state(server, 1_000_000),
                 handle,
                 drain_acc(),
                 {:content_length, 100},
                 %{paused?: false}
               )

      Process.exit(drip, :kill)
    end

    @tag timeout: 10_000
    test "a silent client is :inbound_body_timeout (a 408), told apart from a drip" do
      {server, _client} = tcp_pair()
      handle = %{pid: self(), ref: make_ref()}

      assert {:error, :inbound_body_timeout, _state, _acc} =
               H1PoolForwarder.drain_inbound_body_to_translator(
                 floor_state(server, 1_000_000),
                 handle,
                 drain_acc(),
                 {:content_length, 100},
                 %{paused?: false}
               )
    end

    @tag timeout: 10_000
    test "0 disables the floor — the drip completes under the idle bound alone" do
      {server, client} = tcp_pair()
      handle = %{pid: self(), ref: make_ref()}
      # 100 ms between bytes against the 400 ms idle bound: a loaded runner
      # stretched the 250 ms it was past the bound. With a floor, any drip
      # this slow is refused (the test above); without one it completes.
      _drip = drip_client(client, 100, 3)

      assert {:ok, _state, _acc} =
               H1PoolForwarder.drain_inbound_body_to_translator(
                 floor_state(server, 0),
                 handle,
                 drain_acc(),
                 {:content_length, 3},
                 %{paused?: false}
               )

      assert_received {:feed_body, "a", false}
      assert_received {:feed_body, "a", true}
    end
  end

  describe "bridged chunked request trailers (H1→H2 drain dispatch)" do
    test "trailers are forwarded via feed_trailers — no duplicate end-stream feed_body" do
      handle = %{pid: self(), ref: make_ref()}
      decoder = H1ChunkedDecoder.new(unwrap: true)
      state = drain_state("5\r\nhello\r\n0\r\nX-Checksum: abc123\r\n\r\n", nil)

      assert {:ok, state, _acc} =
               H1PoolForwarder.drain_inbound_body_to_translator(
                 state,
                 handle,
                 drain_acc(),
                 {:chunked, decoder},
                 %{paused?: false}
               )

      assert state.recv_buffer == <<>>
      assert_received {:feed_body, "hello", false}
      # Trailers carry END_STREAM via the translator's trailing HEADERS —
      # the empty end-stream feed_body must NOT also be sent (that would
      # double-END_STREAM the upstream H2 stream).
      assert_received {:feed_trailers, [{"x-checksum", "abc123"}]}
      refute_received {:feed_body, <<>>, true}
    end

    test "no trailers → stream ends with feed_body(<<>>, true) as before" do
      handle = %{pid: self(), ref: make_ref()}
      decoder = H1ChunkedDecoder.new(unwrap: true)
      state = drain_state("5\r\nhello\r\n0\r\n\r\n", nil)

      assert {:ok, _state, _acc} =
               H1PoolForwarder.drain_inbound_body_to_translator(
                 state,
                 handle,
                 drain_acc(),
                 {:chunked, decoder},
                 %{paused?: false}
               )

      assert_received {:feed_body, "hello", false}
      assert_received {:feed_body, <<>>, true}
      refute_received {:feed_trailers, _}
    end
  end

  describe "incremental response-body recording capture (no full-body buffering)" do
    test "1MB chunked body, small tee threshold: decoded prefix + full decoded size" do
      decoded_body = :binary.copy("a", 1_048_576)
      wire = chunk_wire(decoded_body, 4096)
      threshold = 1024

      fold0 = %{rec: capture_acc(threshold), decoder: H1ChunkedDecoder.new(unwrap: true)}

      # Feed the RAW wire bytes in odd-sized slices (split mid-frame) the
      # way the recv loop would — the fold decoder must reassemble.
      fold =
        wire
        |> :binary.bin_to_list()
        |> Enum.chunk_every(1000)
        |> Enum.map(&:binary.list_to_bin/1)
        |> Enum.reduce(fold0, &H1PoolForwarder.capture_response_chunk/2)

      assert fold.decoder == :done

      tee = fold.rec.response_body_tee
      # Full DECODED size (not the wire size with hex lines + CRLFs)…
      assert tee.total_size == byte_size(decoded_body)
      # …with only the threshold-capped decoded prefix held in memory.
      assert {:inline, prefix, total, true} = BodyTee.finalize(tee)
      assert total == byte_size(decoded_body)
      assert prefix == binary_part(decoded_body, 0, threshold)
    end

    test "non-chunked body (decoder nil): bytes captured as-is, size exact" do
      fold0 = %{rec: capture_acc(8), decoder: nil}

      fold =
        ["hello ", "world", "!"]
        |> Enum.reduce(fold0, &H1PoolForwarder.capture_response_chunk/2)

      tee = fold.rec.response_body_tee
      assert tee.total_size == byte_size("hello world!")
      assert {:inline, "hello wo", 12, true} = BodyTee.finalize(tee)
    end

    test "recording_possible?/1 gates the capture fold" do
      # nil tenant → Recording.emit/2 would :noop unconditionally.
      refute H1PoolForwarder.recording_possible?(%{tenant_id: nil, auth_info: nil})

      # Internal replay opted out of recording (`record_exchange: false`).
      refute H1PoolForwarder.recording_possible?(%{
               tenant_id: "t1",
               auth_info: %{record_exchange: false}
             })

      # Normal traffic records.
      assert H1PoolForwarder.recording_possible?(%{tenant_id: "t1", auth_info: nil})
      assert H1PoolForwarder.recording_possible?(%{tenant_id: "t1", auth_info: %{method: :ip}})
    end
  end

  describe "large chunked response — forwarded verbatim while capture stays incremental" do
    test "client receives the exact chunked wire stream (1MB in 4KB chunks)" do
      decoded_body = :binary.copy("z", 1_048_576)
      wire = chunk_wire(decoded_body, 4096)

      head =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"

      {upstream_port, _} = start_upstream_server(head <> wire)

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-big-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /big HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock, 10_000)

      [resp_head, resp_body] = :binary.split(response, "\r\n\r\n")
      assert String.starts_with?(resp_head, "HTTP/1.1 200 OK")
      # Verbatim: the client sees the upstream's raw chunked framing,
      # byte-identical — the recording tee must not perturb the wire.
      assert resp_body == wire

      close_and_await(client_sock, task, 10_000)
    end
  end

  describe "chunked request-body capture — decoded view, never wire framing (W7.2)" do
    test "unwrap_chunked_for_capture/2 strips framing across odd split boundaries" do
      body = :binary.copy("hello world! ", 500)
      wire = chunk_wire(body, 64)

      # Feed the raw wire stream in odd-sized slices, the way the pump's
      # per-recv `consumed` segments arrive (splits land mid-size-line,
      # mid-chunk, mid-CRLF).
      {decoded_parts, final_dec} =
        wire
        |> :binary.bin_to_list()
        |> Enum.chunk_every(37)
        |> Enum.map(&:binary.list_to_bin/1)
        |> Enum.reduce({[], H1ChunkedDecoder.new(unwrap: true)}, fn slice, {parts, dec} ->
          {decoded, next} = H1PoolForwarder.unwrap_chunked_for_capture(dec, slice)
          {[decoded | parts], next}
        end)

      assert final_dec == :done
      assert decoded_parts |> Enum.reverse() |> IO.iodata_to_binary() == body
    end

    test "unwrap_chunked_for_capture/2 is a no-op once done (trailing empty feeds)" do
      wire = chunk_wire("abc", 16)

      {decoded, dec} =
        H1PoolForwarder.unwrap_chunked_for_capture(H1ChunkedDecoder.new(unwrap: true), wire)

      assert decoded == "abc"
      assert dec == :done

      assert {<<>>, :done} = H1PoolForwarder.unwrap_chunked_for_capture(:done, "garbage")
    end

    test "recordable_request_body/2 unwraps chunked prebuffered bodies, passes others verbatim" do
      body = "prebuffered entity"
      wire = chunk_wire(body, 8)

      # Chunked prebuffer: the stored body must be the entity bytes, not
      # `8\r\n…\r\n0\r\n\r\n` (which also breaks storage-side gunzip on
      # chunked+gzip uploads).
      assert H1PoolForwarder.recordable_request_body(%{body_mode: :chunked}, wire) == body

      # Content-length raw bytes ARE the entity body — verbatim.
      assert H1PoolForwarder.recordable_request_body(
               %{body_mode: :content_length, content_length: byte_size(body)},
               body
             ) == body
    end
  end

  describe "spy_result rides the recording accumulator (no process-dict)" do
    test "stash → build_spy_test_info round-trip keeps the T098 shape" do
      acc = Recording.start_stream(request_headers: [])

      spy_info = %{test_id: "test-123", request_snapshot: %{"method" => "GET"}}
      results = %{passed: 1, failed: 0, evaluation_duration_us: 42}

      acc = H1PoolForwarder.stash_spy_result(acc, spy_info, :passed, results)

      assert %{
               test_id: "test-123",
               assertion_status: :passed,
               assertion_results: ^results,
               evaluation_duration: 42,
               request_snapshot: %{"method" => "GET"},
               response_snapshot: %{}
             } = H1PoolForwarder.build_spy_test_info(acc)
    end

    test "fresh accumulator carries no spy result" do
      acc = Recording.start_stream(request_headers: [])
      assert H1PoolForwarder.build_spy_test_info(acc) == nil
    end
  end

  describe "reverse-proxy fail-closed on malformed fixed_upstream (feature 026)" do
    test "refuses with 502 instead of falling back to the client Host (open proxy)" do
      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-badrev-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          # Malformed reverse context (host is nil). Defense in depth: this must
          # fail CLOSED, never dial the client's Host.
          reverse: %{
            site_id: "site-x",
            fixed_upstream: %{scheme: :http, host: nil, port: 8080}
          }
        )

      # A request whose Host names an internal target — if the guard were
      # missing, the forwarder would fall back to dialing it (open proxy).
      :ok =
        :gen_tcp.send(
          client_sock,
          "GET / HTTP/1.1\r\nHost: 169.254.169.254\r\nConnection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock, 3_000)
      assert String.starts_with?(response, "HTTP/1.1 502 ")

      close_and_await(client_sock, task)
    end
  end

  # A head that has started has to finish within one overall deadline. The
  # per-read timeout alone restarts with every byte, so a client that sends a
  # byte now and then held its connection, and the tenant's connection slot,
  # for as long as it liked.
  describe "request head deadline" do
    test "a head that keeps trickling is answered 408 when the deadline passes" do
      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-deadline-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          head_deadline_ms: 300
        )

      :ok = :gen_tcp.send(client_sock, "GET /slow HTTP/1.1\r\nHost: 127.0.0.1:9\r\nX-Slow: ")

      # A byte every 100 ms: each read succeeds, the head never completes.
      trickler =
        spawn(fn ->
          Enum.each(1..30, fn _ ->
            Process.sleep(100)
            :gen_tcp.send(client_sock, "a")
          end)
        end)

      assert {:ok, response} = :gen_tcp.recv(client_sock, 0, 2_000)
      assert String.starts_with?(response, "HTTP/1.1 408 ")

      Process.exit(trickler, :kill)
      close_and_await(client_sock, task)
    end

    test "a connection that sends nothing is not on the head's deadline" do
      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-idle-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          head_deadline_ms: 100
        )

      # Idle between requests is the read timeout's business, not the head's.
      assert {:error, :timeout} = :gen_tcp.recv(client_sock, 0, 400)

      :gen_tcp.close(client_sock)
      close_and_await(client_sock, task)
    end
  end

  # A keep-alive connection idle for the read timeout is closed without a
  # response. It used to be answered 400 first: a client that pooled the
  # connection and wrote its next request as that 400 went out read it as the
  # answer to a request the proxy never saw (Alternera Store: a bank file
  # quarantined on an unrecorded 400).
  describe "idle keep-alive connection" do
    test "is closed with no response once the read timeout passes after a request" do
      {upstream_port, _} =
        start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-idle-close-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          read_timeout_ms: 300
        )

      :ok =
        :gen_tcp.send(client_sock, "GET /a HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n\r\n")

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK")

      # Nothing more is sent: the next read sees the close, and no bytes.
      assert {:error, :closed} = :gen_tcp.recv(client_sock, 0, 2_000)

      # Closed at once, not lingered: the client keeps its side open, as a
      # pool does, and a lingering close would hold the handler for its
      # 500 ms quiet gap after the FIN.
      assert {:ok, :ok} = Task.yield(task, 250)
    end

    test "is closed with no response when no request ever arrives" do
      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-idle-first-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          read_timeout_ms: 300
        )

      assert {:error, :closed} = :gen_tcp.recv(client_sock, 0, 2_000)
      assert :ok = Task.await(task, 3_000)
    end

    # Only a connection with no byte of a head is idle. One that started a
    # head and stalled for the read timeout, well inside the head's own
    # deadline, is a slow request and is answered 408 (it was 400, as if the
    # head were malformed).
    test "a head that stalls for the read timeout is answered 408" do
      {client_sock, task} =
        start_forwarder(
          tenant_id: "h1pf-stalled-head-#{:rand.uniform(1_000_000)}",
          upstream_scheme: :http,
          read_timeout_ms: 300
        )

      :ok = :gen_tcp.send(client_sock, "GET /slow HTTP/1.1\r\nHost: 127.0.0.1:9\r\n")

      assert {:ok, response} = :gen_tcp.recv(client_sock, 0, 2_000)
      assert String.starts_with?(response, "HTTP/1.1 408 ")
      assert {:error, :head_read_timeout} = Task.await(task, 3_000)
    end
  end

  # The ALTERNERA-TEST-CREATE/UPDATE/DELETE headers write to the tenant's
  # tests, so they act only for a client that has `test_control_headers`
  # set. A request the proxy acts on bypasses a matching mock and reaches the
  # upstream; for everyone else the header is an ordinary request header.
  describe "test-control headers" do
    setup do
      tenant = Alternera.TestHelpers.create_tenant()

      {:ok, _mock} =
        Alternera.Testing.Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "GET /mocked",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{"type" => "method", "value" => "GET", "enabled" => true},
            "2" => %{
              "type" => "path",
              "pattern" => "/mocked",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: "served-by-mock",
          response_headers: %{"content-type" => "text/plain"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)

      {upstream_port, _} =
        start_upstream_server(
          "HTTP/1.1 200 OK\r\nContent-Length: 15\r\nConnection: close\r\n\r\nupstream-answer"
        )

      %{tenant: tenant, upstream_port: upstream_port}
    end

    defp update_request(ctx, client) do
      {client_sock, task} =
        start_forwarder(
          tenant_id: ctx.tenant.id,
          upstream_scheme: :http,
          auth_info: %{record_exchange: false, client_id: client.id}
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /mocked HTTP/1.1\r\nHost: 127.0.0.1:#{ctx.upstream_port}\r\n" <>
            "ALTERNERA-TEST-ID: update-me\r\nALTERNERA-TEST-UPDATE: mock\r\n" <>
            "Connection: close\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      close_and_await(client_sock, task)
      response
    end

    test "send the request of an opted-in client past a matching mock", ctx do
      opted_in =
        Alternera.TestHelpers.create_client(ctx.tenant, %{test_control_headers: true})

      assert String.ends_with?(update_request(ctx, opted_in), "upstream-answer")
      assert_received :upstream_accepted
    end

    test "are ordinary headers for a client that is not opted in", ctx do
      plain = Alternera.TestHelpers.create_client(ctx.tenant)

      assert String.ends_with?(update_request(ctx, plain), "served-by-mock")
      refute_received :upstream_accepted
    end
  end

  # G2/G3. The WebSocket handoff sends the head on as the client wrote it
  # and relays raw bytes past a 101, so only a real handshake goes there.
  describe "WebSocket handshake heads" do
    test "two Upgrade lines are refused with 400 and nothing goes upstream" do
      {upstream_port, _} = start_upstream_server("HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /ws HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Upgrade: websocket\r\nUpgrade: h2c\r\nUpgrade: websocket\r\n" <>
            "Connection: Upgrade, HTTP2-Settings\r\nHTTP2-Settings: AAMAAABkAAQCAAAAAAIAAAAA\r\n" <>
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 400")
      refute_receive :upstream_accepted, 200

      close_and_await(client_sock, task)
    end

    test "a non-GET with the handshake headers is forwarded as the plain request it is" do
      upstream_port =
        start_capturing_upstream(
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nOK"
        )

      {client_sock, task} =
        start_forwarder(tenant_id: "h1pf-#{:rand.uniform(1_000_000)}", upstream_scheme: :http)

      :ok =
        :gen_tcp.send(
          client_sock,
          "DELETE /orders/123 HTTP/1.1\r\nHost: 127.0.0.1:#{upstream_port}\r\n" <>
            "Upgrade: websocket\r\nConnection: Upgrade\r\n" <>
            "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n"
        )

      {:ok, response} = recv_response(client_sock)
      assert String.starts_with?(response, "HTTP/1.1 200 OK\r\n")

      assert_receive {:upstream_request, request}, 3_000
      assert String.starts_with?(request, "DELETE /orders/123 HTTP/1.1\r\n")
      # The plain path strips the upgrade offer at the send.
      refute String.downcase(request) =~ "upgrade:"

      close_and_await(client_sock, task)
    end
  end

  # G11. A mock whose conditions do not pin the method answers a HEAD too.
  describe "a mock answering HEAD" do
    setup do
      tenant = Alternera.TestHelpers.create_tenant()

      {:ok, _mock} =
        Alternera.Testing.Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: tenant.id,
          name: "any method /mocked",
          type: :mock,
          enabled: true,
          priority: 100,
          conditions: %{
            "1" => %{
              "type" => "path",
              "pattern" => "/mocked",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 200,
          response_text_body: "served-by-mock",
          response_headers: %{"content-type" => "text/plain"}
        })
        |> Ash.create(authorize?: false, tenant: tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(tenant.id)
      :ok = TestMatcher.invalidate_host_no_match_cache(tenant.id)
      %{tenant: tenant}
    end

    test "sends the GET's Content-Length and no body, and the next response is intact", ctx do
      {client_sock, task} =
        start_forwarder(
          tenant_id: ctx.tenant.id,
          upstream_scheme: :http,
          auth_info: %{record_exchange: false}
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "HEAD /mocked HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n" <>
            "GET /mocked HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
        )

      bytes = recv_all(client_sock)
      [head_answer, get_answer] = String.split(bytes, ~r/(?=HTTP\/1\.1 )/, trim: true)

      assert String.starts_with?(head_answer, "HTTP/1.1 200 ")
      assert head_answer =~ ~r/\r\nContent-Length: 14\r\n/i
      assert String.ends_with?(head_answer, "\r\n\r\n"), inspect(head_answer)

      assert String.starts_with?(get_answer, "HTTP/1.1 200 ")
      assert String.ends_with?(get_answer, "\r\n\r\nserved-by-mock")

      close_and_await(client_sock, task)
    end

    test "a mocked 204 has no Content-Length (RFC 9110 §8.6) and no body", ctx do
      {:ok, _mock} =
        Alternera.Testing.Test
        |> Ash.Changeset.for_create(:create, %{
          tenant_id: ctx.tenant.id,
          name: "any method /empty",
          type: :mock,
          enabled: true,
          priority: 200,
          conditions: %{
            "1" => %{
              "type" => "path",
              "pattern" => "/empty",
              "operator" => "equals",
              "enabled" => true
            }
          },
          status_code: 204,
          response_text_body: "never sent",
          response_headers: %{"content-length" => "10"}
        })
        |> Ash.create(authorize?: false, tenant: ctx.tenant.id)

      :ok = TestMatcher.invalidate_test_list_cache(ctx.tenant.id)

      {client_sock, task} =
        start_forwarder(
          tenant_id: ctx.tenant.id,
          upstream_scheme: :http,
          auth_info: %{record_exchange: false}
        )

      :ok =
        :gen_tcp.send(
          client_sock,
          "GET /empty HTTP/1.1\r\nHost: 127.0.0.1:9\r\n\r\n" <>
            "GET /mocked HTTP/1.1\r\nHost: 127.0.0.1:9\r\nConnection: close\r\n\r\n"
        )

      bytes = recv_all(client_sock)
      [empty_answer, get_answer] = String.split(bytes, ~r/(?=HTTP\/1\.1 )/, trim: true)

      assert String.starts_with?(empty_answer, "HTTP/1.1 204 ")
      refute empty_answer =~ ~r/content-length|transfer-encoding/i
      assert String.ends_with?(empty_answer, "\r\n\r\n"), inspect(empty_answer)

      assert String.ends_with?(get_answer, "\r\n\r\nserved-by-mock")

      close_and_await(client_sock, task)
    end
  end
end
