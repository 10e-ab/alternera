defmodule ReactiveProxy.Proxy.Streaming.H2ConnectorTest do
  @moduledoc """
  Regression test for the TCP_NODELAY socket option on upstream HTTP/2
  connections.

  Without nodelay, Nagle's algorithm coalesces HTTP/2's many small control
  frames (WINDOW_UPDATE, SETTINGS_ACK, PING) with the next outbound write
  and waits for the peer's delayed-ACK (~40 ms on Linux). For large-body
  downloads where the proxy must send a WINDOW_UPDATE every ~32 KB, this
  caps throughput at roughly 0.85 MB/s. The plaintext and TLS connect
  paths both must opt in to TCP_NODELAY.
  """

  use ExUnit.Case, async: true

  alias ReactiveProxy.Proxy.Streaming.H2Connector

  describe "tcp_connect_options/0" do
    test "includes nodelay: true so the kernel disables Nagle on the upstream socket" do
      opts = H2Connector.tcp_connect_options()

      assert Keyword.get(opts, :nodelay) == true,
             "H2 upstream TCP socket must set TCP_NODELAY; got #{inspect(opts)}"

      # End-to-end: actually open a connection with these options and ask
      # the kernel what it applied. A unit assertion on the list above
      # protects against accidental removal; this assertion protects
      # against the option silently being rejected by the kernel (e.g.
      # if the option name changed across Erlang/OTP releases).
      {:ok, listen_sock} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen_sock)

      {:ok, client_sock} = :gen_tcp.connect(~c"127.0.0.1", port, opts, 1_000)

      try do
        assert {:ok, [nodelay: true]} = :inet.getopts(client_sock, [:nodelay])
      after
        :gen_tcp.close(client_sock)
        :gen_tcp.close(listen_sock)
      end
    end
  end

  describe "tls_connect_base_options/1" do
    test "includes nodelay: true for the same reason as the plaintext path" do
      opts = H2Connector.tls_connect_base_options("example.test")

      assert Keyword.get(opts, :nodelay) == true,
             "H2 upstream TLS socket must set TCP_NODELAY; got #{inspect(opts)}"
    end

    test "advertises only h2 in ALPN — the connector enforces this for :https" do
      opts = H2Connector.tls_connect_base_options("example.test")

      assert Keyword.get(opts, :alpn_advertised_protocols) == [<<"h2">>]
    end
  end
end
