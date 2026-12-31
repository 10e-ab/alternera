defmodule Alternera.Proxy.Streaming.H1ConnectionTest do
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.H1Connection
  alias Alternera.Test.MtlsFixtures

  # ── helpers ────────────────────────────────────────────────────────────

  # Loopback TCP pair: returns a connected H1Connection (struct, with the
  # upstream socket already attached) plus the peer-side socket the test
  # acts on as the upstream HTTP/1.1 server.
  defp loopback_pair_with_conn(opts \\ []) do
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

    {:ok, peer_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    conn_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    conn_opts =
      [
        upstream_socket: conn_sock,
        upstream_transport: :tcp,
        tenant_id: "test-tenant",
        host: "upstream.example",
        port: 80,
        scheme: :http
      ] ++ opts

    {H1Connection.new(conn_opts), peer_sock}
  end

  defp inbound_pair do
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

    {:ok, client_sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])

    server_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "inbound accept timeout"
      end

    {server_sock, client_sock}
  end

  # How many writes the socket has taken.
  defp writes(sock) do
    {:ok, [send_cnt: count]} = :inet.getstat(sock, [:send_cnt])
    count
  end

  defp read_n(sock, n, timeout_ms \\ 1_000) do
    do_read_n(sock, n, <<>>, timeout_ms)
  end

  defp do_read_n(_sock, 0, acc, _t), do: {:ok, acc}

  defp do_read_n(sock, n, acc, t) do
    case :gen_tcp.recv(sock, 0, t) do
      {:ok, bytes} ->
        new_acc = acc <> bytes
        remaining = n - byte_size(bytes)
        if remaining <= 0, do: {:ok, new_acc}, else: do_read_n(sock, remaining, new_acc, t)

      {:error, :closed} ->
        {:ok, acc}

      err ->
        err
    end
  end

  # ── tests ──────────────────────────────────────────────────────────────

  describe "new/1" do
    test "with :upstream_socket builds a struct ready for I/O" do
      {conn, _peer} = loopback_pair_with_conn()
      assert %H1Connection{socket: sock, transport: :tcp} = conn
      assert is_port(sock)
    end

    test "with no socket and no host returns {:error, :missing_connect_args}" do
      assert {:error, :missing_connect_args} = H1Connection.new(tenant_id: "t")
    end

    test "with host/port/scheme but no socket returns a struct (lazy-connect)" do
      conn = H1Connection.new(host: "127.0.0.1", port: 1, scheme: :http)
      assert %H1Connection{socket: nil} = conn
    end
  end

  describe "send_request_head/4" do
    test "writes request line + headers verbatim to upstream" do
      {conn, peer} = loopback_pair_with_conn()
      request_line = "GET /hello HTTP/1.1\r\n"
      headers = "Host: upstream.example\r\nUser-Agent: test\r\n\r\n"

      assert {:ok, %H1Connection{phase: :request_head_sent} = _conn} =
               H1Connection.send_request_head(conn, request_line, headers)

      expected = request_line <> headers
      {:ok, got} = read_n(peer, byte_size(expected))
      assert got == expected
    end

    test "a body in hand goes out in the head's own write" do
      {conn, peer} = loopback_pair_with_conn()
      headers = "Host: x\r\nContent-Length: 5\r\n\r\n"

      assert {:ok, %H1Connection{phase: :request_body}} =
               H1Connection.send_request_head(conn, "POST /a HTTP/1.1\r\n", headers, "hello")

      expected = "POST /a HTTP/1.1\r\n" <> headers <> "hello"
      assert {:ok, ^expected} = read_n(peer, byte_size(expected))
      assert writes(conn.socket) == 1
    end

    test "a decoy header VALUE mentioning transfer-encoding does not frame the body as chunked" do
      # W1.3: body framing must be decided per header LINE, not by substring-
      # scanning the whole block. A bodyless GET whose header value happens to
      # quote "Transfer-Encoding: chunked" must stay :none — otherwise
      # send_body_eof appends a stray `0\r\n\r\n` that poisons the keep-alive
      # connection.
      {conn, peer} = loopback_pair_with_conn()
      request_line = "GET /hello HTTP/1.1\r\n"

      headers =
        "Host: upstream.example\r\n" <>
          "X-Debug: original request was Transfer-Encoding: chunked\r\n\r\n"

      {:ok, conn} = H1Connection.send_request_head(conn, request_line, headers)
      {:ok, _conn} = H1Connection.send_body_eof(conn, nil)

      # The peer must receive ONLY the head — no chunked terminator appended.
      expected = request_line <> headers
      {:ok, got} = read_n(peer, byte_size(expected))
      assert got == expected
      # and nothing more is pending on the socket
      assert {:error, :timeout} = :gen_tcp.recv(peer, 0, 100)
    end

    test "subsequent send fails after upstream closes" do
      {conn, peer} = loopback_pair_with_conn()
      req = "GET /a HTTP/1.1\r\nHost: x\r\n\r\n"
      {:ok, conn} = H1Connection.send_request_head(conn, "GET /a HTTP/1.1\r\n", "Host: x\r\n\r\n")
      {:ok, _} = read_n(peer, byte_size(req))
      :ok = :gen_tcp.close(peer)
      :timer.sleep(50)

      _ = H1Connection.send_body_chunk(conn, "x")
      :timer.sleep(50)

      assert {:error, _, _conn} = H1Connection.send_body_chunk(conn, "y")
    end
  end

  describe "request body — content-length" do
    test "send_body_chunk + send_body_eof for CL is no-op terminator" do
      {conn, peer} = loopback_pair_with_conn()

      head =
        "POST /upload HTTP/1.1\r\nHost: upstream.example\r\nContent-Length: 11\r\n\r\n"

      {:ok, conn} =
        H1Connection.send_request_head(
          conn,
          "POST /upload HTTP/1.1\r\n",
          "Host: upstream.example\r\nContent-Length: 11\r\n\r\n"
        )

      {:ok, conn} = H1Connection.send_body_chunk(conn, "hello ")
      {:ok, conn} = H1Connection.send_body_chunk(conn, "world")
      {:ok, _conn} = H1Connection.send_body_eof(conn, nil)

      expected = head <> "hello world"
      {:ok, got} = read_n(peer, byte_size(expected))
      assert got == expected
    end
  end

  describe "request body — chunked" do
    test "send_body_eof writes 0\\r\\n\\r\\n terminator" do
      {conn, peer} = loopback_pair_with_conn()

      head =
        "POST /up HTTP/1.1\r\nHost: upstream.example\r\nTransfer-Encoding: chunked\r\n\r\n"

      {:ok, conn} =
        H1Connection.send_request_head(
          conn,
          "POST /up HTTP/1.1\r\n",
          "Host: upstream.example\r\nTransfer-Encoding: chunked\r\n\r\n"
        )

      {:ok, conn} = H1Connection.send_body_chunk(conn, "5\r\nhello\r\n")
      {:ok, _conn} = H1Connection.send_body_eof(conn, nil)

      expected = head <> "5\r\nhello\r\n0\r\n\r\n"
      {:ok, got} = read_n(peer, byte_size(expected))
      assert got == expected
    end

    test "send_body_eof with trailers" do
      {conn, peer} = loopback_pair_with_conn()

      head_str =
        "POST /t HTTP/1.1\r\nHost: upstream.example\r\nTransfer-Encoding: chunked\r\n\r\n"

      {:ok, conn} =
        H1Connection.send_request_head(
          conn,
          "POST /t HTTP/1.1\r\n",
          "Host: upstream.example\r\nTransfer-Encoding: chunked\r\n\r\n"
        )

      {:ok, conn} = H1Connection.send_body_chunk(conn, "3\r\nabc\r\n")
      {:ok, _conn} = H1Connection.send_body_eof(conn, "X-Trailer: yes\r\n")

      expected = head_str <> "3\r\nabc\r\n0\r\nX-Trailer: yes\r\n\r\n"
      {:ok, got} = read_n(peer, byte_size(expected))
      assert got == expected
    end
  end

  describe "recv_response_head/2" do
    test "parses status line + headers + raw bytes" do
      {conn, peer} = loopback_pair_with_conn()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nServer: nginx\r\n\r\n")

      assert {:ok, 200, headers, raw, %H1Connection{}} =
               H1Connection.recv_response_head(conn, 1_000)

      assert {_k1, "5"} =
               Enum.find(headers, fn {k, _v} -> String.downcase(k) == "content-length" end)

      assert raw == "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nServer: nginx\r\n\r\n"
    end

    # The 64 KiB cap was measured only while the blank line was still
    # missing, so a head that completed in the same read that crossed the cap
    # was accepted whatever its size.
    test "a response head over 64 KiB is refused even when it arrives in one piece" do
      {conn, peer} = loopback_pair_with_conn()

      pad = "X-Pad: " <> String.duplicate("a", 70 * 1024) <> "\r\n"
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n" <> pad <> "\r\n")

      assert {:error, :headers_too_large, %H1Connection{}} =
               H1Connection.recv_response_head(conn, 1_000)
    end

    test "returns {:error, :timeout, _} when no bytes" do
      {conn, _peer} = loopback_pair_with_conn()
      assert {:error, :timeout, _conn} = H1Connection.recv_response_head(conn, 100)
    end

    test "returns {:error, _, _} when peer closes pre-headers" do
      {conn, peer} = loopback_pair_with_conn()
      :ok = :gen_tcp.close(peer)
      assert {:error, _, _conn} = H1Connection.recv_response_head(conn, 500)
    end

    # The head is relayed to the client as the upstream wrote it, so a line
    # this side reads one way and a client could read another is not relayed
    # at all: the same field-line rules a request head is held to.
    test "a response head with a field line that is not `name: value` is refused" do
      for bad <- [
            # obs-fold: this side reads a header of its own, a client that
            # honours folding reads a continuation of the line above.
            "X-A: a\r\n Transfer-Encoding: chunked\r\n",
            "No colon here\r\n",
            "Content-Length : 5\r\n",
            "X-A: a\0b\r\n"
          ] do
        {conn, peer} = loopback_pair_with_conn()
        :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\n" <> bad <> "\r\n")

        assert {:error, {:invalid_response_framing, :invalid_field_line}, %H1Connection{}} =
                 H1Connection.recv_response_head(conn, 1_000),
               "accepted a head with #{inspect(bad)}"
      end
    end

    test "a status that is not three digits is refused" do
      for status_line <- [
            "HTTP/1.1 2000 OK",
            "HTTP/1.1 20 OK",
            "HTTP/1.1 200x OK",
            "HTTP/1.1 +20 OK",
            # A client that ends a line at a bare LF reads the rest of these
            # as header lines, which this side never saw.
            "HTTP/1.1 200 OK\nTransfer-Encoding: chunked",
            "HTTP/1.1 200\nTransfer-Encoding: chunked",
            "HTTP/1.1 200 OK\rX: y",
            "HTTP/1.1 200 O\0K",
            "HTTP/1.1\nX: y 200 OK",
            "HTTP/1.1junk 200 OK",
            "HTTP/2 200 OK",
            "HTTP/9.9 200 OK"
          ] do
        {conn, peer} = loopback_pair_with_conn()
        :ok = :gen_tcp.send(peer, status_line <> "\r\nContent-Length: 0\r\n\r\n")

        assert {:error, :invalid_status_line, %H1Connection{}} =
                 H1Connection.recv_response_head(conn, 1_000),
               "accepted #{inspect(status_line)}"
      end
    end

    test "a status line without a reason, with a tab or in Latin-1 is accepted" do
      for {line, status} <- [
            {"HTTP/1.1 200", 200},
            {"HTTP/1.1 200 ", 200},
            {"HTTP/1.0 404 Not Found", 404},
            {"HTTP/1.1 200 All\tgood", 200},
            {"HTTP/1.1 200 D\xE9j\xE0 vu", 200}
          ] do
        {conn, peer} = loopback_pair_with_conn()
        :ok = :gen_tcp.send(peer, line <> "\r\nContent-Length: 0\r\n\r\n")

        assert {:ok, ^status, _headers, _raw, _conn} =
                 H1Connection.recv_response_head(conn, 1_000),
               "refused #{inspect(line)}"
      end
    end

    test "a response with both Transfer-Encoding and Content-Length is refused" do
      {conn, peer} = loopback_pair_with_conn()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nContent-Length: 5\r\n\r\n"
        )

      assert {:error, {:invalid_response_framing, :transfer_encoding_and_content_length},
              %H1Connection{}} = H1Connection.recv_response_head(conn, 1_000)
    end

    test "obs-text in a value and an empty value are still relayed" do
      {conn, peer} = loopback_pair_with_conn()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 200 OK\r\nX-Name: caf\xE9\r\nX-Empty:\r\nContent-Length: 0\r\n\r\n"
        )

      assert {:ok, 200, _headers, _raw, %H1Connection{}} =
               H1Connection.recv_response_head(conn, 1_000)
    end
  end

  describe "non-keep-alive responses never re-enter the pool (W8.7)" do
    test "upstream `Connection: close` → confirm_drain :discard after a full drain" do
      # Pre-fix the fully-drained worker was checked back in even though the
      # upstream announced it will close — the next request on this worker
      # raced the upstream FIN and got a 502.
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 200 OK\r\nContent-Length: 5\r\nConnection: close\r\n\r\nhello"
        )

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 5, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      assert :discard = H1Connection.confirm_drain(conn)
    end

    test "`Connection: close` in a token list is honored" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: foo, Close\r\n\r\nok"
        )

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 2, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      assert :discard = H1Connection.confirm_drain(conn)
    end

    test "HTTP/1.0 response without keep-alive → :discard" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.0 200 OK\r\nContent-Length: 2\r\n\r\nok")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 2, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      assert :discard = H1Connection.confirm_drain(conn)
    end

    test "HTTP/1.0 response WITH `Connection: keep-alive` stays poolable" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.0 200 OK\r\nContent-Length: 2\r\nConnection: keep-alive\r\n\r\nok"
        )

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 2, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      assert :ok = H1Connection.confirm_drain(conn)
    end
  end

  describe "recv_body_to + confirm_drain — content-length" do
    test "forwards exactly N bytes to inbound and drains :ok" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello world")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      assert {:ok, 11, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      assert {:ok, "hello world"} = read_n(inbound_client, 11)

      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "tee callback receives body bytes" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      parent = self()
      tee = fn bytes -> send(parent, {:tee, bytes}) end

      assert {:ok, 5, _conn} = H1Connection.recv_body_to(conn, inbound_server, tee: tee)
      assert_received {:tee, "hello"}
    end

    test "partial body — peer close mid-body — drain {:error, :not_drained}" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhello")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      :ok = :gen_tcp.close(peer)

      assert {:error, _, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      assert {:error, :not_drained} = H1Connection.confirm_drain(conn)
    end

    test "bytes after the declared body → drain :discard (no pool reuse)" do
      # The content-length twin of the chunked leftover test below: the
      # upstream sent a second response in the same segment. Reusing the
      # connection would hand that response to the next request on it.
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      response =
        "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nabc" <>
          "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nSMUGGLED"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, 3, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      # only the declared body reached the inbound client
      assert {:ok, "abc"} = read_n(inbound_client, 3)
      assert {:error, :timeout} = :gen_tcp.recv(inbound_client, 0, 50)

      assert :discard = H1Connection.confirm_drain(conn)
    end

    test "bytes after a `Content-Length: 0` response → drain :discard" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _inbound_client} = inbound_pair()

      response =
        "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n" <>
          "HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nSMUGGLED"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 302, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, 0, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      assert :discard = H1Connection.confirm_drain(conn)
    end
  end

  describe "recv_body_to + confirm_drain — chunked" do
    test "forwards chunks verbatim and drains :ok at terminator" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      response =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" <>
          "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      assert {:ok, _bytes, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      expected_body = "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"
      {:ok, got} = read_n(inbound_client, byte_size(expected_body))
      assert got == expected_body

      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "trailers between 0 and final CRLF" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      response =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Hash\r\n\r\n" <>
          "3\r\nabc\r\n0\r\nX-Hash: deadbeef\r\n\r\n"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, _bytes, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      expected_body = "3\r\nabc\r\n0\r\nX-Hash: deadbeef\r\n\r\n"
      {:ok, got} = read_n(inbound_client, byte_size(expected_body))
      assert got == expected_body

      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "missing terminator → drain {:error, :not_drained}" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhel")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      :ok = :gen_tcp.close(peer)

      assert {:error, _, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      assert {:error, :not_drained} = H1Connection.confirm_drain(conn)
    end

    test "bytes after the chunked terminator → drain :discard (no pool reuse)" do
      # W1.4: an upstream that sends bytes past the response boundary (a
      # pipelined/injected extra response) must poison the connection — reusing
      # it would parse the leftover as the next response's head (smuggling).
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      response =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" <>
          "3\r\nabc\r\n0\r\n\r\n" <>
          "HTTP/1.1 200 OK\r\nContent-Length: 7\r\n\r\nSMUGGLED"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, _bytes, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      # only the legitimate chunked body reached the inbound client
      {:ok, got} = read_n(inbound_client, byte_size("3\r\nabc\r\n0\r\n\r\n"))
      assert got == "3\r\nabc\r\n0\r\n\r\n"

      # the leftover "HTTP/1.1 200 OK..." must NOT make the worker reusable
      assert :discard = H1Connection.confirm_drain(conn)
    end
  end

  describe "recv_body_to + confirm_drain — close-delimited" do
    test "reads until peer close; drain returns :discard" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.0 200 OK\r\nConnection: close\r\n\r\nhello world")
      :ok = :gen_tcp.close(peer)

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, 11, conn} = H1Connection.recv_body_to(conn, inbound_server, [])

      {:ok, got} = read_n(inbound_client, 11)
      assert got == "hello world"

      assert :discard = H1Connection.confirm_drain(conn)
    end
  end

  describe "recv_body_to/4 — fold sink and fold tee" do
    test "2-arity sink threads the accumulator; acc rides back on :ok" do
      {conn, peer} = loopback_pair_with_conn()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\nhello world")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      sink = fn bytes, acc -> {:ok, [acc | bytes]} end

      assert {:ok, 11, captured, conn} = H1Connection.recv_body_to(conn, sink, [], [])
      assert IO.iodata_to_binary(captured) == "hello world"
      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "2-arity tee folds over the same acc as a socket sink" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      tee = fn bytes, chunks -> [bytes | chunks] end

      assert {:ok, 5, chunks, _conn} =
               H1Connection.recv_body_to(conn, inbound_server, [], tee: tee)

      assert chunks |> Enum.reverse() |> IO.iodata_to_binary() == "hello"
      assert {:ok, "hello"} = read_n(inbound_client, 5)
    end

    test "chunked + unwrap_chunked: sink sees decoded bytes, acc accumulates" do
      {conn, peer} = loopback_pair_with_conn()

      response =
        "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n" <>
          "5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n"

      :ok = :gen_tcp.send(peer, response)
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      sink = fn bytes, acc -> {:ok, [acc | bytes]} end

      assert {:ok, _bytes, captured, conn} =
               H1Connection.recv_body_to(conn, sink, [], unwrap_chunked: true)

      assert IO.iodata_to_binary(captured) == "hello world"
      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "acc rides back on the error shape with bytes captured pre-failure" do
      {conn, peer} = loopback_pair_with_conn()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 100\r\n\r\nhello")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      :ok = :gen_tcp.close(peer)

      sink = fn bytes, acc -> {:ok, [acc | bytes]} end

      assert {:error, _, captured, conn} = H1Connection.recv_body_to(conn, sink, [], [])
      assert IO.iodata_to_binary(captured) == "hello"
      assert {:error, :not_drained} = H1Connection.confirm_drain(conn)
    end

    test "sink error aborts the recv and surfaces as :inbound_send_failed" do
      {conn, peer} = loopback_pair_with_conn()

      # Body bytes are sent AFTER the head is consumed so they flow
      # through the recv loop's forward (which propagates sink errors)
      # rather than forward_buffer_capped (which swallows them for
      # already-buffered bytes).
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\n")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      :ok = :gen_tcp.send(peer, "hello")

      sink = fn _bytes, _acc -> {:error, :sink_says_no} end

      assert {:error, {:inbound_send_failed, :sink_says_no}, [], _conn} =
               H1Connection.recv_body_to(conn, sink, [], timeout_ms: 1_000)
    end
  end

  describe "recv_body_to/4 — the response head with the body (:head)" do
    # `wire` is what the upstream sends after its head; `rest` what it sends
    # once the head has been read.
    defp relay_with_head(framing, wire, rest, opts \\ []) do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\n#{framing}\r\n" <> wire)
      {:ok, 200, _, raw, conn} = H1Connection.recv_response_head(conn, 1_000)
      if rest, do: :ok = :gen_tcp.send(peer, rest)
      if opts[:close], do: :gen_tcp.close(peer)

      tee = fn bytes, acc -> acc <> bytes end

      result =
        H1Connection.recv_body_to(conn, inbound_server, <<>>,
          head: raw,
          tee: tee,
          timeout_ms: 1_000
        )

      count = writes(inbound_server)
      :gen_tcp.close(inbound_server)
      {result, raw, read_to_end(inbound_client), count}
    end

    defp read_to_end(sock, acc \\ <<>>) do
      case :gen_tcp.recv(sock, 0, 1_000) do
        {:ok, bytes} -> read_to_end(sock, acc <> bytes)
        {:error, _closed} -> acc
      end
    end

    test "content-length: one write, the head outside the total and the tee" do
      {result, raw, got, count} = relay_with_head("Content-Length: 5\r\n", "hello", nil)

      assert {:ok, 5, "hello", conn} = result
      assert :ok = H1Connection.confirm_drain(conn)
      assert got == raw <> "hello"
      assert count == 1
    end

    test "content-length: the head is written once when more body follows" do
      {result, raw, got, count} = relay_with_head("Content-Length: 10\r\n", "hello", "world")

      assert {:ok, 10, "helloworld", _conn} = result
      assert got == raw <> "helloworld"
      assert count == 2
    end

    test "content-length 0: the head goes out, bytes past the body do not" do
      {result, raw, got, count} = relay_with_head("Content-Length: 0\r\n", "extra", nil)

      assert {:ok, 0, <<>>, conn} = result
      # Those bytes are no part of this response: the connection is not reused.
      assert :discard = H1Connection.confirm_drain(conn)
      assert got == raw
      assert count == 1
    end

    test "chunked: one write" do
      wire = "5\r\nhello\r\n0\r\n\r\n"
      {result, raw, got, count} = relay_with_head("Transfer-Encoding: chunked\r\n", wire, nil)

      assert {:ok, _, ^wire, _conn} = result
      assert got == raw <> wire
      assert count == 1
    end

    test "chunked: a size line that is not complete does not hold the head" do
      {result, raw, got, count} =
        relay_with_head("Transfer-Encoding: chunked\r\n", "5", "\r\nhello\r\n0\r\n\r\n")

      assert {:ok, _, _, _conn} = result
      assert got == raw <> "5\r\nhello\r\n0\r\n\r\n"
      assert count == 2
    end

    test "chunked: a body that is not valid still gets its head" do
      {result, raw, got, _count} =
        relay_with_head("Transfer-Encoding: chunked\r\n", "zz\r\n", nil)

      assert {:error, reason, <<>>, _conn} = result
      refute match?({:inbound_send_failed, _}, reason)
      assert got == raw
    end

    test "close-delimited: one write" do
      {result, raw, got, count} = relay_with_head("", "hello", nil, close: true)

      assert {:ok, 5, "hello", _conn} = result
      assert got == raw <> "hello"
      assert count == 1
    end

    test "a client that is gone is reported as one that never got the head" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _client} = inbound_pair()
      :gen_tcp.close(inbound_server)

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello")
      {:ok, 200, _, raw, conn} = H1Connection.recv_response_head(conn, 1_000)

      assert {:error, {:inbound_send_failed, {:head_unsent, :closed}}, <<>>, conn} =
               H1Connection.recv_body_to(conn, inbound_server, <<>>,
                 head: raw,
                 tee: fn bytes, acc -> acc <> bytes end
               )

      assert {:error, :not_drained} = H1Connection.confirm_drain(conn)
    end

    # The head and body of a response relayed to a client that reads nothing.
    defp relay_to_stalled(inbound, size) do
      {conn, _peer} = loopback_pair_with_conn()

      conn = %{
        conn
        | response_body_mode: :content_length,
          response_body_remaining: size,
          recv_buffer: :binary.copy("x", size)
      }

      H1Connection.recv_body_to(conn, inbound, nil, head: "HTTP/1.1 200 OK\r\n\r\n")
    end

    @stall_bytes 16 * 1024 * 1024
    @stall_opts [send_timeout: 200, send_timeout_close: true]

    test "a write that times out sent nothing, the head included: TCP" do
      {inbound_server, inbound_client} = inbound_pair()
      :ok = :inet.setopts(inbound_server, @stall_opts)

      # Taken whole, though the client reads none of it.
      assert {:ok, @stall_bytes, nil, _conn} = relay_to_stalled(inbound_server, @stall_bytes)

      # The next response waits behind it, and none of it goes out.
      assert {:error, {:inbound_send_failed, {:head_unsent, :timeout}}, nil, _conn} =
               relay_to_stalled(inbound_server, 5)

      got = read_to_end(inbound_client)
      assert length(:binary.matches(got, "HTTP/1.1 200 OK")) == 1
    end

    test "a write that times out sent nothing, the head included: TLS" do
      %{server: server} = MtlsFixtures.fixtures()
      {tcp_server, tcp_client} = inbound_pair()

      client =
        Task.async(fn ->
          receive do: (:connect -> :ok)
          {:ok, tls} = :ssl.connect(tcp_client, [verify: :verify_none, active: false], 5_000)
          receive do: (:read -> :ok)
          read_tls_to_end(tls, [])
        end)

      :ok = :gen_tcp.controlling_process(tcp_client, client.pid)
      send(client.pid, :connect)

      {:ok, inbound} =
        :ssl.handshake(
          tcp_server,
          [certs_keys: [%{cert: server.cert_der, key: server.key}], active: false],
          5_000
        )

      :ok = :ssl.setopts(inbound, @stall_opts)

      assert {:ok, @stall_bytes, nil, _conn} = relay_to_stalled(inbound, @stall_bytes)

      assert {:error, {:inbound_send_failed, {:head_unsent, :timeout}}, nil, _conn} =
               relay_to_stalled(inbound, 5)

      send(client.pid, :read)
      assert length(:binary.matches(Task.await(client), "HTTP/1.1 200 OK")) == 1
    end

    defp read_tls_to_end(tls, acc) do
      case :ssl.recv(tls, 0, 2_000) do
        {:ok, bytes} -> read_tls_to_end(tls, [acc | bytes])
        {:error, _} -> IO.iodata_to_binary(acc)
      end
    end

    test "a response without a body still gets its head" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()
      :ok = :gen_tcp.send(peer, "HTTP/1.1 204 No Content\r\n\r\n")
      {:ok, 204, _, raw, conn} = H1Connection.recv_response_head(conn, 1_000)

      assert {:ok, 0, nil, _conn} =
               H1Connection.recv_body_to(conn, inbound_server, nil, head: raw)

      assert {:ok, ^raw} = read_n(inbound_client, byte_size(raw))
    end
  end

  describe "no-body responses" do
    test "204 No Content" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 204 No Content\r\nServer: x\r\n\r\n")
      {:ok, 204, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, 0, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "Content-Length: 0" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, _} = inbound_pair()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n")
      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      assert {:ok, 0, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      assert :ok = H1Connection.confirm_drain(conn)
    end
  end

  describe "keep-alive — back-to-back requests on one conn" do
    test "after a clean drain, a second exchange succeeds on the same conn" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server_1, inbound_client_1} = inbound_pair()
      {inbound_server_2, inbound_client_2} = inbound_pair()

      # Request 1
      {:ok, conn} =
        H1Connection.send_request_head(
          conn,
          "GET /one HTTP/1.1\r\n",
          "Host: upstream.example\r\n\r\n"
        )

      {:ok, conn} = H1Connection.send_body_eof(conn, nil)
      {:ok, _} = read_n(peer, byte_size("GET /one HTTP/1.1\r\nHost: upstream.example\r\n\r\n"))
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nABC")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 3, conn} = H1Connection.recv_body_to(conn, inbound_server_1, [])
      {:ok, "ABC"} = read_n(inbound_client_1, 3)
      :ok = H1Connection.confirm_drain(conn)

      # Request 2 on the same conn
      {:ok, conn} =
        H1Connection.send_request_head(
          conn,
          "GET /two HTTP/1.1\r\n",
          "Host: upstream.example\r\n\r\n"
        )

      {:ok, conn} = H1Connection.send_body_eof(conn, nil)
      {:ok, _} = read_n(peer, byte_size("GET /two HTTP/1.1\r\nHost: upstream.example\r\n\r\n"))
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nXYZ")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 3, conn} = H1Connection.recv_body_to(conn, inbound_server_2, [])
      {:ok, "XYZ"} = read_n(inbound_client_2, 3)
      assert :ok = H1Connection.confirm_drain(conn)
    end
  end

  # The feature-026 "reverse-trusted SSRF bypass" describe block lived here.
  # It empties the VM-global `:ssrf_connect_allowlist`, which is incompatible
  # with `async: true`, so it now lives in `h1_connection_ssrf_test.exs`
  # (`async: false`).

  describe "lazy connect" do
    test "conn with unreachable upstream errors on first send and reports :discard" do
      conn = H1Connection.new(host: "127.0.0.1", port: 1, scheme: :http, connect_timeout_ms: 100)

      assert {:error, _, conn} =
               H1Connection.send_request_head(conn, "GET / HTTP/1.1\r\n", "Host: x\r\n\r\n")

      assert :discard = H1Connection.confirm_drain(conn)
    end
  end

  # `:ssl.connect/3` on an already-connected socket drops transport options
  # without an error, so the only proof that they took is reading them back
  # off a dialed socket. `reverse_trusted?` skips the SSRF guard, which
  # refuses loopback.
  describe "upstream socket options" do
    test "a plain dial has Nagle off and reads 64 KiB at a time" do
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)
      on_exit(fn -> :gen_tcp.close(listener) end)

      conn =
        H1Connection.new(host: "127.0.0.1", port: port, scheme: :http, reverse_trusted?: true)

      assert {:ok, conn} = H1Connection.connect(conn)

      assert {:ok, [nodelay: true, buffer: 65_536]} =
               :inet.getopts(conn.socket, [:nodelay, :buffer])

      H1Connection.close(conn)
    end

    test "a TLS dial keeps Nagle off and the read buffer through the upgrade" do
      srv = MtlsFixtures.mtls_server(client_auth: :none)
      on_exit(srv.stop)

      conn =
        H1Connection.new(
          host: "localhost",
          port: srv.port,
          scheme: :https,
          reverse_trusted?: true,
          tls_opts: [verify: :verify_none]
        )

      assert {:ok, conn} = H1Connection.connect(conn)
      assert conn.transport == :tls

      assert {:ok, opts} = :ssl.getopts(conn.socket, [:nodelay, :buffer])
      assert Enum.sort(opts) == [buffer: 65_536, nodelay: true]

      H1Connection.close(conn)
    end
  end

  describe "recv_response_head_skipping_interim/2" do
    test "interim 103 before the final 200 is skipped; conn stays reusable" do
      {conn, peer} = loopback_pair_with_conn()
      {inbound_server, inbound_client} = inbound_pair()

      # Exchange 1: upstream emits an unsolicited 103 Early Hints before
      # the real 200.
      {:ok, conn} =
        H1Connection.send_request_head(conn, "GET /a HTTP/1.1\r\n", "Host: x\r\n\r\n")

      {:ok, _} = read_n(peer, byte_size("GET /a HTTP/1.1\r\nHost: x\r\n\r\n"))

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 103 Early Hints\r\nLink: </style.css>; rel=preload\r\n\r\n" <>
            "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nONE"
        )

      assert {:ok, 200, _headers, raw, conn} =
               H1Connection.recv_response_head_skipping_interim(conn, 1_000)

      assert String.starts_with?(raw, "HTTP/1.1 200 OK")
      {:ok, 3, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      {:ok, "ONE"} = read_n(inbound_client, 3)
      assert :ok = H1Connection.confirm_drain(conn)

      # Exchange 2 on the SAME conn — pre-fix the 200 head would have been
      # left in recv_buffer and smuggled into this response.
      {inbound_server_2, inbound_client_2} = inbound_pair()

      {:ok, conn} =
        H1Connection.send_request_head(conn, "GET /b HTTP/1.1\r\n", "Host: x\r\n\r\n")

      {:ok, _} = read_n(peer, byte_size("GET /b HTTP/1.1\r\nHost: x\r\n\r\n"))
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 3\r\n\r\nTWO")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head_skipping_interim(conn, 1_000)
      {:ok, 3, conn} = H1Connection.recv_body_to(conn, inbound_server_2, [])
      {:ok, "TWO"} = read_n(inbound_client_2, 3)
      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "unsolicited 100 Continue is skipped" do
      {conn, peer} = loopback_pair_with_conn()

      :ok =
        :gen_tcp.send(
          peer,
          "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n"
        )

      assert {:ok, 204, _, _, conn} =
               H1Connection.recv_response_head_skipping_interim(conn, 1_000)

      assert :ok = H1Connection.confirm_drain(conn)
    end

    test "101 Switching Protocols is terminal — returned, not skipped" do
      {conn, peer} = loopback_pair_with_conn()

      :ok = :gen_tcp.send(peer, "HTTP/1.1 101 Switching Protocols\r\nUpgrade: x\r\n\r\n")

      assert {:ok, 101, _, _, _conn} =
               H1Connection.recv_response_head_skipping_interim(conn, 1_000)
    end

    test "a drip-feed of interim responses is capped and discards the conn" do
      {conn, peer} = loopback_pair_with_conn()

      interim = "HTTP/1.1 100 Continue\r\n\r\n"
      :ok = :gen_tcp.send(peer, String.duplicate(interim, 8))

      assert {:error, :too_many_interim_responses, conn} =
               H1Connection.recv_response_head_skipping_interim(conn, 1_000)

      assert :discard = H1Connection.confirm_drain(conn)
    end
  end

  describe "mark_response_bodyless/1 — HEAD-style exchanges" do
    test "HEAD response with Content-Length finalizes drained; conn reusable" do
      {conn, peer} = loopback_pair_with_conn()

      {:ok, conn} =
        H1Connection.send_request_head(conn, "HEAD /a HTTP/1.1\r\n", "Host: x\r\n\r\n")

      {:ok, _} = read_n(peer, byte_size("HEAD /a HTTP/1.1\r\nHost: x\r\n\r\n"))
      # HEAD: framing headers describe the body a GET would have had —
      # zero body bytes follow.
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 11\r\n\r\n")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)

      # send_request_head set drained?: false — without the bodyless mark
      # the pool check-in is refused.
      assert {:error, :not_drained} = H1Connection.confirm_drain(conn)

      conn = H1Connection.mark_response_bodyless(conn)
      assert :ok = H1Connection.confirm_drain(conn)

      # Second exchange on the same conn works (nothing left unread, no
      # stray state from the bodyless response).
      {inbound_server, inbound_client} = inbound_pair()

      {:ok, conn} =
        H1Connection.send_request_head(conn, "GET /b HTTP/1.1\r\n", "Host: x\r\n\r\n")

      {:ok, _} = read_n(peer, byte_size("GET /b HTTP/1.1\r\nHost: x\r\n\r\n"))
      :ok = :gen_tcp.send(peer, "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK")

      {:ok, 200, _, _, conn} = H1Connection.recv_response_head(conn, 1_000)
      {:ok, 2, conn} = H1Connection.recv_body_to(conn, inbound_server, [])
      {:ok, "OK"} = read_n(inbound_client, 2)
      assert :ok = H1Connection.confirm_drain(conn)
    end
  end

  describe "idle-reuse tracking (stale keep-alive guard)" do
    test "a fresh (never-pooled) connection is not reused and has no idle age" do
      conn = H1Connection.new(host: "127.0.0.1", port: 80, scheme: :http)

      assert H1Connection.reused?(conn) == false
      assert H1Connection.idle_ms(conn) == nil
    end

    test "mark_returned_to_pool/1 marks the connection reused with a measurable idle age" do
      conn =
        H1Connection.new(host: "127.0.0.1", port: 80, scheme: :http)
        |> H1Connection.mark_returned_to_pool()

      assert H1Connection.reused?(conn) == true

      idle = H1Connection.idle_ms(conn)
      assert is_integer(idle) and idle >= 0
    end

    test "idle_ms/1 grows as the pooled connection sits idle" do
      conn =
        H1Connection.new(host: "127.0.0.1", port: 80, scheme: :http)
        |> H1Connection.mark_returned_to_pool()

      Process.sleep(20)
      assert H1Connection.idle_ms(conn) >= 15
    end
  end
end
