defmodule Alternera.Proxy.Streaming.PeerClosedTest do
  @moduledoc """
  `Streaming.PeerClosed`: a client's close read from the kernel's TCP state,
  with what it sent still unread on the socket.
  """
  use ExUnit.Case, async: true

  alias Alternera.Proxy.Streaming.PeerClosed

  # `PeerClosed` reads the TCP state on Linux and macOS only.
  @no_tcp_state if match?({:unix, os} when os in [:linux, :darwin], :os.type()),
                  do: false,
                  else: "no TCP state on this system"

  defp pair do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)
    {:ok, client} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false])
    {:ok, server} = :gen_tcp.accept(listen)
    :gen_tcp.close(listen)
    {client, server}
  end

  defp tls_pair do
    peer = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: peer, intermediates: [], peer: peer}

    %{server_config: config} =
      :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    {:ok, listen} =
      :ssl.listen(
        0,
        [:binary, active: false, ip: {127, 0, 0, 1}] ++ Keyword.take(config, [:cert, :key])
      )

    {:ok, {_ip, port}} = :ssl.sockname(listen)

    accepting =
      Task.async(fn ->
        {:ok, socket} = :ssl.transport_accept(listen, 5_000)
        {:ok, server} = :ssl.handshake(socket, 5_000)
        :ok = :ssl.controlling_process(server, test_process())
        server
      end)

    {:ok, client} =
      :ssl.connect({127, 0, 0, 1}, port, [:binary, active: false, verify: :verify_none], 5_000)

    {client, Task.await(accepting)}
  end

  defp test_process, do: hd(Process.get(:"$callers"))

  defp eventually(fun) do
    Enum.any?(1..100, fn _try -> fun.() or (Process.sleep(5) && false) end)
  end

  @tag skip: @no_tcp_state
  test "a client that closes reads as closed, its bytes still unread" do
    {client, server} = pair()
    refute PeerClosed.closed?(:tcp, server)

    # Within the receive window: a FIN behind more than that waits for a read.
    :ok = :gen_tcp.send(client, :binary.copy("x", 50_000))
    refute PeerClosed.closed?(:tcp, server)

    :ok = :gen_tcp.close(client)
    assert eventually(fn -> PeerClosed.closed?(:tcp, server) end)
    # The check read nothing: the client's bytes are all there.
    assert {:ok, <<"x", _::binary>>} = :gen_tcp.recv(server, 0, 1_000)
    :gen_tcp.close(server)
  end

  # `:ssl` closes the socket when it sees the FIN, so the state is an error.
  @tag skip: @no_tcp_state
  test "a TLS client that closes reads as closed, its bytes still unread" do
    {client, server} = tls_pair()
    :ok = :ssl.send(client, "hello")
    refute PeerClosed.closed?(:tls, server)

    :ok = :ssl.close(client)
    assert eventually(fn -> PeerClosed.closed?(:tls, server) end)
    assert {:ok, "hello"} = :ssl.recv(server, 0, 1_000)
    :ssl.close(server)
  end

  @tag skip: @no_tcp_state
  test "a socket closed on this side reads as closed" do
    {client, server} = pair()
    :gen_tcp.close(server)
    assert PeerClosed.closed?(:tcp, server)
    :gen_tcp.close(client)
  end
end
