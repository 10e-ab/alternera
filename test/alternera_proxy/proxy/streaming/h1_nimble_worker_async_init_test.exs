defmodule AlterneraProxy.Proxy.Streaming.H1NimbleWorkerAsyncInitTest do
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool}

  # Eager dial is OFF by default (its NimblePool async-init path triggers
  # an OTP VM segfault under burst — see H1NimbleWorker). These tests pin
  # the eager path's behavior for whenever it is deliberately enabled.
  setup do
    Application.put_env(:alternera_proxy, :h1_eager_dial, true)
    on_exit(fn -> Application.delete_env(:alternera_proxy, :h1_eager_dial) end)

    # The dialer fleet is not started at app boot when the flag is off
    # (H1Dialer.pool_specs/0 returns []), so start it for these tests —
    # eager dials fall back to lazy nil-socket workers without it.
    for i <- 0..15 do
      start_supervised!(
        Supervisor.child_spec({AlterneraProxy.Proxy.Streaming.H1Dialer, i},
          id: {:test_h1_dialer, i}
        )
      )
    end

    :ok
  end

  # Local TCP listener standing in for an upstream. The acceptor keeps
  # accepted sockets open (no reads/writes) — enough for the pool's eager
  # connect to succeed.
  defp start_listener do
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(lsock)
    acceptor = spawn_link(fn -> accept_loop(lsock) end)
    on_exit(fn -> Process.exit(acceptor, :kill) end)
    port
  end

  defp accept_loop(lsock) do
    case :gen_tcp.accept(lsock) do
      {:ok, _sock} -> accept_loop(lsock)
      {:error, _} -> :ok
    end
  end

  # A port guaranteed to refuse connections: bind, read, close.
  defp dead_port do
    {:ok, lsock} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(lsock)
    :gen_tcp.close(lsock)
    port
  end

  defp new_tenant_pool(port, opts) do
    tenant = Ecto.UUID.generate()
    on_exit(fn -> H1ConnectionPool.stop_tenant(tenant) end)
    {:ok, pool} = H1ConnectionPool.acquire(tenant, "127.0.0.1", port, :http, opts)
    pool
  end

  test "checkout hands out an already-connected worker (dial ran in pool-owned async init)" do
    port = start_listener()
    pool = new_tenant_pool(port, size: 2)

    # NimblePool queues the checkout until the async init delivers the
    # worker, so no sleep/retry is needed: a non-nil socket here proves the
    # dial happened during worker init, not in this caller.
    {:ok, connected?} =
      H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
        {:ok, not is_nil(conn.socket), conn}
      end)

    assert connected?, "expected the worker to arrive at checkout already connected"
  end

  test "checked-out eager-connected socket is usable by the caller (ownership transferred)" do
    port = start_listener()
    pool = new_tenant_pool(port, size: 1)

    {:ok, :sent} =
      H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
        # A send on a socket this process does not own would fail; passive
        # ownership checks also apply to setopts, exercised via checkin.
        case H1Connection.send_request_head(conn, "GET / HTTP/1.1\r\n", "host: t\r\n\r\n") do
          {:ok, conn} -> {:ok, :sent, conn}
          {:error, reason, _conn} -> {:error, {:send_failed, reason}}
        end
      end)
  end

  test "dead upstream falls back to a nil-socket worker; caller surfaces the real connect error" do
    pool = new_tenant_pool(dead_port(), size: 2)

    result =
      H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
        # The async eager connect failed (connection refused), so the worker
        # must arrive UNCONNECTED (pre-async fallback semantics) …
        assert conn.socket == nil

        # … and the caller's first use dials inline and gets the real error.
        case H1Connection.send_request_head(conn, "GET / HTTP/1.1\r\n", "host: t\r\n\r\n") do
          {:error, reason, _conn} -> {:error, reason}
          other -> {:error, {:unexpected, other}}
        end
      end)

    assert {:error, {:connect_failed, :econnrefused}} = result
  end
end
