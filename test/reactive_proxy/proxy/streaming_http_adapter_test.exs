defmodule ReactiveProxy.Proxy.StreamingHttpAdapterTest do
  use ExUnit.Case, async: false
  import Bitwise, only: [|||: 2]

  alias ReactiveProxy.Proxy.{Response, StreamingHttpAdapter}
  alias ReactiveProxy.Proxy.Streaming.{H2ConnectionHolder, H2FrameRouter, H2HpackCodecPair}

  # A loopback HTTP/1.1 "server": a process that accepts one TCP
  # connection, reads the request, and emits a canned response. Returns
  # `{port, server_pid}` so the test can target `http://127.0.0.1:port`.
  defp h1_canned_server(canned_response, opts \\ []) do
    parent = self()
    ref = make_ref()
    expect_request? = Keyword.get(opts, :capture_request, false)

    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    server_pid =
      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)

        if expect_request? do
          request_bytes = read_request(sock, "")
          send(parent, {ref, :request, request_bytes})
        else
          # Drain the request so the kernel buffer doesn't backpressure
          # the client.
          _ = read_request(sock, "")
        end

        :ok = :gen_tcp.send(sock, canned_response)
        :gen_tcp.close(sock)
      end)

    {port, server_pid, ref}
  end

  defp read_request(sock, acc) do
    case :gen_tcp.recv(sock, 0, 500) do
      {:ok, bytes} ->
        new_acc = acc <> bytes

        if String.contains?(new_acc, "\r\n\r\n") do
          # Headers complete. If the request declares a Content-Length,
          # keep reading until we've captured that many post-head bytes
          # (body may arrive in a separate packet from the head).
          read_request_body(sock, new_acc)
        else
          read_request(sock, new_acc)
        end

      _ ->
        acc
    end
  end

  defp read_request_body(sock, acc) do
    case extract_content_length(acc) do
      nil ->
        acc

      cl ->
        [_head, body_seen] = :binary.split(acc, "\r\n\r\n")
        remaining = cl - byte_size(body_seen)

        if remaining <= 0 do
          acc
        else
          case :gen_tcp.recv(sock, remaining, 500) do
            {:ok, body_bytes} -> acc <> body_bytes
            _ -> acc
          end
        end
    end
  end

  defp extract_content_length(request_bytes) do
    case Regex.run(~r/(?i)content-length:\s*(\d+)/, request_bytes) do
      [_, n] -> String.to_integer(n)
      _ -> nil
    end
  end

  describe "request/5 — HTTP/1.1, content-length response" do
    test "200 OK with small body returns a populated %Response{}" do
      response =
        "HTTP/1.1 200 OK\r\n" <>
          "Content-Type: text/plain\r\n" <>
          "Content-Length: 11\r\n" <>
          "\r\n" <>
          "hello world"

      {port, _pid, _ref} = h1_canned_server(response)

      assert {:ok, %Response{} = resp} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://127.0.0.1:#{port}/path",
                 [],
                 nil,
                 tenant_id: "test-tenant-cl"
               )

      assert resp.status == 200
      assert resp.body == "hello world"
      assert resp.headers["content-type"] == ["text/plain"]
      assert resp.headers["content-length"] == ["11"]
      assert resp.private[:protocol_version] == "HTTP/1.1"
      assert resp.private[:protocol_negotiated] == true
      assert resp.private[:alpn_protocol] == nil
    end

    test "request line + Host header sent to upstream" do
      response = "HTTP/1.1 204 No Content\r\nContent-Length: 0\r\n\r\n"
      {port, _pid, ref} = h1_canned_server(response, capture_request: true)

      assert {:ok, %Response{status: 204}} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://127.0.0.1:#{port}/abc?q=1",
                 [{"Accept", "*/*"}],
                 nil,
                 tenant_id: "test-tenant-line"
               )

      assert_receive {^ref, :request, request_bytes}, 1_000
      assert request_bytes =~ "GET /abc?q=1 HTTP/1.1\r\n"
      assert request_bytes =~ "Host: 127.0.0.1:#{port}\r\n"
      assert request_bytes =~ "Accept: */*\r\n"
    end

    test "request body adds Content-Length and sends body bytes" do
      response = "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nOK"
      {port, _pid, ref} = h1_canned_server(response, capture_request: true)

      assert {:ok, %Response{status: 200, body: "OK"}} =
               StreamingHttpAdapter.request(
                 :post,
                 "http://127.0.0.1:#{port}/r",
                 [{"Content-Type", "application/json"}],
                 ~s({"a":1}),
                 tenant_id: "test-tenant-postbody"
               )

      assert_receive {^ref, :request, request_bytes}, 1_000
      assert request_bytes =~ "POST /r HTTP/1.1\r\n"
      assert request_bytes =~ "Content-Length: 7\r\n"
      assert String.ends_with?(request_bytes, ~s({"a":1}))
    end
  end

  describe "request/5 — HTTP/1.1, chunked response" do
    test "chunked body is decoded (framing stripped)" do
      response =
        "HTTP/1.1 200 OK\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "\r\n" <>
          "5\r\nhello\r\n" <>
          "6\r\n world\r\n" <>
          "0\r\n\r\n"

      {port, _pid, _ref} = h1_canned_server(response)

      assert {:ok, %Response{status: 200, body: "hello world"}} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://127.0.0.1:#{port}/c",
                 [],
                 nil,
                 tenant_id: "test-tenant-chunked"
               )
    end

    test "chunked body with trailers drops trailers; payload only" do
      response =
        "HTTP/1.1 200 OK\r\n" <>
          "Transfer-Encoding: chunked\r\n" <>
          "Trailer: X-Hash\r\n" <>
          "\r\n" <>
          "3\r\nabc\r\n" <>
          "0\r\nX-Hash: deadbeef\r\n\r\n"

      {port, _pid, _ref} = h1_canned_server(response)

      assert {:ok, %Response{status: 200, body: "abc"}} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://127.0.0.1:#{port}/t",
                 [],
                 nil,
                 tenant_id: "test-tenant-trailers"
               )
    end
  end

  describe "request/5 — HTTP/1.1, transport errors" do
    test "peer closes pre-headers → {:error, _}" do
      parent = self()
      ref = make_ref()

      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        :gen_tcp.close(listener)
        # Read enough of the request so the client's send completes,
        # then close the connection without sending any response.
        _ = read_request(sock, "")
        :gen_tcp.close(sock)
        send(parent, {ref, :done})
      end)

      assert {:error, _reason} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://127.0.0.1:#{port}/x",
                 [],
                 nil,
                 tenant_id: "test-tenant-closed",
                 timeout: 1_000
               )

      assert_receive {^ref, :done}, 2_000
    end

    test "invalid url (no host) → {:error, :invalid_url}" do
      assert {:error, :invalid_url} =
               StreamingHttpAdapter.request(:get, "/no-host", [], nil)
    end
  end

  describe "request/5 — protocol preference" do
    test "unknown protocol preference is rejected explicitly" do
      assert {:error, {:unknown_protocol_preference, :http3}} =
               StreamingHttpAdapter.request(
                 :get,
                 "http://example.test/",
                 [],
                 nil,
                 protocol_preference: :http3
               )
    end
  end

  ## ── HTTP/2 outbound — loopback peer scaffold ─────────────────────────

  # Spawns a pre-registered H2ConnectionHolder backed by a loopback TCP
  # socket. The test process owns the OTHER end of the socket and acts
  # as the upstream H2 server peer — it reads frames the holder writes
  # and writes frames the holder consumes. The adapter, when called
  # with the matching tenant_id + host + port + scheme, finds the
  # holder via `H2HolderRegistry` and skips connect/handshake entirely.
  defp h2_holder_via_registry(tenant_id, opts \\ []) do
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

    holder_sock =
      receive do
        {^ref, s} -> s
      after
        2_000 -> raise "loopback accept timeout"
      end

    holder_opts =
      [
        upstream_socket: holder_sock,
        tenant_id: tenant_id,
        host: "127.0.0.1",
        port: port,
        scheme: :http,
        defer_activate: true,
        idle_close_ms: 60_000,
        registry_key: {tenant_id, "127.0.0.1", port, :http}
      ] ++ opts

    {:ok, holder} = H2ConnectionHolder.start_link(holder_opts)
    :ok = :gen_tcp.controlling_process(holder_sock, holder)
    :ok = H2ConnectionHolder.activate(holder)

    %{holder: holder, peer: peer_sock, port: port, tenant_id: tenant_id}
  end

  defp peer_state,
    do: %{router: H2FrameRouter.new(), pending: [], hpack_dec: H2HpackCodecPair.new(4096, 4096)}

  defp recv_one_frame(_peer, %{pending: [frame | rest]} = state),
    do: {frame, %{state | pending: rest}}

  defp recv_one_frame(peer_sock, %{pending: []} = state) do
    case :gen_tcp.recv(peer_sock, 0, 1_000) do
      {:ok, bytes} ->
        {:ok, frames, new_router} = H2FrameRouter.feed(state.router, bytes)

        case frames do
          [frame | rest] -> {frame, %{state | router: new_router, pending: rest}}
          [] -> recv_one_frame(peer_sock, %{state | router: new_router})
        end

      other ->
        raise "frame recv failed: #{inspect(other)}"
    end
  end

  defp send_peer_headers(peer_sock, hpack, sid, decoded, end_stream?) do
    {:ok, header_block, new_hpack} = H2HpackCodecPair.encode(hpack, decoded)
    flags = 0x4 ||| if end_stream?, do: 0x1, else: 0
    frame = encode_frame(0x1, flags, sid, header_block)
    :ok = :gen_tcp.send(peer_sock, frame)
    new_hpack
  end

  defp send_peer_data(peer_sock, sid, payload, end_stream?) do
    flags = if end_stream?, do: 0x1, else: 0
    frame = encode_frame(0x0, flags, sid, payload)
    :ok = :gen_tcp.send(peer_sock, frame)
  end

  defp send_peer_rst_stream(peer_sock, sid, error_code) do
    frame = encode_frame(0x3, 0, sid, <<error_code::32>>)
    :ok = :gen_tcp.send(peer_sock, frame)
  end

  defp encode_frame(type, flags, stream_id, payload) do
    length = byte_size(payload)
    <<length::24, type::8, flags::8, 0::1, stream_id::31, payload::binary>>
  end

  describe "request/5 — HTTP/2 outbound" do
    test "GET with no body — response head + data + end_stream" do
      ctx = h2_holder_via_registry("test-h2-get")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      task =
        Task.async(fn ->
          StreamingHttpAdapter.request(
            :get,
            "http://127.0.0.1:#{ctx.port}/foo",
            [{"accept", "text/plain"}],
            nil,
            tenant_id: ctx.tenant_id,
            protocol_preference: :http2,
            timeout: 2_000
          )
        end)

      ps = peer_state()
      {frame, ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, header_block} = frame

      {:ok, decoded, _} =
        H2HpackCodecPair.decode(H2HpackCodecPair.new(4096, 4096), header_block)

      assert {":method", "GET"} in decoded
      assert {":scheme", "http"} in decoded
      assert {":authority", "127.0.0.1:#{ctx.port}"} in decoded
      assert {":path", "/foo"} in decoded
      assert {"accept", "text/plain"} in decoded

      _peer_hpack =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [
            {":status", "200"},
            {"content-type", "text/plain"}
          ],
          false
        )

      send_peer_data(ctx.peer, sid, "h2-hello", true)

      assert {:ok, %Response{status: 200, body: "h2-hello"} = resp} = Task.await(task, 3_000)
      assert resp.headers["content-type"] == ["text/plain"]
      assert resp.trailers == nil
      assert resp.private[:protocol_version] == "HTTP/2"
      assert resp.private[:alpn_protocol] == "h2"

      _ = ps
    end

    test "POST with body — request body framed + response with trailers" do
      ctx = h2_holder_via_registry("test-h2-post-trailers")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      task =
        Task.async(fn ->
          StreamingHttpAdapter.request(
            :post,
            "http://127.0.0.1:#{ctx.port}/submit",
            [{"content-type", "application/json"}],
            ~s({"a":1}),
            tenant_id: ctx.tenant_id,
            protocol_preference: :http2,
            timeout: 2_000
          )
        end)

      ps = peer_state()
      {headers_frame, ps} = recv_one_frame(ctx.peer, ps)
      # tuple is {:headers, sid, end_stream, end_headers, block}
      assert {:headers, sid, false, true, _hb} = headers_frame

      {data_frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:data, ^sid, true, ~s({"a":1})} = data_frame

      _peer_hpack =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [{":status", "200"}, {"x-h2-body", "yes"}],
          false
        )

      send_peer_data(ctx.peer, sid, "abc", false)
      send_peer_data(ctx.peer, sid, "def", false)

      _ =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [{"x-trailer-1", "tval"}],
          true
        )

      assert {:ok, %Response{} = resp} = Task.await(task, 3_000)
      assert resp.status == 200
      assert resp.body == "abcdef"
      assert resp.headers["x-h2-body"] == ["yes"]
      assert resp.trailers == [{"x-trailer-1", "tval"}]
    end

    test "upstream RST_STREAM surfaces as {:error, {:upstream_rst, code}}" do
      ctx = h2_holder_via_registry("test-h2-rst")

      task =
        Task.async(fn ->
          StreamingHttpAdapter.request(
            :get,
            "http://127.0.0.1:#{ctx.port}/abort",
            [],
            nil,
            tenant_id: ctx.tenant_id,
            protocol_preference: :http2,
            timeout: 2_000
          )
        end)

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      # 0xa = HTTP_1_1_REQUIRED — arbitrary nonzero code for the test.
      send_peer_rst_stream(ctx.peer, sid, 0xA)

      assert {:error, {:upstream_rst, 0xA}} = Task.await(task, 3_000)
    end

    test "head-only response (status 204, end_stream on HEADERS) → empty body" do
      ctx = h2_holder_via_registry("test-h2-204")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)

      task =
        Task.async(fn ->
          StreamingHttpAdapter.request(
            :delete,
            "http://127.0.0.1:#{ctx.port}/r/1",
            [],
            nil,
            tenant_id: ctx.tenant_id,
            protocol_preference: :http2,
            timeout: 2_000
          )
        end)

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      _ = send_peer_headers(ctx.peer, peer_hpack, sid, [{":status", "204"}], true)

      assert {:ok, %Response{status: 204, body: ""}} = Task.await(task, 3_000)
    end
  end

  describe "request_async/5 — fallback paths" do
    test "no response_callback → {:fallback_to_sync, :no_callback}" do
      assert {:fallback_to_sync, :no_callback} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://example.test/",
                 [],
                 nil,
                 protocol_preference: :http2
               )
    end

    test "non-:http2 preference → {:fallback_to_sync, :not_http2}" do
      cb = fn _ -> :ok end

      assert {:fallback_to_sync, :not_http2} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://example.test/",
                 [],
                 nil,
                 protocol_preference: :http1,
                 response_callback: cb
               )
    end

    test "invalid url → {:error, :invalid_url}" do
      cb = fn _ -> :ok end

      assert {:error, :invalid_url} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "/no-host",
                 [],
                 nil,
                 protocol_preference: :http2,
                 response_callback: cb
               )
    end
  end

  describe "request_async/5 — HTTP/2 happy path" do
    test "callback receives status, headers, data chunks; completion has %Response{}" do
      ctx = h2_holder_via_registry("test-h2-async-happy")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)
      parent = self()

      callback = fn message -> send(parent, {:cb, message}) end

      assert {:ok, caller_ref, :http2} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://127.0.0.1:#{ctx.port}/async",
                 [{"accept", "text/plain"}],
                 nil,
                 tenant_id: ctx.tenant_id,
                 protocol_preference: :http2,
                 response_callback: callback,
                 timeout: 2_000
               )

      assert is_reference(caller_ref)

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      _ =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [{":status", "200"}, {"content-type", "text/plain"}],
          false
        )

      send_peer_data(ctx.peer, sid, "alpha", false)
      send_peer_data(ctx.peer, sid, "beta", true)

      assert_receive {:cb, {:status, 200}}, 2_000
      assert_receive {:cb, {:headers, [{"content-type", "text/plain"}]}}, 1_000
      assert_receive {:cb, {:data, "alpha"}}, 1_000
      assert_receive {:cb, {:data, "beta"}}, 1_000

      assert_receive {:http2_completion, ^caller_ref, {:ok, %Response{} = resp}}, 2_000
      assert resp.status == 200
      # The callback already delivered every chunk; the completion struct
      # carries an empty body so the finalize path doesn't feed the same
      # bytes into the recording collector a second time.
      assert resp.body == ""
      assert resp.headers["content-type"] == ["text/plain"]
    end

    test "response trailers fire {:trailers, _} callback before completion" do
      ctx = h2_holder_via_registry("test-h2-async-trailers")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)
      parent = self()

      assert {:ok, caller_ref, :http2} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://127.0.0.1:#{ctx.port}/t",
                 [],
                 nil,
                 tenant_id: ctx.tenant_id,
                 protocol_preference: :http2,
                 response_callback: fn m -> send(parent, {:cb, m}) end,
                 timeout: 2_000
               )

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      _ =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [{":status", "200"}],
          false
        )

      send_peer_data(ctx.peer, sid, "abc", false)

      _ =
        send_peer_headers(
          ctx.peer,
          peer_hpack,
          sid,
          [{"x-final", "yes"}],
          true
        )

      assert_receive {:cb, {:status, 200}}, 2_000
      assert_receive {:cb, {:headers, _}}, 1_000
      assert_receive {:cb, {:data, "abc"}}, 1_000
      assert_receive {:cb, {:trailers, [{"x-final", "yes"}]}}, 1_000

      assert_receive {:http2_completion, ^caller_ref, {:ok, %Response{trailers: trailers}}},
                     2_000

      assert trailers == [{"x-final", "yes"}]
    end

    test "upstream RST_STREAM → {:http2_completion, ref, {:error, _}}" do
      ctx = h2_holder_via_registry("test-h2-async-rst")
      parent = self()

      assert {:ok, caller_ref, :http2} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://127.0.0.1:#{ctx.port}/r",
                 [],
                 nil,
                 tenant_id: ctx.tenant_id,
                 protocol_preference: :http2,
                 response_callback: fn m -> send(parent, {:cb, m}) end,
                 timeout: 2_000
               )

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      send_peer_rst_stream(ctx.peer, sid, 0x2)

      assert_receive {:http2_completion, ^caller_ref, {:error, {:upstream_rst, 0x2}}}, 2_000
    end

    test "h2_alpn_failure?/1 — ALPN no-match shapes trigger fallback; transport errors don't" do
      # Raw :ssl.connect shape (H2Connector.open doesn't wrap).
      assert StreamingHttpAdapter.h2_alpn_failure?(
               {:tls_alert,
                {:no_application_protocol,
                 ~c"TLS client: In state hello received SERVER ALERT: Fatal - No application protocol\n"}}
             )

      # Wrapped shape (H1Connection.connect_tls wraps).
      assert StreamingHttpAdapter.h2_alpn_failure?(
               {:tls_connect_failed, {:tls_alert, {:no_application_protocol, ~c"server alert"}}}
             )

      # Explicit post-handshake H2Connector checks.
      assert StreamingHttpAdapter.h2_alpn_failure?(:alpn_no_h2)
      assert StreamingHttpAdapter.h2_alpn_failure?({:alpn_negotiated_other, "http/1.1"})

      # Other tls_connect_failed shapes (econnrefused, timeout) MUST NOT
      # trigger fallback — those are unrelated transport problems.
      refute StreamingHttpAdapter.h2_alpn_failure?({:tls_connect_failed, :econnrefused})
      refute StreamingHttpAdapter.h2_alpn_failure?({:tls_connect_failed, :timeout})

      # Random other errors don't fall back either.
      refute StreamingHttpAdapter.h2_alpn_failure?({:error, :something_else})
      refute StreamingHttpAdapter.h2_alpn_failure?(:noproc)
    end

    test "callback that raises does not crash the drainer; completion still arrives" do
      ctx = h2_holder_via_registry("test-h2-async-cb-raise")
      peer_hpack = H2HpackCodecPair.new(4096, 4096)
      parent = self()

      callback = fn
        {:data, _} ->
          send(parent, :cb_raised)
          raise "boom"

        m ->
          send(parent, {:cb, m})
      end

      assert {:ok, caller_ref, :http2} =
               StreamingHttpAdapter.request_async(
                 :get,
                 "http://127.0.0.1:#{ctx.port}/c",
                 [],
                 nil,
                 tenant_id: ctx.tenant_id,
                 protocol_preference: :http2,
                 response_callback: callback,
                 timeout: 2_000
               )

      ps = peer_state()
      {frame, _ps} = recv_one_frame(ctx.peer, ps)
      assert {:headers, sid, true, true, _hb} = frame

      _ = send_peer_headers(ctx.peer, peer_hpack, sid, [{":status", "200"}], false)
      send_peer_data(ctx.peer, sid, "boom-body", true)

      assert_receive :cb_raised, 1_000
      assert_receive {:http2_completion, ^caller_ref, {:ok, %Response{status: 200}}}, 2_000
    end
  end
end
