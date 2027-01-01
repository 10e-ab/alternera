defmodule Alternera.Proxy.Streaming.H1ConnectionPoolLifetimeTest do
  @moduledoc """
  What becomes of a pooled connection between two requests, and of one in
  use when its pool, its caller or its upstream goes, over TCP and TLS.
  """
  # async: false — stops real pools under the application's supervisor, and
  # waits for the pools' one-second watch.
  use ExUnit.Case, async: false

  import Alternera.TestHelpers, only: [assert_eventually: 1]

  alias Alternera.Proxy.Streaming.{H1Connection, H1ConnectionPool, H1NimbleWorker}

  @answer "HTTP/1.1 200 OK\r\ncontent-length: 2\r\n\r\nhi"

  setup_all do
    dir = Path.join(System.tmp_dir!(), "h1_pool_lifetime_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {cert, key} = {Path.join(dir, "cert.pem"), Path.join(dir, "key.pem")}

    {_, 0} =
      System.cmd(
        "openssl",
        ~w(req -x509 -newkey rsa:2048 -nodes -days 2 -subj /CN=localhost -keyout) ++
          [key, "-out", cert],
        stderr_to_stdout: true
      )

    %{cert: cert, key: key}
  end

  for scheme <- [:http, :https] do
    describe "#{scheme}:" do
      @describetag scheme: scheme
      setup :pool

      test "a clean connection is reused, and stays the pool's", ctx do
        {upstream, conn} = serve_one(ctx)
        {^upstream, again} = serve_one(ctx, upstream)
        assert again.socket == conn.socket
        assert again.socket_owner == ctx.pool
      end

      test "bytes sent after a response do not answer the next request", ctx do
        {upstream, conn} = serve_one(ctx)
        :ok = put(ctx, upstream, "HTTP/1.1 408 Request Timeout\r\ncontent-length: 0\r\n\r\n")
        Process.sleep(100)
        {_other, fresh} = serve_one(ctx)
        refute fresh.socket == conn.socket
      end

      test "a connection closed after its response is not given to a request", ctx do
        {upstream, conn} = serve_one(ctx)
        close(ctx, upstream)
        Process.sleep(100)
        {_other, fresh} = serve_one(ctx)
        refute fresh.socket == conn.socket
      end

      test "a request in flight outlives its pool", ctx do
        {upstream, _conn} = serve_one(ctx)
        request = start_request(ctx, upstream)
        :ok = H1ConnectionPool.terminate_pool(ctx.pool)
        refute Process.alive?(ctx.pool)

        # The pool told the caller that the connection is its own now.
        assert {:messages, [{H1NimbleWorker, :given, _}]} = Process.info(request.pid, :messages)

        :ok = put(ctx, upstream, @answer)
        assert {:ok, 200} = Task.await(request)
        # Its pool is gone, so the caller closed the connection.
        assert {:error, _closed} = get(ctx, upstream)
      end

      test "a request that exits after its pool stopped leaves no connection open", ctx do
        {upstream, _conn} = serve_one(ctx)

        assert {:error, :boom} =
                 H1ConnectionPool.transaction(ctx.pool, fn _conn ->
                   :ok = H1ConnectionPool.terminate_pool(ctx.pool)
                   exit(:boom)
                 end)

        assert {:error, _closed} = get(ctx, upstream)
      end

      test "bytes the pool was told of but has not read about are not lost", ctx do
        {upstream, conn} = serve_one(ctx)
        # Idle long enough to be watched.
        Process.sleep(2_200)
        :ok = :sys.suspend(ctx.pool)

        caller =
          Task.async(fn ->
            H1ConnectionPool.transaction(ctx.pool, fn conn -> {:close, conn.socket, conn} end)
          end)

        # The checkout waits in the pool's mailbox, and the bytes behind it.
        assert_eventually(fn ->
          assert {:message_queue_len, 1} = Process.info(ctx.pool, :message_queue_len)
        end)

        :ok = put(ctx, upstream, "HTTP/1.1 408 X\r\ncontent-le")
        Process.sleep(100)
        :ok = :sys.resume(ctx.pool)
        assert {:ok, socket} = Task.await(caller)
        refute socket == conn.socket
      end

      test "a caller killed in its request closes the connection", ctx do
        {upstream, _conn} = serve_one(ctx)
        request = start_request(ctx, upstream)
        Process.unlink(request.pid)
        Process.exit(request.pid, :kill)
        assert {:error, _closed} = get(ctx, upstream)
        {other, _conn} = serve_one(ctx)
        refute other == upstream
      end

      test "a connection returned as its pool stops is closed", ctx do
        {upstream, _conn} = serve_one(ctx)
        test = self()

        # The pool is held still, so it finds the checkin in its mailbox when
        # it is told to stop. The caller lives on, so its end closes nothing.
        caller =
          spawn_link(fn ->
            {:ok, :ok} =
              H1ConnectionPool.transaction(ctx.pool, fn conn ->
                :ok = :sys.suspend(ctx.pool)
                {:ok, :ok, conn}
              end)

            send(test, :returned)
            Process.sleep(:infinity)
          end)

        assert_receive :returned, 1_000
        :ok = H1ConnectionPool.terminate_pool(ctx.pool)
        assert {:error, _closed} = get(ctx, upstream)
        assert Process.alive?(caller)
      end

      test "a worker returned undialed is the next caller's to dial and the pool's to keep",
           ctx do
        {:ok, nil} = H1ConnectionPool.transaction(ctx.pool, &{:ok, &1.socket, &1})

        dial = fn conn ->
          {:ok, conn} = H1Connection.connect(conn)
          {:ok, conn, conn}
        end

        {:ok, conn} =
          Task.await(Task.async(fn -> H1ConnectionPool.transaction(ctx.pool, dial) end))

        upstream = next_upstream()
        # The process that dialed it has ended; the connection has not.
        {^upstream, again} = serve_one(ctx, upstream)
        assert again.socket == conn.socket
      end
    end
  end

  test "callers queued at an upstream that closes after each answer take turns" do
    ctx = Map.merge(%{scheme: :http}, pool(%{scheme: :http}))

    test = self()

    # Every connection returned is closed already, and a caller is waiting.
    request = fn conn ->
      {:ok, conn} = H1Connection.connect(conn)
      send(test, {:dialed, self()})
      receive do: (:closed -> {:ok, :ok, conn})
    end

    callers =
      for _ <- 1..2 do
        Task.async(fn ->
          for _ <- 1..10, do: {:ok, :ok} = H1ConnectionPool.transaction(ctx.pool, request)
        end)
      end

    order =
      for _ <- 1..20 do
        assert_receive {:dialed, caller}, 1_000
        :gen_tcp.close(next_upstream())
        Process.sleep(10)
        send(caller, :closed)
        caller
      end

    Task.await_many(callers)
    # Neither waits through more than a turn or two of the other's.
    assert order |> Enum.chunk_by(& &1) |> Enum.all?(&(length(&1) <= 2))
  end

  test "every closed connection is passed over without spending the retry" do
    ctx = Map.merge(%{scheme: :http}, pool(%{scheme: :http, size: 3}))
    me = self()

    callers =
      for _ <- 1..3 do
        Task.async(fn ->
          H1ConnectionPool.transaction(ctx.pool, fn conn ->
            {:ok, conn} = H1Connection.connect(conn)
            send(me, :dialed)
            receive do: (:return -> {:ok, :ok, conn})
          end)
        end)
      end

    for _ <- 1..3, do: assert_receive(:dialed, 1_000)
    Enum.each(callers, &send(&1.pid, :return))
    Task.await_many(callers)
    for _ <- 1..3, do: :gen_tcp.close(next_upstream())
    Process.sleep(100)

    assert {:ok, nil} =
             H1ConnectionPool.transaction(ctx.pool, fn conn -> {:close, conn.socket, conn} end)
  end

  ## ── upstream and requests ─────────────────────────────────────────────

  defp pool(%{scheme: scheme} = ctx) do
    tls = if scheme == :https, do: [certfile: ctx.cert, keyfile: ctx.key], else: nil
    opts = [:binary, active: false, reuseaddr: true, backlog: 16]

    {:ok, listener} = if tls, do: :ssl.listen(0, opts ++ tls), else: :gen_tcp.listen(0, opts)
    {:ok, {_, port}} = if tls, do: :ssl.sockname(listener), else: :inet.sockname(listener)
    me = self()
    spawn_link(fn -> accept(scheme, listener, me) end)

    # No tenant: a TLS dial reads the tenant's settings. The port keeps the
    # pool to this test.
    {:ok, pool} =
      H1ConnectionPool.acquire(nil, "127.0.0.1", port, scheme,
        size: Map.get(ctx, :size, 1),
        tls_opts: [verify: :verify_none]
      )

    %{pool: pool}
  end

  defp accept(:http, listener, test) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        :ok = :gen_tcp.controlling_process(socket, test)
        send(test, {:upstream, socket})
        accept(:http, listener, test)

      {:error, _closed} ->
        :ok
    end
  end

  defp accept(:https, listener, test) do
    with {:ok, socket} <- :ssl.transport_accept(listener) do
      case :ssl.handshake(socket) do
        {:ok, socket} ->
          :ok = :ssl.controlling_process(socket, test)
          send(test, {:upstream, socket})

        {:error, _} ->
          :ok
      end

      accept(:https, listener, test)
    end
  end

  # One exchange: on a new connection, or on `upstream` when given. Answers
  # the upstream's end of it and the conn as the caller had it.
  defp serve_one(ctx, upstream \\ nil) do
    {:ok, result} =
      H1ConnectionPool.transaction(ctx.pool, fn conn ->
        {:ok, conn} = send_request(conn)
        upstream = upstream || next_upstream()
        {:ok, _request} = get(ctx, upstream)
        :ok = put(ctx, upstream, @answer)
        {:ok, 200, _headers, _head, conn} = H1Connection.recv_response_head(conn, 1_000)
        {:ok, 2, _acc, conn} = H1Connection.recv_body_to(conn, fn _ -> :ok end, nil, [])
        {:ok, {upstream, conn}, conn}
      end)

    result
  end

  defp next_upstream do
    receive do
      {:upstream, socket} -> socket
    after
      2_000 -> flunk("the pool did not dial")
    end
  end

  # A request sent on the pooled connection `upstream`, waiting for its answer.
  defp start_request(ctx, upstream) do
    task =
      Task.async(fn ->
        H1ConnectionPool.transaction(ctx.pool, fn conn ->
          {:ok, conn} = send_request(conn)

          case H1Connection.recv_response_head(conn, 3_000) do
            {:ok, status, _headers, _head, conn} ->
              {:ok, 2, _acc, conn} = H1Connection.recv_body_to(conn, fn _ -> :ok end, nil, [])
              {:ok, status, conn}

            {:error, reason, conn} ->
              {:error, reason, conn}
          end
        end)
      end)

    assert {:ok, _request} = get(ctx, upstream)
    task
  end

  defp send_request(conn),
    do: H1Connection.send_request_head(conn, "GET / HTTP/1.1\r\n", "host: x\r\n\r\n")

  defp get(%{scheme: :http}, socket), do: :gen_tcp.recv(socket, 0, 1_000)
  defp get(%{scheme: :https}, socket), do: :ssl.recv(socket, 0, 1_000)
  defp put(%{scheme: :http}, socket, data), do: :gen_tcp.send(socket, data)
  defp put(%{scheme: :https}, socket, data), do: :ssl.send(socket, data)
  defp close(%{scheme: :http}, socket), do: :gen_tcp.close(socket)
  defp close(%{scheme: :https}, socket), do: :ssl.close(socket)
end
