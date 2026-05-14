defmodule ReactiveProxy.Proxy.StreamingHttpAdapterTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.{Response, StreamingHttpAdapter}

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
          new_acc
        else
          read_request(sock, new_acc)
        end

      _ ->
        acc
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
      assert is_map(resp.private)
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
    test ":http2 preference returns {:error, :not_implemented_h2} (A.1 scope)" do
      assert {:error, :not_implemented_h2} =
               StreamingHttpAdapter.request(
                 :get,
                 "https://example.test/",
                 [],
                 nil,
                 protocol_preference: :http2
               )
    end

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
end
