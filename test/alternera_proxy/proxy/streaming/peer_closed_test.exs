defmodule AlterneraProxy.Proxy.Streaming.PeerClosedTest do
  @moduledoc """
  `Streaming.PeerClosed`: a client's close read from the kernel's TCP state,
  with what it sent still unread on the socket.
  """
  use ExUnit.Case, async: true

  alias AlterneraProxy.Proxy.Streaming.PeerClosed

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

  defp eventually(fun) do
    Enum.any?(1..100, fn _try -> fun.() or (Process.sleep(5) && false) end)
  end

  @tag skip: @no_tcp_state
  test "a client that closes reads as closed, its bytes still unread" do
    {client, server} = pair()
    gone? = PeerClosed.check(:tcp, server)
    assert is_function(gone?, 0)
    refute gone?.()

    # Within the receive window: a FIN behind more than that waits for a read.
    :ok = :gen_tcp.send(client, :binary.copy("x", 50_000))
    refute gone?.()

    :ok = :gen_tcp.close(client)
    assert eventually(gone?)
    # The check read nothing: the client's bytes are all there.
    assert {:ok, <<"x", _::binary>>} = :gen_tcp.recv(server, 0, 1_000)
    :gen_tcp.close(server)
  end

  @tag skip: @no_tcp_state
  test "a client already gone when the check is made reads as closed at once" do
    {client, server} = pair()
    :ok = :gen_tcp.close(client)
    Process.sleep(50)
    gone? = PeerClosed.check(:tcp, server)
    assert is_function(gone?, 0)
    assert gone?.()
    :gen_tcp.close(server)
  end

  test "a socket whose state cannot be read gives no check" do
    {client, server} = pair()
    :gen_tcp.close(server)
    assert PeerClosed.check(:tcp, server) == nil
    assert PeerClosed.check(:tcp, :not_a_socket) == nil
    :gen_tcp.close(client)
  end
end
