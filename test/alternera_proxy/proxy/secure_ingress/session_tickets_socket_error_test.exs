defmodule AlterneraProxy.Proxy.SecureIngress.SessionTicketsSocketErrorTest do
  @moduledoc """
  One connection's socket error does not switch session resumption off
  (TLS-7 in `docs/PROXY_SECURITY_REVIEW.md`).

  The resumption handshake prepares the connection on the accepted socket
  before it hands the socket to `ssl`. A socket closed under it made a
  preparation step fail, and every failure there set the fallback latch:
  full handshakes for every later connection until the listener restarted.
  The handshake pool's fair-share reclaim closes a pending socket in
  exactly that window, so clients filling the pool could switch resumption
  off for the node. The latch is for what it was built for, an OTP whose
  internals no longer have the shape this module replicates.
  """

  # async: false — the ticket trackers and the fallback latch are node-wide
  # persistent terms; `init_tracker/1` clears the latch.
  use ExUnit.Case, async: false

  alias AlterneraProxy.Proxy.SecureIngress.SessionTickets
  alias AlterneraProxy.Test.MtlsFixtures

  setup do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false])
    :ok = SessionTickets.init_tracker(listen)

    on_exit(fn ->
      :gen_tcp.close(listen)
      # Leave the node as a fresh listener would find it.
      :persistent_term.erase({SessionTickets, :fallback_latched})
    end)

    fx = MtlsFixtures.fixtures()

    ssl_opts = [
      {:certs_keys, [%{cert: fx.server.cert_der, key: fx.server.key}]},
      {:versions, [:"tlsv1.3", :"tlsv1.2"]},
      {:mode, :binary},
      {:active, false}
    ]

    %{listen: listen, ssl_opts: ssl_opts}
  end

  # An accepted socket closed on our side, as a reclaim leaves it: every
  # socket call on it answers an error.
  defp dead_accepted_socket(listen) do
    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, accepted} = :gen_tcp.accept(listen, 1_000)
    :ok = :gen_tcp.close(client)
    :ok = :gen_tcp.close(accepted)
    accepted
  end

  test "resumption is available on a fresh listener" do
    refute SessionTickets.fallback_latched?()
  end

  test "a handshake on a socket that is already gone fails alone", ctx do
    assert {:error, _reason} =
             SessionTickets.handshake(dead_accepted_socket(ctx.listen), ctx.ssl_opts, 1_000)

    refute SessionTickets.fallback_latched?(),
           "one dead socket switched resumption off for every later connection"
  end
end
