defmodule ReactiveProxy.Proxy.Streaming.H1PoolForwarderTest do
  use ExUnit.Case, async: false

  alias ReactiveProxy.Proxy.Streaming.H1PoolForwarder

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
      spawn_link(fn ->
        upstream_loop(listener, response_bytes, sticky?, parent)
      end)

    {port, pid}
  end

  defp upstream_loop(listener, response_bytes, sticky?, parent) do
    case :gen_tcp.accept(listener, 5_000) do
      {:ok, sock} ->
        send(parent, :upstream_accepted)
        spawn_link(fn -> serve_one(sock, response_bytes, sticky?) end)
        upstream_loop(listener, response_bytes, sticky?, parent)

      _ ->
        :ok
    end
  end

  defp serve_one(sock, response_bytes, sticky?) do
    # Read request bytes, respond. If sticky?, loop on keep-alive.
    case read_until_request_end(sock) do
      {:ok, _request} ->
        :ok = :gen_tcp.send(sock, response_bytes)
        if sticky?, do: serve_one(sock, response_bytes, sticky?), else: :gen_tcp.close(sock)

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
          case content_length(new_acc) do
            n when n > 0 ->
              [_head, rest] = :binary.split(new_acc, "\r\n\r\n")
              read_body(sock, rest, n - byte_size(rest))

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

    spawn_link(fn ->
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
        cond do
          String.contains?(bytes, "Transfer-Encoding: chunked") ->
            String.contains?(body, "0\r\n\r\n")

          true ->
            cl = content_length(bytes)
            byte_size(body) >= cl
        end

      _ ->
        false
    end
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

      Task.await(task, 3_000)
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

      Task.await(task, 3_000)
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

      Task.await(task, 3_000)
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
    # runs when the tenant has no body inspection configured — body-matcher
    # tenants prebuffer under-cap bodies and replay the raw stream verbatim
    # (terminator-correct). Pin `body_inspection_required: false` so the
    # request takes the pump path, matching the production tenant.
    test "second chunked POST on the pooled connection is not prefixed by a stray terminator" do
      parent = self()
      {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
      {:ok, upstream_port} = :inet.port(listener)

      spawn_link(fn ->
        {:ok, sock} = :gen_tcp.accept(listener, 5_000)
        chunked_upstream_loop(sock, parent, <<>>, 2)
      end)

      tenant_id = "h1pf-chunked-#{:rand.uniform(1_000_000)}"
      :ok = ReactiveProxy.Settings.TenantFlags.put(tenant_id, %{body_inspection_required: false})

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

      Task.await(task, 3_000)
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
      consume_chunked_body(sock, ReactiveProxy.Proxy.Streaming.H1ChunkedDecoder.new(), rest)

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
    case ReactiveProxy.Proxy.Streaming.H1ChunkedDecoder.feed(decoder, buffer) do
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
      # decision was made — the test upstream answers 200 (not 101)
      # so the upgrade fails inside `WebSocketUpgrade`, which writes a
      # 500 to inbound (reached upstream, upgrade declined — 502 is
      # reserved for "couldn't connect") and returns `{:error, _}`; the
      # forwarder maps that to `:ok`. End-to-end WS behaviour is covered in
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
      #                writing a 502 to inbound (expected here);
      # `{:error,_}` = unexpected forwarder-level error (also accepted
      #                for robustness as the upstream-non-101 path may
      #                evolve).
      # Old `{:ws_fallback, _}` is no longer reachable post-T104.
      assert result in [:ok, :hijacked] or match?({:error, _}, result),
             "expected WS handoff to streaming upgrade, got: #{inspect(result)}"

      # Inbound should have received a 500 (upstream reached but didn't
      # speak WS — 502 is reserved for "couldn't connect").
      case :gen_tcp.recv(client_sock, 0, 1_000) do
        {:ok, data} ->
          assert data =~ "HTTP/1.1 500", "expected 500 from failed upgrade, got: #{inspect(data)}"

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
        [:reactive_proxy, :streaming, :h1_pool, :request, :start],
        [:reactive_proxy, :streaming, :h1_pool, :request, :stop]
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
      Task.await(task, 3_000)

      assert_received {:tlm, [:reactive_proxy, :streaming, :h1_pool, :request, :start],
                       start_meas, start_meta}

      assert is_integer(start_meas.system_time)
      assert start_meta.tenant_id == tenant
      assert start_meta.host == "127.0.0.1"
      assert start_meta.port == upstream_port
      assert start_meta.method == "GET"
      assert start_meta.scheme == :http

      assert_received {:tlm, [:reactive_proxy, :streaming, :h1_pool, :request, :stop], stop_meas,
                       stop_meta}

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

      Task.await(task, 3_000)
    end

    defp pick_unused_port do
      {:ok, listener} = :gen_tcp.listen(0, [])
      {:ok, port} = :inet.port(listener)
      :gen_tcp.close(listener)
      port
    end
  end

  describe "StreamBudget — per-tenant concurrency cap spans H1" do
    test "returns 503 + close without contacting upstream when the tenant budget is exhausted" do
      alias ReactiveProxy.Proxy.StreamBudget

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

      Task.await(task, 3_000)
    end

    test "releases the claimed slot after a successful request (next request succeeds)" do
      alias ReactiveProxy.Proxy.StreamBudget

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

      Task.await(task, 3_000)

      {active, _budget} = StreamBudget.get_budget(tenant_id)
      assert active == 0, "expected all H1 budget slots released, got #{active} still active"
    end

    test "releases the claimed slot when the upstream request fails (502)" do
      alias ReactiveProxy.Proxy.StreamBudget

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

      Task.await(task, 3_000)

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

      spawn_link(fn ->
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

      Task.await(task, 3_000)
    end
  end
end
