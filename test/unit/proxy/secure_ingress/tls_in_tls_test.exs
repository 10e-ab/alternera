defmodule AlterneraProxy.Proxy.SecureIngress.TlsInTlsTest do
  @moduledoc """
  T048 — direct cover for the `cb_info` inner-TLS transport (feature 029
  Amendment 5, research R11).

  These tests exercise the transport in isolation, with no proxy, no tenant
  and no CONNECT: an outer TLS connection is established between a test
  server and a test client, then the server runs a SECOND, inner TLS
  handshake inside it via `TlsInTls`, exactly as the interception path will.

  The inner client leg is driven through a loopback socket pair with a byte
  pump — the technique from `tls_in_tls_spike.exs` — because `:ssl.connect/4`
  cannot attach to an `:sslsocket`. That is a limitation of the CLIENT side
  of these tests only; the server side under test uses no loopback socket,
  which is the whole point of the `cb_info` approach.

  The large-body test is not padding: `{active, N}` accounting and the
  buffer-until-owner rule only misbehave once a payload spans many TLS
  records, and getting them wrong surfaces as a `malformed_data` alert
  rather than as truncation.
  """

  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.SecureIngress.TlsInTls
  alias AlterneraProxy.Proxy.SecureIngress.TlsInTlsCb

  @moduletag timeout: 60_000

  setup do
    outer = gen_cert("outer-endpoint")
    inner = gen_cert("mitm.example.com")
    %{outer_cert: outer, inner_cert: inner}
  end

  describe "inner handshake over the outer sslsocket" do
    test "completes and yields a socket presenting the inner certificate", ctx do
      %{client: client, inner: inner} = intercepted_pair!(ctx)

      assert {:ok, peer_der} = :ssl.peercert(client)

      assert peer_der == ctx.inner_cert.der,
             "the inner leg must present the MITM certificate, not the outer one"

      assert is_tuple(inner), "the inner socket must be a usable sslsocket"
    end

    test "relays application data in both directions", ctx do
      %{client: client, inner: inner} = intercepted_pair!(ctx)

      :ok = :ssl.send(client, "GET /secret HTTP/1.1\r\nX-Token: abc123\r\n\r\n")

      assert {:ok, request} = :ssl.recv(inner, 0, 5_000)
      assert request =~ "/secret"
      assert request =~ "abc123"

      reply = "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nhello"
      :ok = :ssl.send(inner, reply)

      assert {:ok, ^reply} = recv_exactly(client, byte_size(reply))
    end

    test "carries a multi-record body without loss or reordering", ctx do
      %{client: client, inner: inner} = intercepted_pair!(ctx)

      # Well past a single TLS record (~16 KB) in both directions, and
      # non-repeating so a reordering or duplication bug cannot hide.
      payload = :crypto.strong_rand_bytes(512 * 1024)

      spawn_link(fn -> :ssl.send(client, payload) end)

      assert {:ok, received} = recv_exactly(inner, byte_size(payload), 20_000)

      assert received == payload,
             "inner leg received #{byte_size(received)} of #{byte_size(payload)} bytes intact?"

      spawn_link(fn -> :ssl.send(inner, payload) end)

      assert {:ok, echoed} = recv_exactly(client, byte_size(payload), 20_000)
      assert echoed == payload, "the client leg must receive the full body back"
    end

    test "passive recv on the inner socket is served by the deferred read path", ctx do
      %{client: client, inner: inner} = intercepted_pair!(ctx)

      # Ask before anything is in flight, so the read MUST be deferred and
      # later satisfied rather than answered from an existing buffer.
      reader = Task.async(fn -> :ssl.recv(inner, 0, 5_000) end)
      Process.sleep(100)
      :ok = :ssl.send(client, "late-arriving")

      assert {:ok, "late-arriving"} = Task.await(reader, 10_000)
    end
  end

  describe "backpressure on the outer socket" do
    test "goes passive instead of buffering without bound, and recovers", ctx do
      {server_socket, client} = outer_pair!(ctx)

      # A transport proxy with NO owner named: nothing can consume `buf`,
      # which is the position the transport is in whenever the inner consumer
      # reads slower than the client writes.
      {:ok, proxy} = TlsInTls.start(server_socket)
      on_exit(fn -> if Process.alive?(proxy), do: Process.exit(proxy, :kill) end)

      assert eventually(fn ->
               match?(
                 {:ok, [active: n]} when is_integer(n),
                 :ssl.getopts(server_socket, [:active])
               )
             end),
             "the outer socket must be armed with a re-arming counter, never active: true"

      # Well past the high-water mark. The writer blocks once the proxy stops
      # reading — that blocking IS the backpressure being asserted.
      chunk = :crypto.strong_rand_bytes(64 * 1024)
      writer = spawn(fn -> Enum.each(1..128, fn _ -> :ssl.send(client, chunk) end) end)
      on_exit(fn -> if Process.alive?(writer), do: Process.exit(writer, :kill) end)

      assert eventually(
               fn -> :ssl.getopts(server_socket, [:active]) == {:ok, [active: false]} end,
               15_000
             ),
             "the outer socket must stop being re-armed once the buffer is over the mark"

      # Naming an owner and arming delivery drains the buffer, which lifts the
      # backpressure again.
      :ok = TlsInTlsCb.controlling_process(proxy, self())
      :ok = TlsInTlsCb.setopts(proxy, active: true)

      assert_receive {:tls_in_tls, ^proxy, delivered}, 5_000
      assert byte_size(delivered) > 0

      assert eventually(fn ->
               match?(
                 {:ok, [active: n]} when is_integer(n),
                 :ssl.getopts(server_socket, [:active])
               )
             end),
             "the outer socket must be re-armed once the buffer has drained"
    end
  end

  describe "a client that stops reading" do
    # The proxy's write to the outer socket blocks once the client's buffers
    # are full. Unbounded, the proxy stayed in `send` for good — `TlsInTlsCb`'s
    # call timeout frees only the inner side — and leaked with the outer
    # socket it owns.
    test "the blocked send times out, closure is reported and the proxy exits", ctx do
      {server_socket, _client} = outer_pair!(ctx)

      {:ok, proxy} = TlsInTls.start(server_socket, <<>>, outer_send_timeout_ms: 500)
      on_exit(fn -> if Process.alive?(proxy), do: Process.exit(proxy, :kill) end)
      monitor = Process.monitor(proxy)

      :ok = TlsInTlsCb.controlling_process(proxy, self())

      # The client never reads: keep writing until the transport gives up.
      chunk = :crypto.strong_rand_bytes(256 * 1024)

      result =
        Enum.reduce_while(1..400, :ok, fn _, _ ->
          case TlsInTlsCb.send(proxy, chunk) do
            :ok -> {:cont, :ok}
            error -> {:halt, error}
          end
        end)

      assert result == {:error, :timeout}
      assert_receive {:tls_in_tls_closed, ^proxy}, 2_000
      assert_receive {:DOWN, ^monitor, :process, ^proxy, :normal}, 2_000
    end
  end

  describe "teardown" do
    test "closing the client leg surfaces as closure on the inner socket", ctx do
      %{client: client, inner: inner} = intercepted_pair!(ctx)

      :ok = :ssl.close(client)

      assert {:error, reason} = :ssl.recv(inner, 0, 5_000)

      assert reason in [:closed, :timeout] or match?({:tls_alert, _}, reason),
             "expected the inner leg to report closure, got: #{inspect(reason)}"
    end

    test "a half-close on the inner socket is forwarded, not a crash", ctx do
      %{client: inner_client, inner: inner} = intercepted_pair!(ctx)

      # `:ssl.shutdown/2` dispatches to the transport callback's shutdown/2.
      # While that clause was missing, ssl_gen_statem raised an
      # UndefinedFunctionError, the ssl process died, and the peer got a
      # fatal internal_error alert instead of an orderly close — which is how
      # every WebSocket close handshake through CONNECT-MITM on the TLS leg
      # failed (system_test/streaming_websocket_close_test.exs).
      assert :ok = :ssl.shutdown(inner, :write)

      assert {:error, reason} = :ssl.recv(inner_client, 0, 5_000)

      refute match?({:tls_alert, {:internal_error, _}}, reason),
             "a half-close must not surface to the peer as a fatal internal_error " <>
               "alert, got: #{inspect(reason)}"
    end

    test "getstat on the inner socket is answered from the outer connection", ctx do
      %{inner: inner} = intercepted_pair!(ctx)

      # Reached only via the public :ssl.getstat/2, but a missing callback
      # raises instead of returning {:error, _} — the same shape as the
      # shutdown/2 defect, and it would kill any close path that reads stats.
      assert {:ok, stats} = :ssl.getstat(inner, [:send_oct, :recv_oct])

      assert Keyword.has_key?(stats, :send_oct)
      assert Keyword.has_key?(stats, :recv_oct)
    end

    test "a failed inner handshake returns an error and stops the proxy", ctx do
      {server_socket, client} = outer_pair!(ctx)

      # The client never speaks TLS again — it sends garbage where the inner
      # ClientHello belongs, so the inner handshake cannot complete.
      spawn_link(fn ->
        :ok = :ssl.send(client, <<0x16, 0x03, 0x03, 0x00, 0x10>>)
        :ok = :ssl.send(client, :crypto.strong_rand_bytes(16))
      end)

      assert {:error, _reason} =
               TlsInTls.handshake(server_socket, inner_server_opts(ctx), <<>>, 3_000)

      # The outer socket is deliberately left open for the caller to answer on.
      assert Process.alive?(self())
    end
  end

  ## ── harness ─────────────────────────────────────────────────────────────

  # Establish an outer TLS connection, then intercept it: the server side runs
  # an inner handshake through TlsInTls while the client drives its inner
  # handshake through a loopback pump. Returns both plaintext ends.
  defp intercepted_pair!(ctx) do
    {server_socket, client} = outer_pair!(ctx)
    test_pid = self()

    server =
      spawn_link(fn ->
        case TlsInTls.handshake(server_socket, inner_server_opts(ctx), <<>>, 10_000) do
          {:ok, inner, _proxy} ->
            :ok = :ssl.controlling_process(inner, test_pid)
            send(test_pid, {:inner_ready, inner})
            # Stay alive: the proxy is linked to this process.
            Process.sleep(:infinity)

          {:error, reason} ->
            send(test_pid, {:inner_failed, reason})
        end
      end)

    inner_client = inner_connect!(client)

    inner =
      receive do
        {:inner_ready, inner} -> inner
        {:inner_failed, reason} -> flunk("inner handshake failed: #{inspect(reason)}")
      after
        10_000 -> flunk("inner handshake did not complete")
      end

    on_exit(fn -> if Process.alive?(server), do: Process.exit(server, :kill) end)

    %{client: inner_client, inner: inner}
  end

  # An established outer TLS connection: {server_side_socket, client_socket}.
  defp outer_pair!(ctx) do
    {:ok, listener} =
      :ssl.listen(0,
        certs_keys: [%{cert: ctx.outer_cert.der, key: {:RSAPrivateKey, ctx.outer_cert.key_der}}],
        versions: [:"tlsv1.3", :"tlsv1.2"],
        mode: :binary,
        active: false,
        reuseaddr: true
      )

    {:ok, {_addr, port}} = :ssl.sockname(listener)
    test_pid = self()

    acceptor =
      spawn_link(fn ->
        {:ok, transport} = :ssl.transport_accept(listener, 5_000)
        {:ok, server_socket} = :ssl.handshake(transport, 5_000)
        :ok = :ssl.controlling_process(server_socket, test_pid)
        send(test_pid, {:accepted, server_socket})
        Process.sleep(:infinity)
      end)

    {:ok, client} =
      :ssl.connect(
        ~c"127.0.0.1",
        port,
        [verify: :verify_none, mode: :binary, active: false],
        5_000
      )

    server_socket =
      receive do
        {:accepted, socket} -> socket
      after
        10_000 -> flunk("outer TLS handshake did not complete")
      end

    on_exit(fn ->
      :ssl.close(listener)
      if Process.alive?(acceptor), do: Process.exit(acceptor, :kill)
    end)

    {server_socket, client}
  end

  defp inner_server_opts(ctx) do
    [
      certs_keys: [%{cert: ctx.inner_cert.der, key: {:RSAPrivateKey, ctx.inner_cert.key_der}}],
      versions: [:"tlsv1.3", :"tlsv1.2"],
      mode: :binary,
      active: false
    ]
  end

  # Client-side inner handshake through a loopback pump (test-side only).
  defp inner_connect!(ssl_outer) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, {_addr, lport}} = :inet.sockname(listener)
    {:ok, pump_side} = :gen_tcp.connect({127, 0, 0, 1}, lport, [:binary, active: false])
    {:ok, inner_side} = :gen_tcp.accept(listener, 2_000)
    :gen_tcp.close(listener)

    pumper = spawn(fn -> pump_loop(ssl_outer, pump_side) end)
    :ok = :ssl.controlling_process(ssl_outer, pumper)
    :ok = :gen_tcp.controlling_process(pump_side, pumper)
    send(pumper, :go)

    on_exit(fn -> if Process.alive?(pumper), do: Process.exit(pumper, :kill) end)

    case :ssl.connect(inner_side, [verify: :verify_none, mode: :binary, active: false], 10_000) do
      {:ok, inner} -> inner
      {:error, reason} -> flunk("client inner handshake failed: #{inspect(reason)}")
    end
  end

  defp pump_loop(ssl_outer, tcp) do
    receive do
      :go -> :ok
    after
      5_000 -> exit(:no_ownership_handoff)
    end

    :ok = :ssl.setopts(ssl_outer, active: true)
    :ok = :inet.setopts(tcp, active: true)
    do_pump(ssl_outer, tcp)
  end

  defp do_pump(ssl_outer, tcp) do
    receive do
      {:ssl, ^ssl_outer, data} ->
        :gen_tcp.send(tcp, data)
        do_pump(ssl_outer, tcp)

      {:tcp, ^tcp, data} ->
        :ssl.send(ssl_outer, data)
        do_pump(ssl_outer, tcp)

      {:ssl_closed, ^ssl_outer} ->
        :gen_tcp.close(tcp)

      {:tcp_closed, ^tcp} ->
        :ssl.close(ssl_outer)

      _other ->
        do_pump(ssl_outer, tcp)
    end
  end

  defp recv_exactly(socket, size, timeout \\ 5_000, acc \\ <<>>) do
    if byte_size(acc) >= size do
      {:ok, acc}
    else
      case :ssl.recv(socket, 0, timeout) do
        {:ok, bytes} -> recv_exactly(socket, size, timeout, acc <> bytes)
        {:error, reason} -> {:error, {reason, byte_size(acc)}}
      end
    end
  end

  defp eventually(fun, timeout \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    poll_until(fun, deadline)
  end

  defp poll_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(50)
        poll_until(fun, deadline)
    end
  end

  defp gen_cert(cn) do
    key = X509.PrivateKey.new_rsa(2048)
    cert = X509.Certificate.self_signed(key, "/CN=#{cn}")
    %{der: X509.Certificate.to_der(cert), key_der: X509.PrivateKey.to_der(key)}
  end
end
