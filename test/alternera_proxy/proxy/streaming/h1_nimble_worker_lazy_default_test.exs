defmodule AlterneraProxy.Proxy.Streaming.H1NimbleWorkerLazyDefaultTest do
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.{H1Connection, H1ConnectionPool}

  # Guards the production default: eager (async) worker dials must stay
  # DISABLED — NimblePool's async-init path triggered reproducible beam.smp
  # segfaults under Overload bursts (2026-07-09/10, OTP 27/28). If this
  # test fails because the default changed, re-run the full-tier load tests
  # and check `dmesg | grep segfault` before accepting the change.
  test "workers default to lazy (nil-socket) init — eager dial stays off" do
    {:ok, lsock} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(lsock)
    acceptor = spawn_link(fn -> accept_loop(lsock) end)
    on_exit(fn -> Process.exit(acceptor, :kill) end)

    tenant = Ecto.UUID.generate()
    on_exit(fn -> H1ConnectionPool.stop_tenant(tenant) end)
    {:ok, pool} = H1ConnectionPool.acquire(tenant, "127.0.0.1", port, :http, size: 1)

    {:ok, socket_at_checkout} =
      H1ConnectionPool.transaction(pool, fn %H1Connection{} = conn ->
        {:ok, conn.socket, conn}
      end)

    assert socket_at_checkout == nil,
           "expected lazy nil-socket worker by default; a connected socket means " <>
             "eager dial (a known VM-segfault trigger) got re-enabled"
  end

  defp accept_loop(lsock) do
    case :gen_tcp.accept(lsock) do
      {:ok, _sock} -> accept_loop(lsock)
      {:error, _} -> :ok
    end
  end
end
