defmodule AlterneraProxy.Proxy.InternalHttpClientTunnelTest do
  @moduledoc """
  The internal client's connect options (`InternalHttpClient.connect_opts/4`)
  against a real Mint tunnel: an https target through a proxy goes through
  `Mint.TunnelProxy`, which reads the CONNECT response from socket messages.
  With `mode: :passive` among the proxy's options that response never
  arrived and every https request (token fetches above all) ended in
  `{:proxy, :tunnel_timeout}`.

  A stand-in proxy answers the CONNECT and relays bytes to a local TLS server
  that answers one request.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.InternalHttpClient

  setup do
    {tls, tls_port} = listen_tls()
    {proxy, proxy_port} = listen_tcp()

    server =
      spawn_link(fn ->
        {:ok, sock} = :ssl.transport_accept(tls, 5_000)
        {:ok, sock} = :ssl.handshake(sock, 5_000)
        {:ok, _request} = :ssl.recv(sock, 0, 5_000)

        :ok =
          :ssl.send(sock, "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\nok")

        Process.sleep(200)
        :ssl.close(sock)
      end)

    relay =
      spawn_link(fn ->
        {:ok, client} = :gen_tcp.accept(proxy, 5_000)
        {:ok, connect} = :gen_tcp.recv(client, 0, 5_000)
        true = String.starts_with?(connect, "CONNECT ")
        {:ok, upstream} = :gen_tcp.connect({127, 0, 0, 1}, tls_port, [:binary, active: false])
        :ok = :gen_tcp.send(client, "HTTP/1.1 200 Connection established\r\n\r\n")
        pipe(client, upstream)
      end)

    on_exit(fn ->
      Process.exit(server, :kill)
      Process.exit(relay, :kill)
    end)

    {:ok, tls_port: tls_port, proxy_port: proxy_port}
  end

  test "an https request goes through the tunnel and gets its answer", ctx do
    opts = InternalHttpClient.connect_opts(:https, [], 3_000, ctx.proxy_port)

    assert {:ok, conn} = Mint.HTTP.connect(:https, "localhost", ctx.tls_port, opts)
    assert {:ok, conn} = Mint.HTTP.set_mode(conn, :passive)
    assert {:ok, conn, ref} = Mint.HTTP.request(conn, "GET", "/", [], nil)
    assert {:ok, _conn, responses} = recv_all(conn, [])
    assert {:status, ref, 200} in responses
  end

  defp recv_all(conn, acc) do
    case Mint.HTTP.recv(conn, 0, 3_000) do
      {:ok, conn, responses} ->
        acc = acc ++ responses

        if Enum.any?(acc, &match?({:done, _}, &1)),
          do: {:ok, conn, acc},
          else: recv_all(conn, acc)

      {:error, _conn, reason, _responses} ->
        {:error, reason}
    end
  end

  # Both directions until either side closes.
  defp pipe(a, b) do
    :inet.setopts(a, active: true)
    :inet.setopts(b, active: true)
    pipe_loop(a, b)
  end

  defp pipe_loop(a, b) do
    receive do
      {:tcp, ^a, data} ->
        :gen_tcp.send(b, data)
        pipe_loop(a, b)

      {:tcp, ^b, data} ->
        :gen_tcp.send(a, data)
        pipe_loop(a, b)

      {:tcp_closed, _} ->
        :ok
    after
      5_000 -> :ok
    end
  end

  defp listen_tls do
    key = X509.PrivateKey.new_ec(:secp256r1)
    cert = X509.Certificate.self_signed(key, "/CN=localhost")

    {:ok, listen} =
      :ssl.listen(0,
        cert: X509.Certificate.to_der(cert),
        key: {:ECPrivateKey, X509.PrivateKey.to_der(key)},
        active: false,
        mode: :binary,
        reuseaddr: true
      )

    {:ok, {_, port}} = :ssl.sockname(listen)
    on_exit(fn -> :ssl.close(listen) end)
    {listen, port}
  end

  defp listen_tcp do
    {:ok, listen} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listen)
    on_exit(fn -> :gen_tcp.close(listen) end)
    {listen, port}
  end
end
